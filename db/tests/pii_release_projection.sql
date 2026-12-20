BEGIN;

INSERT INTO pii_vault.member_pii (
    tenant_id, member_pseudo_id, key_id, email_hmac_blind_idx, phone_hmac_blind_idx,
    full_name_aead_cipher, email_aead_cipher, phone_aead_cipher, masked_display_name, masked_email, masked_phone
)
VALUES (
    :'tenant', 'synthetic-member', 'test-key-id', :'email_idx', :'phone_idx',
    decode(:'name_cipher', 'hex'), decode(:'email_cipher', 'hex'), decode(:'phone_cipher', 'hex'),
    :'masked_name', :'masked_email', :'masked_phone'
);

SET LOCAL ROLE :"role";
SET LOCAL app.tenant_id = :'tenant';

SELECT jsonb_build_object(
    'role', current_user,
    'server_version_num', current_setting('server_version_num')::integer,
    'private_read', (SELECT jsonb_agg(
        has_schema_privilege('pii_vault', 'USAGE') AND
        has_column_privilege('pii_vault.member_pii', col, 'SELECT') ORDER BY ord)
      FROM unnest(ARRAY['email_hmac_blind_idx', 'phone_hmac_blind_idx', 'full_name_aead_cipher',
                         'email_aead_cipher', 'phone_aead_cipher']) WITH ORDINALITY AS fields(col, ord)),
    'can_shred', has_schema_privilege('pii_vault', 'USAGE') AND
                 has_function_privilege('pii_vault.crypto_shred_member(text,text)', 'EXECUTE'),
    'vault_published', EXISTS (SELECT 1 FROM pg_publication_tables
                              WHERE pubname = 'pub_onelake_loyalty' AND schemaname = 'pii_vault')
);

SELECT has_schema_privilege('pii_vault', 'USAGE') AND
       has_table_privilege('pii_vault.v_member_pii_portal', 'SELECT') AS can_project \gset
\if :can_project
    SELECT to_jsonb(v)
      FROM (SELECT masked_display_name, masked_email, masked_phone, email_hmac_blind_idx, phone_hmac_blind_idx
              FROM pii_vault.v_member_pii_portal
             WHERE tenant_id = :'tenant' AND member_pseudo_id = 'synthetic-member') v;
\else
    SELECT 'null';
\endif

ROLLBACK;
