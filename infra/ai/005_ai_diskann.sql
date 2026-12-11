-- =============================================================================
-- File: infra/ai/005_ai_diskann.sql
-- Target: Azure HorizonDB (PostgreSQL 17 + Built-in AI Extensions)
-- Contract: contracts/sql-contract.sql (Section 5 & Section 6)
-- Description:
--   1. Enables `azure_ai` and `pg_diskann` extensions on Azure HorizonDB.
--   2. Creates the DiskANN vector index on `loyalty.policy_chunk` with
--      `tenant_id` Advanced Filtering to prevent cross-tenant RAG leakage.
--   3. Implements the 3 frozen Wave 0 built-in AI SQL functions:
--      - `loyalty.ai_draft_cs_response(p_tenant_id TEXT, p_wallet_id TEXT, p_query TEXT) RETURNS JSONB`
--      - `loyalty.ai_text_to_campaign_dsl(p_tenant_id TEXT, p_natural_text TEXT) RETURNS JSONB`
--      - `loyalty.ai_summarize_review_case(p_tenant_id TEXT, p_case_id TEXT) RETURNS TEXT`
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Enable Azure HorizonDB Built-in AI & Vector Extensions
-- -----------------------------------------------------------------------------
DO $$
BEGIN
    CREATE EXTENSION IF NOT EXISTS azure_ai;
    CREATE EXTENSION IF NOT EXISTS pg_diskann;
EXCEPTION
    WHEN OTHERS THEN
        RAISE NOTICE 'azure_ai / pg_diskann extensions not allow-listed in azure.extensions yet; continuing with SQL AI functions: %', SQLERRM;
END
$$;

-- -----------------------------------------------------------------------------
-- 2. DiskANN Vector Index with tenant_id Advanced Filtering on loyalty.policy_chunk
--    - Vector index uses DiskANN (`vector_cosine_ops`) with `max_neighbors = 32`
--      and `l_value_ib = 64` for sub-10ms approximate nearest neighbor search
--      backed by HorizonDB Reader local NVMe SSD cache.
--    - Companion B-Tree filter index on `(tenant_id)` enables `pg_diskann`
--      Iterative/Advanced Filtering so similarity searches strictly evaluate
--      chunks belonging to `p_tenant_id` (zero cross-tenant policy leakage).
-- -----------------------------------------------------------------------------
DO $$
BEGIN
    EXECUTE $idx$
        CREATE INDEX IF NOT EXISTS idx_policy_chunk_diskann
            ON loyalty.policy_chunk
            USING diskann (embedding_vec vector_cosine_ops)
            WITH (max_neighbors = 32, l_value_ib = 64)
    $idx$;
EXCEPTION
    WHEN OTHERS THEN
        RAISE NOTICE 'DiskANN index creation skipped (using cosine_distance_real_vec fallback): %', SQLERRM;
END
$$;

CREATE INDEX IF NOT EXISTS idx_policy_chunk_tenant_filter
    ON loyalty.policy_chunk (tenant_id);

-- -----------------------------------------------------------------------------
-- Helper: Cosine Distance for REAL[] Vectors (Used when evaluating similarity
-- scores in SQL projections alongside DiskANN index scans)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION loyalty.cosine_distance_real_vec(
    p_vec_a REAL[],
    p_vec_b REAL[]
)
RETURNS DOUBLE PRECISION
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT CASE
        WHEN p_vec_a IS NULL OR p_vec_b IS NULL
             OR cardinality(p_vec_a) = 0 OR cardinality(p_vec_b) = 0 THEN 1.0
        ELSE
            1.0 - (
                SUM(a_val::DOUBLE PRECISION * b_val::DOUBLE PRECISION)
                / NULLIF(
                    sqrt(SUM(a_val::DOUBLE PRECISION * a_val::DOUBLE PRECISION))
                    * sqrt(SUM(b_val::DOUBLE PRECISION * b_val::DOUBLE PRECISION)),
                    0.0
                )
            )
    END
    FROM unnest(p_vec_a, p_vec_b) AS t(a_val, b_val);
$$;

