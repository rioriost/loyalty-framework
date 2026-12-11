-- =============================================================================
-- Migration 001: Core Loyalty Ledger, Sharded Campaign Budgets & Master Schemas
-- Target: Azure HorizonDB (PostgreSQL 17 Compatible)
-- Contract Reference: contracts/sql-contract.sql
-- =============================================================================

CREATE SCHEMA IF NOT EXISTS control_plane;
CREATE SCHEMA IF NOT EXISTS loyalty;
CREATE SCHEMA IF NOT EXISTS pii_vault;
CREATE SCHEMA IF NOT EXISTS fabric_sync;

-- -----------------------------------------------------------------------------
-- 0. SaaS Control Plane Tenant Registry
-- Default Isolation: DeploymentStamp (Dedicated Cluster per Tenant)
-- Selectable Isolation: SharedRls (Shared Cluster + FORCE ROW LEVEL SECURITY)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS control_plane.tenant_registry (
    tenant_id                  TEXT PRIMARY KEY,
    tenant_name                TEXT NOT NULL,
    industry                   TEXT NOT NULL,
    isolation_mode             TEXT NOT NULL DEFAULT 'DeploymentStamp'
                               CHECK (isolation_mode IN ('DeploymentStamp', 'SharedRls')),
    stamp_id                   TEXT,
    writer_endpoint            TEXT NOT NULL,
    reader_endpoint            TEXT NOT NULL,
    key_vault_uri              TEXT NOT NULL,
    managed_identity_client_id TEXT NOT NULL,
    onelake_mirror_status      TEXT NOT NULL DEFAULT 'Active',
    bicep_outputs_json         JSONB NOT NULL DEFAULT '{}'::jsonb,
    status                     TEXT NOT NULL DEFAULT 'Active',
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- -----------------------------------------------------------------------------
-- 1. Core Loyalty Master & Rule Tables (Composite PK starting with tenant_id)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS loyalty.program (
    tenant_id                  TEXT NOT NULL,
    program_id                 TEXT NOT NULL,
    program_name               TEXT NOT NULL,
    currency_unit              TEXT NOT NULL DEFAULT 'JPY',
    default_expiry_days        INT  NOT NULL DEFAULT 365,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, program_id)
);

CREATE TABLE IF NOT EXISTS loyalty.rule_version (
    tenant_id                  TEXT NOT NULL,
    rule_id                    TEXT NOT NULL,
    program_id                 TEXT NOT NULL,
    version_no                 INT  NOT NULL,
    base_earn_rate_bps         INT  NOT NULL DEFAULT 100,
    rounding_mode              TEXT NOT NULL DEFAULT 'FLOOR'
                               CHECK (rounding_mode IN ('FLOOR', 'HALF_UP', 'CEIL')),
    expiration_policy          TEXT NOT NULL DEFAULT 'END_OF_MONTH_PLUS_12M',
    rule_dsl_json              JSONB NOT NULL DEFAULT '{}'::jsonb,
    effective_from             TIMESTAMPTZ NOT NULL,
    effective_to               TIMESTAMPTZ,
    PRIMARY KEY (tenant_id, rule_id, version_no)
);

CREATE TABLE IF NOT EXISTS loyalty.membership_tier (
    tenant_id                  TEXT NOT NULL,
    program_id                 TEXT NOT NULL,
    tier_code                  TEXT NOT NULL,
    bonus_multiplier_bps       INT  NOT NULL DEFAULT 10000,
    min_annual_spend           BIGINT NOT NULL DEFAULT 0,
    PRIMARY KEY (tenant_id, program_id, tier_code)
);

CREATE TABLE IF NOT EXISTS loyalty.campaign_rule (
    tenant_id                  TEXT NOT NULL,
    campaign_id                TEXT NOT NULL,
    program_id                 TEXT NOT NULL,
    campaign_name              TEXT NOT NULL,
    bonus_rate_bps             INT  NOT NULL,
    total_budget_points        BIGINT NOT NULL CHECK (total_budget_points >= 0),
    shard_count                INT  NOT NULL DEFAULT 128 CHECK (shard_count > 0),
    starts_at                  TIMESTAMPTZ NOT NULL,
    ends_at                    TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (tenant_id, campaign_id)
);

-- Sub-sharded campaign budget bucket: shard_id = abs(hashtext(wallet_id)) % shard_count
CREATE TABLE IF NOT EXISTS loyalty.campaign_budget_shard (
    tenant_id                  TEXT NOT NULL,
    campaign_id                TEXT NOT NULL,
    shard_id                   INT  NOT NULL CHECK (shard_id >= 0 AND shard_id < 1024),
    allocated_points           BIGINT NOT NULL CHECK (allocated_points >= 0),
    remaining_points           BIGINT NOT NULL CHECK (remaining_points >= 0),
    updated_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, campaign_id, shard_id)
);

