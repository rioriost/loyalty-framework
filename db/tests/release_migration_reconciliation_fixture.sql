-- Load one synthetic case into an empty, private database using the real DDL.
INSERT INTO legacy_oracle.t_kaiin_mst (
    tenant_id, program_id, kaiin_no, total_point_zan, hold_point_zan,
    kanji_name, email_addr, tel_no, nyukai_dt, last_upd_scn
)
SELECT tenant_id, program_id, kaiin_no, total_point_zan, hold_point_zan,
       'synthetic', 'synthetic@example.invalid', 'synthetic', '2026-01-01T00:00:00Z', 1
FROM jsonb_to_recordset(:'snapshot'::jsonb -> 'legacy_wallets') AS r (
    tenant_id text, program_id text, kaiin_no text, total_point_zan bigint, hold_point_zan bigint
);

INSERT INTO loyalty.wallet (
    tenant_id, program_id, wallet_id, available_balance, pending_balance, wallet_seq,
    outbox_watermark_seq, member_pseudo_id
)
SELECT tenant_id, program_id, wallet_id, available_balance, pending_balance, wallet_seq,
       outbox_watermark_seq, 'synthetic'
FROM jsonb_to_recordset(:'snapshot'::jsonb -> 'target_wallets') AS r (
    tenant_id text, program_id text, wallet_id text, available_balance bigint, pending_balance bigint,
    wallet_seq bigint, outbox_watermark_seq bigint
);

INSERT INTO legacy_oracle.t_point_zan_ym (
    tenant_id, program_id, kaiin_no, yukokigen_ym, source_denpyo_no, earned_dt,
    expires_dt, fuyo_point_su, zan_point_su, sikko_point_su, torikesi_point_su
)
SELECT tenant_id, program_id, kaiin_no, yukokigen_ym, source_denpyo_no, '2026-01-01T00:00:00Z',
       to_timestamp(expires_epoch), fuyo_point_su, zan_point_su, sikko_point_su, torikesi_point_su
FROM jsonb_to_recordset(:'snapshot'::jsonb -> 'legacy_lots') AS r (
    tenant_id text, program_id text, kaiin_no text, yukokigen_ym text, source_denpyo_no text,
    expires_epoch bigint, fuyo_point_su bigint, zan_point_su bigint, sikko_point_su bigint, torikesi_point_su bigint
);

INSERT INTO loyalty.point_lot (
    tenant_id, lot_id, wallet_id, source_tx_id, earned_epoch, expires_epoch,
    initial_points, remaining_points, expired_points, clawed_back_points
)
SELECT tenant_id, lot_id, wallet_id, source_tx_id, 1767225600, expires_epoch,
       initial_points, remaining_points, expired_points, clawed_back_points
FROM jsonb_to_recordset(:'snapshot'::jsonb -> 'target_lots') AS r (
    tenant_id text, wallet_id text, lot_id text, source_tx_id text, expires_epoch bigint,
    initial_points bigint, remaining_points bigint, expired_points bigint, clawed_back_points bigint
);

INSERT INTO legacy_oracle.t_point_hist (
    tenant_id, program_id, kaiin_no, denpyo_no, torihiki_kbn, target_lot_key, moto_denpyo_no,
    hist_seq, point_su, hassei_dt, ora_scn
)
SELECT tenant_id, program_id, kaiin_no, denpyo_no, torihiki_kbn, target_lot_key, moto_denpyo_no,
       row_number() OVER (), 0, '2026-01-01T00:00:00Z', 1
FROM jsonb_to_recordset(:'snapshot'::jsonb -> 'legacy_history') AS r (
    tenant_id text, program_id text, kaiin_no text, denpyo_no text, torihiki_kbn text,
    target_lot_key text, moto_denpyo_no text
);

INSERT INTO loyalty.tx_lookup (tenant_id, tx_id, wallet_id, tx_kind, net_points)
SELECT tenant_id, tx_id, wallet_id, 'EARN', 0
FROM jsonb_to_recordset(:'snapshot'::jsonb -> 'tx_lookup') AS r (
    tenant_id text, tx_id text, wallet_id text
);

INSERT INTO loyalty.idempotency_index (tenant_id, idempotency_key, tx_id, wallet_id, status_code)
SELECT tenant_id, idempotency_key, tx_id, wallet_id, 200
FROM jsonb_to_recordset(:'snapshot'::jsonb -> 'idempotency_index') AS r (
    tenant_id text, idempotency_key text, tx_id text, wallet_id text
);

INSERT INTO legacy_oracle.migration_exception_queue (
    exception_id, tenant_id, program_id, kaiin_no, anomaly_code, expected_points, actual_points, variance_points
)
SELECT 'synthetic_' || n, 'tenant-a', 'program-a', 'member', 'SYNTHETIC', 1, 0, 1
FROM generate_series(1, (:'snapshot'::jsonb ->> 'unresolved_exceptions')::integer) AS n;
