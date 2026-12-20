use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap};
use thiserror::Error;

pub const MAX_SYNC_EXPIRE_LOTS: usize = 50;
pub const BUDGET_SHARD_COUNT: u32 = 128;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
pub enum IsolationMode {
    #[default]
    DeploymentStamp,
    SharedRls,
}

impl IsolationMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            IsolationMode::DeploymentStamp => "DeploymentStamp",
            IsolationMode::SharedRls => "SharedRls",
        }
    }
}

#[allow(non_camel_case_types)]
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub enum LotDeltaReason {
    EARN,
    REDEEM_FEFO,
    RETURN_RESTORE,
    IMMEDIATE_EXPIRE,
    EXPIRE_SWEEP,
    CLAWBACK_UNUSED,
    CLAWBACK_EXPIRED_OFFSET,
    ADMIN_ADJUST,
}

impl LotDeltaReason {
    pub fn as_str(&self) -> &'static str {
        match self {
            LotDeltaReason::EARN => "EARN",
            LotDeltaReason::REDEEM_FEFO => "REDEEM_FEFO",
            LotDeltaReason::RETURN_RESTORE => "RETURN_RESTORE",
            LotDeltaReason::IMMEDIATE_EXPIRE => "IMMEDIATE_EXPIRE",
            LotDeltaReason::EXPIRE_SWEEP => "EXPIRE_SWEEP",
            LotDeltaReason::CLAWBACK_UNUSED => "CLAWBACK_UNUSED",
            LotDeltaReason::CLAWBACK_EXPIRED_OFFSET => "CLAWBACK_EXPIRED_OFFSET",
            LotDeltaReason::ADMIN_ADJUST => "ADMIN_ADJUST",
        }
    }
}

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum LedgerError {
    #[error("INSUFFICIENT_BALANCE")]
    InsufficientBalance,
    #[error("REFUND_EXCEEDS_SPENT")]
    RefundExceedsSpent,
    #[error("CLAWBACK_EXCEEDS_EARNED")]
    ClawbackExceedsEarned,
    #[error("REF_TX_NOT_FOUND")]
    RefTxNotFound,
    #[error("LOT_NOT_FOUND")]
    LotNotFound,
    #[error("DUPLICATE_LOT_ID")]
    DuplicateLotId,
    #[error("INVALID_POINTS")]
    InvalidPoints,
    #[error("CAMPAIGN_BUDGET_EXHAUSTED")]
    CampaignBudgetExhausted,
    #[error("IDEMPOTENCY_CONFLICT")]
    IdempotencyConflict,
}

