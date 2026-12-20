BEGIN;
SET LOCAL ROLE loyalty_app_role;

CREATE FUNCTION pg_temp.wallet_fixed_width_snapshot(p_tenant TEXT)
RETURNS JSONB
LANGUAGE sql
AS $$
    SELECT jsonb_build_object(
        'wallets', COALESCE((SELECT jsonb_agg(to_jsonb(w) ORDER BY wallet_id)
            FROM loyalty.wallet w WHERE tenant_id = p_tenant), '[]'),
        'lots', COALESCE((SELECT jsonb_agg(to_jsonb(l) ORDER BY lot_id)
            FROM loyalty.point_lot l WHERE tenant_id = p_tenant), '[]'),
        'ledger', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY tx_id, created_at)
            FROM loyalty.ledger_tx t WHERE tenant_id = p_tenant), '[]'),
        'entries', COALESCE((SELECT jsonb_agg(to_jsonb(e) ORDER BY entry_id, created_at)
            FROM loyalty.lot_entry e WHERE tenant_id = p_tenant), '[]'),
        'lookup', COALESCE((SELECT jsonb_agg(to_jsonb(k) ORDER BY tx_id)
            FROM loyalty.tx_lookup k WHERE tenant_id = p_tenant), '[]'),
        'keys', COALESCE((SELECT jsonb_agg(to_jsonb(i) ORDER BY idempotency_key)
            FROM loyalty.idempotency_index i WHERE tenant_id = p_tenant), '[]'),
        'receipts', COALESCE((SELECT jsonb_agg(to_jsonb(r) ORDER BY idempotency_key, created_at)
            FROM loyalty.command_result r WHERE tenant_id = p_tenant), '[]'),
        'outbox', COALESCE((SELECT jsonb_agg(to_jsonb(o) ORDER BY event_id, created_at)
            FROM loyalty.outbox o WHERE tenant_id = p_tenant), '[]'),
        'reviews', COALESCE((SELECT jsonb_agg(to_jsonb(r) ORDER BY case_id)
            FROM loyalty.review_case r WHERE tenant_id = p_tenant), '[]')
    )
$$;

CREATE FUNCTION pg_temp.wallet_fixed_width_post(p_tenant TEXT, p_command JSONB)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    v_wallet CONSTANT TEXT := 'width-wallet';
    v_tx TEXT := p_command->>'tx_id';
    v_key TEXT := p_command->>'idempotency_key';
    v_result JSONB;
    v_before JSONB;
    v_after JSONB;
    v_wallet_row RECORD;
    v_tx_row RECORD;
    v_lots JSONB;
    v_clawed JSONB;
    v_allocations JSONB;
    v_entries JSONB;
