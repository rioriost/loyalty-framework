use crate::{ApiError, ReviewCase, WalletSummaryDto};
use deadpool_postgres::{Manager, Pool, Runtime, Transaction};
use loyalty_core::{
    LotSnapshot, StepOutput, TraceCommand, TraceInput, TraceOutput, TransactionRecord,
};
use postgres_native_tls::MakeTlsConnector;
use serde::{Deserialize, Serialize};
use tokio_postgres::IsolationLevel;

#[derive(Deserialize)]
pub(crate) struct PostedCommand {
    #[serde(flatten)]
    pub step: StepOutput,
    pub transaction: Option<TransactionRecord>,
}

#[derive(Serialize)]
pub(crate) struct AdjustmentAudit<'a> {
    pub actor_id: &'a str,
    pub approver_id: &'a str,
    pub adjustment_reason: &'a str,
}

pub(crate) struct StoredWallet {
    pub summary: WalletSummaryDto,
    pub lots: Vec<LotSnapshot>,
    pub transactions: Vec<TransactionRecord>,
}

fn database_error(context: &str, error: impl std::fmt::Display) -> ApiError {
    eprintln!("{context}: {error}");
    ApiError::DatabaseUnavailable
}

fn decode<T: serde::de::DeserializeOwned>(value: &str) -> Result<T, ApiError> {
    serde_json::from_str(value).map_err(|error| database_error("Invalid DB response", error))
}

