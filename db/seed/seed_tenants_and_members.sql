-- =============================================================================
-- Seed Data: Multi-Tenant Registry, Programs, 128 Budget Shards, Members,
--            Wallets, FEFO Lots, Ledger History & Review Cases
-- Target: Azure HorizonDB (PostgreSQL 17 Compatible)
-- =============================================================================

BEGIN;

-- -----------------------------------------------------------------------------
-- 1. SaaS Control Plane Tenant Registry
--    - tenant-retail-a : DeploymentStamp (Default)
--    - tenant-card-b   : DeploymentStamp
--    - tenant-dining-c : SharedRls (Selectable Shared Cluster + FORCE RLS)
-- -----------------------------------------------------------------------------
INSERT INTO control_plane.tenant_registry (
    tenant_id,
    tenant_name,
    industry,
    isolation_mode,
    stamp_id,
    writer_endpoint,
    reader_endpoint,
    key_vault_uri,
    managed_identity_client_id,
    onelake_mirror_status,
    bicep_outputs_json,
    status,
    created_at
) VALUES
(
    'tenant-retail-a',
    'A社リテール・マート',
    'Retail',
    'DeploymentStamp',
    'stamp-retail-a-jpe',
    'hdb-stamp-retail-a-writer.japaneast.horizondb.azure.com',
    'hdb-stamp-retail-a-reader.japaneast.horizondb.azure.com',
    'https://kv-loyalty-retail-a.vault.azure.net/',
    '11111111-aaaa-4111-8111-111111111111',
    'Active',
    '{"isolationMode":"DeploymentStamp","stampId":"stamp-retail-a-jpe","writerFqdn":"hdb-stamp-retail-a-writer.japaneast.horizondb.azure.com","readerFqdn":"hdb-stamp-retail-a-reader.japaneast.horizondb.azure.com","keyVaultUri":"https://kv-loyalty-retail-a.vault.azure.net/","managedIdentityClientId":"11111111-aaaa-4111-8111-111111111111","onelakeWorkspaceId":"ws-fabric-retail-a"}'::jsonb,
    'Active',
    '2026-07-01 00:00:00+00'
),
(
    'tenant-card-b',
    'B社フィナンシャルカード',
    'Card',
    'DeploymentStamp',
    'stamp-card-b-jpe',
    'hdb-stamp-card-b-writer.japaneast.horizondb.azure.com',
    'hdb-stamp-card-b-reader.japaneast.horizondb.azure.com',
    'https://kv-loyalty-card-b.vault.azure.net/',
    '22222222-bbbb-4222-8222-222222222222',
    'Active',
    '{"isolationMode":"DeploymentStamp","stampId":"stamp-card-b-jpe","writerFqdn":"hdb-stamp-card-b-writer.japaneast.horizondb.azure.com","readerFqdn":"hdb-stamp-card-b-reader.japaneast.horizondb.azure.com","keyVaultUri":"https://kv-loyalty-card-b.vault.azure.net/","managedIdentityClientId":"22222222-bbbb-4222-8222-222222222222","onelakeWorkspaceId":"ws-fabric-card-b"}'::jsonb,
    'Active',
    '2026-07-01 00:00:00+00'
),
(
    'tenant-dining-c',
    'C社カフェ＆ダイニング',
    'Dining',
    'SharedRls',
    NULL,
    'hdb-shared-pool-01-writer.japaneast.horizondb.azure.com',
    'hdb-shared-pool-01-reader.japaneast.horizondb.azure.com',
    'https://kv-loyalty-shared-pool.vault.azure.net/',
    '33333333-cccc-4333-8333-333333333333',
    'Active',
    '{"isolationMode":"SharedRls","stampId":"shared-pool-01","writerFqdn":"hdb-shared-pool-01-writer.japaneast.horizondb.azure.com","readerFqdn":"hdb-shared-pool-01-reader.japaneast.horizondb.azure.com","keyVaultUri":"https://kv-loyalty-shared-pool.vault.azure.net/","managedIdentityClientId":"33333333-cccc-4333-8333-333333333333","onelakeWorkspaceId":"ws-fabric-shared-rls"}'::jsonb,
    'Active',
    '2026-07-01 00:00:00+00'
)
ON CONFLICT (tenant_id) DO NOTHING;

