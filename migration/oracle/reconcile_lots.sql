-- =============================================================================
-- Migration Step 5: Member x Program x Expiration-Month Full Reconciliation SQL
-- File: migration/oracle/reconcile_lots.sql
-- Purpose: Verifies zero discrepancies across:
--   1. Member x Program x Expiration-Month (`yukokigen_ym` / `expires_epoch`) lot balances
--   2. Member wallet `available_balance` vs legacy `t_kaiin_mst.total_point_zan`
--   3. Legacy business transaction ID (`denpyo_no`) preservation for the right
--      wallet and transaction in `tx_lookup` & `idempotency_index`, in both directions.
--      For the frozen cutover snapshot only, treat `ora_tx_` transaction IDs and
--      `ora_idem_` idempotency keys as migration-owned. Native posting does not
--      enforce this convention, so any unmatched prefix collision holds cutover.
--   4. Outbox watermark suppression (`wallet.outbox_watermark_seq = wallet.wallet_seq`)
--   5. A nonempty member snapshot with no unresolved migration exceptions
--   6. Required source rows and return references exist; zero-activity members
--      need no lots/history. A SQL PASS does not prove extract completeness:
--      verify source counts/control totals against the authoritative final SCN.
--   7. Individual lot identities, source transactions, expiry and balances
--      match even when multiple lots contribute to the same expiration bucket.
-- Reference: docs/loyalty-system-design.html (Chapter 8 Cutover Acceptance Criteria)
-- =============================================================================

