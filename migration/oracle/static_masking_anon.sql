-- =============================================================================
-- Migration Step 3: Static Masking with PostgreSQL Anonymizer for Rehearsal
-- File: migration/oracle/static_masking_anon.sql
-- Purpose: Strip/anonymize raw PII in `legacy_oracle.t_kaiin_mst` during
--          migration rehearsals while preserving deterministic `member_pseudo_id`
--          and populating `pii_vault.member_pii` with masked representations.
-- Reference: docs/loyalty-system-design.html (Chapter 2, Chapter 7, Chapter 8)
-- =============================================================================

BEGIN;

-- 1. Enable pgcrypto for deterministic HMAC blind index & pseudonymous ID derivation
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- 2. Transfer encrypted/masked PII to `pii_vault.member_pii` prior to static anonymization
--    Note: `loyalty.*` tables NEVER hold raw PII columns; only `member_pseudo_id` is used.
INSERT INTO pii_vault.member_pii (
    tenant_id,
    member_pseudo_id,
    key_id,
    email_hmac_blind_idx,
    phone_hmac_blind_idx,
    full_name_aead_cipher,
    email_aead_cipher,
    phone_aead_cipher,
    masked_display_name,
    masked_email,
    masked_phone
)
SELECT
    m.tenant_id,
    'mem_' || substr(encode(hmac(m.tenant_id || ':' || m.kaiin_no, 'horizondb-migration-salt-v1', 'sha256'), 'hex'), 1, 12) AS member_pseudo_id,
    'kv-cmk-' || m.tenant_id || '-v1' AS key_id,
    encode(hmac(lower(m.email_addr), 'horizondb-blind-idx-v1', 'sha256'), 'hex') AS email_hmac_blind_idx,
    encode(hmac(regexp_replace(m.tel_no, '[^0-9]', '', 'g'), 'horizondb-blind-idx-v1', 'sha256'), 'hex') AS phone_hmac_blind_idx,
    pgp_sym_encrypt(m.kanji_name, 'rehearsal-envelope-dek-v1')::bytea AS full_name_aead_cipher,
    pgp_sym_encrypt(m.email_addr, 'rehearsal-envelope-dek-v1')::bytea AS email_aead_cipher,
    pgp_sym_encrypt(m.tel_no, 'rehearsal-envelope-dek-v1')::bytea AS phone_aead_cipher,
    left(m.kanji_name, 1) || '* *' || right(m.kanji_name, 1) AS masked_display_name,
    left(m.email_addr, 1) || '***@' || split_part(m.email_addr, '@', 2) AS masked_email,
    left(m.tel_no, 3) || '-****-' || right(m.tel_no, 4) AS masked_phone
FROM legacy_oracle.t_kaiin_mst m
ON CONFLICT (tenant_id, member_pseudo_id) DO UPDATE
SET masked_display_name = EXCLUDED.masked_display_name,
    masked_email        = EXCLUDED.masked_email,
    masked_phone        = EXCLUDED.masked_phone;

-- 3. Apply PostgreSQL Anonymizer (`anon.anonymize_table`) in-place static masking
--    on `legacy_oracle.t_kaiin_mst` so rehearsal DB dumps contain zero raw PII.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'anon') THEN
        EXECUTE 'CREATE EXTENSION IF NOT EXISTS anon CASCADE';
        PERFORM anon.init();

        EXECUTE 'SECURITY LABEL FOR anon ON COLUMN legacy_oracle.t_kaiin_mst.kanji_name
                 IS ''MASKED WITH FUNCTION anon.fake_last_name() || '''' '''' || anon.fake_first_name()''';
        EXECUTE 'SECURITY LABEL FOR anon ON COLUMN legacy_oracle.t_kaiin_mst.email_addr
                 IS ''MASKED WITH FUNCTION anon.pseudo_email(kaiin_no)''';
        EXECUTE 'SECURITY LABEL FOR anon ON COLUMN legacy_oracle.t_kaiin_mst.tel_no
                 IS ''MASKED WITH FUNCTION anon.partial(tel_no, 3, ''''-****-'''', 4)''';

        PERFORM anon.anonymize_table('legacy_oracle.t_kaiin_mst');
    ELSE
        -- Deterministic fallback when running on vanilla PostgreSQL without `anon` shared_preload_libraries
        UPDATE legacy_oracle.t_kaiin_mst
        SET kanji_name = left(kanji_name, 1) || '** (ANON_' || right(kaiin_no, 4) || ')',
            email_addr = 'anon_' || encode(digest(kaiin_no, 'sha256'), 'hex') || '@masked.example.jp',
            tel_no     = left(tel_no, 3) || '-****-' || right(tel_no, 4);
    END IF;
END
$$;

COMMIT;
