-- =============================================================================
-- Migration Step 1: Oracle 19c Compatible Staging Tables on Azure HorizonDB
-- File: migration/oracle/legacy_staging.sql
-- Purpose: Target schema for Azure Database Migration Service (DMS) offline load
-- Local fixture only: SET legacy_oracle.seed_rehearsal = 'on' in the same session
-- before loading this file into an empty disposable database. Do not mix with DMS data.
-- Reference: docs/loyalty-system-design.html (Chapter 8)
-- =============================================================================

CREATE SCHEMA IF NOT EXISTS legacy_oracle;

-- Isolate staging schema: disable any legacy triggers/notifications during DMS bulk copy
SET session_replication_role = 'origin';

-- -----------------------------------------------------------------------------
-- 1. Legacy Member Master (`LEGACY_LOYALTY.T_KAIIN_MST` in Oracle 19c)
--    Oracle NUMBER(18,0) -> BIGINT, VARCHAR2 -> TEXT, DATE -> TIMESTAMPTZ
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS legacy_oracle.t_kaiin_mst (
    tenant_id           TEXT        NOT NULL DEFAULT 'tenant-retail-a',
    program_id          TEXT        NOT NULL DEFAULT 'prog-retail-jp',
    kaiin_no            TEXT        NOT NULL,              -- Legacy Member ID (Oracle VARCHAR2(20))
    kaiin_status        TEXT        NOT NULL DEFAULT '01', -- '01'=ACTIVE, '02'=SUSPENDED, '09'=WITHDRAWN
    rank_cd             TEXT        NOT NULL DEFAULT '01', -- '01'=REGULAR, '02'=SILVER, '03'=GOLD, '04'=PLATINUM
    kanji_name          TEXT        NOT NULL,              -- Raw PII in legacy Oracle (masked in rehearsal)
    email_addr          TEXT        NOT NULL,              -- Raw PII in legacy Oracle (masked in rehearsal)
    tel_no              TEXT        NOT NULL,              -- Raw PII in legacy Oracle (masked in rehearsal)
    total_point_zan     BIGINT      NOT NULL DEFAULT 0,    -- Legacy cached balance (Oracle NUMBER(18,0))
    hold_point_zan      BIGINT      NOT NULL DEFAULT 0,    -- Legacy pending balance
    nyukai_dt           TIMESTAMPTZ NOT NULL,              -- Oracle DATE (interpreted in Asia/Tokyo)
    last_upd_scn        BIGINT      NOT NULL,              -- Oracle ORA_ROWSCN at cutover freeze
    last_upd_dt         TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, program_id, kaiin_no)
);

-- -----------------------------------------------------------------------------
-- 2. Legacy Point Transaction History (`LEGACY_LOYALTY.T_POINT_HIST` in Oracle 19c)
--    Preserves legacy slip/transaction number (`denpyo_no`) for post-cutover returns
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS legacy_oracle.t_point_hist (
    tenant_id           TEXT        NOT NULL DEFAULT 'tenant-retail-a',
    program_id          TEXT        NOT NULL DEFAULT 'prog-retail-jp',
    hist_seq            BIGINT      NOT NULL,              -- Oracle sequence SEQ_POINT_HIST
    kaiin_no            TEXT        NOT NULL,
    denpyo_no           TEXT        NOT NULL,              -- Legacy business transaction ID (POS/EC slip ID)
    moto_denpyo_no      TEXT,                              -- Original slip ID for returns/clawbacks
    torihiki_kbn        TEXT        NOT NULL,              -- '10'=EARN, '20'=REDEEM, '31'=RETURN, '32'=CLAWBACK, '90'=EXPIRE, '99'=ADJUST
    point_su            BIGINT      NOT NULL,              -- Signed point delta
    taisyo_kingaku      BIGINT      NOT NULL DEFAULT 0,    -- Purchase amount in JPY
    yukokigen_ym        TEXT,                              -- Target expiration YYYYMM (e.g., '202707')
    target_lot_key      TEXT,                              -- Legacy bucket/lot key if tracked
    hassei_dt           TIMESTAMPTZ NOT NULL,              -- Business timestamp (JST)
    tempo_cd            TEXT        NOT NULL DEFAULT 'EC01',
    ora_scn             BIGINT      NOT NULL,
    PRIMARY KEY (tenant_id, program_id, hist_seq),
    UNIQUE (tenant_id, program_id, denpyo_no)
);

