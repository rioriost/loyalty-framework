\set ON_ERROR_STOP on
BEGIN READ ONLY;
SET LOCAL ROLE loyalty_app_role;
SELECT set_config('app.tenant_id', :'tenant_id', true);

SELECT count(*) AS observed_writes,
       count(*) FILTER (WHERE published_at IS NULL) AS pending_writes,
       count(*) FILTER (WHERE published_at < created_at OR published_at > created_at + INTERVAL '60 seconds') AS invalid_deliveries,
       COALESCE(max(EXTRACT(EPOCH FROM (published_at - created_at))), -1) AS max_delivery_seconds
  FROM loyalty.outbox
 WHERE tenant_id = :'tenant_id'
   AND starts_with(event_id, 'tx:bench-stamp-' || :'load_run_id' || '-live-')
\gset

SELECT COALESCE(max(EXTRACT(EPOCH FROM (statement_timestamp() - o.created_at))), 0) AS oldest_pending_seconds
  FROM loyalty.outbox o
  JOIN loyalty.wallet w USING (tenant_id, wallet_id)
 WHERE o.tenant_id = :'tenant_id' AND o.published_at IS NULL
   AND o.wallet_seq > w.outbox_watermark_seq
\gset

\echo writes=:observed_writes pending=:pending_writes max_delivery_seconds=:max_delivery_seconds oldest_pending_seconds=:oldest_pending_seconds
SELECT :'observed_writes'::bigint = :'expected_writes'::bigint
   AND :'expected_writes'::bigint > 0
   AND :'pending_writes'::bigint = 0
   AND :'invalid_deliveries'::bigint = 0
   AND :'oldest_pending_seconds'::numeric <= 60 AS outbox_gate_passed
\gset
\if :outbox_gate_passed
\else
    \echo Outbox SLO failed: missing, pending, or late events
    DO $$ BEGIN RAISE EXCEPTION 'Outbox SLO failed'; END $$;
\endif
ROLLBACK;
