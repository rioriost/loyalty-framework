\set ON_ERROR_STOP on

SELECT pg_advisory_lock(1735963504, 17);
DO $$
BEGIN
    IF current_database() <> 'postgres' THEN
        RAISE EXCEPTION 'Staging bootstrap must start in the postgres maintenance database';
    END IF;
    IF current_setting('server_version_num')::INTEGER / 10000 <> 17 THEN
        RAISE EXCEPTION 'Staging bootstrap requires PostgreSQL 17';
    END IF;
    IF EXISTS (SELECT FROM pg_database WHERE datname = 'loyalty_stage')
        OR EXISTS (
            SELECT FROM pg_roles
             WHERE rolname IN ('loyalty_stage_api', 'loyalty_stage_relay', 'loyalty_stage_verify')
        ) THEN
        RAISE EXCEPTION 'Staging database or logins already exist; do not retry bootstrap on this cluster';
    END IF;
END
$$;

CREATE DATABASE loyalty_stage;
\connect loyalty_stage

\ir ../../db/migrations/001_ledger.sql
\ir ../../db/migrations/002_partitions.sql
\ir ../../db/migrations/003_rls.sql
\ir ../../db/migrations/004_pii_anon.sql
\ir ../../db/migrations/005_pg_trace_oracle.sql
\ir ../../db/migrations/006_persistent_ledger.sql
\ir ../../db/migrations/007_outbox_relay.sql
\ir ../../db/migrations/008_pii_role_separation.sql
\ir ../../db/migrations/009_partition_access.sql

BEGIN;
CREATE ROLE loyalty_stage_api LOGIN NOINHERIT NOBYPASSRLS;
CREATE ROLE loyalty_stage_relay LOGIN NOINHERIT NOBYPASSRLS;
CREATE ROLE loyalty_stage_verify LOGIN NOINHERIT NOBYPASSRLS;
REVOKE CONNECT ON DATABASE loyalty_stage FROM PUBLIC;
GRANT CONNECT ON DATABASE loyalty_stage TO loyalty_stage_api, loyalty_stage_relay, loyalty_stage_verify;
GRANT loyalty_app_role TO loyalty_stage_api WITH INHERIT FALSE, SET TRUE;
GRANT loyalty_outbox_role TO loyalty_stage_relay WITH INHERIT FALSE, SET TRUE;
GRANT USAGE ON SCHEMA loyalty TO loyalty_stage_verify;
GRANT SELECT ON loyalty.wallet, loyalty.point_lot, loyalty.ledger_tx, loyalty.lot_entry,
    loyalty.command_result, loyalty.outbox TO loyalty_stage_verify;
COMMIT;