-- Helper SQL function to deterministically map a wallet_id to a budget shard [0, p_shard_count - 1]
CREATE OR REPLACE FUNCTION loyalty.compute_budget_shard(
    p_wallet_id   TEXT,
    p_shard_count INT DEFAULT 128
)
RETURNS INT
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT CASE
        WHEN p_shard_count IS NULL OR p_shard_count <= 0 THEN abs(hashtext(COALESCE(p_wallet_id, ''))) % 128
        ELSE abs(hashtext(COALESCE(p_wallet_id, ''))) % p_shard_count
    END;
$$;

-- -----------------------------------------------------------------------------
-- 2. PII-Free Pseudonymous Member & Wallet Tables
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS loyalty.member (
    tenant_id                  TEXT NOT NULL,
    member_pseudo_id           TEXT NOT NULL,
    status                     TEXT NOT NULL DEFAULT 'ACTIVE'
                               CHECK (status IN ('ACTIVE', 'SUSPENDED', 'WITHDRAWN_SHREDDED')),
    joined_at                  TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, member_pseudo_id)
);

CREATE TABLE IF NOT EXISTS loyalty.wallet (
    tenant_id                  TEXT NOT NULL,
    wallet_id                  TEXT NOT NULL,
    program_id                 TEXT NOT NULL,
    member_pseudo_id           TEXT NOT NULL,
    tier_code                  TEXT NOT NULL DEFAULT 'REGULAR',
    available_balance          BIGINT NOT NULL DEFAULT 0 CHECK (available_balance >= 0),
    pending_balance            BIGINT NOT NULL DEFAULT 0 CHECK (pending_balance >= 0),
    review_debt_total          BIGINT NOT NULL DEFAULT 0 CHECK (review_debt_total >= 0),
    wallet_seq                 BIGINT NOT NULL DEFAULT 0 CHECK (wallet_seq >= 0),
    outbox_watermark_seq       BIGINT NOT NULL DEFAULT 0 CHECK (outbox_watermark_seq >= 0),
    updated_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, wallet_id)
);

CREATE TABLE IF NOT EXISTS loyalty.point_lot (
    tenant_id                  TEXT NOT NULL,
    lot_id                     TEXT COLLATE "C" NOT NULL,
    wallet_id                  TEXT NOT NULL,
    source_tx_id               TEXT NOT NULL,
    earned_epoch               BIGINT NOT NULL,
    expires_epoch              BIGINT NOT NULL,
    initial_points             BIGINT NOT NULL CHECK (initial_points > 0),
    remaining_points           BIGINT NOT NULL CHECK (remaining_points >= 0),
    expired_points             BIGINT NOT NULL DEFAULT 0 CHECK (expired_points >= 0),
    clawed_back_points         BIGINT NOT NULL DEFAULT 0 CHECK (clawed_back_points >= 0),
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, lot_id),
    CONSTRAINT chk_lot_conservation CHECK (remaining_points + expired_points <= initial_points AND clawed_back_points <= initial_points)
);

-- Non-partitioned atomic uniqueness tables for cross-partition idempotency and tx_id resolution
CREATE TABLE IF NOT EXISTS loyalty.idempotency_index (
    tenant_id                  TEXT NOT NULL,
    idempotency_key            TEXT NOT NULL,
    wallet_id                  TEXT NOT NULL,
    tx_id                      TEXT NOT NULL,
    status_code                INT  NOT NULL,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, idempotency_key)
);

CREATE TABLE IF NOT EXISTS loyalty.tx_lookup (
    tenant_id                  TEXT NOT NULL,
    tx_id                      TEXT NOT NULL,
    wallet_id                  TEXT NOT NULL,
    tx_kind                    TEXT NOT NULL,
    target_lot_id              TEXT,
    net_points                 BIGINT NOT NULL,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, tx_id)
);

-- Partial index for O(k) FEFO resolution (strictly ordered by expires_epoch, earned_epoch, lot_id COLLATE "C")
CREATE INDEX IF NOT EXISTS idx_point_lot_fefo_active
    ON loyalty.point_lot (tenant_id, wallet_id, expires_epoch ASC, earned_epoch ASC, lot_id ASC)
    WHERE remaining_points > 0;

-- -----------------------------------------------------------------------------
-- 3. Range-Partitioned Append-Only Ledger & Operational Tables
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS loyalty.ledger_tx (
    tenant_id                  TEXT NOT NULL,
    tx_id                      TEXT NOT NULL,
    wallet_id                  TEXT NOT NULL,
    wallet_seq                 BIGINT NOT NULL,
    tx_kind                    TEXT NOT NULL
                               CHECK (tx_kind IN ('EARN', 'REDEEM', 'PARTIAL_RETURN', 'CLAWBACK', 'EXPIRE_SWEEP', 'ADJUSTMENT')),
    net_points                 BIGINT NOT NULL,
    ref_tx_id                  TEXT,
    idempotency_key            TEXT NOT NULL,
    tx_epoch                   BIGINT NOT NULL,
    actor_id                   TEXT,
    approver_id                TEXT,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, tx_id, created_at)
) PARTITION BY RANGE (created_at);

