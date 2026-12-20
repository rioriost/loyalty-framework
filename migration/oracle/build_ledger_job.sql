-- =============================================================================
-- Migration Step 4: Deterministic HorizonDB Ledger Reconstruction Job
-- File: migration/oracle/build_ledger_job.sql
-- Purpose: Reconstructs `loyalty.member`, `loyalty.wallet`, `loyalty.point_lot`,
--          `loyalty.ledger_tx`, `loyalty.lot_entry`, `loyalty.idempotency_index`,
--          `loyalty.tx_lookup`, and `loyalty.command_result`
--          from `legacy_oracle.*`.
-- Key Guarantees:
--   1. Preserves legacy business transaction IDs (`denpyo_no`) for cross-cutover
--      references and reserves their migrated idempotency keys.
--   2. Sets `wallet.outbox_watermark_seq = wallet.wallet_seq` so the Outbox
--      worker (`wallet_seq > outbox_watermark_seq`) does NOT re-send historical
--      notifications for migrated transactions.
--   3. Routes unresolvable balance discrepancies to `legacy_oracle.migration_exception_queue`
--      rather than fabricating unverified history.
-- Run against an offline target with the frozen source snapshot loaded, before
-- it accepts live commands. For example:
--   psql -X -v ON_ERROR_STOP=1 -c "SET legacy_oracle.cutover_at = '2026-12-19T00:00:00+09:00'" \
--     -f migration/oracle/build_ledger_job.sql
-- Use the actual snapshot freeze instant (not the load time) for a real cutover.
-- =============================================================================

BEGIN;

DO $$
DECLARE
    cutover_text TEXT := current_setting('legacy_oracle.cutover_at', true);
    cutover_at TIMESTAMPTZ;
BEGIN
    IF cutover_text IS NULL OR cutover_text !~
        '^[0-9]{4}-[0-9]{2}-[0-9]{2}T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](Z|[+-][0-9]{2}:[0-5][0-9])$'
    THEN
        RAISE EXCEPTION 'Set legacy_oracle.cutover_at to an ISO 8601 timestamp with seconds and an explicit offset (or Z)'
            USING ERRCODE = '22007';
    END IF;
    cutover_at := cutover_text::TIMESTAMPTZ;

    IF NOT EXISTS (SELECT 1 FROM legacy_oracle.t_kaiin_mst) THEN
        RAISE EXCEPTION 'Oracle member snapshot is empty; refusing to build the ledger';
    END IF;
    IF EXISTS (SELECT 1 FROM legacy_oracle.t_point_hist WHERE hassei_dt > cutover_at) THEN
        RAISE EXCEPTION 'Oracle history contains transactions after legacy_oracle.cutover_at';
    END IF;
END
$$;

-- Oracle stores the final usable civil day; the ledger stores the first
-- unusable instant. Keep DMS-normalized timestamps supported as before.
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM legacy_oracle.t_point_zan_ym
        WHERE oracle_inclusive_expiry_date < DATE '1970-01-01'
           OR oracle_inclusive_expiry_date >= DATE '9999-12-01'
    ) THEN
        RAISE EXCEPTION 'Oracle inclusive expiry is outside the supported JST date range';
    END IF;

    IF EXISTS (
        SELECT 1 FROM legacy_oracle.t_point_zan_ym
        WHERE oracle_inclusive_expiry_date IS NOT NULL
          AND (EXTRACT(DAY FROM oracle_inclusive_expiry_date + 1) <> 1
               OR to_char(oracle_inclusive_expiry_date, 'YYYYMM') <> yukokigen_ym
               OR (expires_dt IS NOT NULL AND expires_dt <>
                   ((oracle_inclusive_expiry_date + 1)::timestamp AT TIME ZONE INTERVAL '+09:00')))
    ) THEN
        RAISE EXCEPTION 'Oracle inclusive expiry disagrees with the expiry month or exclusive timestamp';
    END IF;
END
$$;