WITH
-- 1. Reconcile both physical migrated lots and member/program/expiration sums.
legacy_lot_rows AS (
    SELECT
        z.tenant_id,
        z.program_id,
        'w_ora_' || z.kaiin_no AS wallet_id,
        EXTRACT(EPOCH FROM z.expires_dt)::BIGINT AS expires_epoch,
        'ora_lot_' || z.kaiin_no || '_' || z.yukokigen_ym || '_' || z.source_denpyo_no AS lot_id,
        'ora_tx_' || z.source_denpyo_no AS source_tx_id,
        z.fuyo_point_su AS initial_points,
        z.zan_point_su AS remaining_points,
        z.sikko_point_su AS expired_points,
        z.torikesi_point_su AS clawed_back_points
    FROM legacy_oracle.t_point_zan_ym z
),
target_lot_rows AS (
    SELECT
        l.tenant_id,
        w.program_id,
        l.wallet_id,
        l.expires_epoch,
        l.lot_id,
        l.source_tx_id,
        l.initial_points,
        l.remaining_points,
        l.expired_points,
        l.clawed_back_points
    FROM loyalty.point_lot l
    -- A migrated lot with no wallet must still appear as target-only.
    LEFT JOIN loyalty.wallet w
      ON w.tenant_id = l.tenant_id AND w.wallet_id = l.wallet_id
    WHERE starts_with(l.wallet_id, 'w_ora_')
),
lot_diff AS (
    SELECT 1
    FROM legacy_lot_rows l
    FULL OUTER JOIN target_lot_rows t
      ON l.tenant_id = t.tenant_id
     AND l.program_id = t.program_id
     AND l.wallet_id = t.wallet_id
     AND l.lot_id = t.lot_id
     AND l.source_tx_id = t.source_tx_id
    WHERE l.lot_id IS NULL OR t.lot_id IS NULL
       OR (l.expires_epoch, l.initial_points, l.remaining_points, l.expired_points, l.clawed_back_points)
          IS DISTINCT FROM
          (t.expires_epoch, t.initial_points, t.remaining_points, t.expired_points, t.clawed_back_points)
),
legacy_buckets AS (
    SELECT tenant_id, program_id, wallet_id, expires_epoch,
           SUM(initial_points)::BIGINT AS legacy_initial_points,
           SUM(remaining_points)::BIGINT AS legacy_remaining_points,
           SUM(expired_points)::BIGINT AS legacy_expired_points
    FROM legacy_lot_rows
    GROUP BY tenant_id, program_id, wallet_id, expires_epoch
),
horizon_buckets AS (
    SELECT tenant_id, program_id, wallet_id, expires_epoch,
           SUM(initial_points)::BIGINT AS horizon_initial_points,
           SUM(remaining_points)::BIGINT AS horizon_remaining_points,
           SUM(expired_points)::BIGINT AS horizon_expired_points
    FROM target_lot_rows
    GROUP BY tenant_id, program_id, wallet_id, expires_epoch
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
-- 2. Compare all migrated wallets, including members with queued exceptions.
legacy_wallets AS (
    SELECT tenant_id, program_id, 'w_ora_' || kaiin_no AS wallet_id,
           total_point_zan, hold_point_zan
      FROM legacy_oracle.t_kaiin_mst
),
horizon_wallets AS (
    SELECT tenant_id, program_id, wallet_id, available_balance, pending_balance,
           outbox_watermark_seq, wallet_seq
      FROM loyalty.wallet
     WHERE starts_with(wallet_id, 'w_ora_')
),
wallet_diff AS (
    SELECT wallet_id
      FROM legacy_wallets m
      FULL OUTER JOIN horizon_wallets w USING (tenant_id, program_id, wallet_id)
     WHERE m.total_point_zan IS DISTINCT FROM w.available_balance
        OR m.hold_point_zan IS DISTINCT FROM w.pending_balance
),
-- 3. Legacy Business ID (`denpyo_no`) Preservation Check
legacy_tx_ids AS (
    SELECT tenant_id, denpyo_no, 'w_ora_' || kaiin_no AS wallet_id,
           'ora_tx_' || denpyo_no AS tx_id, 'ora_idem_' || denpyo_no AS idempotency_key
    FROM legacy_oracle.t_point_hist
),
missing_tx_ids AS (
    SELECT
        h.tenant_id,
        h.denpyo_no
    FROM legacy_tx_ids h
    LEFT JOIN loyalty.tx_lookup tl
      ON (tl.tenant_id, tl.tx_id, tl.wallet_id) = (h.tenant_id, h.tx_id, h.wallet_id)
    LEFT JOIN loyalty.idempotency_index ii
      ON (ii.tenant_id, ii.idempotency_key, ii.wallet_id, ii.tx_id) =
         (h.tenant_id, h.idempotency_key, h.wallet_id, h.tx_id)
    WHERE tl.tx_id IS NULL OR ii.idempotency_key IS NULL
),
unexpected_tx_ids AS (
    SELECT 1
    FROM loyalty.tx_lookup tl
    WHERE starts_with(tl.tx_id, 'ora_tx_')
      AND NOT EXISTS (
        SELECT 1 FROM legacy_tx_ids h
        WHERE (tl.tenant_id, tl.tx_id, tl.wallet_id) = (h.tenant_id, h.tx_id, h.wallet_id)
      )
    UNION ALL
    SELECT 1
    FROM loyalty.idempotency_index ii
    WHERE (starts_with(ii.idempotency_key, 'ora_idem_') OR starts_with(ii.tx_id, 'ora_tx_'))
      AND NOT EXISTS (
        SELECT 1 FROM legacy_tx_ids h
        WHERE (ii.tenant_id, ii.idempotency_key, ii.wallet_id, ii.tx_id) =
              (h.tenant_id, h.idempotency_key, h.wallet_id, h.tx_id)
      )
),
-- 4. Outbox Watermark Suppression Check (`outbox_watermark_seq` must equal `wallet_seq` at cutover)
unsuppressed_wallets AS (
    SELECT
        w.tenant_id,
        w.wallet_id
    FROM horizon_wallets w
    WHERE w.outbox_watermark_seq IS DISTINCT FROM w.wallet_seq
),
-- 5. A matching balance cannot substitute for the source records needed to
--    trace a lot or safely return a redemption.
source_input_gaps AS (
    SELECT 1
    FROM legacy_oracle.t_point_zan_ym z
    WHERE NOT EXISTS (
        SELECT 1 FROM legacy_oracle.t_point_hist h
        WHERE (h.tenant_id, h.program_id, h.kaiin_no, h.denpyo_no) =
              (z.tenant_id, z.program_id, z.kaiin_no, z.source_denpyo_no)
    )
    UNION ALL
    SELECT 1
    FROM legacy_oracle.t_point_hist h
    WHERE NOT EXISTS (
        SELECT 1 FROM legacy_oracle.t_kaiin_mst m
        WHERE (m.tenant_id, m.program_id, m.kaiin_no) = (h.tenant_id, h.program_id, h.kaiin_no)
    )
    OR (h.torihiki_kbn = '20' AND NOT EXISTS (
        SELECT 1 FROM legacy_oracle.t_point_zan_ym z
        WHERE (z.tenant_id, z.program_id, z.kaiin_no) = (h.tenant_id, h.program_id, h.kaiin_no)
          AND h.target_lot_key = 'ora_lot_' || z.kaiin_no || '_' || z.yukokigen_ym || '_' || z.source_denpyo_no
    ))
    OR (h.torihiki_kbn = '31' AND NOT EXISTS (
        SELECT 1 FROM legacy_oracle.t_point_hist original
        WHERE (original.tenant_id, original.program_id, original.kaiin_no, original.denpyo_no) =
              (h.tenant_id, h.program_id, h.kaiin_no, h.moto_denpyo_no)
          AND original.torihiki_kbn = '20'
    ))
),
checks AS (
    SELECT
        (SELECT COUNT(*) FROM lot_diff) AS lot_discrepancy_count,
        (SELECT COUNT(*) FROM bucket_diff) AS bucket_discrepancy_count,
        (SELECT COUNT(*) FROM wallet_diff) AS wallet_discrepancy_count,
        (SELECT COUNT(*) FROM missing_tx_ids) AS missing_legacy_tx_id_count,
        (SELECT COUNT(*) FROM unexpected_tx_ids) AS unexpected_legacy_tx_id_count,
        (SELECT COUNT(*) FROM unsuppressed_wallets) AS unsuppressed_outbox_wallet_count,
        (SELECT COUNT(*) FROM legacy_oracle.migration_exception_queue) AS unresolved_exception_count,
        (SELECT COUNT(*) FROM legacy_wallets) AS source_member_count,
        (SELECT COUNT(*) FROM source_input_gaps) AS source_input_gap_count
),
totals AS (
    SELECT *,
        lot_discrepancy_count + bucket_discrepancy_count + wallet_discrepancy_count + missing_legacy_tx_id_count
        + unexpected_legacy_tx_id_count + unsuppressed_outbox_wallet_count + unresolved_exception_count
        + source_input_gap_count
        + CASE WHEN source_member_count = 0 THEN 1 ELSE 0 END AS total_discrepancies
    FROM checks
)
SELECT
    bucket_discrepancy_count, wallet_discrepancy_count, missing_legacy_tx_id_count,
    unsuppressed_outbox_wallet_count, total_discrepancies,
    CASE WHEN total_discrepancies = 0 THEN 'PASS_ZERO_DISCREPANCIES'
         ELSE 'FAIL_HOLD_CUTOVER' END AS cutover_gate_decision,
    unresolved_exception_count, source_member_count, source_input_gap_count, lot_discrepancy_count,
    unexpected_legacy_tx_id_count
FROM totals;
