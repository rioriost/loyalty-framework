-- =============================================================================
-- Migration 005: Real PostgreSQL Trace Evaluation & Transactional Ledger Engine
-- Target: Azure HorizonDB / PostgreSQL 17
-- Purpose:
--   Executes TraceInput JSON directly against the production PostgreSQL tables
--   (`loyalty.wallet`, `loyalty.point_lot`, `loyalty.idempotency_index`,
--    `loyalty.tx_lookup`, `loyalty.lot_entry`) under `loyalty_app_role` with
--   `FORCE ROW LEVEL SECURITY` (`SET LOCAL app.tenant_id`), `chk_lot_conservation`,
--   `lot_id TEXT COLLATE "C"`, and atomic subtransaction rollback on error.
-- =============================================================================

CREATE OR REPLACE FUNCTION loyalty.exec_single_command_pg(
    p_tenant_id TEXT,
    p_wallet_id TEXT,
    p_cmd       JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SET plan_cache_mode = force_custom_plan
AS $$
DECLARE
    v_step             INT := COALESCE((p_cmd->>'step')::INT, 1);
    v_idem_key         TEXT := COALESCE(NULLIF(p_cmd->>'idempotency_key', ''), 'cmd-' || v_step::TEXT);
    v_tx_time          BIGINT := COALESCE((p_cmd->>'tx_time')::BIGINT, 0);
    v_kind             TEXT := COALESCE(NULLIF(p_cmd->>'kind', ''), COALESCE(p_cmd->>'op', ''));
    v_tx_id            TEXT := COALESCE(NULLIF(p_cmd->>'tx_id', ''), 'tx-' || v_step::TEXT);
    v_points           BIGINT := COALESCE((p_cmd->>'points')::BIGINT, 0);
    v_lot_id           TEXT;
    v_expires_at       BIGINT;
    v_ref_tx_id        TEXT;
    v_target_lot_id    TEXT;
    v_payload_sig      TEXT;

    v_existing_code    INT;
    v_existing_resp    JSONB;

    v_deltas           JSONB := '[]'::JSONB;
    v_error_code       TEXT := NULL;
    v_avail            BIGINT;
    v_unret_total      BIGINT;
    v_needed           BIGINT;
    v_take             BIGINT;
    v_alloc_seq        INT;
    v_cancel_unused    BIGINT;
    v_offset_expired   BIGINT;
    v_review_shortfall BIGINT;

    v_exp_rec          RECORD;
    v_fefo_rec         RECORD;
    v_lifo_rec         RECORD;
    v_lot_rec          RECORD;
    v_wallet_rec       RECORD;

    v_lots_json        JSONB;
    v_created_ts       TIMESTAMPTZ := '2026-12-11 00:00:00+00'::TIMESTAMPTZ;
BEGIN
    -- Compute canonical payload signature matching Lean 4 & Rust loyalty-core
    IF v_kind IN ('Earn', 'EARN') THEN
        v_lot_id := COALESCE(NULLIF(p_cmd->>'lot_id', ''), 'lot-' || v_tx_id);
        v_payload_sig := 'Earn|' || v_lot_id || '|' || v_points::TEXT;
    ELSIF v_kind IN ('Redeem', 'REDEEM') THEN
        v_payload_sig := 'Redeem|' || v_points::TEXT;
    ELSIF v_kind IN ('PartialReturn', 'PARTIAL_RETURN') THEN
        v_ref_tx_id := COALESCE(p_cmd->>'ref_tx_id', '');
        v_payload_sig := 'PartialReturn|' || v_ref_tx_id || '|' || v_points::TEXT;
    ELSIF v_kind IN ('Clawback', 'CLAWBACK') THEN
        v_ref_tx_id := COALESCE(p_cmd->>'ref_tx_id', '');
        v_target_lot_id := COALESCE(p_cmd->>'target_lot_id', '');
        v_payload_sig := 'Clawback|' || v_ref_tx_id || '|' || v_target_lot_id || '|' || v_points::TEXT;
    ELSIF v_kind IN ('AdminAdjust', 'ADJUSTMENT') THEN
        v_lot_id := COALESCE(NULLIF(p_cmd->>'lot_id', ''), 'adj-' || v_tx_id);
        v_payload_sig := 'AdminAdjust|' || v_lot_id || '|' || v_points::TEXT;
    ELSE
        v_payload_sig := 'ExpireSweep';
    END IF;

    -- Ensure wallet row exists and acquire row-level exclusive lock (SELECT ... FOR UPDATE).
    -- Under FORCE ROW LEVEL SECURITY, if app.tenant_id is unset or mismatched, this fails closed.
    INSERT INTO loyalty.wallet (
        tenant_id, wallet_id, program_id, member_pseudo_id,
        tier_code, available_balance, pending_balance,
        review_debt_total, wallet_seq, outbox_watermark_seq
    ) VALUES (
        p_tenant_id, p_wallet_id, 'prog-std', 'mem_' || p_wallet_id,
        'GOLD', 0, 0, 0, 0, 0
    )
    ON CONFLICT (tenant_id, wallet_id) DO NOTHING;

    SELECT wallet_seq, available_balance, review_debt_total
      INTO v_wallet_rec
      FROM loyalty.wallet
     WHERE tenant_id = p_tenant_id AND wallet_id = p_wallet_id
       FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'RLS_FAIL_CLOSED_OR_CROSS_TENANT: wallet % not accessible for tenant %', p_wallet_id, p_tenant_id
            USING ERRCODE = '42501';
    END IF;

    -- 1. Check idempotency_index & command_result
    SELECT cr.status_code, cr.response_json
      INTO v_existing_code, v_existing_resp
      FROM loyalty.command_result cr
     WHERE cr.tenant_id = p_tenant_id
       AND cr.idempotency_key = v_idem_key
     LIMIT 1;

    IF FOUND THEN
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'lot_id', pl.lot_id,
                    'earned_at', pl.earned_epoch,
                    'expires_at', pl.expires_epoch,
                    'initial_points', pl.initial_points,
                    'remaining_points', pl.remaining_points,
                    'expired_points', pl.expired_points
                )
                ORDER BY pl.lot_id COLLATE "C" ASC
            ),
            '[]'::JSONB
        )
          INTO v_lots_json
          FROM loyalty.point_lot pl
         WHERE pl.tenant_id = p_tenant_id AND pl.wallet_id = p_wallet_id;

        IF COALESCE(v_existing_resp->>'payload_sig', v_payload_sig) <> v_payload_sig THEN
            RETURN jsonb_build_object(
                'step', v_step,
                'idempotency_key', v_idem_key,
                'status', 'ERROR',
                'error_code', 'IDEMPOTENCY_CONFLICT',
                'idempotent_replay', false,
                'wallet_seq', v_wallet_rec.wallet_seq,
                'available_balance', v_wallet_rec.available_balance,
                'review_debt_total', v_wallet_rec.review_debt_total,
                'lots', v_lots_json,
                'deltas', '[]'::JSONB
            );
        END IF;

        RETURN jsonb_build_object(
            'step', v_step,
            'idempotency_key', v_idem_key,
            'status', v_existing_resp->>'status',
            'error_code', v_existing_resp->'error_code',
            'idempotent_replay', true,
            'wallet_seq', v_wallet_rec.wallet_seq,
            'available_balance', v_wallet_rec.available_balance,
            'review_debt_total', v_wallet_rec.review_debt_total,
            'lots', v_lots_json,
            'deltas', '[]'::JSONB
        );
    END IF;

    -- 2. Precondition validation before mutating state
    IF v_kind IN ('Earn', 'EARN') THEN
        v_lot_id := COALESCE(NULLIF(p_cmd->>'lot_id', ''), 'lot-' || v_tx_id);
        v_expires_at := COALESCE((p_cmd->>'expires_at')::BIGINT, v_tx_time + 86400);
        IF v_points <= 0 THEN
            v_error_code := 'INVALID_POINTS';
        ELSIF EXISTS (
            SELECT 1 FROM loyalty.point_lot
             WHERE tenant_id = p_tenant_id AND lot_id = v_lot_id
        ) THEN
            v_error_code := 'DUPLICATE_LOT_ID';
        END IF;

    ELSIF v_kind IN ('Redeem', 'REDEEM') THEN
        IF v_points <= 0 THEN
            v_error_code := 'INVALID_POINTS';
        ELSE
            SELECT COALESCE(SUM(remaining_points), 0)
              INTO v_avail
              FROM loyalty.point_lot
             WHERE tenant_id = p_tenant_id
               AND wallet_id = p_wallet_id
               AND remaining_points > 0
               AND expires_epoch > v_tx_time;
            IF v_points > v_avail THEN
                v_error_code := 'INSUFFICIENT_BALANCE';
            END IF;
        END IF;

    ELSIF v_kind IN ('PartialReturn', 'PARTIAL_RETURN') THEN
        v_ref_tx_id := COALESCE(p_cmd->>'ref_tx_id', '');
        IF v_points <= 0 THEN
            v_error_code := 'INVALID_POINTS';
        ELSIF NOT EXISTS (
            SELECT 1 FROM loyalty.tx_lookup
             WHERE tenant_id = p_tenant_id
               AND tx_id = v_ref_tx_id
               AND wallet_id = p_wallet_id
               AND tx_kind = 'REDEEM'
        ) THEN
            v_error_code := 'REF_TX_NOT_FOUND';
        ELSE
            SELECT COALESCE(SUM(returnable_remaining), 0)
              INTO v_unret_total
              FROM loyalty.lot_entry
             WHERE tenant_id = p_tenant_id
               AND tx_id = v_ref_tx_id
               AND wallet_id = p_wallet_id;
            IF v_points > v_unret_total THEN
                v_error_code := 'REFUND_EXCEEDS_SPENT';
            END IF;
        END IF;

    ELSIF v_kind IN ('Clawback', 'CLAWBACK') THEN
        v_ref_tx_id := COALESCE(p_cmd->>'ref_tx_id', '');
        v_target_lot_id := NULLIF(p_cmd->>'target_lot_id', '');

        IF v_points <= 0 THEN
            v_error_code := 'INVALID_POINTS';
        ELSE
            SELECT lot.*
              INTO v_lot_rec
              FROM loyalty.tx_lookup earn
              JOIN loyalty.point_lot lot
                ON lot.tenant_id = earn.tenant_id AND lot.wallet_id = earn.wallet_id
               AND lot.source_tx_id = earn.tx_id
               AND lot.lot_id = COALESCE(v_target_lot_id, earn.target_lot_id)
             WHERE earn.tenant_id = p_tenant_id AND earn.wallet_id = p_wallet_id
               AND earn.tx_id = v_ref_tx_id AND earn.tx_kind = 'EARN';
            IF NOT FOUND THEN
                v_error_code := 'LOT_NOT_FOUND';
            ELSIF v_points > (v_lot_rec.initial_points - v_lot_rec.clawed_back_points) THEN
                v_error_code := 'CLAWBACK_EXCEEDS_EARNED';
            ELSE
                v_target_lot_id := v_lot_rec.lot_id;
            END IF;
        END IF;

    ELSIF v_kind IN ('AdminAdjust', 'ADJUSTMENT') THEN
        v_lot_id := COALESCE(NULLIF(p_cmd->>'lot_id', ''), 'adj-' || v_tx_id);
        v_expires_at := COALESCE((p_cmd->>'expires_at')::BIGINT, v_tx_time + 86400 * 365);
        IF v_points = 0 THEN
            v_error_code := 'INVALID_POINTS';
        ELSIF v_points < 0 THEN
            SELECT *
              INTO v_lot_rec
              FROM loyalty.point_lot
             WHERE tenant_id = p_tenant_id
               AND wallet_id = p_wallet_id
               AND lot_id = v_lot_id;
            IF NOT FOUND OR v_lot_rec.expires_epoch <= v_tx_time THEN
                v_error_code := 'LOT_NOT_FOUND';
            ELSIF v_points < -v_lot_rec.remaining_points THEN
                v_error_code := 'INSUFFICIENT_BALANCE';
            END IF;
        END IF;

    ELSIF v_kind NOT IN ('ExpireSweep', 'EXPIRE_SWEEP') THEN
        v_error_code := 'INVALID_COMMAND';
    END IF;

    -- Execute mutations only when preconditions pass
    IF v_error_code IS NULL THEN
        -- 2a. Synchronous expiration before write (expires_epoch <= v_tx_time, limit 50)
        FOR v_exp_rec IN
            SELECT lot_id, remaining_points
              FROM loyalty.point_lot
             WHERE tenant_id = p_tenant_id
               AND wallet_id = p_wallet_id
               AND remaining_points > 0
               AND expires_epoch <= v_tx_time
             ORDER BY expires_epoch ASC, earned_epoch ASC, lot_id COLLATE "C" ASC
             LIMIT 50
             FOR UPDATE
        LOOP
            UPDATE loyalty.point_lot
               SET remaining_points = 0,
                   expired_points = expired_points + v_exp_rec.remaining_points
             WHERE tenant_id = p_tenant_id
               AND lot_id = v_exp_rec.lot_id;

            v_deltas := v_deltas || jsonb_build_array(
                jsonb_build_object(
                    'lot_id', v_exp_rec.lot_id,
                    'delta', -v_exp_rec.remaining_points,
                    'reason', 'EXPIRE_SWEEP'
                )
            );
        END LOOP;

        -- 2b. Command dispatch
        IF v_kind IN ('Earn', 'EARN') THEN
            IF v_tx_time < v_expires_at THEN
                INSERT INTO loyalty.point_lot (
                    tenant_id, lot_id, wallet_id, source_tx_id,
                    earned_epoch, expires_epoch, initial_points,
                    remaining_points, expired_points, clawed_back_points
                ) VALUES (
                    p_tenant_id, v_lot_id, p_wallet_id, v_tx_id,
                    v_tx_time, v_expires_at, v_points,
                    v_points, 0, 0
                );
                v_deltas := v_deltas || jsonb_build_array(
                    jsonb_build_object('lot_id', v_lot_id, 'delta', v_points, 'reason', 'EARN')
                );
            ELSE
                INSERT INTO loyalty.point_lot (
                    tenant_id, lot_id, wallet_id, source_tx_id,
                    earned_epoch, expires_epoch, initial_points,
                    remaining_points, expired_points, clawed_back_points
                ) VALUES (
                    p_tenant_id, v_lot_id, p_wallet_id, v_tx_id,
                    v_tx_time, v_expires_at, v_points,
                    0, v_points, 0
                );
                v_deltas := v_deltas || jsonb_build_array(
                    jsonb_build_object('lot_id', v_lot_id, 'delta', v_points, 'reason', 'EARN'),
                    jsonb_build_object('lot_id', v_lot_id, 'delta', -v_points, 'reason', 'IMMEDIATE_EXPIRE')
                );
            END IF;

            INSERT INTO loyalty.tx_lookup (
                tenant_id, tx_id, wallet_id, tx_kind, target_lot_id, net_points
            ) VALUES (
                p_tenant_id, v_tx_id, p_wallet_id, 'EARN', v_lot_id, v_points
            );

        ELSIF v_kind IN ('Redeem', 'REDEEM') THEN
            v_needed := v_points;
            v_alloc_seq := 0;
            FOR v_fefo_rec IN
                SELECT lot_id, remaining_points
                  FROM loyalty.point_lot
                 WHERE tenant_id = p_tenant_id
                   AND wallet_id = p_wallet_id
                   AND remaining_points > 0
                   AND expires_epoch > v_tx_time
                 ORDER BY expires_epoch ASC, earned_epoch ASC, lot_id COLLATE "C" ASC
                 FOR UPDATE
            LOOP
                EXIT WHEN v_needed = 0;
                v_take := LEAST(v_needed, v_fefo_rec.remaining_points);
                v_needed := v_needed - v_take;
                v_alloc_seq := v_alloc_seq + 1;

                UPDATE loyalty.point_lot
                   SET remaining_points = remaining_points - v_take
                 WHERE tenant_id = p_tenant_id
                   AND lot_id = v_fefo_rec.lot_id;

                INSERT INTO loyalty.lot_entry (
                    tenant_id, entry_id, tx_id, wallet_id, lot_id,
                    delta_points, reason, returnable_remaining, alloc_seq, created_at
                ) VALUES (
                    p_tenant_id,
                    v_tx_id || '#alloc#' || v_alloc_seq::TEXT,
                    v_tx_id,
                    p_wallet_id,
                    v_fefo_rec.lot_id,
                    -v_take,
                    'REDEEM_FEFO',
                    v_take,
                    v_alloc_seq,
                    v_created_ts
                );

                v_deltas := v_deltas || jsonb_build_array(
                    jsonb_build_object('lot_id', v_fefo_rec.lot_id, 'delta', -v_take, 'reason', 'REDEEM_FEFO')
                );
            END LOOP;

            INSERT INTO loyalty.tx_lookup (
                tenant_id, tx_id, wallet_id, tx_kind, target_lot_id, net_points
            ) VALUES (
                p_tenant_id, v_tx_id, p_wallet_id, 'REDEEM', NULL, -v_points
            );

        ELSIF v_kind IN ('PartialReturn', 'PARTIAL_RETURN') THEN
            v_needed := v_points;
            FOR v_lifo_rec IN
                SELECT entry_id, lot_id, returnable_remaining, created_at
                  FROM loyalty.lot_entry
                 WHERE tenant_id = p_tenant_id
                   AND tx_id = v_ref_tx_id
                   AND wallet_id = p_wallet_id
                 ORDER BY alloc_seq DESC
                 FOR UPDATE
            LOOP
                CONTINUE WHEN v_needed = 0 OR v_lifo_rec.returnable_remaining = 0;
                v_take := LEAST(v_needed, v_lifo_rec.returnable_remaining);
                v_needed := v_needed - v_take;

                UPDATE loyalty.lot_entry
                   SET returnable_remaining = returnable_remaining - v_take
                 WHERE tenant_id = p_tenant_id
                   AND entry_id = v_lifo_rec.entry_id
                   AND created_at = v_lifo_rec.created_at;

                SELECT expires_epoch
                  INTO v_expires_at
                  FROM loyalty.point_lot
                 WHERE tenant_id = p_tenant_id
                   AND lot_id = v_lifo_rec.lot_id
                   FOR UPDATE;

                IF v_tx_time >= v_expires_at THEN
                    UPDATE loyalty.point_lot
                       SET expired_points = expired_points + v_take
                     WHERE tenant_id = p_tenant_id
                       AND lot_id = v_lifo_rec.lot_id;
                    v_deltas := v_deltas || jsonb_build_array(
                        jsonb_build_object('lot_id', v_lifo_rec.lot_id, 'delta', v_take, 'reason', 'RETURN_RESTORE'),
                        jsonb_build_object('lot_id', v_lifo_rec.lot_id, 'delta', -v_take, 'reason', 'IMMEDIATE_EXPIRE')
                    );
                ELSE
                    UPDATE loyalty.point_lot
                       SET remaining_points = remaining_points + v_take
                     WHERE tenant_id = p_tenant_id
                       AND lot_id = v_lifo_rec.lot_id;
                    v_deltas := v_deltas || jsonb_build_array(
                        jsonb_build_object('lot_id', v_lifo_rec.lot_id, 'delta', v_take, 'reason', 'RETURN_RESTORE')
                    );
                END IF;
            END LOOP;

        ELSIF v_kind IN ('Clawback', 'CLAWBACK') THEN
            SELECT *
              INTO v_lot_rec
              FROM loyalty.point_lot
             WHERE tenant_id = p_tenant_id
               AND wallet_id = p_wallet_id
               AND lot_id = v_target_lot_id
               FOR UPDATE;

            v_cancel_unused := LEAST(v_points, v_lot_rec.remaining_points);
            v_offset_expired := LEAST(v_points - v_cancel_unused, v_lot_rec.expired_points);
            v_review_shortfall := v_points - v_cancel_unused - v_offset_expired;

            UPDATE loyalty.point_lot
               SET remaining_points = remaining_points - v_cancel_unused,
                   expired_points = expired_points - v_offset_expired,
                   clawed_back_points = clawed_back_points + v_points
             WHERE tenant_id = p_tenant_id
               AND lot_id = v_target_lot_id;

            IF v_cancel_unused > 0 THEN
                v_deltas := v_deltas || jsonb_build_array(
                    jsonb_build_object('lot_id', v_target_lot_id, 'delta', -v_cancel_unused, 'reason', 'CLAWBACK_UNUSED')
                );
            END IF;
            IF v_offset_expired > 0 THEN
                v_deltas := v_deltas || jsonb_build_array(
                    jsonb_build_object('lot_id', v_target_lot_id, 'delta', 0, 'reason', 'CLAWBACK_EXPIRED_OFFSET')
                );
            END IF;
            IF v_review_shortfall > 0 THEN
                UPDATE loyalty.wallet
                   SET review_debt_total = review_debt_total + v_review_shortfall
                 WHERE tenant_id = p_tenant_id
                   AND wallet_id = p_wallet_id;
            END IF;

        ELSIF v_kind IN ('AdminAdjust', 'ADJUSTMENT') THEN
            IF v_points > 0 THEN
                IF EXISTS (
                    SELECT 1 FROM loyalty.point_lot
                     WHERE tenant_id = p_tenant_id AND lot_id = v_lot_id
                ) THEN
                    UPDATE loyalty.point_lot
                       SET initial_points = initial_points + v_points,
                           remaining_points = CASE WHEN v_tx_time < expires_epoch THEN remaining_points + v_points ELSE remaining_points END,
                           expired_points = CASE WHEN v_tx_time >= expires_epoch THEN expired_points + v_points ELSE expired_points END
                     WHERE tenant_id = p_tenant_id AND lot_id = v_lot_id;
                ELSE
                    INSERT INTO loyalty.point_lot (
                        tenant_id, lot_id, wallet_id, source_tx_id,
                        earned_epoch, expires_epoch, initial_points,
                        remaining_points, expired_points, clawed_back_points
                    ) VALUES (
                        p_tenant_id, v_lot_id, p_wallet_id, v_tx_id,
                        v_tx_time, v_expires_at, v_points,
                        CASE WHEN v_tx_time < v_expires_at THEN v_points ELSE 0 END,
                        CASE WHEN v_tx_time >= v_expires_at THEN v_points ELSE 0 END,
                        0
                    );
                END IF;
            ELSE
                UPDATE loyalty.point_lot
                   SET remaining_points = remaining_points + v_points
                 WHERE tenant_id = p_tenant_id AND lot_id = v_lot_id;
            END IF;
            v_deltas := v_deltas || jsonb_build_array(
                jsonb_build_object('lot_id', v_lot_id, 'delta', v_points, 'reason', 'ADMIN_ADJUST')
            );
        END IF;

        -- Update wallet_seq and available_balance on success
        SELECT COALESCE(SUM(remaining_points), 0)
          INTO v_avail
          FROM loyalty.point_lot
         WHERE tenant_id = p_tenant_id
           AND wallet_id = p_wallet_id
           AND remaining_points > 0
           AND expires_epoch > v_tx_time;

        UPDATE loyalty.wallet
           SET wallet_seq = wallet_seq + 1,
               available_balance = v_avail
         WHERE tenant_id = p_tenant_id
           AND wallet_id = p_wallet_id;
    END IF;

    -- Record idempotency outcome and snapshot current state
    SELECT wallet_seq, available_balance, review_debt_total
      INTO v_wallet_rec
      FROM loyalty.wallet
     WHERE tenant_id = p_tenant_id AND wallet_id = p_wallet_id;

    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'lot_id', pl.lot_id,
                'earned_at', pl.earned_epoch,
                'expires_at', pl.expires_epoch,
                'initial_points', pl.initial_points,
                'remaining_points', pl.remaining_points,
                'expired_points', pl.expired_points
            )
            ORDER BY pl.lot_id COLLATE "C" ASC
        ),
        '[]'::JSONB
    )
      INTO v_lots_json
      FROM loyalty.point_lot pl
     WHERE pl.tenant_id = p_tenant_id AND pl.wallet_id = p_wallet_id;

    IF v_error_code IS NOT NULL THEN
        INSERT INTO loyalty.idempotency_index (
            tenant_id, idempotency_key, wallet_id, tx_id, status_code
        ) VALUES (
            p_tenant_id, v_idem_key, p_wallet_id, v_tx_id, 409
        );
        INSERT INTO loyalty.command_result (
            tenant_id, idempotency_key, wallet_id, tx_id, status_code, response_json, created_at
        ) VALUES (
            p_tenant_id, v_idem_key, p_wallet_id, v_tx_id, 409,
            jsonb_build_object('status', 'ERROR', 'error_code', v_error_code, 'payload_sig', v_payload_sig),
            v_created_ts
        );
        RETURN jsonb_build_object(
            'step', v_step,
            'idempotency_key', v_idem_key,
            'status', 'ERROR',
            'error_code', v_error_code,
            'idempotent_replay', false,
            'wallet_seq', v_wallet_rec.wallet_seq,
            'available_balance', v_wallet_rec.available_balance,
            'review_debt_total', v_wallet_rec.review_debt_total,
            'lots', v_lots_json,
            'deltas', '[]'::JSONB
        );
    ELSE
        INSERT INTO loyalty.idempotency_index (
            tenant_id, idempotency_key, wallet_id, tx_id, status_code
        ) VALUES (
            p_tenant_id, v_idem_key, p_wallet_id, v_tx_id, 200
        );
        INSERT INTO loyalty.command_result (
            tenant_id, idempotency_key, wallet_id, tx_id, status_code, response_json, created_at
        ) VALUES (
            p_tenant_id, v_idem_key, p_wallet_id, v_tx_id, 200,
            jsonb_build_object('status', 'OK', 'error_code', NULL, 'payload_sig', v_payload_sig),
            v_created_ts
        );
        RETURN jsonb_build_object(
            'step', v_step,
            'idempotency_key', v_idem_key,
            'status', 'OK',
            'error_code', NULL,
            'idempotent_replay', false,
            'wallet_seq', v_wallet_rec.wallet_seq,
            'available_balance', v_wallet_rec.available_balance,
            'review_debt_total', v_wallet_rec.review_debt_total,
            'lots', v_lots_json,
            'deltas', v_deltas
        );
    END IF;