-- =============================================================================
-- 2. Tenant Data: tenant-retail-a (Deployment Stamp Default)
-- =============================================================================
SET LOCAL app.tenant_id = 'tenant-retail-a';

INSERT INTO loyalty.program (tenant_id, program_id, program_name, currency_unit, default_expiry_days, created_at)
VALUES ('tenant-retail-a', 'prog-retail-std', 'A社リテール共通ポイント', 'JPY', 365, '2026-07-01 00:00:00+00')
ON CONFLICT (tenant_id, program_id) DO NOTHING;

INSERT INTO loyalty.rule_version (
    tenant_id, rule_id, program_id, version_no, base_earn_rate_bps,
    rounding_mode, expiration_policy, rule_dsl_json, effective_from, effective_to
) VALUES (
    'tenant-retail-a', 'rule_v1', 'prog-retail-std', 1, 100,
    'FLOOR', 'END_OF_MONTH_PLUS_12M',
    '{"fefoOrder":["expires_epoch","earned_epoch","lot_id"],"partialReturnOrder":"LIFO","postExpiryReturnPolicy":"RESTORE_AND_IMMEDIATE_EXPIRE","syncExpireChunkLimit":50}'::jsonb,
    '2026-01-01 00:00:00+00', NULL
) ON CONFLICT (tenant_id, rule_id, version_no) DO NOTHING;

INSERT INTO loyalty.membership_tier (tenant_id, program_id, tier_code, bonus_multiplier_bps, min_annual_spend)
VALUES
    ('tenant-retail-a', 'prog-retail-std', 'REGULAR',  10000,      0),
    ('tenant-retail-a', 'prog-retail-std', 'SILVER',   12000, 100000),
    ('tenant-retail-a', 'prog-retail-std', 'GOLD',     15000, 300000),
    ('tenant-retail-a', 'prog-retail-std', 'PLATINUM', 20000, 800000)
ON CONFLICT (tenant_id, program_id, tier_code) DO NOTHING;

INSERT INTO loyalty.campaign_rule (
    tenant_id, campaign_id, program_id, campaign_name, bonus_rate_bps,
    total_budget_points, shard_count, starts_at, ends_at
) VALUES (
    'tenant-retail-a', 'camp_summer_2026', 'prog-retail-std',
    '夏トク！ゴールド会員+2%キャンペーン（128シャード予算枠）',
    200, 5120000, 128,
    '2026-07-01 00:00:00+00', '2026-08-31 23:59:59+00'
) ON CONFLICT (tenant_id, campaign_id) DO NOTHING;

-- Seed 128 campaign budget shards (5,120,000 / 128 = 40,000 pt per shard)
INSERT INTO loyalty.campaign_budget_shard (
    tenant_id, campaign_id, shard_id, allocated_points, remaining_points
)
SELECT
    'tenant-retail-a',
    'camp_summer_2026',
    s.shard_id,
    40000,
    39920
FROM generate_series(0, 127) AS s(shard_id)
ON CONFLICT (tenant_id, campaign_id, shard_id) DO NOTHING;

INSERT INTO loyalty.member (tenant_id, member_pseudo_id, status, joined_at)
VALUES
    ('tenant-retail-a', 'mem_8f3a92c1', 'ACTIVE', '2026-04-01 00:00:00+00'),
    ('tenant-retail-a', 'mem_7b1e44d9', 'ACTIVE', '2026-05-15 00:00:00+00')
ON CONFLICT (tenant_id, member_pseudo_id) DO NOTHING;

INSERT INTO pii_vault.member_pii (
    tenant_id, member_pseudo_id, key_id,
    email_hmac_blind_idx, phone_hmac_blind_idx,
    full_name_aead_cipher, email_aead_cipher, phone_aead_cipher,
    masked_display_name, masked_email, masked_phone, shredded_at
) VALUES
(
    'tenant-retail-a', 'mem_8f3a92c1', 'kv-cmk-retail-a-v1',
    'hmac_sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08',
    'hmac_sha256:4b227777d4dd1fc61c6f884f48641d02b4d121d3fd328cb08b5531fcacdabf8a',
    '\x01aead5f7461726f5f79616d616461'::bytea,
    '\x01aead5f7461726f406578616d706c652e6a70'::bytea,
    '\x01aead5f3039303132333435363738'::bytea,
    '山* *郎', 't***@example.jp', '090-****-5678', NULL
),
(
    'tenant-retail-a', 'mem_7b1e44d9', 'kv-cmk-retail-a-v1',
    'hmac_sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    'hmac_sha256:1b4f0e9851971998e732078544c96b36c3d01cedf7caa332359d6f1d83567014',
    '\x01aead5f68616e616b6f5f73757a756b69'::bytea,
    '\x01aead5f68616e616b6f406578616d706c652e6a70'::bytea,
    '\x01aead5f3038303938373635343332'::bytea,
    '鈴* *子', 'h***@example.jp', '080-****-4321', NULL
)
ON CONFLICT (tenant_id, member_pseudo_id) DO NOTHING;

