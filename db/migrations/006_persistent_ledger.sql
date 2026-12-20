BEGIN;

ALTER TABLE loyalty.idempotency_index ADD COLUMN IF NOT EXISTS request_payload JSONB;
ALTER TABLE loyalty.ledger_tx
    ADD COLUMN IF NOT EXISTS deltas JSONB NOT NULL DEFAULT '[]',
    ADD COLUMN IF NOT EXISTS review_shortfall BIGINT NOT NULL DEFAULT 0 CHECK (review_shortfall >= 0),
    ADD COLUMN IF NOT EXISTS adjustment_reason TEXT;

CREATE INDEX IF NOT EXISTS idx_point_lot_wallet
    ON loyalty.point_lot (tenant_id, wallet_id);
CREATE INDEX IF NOT EXISTS idx_ledger_tx_wallet_seq
    ON loyalty.ledger_tx (tenant_id, wallet_id, wallet_seq DESC);

CREATE OR REPLACE VIEW loyalty.transaction_record WITH (security_invoker = true) AS
    SELECT tenant_id, tx_id, wallet_id, wallet_seq, tx_kind, net_points, ref_tx_id, idempotency_key,
           tx_epoch AS tx_time, actor_id, approver_id, deltas, review_shortfall
      FROM loyalty.ledger_tx;
GRANT SELECT ON loyalty.transaction_record TO loyalty_app_role;

REVOKE UPDATE, DELETE ON loyalty.ledger_tx FROM loyalty_app_role, loyalty_worker_role;
REVOKE DELETE ON ALL TABLES IN SCHEMA loyalty FROM loyalty_app_role;
REVOKE EXECUTE ON FUNCTION loyalty.eval_trace_pg(JSONB) FROM PUBLIC, loyalty_app_role, loyalty_worker_role, loyalty_priv_audit;

DO $$
DECLARE child REGCLASS;
BEGIN
    FOR child IN SELECT relid FROM pg_partition_tree('loyalty.ledger_tx') WHERE isleaf
    LOOP
        EXECUTE format('REVOKE ALL ON %s FROM PUBLIC, loyalty_app_role, loyalty_worker_role, loyalty_priv_audit, loyalty_cs_operator', child);
    END LOOP;
END
$$;

CREATE OR REPLACE FUNCTION loyalty.post_wallet_command(p_tenant TEXT, p_wallet TEXT, p_command JSONB)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    v_key TEXT := p_command->>'idempotency_key';
    v_tx TEXT := p_command->>'tx_id';
    v_kind TEXT;
    v_request JSONB := jsonb_build_object('wallet_id', p_wallet, 'command', p_command - 'step' - 'tx_time');
    v_prior JSONB;
    v_step JSONB;
    v_debt_before BIGINT;
    v_shortfall BIGINT;
    v_seq BIGINT;
    v_net BIGINT;
    v_record JSONB;
    v_campaign TEXT := p_command->>'campaign_id';
    v_lot TEXT;
    v_shards INT;
    v_now TIMESTAMPTZ := statement_timestamp();
