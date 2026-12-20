CREATE FUNCTION pg_temp.wallet_posting_atomicity_snapshot(p_tenant text)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY INVOKER
AS $$
    SELECT jsonb_build_object(
        'wallet', (SELECT to_jsonb(w) - ARRAY[
            'tenant_id', 'program_id', 'member_pseudo_id', 'tier_code', 'pending_balance',
            'outbox_watermark_seq', 'updated_at'
        ] FROM loyalty.wallet w WHERE tenant_id = p_tenant),
        'lots', (SELECT COALESCE(jsonb_agg(
            (to_jsonb(l) - ARRAY['tenant_id', 'earned_epoch', 'expires_epoch', 'created_at']) ||
            jsonb_build_object('earned_at', l.earned_epoch, 'expires_at', l.expires_epoch)
        ), '[]') FROM loyalty.point_lot l WHERE tenant_id = p_tenant),
        'ledger', (SELECT COALESCE(jsonb_agg(
            to_jsonb(t) - ARRAY['tenant_id', 'actor_id', 'approver_id']
        ), '[]') FROM loyalty.transaction_record t WHERE tenant_id = p_tenant),
        'entries', (SELECT COALESCE(jsonb_agg(
            (to_jsonb(e) - ARRAY['tenant_id', 'entry_id', 'delta_points', 'created_at']) ||
            jsonb_build_object('delta', e.delta_points)
        ), '[]') FROM loyalty.lot_entry e WHERE tenant_id = p_tenant),
        'reviews', (SELECT COALESCE(jsonb_agg(
            to_jsonb(r) - ARRAY['tenant_id', 'resolution_note', 'resolved_by',
                'ai_risk_summary', 'created_at', 'resolved_at']
        ), '[]') FROM loyalty.review_case r WHERE tenant_id = p_tenant),
        'outbox', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'wallet_id', o.wallet_id, 'event_id', o.event_id, 'wallet_seq', o.wallet_seq,
            'event_type', o.event_type, 'payload', o.payload_json,
            'published', o.published_at IS NOT NULL,
            'leased', o.lease_owner IS NOT NULL OR o.lease_until IS NOT NULL
        )), '[]') FROM loyalty.outbox o WHERE tenant_id = p_tenant),
        'keys', (SELECT COALESCE(jsonb_agg(
            to_jsonb(k) - ARRAY['tenant_id', 'created_at', 'request_payload']
        ), '[]') FROM loyalty.idempotency_index k WHERE tenant_id = p_tenant),
        'receipts', (SELECT COALESCE(jsonb_agg(
            to_jsonb(r) - ARRAY['tenant_id', 'created_at', 'response_json']
        ), '[]') FROM loyalty.command_result r WHERE tenant_id = p_tenant),
        'lookup', (SELECT COALESCE(jsonb_agg(
            to_jsonb(t) - ARRAY['tenant_id', 'target_lot_id', 'net_points', 'created_at']
        ), '[]') FROM loyalty.tx_lookup t WHERE tenant_id = p_tenant)
    );
$$;