UPDATE legacy_oracle.t_point_zan_ym
SET expires_dt = (oracle_inclusive_expiry_date + 1)::timestamp AT TIME ZONE INTERVAL '+09:00'
WHERE expires_dt IS NULL AND oracle_inclusive_expiry_date IS NOT NULL;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM legacy_oracle.t_point_zan_ym WHERE expires_dt IS NULL OR NOT isfinite(expires_dt)) THEN
        RAISE EXCEPTION 'Oracle lot is missing a finite expiry';
    END IF;
END
$$;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- Ensure default program and extracted Oracle rule version exist
INSERT INTO loyalty.program (
    tenant_id, program_id, program_name, currency_unit, default_expiry_days
) VALUES (
    'tenant-retail-a', 'prog-retail-jp', 'A社リテール・共通ポイントプログラム', 'JPY', 365
) ON CONFLICT (tenant_id, program_id) DO NOTHING;

INSERT INTO loyalty.rule_version (
    tenant_id, rule_id, program_id, version_no,
    base_earn_rate_bps, rounding_mode, expiration_policy, rule_dsl_json, effective_from
) VALUES (
    'tenant-retail-a', 'ora_rule_retail_v1', 'prog-retail-jp', 1,
    100, 'FLOOR', 'END_OF_MONTH_PLUS_12M',
    '{"source": "LEGACY_LOYALTY.PKG_POINT_CALC", "sync_expire_chunk_limit": 50, "budget_shard_count": 128}'::jsonb,
    '2020-01-01T00:00:00+09:00'
) ON CONFLICT (tenant_id, rule_id, version_no) DO NOTHING;

-- -----------------------------------------------------------------------------
-- Step 4.1: Detect pre-existing legacy anomalies and enqueue to exception table
-- -----------------------------------------------------------------------------
INSERT INTO legacy_oracle.migration_exception_queue (
    exception_id, tenant_id, program_id, kaiin_no, denpyo_no,
    anomaly_code, expected_points, actual_points, variance_points, detail_json
)
SELECT
    'exc_bal_' || m.tenant_id || '_' || m.kaiin_no AS exception_id,
    m.tenant_id,
    m.program_id,
    m.kaiin_no,
    NULL AS denpyo_no,
    'MANUAL_PATCH_NO_HIST' AS anomaly_code,
    COALESCE(z.sum_zan_points, 0) AS expected_points,
    m.total_point_zan AS actual_points,
    m.total_point_zan - COALESCE(z.sum_zan_points, 0) AS variance_points,
    jsonb_build_object(
        'kaiin_no', m.kaiin_no,
        'master_balance', m.total_point_zan,
        'lot_bucket_sum', COALESCE(z.sum_zan_points, 0),
        'last_upd_scn', m.last_upd_scn
    ) AS detail_json
FROM legacy_oracle.t_kaiin_mst m
LEFT JOIN (
    SELECT tenant_id, program_id, kaiin_no, SUM(zan_point_su) AS sum_zan_points
    FROM legacy_oracle.t_point_zan_ym
    GROUP BY tenant_id, program_id, kaiin_no
) z ON z.tenant_id = m.tenant_id AND z.program_id = m.program_id AND z.kaiin_no = m.kaiin_no
WHERE m.total_point_zan <> COALESCE(z.sum_zan_points, 0)
ON CONFLICT (exception_id) DO NOTHING;

-- -----------------------------------------------------------------------------
-- Step 4.2: Populate `loyalty.member` (Pseudonymous ID only, zero PII)
-- -----------------------------------------------------------------------------
INSERT INTO loyalty.member (
    tenant_id, member_pseudo_id, status, joined_at
)
SELECT
    m.tenant_id,
    'mem_' || substr(encode(hmac(m.tenant_id || ':' || m.kaiin_no, 'horizondb-migration-salt-v1', 'sha256'), 'hex'), 1, 12) AS member_pseudo_id,
    CASE m.kaiin_status
        WHEN '01' THEN 'ACTIVE'
        WHEN '02' THEN 'SUSPENDED'
        ELSE 'WITHDRAWN_SHREDDED'
    END AS status,
    m.nyukai_dt
FROM legacy_oracle.t_kaiin_mst m
ON CONFLICT (tenant_id, member_pseudo_id) DO NOTHING;

