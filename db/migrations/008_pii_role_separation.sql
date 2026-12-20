BEGIN;

REVOKE ALL ON TABLE pii_vault.member_pii, pii_vault.v_member_pii_portal FROM loyalty_app_role;
REVOKE USAGE ON SCHEMA pii_vault FROM loyalty_app_role;
REVOKE EXECUTE ON FUNCTION pii_vault.crypto_shred_member(TEXT, TEXT)
    FROM PUBLIC, loyalty_app_role;

-- The portable support view never needs access to the underlying blind indexes.
CREATE OR REPLACE VIEW pii_vault.v_member_pii_portal
WITH (security_invoker = true) AS
SELECT
    tenant_id,
    member_pseudo_id,
    key_id,
    '<REDACTED_HMAC>'::TEXT AS email_hmac_blind_idx,
    '<REDACTED_HMAC>'::TEXT AS phone_hmac_blind_idx,
    masked_display_name,
    masked_email,
    masked_phone,
    shredded_at
FROM pii_vault.member_pii;

REVOKE SELECT (email_hmac_blind_idx, phone_hmac_blind_idx)
    ON TABLE pii_vault.member_pii FROM loyalty_cs_operator;

COMMIT;