-- -----------------------------------------------------------------------------
-- 3. Legacy Expiration-Month Balance Summary (`LEGACY_LOYALTY.T_POINT_ZAN_YM`)
--    Source of truth for Member x Program x Expiration-Month reconciliation
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS legacy_oracle.t_point_zan_ym (
    tenant_id           TEXT        NOT NULL DEFAULT 'tenant-retail-a',
    program_id          TEXT        NOT NULL DEFAULT 'prog-retail-jp',
    kaiin_no            TEXT        NOT NULL,
    yukokigen_ym        TEXT        NOT NULL,              -- 'YYYYMM' or '999912' for non-expiring
    source_denpyo_no    TEXT        NOT NULL,              -- Earliest/primary earn slip ID for this bucket
    earned_dt           TIMESTAMPTZ NOT NULL,              -- Bucket initial grant timestamp
    expires_dt          TIMESTAMPTZ,                       -- Exclusive expiration timestamp (1st of next month 00:00 JST)
    fuyo_point_su       BIGINT      NOT NULL CHECK (fuyo_point_su > 0),
    zan_point_su        BIGINT      NOT NULL CHECK (zan_point_su >= 0),
    sikko_point_su      BIGINT      NOT NULL DEFAULT 0 CHECK (sikko_point_su >= 0),
    torikesi_point_su   BIGINT      NOT NULL DEFAULT 0 CHECK (torikesi_point_su >= 0),
    PRIMARY KEY (tenant_id, program_id, kaiin_no, yukokigen_ym, source_denpyo_no)
);

-- DMS may supply an already normalized expires_dt or the original Gregorian
-- Oracle DATE (inclusive, date-only). The build job normalizes the latter in
-- place before reconstruction and reconciliation, and rejects missing values.
-- For the non-expiring 999912 bucket, continue to supply expires_dt.
ALTER TABLE legacy_oracle.t_point_zan_ym
    ADD COLUMN IF NOT EXISTS oracle_inclusive_expiry_date DATE,
    ALTER COLUMN expires_dt DROP NOT NULL;