async fn enter_tenant(tx: &Transaction<'_>, tenant_id: &str) -> Result<(), ApiError> {
    if tenant_id.trim().is_empty() {
        return Err(ApiError::MissingTenantContext);
    }
    tx.batch_execute("SET LOCAL ROLE loyalty_app_role")
        .await
        .map_err(|error| database_error("Set DB role", error))?;
    tx.query_one(
        "SELECT set_config('app.tenant_id', $1, true)",
        &[&tenant_id],
    )
    .await
    .map_err(|error| database_error("Set DB tenant context", error))?;
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RlsLiveVerificationReport {
    pub pg_version: String,
    pub rls_fail_closed_select_zero: bool,
    pub rls_fail_closed_insert_rejected: bool,
    pub cross_tenant_select_zero: bool,
    pub cross_tenant_insert_rejected: bool,
}

impl RlsLiveVerificationReport {
    pub fn all_passed(&self) -> bool {
        self.rls_fail_closed_select_zero
            && self.rls_fail_closed_insert_rejected
            && self.cross_tenant_select_zero
            && self.cross_tenant_insert_rejected
    }
}

/// Real PostgreSQL 17 transactional repository for `loyalty-api`.
/// Enforces:
/// - `SET LOCAL ROLE loyalty_app_role` (subject to `FORCE ROW LEVEL SECURITY`)
/// - `SELECT set_config('app.tenant_id', $1, true)` per transaction (Fail-Closed when unset)
/// - `SELECT ... FROM loyalty.wallet ... FOR UPDATE` row-level locking via `loyalty.exec_single_command_pg`
/// - `IDEMPOTENCY_CONFLICT` detection on same `Idempotency-Key` with mutated payload
#[derive(Clone)]
pub struct PostgresLedgerRepository {
    pool: Pool,
}

impl PostgresLedgerRepository {
    pub fn new(dsn: &str) -> anyhow::Result<Self> {
        let config = dsn.parse::<tokio_postgres::Config>()?;
        let tls = MakeTlsConnector::new(native_tls::TlsConnector::new()?);
        let pool = Pool::builder(Manager::new(config, tls))
            .runtime(Runtime::Tokio1)
            .max_size(32)
            .wait_timeout(Some(std::time::Duration::from_secs(5)))
            .build()?;
        Ok(Self { pool })
    }

    async fn connect(&self) -> Result<deadpool_postgres::Object, ApiError> {
        self.pool
            .get()
            .await
            .map_err(|error| database_error("Get DB connection", error))
    }

    pub async fn check_ready(&self) -> Result<(), ApiError> {
        let mut client = self.connect().await?;
        let tx = client
            .transaction()
            .await
            .map_err(|error| database_error("Begin DB readiness check", error))?;
        enter_tenant(&tx, "__readiness__").await?;
        let row = tx
            .query_one(
                "SELECT current_setting('server_version_num')::integer >= 170000
                   AND COALESCE(has_function_privilege(to_regprocedure('loyalty.post_wallet_command(text,text,jsonb)'), 'EXECUTE'), false)
                   AND COALESCE(has_table_privilege(to_regclass('loyalty.transaction_record'), 'SELECT'), false)
                   AND NOT (SELECT rolsuper OR rolbypassrls FROM pg_roles WHERE rolname = current_user)",
                &[],
            )
            .await
            .map_err(|error| database_error("Check ledger schema", error))?;
        tx.rollback()
            .await
            .map_err(|error| database_error("End DB readiness check", error))?;
        if !row.get::<_, bool>(0) {
            return Err(database_error(
                "Check ledger schema",
                "PostgreSQL 17+ and migration 006 are required",
            ));
        }
        Ok(())
    }

    #[cfg(test)]
    /// Resets a specific `(tenant_id, wallet_id)` slice in PostgreSQL for deterministic test/trace runs.
    pub async fn reset_wallet(&self, tenant_id: &str, wallet_id: &str) -> Result<(), ApiError> {
        let tid = tenant_id.trim();
        if tid.is_empty() {
            return Err(ApiError::MissingTenantContext);
        }
        let mut client = self.connect().await?;
        let tx = client
            .transaction()
            .await
            .map_err(|e| ApiError::BadRequest(format!("begin tx failed: {e}")))?;

        tx.batch_execute("SET LOCAL ROLE loyalty_app_role;")
            .await
            .map_err(|e| ApiError::BadRequest(format!("set role failed: {e}")))?;
        tx.query_one("SELECT set_config('app.tenant_id', $1, true)", &[&tid])
            .await
            .map_err(|e| ApiError::BadRequest(format!("set_config failed: {e}")))?;

        tx.batch_execute("RESET ROLE")
            .await
            .map_err(|error| database_error("Use test administrator for cleanup", error))?;
        for table in ["outbox", "ledger_tx", "review_case"] {
            tx.execute(
                &format!("DELETE FROM loyalty.{table} WHERE tenant_id = $1 AND wallet_id = $2"),
                &[&tid, &wallet_id],
            )
            .await
            .map_err(|error| database_error("Reset ledger test wallet", error))?;
        }
        tx.execute(
            "DELETE FROM loyalty.lot_entry WHERE tenant_id = $1 AND wallet_id = $2",
            &[&tid, &wallet_id],
        )
        .await
        .map_err(|e| ApiError::BadRequest(format!("delete lot_entry failed: {e}")))?;
        tx.execute(
            "DELETE FROM loyalty.command_result WHERE tenant_id = $1 AND wallet_id = $2",
            &[&tid, &wallet_id],
        )
        .await
        .map_err(|e| ApiError::BadRequest(format!("delete command_result failed: {e}")))?;
        tx.execute(
            "DELETE FROM loyalty.idempotency_index WHERE tenant_id = $1 AND wallet_id = $2",
            &[&tid, &wallet_id],
        )
        .await
        .map_err(|e| ApiError::BadRequest(format!("delete idempotency_index failed: {e}")))?;
        tx.execute(
            "DELETE FROM loyalty.tx_lookup WHERE tenant_id = $1 AND wallet_id = $2",
            &[&tid, &wallet_id],
        )
        .await
        .map_err(|e| ApiError::BadRequest(format!("delete tx_lookup failed: {e}")))?;
        tx.execute(
            "DELETE FROM loyalty.point_lot WHERE tenant_id = $1 AND wallet_id = $2",
            &[&tid, &wallet_id],
        )
        .await
        .map_err(|e| ApiError::BadRequest(format!("delete point_lot failed: {e}")))?;
        tx.execute(
            "DELETE FROM loyalty.wallet WHERE tenant_id = $1 AND wallet_id = $2",
            &[&tid, &wallet_id],
        )
        .await
        .map_err(|e| ApiError::BadRequest(format!("delete wallet failed: {e}")))?;

        tx.commit()
            .await
            .map_err(|e| ApiError::BadRequest(format!("commit reset_wallet failed: {e}")))?;
        Ok(())
    }

    /// Executes a single `TraceCommand` transactionally against PostgreSQL 17 under `loyalty_app_role`
    /// with `SET LOCAL app.tenant_id` and per-wallet `SELECT ... FOR UPDATE`.
    pub(crate) async fn execute_command(
        &self,
        tenant_id: &str,
        wallet_id: &str,
        cmd: &TraceCommand,
        audit: Option<AdjustmentAudit<'_>>,
    ) -> Result<PostedCommand, ApiError> {
        let mut client = self.connect().await?;
        let tx = client
            .transaction()
            .await
            .map_err(|error| database_error("Begin write", error))?;
        enter_tenant(&tx, tenant_id).await?;
        #[derive(Serialize)]
        struct Command<'a> {
            #[serde(flatten)]
            command: &'a TraceCommand,
            #[serde(flatten)]
            audit: Option<AdjustmentAudit<'a>>,
        }
        let cmd_json = serde_json::to_string(&Command {
            command: cmd,
            audit,
        })
        .map_err(|error| database_error("Serialize command", error))?;
        let stmt = tx
            .prepare_cached("SELECT loyalty.post_wallet_command($1, $2, $3::text::jsonb)::text")
            .await
            .map_err(|error| database_error("Prepare ledger write", error))?;
        let row = tx
            .query_one(&stmt, &[&tenant_id, &wallet_id, &cmd_json])
            .await
            .map_err(
                |error| match error.code().map(tokio_postgres::error::SqlState::code) {
                    Some("42501") => ApiError::MissingTenantContext,
                    Some("L0001") => ApiError::LedgerConflict("IDEMPOTENCY_CONFLICT"),
                    Some("L0002") => ApiError::LedgerConflict("IDEMPOTENCY_RECEIPT_EXPIRED"),
                    Some("L0003") => ApiError::LedgerConflict("DUPLICATE_TRANSACTION_ID"),
                    Some("L0004") => ApiError::LedgerConflict("CAMPAIGN_NOT_ACTIVE"),
                    Some("L0005") => ApiError::LedgerConflict("CAMPAIGN_BUDGET_EXHAUSTED"),
                    Some("L0006") => ApiError::LedgerConflict("DUPLICATE_LOT_ID"),
                    Some("L0007") => ApiError::LedgerConflict("LOT_NOT_FOUND"),
                    Some("22003") => ApiError::LedgerConflict("POINTS_OUT_OF_RANGE"),
                    Some("22023")
                        if error.as_db_error().map(|err| err.message())
                            == Some("POSTING_IDENTIFIERS_REQUIRED") =>
                    {
                        ApiError::BadRequest(
                            "A nonempty transaction ID and idempotency key are required".into(),
                        )
                    }
                    _ => database_error("Execute ledger write", error),
                },
            )?;
        let output = decode(row.get(0))?;
        tx.commit().await.map_err(|error| {
            eprintln!("Commit ledger write: {error}");
            ApiError::DatabaseOutcomeUnknown
        })?;
        Ok(output)
    }

    pub(crate) async fn wallet(
        &self,
        tenant_id: &str,
        wallet_id: &str,
    ) -> Result<StoredWallet, ApiError> {
        let mut client = self.connect().await?;
        let tx = client
            .build_transaction()
            .isolation_level(IsolationLevel::RepeatableRead)
            .read_only(true)
            .start()
            .await
            .map_err(|error| database_error("Begin wallet snapshot", error))?;
        enter_tenant(&tx, tenant_id).await?;
        let statement = tx
            .prepare_cached(
                "SELECT to_jsonb(w)::text,
                        (SELECT COALESCE(jsonb_agg(jsonb_build_object('lot_id', lot_id,
                                    'earned_at', earned_epoch, 'expires_at', expires_epoch,
                                    'initial_points', initial_points, 'remaining_points', remaining_points,
                                    'expired_points', expired_points) ORDER BY lot_id), '[]')::text
                           FROM loyalty.point_lot WHERE tenant_id = $1 AND wallet_id = $2),
                        (SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY t.wallet_seq), '[]')::text
                           FROM (SELECT * FROM loyalty.transaction_record
                                  WHERE tenant_id = $1 AND wallet_id = $2
                                  ORDER BY wallet_seq DESC LIMIT 50) t)
                   FROM loyalty.wallet w WHERE w.tenant_id = $1 AND w.wallet_id = $2",
            )
            .await
            .map_err(|error| database_error("Prepare wallet snapshot", error))?;
        let row = tx
            .query_opt(&statement, &[&tenant_id, &wallet_id])
            .await
            .map_err(|error| database_error("Read wallet snapshot", error))?
            .ok_or_else(|| ApiError::NotFound(format!("wallet {wallet_id}")))?;
        let out = StoredWallet {
            summary: decode(row.get(0))?,
            lots: decode(row.get(1))?,
            transactions: decode(row.get(2))?,
        };
        tx.commit()
            .await
            .map_err(|error| database_error("End wallet snapshot", error))?;
        Ok(out)
    }

    #[cfg(test)]
    pub(crate) async fn audit_counts(&self, tenant: &str, wallet: &str) -> (i64, i64, i64) {
        let mut client = self.connect().await.unwrap();
        let tx = client.transaction().await.unwrap();
        enter_tenant(&tx, tenant).await.unwrap();
        let row = tx.query_one(
            "SELECT (SELECT count(*) FROM loyalty.ledger_tx WHERE tenant_id = $1 AND wallet_id = $2),
                    (SELECT count(*) FROM loyalty.outbox WHERE tenant_id = $1 AND wallet_id = $2),
                    (SELECT count(*) FROM loyalty.lot_entry WHERE tenant_id = $1 AND wallet_id = $2)",
            &[&tenant, &wallet],
        ).await.unwrap();
        (row.get(0), row.get(1), row.get(2))
    }

    pub(crate) async fn transaction(
        &self,
        tenant_id: &str,
        tx_id: &str,
    ) -> Result<TransactionRecord, ApiError> {
        let mut client = self.connect().await?;
        let tx = client
            .transaction()
            .await
            .map_err(|error| database_error("Begin transaction lookup", error))?;
        enter_tenant(&tx, tenant_id).await?;
        let row = tx.query_opt(
            "SELECT to_jsonb(t)::text FROM loyalty.transaction_record t WHERE tenant_id = $1 AND tx_id = $2",
            &[&tenant_id, &tx_id],
        ).await.map_err(|error| database_error("Read transaction", error))?
            .ok_or_else(|| ApiError::NotFound(format!("transaction {tx_id}")))?;
        let out = decode(row.get(0))?;
        tx.commit()
            .await
            .map_err(|error| database_error("End transaction lookup", error))?;
        Ok(out)
    }

    pub(crate) async fn reviews(&self, tenant_id: &str) -> Result<Vec<ReviewCase>, ApiError> {
        let mut client = self.connect().await?;
        let tx = client
            .transaction()
            .await
            .map_err(|error| database_error("Begin review list", error))?;
        enter_tenant(&tx, tenant_id).await?;
        let row = tx
            .query_one(
                "SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY created_at, case_id), '[]')::text
               FROM loyalty.review_case r WHERE tenant_id = $1",
                &[&tenant_id],
            )
            .await
            .map_err(|error| database_error("Read review cases", error))?;
        let out = decode(row.get(0))?;
        tx.commit()
            .await
            .map_err(|error| database_error("End review list", error))?;
        Ok(out)
    }

    pub(crate) async fn resolve_review(
        &self,
        tenant_id: &str,
        case_id: &str,
        resolution: &str,
        actor: &str,
        note: &str,
    ) -> Result<ReviewCase, ApiError> {
        let mut client = self.connect().await?;
        let tx = client
            .transaction()
            .await
            .map_err(|error| database_error("Begin review resolution", error))?;
        enter_tenant(&tx, tenant_id).await?;
        let row = tx.query_opt(
            "SELECT w.wallet_id FROM loyalty.wallet w JOIN loyalty.review_case r USING (tenant_id, wallet_id)
              WHERE r.tenant_id = $1 AND r.case_id = $2 FOR UPDATE OF w",
            &[&tenant_id, &case_id],
        ).await.map_err(|error| database_error("Lock review wallet", error))?
            .ok_or_else(|| ApiError::NotFound(format!("review case {case_id}")))?;
        let wallet_id: &str = row.get(0);
        let row = tx.query_opt(
            "UPDATE loyalty.review_case AS r SET status = $3, resolved_by = $4, resolution_note = $5, resolved_at = now()
              WHERE tenant_id = $1 AND case_id = $2 AND status = 'OPEN' RETURNING to_jsonb(r)::text",
            &[&tenant_id, &case_id, &resolution, &actor, &note],
        ).await.map_err(|error| database_error("Resolve review case", error))?
            .ok_or_else(|| ApiError::Conflict(format!("review case {case_id} is already resolved")))?;
        let out: ReviewCase = decode(row.get(0))?;
        if matches!(resolution, "WAIVED" | "RECOVERED") {
            tx.execute("UPDATE loyalty.wallet SET review_debt_total = review_debt_total - $3 WHERE tenant_id = $1 AND wallet_id = $2",
                &[&tenant_id, &wallet_id, &out.shortfall_points])
                .await.map_err(|error| database_error("Resolve wallet debt", error))?;
        }
        tx.commit()
            .await
            .map_err(|error| database_error("Commit review resolution", error))?;
        Ok(out)
    }

    /// Evaluates a full `TraceInput` directly in PostgreSQL via `loyalty.eval_trace_pg`.
    pub async fn evaluate_trace_pg(&self, input: &TraceInput) -> Result<TraceOutput, ApiError> {
        let mut client = self.connect().await?;
        let tx = client
            .transaction()
            .await
            .map_err(|e| ApiError::BadRequest(format!("begin tx failed: {e}")))?;

        tx.batch_execute("SET LOCAL ROLE loyalty_app_role;")
            .await
            .map_err(|e| ApiError::BadRequest(format!("SET LOCAL ROLE failed: {e}")))?;

        let input_json = serde_json::to_string(input)
            .map_err(|e| ApiError::BadRequest(format!("serialize TraceInput failed: {e}")))?;

        let row = tx
            .query_one(
                "SELECT loyalty.eval_trace_pg($1::text::jsonb)::text",
                &[&input_json],
            )
            .await
            .map_err(|e| ApiError::BadRequest(format!("eval_trace_pg failed: {e}")))?;

        let out_str: String = row.get(0);
        tx.commit()
            .await
            .map_err(|e| ApiError::BadRequest(format!("commit eval_trace_pg failed: {e}")))?;

        let output: TraceOutput = serde_json::from_str(&out_str)
            .map_err(|e| ApiError::BadRequest(format!("parse TraceOutput failed: {e}")))?;
        Ok(output)
    }

    /// Executes a live PostgreSQL RLS verification probe under `loyalty_app_role`:
    /// 1. When `app.tenant_id` is unset (`""`), `SELECT` returns 0 rows and `INSERT` is rejected by RLS.
    /// 2. When `app.tenant_id = tenant_b`, `SELECT` for `tenant_a` returns 0 rows and `INSERT` into `tenant_a` is rejected by RLS (`WITH CHECK`).
    pub async fn verify_rls_isolation_live(
        &self,
        tenant_a: &str,
        tenant_b: &str,
    ) -> Result<RlsLiveVerificationReport, ApiError> {
        let mut client = self.connect().await?;
        let ver_row = client
            .query_one("SELECT version()", &[])
            .await
            .map_err(|e| ApiError::BadRequest(format!("SELECT version() failed: {e}")))?;
        let pg_version: String = ver_row.get(0);

        // Seed a probe wallet in tenant_a
        {
            let tx = client.transaction().await.unwrap();
            tx.batch_execute("SET LOCAL ROLE loyalty_app_role;")
                .await
                .unwrap();
            tx.query_one("SELECT set_config('app.tenant_id', $1, true)", &[&tenant_a])
                .await
                .unwrap();
            tx.execute(
                "INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id, tier_code, available_balance, pending_balance, review_debt_total, wallet_seq, outbox_watermark_seq)
                 VALUES ($1, 'w-rls-probe-a', 'prog-std', 'mem-probe-a', 'GOLD', 500, 0, 0, 1, 0)
                 ON CONFLICT (tenant_id, wallet_id) DO NOTHING",
                &[&tenant_a],
            )
            .await
            .unwrap();
            tx.commit().await.unwrap();
        }

        // Probe 1a: Fail-closed SELECT when app.tenant_id is unset ("")
        let rls_fail_closed_select_zero = {
            let tx = client.transaction().await.unwrap();
            tx.batch_execute("SET LOCAL ROLE loyalty_app_role;")
                .await
                .unwrap();
            tx.query_one("SELECT set_config('app.tenant_id', '', true)", &[])
                .await
                .unwrap();
            let row = tx
                .query_one("SELECT COUNT(*)::BIGINT FROM loyalty.wallet", &[])
                .await
                .unwrap();
            let count: i64 = row.get(0);
            let _ = tx.rollback().await;
            count == 0
        };

        // Probe 1b: Fail-closed INSERT when app.tenant_id is unset ("")
        let rls_fail_closed_insert_rejected = {
            let tx = client.transaction().await.unwrap();
            tx.batch_execute("SET LOCAL ROLE loyalty_app_role;")
                .await
                .unwrap();
            tx.query_one("SELECT set_config('app.tenant_id', '', true)", &[])
                .await
                .unwrap();
            let ins_res = tx
                .execute(
                    "INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id)
                     VALUES ($1, 'w-rls-unauth', 'prog-std', 'mem-unauth')",
                    &[&tenant_a],
                )
                .await;
            let _ = tx.rollback().await;
            ins_res.is_err()
        };

        // Probe 2a: Cross-tenant SELECT from tenant_b targeting tenant_a
        let cross_tenant_select_zero = {
            let tx = client.transaction().await.unwrap();
            tx.batch_execute("SET LOCAL ROLE loyalty_app_role;")
                .await
                .unwrap();
            tx.query_one("SELECT set_config('app.tenant_id', $1, true)", &[&tenant_b])
                .await
                .unwrap();
            let row = tx
                .query_one(
                    "SELECT COUNT(*)::BIGINT FROM loyalty.wallet WHERE tenant_id = $1",
                    &[&tenant_a],
                )
                .await
                .unwrap();
            let count: i64 = row.get(0);
            let _ = tx.rollback().await;
            count == 0
        };

        // Probe 2b: Cross-tenant INSERT from tenant_b session targeting tenant_a row
        let cross_tenant_insert_rejected = {
            let tx = client.transaction().await.unwrap();
            tx.batch_execute("SET LOCAL ROLE loyalty_app_role;")
                .await
                .unwrap();
            tx.query_one("SELECT set_config('app.tenant_id', $1, true)", &[&tenant_b])
                .await
                .unwrap();
            let ins_res = tx
                .execute(
                    "INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id)
                     VALUES ($1, 'w-rls-cross-write', 'prog-std', 'mem-cross')",
                    &[&tenant_a],
                )
                .await;
            let _ = tx.rollback().await;
            ins_res.is_err()
        };

        // Clean up probe row in tenant_a
        {
            let tx = client.transaction().await.unwrap();
            tx.batch_execute("SET LOCAL ROLE loyalty_app_role;")
                .await
                .unwrap();
            tx.query_one("SELECT set_config('app.tenant_id', $1, true)", &[&tenant_a])
                .await
                .unwrap();
            let _ = tx
                .execute(
                    "DELETE FROM loyalty.wallet WHERE tenant_id = $1 AND wallet_id = 'w-rls-probe-a'",
                    &[&tenant_a],
                )
                .await;
            tx.commit().await.unwrap();
        }

        Ok(RlsLiveVerificationReport {
            pg_version,
            rls_fail_closed_select_zero,
            rls_fail_closed_insert_rejected,
            cross_tenant_select_zero,
            cross_tenant_insert_rejected,
        })
    }
}
