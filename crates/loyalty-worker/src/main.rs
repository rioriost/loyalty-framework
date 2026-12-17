use loyalty_core::WalletState;
use loyalty_worker::{sweep_wallet_expiration_chunk, FairQueuingOutboxWorker, OutboxEvent};

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    anyhow::ensure!(
        std::env::var("LOYALTY_WORKER_MODE").as_deref() == Ok("demo"),
        "PostgreSQL Outbox delivery is not implemented; set LOYALTY_WORKER_MODE=demo only for the in-memory demonstration"
    );
    let mut outbox = FairQueuingOutboxWorker::new();
    outbox.set_wallet_watermark("tenant-retail-a", "w-demo", 0);
    outbox.enqueue(OutboxEvent::new(
        "tenant-retail-a",
        "ev-startup-check",
        "w-demo",
        1,
        "DEMO_WORKER_TICK",
        serde_json::json!({"status": "ok"}),
    ));
    let batch = outbox.acquire_fair_batch("loyalty-worker-01", 1_700_000_000, 30, 10);
    for ev in batch {
        outbox.complete_delivery("loyalty-worker-01", &ev.event_id, 1_700_000_001);
    }

    let mut wallet = WalletState::new("tenant-retail-a", "w-demo");
    let report = sweep_wallet_expiration_chunk(&mut wallet, 1_700_000_000, 100);
    println!(
        "In-memory demo worker completed tick: delivered={}, swept_lots={}",
        outbox.delivered_log.len(),
        report.expired_lots_count
    );
    Ok(())
}
