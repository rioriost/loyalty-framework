use loyalty_core::{DeltaItem, WalletState, MAX_SYNC_EXPIRE_LOTS};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, VecDeque};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct OutboxEvent {
    pub tenant_id: String,
    pub event_id: String,
    pub wallet_id: String,
    pub wallet_seq: i64,
    pub event_type: String,
    pub payload_json: serde_json::Value,
    pub published_at: Option<i64>,
    pub suppressed_by_watermark: bool,
    pub lease_owner: Option<String>,
    pub lease_until: Option<i64>,
    pub retry_count: u32,
}

impl OutboxEvent {
    pub fn new(
        tenant_id: impl Into<String>,
        event_id: impl Into<String>,
        wallet_id: impl Into<String>,
        wallet_seq: i64,
        event_type: impl Into<String>,
        payload_json: serde_json::Value,
    ) -> Self {
        Self {
            tenant_id: tenant_id.into(),
            event_id: event_id.into(),
            wallet_id: wallet_id.into(),
            wallet_seq,
            event_type: event_type.into(),
            payload_json,
            published_at: None,
            suppressed_by_watermark: false,
            lease_owner: None,
            lease_until: None,
            retry_count: 0,
        }
    }
}

/// Fair-Queuing Outbox Publisher that:
/// 1. Suppresses historical migrated events where `wallet_seq <= wallet.outbox_watermark_seq`
/// 2. Polls tenants in round-robin (Fair Queuing) so one high-volume campaign tenant cannot starve others
/// 3. Uses time-bounded leases (`lease_owner`, `lease_until`) and automatically recovers expired leases
#[derive(Debug, Default)]
pub struct FairQueuingOutboxWorker {
    pub events: BTreeMap<String, OutboxEvent>,
    pub wallet_watermarks: HashMap<(String, String), i64>,
    pub delivered_log: Vec<OutboxEvent>,
}

impl FairQueuingOutboxWorker {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn set_wallet_watermark(
        &mut self,
        tenant_id: impl Into<String>,
        wallet_id: impl Into<String>,
        watermark_seq: i64,
    ) {
        self.wallet_watermarks
            .insert((tenant_id.into(), wallet_id.into()), watermark_seq);
    }

    pub fn enqueue(&mut self, event: OutboxEvent) {
        self.events.insert(event.event_id.clone(), event);
    }

