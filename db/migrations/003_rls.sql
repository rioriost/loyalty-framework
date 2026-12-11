-- =============================================================================
-- Migration 003: Selectable Shared Cluster + Fail-Closed RLS & Worker Discovery
-- Target: Azure HorizonDB (PostgreSQL 17 Compatible)
-- Contract Reference: contracts/sql-contract.sql (Section 6) & Design Doc Ch. 7
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Least-Privilege Database Roles (NOBYPASSRLS enforced)
-- -----------------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'loyalty_app_role') THEN
        CREATE ROLE loyalty_app_role NOLOGIN NOBYPASSRLS;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'loyalty_cs_operator') THEN
        CREATE ROLE loyalty_cs_operator NOLOGIN NOBYPASSRLS;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'loyalty_priv_audit') THEN
        CREATE ROLE loyalty_priv_audit NOLOGIN NOBYPASSRLS;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'loyalty_worker_role') THEN
        CREATE ROLE loyalty_worker_role NOLOGIN NOBYPASSRLS;
    END IF;
END
$$;

GRANT USAGE ON SCHEMA loyalty, pii_vault, fabric_sync TO loyalty_app_role;
GRANT USAGE ON SCHEMA control_plane TO loyalty_app_role;
GRANT USAGE ON SCHEMA loyalty, pii_vault TO loyalty_cs_operator, loyalty_priv_audit;
GRANT USAGE ON SCHEMA loyalty, fabric_sync TO loyalty_worker_role;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA loyalty TO loyalty_app_role;
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA fabric_sync TO loyalty_app_role;
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA control_plane TO loyalty_app_role;
GRANT SELECT ON ALL TABLES IN SCHEMA loyalty TO loyalty_cs_operator, loyalty_priv_audit;
GRANT UPDATE (status) ON TABLE loyalty.member TO loyalty_priv_audit;
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA loyalty TO loyalty_worker_role;

-- -----------------------------------------------------------------------------
-- 2. Fail-Closed Tenant Context Resolver
-- Returns NULL when 'app.tenant_id' is unset or empty string ''.
-- Because NULL = tenant_id evaluates to UNKNOWN (falsy in WHERE/USING/WITH CHECK),
-- any query without an explicit SET LOCAL app.tenant_id = '<tenant>' returns 0 rows
-- and rejects all writes.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION loyalty.current_tenant_id()
RETURNS TEXT
LANGUAGE sql
STABLE
PARALLEL SAFE
AS $$
    SELECT NULLIF(current_setting('app.tenant_id', true), '');
$$;

GRANT EXECUTE ON FUNCTION loyalty.current_tenant_id()
    TO loyalty_app_role, loyalty_cs_operator, loyalty_priv_audit, loyalty_worker_role;