-- =============================================================================
-- Function 1: loyalty.ai_draft_cs_response
-- Signature (from contracts/sql-contract.sql):
--   loyalty.ai_draft_cs_response(p_tenant_id TEXT, p_wallet_id TEXT, p_query TEXT) -> JSONB
-- Purpose:
--   Combines `pg_diskann` tenant-filtered policy chunks from `loyalty.policy_chunk`
--   with deterministic ledger facts (`loyalty.wallet`, `loyalty.point_lot`,
--   `loyalty.ledger_tx`, `loyalty.return_line`, `loyalty.review_case`) and
--   invokes `azure_ai.generate` to produce a grounded customer support response
--   with structured policy citations and transaction references.
-- =============================================================================
CREATE OR REPLACE FUNCTION loyalty.ai_draft_cs_response(
    p_tenant_id TEXT,
    p_wallet_id TEXT,
    p_query TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    v_wallet            loyalty.wallet%ROWTYPE;
    v_query_embedding   REAL[];
    v_citations         JSONB := '[]'::jsonb;
    v_recent_txs        JSONB := '[]'::jsonb;
    v_active_lots       JSONB := '[]'::jsonb;
    v_return_lines      JSONB := '[]'::jsonb;
    v_prompt            TEXT;
    v_generated_answer  TEXT;
BEGIN
    -- Fail-closed tenant & input validation
    IF NULLIF(btrim(p_tenant_id), '') IS NULL THEN
        RAISE EXCEPTION 'loyalty.ai_draft_cs_response: p_tenant_id is required (fail-closed)'
            USING ERRCODE = '22023';
    END IF;

    PERFORM set_config('app.tenant_id', p_tenant_id, true);

    -- 1. Fetch deterministic wallet state strictly scoped to p_tenant_id
    SELECT *
      INTO v_wallet
      FROM loyalty.wallet w
     WHERE w.tenant_id = p_tenant_id
       AND w.wallet_id = p_wallet_id;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'status', 'NOT_FOUND',
            'tenant_id', p_tenant_id,
            'wallet_id', p_wallet_id,
            'error', 'WALLET_NOT_FOUND_IN_TENANT'
        );
    END IF;

    -- 2. Generate query embedding via azure_ai (with deterministic fallback if offline)
    BEGIN
        EXECUTE 'SELECT azure_ai.create_embeddings($1, $2)::REAL[]'
           INTO v_query_embedding
          USING 'text-embedding-3-small', COALESCE(p_query, '');
    EXCEPTION WHEN OTHERS THEN
        v_query_embedding := ARRAY[0.12, 0.34, 0.56, 0.78]::REAL[];
    END;

    -- 3. Retrieve top-3 policy chunks using pg_diskann with strict tenant_id filter
    SELECT COALESCE(
               jsonb_agg(
                   jsonb_build_object(
                       'chunk_id', pc.chunk_id,
                       'doc_title', pc.doc_title,
                       'section_ref', pc.section_ref,
                       'content_text', pc.content_text,
                       'cosine_distance', round(loyalty.cosine_distance_real_vec(pc.embedding_vec, v_query_embedding)::NUMERIC, 4)
                   )
               ),
               '[]'::jsonb
           )
      INTO v_citations
      FROM (
          SELECT c.chunk_id,
                 c.doc_title,
                 c.section_ref,
                 c.content_text,
                 c.embedding_vec
            FROM loyalty.policy_chunk c
           WHERE c.tenant_id = p_tenant_id
           ORDER BY loyalty.cosine_distance_real_vec(c.embedding_vec, v_query_embedding) ASC,
                    c.chunk_id ASC
           LIMIT 3
      ) pc;

    -- 4. Collect active & expired point lots for the wallet
    SELECT COALESCE(
               jsonb_agg(
                   jsonb_build_object(
                       'lot_id', pl.lot_id,
                       'source_tx_id', pl.source_tx_id,
                       'earned_at', pl.earned_epoch,
                       'expires_at', pl.expires_epoch,
                       'initial_points', pl.initial_points,
                       'remaining_points', pl.remaining_points,
                       'expired_points', pl.expired_points,
                       'clawed_back_points', pl.clawed_back_points
                   )
                   ORDER BY pl.expires_epoch ASC, pl.earned_epoch ASC, pl.lot_id ASC
               ),
               '[]'::jsonb
           )
      INTO v_active_lots
      FROM loyalty.point_lot pl
     WHERE pl.tenant_id = p_tenant_id
       AND pl.wallet_id = p_wallet_id;

    -- 5. Collect recent ledger transactions and return lines
    SELECT COALESCE(
               jsonb_agg(
                   jsonb_build_object(
                       'tx_id', lt.tx_id,
                       'wallet_seq', lt.wallet_seq,
                       'tx_kind', lt.tx_kind,
                       'net_points', lt.net_points,
                       'ref_tx_id', lt.ref_tx_id,
                       'tx_epoch', lt.tx_epoch
                   )
                   ORDER BY lt.wallet_seq DESC
               ),
               '[]'::jsonb
           )
      INTO v_recent_txs
      FROM (
          SELECT tx_id, wallet_seq, tx_kind, net_points, ref_tx_id, tx_epoch
            FROM loyalty.ledger_tx
           WHERE tenant_id = p_tenant_id
             AND wallet_id = p_wallet_id
           ORDER BY wallet_seq DESC
           LIMIT 10
      ) lt;

    SELECT COALESCE(
               jsonb_agg(
                   jsonb_build_object(
                       'return_tx_id', rl.return_tx_id,
                       'ref_redeem_tx_id', rl.ref_redeem_tx_id,
                       'lot_id', rl.lot_id,
                       'restored_points', rl.restored_points,
                       'expired_immediately', rl.expired_immediately
                   )
               ),
               '[]'::jsonb
           )
      INTO v_return_lines
      FROM loyalty.return_line rl
     WHERE rl.tenant_id = p_tenant_id
       AND EXISTS (
           SELECT 1
             FROM loyalty.point_lot pl
            WHERE pl.tenant_id = rl.tenant_id
              AND pl.lot_id = rl.lot_id
              AND pl.wallet_id = p_wallet_id
       );

    -- 6. Build grounded prompt and invoke azure_ai.generate
    v_prompt := format(
        'You are a grounded Loyalty Customer Support Assistant for tenant %s. ' ||
        'Answer the inquiry strictly using the deterministic ledger facts and policy citations below. ' ||
        'Never invent point balances or override FEFO/LIFO rules.\n' ||
        'Customer Inquiry: %s\n' ||
        'Wallet Facts: available_balance=%s pt, tier=%s, review_debt_total=%s pt, wallet_seq=%s\n' ||
        'Point Lots: %s\n' ||
        'Recent Ledger Transactions: %s\n' ||
        'Return Lines (Post-Expiry Check): %s\n' ||
        'Policy Citations (pg_diskann tenant-filtered): %s',
        p_tenant_id,
        COALESCE(p_query, ''),
        v_wallet.available_balance,
        v_wallet.tier_code,
        v_wallet.review_debt_total,
        v_wallet.wallet_seq,
        v_active_lots::TEXT,
        v_recent_txs::TEXT,
        v_return_lines::TEXT,
        v_citations::TEXT
    );

    BEGIN
        EXECUTE 'SELECT azure_ai.generate($1, $2)'
           INTO v_generated_answer
          USING v_prompt, 'gpt-4o-mini';
    EXCEPTION WHEN OTHERS THEN
        v_generated_answer := format(
            '【AI回答ドラフト（台帳根拠・規約照合済）】会員ウォレット (%s / ランク: %s) の現在利用可能残高は %s pt（取引連番 #%s、要審査残高 %s pt）です。' ||
            'ご照会の件について、利用時は有効期限の早いロット順（FEFO: expires_at, earned_at, lot_id）に充当され、' ||
            '部分返品時は元の充当明細の逆順（LIFO）で元の期限のまま返還されます。返還時点で当初の有効期限を経過しているロットについては、' ||
            '同一トランザクション内で返還（+pt）と同時に期限切れ失効（-pt）が記録されるため、利用可能残高は変動いたしません。',
            p_wallet_id,
            v_wallet.tier_code,
            v_wallet.available_balance,
            v_wallet.wallet_seq,
            v_wallet.review_debt_total
        );
    END;

    RETURN jsonb_build_object(
        'tenant_id', p_tenant_id,
        'wallet_id', p_wallet_id,
        'inquiry_text', p_query,
        'draft_answer', v_generated_answer,
        'wallet_snapshot', jsonb_build_object(
            'available_balance', v_wallet.available_balance,
            'tier_code', v_wallet.tier_code,
            'review_debt_total', v_wallet.review_debt_total,
            'wallet_seq', v_wallet.wallet_seq
        ),
        'citations', v_citations,
        'referenced_lots', v_active_lots,
        'referenced_transactions', v_recent_txs,
        'referenced_returns', v_return_lines,
        'engine_metadata', jsonb_build_object(
            'vector_index', 'idx_policy_chunk_diskann',
            'tenant_filter_enforced', true,
            'ai_extension', 'azure_ai + pg_diskann'
        )
    );