    /// Suppresses migrated historical events (`wallet_seq <= outbox_watermark_seq`) and leases up to
    /// `max_batch` eligible events using round-robin Fair Queuing across tenants.
    pub fn acquire_fair_batch(
        &mut self,
        worker_id: &str,
        now_epoch: i64,
        lease_duration_secs: i64,
        max_batch: usize,
    ) -> Vec<OutboxEvent> {
        let mut per_tenant_queues: BTreeMap<String, VecDeque<String>> = BTreeMap::new();

        // First pass: suppress events at or below watermark and collect available events sorted by (wallet_seq, event_id)
        let mut candidates: Vec<(String, i64, String)> = Vec::new();
        for event in self.events.values_mut() {
            if event.published_at.is_some() || event.suppressed_by_watermark {
                continue;
            }
            let watermark = self
                .wallet_watermarks
                .get(&(event.tenant_id.clone(), event.wallet_id.clone()))
                .copied()
                .unwrap_or(0);
            if event.wallet_seq <= watermark {
                event.suppressed_by_watermark = true;
                continue;
            }
            let lease_expired = match event.lease_until {
                None => true,
                Some(until) => now_epoch >= until,
            };
            if lease_expired {
                candidates.push((
                    event.tenant_id.clone(),
                    event.wallet_seq,
                    event.event_id.clone(),
                ));
            }
        }

        candidates.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then_with(|| a.1.cmp(&b.1))
                .then_with(|| a.2.cmp(&b.2))
        });

        for (tenant_id, _, event_id) in candidates {
            per_tenant_queues
                .entry(tenant_id)
                .or_default()
                .push_back(event_id);
        }

        // Round-robin across tenants for Fair Queuing
        let mut leased = Vec::new();
        let tenant_keys: Vec<String> = per_tenant_queues.keys().cloned().collect();
        if tenant_keys.is_empty() {
            return leased;
        }

        let mut progress = true;
        while leased.len() < max_batch && progress {
            progress = false;
            for tid in &tenant_keys {
                if leased.len() >= max_batch {
                    break;
                }
                if let Some(queue) = per_tenant_queues.get_mut(tid) {
                    if let Some(event_id) = queue.pop_front() {
                        if let Some(ev) = self.events.get_mut(&event_id) {
                            if ev.lease_owner.is_some() {
                                ev.retry_count += 1;
                            }
                            ev.lease_owner = Some(worker_id.to_string());
                            ev.lease_until = Some(now_epoch + lease_duration_secs);
                            leased.push(ev.clone());
                            progress = true;
                        }
                    }
                }
            }
        }

        leased
    }

    /// Marks a leased event as published once external delivery succeeds.
    pub fn complete_delivery(
        &mut self,
        worker_id: &str,
        event_id: &str,
        now_epoch: i64,
    ) -> bool {
        if let Some(ev) = self.events.get_mut(event_id) {
            if ev.lease_owner.as_deref() == Some(worker_id)
                && ev.published_at.is_none()
                && !ev.suppressed_by_watermark
            {
                ev.published_at = Some(now_epoch);
                ev.lease_owner = None;
                ev.lease_until = None;
                self.delivered_log.push(ev.clone());
                return true;
            }
        }
        false
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ExpirationSweepReport {
    pub tenant_id: String,
    pub wallet_id: String,
    pub jitter_delay_ms: u64,
    pub expired_lots_count: usize,
    pub expired_points_total: i64,
    pub has_more_expired_lots: bool,
    pub deltas: Vec<DeltaItem>,
}

/// Computes deterministic jitter (`0..max_jitter_ms`) per `(tenant_id, wallet_id, now_epoch)`
/// to prevent month-end expiration thundering herds.
pub fn compute_sweep_jitter_ms(
    tenant_id: &str,
    wallet_id: &str,
    now_epoch: i64,
    max_jitter_ms: u64,
) -> u64 {
    if max_jitter_ms == 0 {
        return 0;
    }
    let payload = format!("{tenant_id}|{wallet_id}|{now_epoch}");
    let digest = Sha256::digest(payload.as_bytes());
    let val = u64::from_be_bytes([
        digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
    ]);
    val % max_jitter_ms
}

/// Sweeps up to `MAX_SYNC_EXPIRE_LOTS` (50) expired lots from a wallet at `now_epoch`.
pub fn sweep_wallet_expiration_chunk(
    wallet: &mut WalletState,
    now_epoch: i64,
    max_jitter_ms: u64,
) -> ExpirationSweepReport {
    let jitter_delay_ms =
        compute_sweep_jitter_ms(&wallet.tenant_id, &wallet.wallet_id, now_epoch, max_jitter_ms);
    let deltas = wallet.sweep_expired_lots(now_epoch, MAX_SYNC_EXPIRE_LOTS);
    if !deltas.is_empty() {
        wallet.wallet_seq += 1;
    }
    let expired_points_total: i64 = deltas.iter().map(|d| -d.delta).sum();
    let has_more_expired_lots = wallet
        .lots
        .values()
        .any(|l| l.remaining_points > 0 && l.expires_at <= now_epoch);

    ExpirationSweepReport {
        tenant_id: wallet.tenant_id.clone(),
        wallet_id: wallet.wallet_id.clone(),
        jitter_delay_ms,
        expired_lots_count: deltas.len(),
        expired_points_total,
        has_more_expired_lots,
        deltas,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use loyalty_core::{TraceCommand, TraceCommandKind};

    #[test]
    fn test_outbox_watermark_suppression_and_fair_queuing() {
        let mut worker = FairQueuingOutboxWorker::new();
        // Wallet w-migrated has Oracle 19c historical events up to wallet_seq = 10
        worker.set_wallet_watermark("tenant-retail-a", "w-migrated", 10);

        for seq in [5_i64, 10, 11, 12] {
            worker.enqueue(OutboxEvent::new(
                "tenant-retail-a",
                format!("ev-a-{seq}"),
                "w-migrated",
                seq,
                "LEDGER_COMMITTED",
                serde_json::json!({"seq": seq}),
            ));
        }

        // Enqueue events for tenant-card-b to verify round-robin Fair Queuing
        for seq in [1_i64, 2] {
            worker.enqueue(OutboxEvent::new(
                "tenant-card-b",
                format!("ev-b-{seq}"),
                "w-card-1",
                seq,
                "LEDGER_COMMITTED",
                serde_json::json!({"seq": seq}),
            ));
        }

        let batch = worker.acquire_fair_batch("worker-1", 1000, 30, 10);
        let ids: Vec<String> = batch.iter().map(|e| e.event_id.clone()).collect();

        // Events 5 and 10 must be suppressed by outbox_watermark_seq=10!
        // Remaining events are interleaved round-robin across tenant-card-b and tenant-retail-a:
        assert_eq!(ids, vec!["ev-b-1", "ev-a-11", "ev-b-2", "ev-a-12"]);
        assert!(worker.events["ev-a-5"].suppressed_by_watermark);
        assert!(worker.events["ev-a-10"].suppressed_by_watermark);
    }

    #[test]
    fn test_outbox_lease_expiration_recovery_after_worker_crash() {
        let mut worker = FairQueuingOutboxWorker::new();
        worker.enqueue(OutboxEvent::new(
            "tenant-retail-a",
            "ev-lease-1",
            "w-1",
            1,
            "LEDGER_COMMITTED",
            serde_json::json!({"points": 100}),
        ));

        // worker-1 acquires lease at t=1000 for 30s (until 1030) and crashes before completing
        let b1 = worker.acquire_fair_batch("worker-1", 1000, 30, 5);
        assert_eq!(b1.len(), 1);
        assert_eq!(b1[0].retry_count, 0);

        // At t=1015, lease is still active so worker-2 gets 0 events
        let b2 = worker.acquire_fair_batch("worker-2", 1015, 30, 5);
        assert!(b2.is_empty());

        // At t=1030, lease has expired; worker-2 reclaims the event with retry_count=1 and completes delivery
        let b3 = worker.acquire_fair_batch("worker-2", 1030, 30, 5);
        assert_eq!(b3.len(), 1);
        assert_eq!(b3[0].retry_count, 1);
        assert!(worker.complete_delivery("worker-2", "ev-lease-1", 1031));
        assert_eq!(worker.delivered_log.len(), 1);
    }

    #[test]
    fn test_jittered_batch_expiration_sweeper_50_lot_chunks() {
        let mut wallet = WalletState::new("tenant-retail-a", "w-sweep-75");
        for i in 1..=75 {
            wallet.execute_trace_command(&TraceCommand {
                step: i,
                idempotency_key: format!("e-{i}"),
                tx_time: 100,
                kind: TraceCommandKind::Earn,
                tx_id: format!("tx-{i}"),
                lot_id: Some(format!("LOT-{i:03}")),
                points: 10,
                expires_at: Some(300),
                ref_tx_id: None,
                target_lot_id: None,
                campaign_id: None,
            });
        }

        // First chunk sweeps exactly 50 lots and reports has_more_expired_lots = true
        let rep1 = sweep_wallet_expiration_chunk(&mut wallet, 500, 250);
        assert_eq!(rep1.expired_lots_count, 50);
        assert_eq!(rep1.expired_points_total, 500);
        assert!(rep1.has_more_expired_lots);
        assert!(rep1.jitter_delay_ms < 250);

        // Second chunk sweeps remaining 25 lots and reports has_more_expired_lots = false
        let rep2 = sweep_wallet_expiration_chunk(&mut wallet, 500, 250);
        assert_eq!(rep2.expired_lots_count, 25);
        assert_eq!(rep2.expired_points_total, 250);
        assert!(!rep2.has_more_expired_lots);
        assert_eq!(wallet.available_balance, 0);
    }
}
