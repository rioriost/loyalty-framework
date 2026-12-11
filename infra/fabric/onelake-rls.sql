-- =============================================================================
-- File: infra/fabric/onelake-rls.sql
-- Target: Microsoft Fabric Mirrored Database / Lakehouse SQL Analytics Endpoint
-- Mode: SharedRls (Shared HorizonDB Cluster + OneLake Mirroring)
-- Description:
--   PostgreSQL Row-Level Security (RLS) policies on Azure HorizonDB do not
--   automatically propagate to OneLake Delta Parquet files during Database
--   Mirroring. Therefore, in SharedRls mode:
--     1. `pii_vault.member_pii` is strictly excluded at the Mirroring source.
--     2. OneLake Security & Fabric SQL Analytics Endpoint Row-Level Security
--        (`CREATE SECURITY POLICY`) and Column-Level Security (CLS) are applied
--         across all mirrored `loyalty.*` tables.
--     3. Missing or unmatched tenant context fails closed (returns 0 rows).
-- =============================================================================

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'sec')
BEGIN
    EXEC('CREATE SCHEMA sec');
END;
GO

-- -----------------------------------------------------------------------------
-- 1. Tenant Principal Mapping Table (Managed by SaaS Control Plane API)
-- -----------------------------------------------------------------------------
IF OBJECT_ID('sec.tenant_principal_map', 'U') IS NULL
BEGIN
    CREATE TABLE sec.tenant_principal_map (
        tenant_id            VARCHAR(64)  NOT NULL,
        entra_principal_name VARCHAR(256) NOT NULL,
        entra_object_id      VARCHAR(64)  NOT NULL,
        fabric_role_name     VARCHAR(128) NOT NULL,
        is_active            BIT          NOT NULL DEFAULT 1,
        CONSTRAINT PK_sec_tenant_principal_map PRIMARY KEY (tenant_id, entra_principal_name)
    );
END;
GO

-- -----------------------------------------------------------------------------
-- 2. Fail-Closed Row-Level Security Predicate Function
--    Evaluates to 1 ONLY when:
--      - SESSION_CONTEXT('app.tenant_id') matches @tenant_id AND caller belongs
--        to the tenant's Entra role / principal mapping, OR
--      - Caller is mapped directly to @tenant_id in sec.tenant_principal_map.
--    Otherwise returns 0 (Fail-Closed: zero rows returned).
-- -----------------------------------------------------------------------------
CREATE OR ALTER FUNCTION sec.fn_tenant_rls_predicate(@tenant_id VARCHAR(64))
RETURNS TABLE
WITH SCHEMABINDING
AS
RETURN
    SELECT 1 AS fn_tenant_rls_result
    WHERE
        @tenant_id IS NOT NULL
        AND @tenant_id <> ''
        AND (
            -- Explicit session context bound by Tenant BFF + role verification
            (
                CAST(SESSION_CONTEXT(N'app.tenant_id') AS VARCHAR(64)) = @tenant_id
                AND (
                    IS_ROLEMEMBER(CONCAT('role_tenant_', REPLACE(@tenant_id, '-', '_'))) = 1
                    OR EXISTS (
                        SELECT 1
                        FROM sec.tenant_principal_map AS m
                        WHERE m.tenant_id = @tenant_id
                          AND m.entra_principal_name = USER_NAME()
                          AND m.is_active = 1
                    )
                )
            )
            -- Direct Fabric Workspace / Direct Lake reader role scoped to a single tenant
            OR (
                SESSION_CONTEXT(N'app.tenant_id') IS NULL
                AND EXISTS (
                    SELECT 1
                    FROM sec.tenant_principal_map AS m
                    WHERE m.tenant_id = @tenant_id
                      AND m.entra_principal_name = USER_NAME()
                      AND m.is_active = 1
                )
            )
        );
GO

-- -----------------------------------------------------------------------------
-- 3. Row-Level Security Policy Across All Mirrored Non-PII Tables
-- -----------------------------------------------------------------------------
IF EXISTS (SELECT 1 FROM sys.security_policies WHERE name = 'TenantIsolationPolicy')
BEGIN
    DROP SECURITY POLICY sec.TenantIsolationPolicy;
END;
GO