-- -----------------------------------------------------------------------------
-- Step 4.3: Reconstruct `loyalty.point_lot` from `legacy_oracle.t_point_zan_ym`.
-- Historical grants are authoritative even if they differ from a new award
-- calculated with PKG_POINT_CALC (for example, a prior manual correction).
-- -----------------------------------------------------------------------------
INSERT INTO loyalty.point_lot (
    tenant_id,
    lot_id,
    wallet_id,
    source_tx_id,
    earned_epoch,
    expires_epoch,
    initial_points,
    remaining_points,
    expired_points,
    clawed_back_points,
    created_at
)
SELECT
    z.tenant_id,
    'ora_lot_' || z.kaiin_no || '_' || z.yukokigen_ym || '_' || z.source_denpyo_no AS lot_id,
    'w_ora_' || z.kaiin_no AS wallet_id,
    'ora_tx_' || z.source_denpyo_no AS source_tx_id,
    EXTRACT(EPOCH FROM z.earned_dt)::BIGINT AS earned_epoch,
    EXTRACT(EPOCH FROM z.expires_dt)::BIGINT AS expires_epoch,
    z.fuyo_point_su AS initial_points,
    z.zan_point_su AS remaining_points,
    z.sikko_point_su AS expired_points,
    z.torikesi_point_su AS clawed_back_points,
    z.earned_dt AS created_at
FROM legacy_oracle.t_point_zan_ym z
ON CONFLICT (tenant_id, lot_id) DO UPDATE
SET remaining_points   = EXCLUDED.remaining_points,
    expired_points     = EXCLUDED.expired_points,
    clawed_back_points = EXCLUDED.clawed_back_points;

-- -----------------------------------------------------------------------------
-- Step 4.4: Reconstruct `loyalty.ledger_tx`, `loyalty.lot_entry`,
--           `loyalty.idempotency_index`, `loyalty.tx_lookup`, and `loyalty.command_result`
--           preserving legacy business slip IDs (`denpyo_no`).
-- -----------------------------------------------------------------------------
WITH ordered_hist AS (
    SELECT
        h.*,
        'w_ora_' || h.kaiin_no AS wallet_id,
        'ora_tx_' || h.denpyo_no AS tx_id,
        'ora_idem_' || h.denpyo_no AS idempotency_key,
        CASE WHEN h.moto_denpyo_no IS NOT NULL THEN 'ora_tx_' || h.moto_denpyo_no ELSE NULL END AS ref_tx_id,
        CASE h.torihiki_kbn
            WHEN '10' THEN 'EARN'
            WHEN '20' THEN 'REDEEM'
            WHEN '31' THEN 'PARTIAL_RETURN'
            WHEN '32' THEN 'CLAWBACK'
            WHEN '90' THEN 'EXPIRE_SWEEP'
            ELSE 'ADJUSTMENT'
        END AS tx_kind,
        CASE h.torihiki_kbn
            WHEN '10' THEN 'EARN'
            WHEN '20' THEN 'REDEEM_FEFO'
            WHEN '31' THEN 'RETURN_RESTORE'
            WHEN '32' THEN 'CLAWBACK_UNUSED'
            WHEN '90' THEN 'EXPIRE_SWEEP'
            ELSE 'ADMIN_ADJUST'
        END AS delta_reason,
        ROW_NUMBER() OVER (
            PARTITION BY h.tenant_id, h.program_id, h.kaiin_no
            ORDER BY h.hassei_dt ASC, h.hist_seq ASC
        ) AS wallet_seq
    FROM legacy_oracle.t_point_hist h
)
INSERT INTO loyalty.ledger_tx (
    tenant_id, tx_id, wallet_id, wallet_seq, tx_kind, net_points,
    ref_tx_id, idempotency_key, tx_epoch, actor_id, approver_id, created_at
)
SELECT
    oh.tenant_id,
    oh.tx_id,
    oh.wallet_id,
    oh.wallet_seq,
    oh.tx_kind,
    oh.point_su,
    oh.ref_tx_id,
    oh.idempotency_key,
    EXTRACT(EPOCH FROM oh.hassei_dt)::BIGINT AS tx_epoch,
    'AZURE_DMS_MIGRATION' AS actor_id,
    NULL AS approver_id,
    oh.hassei_dt AS created_at