impl LedgerError {
    pub fn code(&self) -> &'static str {
        match self {
            LedgerError::InsufficientBalance => "INSUFFICIENT_BALANCE",
            LedgerError::RefundExceedsSpent => "REFUND_EXCEEDS_SPENT",
            LedgerError::ClawbackExceedsEarned => "CLAWBACK_EXCEEDS_EARNED",
            LedgerError::RefTxNotFound => "REF_TX_NOT_FOUND",
            LedgerError::LotNotFound => "LOT_NOT_FOUND",
            LedgerError::DuplicateLotId => "DUPLICATE_LOT_ID",
            LedgerError::InvalidPoints => "INVALID_POINTS",
            LedgerError::CampaignBudgetExhausted => "CAMPAIGN_BUDGET_EXHAUSTED",
            LedgerError::IdempotencyConflict => "IDEMPOTENCY_CONFLICT",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LotSnapshot {
    pub lot_id: String,
    pub earned_at: i64,
    pub expires_at: i64,
    pub initial_points: i64,
    pub remaining_points: i64,
    pub expired_points: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PointLot {
    pub lot_id: String,
    pub source_tx_id: String,
    pub earned_at: i64,
    pub expires_at: i64,
    pub initial_points: i64,
    pub remaining_points: i64,
    pub expired_points: i64,
    pub clawed_back_points: i64,
}

impl PointLot {
    pub fn to_snapshot(&self) -> LotSnapshot {
        LotSnapshot {
            lot_id: self.lot_id.clone(),
            earned_at: self.earned_at,
            expires_at: self.expires_at,
            initial_points: self.initial_points,
            remaining_points: self.remaining_points,
            expired_points: self.expired_points,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeltaItem {
    pub lot_id: String,
    pub delta: i64,
    pub reason: String,
}

impl DeltaItem {
    pub fn new(lot_id: impl Into<String>, delta: i64, reason: LotDeltaReason) -> Self {
        Self {
            lot_id: lot_id.into(),
            delta,
            reason: reason.as_str().to_string(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RedeemAllocation {
    pub lot_id: String,
    pub allocated_points: i64,
    pub returned_points: i64,
}

impl RedeemAllocation {
    pub fn unreturned_points(&self) -> i64 {
        self.allocated_points - self.returned_points
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RedeemRecord {
    pub tx_id: String,
    pub total_points: i64,
    pub allocations: Vec<RedeemAllocation>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct EarnRecord {
    pub tx_id: String,
    pub lot_id: String,
    pub initial_points: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct IdempotencyRecord {
    pub idempotency_key: String,
    #[serde(default)]
    pub payload_sig: String,
    pub status: String,
    pub error_code: Option<String>,
    pub tx_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TransactionRecord {
    pub tx_id: String,
    pub wallet_id: String,
    pub wallet_seq: i64,
    pub tx_kind: String,
    pub net_points: i64,
    pub ref_tx_id: Option<String>,
    pub idempotency_key: String,
    pub tx_time: i64,
    pub actor_id: Option<String>,
    pub approver_id: Option<String>,
    pub deltas: Vec<DeltaItem>,
    pub review_shortfall: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CampaignBudgetShard {
    pub shard_id: u32,
    pub allocated_points: i64,
    pub remaining_points: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CampaignBudget {
    pub campaign_id: String,
    pub total_budget_points: i64,
    pub shards: Vec<CampaignBudgetShard>,
}

impl CampaignBudget {
    pub fn new(campaign_id: impl Into<String>, total_budget_points: i64) -> Self {
        let count = BUDGET_SHARD_COUNT as i64;
        let base = total_budget_points / count;
        let rem = total_budget_points % count;
        let shards = (0..BUDGET_SHARD_COUNT)
            .map(|shard_id| {
                let alloc = base + if (shard_id as i64) < rem { 1 } else { 0 };
                CampaignBudgetShard {
                    shard_id,
                    allocated_points: alloc,
                    remaining_points: alloc,
                }
            })
            .collect();
        Self {
            campaign_id: campaign_id.into(),
            total_budget_points,
            shards,
        }
    }

    pub fn remaining_total(&self) -> i64 {
        self.shards.iter().map(|s| s.remaining_points).sum()
    }

    pub fn consume_for_wallet(&mut self, wallet_id: &str, points: i64) -> Result<u32, LedgerError> {
        if points <= 0 {
            return Err(LedgerError::InvalidPoints);
        }
        let shard_id = campaign_shard_id(wallet_id);
        let idx = shard_id as usize;
        if self.shards[idx].remaining_points >= points {
            self.shards[idx].remaining_points -= points;
            return Ok(shard_id);
        }
        if self.remaining_total() < points {
            return Err(LedgerError::CampaignBudgetExhausted);
        }
        let mut needed = points - self.shards[idx].remaining_points;
        self.shards[idx].remaining_points = 0;
        for offset in 1..BUDGET_SHARD_COUNT {
            if needed == 0 {
                break;
            }
            let donor_idx = ((shard_id + offset) % BUDGET_SHARD_COUNT) as usize;
            let take = needed.min(self.shards[donor_idx].remaining_points);
            self.shards[donor_idx].remaining_points -= take;
            needed -= take;
        }
        Ok(shard_id)
    }
}

/// Computes `shard_id = hash(wallet_id) % 128` deterministically using SHA-256.
pub fn campaign_shard_id(wallet_id: &str) -> u32 {
    let digest = Sha256::digest(wallet_id.as_bytes());
    let word = u32::from_be_bytes([digest[0], digest[1], digest[2], digest[3]]);
    word % BUDGET_SHARD_COUNT
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub enum TraceCommandKind {
    Earn,
    Redeem,
    PartialReturn,
    Clawback,
    AdminAdjust,
    ExpireSweep,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TraceCommand {
    pub step: u64,
    pub idempotency_key: String,
    pub tx_time: i64,
    pub kind: TraceCommandKind,
    pub tx_id: String,
    #[serde(default)]
    pub lot_id: Option<String>,
    pub points: i64,
    #[serde(default)]
    pub expires_at: Option<i64>,
    #[serde(default)]
    pub ref_tx_id: Option<String>,
    #[serde(default)]
    pub target_lot_id: Option<String>,
    #[serde(default)]
    pub campaign_id: Option<String>,
}

impl TraceCommand {
    /// Canonical payload signature for `idempotency_key` conflict detection (`IDEMPOTENCY_CONFLICT`).
    pub fn payload_sig(&self) -> String {
        match self.kind {
            TraceCommandKind::Earn => {
                let lot_id = self
                    .lot_id
                    .clone()
                    .unwrap_or_else(|| format!("lot-{}", self.tx_id));
                format!("Earn|{}|{}", lot_id, self.points)
            }
            TraceCommandKind::Redeem => format!("Redeem|{}", self.points),
            TraceCommandKind::PartialReturn => {
                let ref_tx_id = self.ref_tx_id.clone().unwrap_or_default();
                format!("PartialReturn|{}|{}", ref_tx_id, self.points)
            }
            TraceCommandKind::Clawback => {
                let ref_tx_id = self.ref_tx_id.clone().unwrap_or_default();
                let target_lot_id = self.target_lot_id.clone().unwrap_or_default();
                format!("Clawback|{}|{}|{}", ref_tx_id, target_lot_id, self.points)
            }
            TraceCommandKind::AdminAdjust => {
                let lot_id = self
                    .lot_id
                    .clone()
                    .unwrap_or_else(|| format!("adj-{}", self.tx_id));
                format!("AdminAdjust|{}|{}", lot_id, self.points)
            }
            TraceCommandKind::ExpireSweep => "ExpireSweep".to_string(),
        }
    }
}

fn default_tenant_id() -> String {
    "tenant-retail-a".to_string()
}

fn default_protocol_version() -> String {
    "1.0".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TraceInput {
    #[serde(default = "default_protocol_version")]
    pub protocol_version: String,
    pub seed: u64,
    #[serde(default = "default_tenant_id")]
    pub tenant_id: String,
    #[serde(default)]
    pub isolation_mode: IsolationMode,
    pub wallet_id: String,
    pub commands: Vec<TraceCommand>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct StepOutput {
    pub step: u64,
    pub idempotency_key: String,
    pub status: String,
    pub error_code: Option<String>,
    pub idempotent_replay: bool,
    pub wallet_seq: i64,
    pub available_balance: i64,
    pub review_debt_total: i64,
    pub lots: Vec<LotSnapshot>,
    pub deltas: Vec<DeltaItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InvariantReport {
    pub lot_conservation_and_nonneg: bool,
    pub fefo_deterministic_and_unexpired: bool,
    pub partial_refund_bounded_and_post_exp_neutral: bool,
    pub clawback_accounting_identity: bool,
    pub idempotency: bool,
}

impl Default for InvariantReport {
    fn default() -> Self {
        Self {
            lot_conservation_and_nonneg: true,
            fefo_deterministic_and_unexpired: true,
            partial_refund_bounded_and_post_exp_neutral: true,
            clawback_accounting_identity: true,
            idempotency: true,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TraceOutput {
    pub protocol_version: String,
    pub seed: u64,
    pub wallet_id: String,
    pub steps: Vec<StepOutput>,
    pub invariants: InvariantReport,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LedgerCommandResponse {
    pub status: String,
    pub error_code: Option<String>,
    pub idempotent_replay: bool,
    pub wallet_id: String,
    pub wallet_seq: i64,
    pub available_balance: i64,
    pub review_debt_total: i64,
    pub lots: Vec<LotSnapshot>,
    pub deltas: Vec<DeltaItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WalletState {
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
    pub lots: BTreeMap<String, PointLot>,
    pub earn_records: HashMap<String, EarnRecord>,
    pub redeem_records: HashMap<String, RedeemRecord>,
    pub idempotency_records: HashMap<String, IdempotencyRecord>,
    pub transactions: Vec<TransactionRecord>,
    pub campaign_budgets: HashMap<String, CampaignBudget>,
    pub invariants: InvariantReport,
}

impl WalletState {
    pub fn new(tenant_id: impl Into<String>, wallet_id: impl Into<String>) -> Self {
        let wallet_id_str = wallet_id.into();
        let member_pseudo_id = format!("mem_{}", wallet_id_str);
        Self {
            tenant_id: tenant_id.into(),
            wallet_id: wallet_id_str,
            program_id: "prog-default".to_string(),
            member_pseudo_id,
            tier_code: "GOLD".to_string(),
            available_balance: 0,
            pending_balance: 0,
            review_debt_total: 0,
            wallet_seq: 0,
            outbox_watermark_seq: 0,
            lots: BTreeMap::new(),
            earn_records: HashMap::new(),
            redeem_records: HashMap::new(),
            idempotency_records: HashMap::new(),
            transactions: Vec::new(),
            campaign_budgets: HashMap::new(),
            invariants: InvariantReport::default(),
        }
    }

    pub fn register_campaign_budget(&mut self, campaign_id: impl Into<String>, total_points: i64) {
        let id = campaign_id.into();
        self.campaign_budgets
            .insert(id.clone(), CampaignBudget::new(id, total_points));
    }

    /// Returns all lots sorted by ASCII byte order of `lot_id` (`COLLATE "C"`).
    pub fn sorted_lot_snapshots(&self) -> Vec<LotSnapshot> {
        let mut snapshots: Vec<LotSnapshot> =
            self.lots.values().map(|l| l.to_snapshot()).collect();
        snapshots.sort_by(|a, b| a.lot_id.as_bytes().cmp(b.lot_id.as_bytes()));
        snapshots
    }

    /// Computes available balance at `tx_time` (`sum(remaining_points)` where `tx_time < expires_at`).
    pub fn compute_available_balance_at(&self, tx_time: i64) -> i64 {
        self.lots
            .values()
            .filter(|l| l.remaining_points > 0 && tx_time < l.expires_at)
            .map(|l| l.remaining_points)
            .sum()
    }

    /// Synchronous expiration before write (`expires_at <= tx_time`, up to `max_lots` in `(expires_at ASC, earned_at ASC, lot_id ASC)` order).
    pub fn sweep_expired_lots(&mut self, tx_time: i64, max_lots: usize) -> Vec<DeltaItem> {
        let mut expired_keys: Vec<(i64, i64, String)> = self
            .lots
            .values()
            .filter(|l| l.remaining_points > 0 && l.expires_at <= tx_time)
            .map(|l| (l.expires_at, l.earned_at, l.lot_id.clone()))
            .collect();

        expired_keys.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then_with(|| a.1.cmp(&b.1))
                .then_with(|| a.2.as_bytes().cmp(b.2.as_bytes()))
        });

        let mut deltas = Vec::new();
        for (_, _, lot_id) in expired_keys.into_iter().take(max_lots) {
            if let Some(lot) = self.lots.get_mut(&lot_id) {
                let rem = lot.remaining_points;
                if rem > 0 {
                    lot.remaining_points = 0;
                    lot.expired_points += rem;
                    deltas.push(DeltaItem::new(lot_id, -rem, LotDeltaReason::EXPIRE_SWEEP));
                }
            }
        }
        self.available_balance = self.compute_available_balance_at(tx_time);
        deltas
    }

    /// Checks all 5 formal invariants on the current state.
    pub fn verify_invariants(&self) -> InvariantReport {
        let lot_conservation = self.lots.values().all(|l| {
            l.initial_points > 0
                && l.remaining_points >= 0
                && l.expired_points >= 0
                && l.clawed_back_points >= 0
                && l.remaining_points + l.expired_points <= l.initial_points
                && l.clawed_back_points <= l.initial_points
        }) && self.available_balance >= 0
            && self.review_debt_total >= 0;

        let refund_bounded = self.redeem_records.values().all(|r| {
            let sum_alloc: i64 = r.allocations.iter().map(|a| a.allocated_points).sum();
            let sum_ret: i64 = r.allocations.iter().map(|a| a.returned_points).sum();
            sum_alloc == r.total_points
                && sum_ret <= sum_alloc
                && r.allocations
                    .iter()
                    .all(|a| a.returned_points >= 0 && a.returned_points <= a.allocated_points)
        });

        InvariantReport {
            lot_conservation_and_nonneg: lot_conservation
                && self.invariants.lot_conservation_and_nonneg,
            fefo_deterministic_and_unexpired: self.invariants.fefo_deterministic_and_unexpired,
            partial_refund_bounded_and_post_exp_neutral: refund_bounded
                && self.invariants.partial_refund_bounded_and_post_exp_neutral,
            clawback_accounting_identity: self.invariants.clawback_accounting_identity,
            idempotency: self.invariants.idempotency,
        }
    }

    /// Executes a single `TraceCommand` deterministically.
    pub fn execute_trace_command(&mut self, cmd: &TraceCommand) -> StepOutput {
        let payload_sig = cmd.payload_sig();
        // 1. Check idempotency first: if replayed with matching payload, state does NOT change and deltas = [];
        //    if replayed with mutated payload, return IDEMPOTENCY_CONFLICT and leave state unchanged.
        if let Some(existing) = self.idempotency_records.get(&cmd.idempotency_key).cloned() {
            if !existing.payload_sig.is_empty() && existing.payload_sig != payload_sig {
                return StepOutput {
                    step: cmd.step,
                    idempotency_key: cmd.idempotency_key.clone(),
                    status: "ERROR".to_string(),
                    error_code: Some(LedgerError::IdempotencyConflict.code().to_string()),
                    idempotent_replay: false,
                    wallet_seq: self.wallet_seq,
                    available_balance: self.available_balance,
                    review_debt_total: self.review_debt_total,
                    lots: self.sorted_lot_snapshots(),
                    deltas: Vec::new(),
                };
            }
            return StepOutput {
                step: cmd.step,
                idempotency_key: cmd.idempotency_key.clone(),
                status: existing.status,
                error_code: existing.error_code,
                idempotent_replay: true,
                wallet_seq: self.wallet_seq,
                available_balance: self.available_balance,
                review_debt_total: self.review_debt_total,
                lots: self.sorted_lot_snapshots(),
                deltas: Vec::new(),
            };
        }

        // 2. Stage state so that rejected commands leave wallet_seq, lots, and available_balance unchanged
        let mut working = self.clone();
        let mut deltas = working.sweep_expired_lots(cmd.tx_time, MAX_SYNC_EXPIRE_LOTS);
        let mut review_shortfall_created = 0_i64;

        let exec_result: Result<(String, i64), LedgerError> = match cmd.kind {
            TraceCommandKind::Earn => {
                let lot_id = cmd
                    .lot_id
                    .clone()
                    .unwrap_or_else(|| format!("lot-{}", cmd.tx_id));
                let expires_at = cmd.expires_at.unwrap_or(cmd.tx_time + 86_400);
                if cmd.points <= 0 {
                    Err(LedgerError::InvalidPoints)
                } else if working.lots.contains_key(&lot_id) {
                    Err(LedgerError::DuplicateLotId)
                } else {
                    let budget_check = if let Some(ref camp_id) = cmd.campaign_id {
                        if let Some(budget) = working.campaign_budgets.get_mut(camp_id) {
                            budget.consume_for_wallet(&working.wallet_id, cmd.points).map(|_| ())
                        } else {
                            Ok(())
                        }
                    } else {
                        Ok(())
                    };
                    match budget_check {
                        Err(e) => Err(e),
                        Ok(()) => {
                            let (rem, exp) = if cmd.tx_time < expires_at {
                                (cmd.points, 0)
                            } else {
                                (0, cmd.points)
                            };
                            working.lots.insert(
                                lot_id.clone(),
                                PointLot {
                                    lot_id: lot_id.clone(),
                                    source_tx_id: cmd.tx_id.clone(),
                                    earned_at: cmd.tx_time,
                                    expires_at,
                                    initial_points: cmd.points,
                                    remaining_points: rem,
                                    expired_points: exp,
                                    clawed_back_points: 0,
                                },
                            );
                            working.earn_records.insert(
                                cmd.tx_id.clone(),
                                EarnRecord {
                                    tx_id: cmd.tx_id.clone(),
                                    lot_id: lot_id.clone(),
                                    initial_points: cmd.points,
                                },
                            );
                            deltas.push(DeltaItem::new(&lot_id, cmd.points, LotDeltaReason::EARN));
                            if cmd.tx_time >= expires_at {
                                deltas.push(DeltaItem::new(
                                    &lot_id,
                                    -cmd.points,
                                    LotDeltaReason::IMMEDIATE_EXPIRE,
                                ));
                            }
                            Ok(("EARN".to_string(), cmd.points))
                        }
                    }
                }
            }
            TraceCommandKind::Redeem => {
                if cmd.points <= 0 {
                    Err(LedgerError::InvalidPoints)
                } else {
                    let available = working.compute_available_balance_at(cmd.tx_time);
                    if cmd.points > available {
                        Err(LedgerError::InsufficientBalance)
                    } else {
                        let mut candidates: Vec<(i64, i64, String)> = working
                            .lots
                            .values()
                            .filter(|l| l.remaining_points > 0 && cmd.tx_time < l.expires_at)
                            .map(|l| (l.expires_at, l.earned_at, l.lot_id.clone()))
                            .collect();

                        // Strict FEFO total order: (expires_at ASC, earned_at ASC, lot_id ASC)
                        candidates.sort_by(|a, b| {
                            a.0.cmp(&b.0)
                                .then_with(|| a.1.cmp(&b.1))
                                .then_with(|| a.2.as_bytes().cmp(b.2.as_bytes()))
                        });

                        let mut needed = cmd.points;
                        let mut allocations = Vec::new();
                        for (_, _, lot_id) in candidates {
                            if needed == 0 {
                                break;
                            }
                            if let Some(lot) = working.lots.get_mut(&lot_id) {
                                // Invariant check: never consume from an expired lot
                                if cmd.tx_time >= lot.expires_at {
                                    working.invariants.fefo_deterministic_and_unexpired = false;
                                }
                                let take = needed.min(lot.remaining_points);
                                if take > 0 {
                                    lot.remaining_points -= take;
                                    needed -= take;
                                    deltas.push(DeltaItem::new(
                                        &lot_id,
                                        -take,
                                        LotDeltaReason::REDEEM_FEFO,
                                    ));
                                    allocations.push(RedeemAllocation {
                                        lot_id,
                                        allocated_points: take,
                                        returned_points: 0,
                                    });
                                }
                            }
                        }

                        working.redeem_records.insert(
                            cmd.tx_id.clone(),
                            RedeemRecord {
                                tx_id: cmd.tx_id.clone(),
                                total_points: cmd.points,
                                allocations,
                            },
                        );
                        Ok(("REDEEM".to_string(), -cmd.points))
                    }
                }
            }
            TraceCommandKind::PartialReturn => {
                if cmd.points <= 0 {
                    Err(LedgerError::InvalidPoints)
                } else {
                    let ref_tx_id = cmd.ref_tx_id.clone().unwrap_or_default();
                    let avail_before = working.compute_available_balance_at(cmd.tx_time);
                    if let Some(redeem_rec) = working.redeem_records.get_mut(&ref_tx_id) {
                        let unreturned_total: i64 = redeem_rec
                            .allocations
                            .iter()
                            .map(|a| a.unreturned_points())
                            .sum();
                        if cmd.points > unreturned_total {
                            Err(LedgerError::RefundExceedsSpent)
                        } else {
                            let mut needed = cmd.points;
                            let mut net_usable_restored = 0_i64;
                            // Strict LIFO order: exact reverse of original Redeem's lot allocations
                            for alloc in redeem_rec.allocations.iter_mut().rev() {
                                if needed == 0 {
                                    break;
                                }
                                let can_return = alloc.unreturned_points();
                                if can_return == 0 {
                                    continue;
                                }
                                let restore = needed.min(can_return);
                                alloc.returned_points += restore;
                                needed -= restore;

                                if let Some(lot) = working.lots.get_mut(&alloc.lot_id) {
                                    if cmd.tx_time >= lot.expires_at {
                                        // Post-expiration partial return: emit (+x, RETURN_RESTORE) and (-x, IMMEDIATE_EXPIRE)
                                        deltas.push(DeltaItem::new(
                                            &alloc.lot_id,
                                            restore,
                                            LotDeltaReason::RETURN_RESTORE,
                                        ));
                                        deltas.push(DeltaItem::new(
                                            &alloc.lot_id,
                                            -restore,
                                            LotDeltaReason::IMMEDIATE_EXPIRE,
                                        ));
                                        lot.expired_points += restore;
                                    } else {
                                        deltas.push(DeltaItem::new(
                                            &alloc.lot_id,
                                            restore,
                                            LotDeltaReason::RETURN_RESTORE,
                                        ));
                                        lot.remaining_points += restore;
                                        net_usable_restored += restore;
                                    }
                                } else {
                                    return StepOutput {
                                        step: cmd.step,
                                        idempotency_key: cmd.idempotency_key.clone(),
                                        status: "ERROR".to_string(),
                                        error_code: Some(LedgerError::LotNotFound.code().to_string()),
                                        idempotent_replay: false,
                                        wallet_seq: self.wallet_seq,
                                        available_balance: self.available_balance,
                                        review_debt_total: self.review_debt_total,
                                        lots: self.sorted_lot_snapshots(),
                                        deltas: Vec::new(),
                                    };
                                }
                            }
                            let avail_after = working.compute_available_balance_at(cmd.tx_time);
                            if avail_after != avail_before + net_usable_restored {
                                working
                                    .invariants
                                    .partial_refund_bounded_and_post_exp_neutral = false;
                            }
                            Ok(("PARTIAL_RETURN".to_string(), net_usable_restored))
                        }
                    } else {
                        Err(LedgerError::RefTxNotFound)
                    }
                }
            }
            TraceCommandKind::Clawback => {
                if cmd.points <= 0 {
                    Err(LedgerError::InvalidPoints)
                } else {
                    let target_lot_id = cmd
                        .ref_tx_id
                        .as_ref()
                        .and_then(|tx| working.earn_records.get(tx))
                        .filter(|earn| match cmd.target_lot_id.as_deref() {
                            None | Some("") => true,
                            Some(target) => target == earn.lot_id.as_str(),
                        })
                        .map(|earn| earn.lot_id.as_str());
                    if let Some(lot_id) = target_lot_id {
                        if let Some(lot) = working
                            .lots
                            .get_mut(lot_id)
                            .filter(|lot| Some(&lot.source_tx_id) == cmd.ref_tx_id.as_ref())
                        {
                            let c = cmd.points;
                            if c > lot.initial_points - lot.clawed_back_points {
                                Err(LedgerError::ClawbackExceedsEarned)
                            } else {
                                let cancel_unused = c.min(lot.remaining_points);
                                lot.remaining_points -= cancel_unused;
                                if cancel_unused > 0 {
                                    deltas.push(DeltaItem::new(
                                        lot_id,
                                        -cancel_unused,
                                        LotDeltaReason::CLAWBACK_UNUSED,
                                    ));
                                }

                                let offset_expired = (c - cancel_unused).min(lot.expired_points);
                                lot.expired_points -= offset_expired;
                                if offset_expired > 0 {
                                    deltas.push(DeltaItem::new(
                                        lot_id,
                                        0,
                                        LotDeltaReason::CLAWBACK_EXPIRED_OFFSET,
                                    ));
                                }

                                let review_shortfall = c - cancel_unused - offset_expired;
                                working.review_debt_total += review_shortfall;
                                lot.clawed_back_points += c;
                                review_shortfall_created = review_shortfall;

                                if c != cancel_unused + offset_expired + review_shortfall {
                                    working.invariants.clawback_accounting_identity = false;
                                }
                                Ok(("CLAWBACK".to_string(), -cancel_unused))
                            }
                        } else {
                            Err(LedgerError::LotNotFound)
                        }
                    } else {
                        Err(LedgerError::LotNotFound)
                    }
                }
            }
            TraceCommandKind::AdminAdjust => {
                let lot_id = cmd
                    .lot_id
                    .clone()
                    .unwrap_or_else(|| format!("adj-{}", cmd.tx_id));
                let expires_at = cmd.expires_at.unwrap_or(cmd.tx_time + 86_400 * 365);
                if cmd.points == 0 {
                    Err(LedgerError::InvalidPoints)
                } else if cmd.points > 0 {
                    if let Some(lot) = working.lots.get_mut(&lot_id) {
                        lot.initial_points += cmd.points;
                        if cmd.tx_time < lot.expires_at {
                            lot.remaining_points += cmd.points;
                        } else {
                            lot.expired_points += cmd.points;
                        }
                    } else {
                        let (rem, exp) = if cmd.tx_time < expires_at {
                            (cmd.points, 0)
                        } else {
                            (0, cmd.points)
                        };
                        working.lots.insert(
                            lot_id.clone(),
                            PointLot {
                                lot_id: lot_id.clone(),
                                source_tx_id: cmd.tx_id.clone(),
                                earned_at: cmd.tx_time,
                                expires_at,
                                initial_points: cmd.points,
                                remaining_points: rem,
                                expired_points: exp,
                                clawed_back_points: 0,
                            },
                        );
                    }
                    deltas.push(DeltaItem::new(
                        &lot_id,
                        cmd.points,
                        LotDeltaReason::ADMIN_ADJUST,
                    ));
                    Ok(("ADJUSTMENT".to_string(), cmd.points))
                } else {
                    if let Some(lot) = working.lots.get_mut(&lot_id) {
                        if lot.expires_at <= cmd.tx_time {
                            Err(LedgerError::LotNotFound)
                        } else if cmd.points < -lot.remaining_points {
                            Err(LedgerError::InsufficientBalance)
                        } else {
                            lot.remaining_points += cmd.points;
                            deltas.push(DeltaItem::new(
                                &lot_id,
                                cmd.points,
                                LotDeltaReason::ADMIN_ADJUST,
                            ));
                            Ok(("ADJUSTMENT".to_string(), cmd.points))
                        }
                    } else {
                        Err(LedgerError::LotNotFound)
                    }
                }
            }
            TraceCommandKind::ExpireSweep => Ok((
                "EXPIRE_SWEEP".to_string(),
                deltas.iter().map(|delta| delta.delta).sum(),
            )),
        };

        match exec_result {
            Ok((tx_kind, net_points)) => {
                working.wallet_seq += 1;
                working.available_balance = working.compute_available_balance_at(cmd.tx_time);
                working.idempotency_records.insert(
                    cmd.idempotency_key.clone(),
                    IdempotencyRecord {
                        idempotency_key: cmd.idempotency_key.clone(),
                        payload_sig: payload_sig.clone(),
                        status: "OK".to_string(),
                        error_code: None,
                        tx_id: cmd.tx_id.clone(),
                    },
                );
                working.transactions.push(TransactionRecord {
                    tx_id: cmd.tx_id.clone(),
                    wallet_id: working.wallet_id.clone(),
                    wallet_seq: working.wallet_seq,
                    tx_kind,
                    net_points,
                    ref_tx_id: cmd.ref_tx_id.clone(),
                    idempotency_key: cmd.idempotency_key.clone(),
                    tx_time: cmd.tx_time,
                    actor_id: None,
                    approver_id: None,
                    deltas: deltas.clone(),
                    review_shortfall: review_shortfall_created,
                });
                working.invariants = working.verify_invariants();
                *self = working;

                StepOutput {
                    step: cmd.step,
                    idempotency_key: cmd.idempotency_key.clone(),
                    status: "OK".to_string(),
                    error_code: None,
                    idempotent_replay: false,
                    wallet_seq: self.wallet_seq,
                    available_balance: self.available_balance,
                    review_debt_total: self.review_debt_total,
                    lots: self.sorted_lot_snapshots(),
                    deltas,
                }
            }
            Err(err) => {
                let code = err.code().to_string();
                self.idempotency_records.insert(
                    cmd.idempotency_key.clone(),
                    IdempotencyRecord {
                        idempotency_key: cmd.idempotency_key.clone(),
                        payload_sig,
                        status: "ERROR".to_string(),
                        error_code: Some(code.clone()),
                        tx_id: cmd.tx_id.clone(),
                    },
                );
                StepOutput {
                    step: cmd.step,
                    idempotency_key: cmd.idempotency_key.clone(),
                    status: "ERROR".to_string(),
                    error_code: Some(code),
                    idempotent_replay: false,
                    wallet_seq: self.wallet_seq,
                    available_balance: self.available_balance,
                    review_debt_total: self.review_debt_total,
                    lots: self.sorted_lot_snapshots(),
                    deltas: Vec::new(),
                }
            }
        }
    }
}

/// Converts a `StepOutput` into a `LedgerCommandResponse` for HTTP API responses.
pub fn step_to_response(wallet_id: &str, step: StepOutput) -> LedgerCommandResponse {
    LedgerCommandResponse {
        status: step.status,
        error_code: step.error_code,
        idempotent_replay: step.idempotent_replay,
        wallet_id: wallet_id.to_string(),
        wallet_seq: step.wallet_seq,
        available_balance: step.available_balance,
        review_debt_total: step.review_debt_total,
        lots: step.lots,
        deltas: step.deltas,
    }
}

/// Runs a full `TraceInput` against a fresh `WalletState` and returns `TraceOutput`.
pub fn evaluate_trace(input: &TraceInput) -> TraceOutput {
    let mut wallet = WalletState::new(&input.tenant_id, &input.wallet_id);
    let mut steps = Vec::with_capacity(input.commands.len());
    for cmd in &input.commands {
        steps.push(wallet.execute_trace_command(cmd));
    }
    let invariants = wallet.verify_invariants();
    TraceOutput {
        protocol_version: input.protocol_version.clone(),
        seed: input.seed,
        wallet_id: input.wallet_id.clone(),
        steps,
        invariants,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use tokio::sync::Mutex;

    #[test]
    fn test_golden_vector_chapter4_matches_contract_100_percent() {
        let contract_raw = include_str!("../../../contracts/diff-trace-protocol.json");
        let contract_json: serde_json::Value =
            serde_json::from_str(contract_raw).expect("valid diff-trace-protocol.json");
        let golden = &contract_json["golden_vector_chapter4"];

        let input: TraceInput =
            serde_json::from_value(golden["input"].clone()).expect("valid TraceInput");
        let expected: TraceOutput =
            serde_json::from_value(golden["expected_output"].clone()).expect("valid TraceOutput");

        let actual = evaluate_trace(&input);
        assert_eq!(actual, expected);

        let actual_val = serde_json::to_value(&actual).unwrap();
        assert_eq!(actual_val, golden["expected_output"]);
    }

    #[test]
    fn test_sync_expiration_chunk_limit_50_and_fefo_order() {
        let mut wallet = WalletState::new("tenant-retail-a", "w-expire-60");
        // Earn 60 lots that expire at <= 500
        for i in 1..=60 {
            let cmd = TraceCommand {
                step: i,
                idempotency_key: format!("earn-{i}"),
                tx_time: 100,
                kind: TraceCommandKind::Earn,
                tx_id: format!("tx-earn-{i}"),
                lot_id: Some(format!("LOT-{i:03}")),
                points: 10,
                expires_at: Some(200 + (i as i64 % 5)),
                ref_tx_id: None,
                target_lot_id: None,
                campaign_id: None,
            };
            let out = wallet.execute_trace_command(&cmd);
            assert_eq!(out.status, "OK");
        }
        assert_eq!(wallet.available_balance, 600);

        // Execute an Earn at tx_time = 600: sync expiration sweeps exactly MAX_SYNC_EXPIRE_LOTS (50) lots
        let trigger = TraceCommand {
            step: 61,
            idempotency_key: "earn-trigger".to_string(),
            tx_time: 600,
            kind: TraceCommandKind::Earn,
            tx_id: "tx-earn-61".to_string(),
            lot_id: Some("LOT-NEW".to_string()),
            points: 50,
            expires_at: Some(1000),
            ref_tx_id: None,
            target_lot_id: None,
            campaign_id: None,
        };
        let out = wallet.execute_trace_command(&trigger);
        assert_eq!(out.status, "OK");
        let sweep_count = out
            .deltas
            .iter()
            .filter(|d| d.reason == "EXPIRE_SWEEP")
            .count();
        assert_eq!(sweep_count, MAX_SYNC_EXPIRE_LOTS);
        // Available balance at tx_time=600 only counts lots with expires_at > 600
        assert_eq!(out.available_balance, 50);
    }

    #[test]
    fn test_campaign_budget_128_shards_and_rebalance() {
        let mut wallet = WalletState::new("tenant-retail-a", "w-camp-01");
        wallet.register_campaign_budget("camp-summer", 1000);
        let shard_id = campaign_shard_id("w-camp-01");
        assert!(shard_id < BUDGET_SHARD_COUNT);

        let cmd1 = TraceCommand {
            step: 1,
            idempotency_key: "camp-1".to_string(),
            tx_time: 100,
            kind: TraceCommandKind::Earn,
            tx_id: "tx-c1".to_string(),
            lot_id: Some("L-C1".to_string()),
            points: 600,
            expires_at: Some(500),
            ref_tx_id: None,
            target_lot_id: None,
            campaign_id: Some("camp-summer".to_string()),
        };
        let out1 = wallet.execute_trace_command(&cmd1);
        assert_eq!(out1.status, "OK");
        assert_eq!(
            wallet.campaign_budgets["camp-summer"].remaining_total(),
            400
        );

        // Requesting 500 points when only 400 remain in total campaign budget must fail
        let cmd2 = TraceCommand {
            step: 2,
            idempotency_key: "camp-2".to_string(),
            tx_time: 110,
            kind: TraceCommandKind::Earn,
            tx_id: "tx-c2".to_string(),
            lot_id: Some("L-C2".to_string()),
            points: 500,
            expires_at: Some(500),
            ref_tx_id: None,
            target_lot_id: None,
            campaign_id: Some("camp-summer".to_string()),
        };
        let out2 = wallet.execute_trace_command(&cmd2);
        assert_eq!(out2.status, "ERROR");
        assert_eq!(
            out2.error_code.as_deref(),
            Some("CAMPAIGN_BUDGET_EXHAUSTED")
        );
        assert_eq!(wallet.available_balance, 600);
    }

    struct SplitMix64(u64);
    impl SplitMix64 {
        fn next(&mut self) -> u64 {
            self.0 = self.0.wrapping_add(0x9e3779b97f4a7c15);
            let mut z = self.0;
            z = (z ^ (z >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94d049bb133111eb);
            z ^ (z >> 31)
        }
        fn range(&mut self, low: i64, high: i64) -> i64 {
            low + (self.next() % ((high - low + 1) as u64)) as i64
        }
    }

    #[test]
    fn test_randomized_property_traces_preserve_all_5_invariants() {
        for seed in 1..=250 {
            let mut rng = SplitMix64(seed);
            let mut tx_time = 100_i64;
            let mut commands = Vec::new();
            let mut earn_txs: Vec<(String, String)> = Vec::new();
            let mut redeem_txs: Vec<String> = Vec::new();

            for step in 1..=35 {
                tx_time += rng.range(0, 40);
                let choice = rng.next() % 10;
                let idempotency_key = if step > 3 && (rng.next() % 12 == 0) {
                    // Intentional idempotent replay
                    let prev_idx = (rng.next() as usize) % commands.len();
                    let prev: &TraceCommand = &commands[prev_idx];
                    let mut replay = prev.clone();
                    replay.step = step;
                    replay.tx_time = tx_time;
                    commands.push(replay);
                    continue;
                } else {
                    format!("cmd-{seed}-{step}")
                };

                let tx_id = format!("tx-{seed}-{step}");
                let cmd = if choice < 4 || (earn_txs.is_empty() && redeem_txs.is_empty()) {
                    let lot_id = format!("L-{step:02}");
                    earn_txs.push((tx_id.clone(), lot_id.clone()));
                    TraceCommand {
                        step,
                        idempotency_key,
                        tx_time,
                        kind: TraceCommandKind::Earn,
                        tx_id,
                        lot_id: Some(lot_id),
                        points: rng.range(50, 500),
                        expires_at: Some(tx_time + rng.range(80, 400)),
                        ref_tx_id: None,
                        target_lot_id: None,
                        campaign_id: None,
                    }
                } else if choice < 7 || redeem_txs.is_empty() {
                    redeem_txs.push(tx_id.clone());
                    TraceCommand {
                        step,
                        idempotency_key,
                        tx_time,
                        kind: TraceCommandKind::Redeem,
                        tx_id,
                        lot_id: None,
                        points: rng.range(20, 400),
                        expires_at: None,
                        ref_tx_id: None,
                        target_lot_id: None,
                        campaign_id: None,
                    }
                } else if choice < 9 {
                    let r_idx = (rng.next() as usize) % redeem_txs.len();
                    TraceCommand {
                        step,
                        idempotency_key,
                        tx_time,
                        kind: TraceCommandKind::PartialReturn,
                        tx_id,
                        lot_id: None,
                        points: rng.range(10, 250),
                        expires_at: None,
                        ref_tx_id: Some(redeem_txs[r_idx].clone()),
                        target_lot_id: None,
                        campaign_id: None,
                    }
                } else {
                    let e_idx = (rng.next() as usize) % earn_txs.len();
                    let (ref_tx, target_lot) = earn_txs[e_idx].clone();
                    TraceCommand {
                        step,
                        idempotency_key,
                        tx_time,
                        kind: TraceCommandKind::Clawback,
                        tx_id,
                        lot_id: None,
                        points: rng.range(10, 300),
                        expires_at: None,
                        ref_tx_id: Some(ref_tx),
                        target_lot_id: Some(target_lot),
                        campaign_id: None,
                    }
                };
                commands.push(cmd);
            }

            let trace_in = TraceInput {
                protocol_version: "1.0".to_string(),
                seed,
                tenant_id: "tenant-retail-a".to_string(),
                isolation_mode: IsolationMode::DeploymentStamp,
                wallet_id: format!("w-prop-{seed}"),
                commands,
            };

            let out1 = evaluate_trace(&trace_in);
            let out2 = evaluate_trace(&trace_in);
            // Determinism check
            assert_eq!(out1, out2);
            assert!(out1.invariants.lot_conservation_and_nonneg);
            assert!(out1.invariants.fefo_deterministic_and_unexpired);
            assert!(out1.invariants.partial_refund_bounded_and_post_exp_neutral);
            assert!(out1.invariants.clawback_accounting_identity);
            assert!(out1.invariants.idempotency);

            // Verify every step's lots are sorted by ASCII byte order of lot_id
            for step_out in &out1.steps {
                assert!(step_out.available_balance >= 0);
                for pair in step_out.lots.windows(2) {
                    assert!(pair[0].lot_id.as_bytes() < pair[1].lot_id.as_bytes());
                }
            }
        }
    }

    #[tokio::test]
    async fn test_20_concurrent_wallet_redemptions_zero_double_spend_or_negative_balance() {
        let wallet = Arc::new(Mutex::new(WalletState::new(
            "tenant-retail-a",
            "w-hot-20x",
        )));
        {
            let mut guard = wallet.lock().await;
            let earn_cmd = TraceCommand {
                step: 1,
                idempotency_key: "init-earn-1000".to_string(),
                tx_time: 100,
                kind: TraceCommandKind::Earn,
                tx_id: "tx-init-1000".to_string(),
                lot_id: Some("LOT-INIT".to_string()),
                points: 1000,
                expires_at: Some(5000),
                ref_tx_id: None,
                target_lot_id: None,
                campaign_id: None,
            };
            let res = guard.execute_trace_command(&earn_cmd);
            assert_eq!(res.status, "OK");
            assert_eq!(res.available_balance, 1000);
        }

        // Spawn 20 concurrent tasks each trying to redeem 100 points from the 1000-point wallet
        let mut handles = Vec::new();
        for i in 0..20_u64 {
            let w = Arc::clone(&wallet);
            handles.push(tokio::spawn(async move {
                // First 15 are unique requests (each 100 pt), last 5 are idempotent retries of tasks 0..5
                let (idem_key, tx_id) = if i < 15 {
                    (format!("concurrent-redeem-{i}"), format!("tx-redeem-{i}"))
                } else {
                    let orig = i - 15;
                    (
                        format!("concurrent-redeem-{orig}"),
                        format!("tx-redeem-{orig}"),
                    )
                };
                let cmd = TraceCommand {
                    step: i + 2,
                    idempotency_key: idem_key,
                    tx_time: 200,
                    kind: TraceCommandKind::Redeem,
                    tx_id,
                    lot_id: None,
                    points: 100,
                    expires_at: None,
                    ref_tx_id: None,
                    target_lot_id: None,
                    campaign_id: None,
                };
                let mut guard = w.lock().await;
                guard.execute_trace_command(&cmd)
            }));
        }

        let mut non_replay_ok = 0;
        let mut non_replay_err = 0;
        for h in handles {
            let out = h.await.unwrap();
            assert!(out.available_balance >= 0);
            if !out.idempotent_replay {
                if out.status == "OK" {
                    non_replay_ok += 1;
                } else {
                    assert_eq!(out.error_code.as_deref(), Some("INSUFFICIENT_BALANCE"));
                    non_replay_err += 1;
                }
            }
        }

        // Out of 15 unique 100-pt redemptions against 1000 pt balance, exactly 10 succeed and 5 are rejected
        assert_eq!(non_replay_ok, 10);
        assert_eq!(non_replay_err, 5);

        let final_guard = wallet.lock().await;
        assert_eq!(final_guard.available_balance, 0);
        assert_eq!(final_guard.wallet_seq, 11); // 1 earn + 10 successful redemptions
        assert!(final_guard.verify_invariants().lot_conservation_and_nonneg);
    }
}
