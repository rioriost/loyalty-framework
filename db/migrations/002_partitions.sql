-- =============================================================================
-- Migration 002: Declarative Range Partitions & NVMe Cache-Safe Drop Procedure
-- Target: Azure HorizonDB (PostgreSQL 17 Compatible)
-- Purpose:
--   1. Monthly range partitions for append-only ledger tables:
--      loyalty.ledger_tx, loyalty.lot_entry
--   2. Daily range partitions for transient operational tables:
--      loyalty.command_result, loyalty.outbox
--   3. Maintenance procedure loyalty.maintain_partitions_and_drop_expired()
--      that detaches and drops expired operational partitions instantaneously
--      without VACUUM dead-tuple bloat or Reader NVMe SSD cache pollution.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Monthly Range Partitions for loyalty.ledger_tx
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS loyalty.ledger_tx_2026_07
    PARTITION OF loyalty.ledger_tx
    FOR VALUES FROM ('2026-07-01 00:00:00+00') TO ('2026-08-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.ledger_tx_2026_08
    PARTITION OF loyalty.ledger_tx
    FOR VALUES FROM ('2026-08-01 00:00:00+00') TO ('2026-09-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.ledger_tx_2026_11
    PARTITION OF loyalty.ledger_tx
    FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-12-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.ledger_tx_2026_12
    PARTITION OF loyalty.ledger_tx
    FOR VALUES FROM ('2026-12-01 00:00:00+00') TO ('2027-01-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.ledger_tx_2027_01
    PARTITION OF loyalty.ledger_tx
    FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-02-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.ledger_tx_2027_02
    PARTITION OF loyalty.ledger_tx
    FOR VALUES FROM ('2027-02-01 00:00:00+00') TO ('2027-03-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.ledger_tx_default
    PARTITION OF loyalty.ledger_tx DEFAULT;

-- -----------------------------------------------------------------------------
-- 2. Monthly Range Partitions for loyalty.lot_entry
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS loyalty.lot_entry_2026_07
    PARTITION OF loyalty.lot_entry
    FOR VALUES FROM ('2026-07-01 00:00:00+00') TO ('2026-08-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.lot_entry_2026_08
    PARTITION OF loyalty.lot_entry
    FOR VALUES FROM ('2026-08-01 00:00:00+00') TO ('2026-09-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.lot_entry_2026_11
    PARTITION OF loyalty.lot_entry
    FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-12-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.lot_entry_2026_12
    PARTITION OF loyalty.lot_entry
    FOR VALUES FROM ('2026-12-01 00:00:00+00') TO ('2027-01-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.lot_entry_2027_01
    PARTITION OF loyalty.lot_entry
    FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-02-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.lot_entry_2027_02
    PARTITION OF loyalty.lot_entry
    FOR VALUES FROM ('2027-02-01 00:00:00+00') TO ('2027-03-01 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.lot_entry_default
    PARTITION OF loyalty.lot_entry DEFAULT;

-- -----------------------------------------------------------------------------
-- 3. Daily Range Partitions for loyalty.command_result
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS loyalty.command_result_2026_11_01
    PARTITION OF loyalty.command_result
    FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-11-02 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.command_result_2026_12_10
    PARTITION OF loyalty.command_result
    FOR VALUES FROM ('2026-12-10 00:00:00+00') TO ('2026-12-11 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.command_result_2026_12_11
    PARTITION OF loyalty.command_result
    FOR VALUES FROM ('2026-12-11 00:00:00+00') TO ('2026-12-12 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.command_result_2026_12_12
    PARTITION OF loyalty.command_result
    FOR VALUES FROM ('2026-12-12 00:00:00+00') TO ('2026-12-13 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.command_result_2026_12_13
    PARTITION OF loyalty.command_result
    FOR VALUES FROM ('2026-12-13 00:00:00+00') TO ('2026-12-14 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.command_result_default
    PARTITION OF loyalty.command_result DEFAULT;

-- -----------------------------------------------------------------------------
-- 4. Daily Range Partitions for loyalty.outbox
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS loyalty.outbox_2026_11_01
    PARTITION OF loyalty.outbox
    FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-11-02 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.outbox_2026_12_10
    PARTITION OF loyalty.outbox
    FOR VALUES FROM ('2026-12-10 00:00:00+00') TO ('2026-12-11 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.outbox_2026_12_11
    PARTITION OF loyalty.outbox
    FOR VALUES FROM ('2026-12-11 00:00:00+00') TO ('2026-12-12 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.outbox_2026_12_12
    PARTITION OF loyalty.outbox
    FOR VALUES FROM ('2026-12-12 00:00:00+00') TO ('2026-12-13 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.outbox_2026_12_13
    PARTITION OF loyalty.outbox
    FOR VALUES FROM ('2026-12-13 00:00:00+00') TO ('2026-12-14 00:00:00+00');

CREATE TABLE IF NOT EXISTS loyalty.outbox_default
    PARTITION OF loyalty.outbox DEFAULT;

-- -----------------------------------------------------------------------------
-- 5. Partition Maintenance & Instant Drop Procedure
-- Detaches and drops daily operational partitions (command_result / outbox)
-- whose date suffix (YYYY_MM_DD) is strictly older than (current_date - p_retention_days).
-- Returns the list of dropped partition names.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION loyalty.maintain_partitions_and_drop_expired(
    p_retention_days INT DEFAULT 14
)
RETURNS TABLE(dropped_partition TEXT)
LANGUAGE plpgsql
AS $$
DECLARE
    v_cutoff_date DATE := (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::date - GREATEST(COALESCE(p_retention_days, 14), 1);
    v_rec         RECORD;
    v_part_date   DATE;
    v_parent_name TEXT;
BEGIN
    FOR v_rec IN
        SELECT
            ns.nspname AS schema_name,
            c.relname  AS part_name,
            p.relname  AS parent_name,
            substring(c.relname FROM '([0-9]{4}_[0-9]{2}_[0-9]{2})$') AS date_token
        FROM pg_inherits i
        JOIN pg_class c ON c.oid = i.inhrelid
        JOIN pg_class p ON p.oid = i.inhparent
        JOIN pg_namespace ns ON ns.oid = c.relnamespace
        WHERE ns.nspname = 'loyalty'
          AND p.relname IN ('command_result', 'outbox')
          AND c.relname ~ '_(command_result|outbox)_[0-9]{4}_[0-9]{2}_[0-9]{2}$|^command_result_[0-9]{4}_[0-9]{2}_[0-9]{2}$|^outbox_[0-9]{4}_[0-9]{2}_[0-9]{2}$'
        ORDER BY c.relname ASC
    LOOP
        IF v_rec.date_token IS NOT NULL THEN
            v_part_date := to_date(v_rec.date_token, 'YYYY_MM_DD');
            -- Only drop a partition when its exclusive upper bound (v_part_date + 1 day) is <= cutoff date
            IF (v_part_date + INTERVAL '1 day')::date <= v_cutoff_date THEN
                EXECUTE format(
                    'ALTER TABLE %I.%I DETACH PARTITION %I.%I',
                    v_rec.schema_name,
                    v_rec.parent_name,
                    v_rec.schema_name,
                    v_rec.part_name
                );
                EXECUTE format(
                    'DROP TABLE IF EXISTS %I.%I',
                    v_rec.schema_name,
                    v_rec.part_name
                );
                dropped_partition := format('%s.%s', v_rec.schema_name, v_rec.part_name);
                RETURN NEXT;
            END IF;
        END IF;
    END LOOP;
    RETURN;
END;
$$;