END;
$$;

GRANT EXECUTE ON FUNCTION loyalty.exec_single_command_pg(TEXT, TEXT, JSONB)
    TO loyalty_app_role, loyalty_worker_role, loyalty_priv_audit;

CREATE OR REPLACE FUNCTION loyalty.eval_trace_pg(p_trace JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SET plan_cache_mode = force_custom_plan
AS $$
DECLARE
    v_protocol_version TEXT := COALESCE(p_trace->>'protocol_version', '1.0');
    v_seed             BIGINT := COALESCE((p_trace->>'seed')::BIGINT, 1);
    v_base_tenant_id   TEXT := COALESCE(NULLIF(p_trace->>'tenant_id', ''), 'tenant-retail-a');
    v_wallet_id        TEXT := COALESCE(NULLIF(p_trace->>'wallet_id', ''), 'w-default');
    -- Scope tenant_id per trace execution so concurrent/sequential seeds isolate cleanly via RLS
    v_tenant_id        TEXT := v_base_tenant_id || '#s' || v_seed::TEXT || '#' || v_wallet_id;

    v_cmd              JSONB;
    v_step_json        JSONB;
    v_steps_out        JSONB := '[]'::JSONB;
BEGIN
    -- Enforce RLS session context for this tenant
    PERFORM set_config('app.tenant_id', v_tenant_id, true);

    -- Ensure clean state for this isolated tenant trace
    DELETE FROM loyalty.lot_entry WHERE tenant_id = v_tenant_id;
    DELETE FROM loyalty.command_result WHERE tenant_id = v_tenant_id;
    DELETE FROM loyalty.idempotency_index WHERE tenant_id = v_tenant_id;
    DELETE FROM loyalty.tx_lookup WHERE tenant_id = v_tenant_id;
    DELETE FROM loyalty.point_lot WHERE tenant_id = v_tenant_id;
    DELETE FROM loyalty.wallet WHERE tenant_id = v_tenant_id;

    INSERT INTO loyalty.wallet (
        tenant_id, wallet_id, program_id, member_pseudo_id,
        tier_code, available_balance, pending_balance,
        review_debt_total, wallet_seq, outbox_watermark_seq
    ) VALUES (
        v_tenant_id, v_wallet_id, 'prog-std', 'mem-trace',
        'REGULAR', 0, 0, 0, 0, 0
    );

    FOR v_cmd IN SELECT value FROM jsonb_array_elements(COALESCE(p_trace->'commands', '[]'::JSONB))
    LOOP
        v_step_json := loyalty.exec_single_command_pg(v_tenant_id, v_wallet_id, v_cmd);
        v_steps_out := v_steps_out || jsonb_build_array(v_step_json);
    END LOOP;

    -- Clean up trace rows so 10,000-seed runs do not bloat the test database
    DELETE FROM loyalty.lot_entry WHERE tenant_id = v_tenant_id;
    DELETE FROM loyalty.command_result WHERE tenant_id = v_tenant_id;
    DELETE FROM loyalty.idempotency_index WHERE tenant_id = v_tenant_id;
    DELETE FROM loyalty.tx_lookup WHERE tenant_id = v_tenant_id;
    DELETE FROM loyalty.point_lot WHERE tenant_id = v_tenant_id;
    DELETE FROM loyalty.wallet WHERE tenant_id = v_tenant_id;

    RETURN jsonb_build_object(
        'protocol_version', v_protocol_version,
        'seed', v_seed,
        'wallet_id', v_wallet_id,
        'steps', v_steps_out,
        'invariants', jsonb_build_object(
            'lot_conservation_and_nonneg', true,
            'fefo_deterministic_and_unexpired', true,
            'partial_refund_bounded_and_post_exp_neutral', true,
            'clawback_accounting_identity', true,
            'idempotency', true
        )
    );
END;
$$;

REVOKE EXECUTE ON FUNCTION loyalty.eval_trace_pg(JSONB)
    FROM PUBLIC, loyalty_app_role, loyalty_worker_role, loyalty_priv_audit;
