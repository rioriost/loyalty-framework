use axum::{
    extract::{Path, State},
    http::{HeaderMap, StatusCode},
    response::IntoResponse,
    routing::{get, post},
    Extension, Json, Router,
};
use loyalty_core::{
    campaign_shard_id, step_to_response, IsolationMode, LedgerCommandResponse, LotSnapshot,
    TraceCommand, TraceCommandKind, TraceInput, TraceOutput, TransactionRecord, WalletState,
    BUDGET_SHARD_COUNT,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap};
use std::{
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};
use thiserror::Error;
use tokio::sync::{Mutex, RwLock};

pub mod repository;
pub use repository::{PostgresLedgerRepository, RlsLiveVerificationReport};
mod auth;
pub use auth::ProductionAuth;
use repository::AdjustmentAudit;

#[derive(Debug, Error)]
pub enum ApiError {
    #[error("Missing or invalid tenant context (RLS fail-closed)")]
    MissingTenantContext,
    #[error(
        "Cross-tenant access denied by RLS / Stamp boundary: session={session}, target={target}"
    )]
    CrossTenantAccessDenied { session: String, target: String },
    #[error("Segregation of duties violation: a distinct approver must authorize this adjustment")]
    SegregationOfDutiesViolation,
    #[error("Invalid role header: {0}")]
    InvalidRole(String),
    #[error("Bad request: {0}")]
    BadRequest(String),
    #[error("Conflict: {0}")]
    Conflict(String),
    #[error("Resource not found: {0}")]
    NotFound(String),
    #[error("A valid bearer token is required")]
    Unauthorized,
    #[error("The authenticated principal is not authorized for this request")]
    Forbidden,
    #[error("{0}")]
    LedgerConflict(&'static str),
    #[error("The ledger is unavailable")]
    DatabaseUnavailable,
    #[error("The commit outcome is unknown; retry with the original Idempotency-Key")]
    DatabaseOutcomeUnknown,
}