FROM ordered_hist oh
ON CONFLICT (tenant_id, tx_id, created_at) DO NOTHING;

WITH pre_cutover_returns AS (
    SELECT
        tenant_id,
        program_id,
        moto_denpyo_no,
        SUM(ABS(point_su))::BIGINT AS returned_points
    FROM legacy_oracle.t_point_hist
    WHERE torihiki_kbn = '31'
      AND moto_denpyo_no IS NOT NULL
    GROUP BY tenant_id, program_id, moto_denpyo_no
),
ordered_hist AS (
    SELECT
        h.*,
        'w_ora_' || h.kaiin_no AS wallet_id,
        'ora_tx_' || h.denpyo_no AS tx_id,
        'ora_entry_' || h.denpyo_no || '_1' AS entry_id,
        COALESCE(
            h.target_lot_key,
            'ora_lot_' || h.kaiin_no || '_' || COALESCE(h.yukokigen_ym, '999912') || '_' || h.denpyo_no
        ) AS lot_id,
        CASE h.torihiki_kbn
            WHEN '10' THEN 'EARN'
            WHEN '20' THEN 'REDEEM_FEFO'
            WHEN '31' THEN 'RETURN_RESTORE'
            WHEN '32' THEN 'CLAWBACK_UNUSED'
            WHEN '90' THEN 'EXPIRE_SWEEP'
            ELSE 'ADMIN_ADJUST'
        END AS delta_reason
    FROM legacy_oracle.t_point_hist h
)
INSERT INTO loyalty.lot_entry (
    tenant_id, entry_id, tx_id, wallet_id, lot_id, delta_points,
    reason, returnable_remaining, alloc_seq, created_at
)
SELECT
    oh.tenant_id,
    oh.entry_id,
    oh.tx_id,
    oh.wallet_id,
    oh.lot_id,
    oh.point_su AS delta_points,
    oh.delta_reason AS reason,
    CASE
        WHEN oh.torihiki_kbn = '20'
            THEN GREATEST(ABS(oh.point_su) - COALESCE(ret.returned_points, 0), 0)
        ELSE 0
    END AS returnable_remaining,
    1 AS alloc_seq,
    oh.hassei_dt AS created_at
FROM ordered_hist oh
LEFT JOIN pre_cutover_returns ret
    ON ret.tenant_id = oh.tenant_id
   AND ret.program_id = oh.program_id
   AND ret.moto_denpyo_no = oh.denpyo_no
ON CONFLICT (tenant_id, entry_id, created_at) DO NOTHING;

-- Keep request_payload NULL: these staged outcomes are not original requests.
-- loyalty.post_wallet_command rejects a retry on a migrated key with
-- IDEMPOTENCY_CONFLICT. Successful legacy replay requires importing the exact
-- canonical requests and verifying replay through that function. Do not infer
-- requests from slip amounts or use the trace helper to bypass the check.
-- The transaction lookup and allocation entries support cross-cutover returns
-- for the staged single-lot redemptions. Real multi-lot redemptions and prior
-- returns require the original per-lot allocations/order and remaining capacity.
INSERT INTO loyalty.idempotency_index (
    tenant_id, idempotency_key, wallet_id, tx_id, status_code, created_at
)
SELECT
    h.tenant_id,
    'ora_idem_' || h.denpyo_no AS idempotency_key,
    'w_ora_' || h.kaiin_no AS wallet_id,
    'ora_tx_' || h.denpyo_no AS tx_id,
    200 AS status_code,
    h.hassei_dt AS created_at
FROM legacy_oracle.t_point_hist h
ON CONFLICT (tenant_id, idempotency_key) DO NOTHING;

INSERT INTO loyalty.tx_lookup (
    tenant_id, tx_id, wallet_id, tx_kind, target_lot_id, net_points, created_at
)
SELECT
    h.tenant_id,
    'ora_tx_' || h.denpyo_no AS tx_id,
    'w_ora_' || h.kaiin_no AS wallet_id,
    CASE h.torihiki_kbn
        WHEN '10' THEN 'EARN'
        WHEN '20' THEN 'REDEEM'
        WHEN '31' THEN 'PARTIAL_RETURN'
        WHEN '32' THEN 'CLAWBACK'
        WHEN '90' THEN 'EXPIRE_SWEEP'
        ELSE 'ADJUSTMENT'
    END AS tx_kind,
    h.target_lot_key AS target_lot_id,
    h.point_su AS net_points,
    h.hassei_dt AS created_at
