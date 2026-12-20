BEGIN;
SET LOCAL search_path = pg_catalog;
SET LOCAL TIME ZONE 'Pacific/Auckland';
SET LOCAL DateStyle = 'ISO, DMY';

SELECT pg_get_userbyid(proowner) AS maintenance_owner
FROM pg_proc WHERE oid = 'loyalty.maintain_partitions_and_drop_expired(integer)'::regprocedure
\gset
SET LOCAL ROLE :"maintenance_owner";

-- Provisioning must remove ACLs even when the creator has legacy default grants.
ALTER DEFAULT PRIVILEGES IN SCHEMA loyalty
    GRANT SELECT, INSERT ON TABLES TO loyalty_app_role, loyalty_outbox_role;

SELECT loyalty.provision_ledger_partition('loyalty.ledger_tx', DATE '2099-05-01') AS ledger,
       loyalty.provision_ledger_partition('loyalty.lot_entry', DATE '2099-05-01') AS lot,
       loyalty.provision_ledger_partition('loyalty.command_result', DATE '2099-05-01') AS receipt,
       loyalty.provision_ledger_partition('loyalty.outbox', DATE '2099-05-01') AS future_outbox,
       loyalty.provision_ledger_partition('loyalty.outbox', DATE '2000-01-02') AS expired_outbox
\gset

CREATE TABLE loyalty.tenant_persistence_release_attached (LIKE loyalty.ledger_tx INCLUDING ALL);
REVOKE ALL ON TABLE loyalty.tenant_persistence_release_attached FROM loyalty_app_role, loyalty_outbox_role;
GRANT SELECT (tenant_id) ON TABLE loyalty.tenant_persistence_release_attached TO loyalty_app_role;
ALTER TABLE loyalty.ledger_tx ATTACH PARTITION loyalty.tenant_persistence_release_attached
    FOR VALUES FROM ('2099-06-01T00:00:00Z') TO ('2099-07-01T00:00:00Z');
DO $$
BEGIN
    PERFORM loyalty.restrict_ledger_partition_access('loyalty.tenant_persistence_release_attached');
END
$$;

RESET ROLE;
SET LOCAL ROLE loyalty_app_role;
SET LOCAL app.tenant_id TO :'tenant';

INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id)
    VALUES (:'tenant', 'fixture-wallet', 'fixture-program', 'fixture-member');
INSERT INTO loyalty.ledger_tx
    (tenant_id, tx_id, wallet_id, wallet_seq, tx_kind, net_points, idempotency_key, tx_epoch, created_at)
    VALUES (:'tenant', 'fixture-tx', 'fixture-wallet', 1, 'EARN', 3, 'fixture-key', 0, '2099-05-31T23:59:59Z'),
           (:'tenant', 'fixture-attach', 'fixture-wallet', 2, 'EARN', 3, 'fixture-attached-key', 0, '2099-06-01T00:00:00Z');
INSERT INTO loyalty.lot_entry
    (tenant_id, entry_id, tx_id, wallet_id, lot_id, delta_points, reason, created_at)
    VALUES (:'tenant', 'fixture-entry', 'fixture-tx', 'fixture-wallet', 'fixture-lot', 3, 'EARN', '2099-05-31T23:59:59Z');
INSERT INTO loyalty.command_result
    (tenant_id, idempotency_key, wallet_id, tx_id, status_code, response_json, created_at)
    VALUES (:'tenant', 'fixture-key', 'fixture-wallet', 'fixture-tx', 200, '{}', '2099-05-01T00:00:00Z');
INSERT INTO loyalty.outbox
    (tenant_id, event_id, wallet_id, wallet_seq, event_type, payload_json, created_at)
    VALUES (:'tenant', 'fixture-future', 'fixture-wallet', 2, 'EARN_COMMITTED', '{}', '2099-05-01T00:00:00Z'),
           (:'tenant', 'fixture-expired', 'fixture-wallet', 1, 'EARN_COMMITTED', '{}', '2000-01-02T00:00:00Z');

