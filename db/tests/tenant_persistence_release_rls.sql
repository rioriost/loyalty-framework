BEGIN;
SET LOCAL TIME ZONE 'UTC';

-- Seed both real tables under the fixture administrator without setting the tenant GUC.
INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id, available_balance)
VALUES ('', :'fixture', 'fixture-program', 'fixture-member', 3),
       (:'tenant_a', :'fixture', 'fixture-program', 'fixture-member', 11),
       (:'tenant_b', :'fixture', 'fixture-program', 'fixture-member', 29);

INSERT INTO loyalty.ledger_tx
    (tenant_id, tx_id, wallet_id, wallet_seq, tx_kind, net_points, idempotency_key, tx_epoch, created_at)
SELECT tenant_id, :'fixture', :'fixture', 1, 'EARN', available_balance, :'fixture', 1784160000,
       '2026-07-16T00:00:00Z'
FROM loyalty.wallet WHERE wallet_id = :'fixture';

-- Distinct wallet keys ensure denied reassignment cannot be masked by a unique constraint.
INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id)
VALUES ('', :'fixture' || '-assignment', 'fixture-program', 'fixture-member'),
       (:'tenant_a', :'fixture' || '-assignment-a', 'fixture-program', 'fixture-member'),
       (:'tenant_b', :'fixture' || '-assignment-b', 'fixture-program', 'fixture-member');

CREATE FUNCTION pg_temp.tenant_persistence_insert(target text, fixture text) RETURNS text
LANGUAGE plpgsql SECURITY INVOKER AS $$
BEGIN
    INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id)
    VALUES (target, fixture || '-insert', 'fixture-program', 'fixture-member');
    RETURN 'applied';
EXCEPTION WHEN insufficient_privilege THEN
    RETURN SQLSTATE;
END;
$$;

CREATE FUNCTION pg_temp.tenant_persistence_reassign(old_tenant text, new_tenant text, source_wallet text)
RETURNS text LANGUAGE plpgsql SECURITY INVOKER AS $$
BEGIN
    UPDATE loyalty.wallet SET tenant_id = new_tenant
    WHERE tenant_id = old_tenant AND wallet_id = source_wallet;
    RETURN CASE WHEN FOUND THEN 'applied' ELSE 'hidden' END;
EXCEPTION WHEN insufficient_privilege THEN
    RETURN SQLSTATE;
END;
$$;

SET LOCAL ROLE loyalty_app_role;
\if :set_context
SET LOCAL app.tenant_id TO :'context';
\endif

SELECT jsonb_build_object(
    'role', current_user,
    'raw_context', current_setting('app.tenant_id', true),
    'effective_context', loyalty.current_tenant_id(),
    'rls_active', row_security_active('loyalty.wallet') AND row_security_active('loyalty.ledger_tx'),
    'selected', (
        SELECT COALESCE(jsonb_agg(tenant_id ORDER BY tenant_id COLLATE "C"), '[]'::jsonb)
        FROM loyalty.wallet WHERE wallet_id = :'fixture'
    ),
    'ledger_selected', (
        SELECT COALESCE(jsonb_agg(tenant_id ORDER BY tenant_id COLLATE "C"), '[]'::jsonb)
        FROM loyalty.ledger_tx WHERE tx_id = :'fixture'
    ),
    'view_selected', (
        SELECT COALESCE(jsonb_agg(tenant_id ORDER BY tenant_id COLLATE "C"), '[]'::jsonb)
        FROM loyalty.transaction_record WHERE tx_id = :'fixture'
    )
) AS observed \gset

WITH updated AS (
    UPDATE loyalty.wallet SET available_balance = available_balance + 1
    WHERE wallet_id = :'fixture' RETURNING tenant_id
)
SELECT COALESCE(jsonb_agg(tenant_id ORDER BY tenant_id COLLATE "C"), '[]'::jsonb) AS updated
FROM updated \gset

SELECT jsonb_build_object(
    'insert', jsonb_build_array(
        pg_temp.tenant_persistence_insert('', :'fixture'),
        pg_temp.tenant_persistence_insert(:'tenant_a', :'fixture'),
        pg_temp.tenant_persistence_insert(:'tenant_b', :'fixture'),
        pg_temp.tenant_persistence_insert(:'tenant_c', :'fixture')
    ),
    'reassign', jsonb_build_array(
        pg_temp.tenant_persistence_reassign(:'tenant_a', :'tenant_b', :'fixture' || '-assignment-a'),
        pg_temp.tenant_persistence_reassign(:'tenant_b', :'tenant_a', :'fixture' || '-assignment-b'),
        pg_temp.tenant_persistence_reassign(:'tenant_a', :'tenant_a', :'fixture' || '-assignment-a'),
        pg_temp.tenant_persistence_reassign(:'tenant_b', :'tenant_b', :'fixture' || '-assignment-b'),
        pg_temp.tenant_persistence_reassign('', :'tenant_a', :'fixture' || '-assignment')
    )
) AS writes \gset

RESET ROLE;
SELECT :'observed'::jsonb || :'writes'::jsonb || jsonb_build_object(
    'updated', :'updated'::jsonb,
    'balances', jsonb_agg(jsonb_build_object('tenant', tenant_id, 'balance', available_balance)
                         ORDER BY tenant_id COLLATE "C")
)
FROM loyalty.wallet WHERE wallet_id = :'fixture';

ROLLBACK;
