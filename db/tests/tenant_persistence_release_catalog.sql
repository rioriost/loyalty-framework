BEGIN READ ONLY;
SET LOCAL search_path = pg_catalog;

WITH app AS (
    SELECT oid, rolsuper, rolbypassrls, rolcanlogin, rolcreaterole
    FROM pg_roles
    WHERE rolname = 'loyalty_app_role'
), relations AS (
    SELECT c.*, format('%I.%I', n.nspname, c.relname) AS name
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname IN ('loyalty', 'fabric_sync', 'pii_vault', 'control_plane')
      AND c.relkind IN ('r', 'p', 'v', 'm', 'f') AND NOT c.relispartition
), children AS (
    SELECT r.name AS parent, child.oid, child.relowner, child.relacl, child.oid::regclass::text AS name
    FROM relations r
    CROSS JOIN LATERAL pg_partition_tree(r.oid) AS tree
    JOIN pg_class child ON child.oid = tree.relid
    WHERE tree.level > 0
)
SELECT jsonb_build_object(
    'version', current_setting('server_version_num')::int,
    'restricted_app', NOT (app.rolsuper OR app.rolbypassrls OR app.rolcanlogin OR app.rolcreaterole),
    'relations', (
        SELECT jsonb_object_agg(r.name, jsonb_build_object(
            'kind', r.relkind,
            'rls', r.relrowsecurity,
            'forced', r.relforcerowsecurity,
            'tenant_key', EXISTS (
                SELECT FROM pg_attribute a
                WHERE a.attrelid = r.oid AND a.attname = 'tenant_id' AND NOT a.attisdropped
                  AND a.atttypid = 'text'::regtype AND (r.relkind = 'v' OR a.attnotnull)
            ),
            'app_owner', pg_has_role(app.oid, r.relowner, 'USAGE')
                         OR pg_has_role(app.oid, r.relowner, 'SET'),
            'app_delete_or_truncate', has_table_privilege(app.oid, r.oid, 'DELETE,TRUNCATE'),
            'invoker', COALESCE('security_invoker=true' = ANY (r.reloptions), false),
            'policies', COALESCE((
                SELECT jsonb_agg(jsonb_build_array(
                    p.polcmd, p.polpermissive, pg_get_expr(p.polqual, p.polrelid),
                    pg_get_expr(p.polwithcheck, p.polrelid)
                ) ORDER BY p.polname)
                FROM pg_policy p
                WHERE p.polrelid = r.oid AND EXISTS (
                    SELECT FROM unnest(p.polroles) AS roles(role_oid)
                    WHERE CASE WHEN role_oid = 0 THEN true
                               ELSE pg_has_role(app.oid, role_oid, 'USAGE') END
                )
            ), '[]'::jsonb)
        ))
        FROM relations r
    ),
    'children', (
        SELECT jsonb_object_agg(parent, partition_acls) FROM (
            SELECT parent, jsonb_object_agg(name,
                EXISTS (
                    SELECT FROM pg_roles svc
                    WHERE svc.rolname IN ('loyalty_app_role', 'loyalty_worker_role', 'loyalty_outbox_role',
                                          'loyalty_cs_operator', 'loyalty_priv_audit')
                      AND (pg_has_role(svc.oid, c.relowner, 'MEMBER')
                           OR has_table_privilege(svc.oid, c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
                           OR has_any_column_privilege(svc.oid, c.oid, 'SELECT,INSERT,UPDATE,REFERENCES'))
                )
                OR EXISTS (SELECT FROM aclexplode(c.relacl) acl WHERE acl.grantee <> c.relowner)
                OR EXISTS (
                    SELECT FROM pg_attribute a CROSS JOIN LATERAL aclexplode(a.attacl) acl
                    WHERE a.attrelid = c.oid AND NOT a.attisdropped AND acl.grantee <> c.relowner
                )
            ) AS partition_acls
            FROM children c GROUP BY parent
        ) grouped
    ),
    'app_definers', (
        SELECT COALESCE(jsonb_agg(p.oid::regprocedure::text ORDER BY p.oid::regprocedure::text), '[]'::jsonb)
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname IN ('loyalty', 'pii_vault', 'fabric_sync', 'control_plane')
          AND p.prosecdef AND has_function_privilege(app.oid, p.oid, 'EXECUTE')
          AND has_schema_privilege(app.oid, n.oid, 'USAGE')
    ),
    'app_trace_reset', has_function_privilege(app.oid, 'loyalty.eval_trace_pg(jsonb)', 'EXECUTE')
) FROM app;
ROLLBACK;
