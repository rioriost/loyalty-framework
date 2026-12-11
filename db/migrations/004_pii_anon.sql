-- =============================================================================
-- Migration 004: Separate PII Vault, OneLake Mirroring Exclusion,
--                PostgreSQL Anonymizer Dynamic Masking & Crypto-Shredding
-- Target: Azure HorizonDB (PostgreSQL 17 Compatible)
-- Contract Reference: contracts/sql-contract.sql (Section 4) & Design Doc Ch. 2, 7
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Separate PII Vault Table Definition (Idempotent)
-- Excluded from Microsoft Fabric OneLake Database Mirroring publication.
-- -----------------------------------------------------------------------------
CREATE SCHEMA IF NOT EXISTS pii_vault;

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

CREATE INDEX IF NOT EXISTS idx_member_pii_email_blind
    ON pii_vault.member_pii (tenant_id, email_hmac_blind_idx);

CREATE INDEX IF NOT EXISTS idx_member_pii_phone_blind
    ON pii_vault.member_pii (tenant_id, phone_hmac_blind_idx);

-- -----------------------------------------------------------------------------
-- 2. Role Creation & Fine-Grained PII Access Control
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

REVOKE ALL ON TABLE pii_vault.member_pii FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE ON TABLE pii_vault.member_pii TO loyalty_app_role;
GRANT SELECT, UPDATE ON TABLE pii_vault.member_pii TO loyalty_priv_audit;
-- CS Operator role receives column-scoped SELECT (excluding raw AEAD ciphertexts unless masked)
GRANT SELECT (
    tenant_id,
    member_pseudo_id,
    key_id,
    email_hmac_blind_idx,
    phone_hmac_blind_idx,
    masked_display_name,
    masked_email,
    masked_phone,
    shredded_at
) ON TABLE pii_vault.member_pii TO loyalty_cs_operator;

-- -----------------------------------------------------------------------------
-- 3. OneLake Mirroring Publication (Strictly Excludes pii_vault.member_pii)
-- Only non-PII tables in the `loyalty` schema are published to Microsoft Fabric
-- OneLake Mirroring (`pub_onelake_loyalty`).
-- -----------------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_publication WHERE pubname = 'pub_onelake_loyalty'
    ) THEN
        CREATE PUBLICATION pub_onelake_loyalty FOR TABLE
            loyalty.program,
            loyalty.rule_version,
            loyalty.membership_tier,
            loyalty.campaign_rule,
            loyalty.campaign_budget_shard,
            loyalty.member,
            loyalty.wallet,
            loyalty.point_lot,
            loyalty.ledger_tx,
            loyalty.lot_entry,
            loyalty.return_line,
            loyalty.review_case
        WITH (publish_via_partition_root = true);
    END IF;
END
$$;

-- -----------------------------------------------------------------------------
-- 4. PostgreSQL Anonymizer (`anon`) Dynamic Masking Configuration
-- In Azure HorizonDB, `anon` provides declarative dynamic masking for CS operators
-- and static masking for staging/migration rehearsal clones.
-- When running on vanilla PostgreSQL containers without the `anon` shared library,
-- the DO block degrades gracefully while preserving the declarative rules.
-- -----------------------------------------------------------------------------
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'anon') THEN
        CREATE EXTENSION IF NOT EXISTS anon CASCADE;
        PERFORM anon.init();
        PERFORM anon.start_dynamic_masking();

        EXECUTE $anon$
            SECURITY LABEL FOR anon ON ROLE loyalty_cs_operator IS 'MASKED';
            SECURITY LABEL FOR anon ON COLUMN pii_vault.member_pii.masked_display_name
                IS 'MASKED WITH FUNCTION anon.partial(masked_display_name, 1, ''***'', 1)';
            SECURITY LABEL FOR anon ON COLUMN pii_vault.member_pii.masked_email
                IS 'MASKED WITH FUNCTION anon.partial_email(masked_email)';
            SECURITY LABEL FOR anon ON COLUMN pii_vault.member_pii.masked_phone
                IS 'MASKED WITH FUNCTION anon.partial(masked_phone, 3, ''-****-'', 4)';
            SECURITY LABEL FOR anon ON COLUMN pii_vault.member_pii.email_hmac_blind_idx
                IS 'MASKED WITH VALUE ''<REDACTED_HMAC>''';
            SECURITY LABEL FOR anon ON COLUMN pii_vault.member_pii.phone_hmac_blind_idx
                IS 'MASKED WITH VALUE ''<REDACTED_HMAC>''';
        $anon$;
    END IF;
