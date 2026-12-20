BEGIN;
SET LOCAL search_path = pg_catalog;

CREATE FUNCTION loyalty.restrict_ledger_partition_access(p_partition regclass)
RETURNS void
LANGUAGE plpgsql SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    partition_owner oid;
    grantee oid;
BEGIN
    SELECT c.relowner INTO partition_owner
    FROM pg_class c
    WHERE c.oid = p_partition AND c.relispartition
      AND EXISTS (
          SELECT FROM pg_partition_ancestors(p_partition) AS ancestor(relid)
          WHERE ancestor.relid IN ('loyalty.ledger_tx'::regclass, 'loyalty.lot_entry'::regclass,
                                  'loyalty.command_result'::regclass, 'loyalty.outbox'::regclass)
      );
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Expected a ledger partition, got %', p_partition USING ERRCODE = '22023';
    END IF;
    IF NOT pg_has_role(partition_owner, 'USAGE') OR EXISTS (
        SELECT FROM pg_roles
        WHERE rolname IN ('loyalty_app_role', 'loyalty_worker_role', 'loyalty_outbox_role',
                          'loyalty_cs_operator', 'loyalty_priv_audit')
          AND pg_has_role(oid, partition_owner, 'MEMBER')
    ) THEN
        RAISE EXCEPTION 'Ledger partition % must be held by an administrative owner', p_partition
            USING ERRCODE = '42501';
    END IF;

    FOR grantee IN
        SELECT acl.grantee FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) acl
         WHERE c.oid = p_partition AND acl.grantee <> partition_owner
        UNION
        SELECT acl.grantee FROM pg_attribute a CROSS JOIN LATERAL aclexplode(a.attacl) acl
         WHERE a.attrelid = p_partition AND NOT a.attisdropped AND acl.grantee <> partition_owner
    LOOP
        -- A table revoke also removes the corresponding column privileges.
        EXECUTE format('REVOKE ALL PRIVILEGES ON TABLE %s FROM %s CASCADE', p_partition,
                       CASE WHEN grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(grantee)) END);
    END LOOP;

    -- Predefined cluster roles can convey access even without a relation ACL.
    IF EXISTS (
        SELECT FROM pg_roles
        WHERE rolname IN ('loyalty_app_role', 'loyalty_worker_role', 'loyalty_outbox_role',
                          'loyalty_cs_operator', 'loyalty_priv_audit')
          AND (has_table_privilege(oid, p_partition, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
               OR has_any_column_privilege(oid, p_partition, 'SELECT,INSERT,UPDATE,REFERENCES'))
    ) THEN
        RAISE EXCEPTION 'A runtime role still has direct access to ledger partition %', p_partition
            USING ERRCODE = '42501';
    END IF;
END
$$;

REVOKE ALL ON FUNCTION loyalty.restrict_ledger_partition_access(regclass)
    FROM PUBLIC, loyalty_app_role, loyalty_worker_role, loyalty_outbox_role, loyalty_cs_operator, loyalty_priv_audit;

-- Block concurrent attachment while normalizing all current descendants, including DEFAULT.
LOCK TABLE loyalty.ledger_tx, loyalty.lot_entry, loyalty.command_result, loyalty.outbox
    IN SHARE UPDATE EXCLUSIVE MODE;

DO $$
DECLARE child regclass;
BEGIN
    FOR child IN
        SELECT tree.relid
        FROM unnest(ARRAY['loyalty.ledger_tx', 'loyalty.lot_entry',
                          'loyalty.command_result', 'loyalty.outbox']::regclass[]) AS parent(relid)
        CROSS JOIN LATERAL pg_partition_tree(parent.relid) AS tree
        WHERE tree.level > 0
    LOOP
        PERFORM loyalty.restrict_ledger_partition_access(child);
    END LOOP;
END
$$;

-- Provision ranges before they receive traffic. PostgreSQL rejects overlap or
-- rows in DEFAULT belonging to the new range instead of moving data implicitly.
-- When attaching a prepared table, call restrict_ledger_partition_access for
-- it and every attached descendant in the same transaction as ATTACH PARTITION.
CREATE FUNCTION loyalty.provision_ledger_partition(p_parent regclass, p_start date)
RETURNS regclass
LANGUAGE plpgsql SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
SET TimeZone = 'UTC'
SET DateStyle = 'ISO, YMD'
AS $$
DECLARE
    parent_name text;
    child_name text;
    upper_bound date;
    child regclass;
BEGIN
    IF p_start IS NULL OR p_start < DATE '0001-01-01' OR p_start > DATE '9999-12-31' THEN
        RAISE EXCEPTION 'Expected a finite partition start date' USING ERRCODE = '22023';
    END IF;
    CASE p_parent
        WHEN 'loyalty.ledger_tx'::regclass THEN parent_name := 'ledger_tx';
        WHEN 'loyalty.lot_entry'::regclass THEN parent_name := 'lot_entry';
        WHEN 'loyalty.command_result'::regclass THEN parent_name := 'command_result';
        WHEN 'loyalty.outbox'::regclass THEN parent_name := 'outbox';
        ELSE RAISE EXCEPTION 'Unsupported ledger partition parent: %', p_parent USING ERRCODE = '22023';
    END CASE;

    IF parent_name IN ('ledger_tx', 'lot_entry') THEN
        IF extract(day FROM p_start) <> 1 THEN
            RAISE EXCEPTION 'Monthly partitions must start on the first day' USING ERRCODE = '22023';
        END IF;
        child_name := parent_name || '_' || to_char(p_start::timestamp, 'YYYY_MM');
        upper_bound := (p_start + INTERVAL '1 month')::date;
    ELSE
        child_name := parent_name || '_' || to_char(p_start::timestamp, 'YYYY_MM_DD');
        upper_bound := p_start + 1;
    END IF;

    EXECUTE format('CREATE TABLE loyalty.%I PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
                   child_name, p_parent, p_start::timestamptz, upper_bound::timestamptz);
    child := format('loyalty.%I', child_name)::regclass;
    -- Remove creator default ACLs atomically; parent privileges are unchanged.
    PERFORM loyalty.restrict_ledger_partition_access(child);
    RETURN child;
END
$$;

REVOKE ALL ON FUNCTION loyalty.provision_ledger_partition(regclass, date)
    FROM PUBLIC, loyalty_app_role, loyalty_worker_role, loyalty_outbox_role, loyalty_cs_operator, loyalty_priv_audit;

COMMIT;