INSERT INTO loyalty.wallet (
    tenant_id, wallet_id, program_id, member_pseudo_id, tier_code,
    available_balance, pending_balance, review_debt_total, wallet_seq, outbox_watermark_seq, updated_at
) VALUES
(
    'tenant-retail-a', 'w-retail-001', 'prog-retail-std', 'mem_8f3a92c1', 'GOLD',
    50, 0, 0, 3, 0, '2026-07-20 09:05:00+00'
),
(
    'tenant-retail-a', 'w-retail-002', 'prog-retail-std', 'mem_7b1e44d9', 'SILVER',
    0, 0, 30, 2, 0, '2026-07-22 10:00:00+00'
)
ON CONFLICT (tenant_id, wallet_id) DO NOTHING;

-- Chapter 4 Canonical Example Lots on w-retail-001 (after Step 3: 150 pt redeem from LOT-A=120 and LOT-B=80)
INSERT INTO loyalty.point_lot (
    tenant_id, lot_id, wallet_id, source_tx_id,
    earned_epoch, expires_epoch,
    initial_points, remaining_points, expired_points, clawed_back_points, created_at
) VALUES
(
    'tenant-retail-a', 'LOT-A', 'w-retail-001', 'tx-earn-0701',
    1782864000, 1785510000,
    120, 0, 0, 0, '2026-07-01 01:12:00+00'
),
(
    'tenant-retail-a', 'LOT-B', 'w-retail-001', 'tx-earn-0710',
    1783641600, 1788188400,
    80, 50, 0, 0, '2026-07-10 05:30:00+00'
),
(
    'tenant-retail-a', 'LOT-CLAW-01', 'w-retail-002', 'tx-earn-0715',
    1784073600, 1788188400,
    80, 0, 0, 80, '2026-07-15 03:00:00+00'
)
ON CONFLICT (tenant_id, lot_id) DO NOTHING;

INSERT INTO loyalty.ledger_tx (
    tenant_id, tx_id, wallet_id, wallet_seq, tx_kind, net_points,
    ref_tx_id, idempotency_key, tx_epoch, actor_id, approver_id, created_at
) VALUES
(
    'tenant-retail-a', 'tx-earn-0701', 'w-retail-001', 1, 'EARN', 120,
    NULL, 'idem-earn-0701-01', 1782864000, 'pos-tokyo-01', NULL, '2026-07-01 01:12:00+00'
),
(
    'tenant-retail-a', 'tx-earn-0710', 'w-retail-001', 2, 'EARN', 80,
    NULL, 'idem-earn-0710-01', 1783641600, 'ec-order-501', NULL, '2026-07-10 05:30:00+00'
),
(
    'tenant-retail-a', 'tx-redeem-0720', 'w-retail-001', 3, 'REDEEM', -150,
    NULL, 'idem-redeem-0720-01', 1784505600, 'ec-order-701', NULL, '2026-07-20 09:05:00+00'
)
ON CONFLICT (tenant_id, tx_id, created_at) DO NOTHING;

INSERT INTO loyalty.lot_entry (
    tenant_id, entry_id, tx_id, wallet_id, lot_id, delta_points,
    reason, returnable_remaining, alloc_seq, created_at
) VALUES
(
    'tenant-retail-a', 'ent-0701-1', 'tx-earn-0701', 'w-retail-001', 'LOT-A', 120,
    'EARN', 0, 1, '2026-07-01 01:12:00+00'
),
(
    'tenant-retail-a', 'ent-0710-1', 'tx-earn-0710', 'w-retail-001', 'LOT-B', 80,
    'EARN', 0, 1, '2026-07-10 05:30:00+00'
),
(
    'tenant-retail-a', 'ent-0720-1', 'tx-redeem-0720', 'w-retail-001', 'LOT-A', -120,
    'REDEEM_FEFO', 120, 1, '2026-07-20 09:05:00+00'
),
(
    'tenant-retail-a', 'ent-0720-2', 'tx-redeem-0720', 'w-retail-001', 'LOT-B', -30,
    'REDEEM_FEFO', 30, 2, '2026-07-20 09:05:00+00'
)
ON CONFLICT (tenant_id, entry_id, created_at) DO NOTHING;

