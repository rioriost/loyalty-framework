-- =============================================================================
-- File: infra/fabric/apply_fabric_staging.sql
-- Target: Azure HorizonDB (PostgreSQL 17 Compatible)
-- Contract: contracts/sql-contract.sql (Section 5: fabric_sync.member_tier_staging)
-- Description:
--   Idempotent stored procedure / function `fabric_sync.apply_member_tier_staging`
--   that merges computed membership tiers and fraud risk scores from
--   `fabric_sync.member_tier_staging` back into `loyalty.wallet.tier_code`
--   (and annotates open `loyalty.review_case` rows with Fabric risk telemetry).
-- =============================================================================

CREATE SCHEMA IF NOT EXISTS fabric_sync;

-- Batch execution ledger to guarantee strict idempotency on repeated Copy Job retries
CREATE TABLE IF NOT EXISTS fabric_sync.batch_execution_log (
    tenant_id                  TEXT NOT NULL,
    fabric_batch_id            TEXT NOT NULL,
    wallets_evaluated          INT  NOT NULL DEFAULT 0,
    wallets_tier_updated       INT  NOT NULL DEFAULT 0,
    review_cases_enriched      INT  NOT NULL DEFAULT 0,
    applied_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, fabric_batch_id)
);

-- =============================================================================
-- Function: fabric_sync.apply_member_tier_staging(p_tenant_id TEXT, p_fabric_batch_id TEXT)
-- Guarantees:
--   1. Fail-closed tenant validation (`p_tenant_id` and `p_fabric_batch_id` required).
--   2. Sets `SET LOCAL app.tenant_id` so SharedRls mode policies are satisfied.
--   3. Locks target `loyalty.wallet` rows in deterministic `wallet_id ASC` order
--      to prevent deadlocks with concurrent OLTP `/v1/earns` or `/v1/redemptions`.
--   4. Idempotent: only updates `loyalty.wallet.tier_code` when `tier_code`
--      actually changes (`IS DISTINCT FROM`), and records `(tenant_id, fabric_batch_id)`
--      in `fabric_sync.batch_execution_log`. Re-invoking with the same batch ID
--      returns the cached result with `idempotent_replay = true`.
-- =============================================================================
CREATE OR REPLACE FUNCTION fabric_sync.apply_member_tier_staging(
    p_tenant_id TEXT,
    p_fabric_batch_id TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    v_existing_log       fabric_sync.batch_execution_log%ROWTYPE;
    v_wallets_evaluated  INT := 0;
    v_wallets_updated    INT := 0;
    v_cases_enriched     INT := 0;
BEGIN
    IF NULLIF(btrim(p_tenant_id), '') IS NULL THEN
        RAISE EXCEPTION 'fabric_sync.apply_member_tier_staging: p_tenant_id must not be null or empty'
            USING ERRCODE = '22023';
    END IF;

    IF NULLIF(btrim(p_fabric_batch_id), '') IS NULL THEN
        RAISE EXCEPTION 'fabric_sync.apply_member_tier_staging: p_fabric_batch_id must not be null or empty'
            USING ERRCODE = '22023';
    END IF;

    -- Bind tenant context for SharedRls FORCE ROW LEVEL SECURITY compatibility
    PERFORM set_config('app.tenant_id', p_tenant_id, true);

    -- Check if this (tenant_id, fabric_batch_id) was already applied
    SELECT *
      INTO v_existing_log
      FROM fabric_sync.batch_execution_log
     WHERE tenant_id = p_tenant_id
       AND fabric_batch_id = p_fabric_batch_id;

    IF FOUND THEN
        RETURN jsonb_build_object(
            'status', 'OK',
            'idempotent_replay', true,
            'tenant_id', p_tenant_id,
            'fabric_batch_id', p_fabric_batch_id,
            'wallets_evaluated', v_existing_log.wallets_evaluated,
            'wallets_tier_updated', v_existing_log.wallets_tier_updated,
            'review_cases_enriched', v_existing_log.review_cases_enriched,
            'applied_at', v_existing_log.applied_at
        );
    END IF;

    -- Validate that staged tier codes belong to the domain contract enum
    IF EXISTS (
        SELECT 1
          FROM fabric_sync.member_tier_staging s
         WHERE s.tenant_id = p_tenant_id
           AND s.fabric_batch_id = p_fabric_batch_id
           AND s.computed_tier_code NOT IN ('REGULAR', 'SILVER', 'GOLD', 'PLATINUM')
    ) THEN
        RAISE EXCEPTION 'fabric_sync.apply_member_tier_staging: invalid computed_tier_code in batch %', p_fabric_batch_id
            USING ERRCODE = '23514';
    END IF;

    SELECT COUNT(*)::INT
      INTO v_wallets_evaluated
      FROM fabric_sync.member_tier_staging s
     WHERE s.tenant_id = p_tenant_id
       AND s.fabric_batch_id = p_fabric_batch_id;

    -- Lock target wallets in deterministic (tenant_id, wallet_id ASC) order
    -- and update only rows where tier_code actually changed
    WITH locked_targets AS (
        SELECT w.tenant_id,
               w.wallet_id,
               s.computed_tier_code
          FROM loyalty.wallet w
          JOIN fabric_sync.member_tier_staging s
            ON s.tenant_id = w.tenant_id
           AND s.wallet_id = w.wallet_id
         WHERE w.tenant_id = p_tenant_id
           AND s.fabric_batch_id = p_fabric_batch_id
           AND w.tier_code IS DISTINCT FROM s.computed_tier_code
         ORDER BY w.tenant_id ASC, w.wallet_id ASC
           FOR UPDATE OF w
    ),
    updated_wallets AS (
        UPDATE loyalty.wallet w
           SET tier_code = lt.computed_tier_code,
               updated_at = now()
          FROM locked_targets lt
         WHERE w.tenant_id = lt.tenant_id
           AND w.wallet_id = lt.wallet_id
        RETURNING w.wallet_id
    )
    SELECT COUNT(*)::INT
      INTO v_wallets_updated
      FROM updated_wallets;

    -- Enrich open Clawback review cases with latest Fabric fraud_risk_score when ai_risk_summary is unset
    WITH updated_cases AS (
        UPDATE loyalty.review_case rc
           SET ai_risk_summary = format(
                   '[Fabric OneLake Risk Sync batch=%s] fraud_risk_score=%s/100.00 (shortfall=%s pt)',
                   p_fabric_batch_id,
                   to_char(s.fraud_risk_score, 'FM990.00'),
                   rc.shortfall_points
               )
          FROM fabric_sync.member_tier_staging s
         WHERE rc.tenant_id = p_tenant_id
           AND s.tenant_id = rc.tenant_id
           AND s.wallet_id = rc.wallet_id
           AND s.fabric_batch_id = p_fabric_batch_id
           AND rc.status = 'OPEN'
           AND rc.ai_risk_summary IS NULL
        RETURNING rc.case_id
    )
    SELECT COUNT(*)::INT
      INTO v_cases_enriched
      FROM updated_cases;

    INSERT INTO fabric_sync.batch_execution_log (
        tenant_id,
        fabric_batch_id,
        wallets_evaluated,
        wallets_tier_updated,
        review_cases_enriched,
        applied_at
    ) VALUES (
        p_tenant_id,
        p_fabric_batch_id,
        v_wallets_evaluated,
        v_wallets_updated,
        v_cases_enriched,
        now()
    );

    RETURN jsonb_build_object(
        'status', 'OK',
        'idempotent_replay', false,
        'tenant_id', p_tenant_id,
        'fabric_batch_id', p_fabric_batch_id,
        'wallets_evaluated', v_wallets_evaluated,
        'wallets_tier_updated', v_wallets_updated,
        'review_cases_enriched', v_cases_enriched,
        'applied_at', now()
    );
END;
$$;