CREATE SECURITY POLICY sec.TenantIsolationPolicy
    ADD FILTER PREDICATE sec.fn_tenant_rls_predicate(tenant_id) ON loyalty.program,
    ADD FILTER PREDICATE sec.fn_tenant_rls_predicate(tenant_id) ON loyalty.wallet,
    ADD FILTER PREDICATE sec.fn_tenant_rls_predicate(tenant_id) ON loyalty.point_lot,
    ADD FILTER PREDICATE sec.fn_tenant_rls_predicate(tenant_id) ON loyalty.ledger_tx,
    ADD FILTER PREDICATE sec.fn_tenant_rls_predicate(tenant_id) ON loyalty.lot_entry,
    ADD FILTER PREDICATE sec.fn_tenant_rls_predicate(tenant_id) ON loyalty.return_line,
    ADD FILTER PREDICATE sec.fn_tenant_rls_predicate(tenant_id) ON loyalty.review_case
WITH (STATE = ON, SCHEMABINDING = ON);
GO

-- -----------------------------------------------------------------------------
-- 4. Column-Level Security (CLS) Definitions for SharedRls Analytics Roles
--    - `role_fabric_bi_analyst`: Can query financial aggregates, point lots,
--      and campaign simulations, but is DENIED access to operational audit
--      actor/approver identifiers, idempotency keys, and free-text review notes.
--    - `role_fabric_compliance_auditor`: Can inspect `actor_id`, `approver_id`,
--      `resolved_by`, and `resolution_note` within their own tenant RLS boundary.
-- -----------------------------------------------------------------------------
IF DATABASE_PRINCIPAL_ID('role_fabric_bi_analyst') IS NULL
BEGIN
    CREATE ROLE role_fabric_bi_analyst;
END;

IF DATABASE_PRINCIPAL_ID('role_fabric_compliance_auditor') IS NULL
BEGIN
    CREATE ROLE role_fabric_compliance_auditor;
END;
GO

-- Grant table-level SELECT on non-sensitive mirrored tables to BI analysts
GRANT SELECT ON loyalty.program TO role_fabric_bi_analyst;
GRANT SELECT ON loyalty.point_lot TO role_fabric_bi_analyst;
GRANT SELECT ON loyalty.lot_entry TO role_fabric_bi_analyst;
GRANT SELECT ON loyalty.return_line TO role_fabric_bi_analyst;

-- Column-Level Security on loyalty.wallet: allow balance/tier columns, restrict member_pseudo_id for general BI
GRANT SELECT (
    tenant_id,
    wallet_id,
    program_id,
    tier_code,
    available_balance,
    pending_balance,
    review_debt_total,
    wallet_seq,
    outbox_watermark_seq,
    updated_at
) ON loyalty.wallet TO role_fabric_bi_analyst;

DENY SELECT (member_pseudo_id) ON loyalty.wallet TO role_fabric_bi_analyst;

-- Column-Level Security on loyalty.ledger_tx: restrict actor_id, approver_id, idempotency_key for general BI
GRANT SELECT (
    tenant_id,
    tx_id,
    wallet_id,
    wallet_seq,
    tx_kind,
    net_points,
    ref_tx_id,
    tx_epoch,
    created_at
) ON loyalty.ledger_tx TO role_fabric_bi_analyst;

DENY SELECT (
    idempotency_key,
    actor_id,
    approver_id
) ON loyalty.ledger_tx TO role_fabric_bi_analyst;

-- Column-Level Security on loyalty.review_case: restrict resolution_note and resolved_by for general BI
GRANT SELECT (
    tenant_id,
    case_id,
    wallet_id,
    source_tx_id,
    shortfall_points,
    status,
    ai_risk_summary,
    created_at,
    resolved_at
) ON loyalty.review_case TO role_fabric_bi_analyst;

DENY SELECT (
    resolution_note,
    resolved_by
) ON loyalty.review_case TO role_fabric_bi_analyst;

-- Compliance auditor role receives full column visibility within their tenant RLS filter
GRANT SELECT ON loyalty.program TO role_fabric_compliance_auditor;
GRANT SELECT ON loyalty.wallet TO role_fabric_compliance_auditor;
GRANT SELECT ON loyalty.point_lot TO role_fabric_compliance_auditor;
GRANT SELECT ON loyalty.ledger_tx TO role_fabric_compliance_auditor;
GRANT SELECT ON loyalty.lot_entry TO role_fabric_compliance_auditor;
GRANT SELECT ON loyalty.return_line TO role_fabric_compliance_auditor;
GRANT SELECT ON loyalty.review_case TO role_fabric_compliance_auditor;
GO
