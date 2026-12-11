-- =============================================================================
-- pgTAP Verification Suite: Fail-Closed Shared RLS, Cross-Tenant Isolation,
-- Lot Conservation Invariant, Worker Discovery & Instant Partition Drop
-- Target: Azure HorizonDB / PostgreSQL 17 + pgTAP
-- =============================================================================

BEGIN;

DO $$
BEGIN
    CREATE EXTENSION IF NOT EXISTS pgtap;
EXCEPTION
    WHEN OTHERS THEN
        RAISE NOTICE 'Using built-in TAP assertion shim on Azure HorizonDB (%):', SQLERRM;

        CREATE OR REPLACE FUNCTION public.plan(p_count INT)
        RETURNS TEXT LANGUAGE sql AS $f$
            SELECT '1..' || p_count::TEXT;
        $f$;

        CREATE OR REPLACE FUNCTION public.is(p_have ANYELEMENT, p_want ANYELEMENT, p_descr TEXT)
        RETURNS TEXT LANGUAGE plpgsql AS $f$
        BEGIN
            IF p_have IS NOT DISTINCT FROM p_want THEN
                RETURN 'ok - ' || p_descr;
            ELSE
                RAISE EXCEPTION 'TAP FAILED: % (have=%, want=%)', p_descr, p_have, p_want;
            END IF;
        END;
        $f$;

        CREATE OR REPLACE FUNCTION public.ok(p_cond BOOLEAN, p_descr TEXT)
        RETURNS TEXT LANGUAGE plpgsql AS $f$
        BEGIN
            IF p_cond IS TRUE THEN
                RETURN 'ok - ' || p_descr;
            ELSE
                RAISE EXCEPTION 'TAP FAILED: % (cond=%)', p_descr, p_cond;
            END IF;
        END;
        $f$;

        CREATE OR REPLACE FUNCTION public.throws_ok(p_sql TEXT, p_errcode TEXT, p_errmsg TEXT, p_descr TEXT)
        RETURNS TEXT LANGUAGE plpgsql AS $f$
        DECLARE
            v_state TEXT;
        BEGIN
            BEGIN
                EXECUTE p_sql;
            EXCEPTION
                WHEN OTHERS THEN
                    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE;
                    IF p_errcode IS NULL OR v_state = p_errcode THEN
                        RETURN 'ok - ' || p_descr || ' (SQLSTATE ' || v_state || ')';
                    ELSE
                        RAISE EXCEPTION 'TAP FAILED: % (expected SQLSTATE %, got %)', p_descr, p_errcode, v_state;
                    END IF;
            END;
            RAISE EXCEPTION 'TAP FAILED: % (expected exception %, but statement succeeded)', p_descr, p_errcode;
        END;
        $f$;

        CREATE OR REPLACE FUNCTION public.finish()
        RETURNS SETOF TEXT LANGUAGE sql AS $f$
            SELECT '# All 12 TAP assertions passed on Azure HorizonDB PostgreSQL 17'::TEXT;
        $f$;
END
$$;

SELECT plan(12);

-- -----------------------------------------------------------------------------
-- Test 1–3: Fail-Closed RLS when app.tenant_id is unset or empty string
-- -----------------------------------------------------------------------------
SET LOCAL ROLE loyalty_app_role;
RESET app.tenant_id;

SELECT is(
    loyalty.current_tenant_id(),
    NULL,
    '1. loyalty.current_tenant_id() returns NULL when app.tenant_id is unset'
);

SELECT is(
    (SELECT COUNT(*)::INT FROM loyalty.wallet),
    0,
    '2. Fail-closed SELECT: loyalty.wallet returns 0 rows when app.tenant_id is unset'
);

SET LOCAL app.tenant_id = '';
SELECT is(
    (SELECT COUNT(*)::INT FROM pii_vault.member_pii),
    0,
    '3. Fail-closed SELECT: pii_vault.member_pii returns 0 rows when app.tenant_id is empty string'
);

-- -----------------------------------------------------------------------------
-- Test 4–7: Tenant-Scoped Visibility & Cross-Tenant Write/Update Rejection
-- -----------------------------------------------------------------------------
SET LOCAL app.tenant_id = 'tenant-dining-c';

SELECT is(
    (SELECT COUNT(*)::INT FROM loyalty.wallet WHERE tenant_id = 'tenant-retail-a'),
    0,
    '4. Cross-tenant SELECT blocked: tenant-dining-c cannot read tenant-retail-a wallets'
);

SELECT is(
    (SELECT COUNT(*)::INT FROM loyalty.wallet WHERE tenant_id = 'tenant-dining-c'),
    1,
    '5. Same-tenant SELECT allowed: tenant-dining-c sees only its own wallet'
);

