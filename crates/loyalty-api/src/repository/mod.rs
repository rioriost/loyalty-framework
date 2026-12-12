use crate::ApiError;
use loyalty_core::{StepOutput, TraceCommand, TraceInput, TraceOutput};
use serde::{Deserialize, Serialize};
use tokio_postgres::NoTls;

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
#[derive(Debug, Clone)]
pub struct PostgresLedgerRepository {
    dsn: String,
}

impl PostgresLedgerRepository {
    pub fn new(dsn: impl Into<String>) -> Self {
        Self { dsn: dsn.into() }
    }

    pub fn dsn(&self) -> &str {
        &self.dsn
    }

    async fn connect(&self) -> Result<tokio_postgres::Client, ApiError> {
        let (client, connection) = tokio_postgres::connect(&self.dsn, NoTls)
            .await
            .map_err(|e| ApiError::BadRequest(format!("PostgreSQL connection error: {e}")))?;
        tokio::spawn(async move {
            let _ = connection.await;
        });
        Ok(client)
    }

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
    pub async fn execute_command(
        &self,
        tenant_id: &str,
        wallet_id: &str,
        cmd: &TraceCommand,
    ) -> Result<StepOutput, ApiError> {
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
            .map_err(|e| ApiError::BadRequest(format!("SET LOCAL ROLE failed: {e}")))?;
        tx.query_one("SELECT set_config('app.tenant_id', $1, true)", &[&tid])
            .await
            .map_err(|e| ApiError::BadRequest(format!("set_config app.tenant_id failed: {e}")))?;

        let cmd_json = serde_json::to_string(cmd)
            .map_err(|e| ApiError::BadRequest(format!("serialize command failed: {e}")))?;

        let row = tx
            .query_one(
                "SELECT loyalty.exec_single_command_pg($1, $2, $3::text::jsonb)::text",
                &[&tid, &wallet_id, &cmd_json],
            )
            .await
            .map_err(|e| {
                let msg = e.to_string();
                if msg.contains("RLS_FAIL_CLOSED") || msg.contains("row-level security") {
                    ApiError::MissingTenantContext
                } else {
                    ApiError::BadRequest(format!("exec_single_command_pg failed: {e}"))
                }
            })?;

        let out_str: String = row.get(0);
        tx.commit()
            .await
            .map_err(|e| ApiError::BadRequest(format!("commit tx failed: {e}")))?;

        let step_out: StepOutput = serde_json::from_str(&out_str)
            .map_err(|e| ApiError::BadRequest(format!("parse StepOutput JSON failed: {e}")))?;
        Ok(step_out)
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