INSERT INTO loyalty.review_case (
    tenant_id, case_id, wallet_id, source_tx_id, shortfall_points,
    status, resolution_note, resolved_by, ai_risk_summary, created_at, resolved_at
) VALUES (
    'tenant-retail-a', 'REV-2026-089', 'w-retail-002', 'tx-earn-0715', 30,
    'OPEN', NULL, NULL,
    '中リスク（スコア 0.62）：キャンペーン対象商品の返品に伴い取消目標80ptが発生。未使用50pt取消済、消費済の未回収30ptについて過去1年間の返品率は1.8%と低いため次回付与相殺（DEBT_RECORDED）を推奨。',
    '2026-07-22 10:00:00+00', NULL
) ON CONFLICT (tenant_id, case_id) DO NOTHING;

INSERT INTO loyalty.policy_chunk (
    tenant_id, chunk_id, doc_title, section_ref, content_text, embedding_vec
) VALUES
(
    'tenant-retail-a', 'chk-rule-v1-sec4',
    'A社リテール共通ポイント会員規約 (rule_v1)', '第4条（ポイント利用・FEFO充当と返品時の期限維持）',
    'ポイント利用時は有効期限の早いロット（FEFO順）から自動的に消費されます。商品の返品に伴う利用ポイント返還時は、元の充当明細の逆順（LIFO）で元の有効期限を維持して返還され、返還処理時点で既に有効期限を満了しているロットは返還と同時に期限満了失効となります。',
    ARRAY[0.12, 0.34, -0.08, 0.51]::real[]
),
(
    'tenant-retail-a', 'chk-rule-v1-sec7',
    'A社リテール共通ポイント会員規約 (rule_v1)', '第7条（返品時の獲得ポイント取消と利用保留）',
    'ポイント付与対象商品の返品時は獲得ポイントを取り消します。既に別注文で消費済みのため未回収残が生じた場合、担当部署の審査が完了するまで新規ポイント利用を一時保留（review_case）とすることがあります。',
    ARRAY[0.25, -0.19, 0.44, 0.09]::real[]
)
ON CONFLICT (tenant_id, chunk_id) DO NOTHING;

INSERT INTO fabric_sync.member_tier_staging (
    tenant_id, wallet_id, computed_tier_code, fraud_risk_score, fabric_batch_id
) VALUES (
    'tenant-retail-a', 'w-retail-001', 'GOLD', 0.04, 'fab-copyjob-20261211-01'
) ON CONFLICT (tenant_id, wallet_id) DO NOTHING;

-- =============================================================================
-- 3. Tenant Data: tenant-card-b (Deployment Stamp)
-- =============================================================================
SET LOCAL app.tenant_id = 'tenant-card-b';

INSERT INTO loyalty.program (tenant_id, program_id, program_name, currency_unit, default_expiry_days, created_at)
VALUES ('tenant-card-b', 'prog-card-rewards', 'B社リワードポイント', 'JPY', 730, '2026-07-01 00:00:00+00')
ON CONFLICT (tenant_id, program_id) DO NOTHING;

INSERT INTO loyalty.membership_tier (tenant_id, program_id, tier_code, bonus_multiplier_bps, min_annual_spend)
VALUES
    ('tenant-card-b', 'prog-card-rewards', 'REGULAR',  10000,       0),
    ('tenant-card-b', 'prog-card-rewards', 'GOLD',     15000,  500000),
    ('tenant-card-b', 'prog-card-rewards', 'PLATINUM', 25000, 1500000)
ON CONFLICT (tenant_id, program_id, tier_code) DO NOTHING;

INSERT INTO loyalty.member (tenant_id, member_pseudo_id, status, joined_at)
VALUES ('tenant-card-b', 'mem_card_001', 'ACTIVE', '2026-04-10 00:00:00+00')
ON CONFLICT (tenant_id, member_pseudo_id) DO NOTHING;