SELECT throws_ok(
    $$
    INSERT INTO loyalty.wallet (
        tenant_id, wallet_id, program_id, member_pseudo_id, tier_code, available_balance
    ) VALUES (
        'tenant-retail-a', 'w-forged-cross-tenant', 'prog-retail-std', 'mem_forged', 'REGULAR', 9999
    )
    $$,
    '42501',
    NULL,
    '6. Cross-tenant INSERT rejected by FORCE ROW LEVEL SECURITY WITH CHECK policy'
);

WITH attempted AS (
    UPDATE loyalty.wallet
       SET available_balance = 999999
     WHERE tenant_id = 'tenant-retail-a'
    RETURNING 1
)
SELECT is(
    (SELECT COUNT(*)::INT FROM attempted),
    0,
    '7. Cross-tenant UPDATE affects 0 rows under RLS USING policy'
);

-- -----------------------------------------------------------------------------
-- Test 8–9: Lot Conservation Constraint (chk_lot_conservation)
-- -----------------------------------------------------------------------------
SELECT throws_ok(
    $$
    INSERT INTO loyalty.point_lot (
        tenant_id, lot_id, wallet_id, source_tx_id,
        earned_epoch, expires_epoch,
        initial_points, remaining_points, expired_points, clawed_back_points
    ) VALUES (
        'tenant-dining-c', 'LOT-INVALID-CONSERVATION', 'w-dining-001', 'tx-bad-01',
        1783500000, 1798761600,
        100, 70, 40, 0
    )
    $$,
    '23514',
    NULL,
    '8. chk_lot_conservation rejects remaining_points (70) + expired_points (40) > initial_points (100)'
);

SELECT throws_ok(
    $$
    INSERT INTO loyalty.point_lot (
        tenant_id, lot_id, wallet_id, source_tx_id,
        earned_epoch, expires_epoch,
        initial_points, remaining_points, expired_points, clawed_back_points
    ) VALUES (
        'tenant-dining-c', 'LOT-INVALID-CLAWBACK', 'w-dining-001', 'tx-bad-02',
        1783500000, 1798761600,
        100, 0, 0, 120
    )
    $$,
    '23514',
    NULL,
    '9. chk_lot_conservation rejects clawed_back_points (120) > initial_points (100)'
);

-- -----------------------------------------------------------------------------
-- Test 10: Outbox Watermark Filtering in SECURITY DEFINER Worker Discovery
-- -----------------------------------------------------------------------------
SET LOCAL app.tenant_id = 'tenant-card-b';
INSERT INTO loyalty.outbox (
    tenant_id, event_id, wallet_id, wallet_seq, event_type, payload_json, created_at
) VALUES
    -- Suppressed by outbox_watermark_seq = 8 (migrated historical event)
    ('tenant-card-b', 'evt-migrated-seq-5', 'w-card-001', 5, 'EARN_MIGRATED', '{"pts":500}'::jsonb, '2026-12-11 01:00:00+00'),
    -- Active post-cutover event (wallet_seq = 9 > outbox_watermark_seq = 8)
    ('tenant-card-b', 'evt-live-seq-9', 'w-card-001', 9, 'EARN_COMMITTED', '{"pts":700}'::jsonb, '2026-12-11 02:00:00+00');

SET LOCAL ROLE loyalty_worker_role;
RESET app.tenant_id;

SELECT is(
    (
        SELECT pending_count
          FROM loyalty.discover_pending_outbox_tenants(50)
         WHERE tenant_id = 'tenant-card-b'
    ),
    1::BIGINT,
    '10. loyalty.discover_pending_outbox_tenants honors o.wallet_seq > w.outbox_watermark_seq'
);

-- -----------------------------------------------------------------------------
-- Test 11: Crypto-Shredding Erases PII While Preserving Pseudonymous Member
-- -----------------------------------------------------------------------------
SET LOCAL ROLE loyalty_priv_audit;
SET LOCAL app.tenant_id = 'tenant-dining-c';

SELECT is(
    pii_vault.crypto_shred_member('tenant-dining-c', 'mem_dining_001'),
    true,
    '11. pii_vault.crypto_shred_member shreds AEAD ciphertexts and marks member WITHDRAWN_SHREDDED'
);

-- -----------------------------------------------------------------------------
-- Test 12: Instant Partition Detach & Drop Without VACUUM Bloat
-- -----------------------------------------------------------------------------
RESET ROLE;
SELECT ok(
    EXISTS (
        SELECT 1
          FROM loyalty.maintain_partitions_and_drop_expired(14)
         WHERE dropped_partition IN ('loyalty.command_result_2026_11_01', 'loyalty.outbox_2026_11_01')
    ),
    '12. loyalty.maintain_partitions_and_drop_expired(14) detaches and drops expired 2026_11_01 partitions'
);

SELECT * FROM finish();

ROLLBACK;