BEGIN
    IF loyalty.current_tenant_id() IS DISTINCT FROM p_tenant THEN
        RAISE EXCEPTION 'Tenant context mismatch' USING ERRCODE = '42501';
    END IF;
    -- Never let the trace engine substitute synthetic keys for a persisted post.
    IF NULLIF(v_tx, '') IS NULL OR NULLIF(v_key, '') IS NULL THEN
        RAISE EXCEPTION 'POSTING_IDENTIFIERS_REQUIRED' USING ERRCODE = '22023';
    END IF;

    -- The key is tenant-wide, so different wallets must serialize on it too.
    PERFORM pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_tenant, v_key)::text, 0));
    SELECT request_payload INTO v_prior
      FROM loyalty.idempotency_index WHERE tenant_id = p_tenant AND idempotency_key = v_key;
    IF FOUND THEN
        IF v_prior IS DISTINCT FROM v_request THEN
            RAISE EXCEPTION 'IDEMPOTENCY_CONFLICT' USING ERRCODE = 'L0001';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM loyalty.command_result WHERE tenant_id = p_tenant AND idempotency_key = v_key
        ) THEN
            RAISE EXCEPTION 'IDEMPOTENCY_RECEIPT_EXPIRED' USING ERRCODE = 'L0002';
        END IF;
        v_step := loyalty.exec_single_command_pg(p_tenant, p_wallet, p_command);
        IF NOT (v_step->>'idempotent_replay')::boolean THEN
            RAISE EXCEPTION 'Idempotency result missing' USING ERRCODE = 'L0002';
        END IF;
        RETURN v_step;
    END IF;

    PERFORM pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_tenant, v_tx)::text, 1));
    IF EXISTS (SELECT 1 FROM loyalty.tx_lookup WHERE tenant_id = p_tenant AND tx_id = v_tx) THEN
        RAISE EXCEPTION 'DUPLICATE_TRANSACTION_ID' USING ERRCODE = 'L0003';
    END IF;
    INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id, tier_code)
        VALUES (p_tenant, p_wallet, 'prog-std', 'mem_' || p_wallet, 'GOLD')
        ON CONFLICT (tenant_id, wallet_id) DO NOTHING;
    SELECT review_debt_total INTO v_debt_before
      FROM loyalty.wallet WHERE tenant_id = p_tenant AND wallet_id = p_wallet FOR UPDATE;

    IF p_command->>'kind' IN ('Earn', 'AdminAdjust') THEN
        -- Match the execution engine's effective ID, including legacy omitted/empty IDs.
        v_lot := COALESCE(NULLIF(p_command->>'lot_id', ''),
            (CASE WHEN p_command->>'kind' = 'Earn' THEN 'lot-' ELSE 'adj-' END) || v_tx);
        -- A tenant-wide lot ID is shared across wallets; serialize its creation and validation.
        PERFORM pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_tenant, v_lot)::text, 2));
        IF p_command->>'kind' = 'AdminAdjust' AND EXISTS (
            SELECT 1 FROM loyalty.point_lot WHERE tenant_id = p_tenant AND lot_id = v_lot
               AND wallet_id <> p_wallet
        ) THEN
            RAISE EXCEPTION 'DUPLICATE_LOT_ID' USING ERRCODE = 'L0006';
        END IF;
        IF p_command->>'kind' = 'AdminAdjust' AND (p_command->>'points')::bigint < 0 AND NOT EXISTS (
            SELECT 1 FROM loyalty.point_lot WHERE tenant_id = p_tenant AND lot_id = v_lot
               AND wallet_id = p_wallet AND expires_epoch > (p_command->>'tx_time')::bigint
        ) THEN
            RAISE EXCEPTION 'LOT_NOT_FOUND' USING ERRCODE = 'L0007';
        END IF;
    END IF;

    v_step := loyalty.exec_single_command_pg(p_tenant, p_wallet, p_command);
    UPDATE loyalty.idempotency_index SET request_payload = v_request
     WHERE tenant_id = p_tenant AND idempotency_key = v_key;
    UPDATE loyalty.command_result SET created_at = v_now
     WHERE tenant_id = p_tenant AND idempotency_key = v_key;
    IF v_step->>'status' <> 'OK' THEN
        RETURN v_step;
    END IF;

    v_kind := CASE p_command->>'kind'
        WHEN 'Earn' THEN 'EARN' WHEN 'Redeem' THEN 'REDEEM'
        WHEN 'PartialReturn' THEN 'PARTIAL_RETURN' WHEN 'Clawback' THEN 'CLAWBACK'
        WHEN 'AdminAdjust' THEN 'ADJUSTMENT' WHEN 'ExpireSweep' THEN 'EXPIRE_SWEEP'
    END;
    IF v_kind = 'EARN' AND v_campaign IS NOT NULL THEN
        SELECT shard_count INTO v_shards FROM loyalty.campaign_rule
         WHERE tenant_id = p_tenant AND campaign_id = v_campaign
           AND starts_at <= to_timestamp((p_command->>'tx_time')::bigint)
           AND ends_at > to_timestamp((p_command->>'tx_time')::bigint);
        IF NOT FOUND THEN
            RAISE EXCEPTION 'CAMPAIGN_NOT_ACTIVE' USING ERRCODE = 'L0004';
        END IF;
        UPDATE loyalty.campaign_budget_shard
           SET remaining_points = remaining_points - (p_command->>'points')::bigint, updated_at = v_now
         WHERE tenant_id = p_tenant AND campaign_id = v_campaign
           AND shard_id = loyalty.compute_budget_shard(p_wallet, v_shards)
           AND remaining_points >= (p_command->>'points')::bigint;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'CAMPAIGN_BUDGET_EXHAUSTED' USING ERRCODE = 'L0005';
        END IF;
    END IF;

    v_seq := (v_step->>'wallet_seq')::bigint;
    v_shortfall := (v_step->>'review_debt_total')::bigint - COALESCE(v_debt_before, 0);
    SELECT COALESCE(SUM((item->>'delta')::bigint), 0) INTO v_net
      FROM jsonb_array_elements(v_step->'deltas') AS d(item);
    INSERT INTO loyalty.tx_lookup (tenant_id, tx_id, wallet_id, tx_kind, net_points)
        VALUES (p_tenant, v_tx, p_wallet, v_kind, v_net)
        ON CONFLICT (tenant_id, tx_id) DO NOTHING;

    INSERT INTO loyalty.ledger_tx (
        tenant_id, tx_id, wallet_id, wallet_seq, tx_kind, net_points, ref_tx_id, idempotency_key, tx_epoch,
        actor_id, approver_id, deltas, review_shortfall, adjustment_reason, created_at
    ) VALUES (
        p_tenant, v_tx, p_wallet, v_seq, v_kind, v_net, p_command->>'ref_tx_id', v_key,
        (p_command->>'tx_time')::bigint, p_command->>'actor_id', p_command->>'approver_id',
        v_step->'deltas', v_shortfall, p_command->>'adjustment_reason', v_now
    );

    UPDATE loyalty.lot_entry SET created_at = v_now
     WHERE tenant_id = p_tenant AND wallet_id = p_wallet AND tx_id = v_tx;
    INSERT INTO loyalty.lot_entry (tenant_id, entry_id, tx_id, wallet_id, lot_id, delta_points, reason, created_at)
        SELECT p_tenant, jsonb_build_array(v_tx, d.n)::text, v_tx, p_wallet, d.item->>'lot_id',
               (d.item->>'delta')::bigint, d.item->>'reason', v_now
          FROM jsonb_array_elements(v_step->'deltas') WITH ORDINALITY AS d(item, n)
         WHERE d.item->>'reason' <> 'REDEEM_FEFO';

    IF v_shortfall > 0 THEN
        INSERT INTO loyalty.review_case (tenant_id, case_id, wallet_id, source_tx_id, shortfall_points)
            VALUES (p_tenant, 'REV-' || v_tx, p_wallet, v_tx, v_shortfall);
    END IF;
    INSERT INTO loyalty.outbox (tenant_id, event_id, wallet_id, wallet_seq, event_type, payload_json)
        VALUES (p_tenant, 'tx:' || v_tx, p_wallet, v_seq, v_kind,
                jsonb_build_object('tx_id', v_tx, 'wallet_id', p_wallet, 'wallet_seq', v_seq,
                    'net_points', v_net, 'deltas', v_step->'deltas'));
    SELECT to_jsonb(t) INTO v_record
      FROM loyalty.transaction_record t WHERE tenant_id = p_tenant AND tx_id = v_tx;
    RETURN v_step || jsonb_build_object('transaction', v_record);
END
$$;

REVOKE EXECUTE ON FUNCTION loyalty.post_wallet_command(TEXT, TEXT, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION loyalty.post_wallet_command(TEXT, TEXT, JSONB) TO loyalty_app_role;

COMMIT;