FROM legacy_oracle.t_point_hist h
ON CONFLICT (tenant_id, tx_id) DO NOTHING;

INSERT INTO loyalty.command_result (
    tenant_id, idempotency_key, wallet_id, tx_id, status_code, response_json, created_at
)
SELECT
    h.tenant_id,
    'ora_idem_' || h.denpyo_no AS idempotency_key,
    'w_ora_' || h.kaiin_no AS wallet_id,
    'ora_tx_' || h.denpyo_no AS tx_id,
    200 AS status_code,
    jsonb_build_object(
        'status', 'OK',
        'idempotent_replay', true,
        'migrated_from_oracle', true,
        'legacy_denpyo_no', h.denpyo_no,
        'wallet_id', 'w_ora_' || h.kaiin_no,
        'net_points', h.point_su
    ) AS response_json,
    h.hassei_dt AS created_at
FROM legacy_oracle.t_point_hist h
ON CONFLICT (tenant_id, idempotency_key, created_at) DO NOTHING;

-- -----------------------------------------------------------------------------
-- Step 4.5: Reconstruct `loyalty.wallet` with CRITICAL Outbox Watermark Suppression
--           `outbox_watermark_seq = wallet_seq` prevents re-sending historical notifications!
-- -----------------------------------------------------------------------------
WITH lot_sums AS (
    SELECT
        tenant_id,
        wallet_id,
        COALESCE(SUM(remaining_points), 0) AS available_balance
    FROM loyalty.point_lot
    WHERE remaining_points > 0
      AND expires_epoch > EXTRACT(EPOCH FROM current_setting('legacy_oracle.cutover_at')::TIMESTAMPTZ)
    GROUP BY tenant_id, wallet_id
),
seq_max AS (
    SELECT
        tenant_id,
        wallet_id,
        COALESCE(MAX(wallet_seq), 0) AS max_seq
    FROM loyalty.ledger_tx
    GROUP BY tenant_id, wallet_id
)
INSERT INTO loyalty.wallet (
    tenant_id,
    wallet_id,
    program_id,
    member_pseudo_id,
    tier_code,
    available_balance,
    pending_balance,
    review_debt_total,
    wallet_seq,
    outbox_watermark_seq,
    updated_at
)
SELECT
    m.tenant_id,
    'w_ora_' || m.kaiin_no AS wallet_id,
    m.program_id,
    'mem_' || substr(encode(hmac(m.tenant_id || ':' || m.kaiin_no, 'horizondb-migration-salt-v1', 'sha256'), 'hex'), 1, 12) AS member_pseudo_id,
    CASE m.rank_cd
        WHEN '04' THEN 'PLATINUM'
        WHEN '03' THEN 'GOLD'
        WHEN '02' THEN 'SILVER'
        ELSE 'REGULAR'
    END AS tier_code,
    COALESCE(ls.available_balance, 0) AS available_balance,
    m.hold_point_zan AS pending_balance,
    0 AS review_debt_total,
    COALESCE(sm.max_seq, 0) AS wallet_seq,
    COALESCE(sm.max_seq, 0) AS outbox_watermark_seq, -- Suppresses all migrated events <= max_seq!
    now() AS updated_at
FROM legacy_oracle.t_kaiin_mst m
LEFT JOIN lot_sums ls
    ON ls.tenant_id = m.tenant_id AND ls.wallet_id = 'w_ora_' || m.kaiin_no
LEFT JOIN seq_max sm
    ON sm.tenant_id = m.tenant_id AND sm.wallet_id = 'w_ora_' || m.kaiin_no
ON CONFLICT (tenant_id, wallet_id) DO UPDATE
SET available_balance    = EXCLUDED.available_balance,
    pending_balance      = EXCLUDED.pending_balance,
    wallet_seq           = EXCLUDED.wallet_seq,
    outbox_watermark_seq = EXCLUDED.outbox_watermark_seq,
    updated_at           = now();

COMMIT;
