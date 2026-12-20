\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
\if :{?select_only_login}
\else
    SET LOCAL ROLE loyalty_app_role;
\endif
SELECT set_config('app.tenant_id', :'tenant_id', true) AS verification_tenant
\gset

\if :{?event_prefix}
\else
    SELECT 'tx:bench-stamp-' || :'load_run_id' || '-live-' AS event_prefix
    \gset
\endif

\if :{?export_csv}
    SET LOCAL TIME ZONE 'UTC';
    SET LOCAL DateStyle TO 'ISO, YMD';
    COPY (
        SELECT tenant_id, event_id, created_at, published_at,
               encode(sha256(convert_to(jsonb_build_object(
                   'tenant_id', tenant_id, 'event_id', event_id, 'wallet_id', wallet_id,
                   'wallet_seq', wallet_seq, 'event_type', event_type, 'payload', payload_json
               )::text, 'UTF8')), 'hex') AS payload_sha256
          FROM loyalty.outbox
         WHERE tenant_id = :'tenant_id'
           AND starts_with(event_id, :'event_prefix')
         LIMIT (:'expected_writes'::bigint + 1)
    ) TO STDOUT WITH (FORMAT CSV, HEADER true);
\endif

SELECT count(*) AS observed_writes,
       count(*) FILTER (WHERE published_at IS NULL) AS pending_writes,
       count(*) FILTER (WHERE published_at < created_at OR published_at > created_at + INTERVAL '60 seconds') AS invalid_deliveries,
       COALESCE(max(EXTRACT(EPOCH FROM (published_at - created_at))), -1) AS max_delivery_seconds
  FROM loyalty.outbox
 WHERE tenant_id = :'tenant_id'
   AND starts_with(event_id, :'event_prefix')
\gset

SELECT COALESCE(max(EXTRACT(EPOCH FROM (statement_timestamp() - o.created_at))), 0) AS oldest_pending_seconds
  FROM loyalty.outbox o
  JOIN loyalty.wallet w USING (tenant_id, wallet_id)
 WHERE o.tenant_id = :'tenant_id' AND o.published_at IS NULL
   AND o.wallet_seq > w.outbox_watermark_seq
\gset

\if :{?export_csv}
\else
    \echo writes=:observed_writes pending=:pending_writes max_delivery_seconds=:max_delivery_seconds oldest_pending_seconds=:oldest_pending_seconds
\endif
SELECT :'observed_writes'::bigint = :'expected_writes'::bigint
   AND :'expected_writes'::bigint > 0
   AND :'pending_writes'::bigint = 0
   AND :'invalid_deliveries'::bigint = 0
   AND :'oldest_pending_seconds'::numeric <= 60 AS outbox_gate_passed
\gset
\if :{?report_slo}
    SELECT json_build_object(
        'passed', :'outbox_gate_passed'::boolean,
        'observed_writes', :'observed_writes'::bigint,
        'pending_writes', :'pending_writes'::bigint,
        'invalid_deliveries', :'invalid_deliveries'::bigint,
        'max_delivery_seconds', :'max_delivery_seconds'::numeric,
        'oldest_pending_seconds', :'oldest_pending_seconds'::numeric
    ) AS outbox_slo_report
    \gset
\else
    \if :outbox_gate_passed
    \else
        \warn writes=:observed_writes pending=:pending_writes invalid=:invalid_deliveries max_delivery_seconds=:max_delivery_seconds oldest_pending_seconds=:oldest_pending_seconds
        DO $$ BEGIN RAISE EXCEPTION 'Outbox SLO failed: missing, pending, or late events'; END $$;
    \endif
\endif
ROLLBACK;

\if :{?report_slo}
    \warn OUTBOX_SLO_JSON :outbox_slo_report
\endif