EXCEPTION
    WHEN OTHERS THEN
        RAISE NOTICE 'anon extension not allow-listed in azure.extensions yet; using v_member_pii_portal fallback: %', SQLERRM;
END
$$;

-- Portable dynamic-masking view that enforces role-aware masking even when the
-- native C extension `anon` is not loaded in local dev containers.
-- Uses PostgreSQL 15+ `security_invoker = true` so underlying table RLS policies
-- on `pii_vault.member_pii` are strictly evaluated against the caller role.
CREATE OR REPLACE VIEW pii_vault.v_member_pii_portal
WITH (security_invoker = true) AS
SELECT
    p.tenant_id,
    p.member_pseudo_id,
    p.key_id,
    CASE
        WHEN pg_has_role(current_user, 'loyalty_priv_audit', 'MEMBER') THEN p.email_hmac_blind_idx
        ELSE '<REDACTED_HMAC>'
    END AS email_hmac_blind_idx,
    CASE
        WHEN pg_has_role(current_user, 'loyalty_priv_audit', 'MEMBER') THEN p.phone_hmac_blind_idx
        ELSE '<REDACTED_HMAC>'
    END AS phone_hmac_blind_idx,
    p.masked_display_name,
    p.masked_email,
    p.masked_phone,
    p.shredded_at
FROM pii_vault.member_pii AS p;

GRANT SELECT ON pii_vault.v_member_pii_portal TO loyalty_cs_operator, loyalty_priv_audit, loyalty_app_role;

-- -----------------------------------------------------------------------------
-- 5. Crypto-Shredding Helper for GDPR / APPI Right-to-Erasure
-- Preserves immutable point ledger history (`loyalty.ledger_tx`, `loyalty.lot_entry`)
-- referenced only by `member_pseudo_id`, while irreversibly wiping AEAD ciphertexts,
-- rotating/destroying the member's Key Vault key reference, and marking the member
-- status as `WITHDRAWN_SHREDDED`.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pii_vault.crypto_shred_member(
    p_tenant_id        TEXT,
    p_member_pseudo_id TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
AS $$
DECLARE
    v_updated INT := 0;
BEGIN
    IF loyalty.current_tenant_id() IS DISTINCT FROM p_tenant_id THEN
        RAISE EXCEPTION 'RLS tenant context mismatch for crypto_shred_member: expected %, got %',
            p_tenant_id, COALESCE(loyalty.current_tenant_id(), '<NULL>')
            USING ERRCODE = '42501';
    END IF;

    UPDATE pii_vault.member_pii
       SET key_id                = 'DESTROYED',
           email_hmac_blind_idx  = 'SHREDDED:' || p_member_pseudo_id,
           phone_hmac_blind_idx  = 'SHREDDED:' || p_member_pseudo_id,
           full_name_aead_cipher = '\x00'::bytea,
           email_aead_cipher     = '\x00'::bytea,
           phone_aead_cipher     = '\x00'::bytea,
           masked_display_name   = '[SHREDDED]',
           masked_email          = '[SHREDDED]',
           masked_phone          = '[SHREDDED]',
           shredded_at           = now()
     WHERE tenant_id = p_tenant_id
       AND member_pseudo_id = p_member_pseudo_id;

    GET DIAGNOSTICS v_updated = ROW_COUNT;

    UPDATE loyalty.member
       SET status = 'WITHDRAWN_SHREDDED'
     WHERE tenant_id = p_tenant_id
       AND member_pseudo_id = p_member_pseudo_id;

    RETURN v_updated > 0;
END;
$$;

GRANT EXECUTE ON FUNCTION pii_vault.crypto_shred_member(TEXT, TEXT)
    TO loyalty_app_role, loyalty_priv_audit;
