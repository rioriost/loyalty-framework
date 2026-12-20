BEGIN;
SET LOCAL ROLE loyalty_app_role;
SET LOCAL app.tenant_id = :'tenant';
SET LOCAL TIME ZONE 'UTC';

SELECT candidate AS wallet_id
  FROM generate_series(1, 128) AS i(n)
 CROSS JOIN LATERAL (SELECT 'campaign-release-wallet-' || i.n AS candidate) AS w
 WHERE loyalty.compute_budget_shard(candidate, 3) = :'selected_shard'::integer
 ORDER BY i.n LIMIT 1
\gset

INSERT INTO loyalty.campaign_rule (
    tenant_id, campaign_id, program_id, campaign_name, bonus_rate_bps,
    total_budget_points, shard_count, starts_at, ends_at
)
SELECT :'tenant', c.id, 'prog-std', c.id, 10000, c.total, 3,
       to_timestamp(:'starts_at'::bigint), to_timestamp(:'ends_at'::bigint)
  FROM (VALUES
    ('budget-release', (SELECT SUM(remaining_points)
        FROM jsonb_to_recordset(:'shards'::jsonb) AS s(remaining_points bigint))),
    ('budget-decoy', 100::bigint)
  ) AS c(id, total);

INSERT INTO loyalty.campaign_budget_shard (
    tenant_id, campaign_id, shard_id, allocated_points, remaining_points, updated_at
)
SELECT :'tenant', 'budget-release', shard_id, remaining_points, remaining_points, '2000-01-01+00'::timestamptz
  FROM jsonb_to_recordset(:'shards'::jsonb) AS s(shard_id integer, remaining_points bigint)
UNION ALL
SELECT :'tenant', 'budget-decoy', :'selected_shard'::integer, 100, 100, '2000-01-01+00';

CREATE FUNCTION pg_temp.campaign_release_snapshot(p_tenant TEXT)
RETURNS JSONB
LANGUAGE sql
AS $$
SELECT jsonb_build_object(
    'shards', (SELECT COALESCE(jsonb_agg(to_jsonb(s) ORDER BY campaign_id, shard_id), '[]')
        FROM loyalty.campaign_budget_shard s WHERE tenant_id = p_tenant),
    'wallets', (SELECT COALESCE(jsonb_agg(to_jsonb(w) ORDER BY wallet_id), '[]')
        FROM loyalty.wallet w WHERE tenant_id = p_tenant),
    'lots', (SELECT COALESCE(jsonb_agg(to_jsonb(l) ORDER BY lot_id), '[]')
        FROM loyalty.point_lot l WHERE tenant_id = p_tenant),
    'keys', (SELECT COALESCE(jsonb_agg(to_jsonb(i) ORDER BY idempotency_key), '[]')
        FROM loyalty.idempotency_index i WHERE tenant_id = p_tenant),
    'receipts', (SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY idempotency_key, created_at), '[]')
        FROM loyalty.command_result r WHERE tenant_id = p_tenant),
    'transactions', (SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY tx_id), '[]')
        FROM loyalty.tx_lookup t WHERE tenant_id = p_tenant),
    'ledger', (SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY wallet_seq), '[]')
        FROM loyalty.ledger_tx t WHERE tenant_id = p_tenant),
    'entries', (SELECT COALESCE(jsonb_agg(to_jsonb(e) ORDER BY entry_id), '[]')
        FROM loyalty.lot_entry e WHERE tenant_id = p_tenant),
    'outbox', (SELECT COALESCE(jsonb_agg(to_jsonb(o) ORDER BY event_id), '[]')
        FROM loyalty.outbox o WHERE tenant_id = p_tenant),
    'reviews', (SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY case_id), '[]')
        FROM loyalty.review_case r WHERE tenant_id = p_tenant)
)
$$;

CREATE FUNCTION pg_temp.campaign_release_post(p_tenant TEXT, p_wallet TEXT, p_command JSONB)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE result JSONB;
BEGIN
    BEGIN
        result := loyalty.post_wallet_command(p_tenant, p_wallet, p_command);
    EXCEPTION WHEN SQLSTATE 'L0004' OR SQLSTATE 'L0005' OR SQLSTATE 'L0001' THEN
        result := jsonb_build_object('sqlstate', SQLSTATE, 'message', SQLERRM);
    END;
    RETURN jsonb_build_object('result', result, 'snapshot', pg_temp.campaign_release_snapshot(p_tenant));
END
$$;

SELECT jsonb_build_object(
    'server_version_num', current_setting('server_version_num')::integer,
    'role', current_user,
    'tenant', current_setting('app.tenant_id'),
    'wallet_id', :'wallet_id',
    'selected_shard', loyalty.compute_budget_shard(:'wallet_id', 3),
    'snapshot', pg_temp.campaign_release_snapshot(:'tenant')
)::text;

SAVEPOINT campaign_release;
SELECT format('SELECT pg_temp.campaign_release_post(%L, %L, %L::jsonb)::text;',
              :'tenant', :'wallet_id', cmd)
  FROM jsonb_array_elements(:'commands'::jsonb) WITH ORDINALITY AS c(cmd, n)
 ORDER BY n
\gexec
ROLLBACK TO SAVEPOINT campaign_release;

SELECT pg_temp.campaign_release_snapshot(:'tenant')::text;
ROLLBACK;
