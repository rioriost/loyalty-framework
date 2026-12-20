\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL TIME ZONE 'UTC';
SELECT :'wallet_id' COLLATE "C" ~ '^bench-replay-[A-Za-z0-9_-]{1,40}$' AS synthetic_wallet
\gset
\if :synthetic_wallet
\else
    DO $$ BEGIN RAISE EXCEPTION 'Recovery export requires a bench-replay synthetic wallet ID'; END $$;
\endif
SELECT set_config('app.tenant_id', :'tenant_id', true) AS snapshot_tenant
\gset

-- The same worker envelope is exported as a business row and hashed for receipt comparison.
WITH outbox AS (
    SELECT event_id, published_at, jsonb_build_object(
               'tenant_id', tenant_id, 'event_id', event_id, 'wallet_id', wallet_id,
               'wallet_seq', wallet_seq, 'event_type', event_type, 'payload', payload_json
           ) AS envelope
      FROM loyalty.outbox
     WHERE tenant_id = :'tenant_id' AND wallet_id = :'wallet_id'
)
SELECT jsonb_build_object(
    'schema', 1,
    'tenant_id', :'tenant_id'::text,
    'wallet_id', :'wallet_id'::text,
    'captured_at', statement_timestamp(),
    -- Keep the business projections aligned with run_local_pitr.py's historical snapshot.
    'ledger', jsonb_build_object(
        'wallet', (
            SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]'::jsonb)
              FROM (SELECT wallet_id, wallet_seq, available_balance, pending_balance, review_debt_total
                      FROM loyalty.wallet
                     WHERE tenant_id = :'tenant_id' AND wallet_id = :'wallet_id') AS r
        ),
        'point_lot', (
            SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]'::jsonb)
              FROM (SELECT lot_id, source_tx_id, earned_epoch, expires_epoch, initial_points,
                           remaining_points, expired_points, clawed_back_points
                      FROM loyalty.point_lot
                     WHERE tenant_id = :'tenant_id' AND wallet_id = :'wallet_id') AS r
        ),
        'ledger_tx', (
            SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]'::jsonb)
              FROM (SELECT wallet_id, tx_id, wallet_seq, tx_kind, net_points, ref_tx_id, idempotency_key,
                           deltas, actor_id, approver_id, review_shortfall, adjustment_reason, tx_epoch
                      FROM loyalty.ledger_tx
                     WHERE tenant_id = :'tenant_id' AND wallet_id = :'wallet_id') AS r
        ),
        'lot_entry', (
            SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]'::jsonb)
              FROM (SELECT entry_id, tx_id, lot_id, delta_points, reason, returnable_remaining, alloc_seq
                      FROM loyalty.lot_entry
                     WHERE tenant_id = :'tenant_id' AND wallet_id = :'wallet_id') AS r
        ),
        'idempotency_index', (
            SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]'::jsonb)
              FROM (SELECT idempotency_key, tx_id, status_code, request_payload
                      FROM loyalty.idempotency_index
                     WHERE tenant_id = :'tenant_id' AND wallet_id = :'wallet_id') AS r
        ),
        'command_result', (
            SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]'::jsonb)
              FROM (SELECT wallet_id, idempotency_key, tx_id, status_code, response_json
                      FROM loyalty.command_result
                     WHERE tenant_id = :'tenant_id' AND wallet_id = :'wallet_id') AS r
        ),
        'tx_lookup', (
            SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]'::jsonb)
              FROM (SELECT wallet_id, tx_id, tx_kind, net_points
                      FROM loyalty.tx_lookup
                     WHERE tenant_id = :'tenant_id' AND wallet_id = :'wallet_id') AS r
        ),
        'outbox', (
            SELECT COALESCE(jsonb_agg(envelope ORDER BY envelope), '[]'::jsonb) FROM outbox
        )
    ),
    'outbox_delivery', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                   'event_id', event_id, 'published_at', published_at,
                   'payload_sha256', encode(sha256(convert_to(envelope::text, 'UTF8')), 'hex')
               ) ORDER BY event_id COLLATE "C", published_at, envelope), '[]'::jsonb)
          FROM outbox
    )
);
ROLLBACK;