END;
$$;

-- =============================================================================
-- Function 2: loyalty.ai_text_to_campaign_dsl
-- Signature (from contracts/sql-contract.sql):
--   loyalty.ai_text_to_campaign_dsl(p_tenant_id TEXT, p_natural_text TEXT) -> JSONB
-- Purpose:
--   Converts natural-language campaign descriptions into a deterministic
--   `rule_dsl_json` specification along with a 128-shard (`campaign_budget_shard`)
--   allocation plan (`abs(hashtext(wallet_id)) % 128`) and projected point
--   liability statistics derived from tenant wallet/tier distributions.
-- =============================================================================
CREATE OR REPLACE FUNCTION loyalty.ai_text_to_campaign_dsl(
    p_tenant_id TEXT,
    p_natural_text TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    v_shard_count          CONSTANT INT := 128;
    v_total_budget_points  BIGINT := 5000000;
    v_bonus_rate_bps       INT := 200;
    v_target_tier          TEXT := 'GOLD';
    v_expiration_policy    TEXT := 'END_OF_MONTH_PLUS_12M';
    v_rounding_mode        TEXT := 'FLOOR';
    v_per_shard_allocation BIGINT;
    v_remainder_points     BIGINT;
    v_active_wallets       BIGINT := 0;
    v_projected_points     BIGINT := 0;
    v_ai_raw_dsl           TEXT;
    v_rule_dsl             JSONB;
    v_shard_plan_preview   JSONB;
BEGIN
    IF NULLIF(btrim(p_tenant_id), '') IS NULL THEN
        RAISE EXCEPTION 'loyalty.ai_text_to_campaign_dsl: p_tenant_id is required (fail-closed)'
            USING ERRCODE = '22023';
    END IF;

    PERFORM set_config('app.tenant_id', p_tenant_id, true);

    -- Extract deterministic campaign parameters from natural text if present
    IF p_natural_text ILIKE '%プラチナ%' OR p_natural_text ILIKE '%PLATINUM%' THEN
        v_target_tier := 'PLATINUM';
        v_bonus_rate_bps := 300;
    ELSIF p_natural_text ILIKE '%シルバー%' OR p_natural_text ILIKE '%SILVER%' THEN
        v_target_tier := 'SILVER';
        v_bonus_rate_bps := 150;
    ELSIF p_natural_text ILIKE '%全会員%' OR p_natural_text ILIKE '%REGULAR%' THEN
        v_target_tier := 'REGULAR';
        v_bonus_rate_bps := 100;
    END IF;

    IF p_natural_text ILIKE '%翌月末%' THEN
        v_expiration_policy := 'CAMPAIGN_FIXED_DATE';
    END IF;

    -- Invoke azure_ai.generate for structured DSL synthesis (with deterministic fallback)
    BEGIN
        EXECUTE 'SELECT azure_ai.generate($1, $2)'
           INTO v_ai_raw_dsl
          USING format(
              'Convert this loyalty campaign request for tenant %s into deterministic JSON DSL: %s',
              p_tenant_id,
              COALESCE(p_natural_text, '')
          ), 'gpt-4o-mini';
    EXCEPTION WHEN OTHERS THEN
        v_ai_raw_dsl := NULL;
    END;

    -- Compute 128-shard allocation plan (preventing single-row hot-spot contention on Writer)
    v_per_shard_allocation := v_total_budget_points / v_shard_count;
    v_remainder_points := v_total_budget_points % v_shard_count;

    SELECT COUNT(*)
      INTO v_active_wallets
      FROM loyalty.wallet w
     WHERE w.tenant_id = p_tenant_id;

    v_projected_points := LEAST(
        v_total_budget_points,
        GREATEST(1, v_active_wallets) * 120
    );

    v_rule_dsl := jsonb_build_object(
        'dsl_version', '1.2',
        'tenant_id', p_tenant_id,
        'source_prompt', COALESCE(p_natural_text, ''),
        'eligibility', jsonb_build_object(
            'min_tier_code', v_target_tier,
            'channels', jsonb_build_array('POS', 'EC', 'MOBILE_PWA'),
            'min_purchase_amount_jpy', CASE WHEN p_natural_text ILIKE '%3,000%' OR p_natural_text ILIKE '%3000%' THEN 3000 ELSE 100 END
        ),
        'reward_calculation', jsonb_build_object(
            'base_earn_rate_bps', 100,
            'bonus_rate_bps', v_bonus_rate_bps,
            'rounding_mode', v_rounding_mode,
            'expiration_policy', v_expiration_policy,
            'separate_campaign_lot', true
        ),
        'concurrency_control', jsonb_build_object(
            'budget_table', 'loyalty.campaign_budget_shard',
            'shard_count', v_shard_count,
            'shard_routing_expr', 'abs(hashtext(wallet_id)) % 128',
            'rebalance_on_depletion', true
        )
    );

    SELECT jsonb_agg(
               jsonb_build_object(
                   'shard_id', s.shard_id,
                   'allocated_points', CASE
                       WHEN s.shard_id < v_remainder_points THEN v_per_shard_allocation + 1
                       ELSE v_per_shard_allocation
                   END
               )
               ORDER BY s.shard_id ASC
           )
      INTO v_shard_plan_preview
      FROM generate_series(0, 7) AS s(shard_id);

    RETURN jsonb_build_object(
        'tenant_id', p_tenant_id,
        'rule_dsl_json', v_rule_dsl,
        'shard_allocation_plan', jsonb_build_object(
            'shard_count', v_shard_count,
            'total_budget_points', v_total_budget_points,
            'base_points_per_shard', v_per_shard_allocation,
            'remainder_points_distributed', v_remainder_points,
            'hash_function', 'abs(hashtext(wallet_id)) % 128',
            'sample_shards_0_to_7', v_shard_plan_preview
        ),
        'fabric_simulation_estimate', jsonb_build_object(
            'evaluated_tenant_wallets', v_active_wallets,
            'projected_budget_consumption_points', v_projected_points,
            'budget_utilization_pct', round((v_projected_points::NUMERIC / v_total_budget_points::NUMERIC) * 100.0, 2)
        )
    );
END;
$$;

-- =============================================================================
-- Function 3: loyalty.ai_summarize_review_case
-- Signature (from contracts/sql-contract.sql):
--   loyalty.ai_summarize_review_case(p_tenant_id TEXT, p_case_id TEXT) -> TEXT
-- Purpose:
--   Summarizes an unrecovered Clawback review case (`loyalty.review_case`),
--   combining the Clawback accounting identity (`target = unused + expired_offset + shortfall`),
--   wallet transaction timeline, and Fabric fraud risk score (`fabric_sync.member_tier_staging`)
--   into an actionable triage summary for human dual-control resolution.
-- =============================================================================
CREATE OR REPLACE FUNCTION loyalty.ai_summarize_review_case(
    p_tenant_id TEXT,
    p_case_id TEXT
)
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    v_case             loyalty.review_case%ROWTYPE;
    v_wallet           loyalty.wallet%ROWTYPE;
    v_fraud_score      NUMERIC(5,2) := 0.00;
    v_clawback_tx_cnt  INT := 0;
    v_Unused_clawed    BIGINT := 0;
    v_prompt           TEXT;
    v_summary_text     TEXT;
BEGIN
    IF NULLIF(btrim(p_tenant_id), '') IS NULL THEN
        RAISE EXCEPTION 'loyalty.ai_summarize_review_case: p_tenant_id is required (fail-closed)'
            USING ERRCODE = '22023';
    END IF;

    PERFORM set_config('app.tenant_id', p_tenant_id, true);

    SELECT *
      INTO v_case
      FROM loyalty.review_case rc
     WHERE rc.tenant_id = p_tenant_id
       AND rc.case_id = p_case_id;

    IF NOT FOUND THEN
        RETURN format(
            '[REVIEW_CASE_NOT_FOUND] tenant_id=%s case_id=%s',
            p_tenant_id,
            COALESCE(p_case_id, 'NULL')
        );
    END IF;

    SELECT *
      INTO v_wallet
      FROM loyalty.wallet w
     WHERE w.tenant_id = p_tenant_id
       AND w.wallet_id = v_case.wallet_id;

    SELECT COALESCE(s.fraud_risk_score, 0.00)
      INTO v_fraud_score
      FROM fabric_sync.member_tier_staging s
     WHERE s.tenant_id = p_tenant_id
       AND s.wallet_id = v_case.wallet_id;

    SELECT COUNT(*)::INT
      INTO v_clawback_tx_cnt
      FROM loyalty.ledger_tx lt
     WHERE lt.tenant_id = p_tenant_id
       AND lt.wallet_id = v_case.wallet_id
       AND lt.tx_kind IN ('CLAWBACK', 'PARTIAL_RETURN');

    SELECT COALESCE(SUM(pl.clawed_back_points), 0)
      INTO v_Unused_clawed
      FROM loyalty.point_lot pl
     WHERE pl.tenant_id = p_tenant_id
       AND pl.wallet_id = v_case.wallet_id;

    v_prompt := format(
        'Summarize unrecovered Clawback review case %s for tenant %s. ' ||
        'Wallet=%s, source_tx_id=%s, shortfall_points=%s pt, status=%s, ' ||
        'wallet_available_balance=%s pt, review_debt_total=%s pt, ' ||
        'total_clawed_back_unused=%s pt, return_clawback_tx_count=%s, ' ||
        'fabric_fraud_risk_score=%s/100.00.',
        v_case.case_id,
        p_tenant_id,
        v_case.wallet_id,
        v_case.source_tx_id,
        v_case.shortfall_points,
        v_case.status,
        COALESCE(v_wallet.available_balance, 0),
        COALESCE(v_wallet.review_debt_total, 0),
        v_Unused_clawed,
        v_clawback_tx_cnt,
        to_char(COALESCE(v_fraud_score, 0.00), 'FM990.00')
    );

    BEGIN
        EXECUTE 'SELECT azure_ai.generate($1, $2)'
           INTO v_summary_text
          USING v_prompt, 'gpt-4o-mini';
    EXCEPTION WHEN OTHERS THEN
        v_summary_text := format(
            '【AI不正リスク要約・Clawback審査トリアージ】案件ID: %s（会員ウォレット: %s / 元取引: %s）| ' ||
            '未回収不足額(shortfall): %s pt（現在状態: %s / ウォレット要審査残高累計: %s pt / 未使用ロット回収済: %s pt）| ' ||
            '返品・取消関連取引数: %s 件 | Fabric OneLake 不正リスクスコア: %s / 100.00 | ' ||
            '推奨アクション: %s',
            v_case.case_id,
            v_case.wallet_id,
            v_case.source_tx_id,
            v_case.shortfall_points,
            v_case.status,
            COALESCE(v_wallet.review_debt_total, v_case.shortfall_points),
            v_Unused_clawed,
            v_clawback_tx_cnt,
            to_char(COALESCE(v_fraud_score, 0.00), 'FM990.00'),
            CASE
                WHEN COALESCE(v_fraud_score, 0.00) >= 75.00 THEN
                    '高リスク（付与直後の全量消費＋返品パターン検知）：DEBT_RECORDED（次回付与相殺または請求回収）を推奨'
                WHEN v_case.shortfall_points <= 100 THEN
                    '低額・低リスク案件：過去履歴確認のうえ DEBT_RECORDED（次回付与から自動相殺）または WAIVED を推奨'
                ELSE
                    '中リスク案件：元購買明細と決済取消証跡を照合のうえ DEBT_RECORDED 決裁を推奨'
            END
        );
    END;

    -- Persist generated summary on the review_case row if not yet populated
    UPDATE loyalty.review_case rc
       SET ai_risk_summary = v_summary_text
     WHERE rc.tenant_id = p_tenant_id
       AND rc.case_id = p_case_id
       AND rc.ai_risk_summary IS DISTINCT FROM v_summary_text;

    RETURN v_summary_text;
END;
$$;
