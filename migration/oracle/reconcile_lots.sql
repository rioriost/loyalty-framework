-- =============================================================================
-- Migration Step 5: Member x Program x Expiration-Month Full Reconciliation SQL
-- File: migration/oracle/reconcile_lots.sql
-- Purpose: Verifies zero discrepancies across:
--   1. Member x Program x Expiration-Month (`yukokigen_ym` / `expires_epoch`) lot balances
--   2. Member wallet `available_balance` vs legacy `t_kaiin_mst.total_point_zan`
--   3. Legacy business transaction ID (`denpyo_no`) preservation in `tx_lookup` & `idempotency_index`
--   4. Outbox watermark suppression (`wallet.outbox_watermark_seq = wallet.wallet_seq`)
-- Reference: docs/loyalty-system-design.html (Chapter 8 Cutover Acceptance Criteria)
-- =============================================================================

WITH
-- 1. Member x Program x Expiration-Month Lot Reconciliation
legacy_buckets AS (
    SELECT
        z.tenant_id,
        z.program_id,
        'w_ora_' || z.kaiin_no AS wallet_id,
        EXTRACT(EPOCH FROM z.expires_dt)::BIGINT AS expires_epoch,
        SUM(z.fuyo_point_su)::BIGINT AS legacy_initial_points,
        SUM(z.zan_point_su)::BIGINT AS legacy_remaining_points,
        SUM(z.sikko_point_su)::BIGINT AS legacy_expired_points
    FROM legacy_oracle.t_point_zan_ym z
    GROUP BY z.tenant_id, z.program_id, z.kaiin_no, EXTRACT(EPOCH FROM z.expires_dt)::BIGINT
),
horizon_buckets AS (
    SELECT
        l.tenant_id,
        w.program_id,
        l.wallet_id,
        l.expires_epoch,
        SUM(l.initial_points)::BIGINT AS horizon_initial_points,
        SUM(l.remaining_points)::BIGINT AS horizon_remaining_points,
        SUM(l.expired_points)::BIGINT AS horizon_expired_points
    FROM loyalty.point_lot l
    JOIN loyalty.wallet w
      ON w.tenant_id = l.tenant_id AND w.wallet_id = l.wallet_id
    WHERE l.wallet_id LIKE 'w_ora_%'
    GROUP BY l.tenant_id, w.program_id, l.wallet_id, l.expires_epoch
),
bucket_diff AS (
    SELECT
        COALESCE(lb.tenant_id, hb.tenant_id) AS tenant_id,
        COALESCE(lb.program_id, hb.program_id) AS program_id,
        COALESCE(lb.wallet_id, hb.wallet_id) AS wallet_id,
        COALESCE(lb.expires_epoch, hb.expires_epoch) AS expires_epoch,
        COALESCE(lb.legacy_remaining_points, -1) AS legacy_remaining_points,
        COALESCE(hb.horizon_remaining_points, -1) AS horizon_remaining_points
    FROM legacy_buckets lb
    FULL OUTER JOIN horizon_buckets hb
      ON lb.tenant_id = hb.tenant_id
     AND lb.program_id = hb.program_id
     AND lb.wallet_id = hb.wallet_id
     AND lb.expires_epoch = hb.expires_epoch
    WHERE COALESCE(lb.legacy_initial_points, -1) <> COALESCE(hb.horizon_initial_points, -1)
       OR COALESCE(lb.legacy_remaining_points, -1) <> COALESCE(hb.horizon_remaining_points, -1)
       OR COALESCE(lb.legacy_expired_points, -1) <> COALESCE(hb.horizon_expired_points, -1)
),
-- 2. Wallet Total Balance vs Master Balance (excluding flagged exception rows)
wallet_diff AS (
    SELECT
        m.tenant_id,
        m.program_id,
        'w_ora_' || m.kaiin_no AS wallet_id,
        m.total_point_zan AS legacy_master_balance,
        COALESCE(w.available_balance, -1) AS horizon_wallet_balance
    FROM legacy_oracle.t_kaiin_mst m
    LEFT JOIN loyalty.wallet w
      ON w.tenant_id = m.tenant_id
     AND w.wallet_id = 'w_ora_' || m.kaiin_no
    LEFT JOIN legacy_oracle.migration_exception_queue eq
      ON eq.tenant_id = m.tenant_id
     AND eq.program_id = m.program_id
     AND eq.kaiin_no = m.kaiin_no
    WHERE eq.exception_id IS NULL
      AND m.total_point_zan <> COALESCE(w.available_balance, -1)
),
-- 3. Legacy Business ID (`denpyo_no`) Preservation Check
missing_tx_ids AS (
    SELECT
        h.tenant_id,
        h.denpyo_no
    FROM legacy_oracle.t_point_hist h
    LEFT JOIN loyalty.tx_lookup tl
      ON tl.tenant_id = h.tenant_id AND tl.tx_id = 'ora_tx_' || h.denpyo_no
    LEFT JOIN loyalty.idempotency_index ii
      ON ii.tenant_id = h.tenant_id AND ii.idempotency_key = 'ora_idem_' || h.denpyo_no
    WHERE tl.tx_id IS NULL OR ii.idempotency_key IS NULL
),
-- 4. Outbox Watermark Suppression Check (`outbox_watermark_seq` must equal `wallet_seq` at cutover)
unsuppressed_wallets AS (
    SELECT
        w.tenant_id,
        w.wallet_id
    FROM loyalty.wallet w
    WHERE w.wallet_id LIKE 'w_ora_%'
      AND w.outbox_watermark_seq < w.wallet_seq
)
SELECT
    (SELECT COUNT(*) FROM bucket_diff)          AS bucket_discrepancy_count,
    (SELECT COUNT(*) FROM wallet_diff)          AS wallet_discrepancy_count,
    (SELECT COUNT(*) FROM missing_tx_ids)       AS missing_legacy_tx_id_count,
    (SELECT COUNT(*) FROM unsuppressed_wallets) AS unsuppressed_outbox_wallet_count,
    (
        (SELECT COUNT(*) FROM bucket_diff) +
        (SELECT COUNT(*) FROM wallet_diff) +
        (SELECT COUNT(*) FROM missing_tx_ids) +
        (SELECT COUNT(*) FROM unsuppressed_wallets)
    ) AS total_discrepancies,
    CASE
        WHEN (
            (SELECT COUNT(*) FROM bucket_diff) +
            (SELECT COUNT(*) FROM wallet_diff) +
            (SELECT COUNT(*) FROM missing_tx_ids) +
            (SELECT COUNT(*) FROM unsuppressed_wallets)
        ) = 0 THEN 'PASS_ZERO_DISCREPANCIES'
        ELSE 'FAIL_HOLD_CUTOVER'
    END AS cutover_gate_decision;
