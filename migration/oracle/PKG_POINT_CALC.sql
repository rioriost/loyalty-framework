-- =============================================================================
-- Legacy Oracle 19c PL/SQL Package Specification & Body (Source Artifact)
-- File: migration/oracle/PKG_POINT_CALC.sql
-- Purpose: Input artifact for VS Code PostgreSQL Extension + AI Rule Extraction
-- =============================================================================

CREATE OR REPLACE PACKAGE LEGACY_LOYALTY.PKG_POINT_CALC AS
    -- Program & Rule Constants
    c_rule_id              CONSTANT VARCHAR2(32) := 'ora_rule_retail_v1';
    c_program_id           CONSTANT VARCHAR2(32) := 'prog-retail-jp';
    c_base_rate_bps        CONSTANT NUMBER(10,0) := 100; -- 1.00% (100 bps)
    c_sync_expire_limit    CONSTANT NUMBER(10,0) := 50;
    c_budget_shard_count   CONSTANT NUMBER(10,0) := 128;

    -- Transaction Kind Codes in T_POINT_HIST.TORIHIKI_KBN
    c_kbn_earn             CONSTANT CHAR(2) := '10'; -- 通常付与 (EARN)
    c_kbn_redeem           CONSTANT CHAR(2) := '20'; -- ポイント利用 (REDEEM)
    c_kbn_return_restore   CONSTANT CHAR(2) := '31'; -- 利用返還 (PARTIAL_RETURN)
    c_kbn_clawback         CONSTANT CHAR(2) := '32'; -- 獲得取消 (CLAWBACK)
    c_kbn_expire           CONSTANT CHAR(2) := '90'; -- 期限失効 (EXPIRE_SWEEP)
    c_kbn_admin_minus      CONSTANT CHAR(2) := '99'; -- 運営減算調整 (ADJUSTMENT)

    FUNCTION fn_calc_earn_points(
        p_purchase_amount_jpy IN NUMBER,
        p_bonus_mult_bps      IN NUMBER DEFAULT 10000
    ) RETURN NUMBER;

    FUNCTION fn_calc_expiry_date(
        p_earned_date IN DATE
    ) RETURN DATE;
END PKG_POINT_CALC;
/

CREATE OR REPLACE PACKAGE BODY LEGACY_LOYALTY.PKG_POINT_CALC AS

    -- Implicit Spec 1: Floor rounding via TRUNC (never ROUND half-up)
    -- Base points = TRUNC(amount * base_rate_bps / 10000)
    -- Tier bonus  = TRUNC(base_points * bonus_mult_bps / 10000)
    FUNCTION fn_calc_earn_points(
        p_purchase_amount_jpy IN NUMBER,
        p_bonus_mult_bps      IN NUMBER DEFAULT 10000
    ) RETURN NUMBER IS
        v_raw_points NUMBER;
    BEGIN
        IF p_purchase_amount_jpy IS NULL OR p_purchase_amount_jpy <= 0 THEN
            RETURN 0;
        END IF;
        -- Implicit floor truncation rule:
        v_raw_points := TRUNC((p_purchase_amount_jpy * c_base_rate_bps) / 10000);
        v_raw_points := TRUNC((v_raw_points * NVL(p_bonus_mult_bps, 10000)) / 10000);
        RETURN v_raw_points;
    END fn_calc_earn_points;

    -- Implicit Spec 2: End-of-month + 12 months expiration policy
    -- Oracle DATE stores inclusive end-of-month; HorizonDB uses exclusive next-month 1st 00:00:00 JST
    FUNCTION fn_calc_expiry_date(
        p_earned_date IN DATE
    ) RETURN DATE IS
    BEGIN
        -- Implicit END_OF_MONTH_PLUS_12M rule:
        RETURN LAST_DAY(ADD_MONTHS(TRUNC(p_earned_date, 'MM'), 12));
    END fn_calc_expiry_date;

END PKG_POINT_CALC;
/