BEGIN
    v_before := pg_temp.wallet_fixed_width_snapshot(p_tenant);
    BEGIN
        v_result := loyalty.post_wallet_command(p_tenant, v_wallet, p_command);
    EXCEPTION WHEN numeric_value_out_of_range THEN
        IF pg_temp.wallet_fixed_width_snapshot(p_tenant) IS DISTINCT FROM v_before THEN
            RAISE EXCEPTION 'Arithmetic rejection changed persisted state for %/%', p_tenant, v_tx;
        END IF;
        RETURN jsonb_build_object('sqlstate', SQLSTATE);
    END;

    SELECT wallet_seq, available_balance, review_debt_total INTO STRICT v_wallet_row
        FROM loyalty.wallet WHERE tenant_id = p_tenant AND wallet_id = v_wallet;
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'lot_id', lot_id, 'earned_at', earned_epoch, 'expires_at', expires_epoch,
               'initial_points', initial_points, 'remaining_points', remaining_points,
               'expired_points', expired_points) ORDER BY lot_id), '[]'),
           COALESCE(jsonb_object_agg(lot_id, clawed_back_points), '{}')
      INTO v_lots, v_clawed FROM loyalty.point_lot WHERE tenant_id = p_tenant AND wallet_id = v_wallet;
    SELECT COALESCE(jsonb_object_agg(tx_id, allocations), '{}') INTO v_allocations
      FROM (SELECT tx_id, jsonb_agg(jsonb_build_object(
                   'lot_id', lot_id, 'delta', delta_points, 'alloc_seq', alloc_seq,
                   'returnable_remaining', returnable_remaining) ORDER BY alloc_seq) AS allocations
              FROM loyalty.lot_entry WHERE tenant_id = p_tenant AND wallet_id = v_wallet
               AND reason = 'REDEEM_FEFO' GROUP BY tx_id) AS redeems;

    IF (v_result->'wallet_seq', v_result->'available_balance', v_result->'review_debt_total', v_result->'lots')
       IS DISTINCT FROM
       (to_jsonb(v_wallet_row.wallet_seq), to_jsonb(v_wallet_row.available_balance),
        to_jsonb(v_wallet_row.review_debt_total), v_lots) THEN
        RAISE EXCEPTION 'Returned wallet differs from storage for %/%', p_tenant, v_tx;
    END IF;

    IF v_result->>'status' = 'OK' THEN
        SELECT * INTO STRICT v_tx_row FROM loyalty.transaction_record
         WHERE tenant_id = p_tenant AND wallet_id = v_wallet AND tx_id = v_tx;
        IF (v_tx_row.wallet_seq, v_tx_row.deltas, to_jsonb(v_tx_row))
           IS DISTINCT FROM (v_wallet_row.wallet_seq, v_result->'deltas', v_result->'transaction') OR
           NOT EXISTS (
               SELECT 1 FROM loyalty.outbox WHERE tenant_id = p_tenant AND wallet_id = v_wallet
                AND event_id = 'tx:' || v_tx AND wallet_seq = v_tx_row.wallet_seq
                AND payload_json->'wallet_seq' = to_jsonb(v_tx_row.wallet_seq)
                AND payload_json->'net_points' = to_jsonb(v_tx_row.net_points)
                AND payload_json->'deltas' = v_tx_row.deltas
           ) THEN
            RAISE EXCEPTION 'Ledger/Outbox arithmetic differs for %/%', p_tenant, v_tx;
        END IF;
        IF (v_tx_row.review_shortfall > 0 AND NOT EXISTS (
               SELECT 1 FROM loyalty.review_case WHERE tenant_id = p_tenant AND wallet_id = v_wallet
                AND source_tx_id = v_tx AND shortfall_points = v_tx_row.review_shortfall
           )) OR (v_tx_row.review_shortfall = 0 AND EXISTS (
               SELECT 1 FROM loyalty.review_case WHERE tenant_id = p_tenant AND source_tx_id = v_tx
           )) THEN
            RAISE EXCEPTION 'Review shortfall differs from storage for %/%', p_tenant, v_tx;
        END IF;
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                   'lot_id', lot_id, 'delta', delta_points, 'reason', reason)
                   ORDER BY lot_id, delta_points, reason), '[]')
          INTO v_entries FROM loyalty.lot_entry
         WHERE tenant_id = p_tenant AND wallet_id = v_wallet AND tx_id = v_tx;
        IF v_entries IS DISTINCT FROM (
            SELECT COALESCE(jsonb_agg(d ORDER BY d->>'lot_id', (d->>'delta')::bigint, d->>'reason'), '[]')
            FROM jsonb_array_elements(v_result->'deltas') AS d
        ) THEN
            RAISE EXCEPTION 'Lot entries differ from posted deltas for %/%', p_tenant, v_tx;
        END IF;
    ELSE
        v_after := pg_temp.wallet_fixed_width_snapshot(p_tenant);
        IF (v_before - 'keys' - 'receipts') IS DISTINCT FROM (v_after - 'keys' - 'receipts') OR
           NOT EXISTS (SELECT 1 FROM loyalty.idempotency_index WHERE tenant_id = p_tenant
                        AND idempotency_key = v_key AND status_code = 409) OR
           NOT EXISTS (SELECT 1 FROM loyalty.command_result WHERE tenant_id = p_tenant
                        AND idempotency_key = v_key AND status_code = 409) THEN
            RAISE EXCEPTION 'Business rejection was not receipt-only for %/%', p_tenant, v_tx;
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'step', v_result->'step', 'status', v_result->'status', 'error_code', v_result->'error_code',
        'wallet_seq', v_wallet_row.wallet_seq, 'available_balance', v_wallet_row.available_balance,
        'review_debt_total', v_wallet_row.review_debt_total, 'lots', v_lots,
        'deltas', v_result->'deltas', 'clawed_back_points', v_clawed, 'allocations', v_allocations,
        'net_points', v_result->'transaction'->'net_points',
        'review_shortfall', v_result->'transaction'->'review_shortfall'
    );
END
$$;

CREATE FUNCTION pg_temp.wallet_fixed_width_run(p_namespace TEXT, p_cases JSONB)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    item JSONB;
    cmd JSONB;
    tenant TEXT;
    result JSONB;
    seeds JSONB;
    steps JSONB;
    results JSONB := '[]';
BEGIN
    FOR item IN SELECT value FROM jsonb_array_elements(p_cases) WITH ORDINALITY AS p(value, n) ORDER BY n
    LOOP
        tenant := p_namespace || '-' || (item->>'id');
        PERFORM set_config('app.tenant_id', tenant, true);
        seeds := '[]';
        steps := '[]';
        FOR cmd IN SELECT value FROM jsonb_array_elements(item->'seed') WITH ORDINALITY AS s(value, n) ORDER BY n
        LOOP
            result := pg_temp.wallet_fixed_width_post(tenant, cmd);
            IF result->>'status' IS DISTINCT FROM 'OK' THEN
                RAISE EXCEPTION 'Posting seed failed for % (%): %', tenant, cmd->>'tx_id', result;
            END IF;
            seeds := seeds || jsonb_build_array(result);
        END LOOP;
        IF item->>'seed_wallet_seq' IS NOT NULL THEN
            -- A fixture places the next real post at the sequence boundary, without 2^63 writes.
            UPDATE loyalty.wallet SET wallet_seq = (item->>'seed_wallet_seq')::bigint
             WHERE tenant_id = tenant AND wallet_id = 'width-wallet';
            IF NOT FOUND THEN
                RAISE EXCEPTION 'Missing sequence fixture wallet for %', tenant;
            END IF;
        END IF;
        FOR cmd IN SELECT value FROM jsonb_array_elements(item->'commands') WITH ORDINALITY AS c(value, n) ORDER BY n
        LOOP
            result := pg_temp.wallet_fixed_width_post(tenant, cmd);
            steps := steps || jsonb_build_array(result);
        END LOOP;
        results := results || jsonb_build_array(jsonb_build_object(
            'id', item->>'id', 'seed_results', seeds, 'results', steps));
    END LOOP;
    RETURN results;
END
$$;

SELECT jsonb_build_object('server_version_num', current_setting('server_version_num')::integer,
                          'role', current_user)::text;
SELECT pg_temp.wallet_fixed_width_run(:'namespace', :'cases'::jsonb)::text;
ROLLBACK;
