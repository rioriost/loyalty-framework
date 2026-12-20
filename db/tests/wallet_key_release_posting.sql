BEGIN;
SET LOCAL ROLE loyalty_app_role;

CREATE FUNCTION pg_temp.wallet_key_release_posts(p_inputs JSONB)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    item JSONB;
    output JSONB := '[]';
    result JSONB;
    tenant TEXT;
BEGIN
    FOR item IN SELECT value FROM jsonb_array_elements(p_inputs) WITH ORDINALITY AS p(value, n) ORDER BY n
    LOOP
        tenant := item->>'tenant_id';
        PERFORM set_config('app.tenant_id', COALESCE(item->>'context', tenant), true);
        BEGIN
            result := loyalty.post_wallet_command(tenant, item->>'wallet_id', item->'command');
        EXCEPTION WHEN SQLSTATE 'L0001' OR SQLSTATE 'L0002' OR SQLSTATE 'L0003'
                       OR SQLSTATE 'L0006' OR SQLSTATE 'L0007' OR SQLSTATE '42501'
                       OR SQLSTATE '22023' THEN
            result := jsonb_build_object('sqlstate', SQLSTATE, 'message', SQLERRM);
        END;
        output := output || jsonb_build_array(result);
    END LOOP;
    RETURN output;
END
$$;

CREATE FUNCTION pg_temp.wallet_key_release_snapshot(tenant TEXT)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM set_config('app.tenant_id', tenant, true);
    RETURN jsonb_build_object(
        'wallets', COALESCE((SELECT jsonb_object_agg(wallet_id, jsonb_build_object(
            'wallet_seq', wallet_seq, 'available_balance', available_balance, 'review_debt_total', review_debt_total))
            FROM loyalty.wallet WHERE tenant_id = tenant), '{}'),
        'lots', COALESCE((SELECT jsonb_object_agg(lot_id, jsonb_build_object(
            'wallet_id', wallet_id, 'source_tx_id', source_tx_id, 'expires_at', expires_epoch,
            'remaining_points', remaining_points, 'clawed_back_points', clawed_back_points))
            FROM loyalty.point_lot WHERE tenant_id = tenant), '{}'),
        'transactions', COALESCE((SELECT jsonb_object_agg(k.tx_id, jsonb_build_object(
            'wallet_id', k.wallet_id, 'tx_kind', k.tx_kind, 'target_lot_id', k.target_lot_id, 'ref_tx_id', t.ref_tx_id))
            FROM loyalty.tx_lookup k LEFT JOIN loyalty.transaction_record t
              ON (t.tenant_id, t.tx_id) = (k.tenant_id, k.tx_id)
            WHERE k.tenant_id = tenant), '{}'),
        'keys', COALESCE((SELECT jsonb_object_agg(idempotency_key, jsonb_build_object(
            'wallet_id', wallet_id, 'tx_id', tx_id, 'status_code', status_code, 'request_payload', request_payload))
            FROM loyalty.idempotency_index WHERE tenant_id = tenant), '{}'),
        'receipt_count', (SELECT count(*) FROM loyalty.command_result WHERE tenant_id = tenant),
        'ledger_count', (SELECT count(*) FROM loyalty.ledger_tx WHERE tenant_id = tenant),
        'outbox_count', (SELECT count(*) FROM loyalty.outbox WHERE tenant_id = tenant)
    );
END
$$;

SELECT jsonb_build_object('server_version_num', current_setting('server_version_num')::integer,
                          'role', current_user)::text;
SELECT pg_temp.wallet_key_release_posts(:'posts'::jsonb)::text;
SELECT jsonb_object_agg(tenant, pg_temp.wallet_key_release_snapshot(tenant))::text
    FROM jsonb_array_elements_text(:'tenants'::jsonb) AS t(tenant);

WITH expected AS (
    SELECT n, hashtextextended(item::text, 2) AS lock_key
        FROM jsonb_array_elements(:'lot_locks'::jsonb) WITH ORDINALITY AS l(item, n)
)
SELECT COALESCE(jsonb_agg(EXISTS (
    SELECT 1 FROM pg_locks
    WHERE locktype = 'advisory' AND pid = pg_backend_pid() AND granted AND objsubid = 1
      AND classid::bigint = ((expected.lock_key >> 32) & 4294967295)
      AND objid::bigint = (expected.lock_key & 4294967295)
) ORDER BY n), '[]')::text
FROM expected;

ROLLBACK;