CREATE TABLE IF NOT EXISTS loyalty.lot_entry (
    tenant_id                  TEXT NOT NULL,
    entry_id                   TEXT NOT NULL,
    tx_id                      TEXT NOT NULL,
    wallet_id                  TEXT NOT NULL,
    lot_id                     TEXT NOT NULL,
    delta_points               BIGINT NOT NULL,
    reason                     TEXT NOT NULL,
    returnable_remaining       BIGINT NOT NULL DEFAULT 0 CHECK (returnable_remaining >= 0),
    alloc_seq                  INT  NOT NULL DEFAULT 0,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, entry_id, created_at)
) PARTITION BY RANGE (created_at);

CREATE TABLE IF NOT EXISTS loyalty.command_result (
    tenant_id                  TEXT NOT NULL,
    idempotency_key            TEXT NOT NULL,
    wallet_id                  TEXT NOT NULL,
    tx_id                      TEXT NOT NULL,
    status_code                INT  NOT NULL,
    response_json              JSONB NOT NULL,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, idempotency_key, created_at)
) PARTITION BY RANGE (created_at);

CREATE TABLE IF NOT EXISTS loyalty.outbox (
    tenant_id                  TEXT NOT NULL,
    event_id                   TEXT NOT NULL,
    wallet_id                  TEXT NOT NULL,
    wallet_seq                 BIGINT NOT NULL,
    event_type                 TEXT NOT NULL,
    payload_json               JSONB NOT NULL,
    published_at               TIMESTAMPTZ,
    lease_owner                TEXT,
    lease_until                TIMESTAMPTZ,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, event_id, created_at)
) PARTITION BY RANGE (created_at);

CREATE TABLE IF NOT EXISTS loyalty.return_line (
    tenant_id                  TEXT NOT NULL,
    return_tx_id               TEXT NOT NULL,
    ref_redeem_tx_id           TEXT NOT NULL,
    lot_id                     TEXT NOT NULL,
    restored_points            BIGINT NOT NULL CHECK (restored_points > 0),
    expired_immediately        BOOLEAN NOT NULL DEFAULT false,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, return_tx_id, lot_id)
);

CREATE TABLE IF NOT EXISTS loyalty.review_case (
    tenant_id                  TEXT NOT NULL,
    case_id                    TEXT NOT NULL,
    wallet_id                  TEXT NOT NULL,
    source_tx_id               TEXT NOT NULL,
    shortfall_points           BIGINT NOT NULL CHECK (shortfall_points > 0),
    status                     TEXT NOT NULL DEFAULT 'OPEN'
                               CHECK (status IN ('OPEN', 'WAIVED', 'DEBT_RECORDED', 'RECOVERED')),
    resolution_note            TEXT,
    resolved_by                TEXT,
    ai_risk_summary            TEXT,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT now(),
    resolved_at                TIMESTAMPTZ,
    PRIMARY KEY (tenant_id, case_id)
);

-- -----------------------------------------------------------------------------
-- 4. Separate PII Vault Schema (Excluded from OneLake Mirroring)
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS pii_vault.member_pii (
    tenant_id                  TEXT NOT NULL,
    member_pseudo_id           TEXT NOT NULL,
    key_id                     TEXT NOT NULL,
    email_hmac_blind_idx       TEXT NOT NULL,
    phone_hmac_blind_idx       TEXT NOT NULL,
    full_name_aead_cipher      BYTEA NOT NULL,
    email_aead_cipher          BYTEA NOT NULL,
    phone_aead_cipher          BYTEA NOT NULL,
    masked_display_name        TEXT NOT NULL,
    masked_email               TEXT NOT NULL,
    masked_phone               TEXT NOT NULL,
    shredded_at                TIMESTAMPTZ,
    PRIMARY KEY (tenant_id, member_pseudo_id)
);

-- -----------------------------------------------------------------------------
-- 5. Fabric Copy Job Return Staging & AI Policy Chunks
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS fabric_sync.member_tier_staging (
    tenant_id                  TEXT NOT NULL,
    wallet_id                  TEXT NOT NULL,
    computed_tier_code         TEXT NOT NULL,
    fraud_risk_score           NUMERIC(5,2) NOT NULL DEFAULT 0.0,
    fabric_batch_id            TEXT NOT NULL,
    synced_at                  TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, wallet_id)
);

CREATE TABLE IF NOT EXISTS loyalty.policy_chunk (
    tenant_id                  TEXT NOT NULL,
    chunk_id                   TEXT NOT NULL,
    doc_title                  TEXT NOT NULL,
    section_ref                TEXT NOT NULL,
    content_text               TEXT NOT NULL,
    embedding_vec              REAL[] NOT NULL,
    PRIMARY KEY (tenant_id, chunk_id)
);

-- Additional operational indexes for LIFO return lookup, outbox polling, and review triage
CREATE INDEX IF NOT EXISTS idx_lot_entry_lifo_return
    ON loyalty.lot_entry (tenant_id, tx_id, alloc_seq DESC);

CREATE INDEX IF NOT EXISTS idx_outbox_pending_poll
    ON loyalty.outbox (tenant_id, wallet_id, wallet_seq ASC)
    WHERE published_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_review_case_open
    ON loyalty.review_case (tenant_id, status, created_at ASC)
    WHERE status = 'OPEN';