-- -----------------------------------------------------------------------------
-- 3. Enable & FORCE Row Level Security Across All Tenant-Scoped Tables
-- -----------------------------------------------------------------------------
-- 3.1 loyalty.program
ALTER TABLE loyalty.program ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.program FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_program ON loyalty.program;
CREATE POLICY rls_tenant_isolation_program ON loyalty.program
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.2 loyalty.rule_version
ALTER TABLE loyalty.rule_version ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.rule_version FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_rule_version ON loyalty.rule_version;
CREATE POLICY rls_tenant_isolation_rule_version ON loyalty.rule_version
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.3 loyalty.membership_tier
ALTER TABLE loyalty.membership_tier ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.membership_tier FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_membership_tier ON loyalty.membership_tier;
CREATE POLICY rls_tenant_isolation_membership_tier ON loyalty.membership_tier
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.4 loyalty.campaign_rule
ALTER TABLE loyalty.campaign_rule ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.campaign_rule FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_campaign_rule ON loyalty.campaign_rule;
CREATE POLICY rls_tenant_isolation_campaign_rule ON loyalty.campaign_rule
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.5 loyalty.campaign_budget_shard
ALTER TABLE loyalty.campaign_budget_shard ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.campaign_budget_shard FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_campaign_budget_shard ON loyalty.campaign_budget_shard;
CREATE POLICY rls_tenant_isolation_campaign_budget_shard ON loyalty.campaign_budget_shard
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.6 loyalty.member
ALTER TABLE loyalty.member ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.member FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_member ON loyalty.member;
CREATE POLICY rls_tenant_isolation_member ON loyalty.member
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.7 loyalty.wallet
ALTER TABLE loyalty.wallet ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.wallet FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_wallet ON loyalty.wallet;
CREATE POLICY rls_tenant_isolation_wallet ON loyalty.wallet
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.8 loyalty.point_lot
ALTER TABLE loyalty.point_lot ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.point_lot FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_point_lot ON loyalty.point_lot;
CREATE POLICY rls_tenant_isolation_point_lot ON loyalty.point_lot
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.9 loyalty.idempotency_index
ALTER TABLE loyalty.idempotency_index ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.idempotency_index FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_idempotency_index ON loyalty.idempotency_index;
CREATE POLICY rls_tenant_isolation_idempotency_index ON loyalty.idempotency_index
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.10 loyalty.tx_lookup
ALTER TABLE loyalty.tx_lookup ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.tx_lookup FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_tx_lookup ON loyalty.tx_lookup;
CREATE POLICY rls_tenant_isolation_tx_lookup ON loyalty.tx_lookup
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.11 loyalty.ledger_tx
ALTER TABLE loyalty.ledger_tx ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.ledger_tx FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_ledger_tx ON loyalty.ledger_tx;
CREATE POLICY rls_tenant_isolation_ledger_tx ON loyalty.ledger_tx
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.12 loyalty.lot_entry
ALTER TABLE loyalty.lot_entry ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.lot_entry FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_lot_entry ON loyalty.lot_entry;
CREATE POLICY rls_tenant_isolation_lot_entry ON loyalty.lot_entry
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.13 loyalty.command_result
ALTER TABLE loyalty.command_result ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.command_result FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_command_result ON loyalty.command_result;
CREATE POLICY rls_tenant_isolation_command_result ON loyalty.command_result
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.14 loyalty.outbox
ALTER TABLE loyalty.outbox ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.outbox FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_outbox ON loyalty.outbox;
CREATE POLICY rls_tenant_isolation_outbox ON loyalty.outbox
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.15 loyalty.return_line
ALTER TABLE loyalty.return_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.return_line FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_return_line ON loyalty.return_line;
CREATE POLICY rls_tenant_isolation_return_line ON loyalty.return_line
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.16 loyalty.review_case
ALTER TABLE loyalty.review_case ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.review_case FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_review_case ON loyalty.review_case;
CREATE POLICY rls_tenant_isolation_review_case ON loyalty.review_case
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.17 loyalty.policy_chunk
ALTER TABLE loyalty.policy_chunk ENABLE ROW LEVEL SECURITY;
ALTER TABLE loyalty.policy_chunk FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_policy_chunk ON loyalty.policy_chunk;
CREATE POLICY rls_tenant_isolation_policy_chunk ON loyalty.policy_chunk
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.18 pii_vault.member_pii
ALTER TABLE pii_vault.member_pii ENABLE ROW LEVEL SECURITY;
ALTER TABLE pii_vault.member_pii FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_member_pii ON pii_vault.member_pii;
CREATE POLICY rls_tenant_isolation_member_pii ON pii_vault.member_pii
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- 3.19 fabric_sync.member_tier_staging
ALTER TABLE fabric_sync.member_tier_staging ENABLE ROW LEVEL SECURITY;
ALTER TABLE fabric_sync.member_tier_staging FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_tenant_isolation_member_tier_staging ON fabric_sync.member_tier_staging;
CREATE POLICY rls_tenant_isolation_member_tier_staging ON fabric_sync.member_tier_staging
    AS PERMISSIVE FOR ALL
    USING (tenant_id = loyalty.current_tenant_id())
    WITH CHECK (tenant_id = loyalty.current_tenant_id());

-- -----------------------------------------------------------------------------
-- 4. SECURITY DEFINER Worker Discovery Functions
-- Workers in Shared RLS mode cannot scan across tenants directly. Instead, they
-- invoke these tightly-scoped SECURITY DEFINER functions (restricted strictly
-- to loyalty_worker_role) that return only routing keys (tenant_id, wallet_id)
-- or per-tenant pending counts, then execute tenant-scoped transactions with
-- SET LOCAL app.tenant_id = '<tenant_id>'.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION loyalty.discover_expired_wallets(
    p_now_epoch BIGINT,
    p_limit     INT DEFAULT 500
)
RETURNS TABLE(tenant_id TEXT, wallet_id TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = loyalty, pg_catalog
SET row_security = off
AS $$
BEGIN
    RETURN QUERY
    SELECT
        pl.tenant_id,
        pl.wallet_id
    FROM loyalty.point_lot AS pl
    WHERE pl.remaining_points > 0
      AND pl.expires_epoch <= p_now_epoch
    GROUP BY pl.tenant_id, pl.wallet_id
    ORDER BY MIN(pl.expires_epoch) ASC, pl.tenant_id ASC, pl.wallet_id ASC
    LIMIT GREATEST(COALESCE(p_limit, 500), 1);
END;
$$;

REVOKE ALL ON FUNCTION loyalty.discover_expired_wallets(BIGINT, INT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION loyalty.discover_expired_wallets(BIGINT, INT) TO loyalty_worker_role;

CREATE OR REPLACE FUNCTION loyalty.discover_pending_outbox_tenants(
    p_limit INT DEFAULT 100
)
RETURNS TABLE(tenant_id TEXT, pending_count BIGINT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = loyalty, pg_catalog
SET row_security = off
AS $$
BEGIN
    RETURN QUERY
    SELECT
        o.tenant_id,
        COUNT(*)::BIGINT AS pending_count
    FROM loyalty.outbox AS o
    JOIN loyalty.wallet AS w
      ON w.tenant_id = o.tenant_id
     AND w.wallet_id = o.wallet_id
    WHERE o.published_at IS NULL
      AND o.wallet_seq > w.outbox_watermark_seq
      AND (o.lease_until IS NULL OR o.lease_until < pg_catalog.now())
    GROUP BY o.tenant_id
    ORDER BY MIN(o.created_at) ASC, o.tenant_id ASC
    LIMIT GREATEST(COALESCE(p_limit, 100), 1);
END;
$$;

REVOKE ALL ON FUNCTION loyalty.discover_pending_outbox_tenants(INT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION loyalty.discover_pending_outbox_tenants(INT) TO loyalty_worker_role;
