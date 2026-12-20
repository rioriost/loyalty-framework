use axum::{
    body::{to_bytes, Body},
    http::{Request, StatusCode},
    Router,
};
use jsonwebtoken::{encode, EncodingKey, Header};
use loyalty_api::{build_production_router, PostgresLedgerRepository, ProductionAuth};
use serde_json::{json, Value};
use std::{
    io::Write,
    process::{Command, Stdio},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio_postgres::{NoTls, Transaction};
use tower::ServiceExt;

async fn enter_tenant(tx: &Transaction<'_>, tenant: &str) {
    tx.batch_execute("SET LOCAL ROLE loyalty_app_role")
        .await
        .unwrap();
    tx.query_one("SELECT set_config('app.tenant_id', $1, true)", &[&tenant])
        .await
        .unwrap();
}

async fn earn(tx: &Transaction<'_>, tenant: &str, lot: &Value) {
    let id = lot["lot_id"].as_str().unwrap();
    let command = json!({
        "kind": "Earn", "lot_id": id, "tx_id": id, "idempotency_key": id,
        "points": lot["remaining_points"], "tx_time": lot["earned_at"],
        "expires_at": lot["expires_at"],
    });
    let outcome: String = tx
        .query_one(
            "SELECT loyalty.post_wallet_command($1, 'wallet', $2::text::jsonb)->>'status'",
            &[&tenant, &command.to_string()],
        )
        .await
        .unwrap()
        .get(0);
    assert_eq!(outcome, "OK");
}

async fn read_wallet(router: Router, token: String) -> Value {
    let response = router
        .oneshot(
            Request::get("/v1/wallets/wallet")
                .header("Authorization", format!("Bearer {token}"))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
    let body: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(status, StatusCode::OK, "{body}");
    let lots = |name: &str| {
        let mut items: Vec<_> = body[name]
            .as_array()
            .unwrap()
            .iter()
            .map(|l| {
                json!({
                    "lot_id": l["lot_id"], "earned_at": l["earned_at"],
                    "expires_at": l["expires_at"], "remaining_points": l["remaining_points"],
                })
            })
            .collect();
        items.sort_by(|a, b| {
            a["lot_id"]
                .as_str()
                .unwrap()
                .cmp(b["lot_id"].as_str().unwrap())
        });
        items
    };
    json!({
        "wallet_seq": body["wallet"]["wallet_seq"],
        "available_balance": body["wallet"]["available_balance"],
        "lots": lots("lots"),
        "fefo_lots": lots("fefo_lots"),
        "recent_transactions": body["recent_transactions"].as_array().unwrap().iter()
            .map(|t| json!({"tx_id": t["tx_id"], "wallet_seq": t["wallet_seq"]})).collect::<Vec<_>>(),
    })
}

fn expected_views(input: Value) -> [Value; 2] {
    let mut oracle = Command::new(std::env::var_os("RELEASE_WALLET_LEAN_BINARY").unwrap())
        .args(["--release-model", "wallet-snapshot"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    oracle
        .stdin
        .take()
        .unwrap()
        .write_all(input.to_string().as_bytes())
        .unwrap();
    let result = oracle.wait_with_output().unwrap();
    assert!(result.status.success(), "Lean wallet-snapshot model failed");
    serde_json::from_slice(&result.stdout).unwrap()
}

#[tokio::test]
#[ignore = "requires a disposable migrated PostgreSQL database and the Lean oracle"]
async fn production_read_uses_one_committed_wallet_revision() {
    let dsn = std::env::var("RELEASE_WALLET_PG_DSN").unwrap();
    let (mut writer, connection) = tokio_postgres::connect(&dsn, NoTls).await.unwrap();
    tokio::spawn(async move { connection.await.unwrap() });
    let epoch = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
    let now = epoch.as_secs();
    let tenant = format!(
        "snapshot-release-{}-{}",
        std::process::id(),
        epoch.as_nanos()
    );
    let secret = b"local-only-wallet-snapshot-fixture-key";
    let router = build_production_router(
        PostgresLedgerRepository::new(&dsn).unwrap(),
        ProductionAuth::new(secret, "wallet-test", "loyalty-api", Some(tenant.clone())).unwrap(),
    );
    let token = encode(
        &Header::default(),
        &json!({"iss": "wallet-test", "aud": "loyalty-api", "exp": now + 300,
                "sub": "snapshot-reader", "tenant_id": tenant, "roles": ["loyalty.read"]}),
        &EncodingKey::from_secret(secret),
    )
    .unwrap();
    let expired = json!({"lot_id": "expired", "earned_at": now - 7200,
                         "expires_at": now - 3600, "remaining_points": 7});
    let first = json!({"lot_id": "first", "earned_at": now - 5400,
                       "expires_at": now + 3600, "remaining_points": 11});
    let second = json!({"lot_id": "second", "earned_at": now,
                        "expires_at": now + 7200, "remaining_points": 13});
    let seed = writer.transaction().await.unwrap();
    enter_tenant(&seed, &tenant).await;
    earn(&seed, &tenant, &expired).await;
    earn(&seed, &tenant, &first).await;
    seed.commit().await.unwrap();

    let mut swept = expired.clone();
    swept["remaining_points"] = json!(0);
    let transactions = json!([{"tx_id": "expired", "wallet_seq": 1},
                              {"tx_id": "first", "wallet_seq": 2}]);
    let mut committed_transactions = transactions.clone();
    committed_transactions
        .as_array_mut()
        .unwrap()
        .push(json!({"tx_id": "second", "wallet_seq": 3}));
    let [before, after] = expected_views(json!({
        "as_of": now,
        "before": {"wallet_seq": 2, "lots": [expired, first], "recent_transactions": transactions},
        "after": {"wallet_seq": 3, "lots": [swept, first, second],
                  "recent_transactions": committed_transactions},
    }));
    assert_ne!(before, after);
    assert_eq!(read_wallet(router.clone(), token.clone()).await, before);

    let commit = writer.transaction().await.unwrap();
    commit
        .batch_execute("LOCK TABLE loyalty.point_lot IN ACCESS EXCLUSIVE MODE")
        .await
        .unwrap();
    let reading = tokio::spawn(read_wallet(router.clone(), token.clone()));
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let blocked: bool = commit
                .query_one(
                    "SELECT EXISTS (SELECT FROM pg_locks
                       WHERE relation = 'loyalty.point_lot'::regclass AND NOT granted
                         AND pg_backend_pid() = ANY(pg_blocking_pids(pid)))",
                    &[],
                )
                .await
                .unwrap()
                .get(0);
            if blocked {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("production read did not overlap the write transaction");
    enter_tenant(&commit, &tenant).await;
    earn(&commit, &tenant, &second).await;
    commit.commit().await.unwrap();

    let overlapping = tokio::time::timeout(Duration::from_secs(5), reading)
        .await
        .unwrap()
        .unwrap();
    assert!(
        overlapping == before || overlapping == after,
        "mixed wallet revisions: {overlapping}"
    );
    assert_eq!(read_wallet(router, token).await, after);
}
