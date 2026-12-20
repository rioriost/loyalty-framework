\set ON_ERROR_STOP on
\if :{?wallet_count}
\else
    \set wallet_count 1000000
\endif

SELECT length(:'tenant_id') BETWEEN 1 AND 512
   AND :'fixture_id' ~ '^[A-Za-z0-9_-]{1,40}$'
   AND :'wallet_count'::integer BETWEEN 1 AND 1000000 AS fixture_valid
\gset
\if :fixture_valid
\else
    DO $$ BEGIN RAISE EXCEPTION 'Invalid staging fixture parameters'; END $$;
\endif

BEGIN;
SELECT set_config('app.tenant_id', :'tenant_id', true) AS fixture_tenant
\gset

-- An opening snapshot: no transactions, idempotency records, or delivery traffic.
CREATE TEMP VIEW seed_stamp_wallet AS
SELECT 'bench-fixture-' || :'fixture_id' || '-' || n AS wallet_id,
       CASE WHEN n % 100 < 65 THEN 2 WHEN n % 100 < 90 THEN 4
            WHEN n % 100 < 99 THEN 8 ELSE 16 END AS lot_count,
       30 + n % 31 AS first_points,
       240 + n % 211 AS later_points,
       floor(extract(epoch FROM transaction_timestamp()))::bigint AS seed_epoch,
       n % 86400 AS expiry_offset
  FROM generate_series(0, :'wallet_count'::integer - 1) AS i(n);

INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id, tier_code, available_balance)
SELECT :'tenant_id', wallet_id, 'prog-std', 'mem_' || wallet_id, 'GOLD',
       first_points + (lot_count - 1) * later_points
  FROM seed_stamp_wallet;

-- A 100-point redemption spans at least two lots; expirations vary by wallet and lot.
INSERT INTO loyalty.point_lot (
    tenant_id, lot_id, wallet_id, source_tx_id, earned_epoch, expires_epoch, initial_points, remaining_points
)
SELECT :'tenant_id', wallet_id || '-opening-' || lot, wallet_id, wallet_id || '-snapshot',
       seed_epoch - (40 - lot) * 86400, seed_epoch + (2 + 7 * (lot - 1)) * 86400 + expiry_offset,
       points, points
  FROM seed_stamp_wallet
 CROSS JOIN LATERAL generate_series(1, lot_count) AS l(lot)
 CROSS JOIN LATERAL (VALUES (CASE WHEN lot = 1 THEN first_points ELSE later_points END)) AS p(points);

DROP VIEW seed_stamp_wallet;
COMMIT;
