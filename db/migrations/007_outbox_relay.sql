BEGIN;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'loyalty_outbox_role') THEN
        CREATE ROLE loyalty_outbox_role NOLOGIN NOBYPASSRLS;
    END IF;
END
$$;

GRANT USAGE ON SCHEMA loyalty TO loyalty_outbox_role;
GRANT SELECT ON loyalty.outbox TO loyalty_outbox_role;
GRANT SELECT (tenant_id, wallet_id, outbox_watermark_seq) ON loyalty.wallet TO loyalty_outbox_role;
GRANT UPDATE (lease_owner, lease_until, published_at) ON loyalty.outbox TO loyalty_outbox_role;

CREATE INDEX idx_outbox_relay_claim
    ON loyalty.outbox (tenant_id, created_at, event_id) WHERE published_at IS NULL;

-- A managed PostgreSQL schema owner may not have BYPASSRLS. Scope global
-- reads for routing and retention to the migration owner, not to the relay.
CREATE POLICY outbox_owner_read ON loyalty.outbox FOR SELECT TO CURRENT_USER USING (true);
CREATE POLICY outbox_wallet_owner_read ON loyalty.wallet FOR SELECT TO CURRENT_USER USING (true);

-- Only routing keys cross tenant boundaries. Claims and acknowledgements use tenant RLS.
CREATE FUNCTION loyalty.discover_outbox_relay_tenants(p_after TEXT)
RETURNS TABLE(tenant_id TEXT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, loyalty
SET row_security = on
AS $$
    SELECT DISTINCT o.tenant_id COLLATE "C"
      FROM loyalty.outbox o
      JOIN loyalty.wallet w USING (tenant_id, wallet_id)
     WHERE o.tenant_id COLLATE "C" > p_after
       AND o.published_at IS NULL
       AND (o.lease_until IS NULL OR o.lease_until <= statement_timestamp())
       AND o.wallet_seq > w.outbox_watermark_seq
     ORDER BY 1
     LIMIT 16
$$;

REVOKE ALL ON FUNCTION loyalty.discover_outbox_relay_tenants(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION loyalty.discover_outbox_relay_tenants(TEXT) TO loyalty_outbox_role;

CREATE OR REPLACE FUNCTION loyalty.maintain_partitions_and_drop_expired(p_retention_days INT DEFAULT 14)
RETURNS TABLE(dropped_partition TEXT)
LANGUAGE plpgsql
SET search_path = pg_catalog, loyalty
SET row_security = on
AS $$
DECLARE
    cutoff DATE := (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::date - GREATEST(COALESCE(p_retention_days, 14), 1);
    part RECORD;
    pending BOOL;
BEGIN
    FOR part IN
        SELECT child.relname AS child_name, parent.relname AS parent_name,
               to_date(substring(child.relname FROM '([0-9]{4}_[0-9]{2}_[0-9]{2})$'), 'YYYY_MM_DD') AS part_date
          FROM pg_inherits i
          JOIN pg_class child ON child.oid = i.inhrelid
          JOIN pg_class parent ON parent.oid = i.inhparent
         WHERE parent.oid IN ('loyalty.command_result'::regclass, 'loyalty.outbox'::regclass)
           AND child.relnamespace = 'loyalty'::regnamespace
           AND child.relname ~ '^(command_result|outbox)_[0-9]{4}_[0-9]{2}_[0-9]{2}$'
         ORDER BY child.relname
    LOOP
        IF part.part_date + 1 > cutoff THEN
            CONTINUE;
        END IF;
        IF part.parent_name = 'outbox' THEN
            -- Prevent writes between the pending-row check and partition detach.
            LOCK TABLE ONLY loyalty.outbox IN ACCESS EXCLUSIVE MODE;
            EXECUTE format('LOCK TABLE loyalty.%I IN ACCESS EXCLUSIVE MODE', part.child_name);
            EXECUTE format(
                'SELECT EXISTS (
                    SELECT 1 FROM loyalty.%I o
                    LEFT JOIN loyalty.wallet w USING (tenant_id, wallet_id)
                    WHERE o.published_at IS NULL
                      AND (w.outbox_watermark_seq IS NULL OR o.wallet_seq > w.outbox_watermark_seq)
                )', part.child_name
            ) INTO pending;
            IF pending THEN
                CONTINUE;
            END IF;
        END IF;
        EXECUTE format('ALTER TABLE loyalty.%I DETACH PARTITION loyalty.%I', part.parent_name, part.child_name);
        EXECUTE format('DROP TABLE loyalty.%I', part.child_name);
        dropped_partition := format('loyalty.%I', part.child_name);
        RETURN NEXT;
    END LOOP;
END
$$;

REVOKE ALL ON FUNCTION loyalty.maintain_partitions_and_drop_expired(INT) FROM PUBLIC;

COMMIT;