SELECT jsonb_build_object(
    'app_role', current_user,
    'ledger', (SELECT tableoid::regclass::text FROM loyalty.ledger_tx
               WHERE tenant_id = :'tenant' AND tx_id = 'fixture-tx'),
    'lot', (SELECT tableoid::regclass::text FROM loyalty.lot_entry WHERE tenant_id = :'tenant'),
    'receipt', (SELECT tableoid::regclass::text FROM loyalty.command_result WHERE tenant_id = :'tenant'),
    'future_outbox', (SELECT tableoid::regclass::text FROM loyalty.outbox
                      WHERE tenant_id = :'tenant' AND event_id = 'fixture-future'),
    'expired_outbox', (SELECT tableoid::regclass::text FROM loyalty.outbox
                       WHERE tenant_id = :'tenant' AND event_id = 'fixture-expired'),
    'attached', (SELECT tableoid::regclass::text FROM loyalty.ledger_tx
                 WHERE tenant_id = :'tenant' AND tx_id = 'fixture-attach'),
    'direct_child_acl', EXISTS (
        SELECT FROM unnest(ARRAY[:'ledger', :'lot', :'receipt', :'future_outbox', :'expired_outbox',
                                 'loyalty.tenant_persistence_release_attached']::regclass[]) child(oid)
        CROSS JOIN (VALUES ('loyalty_app_role'::name), ('loyalty_outbox_role'::name)) AS svc(role)
        WHERE has_table_privilege(svc.role, child.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
           OR has_any_column_privilege(svc.role, child.oid, 'SELECT,INSERT,UPDATE,REFERENCES')
    ),
    'provision_app_execute', has_function_privilege(
        'loyalty.provision_ledger_partition(regclass,date)', 'EXECUTE'),
    'restrict_app_execute', has_function_privilege(
        'loyalty.restrict_ledger_partition_access(regclass)', 'EXECUTE'),
    'app_pii_usage', has_schema_privilege('pii_vault', 'USAGE'),
    'app_relay_execute', has_function_privilege('loyalty.discover_outbox_relay_tenants(text)', 'EXECUTE'),
    'app_retention_execute', has_function_privilege('loyalty.maintain_partitions_and_drop_expired(integer)', 'EXECUTE')
) AS provisioning
\gset

RESET ROLE;
SET LOCAL ROLE loyalty_outbox_role;

SELECT EXISTS (
    SELECT FROM loyalty.discover_outbox_relay_tenants(:'tenant_prefix') WHERE tenant_id = :'tenant'
) AS relay_discovered,
    NOT has_column_privilege('loyalty.outbox', 'payload_json', 'UPDATE')
    AND NOT has_table_privilege('loyalty.outbox', 'INSERT') AS relay_restricted,
    current_user AS relay_role
\gset

WITH leased AS (
    UPDATE loyalty.outbox SET lease_owner = 'fixture-relay', lease_until = statement_timestamp() + INTERVAL '1 hour'
    WHERE tenant_id = :'tenant' AND event_id = 'fixture-expired'
    RETURNING event_id
)
SELECT count(*) = 1 AS relay_leased FROM leased
\gset

RESET ROLE;
SET LOCAL ROLE :"maintenance_owner";
SELECT NOT EXISTS (
    SELECT FROM loyalty.maintain_partitions_and_drop_expired(14) WHERE dropped_partition = :'expired_outbox'
) AS retained
\gset

RESET ROLE;
SET LOCAL ROLE loyalty_outbox_role;
WITH published AS (
    UPDATE loyalty.outbox SET published_at = statement_timestamp()
    WHERE tenant_id = :'tenant' AND event_id = 'fixture-expired' AND lease_owner = 'fixture-relay'
    RETURNING event_id
)
SELECT count(*) = 1 AS relay_published FROM published
\gset

RESET ROLE;
SET LOCAL ROLE :"maintenance_owner";
SELECT EXISTS (
    SELECT FROM loyalty.maintain_partitions_and_drop_expired(14) WHERE dropped_partition = :'expired_outbox'
) AS dropped
\gset

SELECT jsonb_build_object(
    'provisioning', :'provisioning'::jsonb,
    'relay_retention', jsonb_build_object(
        'role', :'relay_role',
        'discovered', :'relay_discovered'::boolean,
        'restricted', :'relay_restricted'::boolean,
        'leased', :'relay_leased'::boolean,
        'published', :'relay_published'::boolean,
        'retained_pending', :'retained'::boolean,
        'dropped_published', :'dropped'::boolean AND to_regclass(:'expired_outbox') IS NULL,
        'future_preserved', to_regclass(:'future_outbox') IS NOT NULL
    )
);
ROLLBACK;