-- -----------------------------------------------------------------------------
-- 4. Migration Exception Queue (Populated during build_ledger_job.sql)
--    Captures unresolvable legacy discrepancies without silent guessing
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS legacy_oracle.migration_exception_queue (
    exception_id        TEXT        PRIMARY KEY,
    tenant_id           TEXT        NOT NULL,
    program_id          TEXT        NOT NULL,
    kaiin_no            TEXT        NOT NULL,
    denpyo_no           TEXT,
    anomaly_code        TEXT        NOT NULL,
    expected_points     BIGINT      NOT NULL,
    actual_points       BIGINT      NOT NULL,
    variance_points     BIGINT      NOT NULL,
    detail_json         JSONB       NOT NULL DEFAULT '{}'::jsonb,
    ai_cluster_id       TEXT,
    ai_root_cause       TEXT,
    detected_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- -----------------------------------------------------------------------------
-- 5. Opt-in synthetic rehearsal rows (illustrative SCN 894120550)
-- -----------------------------------------------------------------------------
DO $$
BEGIN
IF current_setting('legacy_oracle.seed_rehearsal', true) IS DISTINCT FROM 'on' THEN
    RETURN;
END IF;

INSERT INTO legacy_oracle.t_kaiin_mst (
    tenant_id, program_id, kaiin_no, kaiin_status, rank_cd,
    kanji_name, email_addr, tel_no, total_point_zan, hold_point_zan, nyukai_dt, last_upd_scn
) VALUES
    ('tenant-retail-a', 'prog-retail-jp', 'K0001001', '01', '03',
     '山田 太郎', 'taro.yamada@example.jp', '090-1234-5678', 850, 0, '2024-04-01T00:00:00+09:00', 894120550),
    ('tenant-retail-a', 'prog-retail-jp', 'K0001002', '01', '02',
     '佐藤 花子', 'hanako.sato@example.jp', '080-9876-5432', 420, 0, '2025-01-15T00:00:00+09:00', 894120550)
ON CONFLICT (tenant_id, program_id, kaiin_no) DO NOTHING;

-- Member K0001001: Earned 500pt (2027-05) + 600pt (2027-08), Redeemed 250pt from 2027-05 -> Remaining 250 + 600 = 850pt
-- Member K0001002: Earned 420pt (2027-06) -> Remaining 420pt
INSERT INTO legacy_oracle.t_point_zan_ym (
    tenant_id, program_id, kaiin_no, yukokigen_ym, source_denpyo_no,
    earned_dt, expires_dt, fuyo_point_su, zan_point_su, sikko_point_su, torikesi_point_su
) VALUES
    ('tenant-retail-a', 'prog-retail-jp', 'K0001001', '202705', 'ORA-SLIP-20260510-001',
     '2026-05-10T10:15:00+09:00', '2027-06-01T00:00:00+09:00', 500, 250, 0, 0),
    ('tenant-retail-a', 'prog-retail-jp', 'K0001001', '202708', 'ORA-SLIP-20260812-002',
     '2026-08-12T14:20:00+09:00', '2027-09-01T00:00:00+09:00', 600, 600, 0, 0),
    ('tenant-retail-a', 'prog-retail-jp', 'K0001002', '202706', 'ORA-SLIP-20260620-003',
     '2026-06-20T11:00:00+09:00', '2027-07-01T00:00:00+09:00', 420, 420, 0, 0)
ON CONFLICT (tenant_id, program_id, kaiin_no, yukokigen_ym, source_denpyo_no) DO NOTHING;

INSERT INTO legacy_oracle.t_point_hist (
    tenant_id, program_id, hist_seq, kaiin_no, denpyo_no, moto_denpyo_no,
    torihiki_kbn, point_su, taisyo_kingaku, yukokigen_ym, target_lot_key, hassei_dt, tempo_cd, ora_scn
) VALUES
    ('tenant-retail-a', 'prog-retail-jp', 1001, 'K0001001', 'ORA-SLIP-20260510-001', NULL,
     '10', 500, 50000, '202705', 'ora_lot_K0001001_202705_ORA-SLIP-20260510-001', '2026-05-10T10:15:00+09:00', 'ST01', 894110100),
    ('tenant-retail-a', 'prog-retail-jp', 1002, 'K0001001', 'ORA-SLIP-20260812-002', NULL,
     '10', 600, 60000, '202708', 'ora_lot_K0001001_202708_ORA-SLIP-20260812-002', '2026-08-12T14:20:00+09:00', 'EC01', 894115200),
    ('tenant-retail-a', 'prog-retail-jp', 1003, 'K0001001', 'ORA-SLIP-20260901-004', NULL,
     '20', -250, 0, '202705', 'ora_lot_K0001001_202705_ORA-SLIP-20260510-001', '2026-09-01T18:30:00+09:00', 'EC01', 894119900),
    ('tenant-retail-a', 'prog-retail-jp', 1004, 'K0001002', 'ORA-SLIP-20260620-003', NULL,
     '10', 420, 42000, '202706', 'ora_lot_K0001002_202706_ORA-SLIP-20260620-003', '2026-06-20T11:00:00+09:00', 'ST02', 894112300)
ON CONFLICT (tenant_id, program_id, hist_seq) DO NOTHING;
END
$$;