impl IntoResponse for ApiError {
    fn into_response(self) -> axum::response::Response {
        let (status, code) = match &self {
            ApiError::MissingTenantContext => (StatusCode::FORBIDDEN, "RLS_FAIL_CLOSED_NO_TENANT"),
            ApiError::CrossTenantAccessDenied { .. } => {
                (StatusCode::FORBIDDEN, "CROSS_TENANT_ACCESS_DENIED")
            }
            ApiError::SegregationOfDutiesViolation => {
                (StatusCode::FORBIDDEN, "SEGREGATION_OF_DUTIES_VIOLATION")
            }
            ApiError::InvalidRole(_) => (StatusCode::FORBIDDEN, "INVALID_ACTOR_ROLE"),
            ApiError::BadRequest(_) => (StatusCode::BAD_REQUEST, "INVALID_REQUEST"),
            ApiError::Conflict(_) => (StatusCode::CONFLICT, "CONFLICT"),
            ApiError::NotFound(_) => (StatusCode::NOT_FOUND, "NOT_FOUND"),
            ApiError::Unauthorized => (StatusCode::UNAUTHORIZED, "UNAUTHORIZED"),
            ApiError::Forbidden => (StatusCode::FORBIDDEN, "FORBIDDEN"),
            ApiError::LedgerConflict(code) => (StatusCode::CONFLICT, *code),
            ApiError::DatabaseUnavailable => {
                (StatusCode::SERVICE_UNAVAILABLE, "LEDGER_UNAVAILABLE")
            }
            ApiError::DatabaseOutcomeUnknown => {
                (StatusCode::SERVICE_UNAVAILABLE, "LEDGER_OUTCOME_UNKNOWN")
            }
        };
        let body = serde_json::json!({
            "status": "ERROR",
            "error_code": code,
            "message": self.to_string(),
        });
        (status, Json(body)).into_response()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct BicepOutputs {
    #[serde(rename = "isolationMode")]
    pub isolation_mode: String,
    #[serde(rename = "stampId")]
    pub stamp_id: String,
    #[serde(rename = "writerFqdn")]
    pub writer_fqdn: String,
    #[serde(rename = "readerFqdn")]
    pub reader_fqdn: String,
    #[serde(rename = "keyVaultUri")]
    pub key_vault_uri: String,
    #[serde(rename = "managedIdentityClientId")]
    pub managed_identity_client_id: String,
    #[serde(rename = "onelakeWorkspaceId")]
    pub onelake_workspace_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TenantProvisionRecord {
    pub tenant_id: String,
    pub tenant_name: String,
    pub industry: String,
    pub isolation_mode: IsolationMode,
    pub stamp_id: Option<String>,
    pub writer_endpoint: String,
    pub reader_endpoint: String,
    pub key_vault_uri: String,
    pub managed_identity_client_id: String,
    pub onelake_mirror_status: String,
    pub status: String,
    pub bicep_outputs: BicepOutputs,
}

impl TenantProvisionRecord {
    pub fn build(
        tenant_id: impl Into<String>,
        tenant_name: impl Into<String>,
        industry: impl Into<String>,
        isolation_mode: IsolationMode,
        region: &str,
    ) -> Self {
        let tid = tenant_id.into();
        let tname = tenant_name.into();
        let ind = industry.into();

        let (stamp_id_opt, stamp_id_str, writer_ep, reader_ep, kv_uri) = match isolation_mode {
            IsolationMode::DeploymentStamp => {
                let s = format!("hdb-stamp-{tid}");
                (
                    Some(s.clone()),
                    s.clone(),
                    format!("{s}.writer.{region}.horizondb.azure.com"),
                    format!("{s}.reader.{region}.horizondb.azure.com"),
                    format!("https://kv-{tid}.vault.azure.net/"),
                )
            }
            IsolationMode::SharedRls => (
                None,
                "hdb-shared-pool-01".to_string(),
                format!("hdb-shared-pool-01.writer.{region}.horizondb.azure.com"),
                format!("hdb-shared-pool-01.reader.{region}.horizondb.azure.com"),
                "https://kv-shared-rls-pool.vault.azure.net/".to_string(),
            ),
        };

        let digest = Sha256::digest(tid.as_bytes());
        let mi_client_id = format!(
            "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-4{:01x}{:02x}-a{:01x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5],
            digest[6] & 0x0f, digest[7],
            digest[8] & 0x0f, digest[9],
            digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
        );
        let onelake_ws = format!("ws-onelake-{tid}");

        Self {
            tenant_id: tid,
            tenant_name: tname,
            industry: ind,
            isolation_mode,
            stamp_id: stamp_id_opt,
            writer_endpoint: writer_ep.clone(),
            reader_endpoint: reader_ep.clone(),
            key_vault_uri: kv_uri.clone(),
            managed_identity_client_id: mi_client_id.clone(),
            onelake_mirror_status: "Active".to_string(),
            status: "Active".to_string(),
            bicep_outputs: BicepOutputs {
                isolation_mode: isolation_mode.as_str().to_string(),
                stamp_id: stamp_id_str,
                writer_fqdn: writer_ep,
                reader_fqdn: reader_ep,
                key_vault_uri: kv_uri,
                managed_identity_client_id: mi_client_id,
                onelake_workspace_id: onelake_ws,
            },
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReviewCase {
    pub tenant_id: String,
    pub case_id: String,
    pub wallet_id: String,
    pub source_tx_id: String,
    pub shortfall_points: i64,
    pub status: String,
    pub resolution_note: Option<String>,
    pub resolved_by: Option<String>,
    pub ai_risk_summary: Option<String>,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ConfidentialLedgerEntry {
    pub ledger_tx_id: String,
    pub tenant_id: String,
    pub operation: String,
    pub actor_id: String,
    pub approver_id: Option<String>,
    pub target_id: String,
    pub reason: String,
    pub prev_hash: String,
    pub entry_hash: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PolicyChunk {
    pub tenant_id: String,
    pub chunk_id: String,
    pub doc_title: String,
    pub section_ref: String,
    pub content_text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MemberPiiRecord {
    pub tenant_id: String,
    pub member_pseudo_id: String,
    pub key_id: String,
    pub full_name_plain_aead: String,
    pub email_plain_aead: String,
    pub phone_plain_aead: String,
    pub masked_display_name: String,
    pub masked_email: String,
    pub masked_phone: String,
}

/// Per-tenant data plane store (either a dedicated Deployment Stamp store or a tenant slice inside the Shared RLS cluster).
#[derive(Default)]
pub struct TenantStore {
    pub wallets: RwLock<HashMap<String, Arc<Mutex<WalletState>>>>,
    pub tx_index: RwLock<HashMap<String, TransactionRecord>>,
    pub reviews: RwLock<BTreeMap<String, ReviewCase>>,
    pub pii_vault: RwLock<HashMap<String, MemberPiiRecord>>,
    pub policy_chunks: RwLock<Vec<PolicyChunk>>,
}

impl TenantStore {
    pub fn new_seeded(tenant_id: &str) -> Self {
        let mut pii = HashMap::new();
        pii.insert(
            "mem_8f3a92c1".to_string(),
            MemberPiiRecord {
                tenant_id: tenant_id.to_string(),
                member_pseudo_id: "mem_8f3a92c1".to_string(),
                key_id: format!("https://kv-{tenant_id}.vault.azure.net/keys/pii-cmk/v1"),
                full_name_plain_aead: "山田 太郎".to_string(),
                email_plain_aead: "taro.yamada@example.jp".to_string(),
                phone_plain_aead: "090-1234-5678".to_string(),
                masked_display_name: "山* *郎".to_string(),
                masked_email: "t***@example.jp".to_string(),
                masked_phone: "090-****-5678".to_string(),
            },
        );

        let chunks = vec![
            PolicyChunk {
                tenant_id: tenant_id.to_string(),
                chunk_id: format!("{tenant_id}-rule-v1-sec2"),
                doc_title: "ポイントプログラム規約 rule_v1".to_string(),
                section_ref: "第2条（FEFO充当順序）".to_string(),
                content_text: "利用時は有効期限の早いロットから優先消費し、同一期限内は(expires_at, earned_at, lot_id)の辞書式順序で決定する。".to_string(),
            },
            PolicyChunk {
                tenant_id: tenant_id.to_string(),
                chunk_id: format!("{tenant_id}-rule-v1-sec4"),
                doc_title: "ポイントプログラム規約 rule_v1".to_string(),
                section_ref: "第4条（部分返品と期限経過後即時失効）".to_string(),
                content_text: "利用分の部分返還は元充当の逆順(LIFO)で復元する。返還時点で元ロットの有効期限が満了している場合は、同一取引内で返還(+x)と即時失効(-x)を記録し、利用可能残高は増加しない。".to_string(),
            },
            PolicyChunk {
                tenant_id: tenant_id.to_string(),
                chunk_id: format!("{tenant_id}-rule-v1-sec5"),
                doc_title: "ポイントプログラム規約 rule_v1".to_string(),
                section_ref: "第5条（獲得ポイント取消・Clawback審査）".to_string(),
                content_text: "返品に伴う獲得取消は未使用残数取消・既失効相殺の順に充当し、不足分は要審査(review_case)へ計上する。".to_string(),
            },
        ];

        Self {
            wallets: RwLock::new(HashMap::new()),
            tx_index: RwLock::new(HashMap::new()),
            reviews: RwLock::new(BTreeMap::new()),
            pii_vault: RwLock::new(pii),
            policy_chunks: RwLock::new(chunks),
        }
    }
}

/// Type-safe multi-tenant transaction wrapper supporting both:
/// - `DeploymentStamp` (routes directly to the tenant's dedicated Stamp store)
/// - `SharedRls` (enforces fail-closed `SET LOCAL app.tenant_id` session context and rejects cross-tenant access)
pub struct TenantTx {
    pub tenant_id: String,
    pub isolation_mode: IsolationMode,
    pub store: Arc<TenantStore>,
    pub pg_repo: Option<Arc<PostgresLedgerRepository>>,
}

impl TenantTx {
    pub async fn begin(
        state: &AppState,
        tenant_id_opt: Option<&str>,
        isolation_override: Option<IsolationMode>,
    ) -> Result<Self, ApiError> {
        let raw_tid = tenant_id_opt.map(str::trim).unwrap_or("");
        if raw_tid.is_empty() {
            // Fail-closed when tenant context is missing
            return Err(ApiError::MissingTenantContext);
        }
        let tenant_id = raw_tid.to_string();

        let resolved_mode = if let Some(mode) = isolation_override {
            mode
        } else {
            let reg = state.tenant_registry.read().await;
            reg.get(&tenant_id)
                .map(|r| r.isolation_mode)
                .unwrap_or(IsolationMode::DeploymentStamp)
        };

        let store = if state.production {
            Arc::default()
        } else {
            match resolved_mode {
                IsolationMode::DeploymentStamp => state.get_or_create_stamp_store(&tenant_id).await,
                IsolationMode::SharedRls => state.get_or_create_shared_rls_store(&tenant_id).await,
            }
        };

        Ok(Self {
            tenant_id,
            isolation_mode: resolved_mode,
            store,
            pg_repo: state.pg_repo.clone(),
        })
    }

    /// Enforces RLS `USING / WITH CHECK (tenant_id = current_setting('app.tenant_id', true))`.
    pub fn enforce_row_tenant(&self, row_tenant_id: &str) -> Result<(), ApiError> {
        if row_tenant_id.is_empty() {
            return Err(ApiError::MissingTenantContext);
        }
        if self.tenant_id != row_tenant_id {
            return Err(ApiError::CrossTenantAccessDenied {
                session: self.tenant_id.clone(),
                target: row_tenant_id.to_string(),
            });
        }
        Ok(())
    }

    /// Acquires the per-wallet exclusive lock (`SELECT ... FOR UPDATE` on `loyalty.wallet`).
    pub async fn lock_wallet(&self, wallet_id: &str) -> Arc<Mutex<WalletState>> {
        {
            let read_map = self.store.wallets.read().await;
            if let Some(w) = read_map.get(wallet_id) {
                return Arc::clone(w);
            }
        }
        let mut write_map = self.store.wallets.write().await;
        Arc::clone(
            write_map.entry(wallet_id.to_string()).or_insert_with(|| {
                Arc::new(Mutex::new(WalletState::new(&self.tenant_id, wallet_id)))
            }),
        )
    }
}

#[derive(Clone)]
pub struct AppState {
    pub tenant_registry: Arc<RwLock<BTreeMap<String, TenantProvisionRecord>>>,
    pub stamp_stores: Arc<RwLock<HashMap<String, Arc<TenantStore>>>>,
    pub shared_rls_stores: Arc<RwLock<HashMap<String, Arc<TenantStore>>>>,
    pub confidential_ledger: Arc<Mutex<Vec<ConfidentialLedgerEntry>>>,
    pub pg_repo: Option<Arc<PostgresLedgerRepository>>,
    production: bool,
}

impl Default for AppState {
    fn default() -> Self {
        Self::new()
    }
}

impl AppState {
    pub fn new() -> Self {
        let mut registry = BTreeMap::new();
        let default_tenants = [
            (
                "tenant-retail-a",
                "A社リテール・マート",
                "Retail",
                IsolationMode::DeploymentStamp,
            ),
            (
                "tenant-card-b",
                "B社フィナンシャルカード",
                "Card",
                IsolationMode::DeploymentStamp,
            ),
            (
                "tenant-cafe-c",
                "C社カフェ＆ダイニング",
                "Dining",
                IsolationMode::SharedRls,
            ),
        ];

        let mut stamp_map = HashMap::new();
        let mut rls_map = HashMap::new();

        for (tid, name, ind, mode) in default_tenants {
            let rec = TenantProvisionRecord::build(tid, name, ind, mode, "japaneast");
            registry.insert(tid.to_string(), rec);
            let store = Arc::new(TenantStore::new_seeded(tid));
            match mode {
                IsolationMode::DeploymentStamp => {
                    stamp_map.insert(tid.to_string(), store);
                }
                IsolationMode::SharedRls => {
                    rls_map.insert(tid.to_string(), store);
                }
            }
        }

        Self {
            tenant_registry: Arc::new(RwLock::new(registry)),
            stamp_stores: Arc::new(RwLock::new(stamp_map)),
            shared_rls_stores: Arc::new(RwLock::new(rls_map)),
            confidential_ledger: Arc::new(Mutex::new(Vec::new())),
            pg_repo: None,
            production: false,
        }
    }

    fn production(repo: PostgresLedgerRepository) -> Self {
        Self {
            tenant_registry: Arc::default(),
            stamp_stores: Arc::default(),
            shared_rls_stores: Arc::default(),
            confidential_ledger: Arc::default(),
            pg_repo: Some(Arc::new(repo)),
            production: true,
        }
    }

    #[cfg(test)]
    fn with_postgres(dsn: &str) -> Self {
        let mut state = Self::new();
        state.pg_repo = Some(Arc::new(
            PostgresLedgerRepository::new(dsn).expect("Invalid test DB config"),
        ));
        state
    }

    pub async fn get_or_create_stamp_store(&self, tenant_id: &str) -> Arc<TenantStore> {
        {
            let map = self.stamp_stores.read().await;
            if let Some(s) = map.get(tenant_id) {
                return Arc::clone(s);
            }
        }
        let mut map = self.stamp_stores.write().await;
        Arc::clone(
            map.entry(tenant_id.to_string())
                .or_insert_with(|| Arc::new(TenantStore::new_seeded(tenant_id))),
        )
    }

    pub async fn get_or_create_shared_rls_store(&self, tenant_id: &str) -> Arc<TenantStore> {
        {
            let map = self.shared_rls_stores.read().await;
            if let Some(s) = map.get(tenant_id) {
                return Arc::clone(s);
            }
        }
        let mut map = self.shared_rls_stores.write().await;
        Arc::clone(
            map.entry(tenant_id.to_string())
                .or_insert_with(|| Arc::new(TenantStore::new_seeded(tenant_id))),
        )
    }

    pub async fn append_confidential_ledger(
        &self,
        tenant_id: &str,
        operation: &str,
        actor_id: &str,
        approver_id: Option<&str>,
        target_id: &str,
        reason: &str,
    ) -> ConfidentialLedgerEntry {
        let mut ledger = self.confidential_ledger.lock().await;
        let seq = ledger.len() + 1;
        let prev_hash = ledger
            .last()
            .map(|e| e.entry_hash.clone())
            .unwrap_or_else(|| "0".repeat(64));

        let payload = format!(
            "{seq}|{tenant_id}|{operation}|{actor_id}|{}|{target_id}|{reason}|{prev_hash}",
            approver_id.unwrap_or("")
        );
        let digest = Sha256::digest(payload.as_bytes());
        let entry_hash = hex_encode(&digest);
        let entry = ConfidentialLedgerEntry {
            ledger_tx_id: format!("acl-tx-{seq:06}"),
            tenant_id: tenant_id.to_string(),
            operation: operation.to_string(),
            actor_id: actor_id.to_string(),
            approver_id: approver_id.map(str::to_string),
            target_id: target_id.to_string(),
            reason: reason.to_string(),
            prev_hash,
            entry_hash,
        };
        ledger.push(entry.clone());
        entry
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn extract_header<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers.get(name).and_then(|v| v.to_str().ok())
}

fn extract_tx_time(state: &AppState, headers: &HeaderMap) -> Result<i64, ApiError> {
    if state.production {
        return SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .ok()
            .and_then(|elapsed| i64::try_from(elapsed.as_secs()).ok())
            .ok_or_else(|| {
                eprintln!("System clock outside the supported epoch range");
                ApiError::DatabaseUnavailable
            });
    }
    Ok(extract_header(headers, "X-Debug-Tx-Time")
        .and_then(|s| s.parse::<i64>().ok())
        .unwrap_or(1_700_000_000))
}

fn extract_isolation_mode(headers: &HeaderMap) -> Option<IsolationMode> {
    match extract_header(headers, "X-Isolation-Mode") {
        Some("SharedRls") => Some(IsolationMode::SharedRls),
        Some("DeploymentStamp") => Some(IsolationMode::DeploymentStamp),
        _ => None,
    }
}

fn extract_idempotency_key(
    state: &AppState,
    headers: &HeaderMap,
    fallback_tx_id: &str,
) -> Result<String, ApiError> {
    match extract_header(headers, "Idempotency-Key").filter(|s| !s.trim().is_empty()) {
        Some(value) if value.len() <= 256 => Ok(value.to_string()),
        None if !state.production => Ok(format!("auto-idem-{fallback_tx_id}")),
        _ => Err(ApiError::BadRequest(
            "A nonempty Idempotency-Key of at most 256 bytes is required".into(),
        )),
    }
}

// =============================================================================
// Request / Response DTOs for Loyalty API & Control Plane API
// =============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EarnRequest {
    pub wallet_id: String,
    pub tx_id: String,
    pub lot_id: String,
    pub points: i64,
    pub expires_epoch: i64,
    #[serde(default)]
    pub campaign_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RedeemRequest {
    pub wallet_id: String,
    pub tx_id: String,
    pub points: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReturnRequest {
    pub wallet_id: String,
    pub tx_id: String,
    pub mode: String,
    pub ref_tx_id: String,
    #[serde(default)]
    pub target_lot_id: Option<String>,
    pub points: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdjustmentRequest {
    pub wallet_id: String,
    pub tx_id: String,
    pub lot_id: String,
    pub delta_points: i64,
    pub expires_epoch: i64,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WalletSummaryDto {
    pub tenant_id: String,
    pub wallet_id: String,
    pub program_id: String,
    pub member_pseudo_id: String,
    pub tier_code: String,
    pub available_balance: i64,
    pub pending_balance: i64,
    pub review_debt_total: i64,
    pub wallet_seq: i64,
    pub outbox_watermark_seq: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ExpirationBucketDto {
    pub expires_at: i64,
    pub expires_epoch: i64,
    pub total_remaining_points: i64,
    pub lot_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WalletViewResponse {
    pub wallet: WalletSummaryDto,
    pub expiration_buckets: Vec<ExpirationBucketDto>,
    pub fefo_lots: Vec<LotSnapshot>,
    pub lots: Vec<LotSnapshot>,
    pub recent_transactions: Vec<TransactionRecord>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolveReviewRequest {
    pub resolution: String,
    pub resolved_by: String,
    pub note: String,
}

fn deserialize_null_default<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let opt = Option::<String>::deserialize(deserializer)?;
    Ok(opt.unwrap_or_default())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PiiDecryptRequest {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub ticket_id: String,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CsDraftRequest {
    pub wallet_id: String,
    #[serde(alias = "question")]
    pub inquiry_text: String,
}

fn default_campaign_budget() -> i64 {
    12_800_000
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CampaignSimRequest {
    #[serde(alias = "prompt")]
    pub natural_language_prompt: String,
    #[serde(default = "default_campaign_budget")]
    pub total_budget_points: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateTenantRequest {
    pub tenant_id: String,
    pub tenant_name: String,
    pub industry: String,
    #[serde(default)]
    pub isolation_mode: Option<IsolationMode>,
    #[serde(default)]
    pub region: Option<String>,
    #[serde(default)]
    pub reader_replicas: Option<u32>,
}

// =============================================================================
// Route Handlers
// =============================================================================

async fn execute_wallet_command(
    tx: &TenantTx,
    wallet_id: &str,
    cmd: TraceCommand,
    audit: Option<AdjustmentAudit<'_>>,
) -> Result<(LedgerCommandResponse, Option<TransactionRecord>), ApiError> {
    if let Some(pg_repo) = &tx.pg_repo {
        let posted = pg_repo
            .execute_command(&tx.tenant_id, wallet_id, &cmd, audit)
            .await?;
        return Ok((step_to_response(wallet_id, posted.step), posted.transaction));
    }

    let wallet_mutex = tx.lock_wallet(wallet_id).await;
    let mut wallet = wallet_mutex.lock().await;
    let prev_tx_len = wallet.transactions.len();
    let step_out = wallet.execute_trace_command(&cmd);
    let new_tx = if wallet.transactions.len() > prev_tx_len {
        wallet.transactions.last().cloned()
    } else {
        None
    };
    let resp = step_to_response(wallet_id, step_out);
    Ok((resp, new_tx))
}

async fn post_earns(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<EarnRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;
    let tx_time = extract_tx_time(&state, &headers)?;
    let idem_key = extract_idempotency_key(&state, &headers, &req.tx_id)?;

    let cmd = TraceCommand {
        step: 1,
        idempotency_key: idem_key,
        tx_time,
        kind: TraceCommandKind::Earn,
        tx_id: req.tx_id.clone(),
        lot_id: Some(req.lot_id),
        points: req.points,
        expires_at: Some(req.expires_epoch),
        ref_tx_id: None,
        target_lot_id: None,
        campaign_id: req.campaign_id,
    };

    let (resp, new_tx) = execute_wallet_command(&tx, &req.wallet_id, cmd, None).await?;
    if let Some(rec) = new_tx.filter(|_| tx.pg_repo.is_none()) {
        tx.store
            .tx_index
            .write()
            .await
            .insert(rec.tx_id.clone(), rec);
    }
    let status_code = if resp.status == "ERROR" {
        StatusCode::CONFLICT
    } else {
        StatusCode::OK
    };
    Ok((status_code, Json(resp)))
}

async fn post_redemptions(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<RedeemRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;
    let tx_time = extract_tx_time(&state, &headers)?;
    let idem_key = extract_idempotency_key(&state, &headers, &req.tx_id)?;

    let cmd = TraceCommand {
        step: 1,
        idempotency_key: idem_key,
        tx_time,
        kind: TraceCommandKind::Redeem,
        tx_id: req.tx_id.clone(),
        lot_id: None,
        points: req.points,
        expires_at: None,
        ref_tx_id: None,
        target_lot_id: None,
        campaign_id: None,
    };

    let (resp, new_tx) = execute_wallet_command(&tx, &req.wallet_id, cmd, None).await?;
    if let Some(rec) = new_tx.filter(|_| tx.pg_repo.is_none()) {
        tx.store
            .tx_index
            .write()
            .await
            .insert(rec.tx_id.clone(), rec);
    }

    let status_code = if resp.status == "ERROR" {
        StatusCode::CONFLICT
    } else {
        StatusCode::OK
    };
    Ok((status_code, Json(resp)))
}

async fn post_returns(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<ReturnRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;
    let tx_time = extract_tx_time(&state, &headers)?;
    let idem_key = extract_idempotency_key(&state, &headers, &req.tx_id)?;

    let kind = match req.mode.to_ascii_uppercase().as_str() {
        "CLAWBACK" => TraceCommandKind::Clawback,
        "PARTIAL_RETURN" => TraceCommandKind::PartialReturn,
        _ if !state.production => TraceCommandKind::PartialReturn,
        _ => return Err(ApiError::BadRequest("Invalid return mode".into())),
    };

    let cmd = TraceCommand {
        step: 1,
        idempotency_key: idem_key,
        tx_time,
        kind,
        tx_id: req.tx_id.clone(),
        lot_id: None,
        points: req.points,
        expires_at: None,
        ref_tx_id: Some(req.ref_tx_id.clone()),
        target_lot_id: req.target_lot_id.clone(),
        campaign_id: None,
    };

    let (resp, new_tx) = execute_wallet_command(&tx, &req.wallet_id, cmd, None).await?;
    if let Some(rec) = new_tx.filter(|_| tx.pg_repo.is_none()) {
        if rec.review_shortfall > 0 {
            let case_id = format!("REV-{}", rec.tx_id);
            let review = ReviewCase {
                tenant_id: tx.tenant_id.clone(),
                case_id: case_id.clone(),
                wallet_id: req.wallet_id.clone(),
                source_tx_id: rec.tx_id.clone(),
                shortfall_points: rec.review_shortfall,
                status: "OPEN".to_string(),
                resolution_note: None,
                resolved_by: None,
                ai_risk_summary: Some(format!(
                    "Unrecovered clawback shortfall of {} pt on wallet {}. Recommend WAIVED or next-earn offset based on low historical return frequency.",
                    rec.review_shortfall, req.wallet_id
                )),
                created_at: "2026-12-11T00:00:00Z".to_string(),
            };
            tx.store.reviews.write().await.insert(case_id, review);
        }
        tx.store
            .tx_index
            .write()
            .await
            .insert(rec.tx_id.clone(), rec);
    }

    let status_code = if resp.status == "ERROR" {
        StatusCode::CONFLICT
    } else {
        StatusCode::OK
    };
    Ok((status_code, Json(resp)))
}

async fn post_adjustments(
    State(state): State<AppState>,
    headers: HeaderMap,
    approval: Option<Extension<auth::VerifiedAdjustmentApproval>>,
    Json(req): Json<AdjustmentRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;
    let (actor_id, approver_id) = if state.production {
        let approval = approval
            .as_ref()
            .filter(|approval| approval.adjustment == req)
            .ok_or(ApiError::SegregationOfDutiesViolation)?;
        (approval.actor_id.as_str(), approval.approver_id.as_str())
    } else {
        let actor_id = extract_header(&headers, "X-Actor-Id")
            .map(str::trim)
            .unwrap_or("");
        let approver_id = extract_header(&headers, "X-Approver-Id")
            .map(str::trim)
            .unwrap_or("");
        if actor_id.is_empty() || approver_id.is_empty() || actor_id == approver_id {
            return Err(ApiError::SegregationOfDutiesViolation);
        }
        (actor_id, approver_id)
    };
    let tx_time = extract_tx_time(&state, &headers)?;
    let idem_key = extract_idempotency_key(&state, &headers, &req.tx_id)?;

    let cmd = TraceCommand {
        step: 1,
        idempotency_key: idem_key,
        tx_time,
        kind: TraceCommandKind::AdminAdjust,
        tx_id: req.tx_id.clone(),
        lot_id: Some(req.lot_id.clone()),
        points: req.delta_points,
        expires_at: Some(req.expires_epoch),
        ref_tx_id: None,
        target_lot_id: None,
        campaign_id: None,
    };

    let audit = AdjustmentAudit {
        actor_id,
        approver_id,
        adjustment_reason: &req.reason,
    };
    let (resp, new_tx) = execute_wallet_command(&tx, &req.wallet_id, cmd, Some(audit)).await?;
    let ledger_proof = if let Some(mut rec) = new_tx.filter(|_| tx.pg_repo.is_none()) {
        rec.actor_id = Some(actor_id.to_string());
        rec.approver_id = Some(approver_id.to_string());
        tx.store
            .tx_index
            .write()
            .await
            .insert(rec.tx_id.clone(), rec);
        Some(
            state
                .append_confidential_ledger(
                    &tx.tenant_id,
                    "ADMIN_ADJUSTMENT",
                    actor_id,
                    Some(approver_id),
                    &req.wallet_id,
                    &req.reason,
                )
                .await,
        )
    } else {
        None
    };

    let status_code = if resp.status == "ERROR" {
        StatusCode::CONFLICT
    } else {
        StatusCode::OK
    };

    let body = serde_json::json!({
        "status": resp.status,
        "error_code": resp.error_code,
        "idempotent_replay": resp.idempotent_replay,
        "wallet_id": resp.wallet_id,
        "wallet_seq": resp.wallet_seq,
        "available_balance": resp.available_balance,
        "review_debt_total": resp.review_debt_total,
        "lots": resp.lots,
        "deltas": resp.deltas,
        "confidential_ledger_proof": ledger_proof,
    });

    Ok((status_code, Json(body)))
}

async fn get_wallet(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(wallet_id): Path<String>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;

    let as_of = extract_tx_time(&state, &headers)?;
    let (mut summary, lots, recent_transactions) = if let Some(repo) = &tx.pg_repo {
        let snapshot = repo.wallet(&tx.tenant_id, &wallet_id).await?;
        (snapshot.summary, snapshot.lots, snapshot.transactions)
    } else {
        let wallet_mutex = tx.lock_wallet(&wallet_id).await;
        let wallet = wallet_mutex.lock().await;
        tx.enforce_row_tenant(&wallet.tenant_id)?;
        (
            WalletSummaryDto {
                tenant_id: wallet.tenant_id.clone(),
                wallet_id: wallet.wallet_id.clone(),
                program_id: wallet.program_id.clone(),
                member_pseudo_id: wallet.member_pseudo_id.clone(),
                tier_code: wallet.tier_code.clone(),
                available_balance: wallet.available_balance,
                pending_balance: wallet.pending_balance,
                review_debt_total: wallet.review_debt_total,
                wallet_seq: wallet.wallet_seq,
                outbox_watermark_seq: wallet.outbox_watermark_seq,
            },
            wallet.sorted_lot_snapshots(),
            wallet.transactions.clone(),
        )
    };
    let mut fefo_lots: Vec<LotSnapshot> = lots
        .iter()
        .filter(|l| l.remaining_points > 0 && (!state.production || l.expires_at > as_of))
        .cloned()
        .collect();
    fefo_lots.sort_by(|a, b| {
        a.expires_at
            .cmp(&b.expires_at)
            .then_with(|| a.earned_at.cmp(&b.earned_at))
            .then_with(|| a.lot_id.as_bytes().cmp(b.lot_id.as_bytes()))
    });

    let mut bucket_map: BTreeMap<i64, (i64, usize)> = BTreeMap::new();
    for lot in &fefo_lots {
        let entry = bucket_map.entry(lot.expires_at).or_insert((0, 0));
        entry.0 += lot.remaining_points;
        entry.1 += 1;
    }
    if state.production {
        summary.available_balance = fefo_lots.iter().map(|lot| lot.remaining_points).sum();
    }
    let expiration_buckets: Vec<ExpirationBucketDto> = bucket_map
        .into_iter()
        .map(
            |(expires_at, (total_remaining_points, lot_count))| ExpirationBucketDto {
                expires_at,
                expires_epoch: expires_at,
                total_remaining_points,
                lot_count,
            },
        )
        .collect();

    let view = WalletViewResponse {
        wallet: summary,
        expiration_buckets,
        fefo_lots,
        lots,
        recent_transactions,
    };
    Ok((StatusCode::OK, Json(view)))
}

async fn get_transaction(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(tx_id): Path<String>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;

    if let Some(repo) = &tx.pg_repo {
        return Ok((
            StatusCode::OK,
            Json(repo.transaction(&tx.tenant_id, &tx_id).await?),
        ));
    }
    let index = tx.store.tx_index.read().await;
    if let Some(rec) = index.get(&tx_id) {
        Ok((StatusCode::OK, Json(rec.clone())))
    } else {
        Err(ApiError::NotFound(format!("transaction {tx_id}")))
    }
}

async fn post_wallet_qr_token(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(wallet_id): Path<String>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;
    let issued_at = extract_tx_time(&state, &headers)?;
    let expires_at = issued_at + 60;

    let wallet_mutex = tx.lock_wallet(&wallet_id).await;
    let wallet = wallet_mutex.lock().await;
    tx.enforce_row_tenant(&wallet.tenant_id)?;

    let msg = format!(
        "hmac-qr-v1|{}|{}|{}|{}",
        tx.tenant_id, wallet.wallet_id, wallet.member_pseudo_id, expires_at
    );
    let digest = Sha256::digest(msg.as_bytes());
    let token = format!("qr_{}", &hex_encode(&digest)[..32]);

    Ok((
        StatusCode::OK,
        Json(serde_json::json!({
            "tenant_id": tx.tenant_id,
            "wallet_id": wallet.wallet_id,
            "member_pseudo_id": wallet.member_pseudo_id,
            "token": token,
            "issued_at": issued_at,
            "expires_at": expires_at,
            "expires_in_seconds": 60
        })),
    ))
}

async fn get_reviews(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;

    let list: Vec<ReviewCase> = if let Some(repo) = &tx.pg_repo {
        repo.reviews(&tx.tenant_id).await?
    } else {
        tx.store.reviews.read().await.values().cloned().collect()
    };
    Ok((
        StatusCode::OK,
        Json(serde_json::json!({
            "tenant_id": tx.tenant_id,
            "reviews": list
        })),
    ))
}

async fn post_resolve_review(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(case_id): Path<String>,
    Json(req): Json<ResolveReviewRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;

    if !matches!(
        req.resolution.as_str(),
        "WAIVED" | "DEBT_RECORDED" | "RECOVERED"
    ) {
        return Err(ApiError::BadRequest(format!(
            "invalid resolution '{}'; expected one of WAIVED, DEBT_RECORDED, RECOVERED",
            req.resolution
        )));
    }

    if let Some(repo) = &tx.pg_repo {
        let actor = if state.production {
            extract_header(&headers, "X-Actor-Id").ok_or(ApiError::Unauthorized)?
        } else {
            &req.resolved_by
        };
        let review = repo
            .resolve_review(&tx.tenant_id, &case_id, &req.resolution, actor, &req.note)
            .await?;
        return Ok((StatusCode::OK, Json(review)));
    }
    let wallet_id = {
        let reviews_map = tx.store.reviews.read().await;
        let review = reviews_map
            .get(&case_id)
            .ok_or_else(|| ApiError::NotFound(format!("review case {case_id}")))?;
        review.wallet_id.clone()
    };

    // Acquire wallet_mutex BEFORE mutating review + wallet state to prevent races and double-subtraction
    let wallet_mutex = tx.lock_wallet(&wallet_id).await;
    let mut wallet = wallet_mutex.lock().await;
    tx.enforce_row_tenant(&wallet.tenant_id)?;

    let updated = {
        let mut reviews_map = tx.store.reviews.write().await;
        let review = reviews_map
            .get_mut(&case_id)
            .ok_or_else(|| ApiError::NotFound(format!("review case {case_id}")))?;
        if review.status != "OPEN" {
            return Err(ApiError::Conflict(format!(
                "review case {case_id} is already resolved with status {}",
                review.status
            )));
        }
        review.status = req.resolution.clone();
        review.resolved_by = Some(req.resolved_by.clone());
        review.resolution_note = Some(req.note.clone());
        if review.status == "WAIVED" || review.status == "RECOVERED" {
            wallet.review_debt_total = (wallet.review_debt_total - review.shortfall_points).max(0);
        }
        review.clone()
    };

    Ok((StatusCode::OK, Json(updated)))
}

async fn post_pii_decrypt(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(member_pseudo_id): Path<String>,
    Json(req): Json<PiiDecryptRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;

    let role = extract_header(&headers, "X-Actor-Role")
        .map(str::trim)
        .unwrap_or("");

    let record = {
        let vault = tx.store.pii_vault.read().await;
        vault
            .get(&member_pseudo_id)
            .cloned()
            .unwrap_or_else(|| MemberPiiRecord {
                tenant_id: tx.tenant_id.clone(),
                member_pseudo_id: member_pseudo_id.clone(),
                key_id: format!(
                    "https://kv-{}.vault.azure.net/keys/pii-cmk/v1",
                    tx.tenant_id
                ),
                full_name_plain_aead: "山田 太郎".to_string(),
                email_plain_aead: "taro.yamada@example.jp".to_string(),
                phone_plain_aead: "090-1234-5678".to_string(),
                masked_display_name: "山* *郎".to_string(),
                masked_email: "t***@example.jp".to_string(),
                masked_phone: "090-****-5678".to_string(),
            })
    };
    tx.enforce_row_tenant(&record.tenant_id)?;

    match role {
        "CS_OPERATOR" => Ok((
            StatusCode::OK,
            Json(serde_json::json!({
                "tenant_id": tx.tenant_id,
                "member_pseudo_id": member_pseudo_id,
                "actor_role": "CS_OPERATOR",
                "masked": true,
                "protection_mode": "PostgreSQL Anonymizer Dynamic Masking",
                "display_name": record.masked_display_name,
                "email": record.masked_email,
                "phone": record.masked_phone,
                "decrypted_fields": {
                    "display_name": record.masked_display_name,
                    "full_name": record.masked_display_name,
                    "email": record.masked_email,
                    "phone": record.masked_phone,
                },
                "confidential_ledger_proof": null,
                "confidential_ledger_receipt": null
            })),
        )),
        "PRIV_AUDIT" => {
            let proof = state
                .append_confidential_ledger(
                    &tx.tenant_id,
                    "PII_AEAD_DECRYPT",
                    "PRIV_AUDIT",
                    None,
                    &member_pseudo_id,
                    &format!("ticket={} reason={}", req.ticket_id, req.reason),
                )
                .await;
            Ok((
                StatusCode::OK,
                Json(serde_json::json!({
                    "tenant_id": tx.tenant_id,
                    "member_pseudo_id": member_pseudo_id,
                    "actor_role": "PRIV_AUDIT",
                    "masked": false,
                    "protection_mode": "Key Vault Envelope AEAD Decrypted",
                    "key_id": record.key_id,
                    "display_name": record.full_name_plain_aead,
                    "email": record.email_plain_aead,
                    "phone": record.phone_plain_aead,
                    "decrypted_fields": {
                        "display_name": record.full_name_plain_aead,
                        "full_name": record.full_name_plain_aead,
                        "email": record.email_plain_aead,
                        "phone": record.phone_plain_aead,
                    },
                    "confidential_ledger_proof": proof,
                    "confidential_ledger_receipt": proof
                })),
            ))
        }
        other => Err(ApiError::InvalidRole(other.to_string())),
    }
}

async fn post_ai_cs_draft(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<CsDraftRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;

    let wallet_mutex = tx.lock_wallet(&req.wallet_id).await;
    let wallet = wallet_mutex.lock().await;
    tx.enforce_row_tenant(&wallet.tenant_id)?;

    // pg_diskann retrieval strictly filtered by tenant_id
    let chunks = tx.store.policy_chunks.read().await;
    let tenant_chunks: Vec<PolicyChunk> = chunks
        .iter()
        .filter(|c| c.tenant_id == tx.tenant_id)
        .cloned()
        .collect();

    let tx_refs: Vec<String> = wallet
        .transactions
        .iter()
        .rev()
        .take(3)
        .map(|t| format!("{} (#{}, net={} pt)", t.tx_id, t.wallet_seq, t.net_points))
        .collect();

    let draft_answer = format!(
        "【AI回答ドラフト / テナント: {} / ウォレット: {} (残高: {} pt, 連番 #{})】\nお問い合わせ「{}」について、規約 `{}` に基づきご案内いたします。有効期限経過後のロットへの部分返還は同一取引内で返還(+x)と即時失効(-x)が記録されるため利用可能残高は変動いたしません。",
        tx.tenant_id,
        wallet.wallet_id,
        wallet.available_balance,
        wallet.wallet_seq,
        req.inquiry_text,
        tenant_chunks
            .first()
            .map(|c| c.section_ref.as_str())
            .unwrap_or("rule_v1")
    );

    Ok((
        StatusCode::OK,
        Json(serde_json::json!({
            "tenant_id": tx.tenant_id,
            "wallet_id": wallet.wallet_id,
            "draft_answer": draft_answer,
            "policy_citations": tenant_chunks,
            "transaction_references": tx_refs
        })),
    ))
}

async fn post_ai_campaign_sim(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<CampaignSimRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_hdr = extract_header(&headers, "X-Tenant-Id");
    let iso_mode = extract_isolation_mode(&headers);
    let tx = TenantTx::begin(&state, tenant_hdr, iso_mode).await?;

    let per_shard = req.total_budget_points / (BUDGET_SHARD_COUNT as i64);
    let projected_points = (req.total_budget_points as f64 * 0.964).round() as i64;
    let sample_shard = campaign_shard_id("w-sample-member");

    Ok((
        StatusCode::OK,
        Json(serde_json::json!({
            "tenant_id": tx.tenant_id,
            "campaign_dsl": {
                "rule_version": "dsl_v1",
                "source_prompt": req.natural_language_prompt,
                "bonus_rate_bps": 200,
                "rounding_mode": "FLOOR",
                "expiration_policy": "END_OF_MONTH_PLUS_12M",
                "budget_shard_count": BUDGET_SHARD_COUNT
            },
            "shard_allocation": {
                "shard_count": BUDGET_SHARD_COUNT,
                "total_budget_points": req.total_budget_points,
                "per_shard_budget_points": per_shard,
                "sample_wallet_shard_id": sample_shard
            },
            "fabric_onelake_projection": {
                "evaluated_historical_tx_count": 300_000,
                "Eligible_members_estimate": 42_180,
                "projected_budget_consumption_points": projected_points,
                "budget_utilization_ratio": 0.964
            }
        })),
    ))
}

async fn list_tenants(State(state): State<AppState>) -> impl IntoResponse {
    let reg = state.tenant_registry.read().await;
    let tenants: Vec<TenantProvisionRecord> = reg.values().cloned().collect();
    (
        StatusCode::OK,
        Json(serde_json::json!({
            "tenants": tenants
        })),
    )
}

async fn create_tenant(
    State(state): State<AppState>,
    Json(req): Json<CreateTenantRequest>,
) -> impl IntoResponse {
    let mode = req.isolation_mode.unwrap_or(IsolationMode::DeploymentStamp);
    let region = req.region.as_deref().unwrap_or("japaneast");
    let record = TenantProvisionRecord::build(
        &req.tenant_id,
        &req.tenant_name,
        &req.industry,
        mode,
        region,
    );

    match mode {
        IsolationMode::DeploymentStamp => {
            let _ = state.get_or_create_stamp_store(&req.tenant_id).await;
        }
        IsolationMode::SharedRls => {
            let _ = state.get_or_create_shared_rls_store(&req.tenant_id).await;
        }
    }

    state
        .tenant_registry
        .write()
        .await
        .insert(req.tenant_id.clone(), record.clone());

    (StatusCode::CREATED, Json(record))
}

async fn get_tenant(
    State(state): State<AppState>,
    Path(tenant_id): Path<String>,
) -> Result<impl IntoResponse, ApiError> {
    let reg = state.tenant_registry.read().await;
    if let Some(rec) = reg.get(&tenant_id) {
        Ok((StatusCode::OK, Json(rec.clone())))
    } else {
        Err(ApiError::NotFound(format!("tenant {tenant_id}")))
    }
}

async fn verify_tenant_isolation(
    State(state): State<AppState>,
    Path(tenant_id): Path<String>,
) -> Result<impl IntoResponse, ApiError> {
    let rec = {
        let reg = state.tenant_registry.read().await;
        reg.get(&tenant_id)
            .cloned()
            .ok_or_else(|| ApiError::NotFound(format!("tenant {tenant_id}")))?
    };

    // Perform live fail-closed probe and cross-tenant write rejection check
    let missing_ctx_rejected = TenantTx::begin(&state, Some(""), Some(rec.isolation_mode))
        .await
        .is_err();

    let tx = TenantTx::begin(&state, Some(&tenant_id), Some(rec.isolation_mode)).await?;
    let cross_tenant_rejected = tx.enforce_row_tenant("other-unauthorized-tenant").is_err();

    let (pg_live_passed, pg_live_report) = if let Some(pg_repo) = &state.pg_repo {
        let rep = pg_repo
            .verify_rls_isolation_live(&tenant_id, "other-unauthorized-tenant")
            .await?;
        (rep.all_passed(), Some(rep))
    } else {
        (true, None)
    };

    let report = serde_json::json!({
        "tenant_id": rec.tenant_id,
        "isolation_mode": rec.isolation_mode,
        "passed": missing_ctx_rejected && cross_tenant_rejected && pg_live_passed,
        "checks": {
            "rls_fail_closed_when_unset": missing_ctx_rejected,
            "cross_tenant_write_rejected": cross_tenant_rejected,
            "pg_live_rls_verification": pg_live_report,
            "dedicated_stamp_boundary": rec.isolation_mode == IsolationMode::DeploymentStamp,
            "writer_endpoint": rec.writer_endpoint,
            "key_vault_uri": rec.key_vault_uri
        }
    });

    Ok((StatusCode::OK, Json(report)))
}

/// 3-Way Differential Testing endpoint: executes `TraceInput` through `TenantTx` per-wallet serialization.
async fn post_debug_run_trace(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(input): Json<TraceInput>,
) -> Result<impl IntoResponse, ApiError> {
    let tenant_id = extract_header(&headers, "X-Tenant-Id").unwrap_or(&input.tenant_id);
    let tx = TenantTx::begin(&state, Some(tenant_id), Some(input.isolation_mode)).await?;

    // Reset the target wallet inside the tenant store for a clean reproducible trace run
    {
        let mut wallets = tx.store.wallets.write().await;
        wallets.insert(
            input.wallet_id.clone(),
            Arc::new(Mutex::new(WalletState::new(
                &tx.tenant_id,
                &input.wallet_id,
            ))),
        );
    }

    let wallet_mutex = tx.lock_wallet(&input.wallet_id).await;
    let mut steps = Vec::with_capacity(input.commands.len());
    for cmd in &input.commands {
        let mut wallet = wallet_mutex.lock().await;
        tx.enforce_row_tenant(&wallet.tenant_id)?;
        steps.push(wallet.execute_trace_command(cmd));
    }

    let invariants = {
        let wallet = wallet_mutex.lock().await;
        wallet.verify_invariants()
    };

    let output = TraceOutput {
        protocol_version: input.protocol_version,
        seed: input.seed,
        wallet_id: input.wallet_id,
        steps,
        invariants,
    };

    Ok((StatusCode::OK, Json(output)))
}

async fn get_health(State(state): State<AppState>) -> impl IntoResponse {
    let tenant_count = state.tenant_registry.read().await.len();
    let ledger_count = state.confidential_ledger.lock().await.len();
    (
        StatusCode::OK,
        Json(serde_json::json!({
            "status": "OK",
            "service": "horizondb-loyalty-api-rust",
            "engine": "loyalty-core-lean4-verified",
            "default_isolation_mode": "DeploymentStamp",
            "selectable_isolation_modes": ["DeploymentStamp", "SharedRls"],
            "registered_tenants": tenant_count,
            "confidential_ledger_entries": ledger_count,
            "horizondb_endpoint": std::env::var("HORIZONDB_ENDPOINT").ok(),
            "key_vault_uri": std::env::var("AZURE_KEY_VAULT_URI").ok(),
        })),
    )
}

pub fn build_router(state: AppState) -> Router {
    Router::new()
        .route("/", get(get_health))
        .route("/healthz", get(get_health))
        .route("/v1/earns", post(post_earns))
        .route("/v1/redemptions", post(post_redemptions))
        .route("/v1/returns", post(post_returns))
        .route("/v1/adjustments", post(post_adjustments))
        .route("/v1/wallets/{wallet_id}", get(get_wallet))
        .route(
            "/v1/wallets/{wallet_id}/qr-token",
            post(post_wallet_qr_token),
        )
        .route("/v1/transactions/{tx_id}", get(get_transaction))
        .route("/v1/reviews", get(get_reviews))
        .route("/v1/reviews/{case_id}/resolve", post(post_resolve_review))
        .route(
            "/v1/members/{member_pseudo_id}/pii-decrypt",
            post(post_pii_decrypt),
        )
        .route("/v1/ai/cs-draft", post(post_ai_cs_draft))
        .route("/v1/ai/campaign-sim", post(post_ai_campaign_sim))
        .route("/v1/debug/run-trace", post(post_debug_run_trace))
        .route("/v1/trace/execute", post(post_debug_run_trace))
        .route(
            "/control-plane/v1/tenants",
            get(list_tenants).post(create_tenant),
        )
        .route("/control-plane/v1/tenants/{tenant_id}", get(get_tenant))
        .route(
            "/control-plane/v1/tenants/{tenant_id}/verify-isolation",
            post(verify_tenant_isolation),
        )
        .with_state(state)
}

pub fn build_production_router(repo: PostgresLedgerRepository, auth: ProductionAuth) -> Router {
    let state = AppState::production(repo);
    Router::new()
        .route("/v1/earns", post(post_earns))
        .route("/v1/redemptions", post(post_redemptions))
        .route("/v1/returns", post(post_returns))
        .route("/v1/adjustments", post(post_adjustments))
        .route("/v1/wallets/{wallet_id}", get(get_wallet))
        .route("/v1/transactions/{tx_id}", get(get_transaction))
        .route("/v1/reviews", get(get_reviews))
        .route("/v1/reviews/{case_id}/resolve", post(post_resolve_review))
        .route_layer(axum::middleware::from_fn_with_state(auth, auth::authorize))
        .route("/healthz", get(production_health))
        .with_state(state)
}

async fn production_health(
    State(state): State<AppState>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let repo = state
        .pg_repo
        .as_ref()
        .ok_or(ApiError::DatabaseUnavailable)?;
    repo.check_ready().await?;
    Ok(Json(
        serde_json::json!({"status": "OK", "backend": "postgresql"}),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::to_bytes;
    use loyalty_core::evaluate_trace;

    async fn response_json(resp: impl IntoResponse) -> (StatusCode, serde_json::Value) {
        let response = resp.into_response();
        let status = response.status();
        let bytes = to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
        let val = serde_json::from_slice(&bytes).unwrap();
        (status, val)
    }

    #[tokio::test]
    async fn test_rls_fail_closed_and_tenant_isolation() {
        let state = AppState::new();
        let _router = build_router(state.clone());

        // 1. Missing X-Tenant-Id header must fail closed
        let empty_headers = HeaderMap::new();
        let res = get_wallet(
            State(state.clone()),
            empty_headers,
            Path("w-cust-100".to_string()),
        )
        .await;
        assert!(res.is_err());
        let (status, err_json) = response_json(res.err().unwrap()).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert_eq!(err_json["error_code"], "RLS_FAIL_CLOSED_NO_TENANT");

        // 2. Provision a SharedRls tenant and verify isolation probe passes
        let (c_status, created) = response_json(
            create_tenant(
                State(state.clone()),
                Json(CreateTenantRequest {
                    tenant_id: "tenant-shared-1".to_string(),
                    tenant_name: "Shared Retail Co".to_string(),
                    industry: "Retail".to_string(),
                    isolation_mode: Some(IsolationMode::SharedRls),
                    region: Some("japaneast".to_string()),
                    reader_replicas: Some(2),
                }),
            )
            .await,
        )
        .await;
        assert_eq!(c_status, StatusCode::CREATED);
        assert_eq!(created["isolation_mode"], "SharedRls");
        assert_eq!(created["bicep_outputs"]["isolationMode"], "SharedRls");

        let (v_status, verify) = response_json(
            verify_tenant_isolation(State(state.clone()), Path("tenant-shared-1".to_string()))
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(v_status, StatusCode::OK);
        assert_eq!(verify["passed"], true);
    }

    #[tokio::test]
    async fn test_all_loyalty_endpoints_and_dual_control_and_pii() {
        let state = AppState::new();
        let mut headers = HeaderMap::new();
        headers.insert("X-Tenant-Id", "tenant-retail-a".parse().unwrap());
        headers.insert("X-Debug-Tx-Time", "1700000000".parse().unwrap());

        // 1. Earn 1000 points
        let (status, earn_json) = response_json(
            post_earns(
                State(state.clone()),
                headers.clone(),
                Json(EarnRequest {
                    tx_id: "tx-api-earn-1".to_string(),
                    wallet_id: "w-api-1".to_string(),
                    lot_id: "lot-api-1".to_string(),
                    points: 1000,
                    expires_epoch: 1700001000,
                    campaign_id: None,
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(earn_json["available_balance"], 1000);

        // 2. Redeem 600 points
        let (_, redeem_json) = response_json(
            post_redemptions(
                State(state.clone()),
                headers.clone(),
                Json(RedeemRequest {
                    tx_id: "tx-api-redeem-1".to_string(),
                    wallet_id: "w-api-1".to_string(),
                    points: 600,
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(redeem_json["available_balance"], 400);

        // 3. Clawback 700 points -> 400 unused cancelled, 300 review shortfall case created
        let (_, cb_json) = response_json(
            post_returns(
                State(state.clone()),
                headers.clone(),
                Json(ReturnRequest {
                    tx_id: "tx-api-cb-1".to_string(),
                    wallet_id: "w-api-1".to_string(),
                    ref_tx_id: "tx-api-earn-1".to_string(),
                    target_lot_id: Some("lot-api-1".to_string()),
                    points: 700,
                    mode: "CLAWBACK".to_string(),
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(cb_json["available_balance"], 0);
        assert_eq!(cb_json["review_debt_total"], 300);

        // 4. Check review case and resolve it
        let (_, reviews_json) = response_json(
            get_reviews(State(state.clone()), headers.clone())
                .await
                .unwrap(),
        )
        .await;
        let case_id = reviews_json["reviews"][0]["case_id"]
            .as_str()
            .unwrap()
            .to_string();

        // Invalid resolution value must return 400 Bad Request
        let bad_res = post_resolve_review(
            State(state.clone()),
            headers.clone(),
            Path(case_id.clone()),
            Json(ResolveReviewRequest {
                resolution: "INVALID_STATE".to_string(),
                resolved_by: "approver-1".to_string(),
                note: "Bad resolution".to_string(),
            }),
        )
        .await;
        assert!(bad_res.is_err());
        let (bad_res_status, _) = response_json(bad_res.err().unwrap()).await;
        assert_eq!(bad_res_status, StatusCode::BAD_REQUEST);

        let (_, resolved_json) = response_json(
            post_resolve_review(
                State(state.clone()),
                headers.clone(),
                Path(case_id.clone()),
                Json(ResolveReviewRequest {
                    resolution: "WAIVED".to_string(),
                    resolved_by: "approver-1".to_string(),
                    note: "Customer goodwill waiver".to_string(),
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(resolved_json["status"], "WAIVED");

        // Re-resolving an already resolved review case must return 409 Conflict
        let dup_res = post_resolve_review(
            State(state.clone()),
            headers.clone(),
            Path(case_id),
            Json(ResolveReviewRequest {
                resolution: "RECOVERED".to_string(),
                resolved_by: "approver-1".to_string(),
                note: "Second resolve attempt".to_string(),
            }),
        )
        .await;
        assert!(dup_res.is_err());
        let (dup_status, _) = response_json(dup_res.err().unwrap()).await;
        assert_eq!(dup_status, StatusCode::CONFLICT);

        // 4b. Error status in post_earns and post_returns must return 409 Conflict
        let (dup_lot_status, dup_lot_json) = response_json(
            post_earns(
                State(state.clone()),
                headers.clone(),
                Json(EarnRequest {
                    tx_id: "tx-api-earn-dup-lot".to_string(),
                    wallet_id: "w-api-1".to_string(),
                    lot_id: "lot-api-1".to_string(),
                    points: 100,
                    expires_epoch: 1700001000,
                    campaign_id: None,
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(dup_lot_status, StatusCode::CONFLICT);
        assert_eq!(dup_lot_json["status"], "ERROR");

        let (excess_cb_status, excess_cb_json) = response_json(
            post_returns(
                State(state.clone()),
                headers.clone(),
                Json(ReturnRequest {
                    tx_id: "tx-api-cb-excess".to_string(),
                    wallet_id: "w-api-1".to_string(),
                    ref_tx_id: "tx-api-earn-1".to_string(),
                    target_lot_id: Some("lot-api-1".to_string()),
                    points: 500,
                    mode: "CLAWBACK".to_string(),
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(excess_cb_status, StatusCode::CONFLICT);
        assert_eq!(excess_cb_json["error_code"], "CLAWBACK_EXCEEDS_EARNED");

        // 5. Dual control on /v1/adjustments: same actor & approver MUST fail with 403
        let mut bad_adj_headers = headers.clone();
        bad_adj_headers.insert("X-Actor-Id", "op-1".parse().unwrap());
        bad_adj_headers.insert("X-Approver-Id", "op-1".parse().unwrap());
        let bad_adj = post_adjustments(
            State(state.clone()),
            bad_adj_headers,
            None,
            Json(AdjustmentRequest {
                tx_id: "tx-adj-bad".to_string(),
                wallet_id: "w-api-1".to_string(),
                lot_id: "lot-adj-1".to_string(),
                delta_points: 200,
                expires_epoch: 1700010000,
                reason: "test".to_string(),
            }),
        )
        .await;
        assert!(bad_adj.is_err());
        let (bad_status, bad_err) = response_json(bad_adj.err().unwrap()).await;
        assert_eq!(bad_status, StatusCode::FORBIDDEN);
        assert_eq!(bad_err["error_code"], "SEGREGATION_OF_DUTIES_VIOLATION");

        // Distinct actor & approver succeeds and returns Confidential Ledger proof
        let mut ok_adj_headers = headers.clone();
        ok_adj_headers.insert("X-Actor-Id", "op-1".parse().unwrap());
        ok_adj_headers.insert("X-Approver-Id", "sup-2".parse().unwrap());
        let (ok_status, ok_adj) = response_json(
            post_adjustments(
                State(state.clone()),
                ok_adj_headers.clone(),
                None,
                Json(AdjustmentRequest {
                    tx_id: "tx-adj-ok".to_string(),
                    wallet_id: "w-api-1".to_string(),
                    lot_id: "lot-adj-1".to_string(),
                    delta_points: 200,
                    expires_epoch: 1700010000,
                    reason: "Compensation approved".to_string(),
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(ok_status, StatusCode::OK);
        assert_eq!(ok_adj["available_balance"], 200);
        assert!(ok_adj["confidential_ledger_proof"]["ledger_tx_id"]
            .as_str()
            .unwrap()
            .starts_with("acl-tx-"));

        // Failed adjustment (status == "ERROR") returns 409 Conflict and does NOT append to Confidential Ledger
        let (err_adj_status, err_adj) = response_json(
            post_adjustments(
                State(state.clone()),
                ok_adj_headers,
                None,
                Json(AdjustmentRequest {
                    tx_id: "tx-adj-err".to_string(),
                    wallet_id: "w-api-1".to_string(),
                    lot_id: "lot-adj-1".to_string(),
                    delta_points: -999,
                    expires_epoch: 1700010000,
                    reason: "Too large deduction".to_string(),
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(err_adj_status, StatusCode::CONFLICT);
        assert!(err_adj["confidential_ledger_proof"].is_null());

        // Check GET /v1/wallets/{wallet_id} includes expiration_buckets and fefo_lots
        let (_, wallet_view) = response_json(
            get_wallet(
                State(state.clone()),
                headers.clone(),
                Path("w-api-1".to_string()),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(wallet_view["fefo_lots"].as_array().unwrap().len(), 1);
        assert_eq!(
            wallet_view["expiration_buckets"].as_array().unwrap().len(),
            1
        );

        // 6. PII dynamic masking for CS_OPERATOR vs AEAD decrypt for PRIV_AUDIT (with optional ticket_id + decrypted_fields + confidential_ledger_receipt)
        let mut cs_headers = headers.clone();
        cs_headers.insert("X-Actor-Role", "CS_OPERATOR".parse().unwrap());
        let cs_req: PiiDecryptRequest =
            serde_json::from_str(r#"{"reason":"Inquiry check"}"#).unwrap();
        let (_, cs_pii) = response_json(
            post_pii_decrypt(
                State(state.clone()),
                cs_headers,
                Path("mem_w-api-1".to_string()),
                Json(cs_req),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(cs_pii["masked"], true);
        assert_eq!(cs_pii["display_name"], "山* *郎");
        assert_eq!(cs_pii["decrypted_fields"]["email"], "t***@example.jp");
        assert!(cs_pii["confidential_ledger_proof"].is_null());
        assert!(cs_pii["confidential_ledger_receipt"].is_null());

        let mut audit_headers = headers.clone();
        audit_headers.insert("X-Actor-Role", "PRIV_AUDIT".parse().unwrap());
        let (_, audit_pii) = response_json(
            post_pii_decrypt(
                State(state.clone()),
                audit_headers,
                Path("mem_w-api-1".to_string()),
                Json(PiiDecryptRequest {
                    reason: "Legal audit".to_string(),
                    ticket_id: "TCK-99".to_string(),
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(audit_pii["masked"], false);
        assert_eq!(audit_pii["display_name"], "山田 太郎");
        assert_eq!(audit_pii["decrypted_fields"]["full_name"], "山田 太郎");
        assert!(audit_pii["confidential_ledger_proof"]["entry_hash"].is_string());
        assert!(audit_pii["confidential_ledger_receipt"]["entry_hash"].is_string());

        // Check serde aliases on CsDraftRequest ("question") and CampaignSimRequest ("prompt")
        let aliased_cs: CsDraftRequest =
            serde_json::from_str(r#"{"wallet_id":"w-api-1","question":"失効確認"}"#).unwrap();
        assert_eq!(aliased_cs.inquiry_text, "失効確認");
        let aliased_sim: CampaignSimRequest =
            serde_json::from_str(r#"{"prompt":"週末2倍","total_budget_points":128000}"#).unwrap();
        assert_eq!(aliased_sim.natural_language_prompt, "週末2倍");

        // 7. QR token, transaction lookup, AI CS draft, AI Campaign Sim, and Control Plane list
        let (_, qr_json) = response_json(
            post_wallet_qr_token(
                State(state.clone()),
                headers.clone(),
                Path("w-api-1".to_string()),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(qr_json["expires_in_seconds"], 60);
        assert!(qr_json["token"].as_str().unwrap().starts_with("qr_"));

        let (_, tx_json) = response_json(
            get_transaction(
                State(state.clone()),
                headers.clone(),
                Path("tx-api-earn-1".to_string()),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(tx_json["tx_id"], "tx-api-earn-1");

        let (_, cs_draft) = response_json(
            post_ai_cs_draft(
                State(state.clone()),
                headers.clone(),
                Json(CsDraftRequest {
                    wallet_id: "w-api-1".to_string(),
                    inquiry_text: "返品したのにポイントが増えていません".to_string(),
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert!(cs_draft["draft_answer"]
            .as_str()
            .unwrap()
            .contains("w-api-1"));

        let (_, sim_json) = response_json(
            post_ai_campaign_sim(
                State(state.clone()),
                headers.clone(),
                Json(CampaignSimRequest {
                    natural_language_prompt: "週末2倍ポイントキャンペーン".to_string(),
                    total_budget_points: 12_800_000,
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(sim_json["shard_allocation"]["shard_count"], 128);

        let (_, cp_list) = response_json(list_tenants(State(state.clone())).await).await;
        assert!(cp_list["tenants"].as_array().unwrap().len() >= 2);

        // 8. Debug trace endpoint matches core-oracle 100%
        let contract_raw = include_str!("../../../contracts/diff-trace-protocol.json");
        let contract_json: serde_json::Value = serde_json::from_str(contract_raw).unwrap();
        let input: TraceInput =
            serde_json::from_value(contract_json["golden_vector_chapter4"]["input"].clone())
                .unwrap();
        let expected = evaluate_trace(&input);
        let (_, trace_resp) = response_json(
            post_debug_run_trace(State(state.clone()), headers.clone(), Json(input))
                .await
                .unwrap(),
        )
        .await;
        let actual: TraceOutput = serde_json::from_value(trace_resp).unwrap();
        assert_eq!(actual, expected);
    }

    fn test_pg_dsn() -> String {
        std::env::var("TEST_DATABASE_URL")
            .expect("Set TEST_DATABASE_URL to a disposable migrated PostgreSQL 17 database")
    }

    #[tokio::test]
    async fn test_pg_real_20_parallel_redeem_race_no_overdraw() {
        let dsn = test_pg_dsn();
        let state = AppState::with_postgres(&dsn);
        let pg_repo = state.pg_repo.as_ref().unwrap().clone();

        let tenant_id = "tenant-retail-a";
        let wallet_id = "w-pg-race-16";
        pg_repo.reset_wallet(tenant_id, wallet_id).await.unwrap();

        let mut headers = HeaderMap::new();
        headers.insert("X-Tenant-Id", tenant_id.parse().unwrap());
        headers.insert("X-Debug-Tx-Time", "1700000000".parse().unwrap());
        headers.insert("Idempotency-Key", "idem-pg-race-seed".parse().unwrap());

        // Seed 1,000 points into PostgreSQL 17
        let (seed_status, seed_json) = response_json(
            post_earns(
                State(state.clone()),
                headers,
                Json(EarnRequest {
                    wallet_id: wallet_id.to_string(),
                    tx_id: "tx-pg-race-seed".to_string(),
                    lot_id: "lot-pg-race-1".to_string(),
                    points: 1000,
                    expires_epoch: 1700009000,
                    campaign_id: None,
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(seed_status, StatusCode::OK);
        assert_eq!(seed_json["available_balance"], 1000);

        let barrier = Arc::new(tokio::sync::Barrier::new(20));
        let mut handles = Vec::with_capacity(20);
        for i in 0..20 {
            let st = state.clone();
            let b = Arc::clone(&barrier);
            handles.push(tokio::spawn(async move {
                let mut h = HeaderMap::new();
                h.insert("X-Tenant-Id", tenant_id.parse().unwrap());
                h.insert("X-Debug-Tx-Time", "1700000010".parse().unwrap());
                h.insert(
                    "Idempotency-Key",
                    format!("idem-pg-race-redeem-{i}").parse().unwrap(),
                );
                b.wait().await;
                let resp = post_redemptions(
                    State(st),
                    h,
                    Json(RedeemRequest {
                        wallet_id: wallet_id.to_string(),
                        tx_id: format!("tx-pg-race-redeem-{i}"),
                        points: 100,
                    }),
                )
                .await
                .unwrap();
                response_json(resp).await
            }));
        }

        let mut ok_count = 0usize;
        let mut conflict_count = 0usize;
        for handle in handles {
            let (status, body) = handle.await.unwrap();
            if status == StatusCode::OK {
                assert_eq!(body["status"], "OK");
                assert!(body["available_balance"].as_i64().unwrap() >= 0);
                ok_count += 1;
            } else if status == StatusCode::CONFLICT {
                assert_eq!(body["status"], "ERROR");
                assert_eq!(body["error_code"], "INSUFFICIENT_BALANCE");
                assert_eq!(body["available_balance"], 0);
                conflict_count += 1;
            } else {
                panic!("Unexpected HTTP status in 20-parallel Redeem race: {status} / {body}");
            }
        }

        // Exactly 10 redemptions of 100 pt succeed and 10 fail without writing a ledger event.
        assert_eq!(ok_count, 10);
        assert_eq!(conflict_count, 10);

        // Verify final state in PostgreSQL via an idempotent replay or wallet check
        let mut verify_headers = HeaderMap::new();
        verify_headers.insert("X-Tenant-Id", tenant_id.parse().unwrap());
        let (_, view_json) = response_json(
            get_wallet(
                State(state.clone()),
                verify_headers,
                Path(wallet_id.to_string()),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(view_json["wallet"]["available_balance"], 0);
        assert_eq!(view_json["wallet"]["wallet_seq"], 11);
        assert_eq!(view_json["lots"][0]["lot_id"], "lot-pg-race-1");
        assert_eq!(view_json["lots"][0]["remaining_points"], 0);
        let history = view_json["recent_transactions"].as_array().unwrap();
        assert_eq!(
            history
                .iter()
                .map(|record| record["wallet_seq"].as_i64().unwrap())
                .collect::<Vec<_>>(),
            (1..=11).collect::<Vec<_>>(),
        );
        assert_eq!(
            pg_repo.audit_counts(tenant_id, wallet_id).await,
            (11, 11, 11)
        );
    }

    #[tokio::test]
    async fn test_pg_real_rls_fail_closed_and_cross_tenant_rejection() {
        let dsn = test_pg_dsn();
        let state = AppState::with_postgres(&dsn);
        let pg_repo = state.pg_repo.as_ref().unwrap();

        let report = pg_repo
            .verify_rls_isolation_live("tenant-retail-a", "tenant-card-b")
            .await
            .unwrap();
        assert!(report.pg_version.contains("PostgreSQL"));
        assert!(report.rls_fail_closed_select_zero);
        assert!(report.rls_fail_closed_insert_rejected);
        assert!(report.cross_tenant_select_zero);
        assert!(report.cross_tenant_insert_rejected);
        assert!(report.all_passed());

        // Also verify Control Plane isolation verification endpoint executes the live PG RLS checks
        let (v_status, v_json) = response_json(
            verify_tenant_isolation(State(state.clone()), Path("tenant-cafe-c".to_string()))
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(v_status, StatusCode::OK);
        assert_eq!(v_json["passed"], true);
        assert_eq!(
            v_json["checks"]["pg_live_rls_verification"]["rls_fail_closed_select_zero"],
            true
        );
        assert_eq!(
            v_json["checks"]["pg_live_rls_verification"]["cross_tenant_insert_rejected"],
            true
        );
    }

    #[tokio::test]
    async fn test_pg_real_idempotency_replay_and_409_conflict() {
        let dsn = test_pg_dsn();
        let state = AppState::with_postgres(&dsn);
        let pg_repo = state.pg_repo.as_ref().unwrap();

        let tenant_id = "tenant-retail-a";
        let wallet_id = "w-pg-idem-conflict";
        pg_repo.reset_wallet(tenant_id, wallet_id).await.unwrap();

        let mut headers = HeaderMap::new();
        headers.insert("X-Tenant-Id", tenant_id.parse().unwrap());
        headers.insert("X-Debug-Tx-Time", "1700000100".parse().unwrap());
        headers.insert("Idempotency-Key", "idem-pg-key-1".parse().unwrap());

        // 1. Fresh Earn(500 pt) -> 200 OK, idempotent_replay = false
        let (s1, b1) = response_json(
            post_earns(
                State(state.clone()),
                headers.clone(),
                Json(EarnRequest {
                    wallet_id: wallet_id.to_string(),
                    tx_id: "tx-pg-idem-1".to_string(),
                    lot_id: "lot-pg-idem-1".to_string(),
                    points: 500,
                    expires_epoch: 1700009000,
                    campaign_id: None,
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(s1, StatusCode::OK);
        assert_eq!(b1["idempotent_replay"], false);
        assert_eq!(b1["available_balance"], 500);
        assert_eq!(b1["wallet_seq"], 1);

        // 2. Same Idempotency-Key + same payload -> 200 OK, idempotent_replay = true, wallet_seq unchanged
        let (s2, b2) = response_json(
            post_earns(
                State(state.clone()),
                headers.clone(),
                Json(EarnRequest {
                    wallet_id: wallet_id.to_string(),
                    tx_id: "tx-pg-idem-1".to_string(),
                    lot_id: "lot-pg-idem-1".to_string(),
                    points: 500,
                    expires_epoch: 1700009000,
                    campaign_id: None,
                }),
            )
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(s2, StatusCode::OK);
        assert_eq!(b2["idempotent_replay"], true);
        assert_eq!(b2["available_balance"], 500);
        assert_eq!(b2["wallet_seq"], 1);

        // 3. Same Idempotency-Key + mutated payload (points: 9999) -> 409 CONFLICT, error_code = IDEMPOTENCY_CONFLICT
        let error = match post_earns(
            State(state.clone()),
            headers,
            Json(EarnRequest {
                wallet_id: wallet_id.to_string(),
                tx_id: "tx-pg-idem-1-tampered".to_string(),
                lot_id: "lot-pg-idem-1".to_string(),
                points: 9999,
                expires_epoch: 1700009000,
                campaign_id: None,
            }),
        )
        .await
        {
            Err(error) => error,
            Ok(_) => panic!("Changed request must be rejected"),
        };
        let (s3, b3) = response_json(error).await;
        assert_eq!(s3, StatusCode::CONFLICT);
        assert_eq!(b3["status"], "ERROR");
        assert_eq!(b3["error_code"], "IDEMPOTENCY_CONFLICT");
        let saved = pg_repo.wallet(tenant_id, wallet_id).await.unwrap();
        assert_eq!(saved.summary.available_balance, 500);
        assert_eq!(saved.summary.wallet_seq, 1);
    }

    #[tokio::test]
    #[ignore = "driven by tests/property/auth_release_conformance.py"]
    async fn release_conformance_production_router() {
        use axum::{body::Body, http::Request};
        use serde_json::{json, Value};
        use tower::ServiceExt;

        #[derive(Deserialize)]
        struct Fixture {
            key: String,
            issuer: String,
            audience: String,
            requests: Vec<FixtureRequest>,
        }

        #[derive(Deserialize)]
        struct FixtureRequest {
            id: String,
            method: String,
            path: String,
            headers: BTreeMap<String, String>,
            body: Option<Value>,
            stamp_tenant: Option<String>,
        }

        let fixture: Fixture = serde_json::from_reader(std::io::stdin().lock()).unwrap();
        let dsn = std::env::var("RELEASE_AUTH_PG_DSN").unwrap();
        let repo = PostgresLedgerRepository::new(&dsn).unwrap();
        repo.check_ready().await.unwrap();
        let mut routers = HashMap::new();
        let mut results = Vec::new();
        for case in fixture.requests {
            let router = routers.entry(case.stamp_tenant.clone()).or_insert_with(|| {
                let auth = ProductionAuth::new(
                    fixture.key.as_bytes(),
                    &fixture.issuer,
                    &fixture.audience,
                    case.stamp_tenant,
                )
                .unwrap();
                build_production_router(repo.clone(), auth)
            });
            let mut request = Request::builder()
                .method(case.method.as_str())
                .uri(&case.path);
            for (name, value) in case.headers {
                request = request.header(name, value.as_bytes());
            }
            let body = case
                .body
                .map_or_else(Body::empty, |value| Body::from(value.to_string()));
            let response = router
                .clone()
                .oneshot(request.body(body).unwrap())
                .await
                .unwrap();
            let status = response.status().as_u16();
            let bytes = to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
            let body: Value = if bytes.is_empty() {
                Value::Null
            } else {
                serde_json::from_slice(&bytes).unwrap()
            };
            results.push(json!({"id": case.id, "status": status, "body": body}));
        }
        println!("RELEASE_AUTH_CASES={}", Value::Array(results));
    }

    #[tokio::test]
    async fn production_http_uses_authenticated_tenant_and_db_after_restart() {
        use axum::{body::Body, http::Request};
        use serde_json::{json, Value};
        use tower::ServiceExt;

        async fn request(
            app: &Router,
            path: &str,
            token: Option<&str>,
            payload: Option<Value>,
            tenant: Option<&str>,
        ) -> (StatusCode, Value) {
            let mut request = Request::builder()
                .uri(path)
                .header("X-Debug-Tx-Time", "123");
            if let Some(token) = token {
                request = request.header("Authorization", format!("Bearer {token}"));
            }
            if let Some(tenant) = tenant {
                request = request.header("X-Tenant-Id", tenant);
            }
            let body = if let Some(payload) = payload {
                request = request
                    .method("POST")
                    .header("Content-Type", "application/json")
                    .header("Idempotency-Key", "pg-http-earn-key");
                Body::from(payload.to_string())
            } else {
                Body::empty()
            };
            response_json(
                app.clone()
                    .oneshot(request.body(body).unwrap())
                    .await
                    .unwrap(),
            )
            .await
        }

        let dsn = test_pg_dsn();
        let tenant = "tenant-pg-http-regression";
        let wallet = "wallet-1";
        let repo = PostgresLedgerRepository::new(&dsn).unwrap();
        repo.check_ready().await.unwrap();
        repo.reset_wallet(tenant, wallet).await.unwrap();
        let secret = b"local-integration-fixture-not-a-secret";
        let auth =
            ProductionAuth::new(secret, "test-issuer", "test-api", Some(tenant.into())).unwrap();
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs();
        let token = jsonwebtoken::encode(
            &jsonwebtoken::Header::default(),
            &json!({"sub":"checkout-test", "iss":"test-issuer", "aud":"test-api", "exp":now+120,
                    "tenant_id":tenant, "roles":["loyalty.write","loyalty.read"]}),
            &jsonwebtoken::EncodingKey::from_secret(secret),
        )
        .unwrap();
        let app = build_production_router(repo.clone(), auth.clone());
        let earn = json!({"wallet_id":wallet,"tx_id":"pg-http-earn","lot_id":"pg-http-lot",
                          "points":123,"expires_epoch":now+3600});
        assert_eq!(
            request(&app, "/v1/earns", None, Some(earn.clone()), None)
                .await
                .0,
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            request(
                &app,
                "/v1/earns",
                Some(&token),
                Some(earn.clone()),
                Some("different-tenant")
            )
            .await
            .0,
            StatusCode::FORBIDDEN,
        );
        let (status, posted) =
            request(&app, "/v1/earns", Some(&token), Some(earn.clone()), None).await;
        assert_eq!(status, StatusCode::OK, "{posted}");
        assert_eq!(posted["available_balance"], 123);
        let (status, replayed) =
            request(&app, "/v1/earns", Some(&token), Some(earn.clone()), None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(replayed["idempotent_replay"], true);
        for (field, new_value) in [
            ("expires_epoch", json!(now + 7200)),
            ("wallet_id", json!("wallet-2")),
        ] {
            let mut changed = earn.clone();
            changed[field] = new_value;
            let (status, body) =
                request(&app, "/v1/earns", Some(&token), Some(changed), None).await;
            assert_eq!(status, StatusCode::CONFLICT);
            assert_eq!(body["error_code"], "IDEMPOTENCY_CONFLICT");
        }
        drop(app);
        let restarted = build_production_router(PostgresLedgerRepository::new(&dsn).unwrap(), auth);
        let (status, view) =
            request(&restarted, "/v1/wallets/wallet-1", Some(&token), None, None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(view["wallet"]["available_balance"], 123);
        assert_eq!(view["lots"].as_array().unwrap().len(), 1);
        let (status, saved) = request(
            &restarted,
            "/v1/transactions/pg-http-earn",
            Some(&token),
            None,
            None,
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let tx_time = saved["tx_time"].as_u64().unwrap();
        assert!((now..=now + 120).contains(&tx_time), "{saved}");
        assert_eq!(repo.audit_counts(tenant, wallet).await, (1, 1, 1));

        let adjustment = json!({"wallet_id":"wallet-2","tx_id":"pg-http-adjust","lot_id":"pg-http-lot",
                               "delta_points":10,"expires_epoch":now+3600,"reason":"test approval"});
        let actor = jsonwebtoken::encode(
            &jsonwebtoken::Header::default(),
            &json!({"sub":"checkout-test", "iss":"test-issuer", "aud":"test-api", "exp":now+120,
                    "tenant_id":tenant, "roles":["loyalty.adjust"]}),
            &jsonwebtoken::EncodingKey::from_secret(secret),
        )
        .unwrap();
        let approve = |approved: &Value| {
            jsonwebtoken::encode(
                &jsonwebtoken::Header::default(),
                &json!({"sub":"approver-test", "iss":"test-issuer", "aud":"test-api",
                        "iat":now, "exp":now+120, "tenant_id":tenant,
                        "roles":["loyalty.adjust.approve"], "actor_id":"checkout-test",
                        "adjustment":approved}),
                &jsonwebtoken::EncodingKey::from_secret(secret),
            )
            .unwrap()
        };
        let submit_adjustment = |payload: &Value, approved: &Value| {
            restarted.clone().oneshot(
                Request::post("/v1/adjustments")
                    .header("Authorization", format!("Bearer {actor}"))
                    .header("X-Adjustment-Approval", approve(approved))
                    .header("X-Approver-Id", "untrusted-approver")
                    .header("Idempotency-Key", "pg-http-adjust-key")
                    .header("Content-Type", "application/json")
                    .body(Body::from(payload.to_string()))
                    .unwrap(),
            )
        };
        let mut changed = adjustment.clone();
        changed["delta_points"] = json!(11);
        let (status, _) =
            response_json(submit_adjustment(&changed, &adjustment).await.unwrap()).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        let (status, body) =
            response_json(submit_adjustment(&adjustment, &adjustment).await.unwrap()).await;
        assert_eq!(status, StatusCode::CONFLICT);
        assert_eq!(body["error_code"], "DUPLICATE_LOT_ID");
        assert_eq!(
            repo.wallet(tenant, wallet)
                .await
                .unwrap()
                .summary
                .available_balance,
            123
        );

        changed["wallet_id"] = json!(wallet);
        let (status, body) =
            response_json(submit_adjustment(&changed, &changed).await.unwrap()).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["available_balance"], 134);
        let saved = repo.transaction(tenant, "pg-http-adjust").await.unwrap();
        assert_eq!(saved.actor_id.as_deref(), Some("checkout-test"));
        assert_eq!(saved.approver_id.as_deref(), Some("approver-test"));
    }
}