INSERT INTO loyalty.wallet (
    tenant_id, wallet_id, program_id, member_pseudo_id, tier_code,
    available_balance, pending_balance, review_debt_total, wallet_seq, outbox_watermark_seq
) VALUES (
    'tenant-card-b', 'w-card-001', 'prog-card-rewards', 'mem_card_001', 'PLATINUM',
    1200, 0, 0, 10, 8
) ON CONFLICT (tenant_id, wallet_id) DO NOTHING;

INSERT INTO loyalty.point_lot (
    tenant_id, lot_id, wallet_id, source_tx_id,
    earned_epoch, expires_epoch, initial_points, remaining_points, expired_points, clawed_back_points
) VALUES (
    'tenant-card-b', 'LOT-CARD-01', 'w-card-001', 'tx-card-earn-10',
    1783000000, 1814536000, 1200, 1200, 0, 0
) ON CONFLICT (tenant_id, lot_id) DO NOTHING;

-- =============================================================================
-- 4. Tenant Data: tenant-dining-c (Shared Cluster + FORCE RLS)
-- =============================================================================
SET LOCAL app.tenant_id = 'tenant-dining-c';

INSERT INTO loyalty.program (tenant_id, program_id, program_name, currency_unit, default_expiry_days, created_at)
VALUES ('tenant-dining-c', 'prog-dining-stamps', 'C社ダイニング・スタンプポイント', 'JPY', 180, '2026-07-01 00:00:00+00')
ON CONFLICT (tenant_id, program_id) DO NOTHING;

INSERT INTO loyalty.membership_tier (tenant_id, program_id, tier_code, bonus_multiplier_bps, min_annual_spend)
VALUES
    ('tenant-dining-c', 'prog-dining-stamps', 'REGULAR', 10000,      0),
    ('tenant-dining-c', 'prog-dining-stamps', 'SILVER',  11000,  50000),
    ('tenant-dining-c', 'prog-dining-stamps', 'GOLD',    13000, 150000)
ON CONFLICT (tenant_id, program_id, tier_code) DO NOTHING;

INSERT INTO loyalty.member (tenant_id, member_pseudo_id, status, joined_at)
VALUES ('tenant-dining-c', 'mem_dining_001', 'ACTIVE', '2026-06-01 00:00:00+00')
ON CONFLICT (tenant_id, member_pseudo_id) DO NOTHING;

INSERT INTO pii_vault.member_pii (
    tenant_id, member_pseudo_id, key_id,
    email_hmac_blind_idx, phone_hmac_blind_idx,
    full_name_aead_cipher, email_aead_cipher, phone_aead_cipher,
    masked_display_name, masked_email, masked_phone, shredded_at
) VALUES (
    'tenant-dining-c', 'mem_dining_001', 'kv-cmk-shared-c-v1',
    'hmac_sha256:7f83b1657ff1fc53b92dc18148a1d65dfc2d4b1fa3d677284addd200126d9069',
    'hmac_sha256:6b86b273ff34fce19d6b804eff5a3f5747ada4eaa22f1d49c01e52ddb7875b4b',
    '\x01aead5f6b656e5f7361746f'::bytea,
    '\x01aead5f6b656e4064696e696e672e6a70'::bytea,
    '\x01aead5f3037303131313132323232'::bytea,
    '佐* *', 'k***@dining.jp', '070-****-2222', NULL
) ON CONFLICT (tenant_id, member_pseudo_id) DO NOTHING;

INSERT INTO loyalty.wallet (
    tenant_id, wallet_id, program_id, member_pseudo_id, tier_code,
    available_balance, pending_balance, review_debt_total, wallet_seq, outbox_watermark_seq
) VALUES (
    'tenant-dining-c', 'w-dining-001', 'prog-dining-stamps', 'mem_dining_001', 'GOLD',
    350, 0, 0, 2, 0
) ON CONFLICT (tenant_id, wallet_id) DO NOTHING;

INSERT INTO loyalty.point_lot (
    tenant_id, lot_id, wallet_id, source_tx_id,
    earned_epoch, expires_epoch, initial_points, remaining_points, expired_points, clawed_back_points
) VALUES (
    'tenant-dining-c', 'LOT-DINING-01', 'w-dining-001', 'tx-dining-earn-01',
    1783500000, 1798761600, 350, 350, 0, 0
) ON CONFLICT (tenant_id, lot_id) DO NOTHING;

RESET app.tenant_id;

COMMIT;
