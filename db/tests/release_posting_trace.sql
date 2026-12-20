BEGIN;
SET LOCAL ROLE loyalty_app_role;
SET LOCAL app.tenant_id = :'tenant';

CREATE FUNCTION pg_temp.release_post_trace(p_tenant TEXT, p_wallet TEXT, p_commands JSONB)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    cmd JSONB;
    step_result JSONB;
    steps JSONB := '[]';
BEGIN
    FOR cmd IN SELECT item FROM jsonb_array_elements(p_commands) WITH ORDINALITY AS c(item, n) ORDER BY n
    LOOP
        BEGIN
            step_result := loyalty.post_wallet_command(p_tenant, p_wallet, cmd);
        EXCEPTION WHEN SQLSTATE 'L0001' OR SQLSTATE 'L0007' THEN
            step_result := jsonb_build_object('sqlstate', SQLSTATE, 'message', SQLERRM);
        END;
        steps := steps || jsonb_build_array(step_result);
    END LOOP;
    RETURN steps;
END
$$;

SELECT pg_temp.release_post_trace(:'tenant', :'wallet', :'commands'::jsonb)::text;

SELECT jsonb_build_object(
    'server_version_num', current_setting('server_version_num')::integer,
    'role', current_user,
    'wallet', (SELECT to_jsonb(w) FROM (
        SELECT wallet_seq, available_balance, review_debt_total
          FROM loyalty.wallet WHERE tenant_id = :'tenant' AND wallet_id = :'wallet'
    ) AS w),
    'lots', (SELECT COALESCE(jsonb_agg(to_jsonb(l) ORDER BY lot_id COLLATE "C"), '[]')
        FROM (
            SELECT lot_id, earned_epoch AS earned_at, expires_epoch AS expires_at, initial_points,
                   remaining_points, expired_points, clawed_back_points
              FROM loyalty.point_lot WHERE tenant_id = :'tenant' AND wallet_id = :'wallet'
        ) AS l),
    'ledger', (SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY wallet_seq), '[]')
        FROM loyalty.transaction_record t WHERE tenant_id = :'tenant' AND wallet_id = :'wallet'),
    'lot_entries', (SELECT COALESCE(jsonb_agg(to_jsonb(e)
        ORDER BY tx_id COLLATE "C", lot_id COLLATE "C", delta, reason COLLATE "C"), '[]')
        FROM (
            SELECT tx_id, lot_id, delta_points AS delta, reason
              FROM loyalty.lot_entry WHERE tenant_id = :'tenant' AND wallet_id = :'wallet'
        ) AS e),
    'outbox', (SELECT COALESCE(jsonb_agg(to_jsonb(o) ORDER BY wallet_seq), '[]')
        FROM (
            SELECT event_id, wallet_seq, event_type, payload_json
              FROM loyalty.outbox WHERE tenant_id = :'tenant' AND wallet_id = :'wallet'
        ) AS o),
    'reviews', (SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY source_tx_id COLLATE "C"), '[]')
        FROM (
            SELECT source_tx_id, shortfall_points
              FROM loyalty.review_case WHERE tenant_id = :'tenant' AND wallet_id = :'wallet'
        ) AS r)
)::text;

ROLLBACK;
