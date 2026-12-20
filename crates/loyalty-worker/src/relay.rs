use anyhow::{bail, ensure, Context, Result};
use postgres_native_tls::MakeTlsConnector;
use reqwest::{header::HeaderValue, Url};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashSet},
    env,
    time::Duration,
};
use tokio::{task::JoinSet, time::sleep};
use tokio_postgres::{config::SslMode, Client, Config, Transaction};

const SEND_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_IN_FLIGHT: usize = 32;

enum Scope {
    Stamp(String),
    Shared,
}

impl Scope {
    fn from_env() -> Result<Self> {
        match env::var("ISOLATION_MODE").as_deref() {
            Ok("SharedRls") => Ok(Self::Shared),
            Ok("DeploymentStamp") | Err(env::VarError::NotPresent) => {
                let tenant =
                    env::var("TENANT_ID").context("TENANT_ID is required in stamp mode")?;
                ensure!(!tenant.trim().is_empty(), "TENANT_ID must not be empty");
                Ok(Self::Stamp(tenant))
            }
            _ => bail!("ISOLATION_MODE must be DeploymentStamp or SharedRls"),
        }
    }
}

#[derive(Clone)]
struct Delivery {
    client: reqwest::Client,
    endpoint: Url,
    authorization: HeaderValue,
}

impl Delivery {
    fn new(endpoint: Url, token: &str, ca_pem: Option<&[u8]>) -> Result<Self> {
        ensure!(
            endpoint.scheme() == "https",
            "Outbox delivery requires HTTPS"
        );
        ensure!(
            endpoint.username().is_empty()
                && endpoint.password().is_none()
                && endpoint.query().is_none()
                && endpoint.fragment().is_none(),
            "Outbox delivery URL must not include credentials, a query string, or a fragment"
        );
        Self::build(endpoint, token, ca_pem)
    }

    fn build(endpoint: Url, token: &str, ca_pem: Option<&[u8]>) -> Result<Self> {
        ensure!(
            !token.is_empty() && token.bytes().all(|b| b.is_ascii_graphic()),
            "Outbox delivery requires a nonempty bearer token without spaces"
        );
        let mut authorization = HeaderValue::from_str(&format!("Bearer {token}"))?;
        authorization.set_sensitive(true);
        let mut client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(SEND_TIMEOUT);
        if let Some(pem) = ca_pem {
            client = client.add_root_certificate(
                reqwest::Certificate::from_pem(pem)
                    .context("Invalid Outbox receiver CA certificate")?,
            );
        }
        Ok(Self {
            client: client.build()?,
            endpoint,
            authorization,
        })
    }

    async fn send(&self, event: &LeasedEvent) -> Result<()> {
        let status = self
            .client
            .post(self.endpoint.clone())
            .header(reqwest::header::AUTHORIZATION, self.authorization.clone())
            .header(reqwest::header::CONTENT_TYPE, "application/json")
            .header("Idempotency-Key", &event.delivery_key)
            .body(event.body.clone())
            .send()
            .await
            .map_err(reqwest::Error::without_url)?
            .status();
        ensure!(
            status.is_success(),
            "Outbox receiver returned HTTP {status}"
        );
        Ok(())
    }
}

struct LeasedEvent {
    tenant: String,
    id: String,
    created_at: String,
    lease: String,
    delivery_key: String,
    body: String,
}

struct Relay {
    db: Client,
    delivery: Delivery,
    scope: Scope,
    cursor: String,
}

impl Relay {
    async fn transaction(&mut self, tenant: Option<&str>) -> Result<Transaction<'_>> {
        let tx = self
            .db
            .transaction()
            .await
            .context("Start Outbox transaction")?;
        tx.batch_execute("SET LOCAL ROLE loyalty_outbox_role; SET LOCAL statement_timeout = '5s'")
            .await
            .context("Set Outbox DB role")?;
        if let Some(tenant) = tenant {
            tx.query_one("SELECT set_config('app.tenant_id', $1, true)", &[&tenant])
                .await
                .context("Set Outbox tenant")?;
        }
        Ok(tx)
    }

    async fn discover(&mut self) -> Result<Vec<String>> {
        if let Scope::Stamp(tenant) = &self.scope {
            return Ok(vec![tenant.clone()]);
        }
        let cursor = self.cursor.clone();
        let tx = self.transaction(None).await?;
        let tenants: Vec<String> = tx
            .query(
                "SELECT tenant_id FROM loyalty.discover_outbox_relay_tenants($1)",
                &[&cursor],
            )
            .await
            .context("Discover Outbox tenants")?
            .iter()
            .map(|r| r.get(0))
            .collect();
        tx.commit().await.context("Close Outbox discovery")?;
        self.cursor = tenants.last().cloned().unwrap_or_default();
        Ok(tenants)
    }

    async fn claim(&mut self, tenant: &str, limit: i64) -> Result<Vec<LeasedEvent>> {
        let tx = self.transaction(Some(tenant)).await?;
        let rows = tx
            .query(
                "WITH candidates AS (
                    SELECT o.event_id, o.created_at
                      FROM loyalty.outbox o
                      JOIN loyalty.wallet w USING (tenant_id, wallet_id)
                     WHERE o.tenant_id = $1 AND o.published_at IS NULL
                       AND (o.lease_until IS NULL OR o.lease_until <= statement_timestamp())
                       AND o.wallet_seq > w.outbox_watermark_seq
                     ORDER BY o.created_at, o.event_id
                     LIMIT $2
                     FOR UPDATE OF o SKIP LOCKED
                )
                UPDATE loyalty.outbox o
                   SET lease_owner = gen_random_uuid()::text,
                       lease_until = statement_timestamp() + INTERVAL '30 seconds'
                  FROM candidates c
                 WHERE o.tenant_id = $1 AND o.event_id = c.event_id AND o.created_at = c.created_at
             RETURNING o.event_id, o.created_at::text, o.lease_owner,
                       jsonb_build_object('tenant_id', o.tenant_id, 'event_id', o.event_id,
                           'wallet_id', o.wallet_id, 'wallet_seq', o.wallet_seq,
                           'event_type', o.event_type, 'payload', o.payload_json)::text",
                &[&tenant, &limit],
            )
            .await
            .context("Claim Outbox events")?;
        tx.commit().await.context("Commit Outbox claims")?;
        rows.into_iter()
            .map(|row| {
                let id: String = row.get(0);
                let key = serde_json::to_vec(&[tenant, &id])?;
                Ok(LeasedEvent {
                    tenant: tenant.to_owned(),
                    id,
                    created_at: row.get(1),
                    lease: row.get(2),
                    delivery_key: format!("{:x}", Sha256::digest(key)),
                    body: row.get(3),
                })
            })
            .collect()
    }

    async fn ack(&mut self, tenant: &str, events: &[LeasedEvent]) -> Result<HashSet<String>> {
        let ids: Vec<_> = events.iter().map(|event| event.id.as_str()).collect();
        let timestamps: Vec<_> = events
            .iter()
            .map(|event| event.created_at.as_str())
            .collect();
        let leases: Vec<_> = events.iter().map(|event| event.lease.as_str()).collect();
        let tx = self.transaction(Some(tenant)).await?;
        let updated = tx
            .query(
                "UPDATE loyalty.outbox AS o
                    SET published_at = statement_timestamp(), lease_owner = NULL, lease_until = NULL
                   FROM unnest($2::text[], $3::text[], $4::text[])
                        AS delivered(event_id, created_at, lease_owner)
                  WHERE o.tenant_id = $1 AND o.event_id = delivered.event_id
                    AND o.created_at = delivered.created_at::timestamptz
                    AND o.lease_owner = delivered.lease_owner
                    AND o.lease_until > statement_timestamp() AND o.published_at IS NULL
              RETURNING delivered.lease_owner",
                &[&tenant, &ids, &timestamps, &leases],
            )
            .await
            .context("Acknowledge Outbox delivery")?;
        tx.commit().await.context("Commit Outbox acknowledgment")?;
        Ok(updated.iter().map(|row| row.get(0)).collect())
    }

    async fn tick(&mut self) -> Result<bool> {
        let next_page = !self.cursor.is_empty();
        let tenants = self.discover().await?;
        if tenants.is_empty() {
            return Ok(next_page);
        }
        let per_tenant = (MAX_IN_FLIGHT / tenants.len()) as i64;
        let mut pending = JoinSet::new();
        for tenant in tenants {
            for event in self.claim(&tenant, per_tenant).await? {
                let delivery = self.delivery.clone();
                pending.spawn(async move {
                    let result = delivery.send(&event).await;
                    (event, result)
                });
            }
        }
        let claimed = !pending.is_empty();
        let mut delivered = BTreeMap::<String, Vec<LeasedEvent>>::new();
        while let Some(outcome) = pending.join_next().await {
            let (event, result) = outcome.context("Join Outbox delivery task")?;
            if let Err(error) = result {
                eprintln!(
                    "Outbox delivery {} will be retried after lease expiry: {error:#}",
                    event.delivery_key
                );
                continue;
            }
            delivered
                .entry(event.tenant.clone())
                .or_default()
                .push(event);
        }
        for (tenant, events) in delivered {
            match self.ack(&tenant, &events).await {
                Ok(acknowledged) => {
                    for event in events {
                        if !acknowledged.contains(&event.lease) {
                            eprintln!(
                                "Outbox acknowledgment {} did not own a live lease",
                                event.delivery_key
                            );
                        }
                    }
                }
                Err(error) => {
                    eprintln!(
                        "Outbox acknowledgment batch ({} deliveries) was not confirmed: {error:#}",
                        events.len()
                    );
                }
            }
        }
        Ok(claimed)
    }
}

pub async fn run() -> Result<()> {
    let scope = Scope::from_env()?;
    let endpoint = env::var("OUTBOX_DELIVERY_URL").context("OUTBOX_DELIVERY_URL is required")?;
    let ca_pem = env::var_os("OUTBOX_DELIVERY_CA_FILE")
        .map(std::fs::read)
        .transpose()
        .context("Read OUTBOX_DELIVERY_CA_FILE")?;
    let delivery = Delivery::new(
        Url::parse(&endpoint).context("Invalid OUTBOX_DELIVERY_URL")?,
        &env::var("OUTBOX_DELIVERY_TOKEN").context("OUTBOX_DELIVERY_TOKEN is required")?,
        ca_pem.as_deref(),
    )?;
    let dsn = env::var("PG_DSN")
        .or_else(|_| env::var("DATABASE_URL"))
        .context("PG_DSN or DATABASE_URL is required")?;
    let mut pg: Config = dsn
        .parse()
        .context("Invalid Outbox PostgreSQL configuration")?;
    ensure!(
        pg.get_ssl_mode() == SslMode::Require
            || (!pg.get_hosts().is_empty()
                && pg
                    .get_hosts()
                    .iter()
                    .all(|h| matches!(h, tokio_postgres::config::Host::Unix(_)))),
        "Outbox PostgreSQL requires sslmode=require or a Unix socket"
    );
    pg.connect_timeout(Duration::from_secs(5));
    let tls = MakeTlsConnector::new(native_tls::TlsConnector::new()?);
    let (db, connection) = pg.connect(tls).await.context("Connect Outbox PostgreSQL")?;
    let mut relay = Relay {
        db,
        delivery,
        scope,
        cursor: String::new(),
    };
    tokio::select! {
        result = connection => {
            result.context("Outbox PostgreSQL connection closed")?;
            bail!("Outbox PostgreSQL connection ended unexpectedly");
        }
        result = async {
            loop {
                if !relay.tick().await? {
                    sleep(Duration::from_millis(250)).await;
                }
            }
        } => result,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{extract::State, http::HeaderMap, http::StatusCode, routing::post, Json, Router};
    use serde_json::Value;
    use std::sync::Arc;
    use tokio::{net::TcpListener, sync::Mutex};
    use tokio_postgres::NoTls;

    async fn test_connection() -> Result<Client> {
        let dsn = env::var("TEST_DATABASE_URL")
            .context("Set TEST_DATABASE_URL to a disposable migrated PostgreSQL 17 database")?;
        let (db, conn) = tokio_postgres::connect(&dsn, NoTls).await?;
        tokio::spawn(async move { conn.await.expect("test PostgreSQL connection") });
        Ok(db)
    }

    #[test]
    fn delivery_config_requires_https_without_embedded_secrets() {
        for endpoint in [
            "http://127.0.0.1/events",
            "https://user:password@example.invalid/events",
            "https://example.invalid/events?token=example",
        ] {
            assert!(Delivery::new(Url::parse(endpoint).unwrap(), "test-token", None).is_err());
        }
        assert!(Delivery::new(Url::parse("https://example.invalid").unwrap(), "", None).is_err());
        assert!(Delivery::new(
            Url::parse("https://example.invalid").unwrap(),
            "token",
            Some(b"not PEM")
        )
        .is_err());
    }

    #[tokio::test]
    async fn relay_recovers_leases_and_acknowledges_only_success() -> Result<()> {
        let admin = test_connection().await?;
        let tenant: String = admin
            .query_one("SELECT 'relay-' || gen_random_uuid()::text", &[])
            .await?
            .get(0);
        admin.execute(
            "INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id, wallet_seq, outbox_watermark_seq)
             VALUES ($1, 'wallet', 'prog', 'member', 4, 1)",
            &[&tenant],
        ).await?;
        admin.execute(
            "INSERT INTO loyalty.outbox (tenant_id, event_id, wallet_id, wallet_seq, event_type, payload_json, created_at)
             SELECT $1, CASE seq WHEN 1 THEN 'migrated' WHEN 2 THEN 'retry' ELSE 'next' END,
                    'wallet', seq, 'EARN', jsonb_build_object('points', 100),
                    statement_timestamp() + (seq - 3) * INTERVAL '1 second'
               FROM generate_series(1, 3) seq",
            &[&tenant],
        ).await?;

        let requests = Arc::new(Mutex::new(Vec::<(String, Value)>::new()));
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let endpoint = Url::parse(&format!("http://{}/events", listener.local_addr()?))?;
        let receiver = Router::new()
            .route(
                "/events",
                post(
                    |State(requests): State<Arc<Mutex<Vec<(String, Value)>>>>,
                     headers: HeaderMap,
                     Json(body): Json<Value>| async move {
                        if headers.get("Authorization").and_then(|v| v.to_str().ok())
                            != Some("Bearer test-token")
                        {
                            return StatusCode::UNAUTHORIZED;
                        }
                        let mut requests = requests.lock().await;
                        let reject = requests.is_empty();
                        requests.push((
                            headers["Idempotency-Key"].to_str().unwrap().to_owned(),
                            body,
                        ));
                        if reject {
                            StatusCode::SERVICE_UNAVAILABLE
                        } else {
                            StatusCode::NO_CONTENT
                        }
                    },
                ),
            )
            .with_state(requests.clone());
        let server = tokio::spawn(async move { axum::serve(listener, receiver).await.unwrap() });

        let delivery = Delivery::build(endpoint, "test-token", None)?;
        let mut relay = Relay {
            db: test_connection().await?,
            delivery: delivery.clone(),
            scope: Scope::Shared,
            cursor: String::new(),
        };
        let mut other = Relay {
            db: test_connection().await?,
            delivery,
            scope: Scope::Stamp(tenant.clone()),
            cursor: String::new(),
        };
        assert!(relay.discover().await?.contains(&tenant));
        relay.cursor = tenant.clone();
        assert!(
            !relay.discover().await?.contains(&tenant),
            "discovery keyset must advance"
        );
        let held = relay.transaction(Some(&tenant)).await?;
        held.query_one("SELECT event_id FROM loyalty.outbox WHERE tenant_id = $1 AND event_id = 'next' FOR UPDATE", &[&tenant]).await?;
        let mut claims = other.claim(&tenant, 2).await?;
        assert_eq!(claims.len(), 1);
        let first = claims.pop().unwrap();
        assert_eq!(
            first.id, "retry",
            "claim must skip locked and migrated rows"
        );
        held.rollback().await?;
        let next = other.claim(&tenant, 2).await?;
        assert_eq!(next.len(), 1);
        assert_eq!(next[0].id, "next", "already leased row must stay invisible");

        let expire =
            "UPDATE loyalty.outbox SET lease_until = statement_timestamp() - INTERVAL '1 second'
                       WHERE tenant_id = $1 AND event_id = 'retry'";
        admin.execute(expire, &[&tenant]).await?;
        assert!(other.tick().await?);
        let rejected = admin
            .query_one(
                "SELECT published_at IS NULL, lease_owner
               FROM loyalty.outbox WHERE tenant_id = $1 AND event_id = 'retry'",
                &[&tenant],
            )
            .await?;
        assert!(
            rejected.get::<_, bool>(0),
            "HTTP 503 cannot mark a row as published"
        );
        assert_ne!(rejected.get::<_, String>(1), first.lease);
        assert!(
            other
                .ack(&tenant, std::slice::from_ref(&first))
                .await?
                .is_empty(),
            "stale worker must not acknowledge reclaimed event"
        );

        admin.execute(expire, &[&tenant]).await?;
        assert!(other.tick().await?);
        other.delivery.send(&next[0]).await?;
        let delivered = [first, next.into_iter().next().unwrap()];
        assert_eq!(
            other.ack(&tenant, &delivered).await?,
            HashSet::from([delivered[1].lease.clone()]),
            "a stale lease must not prevent acknowledging a valid delivery in the same batch"
        );
        assert!(
            other.ack(&tenant, &delivered).await?.is_empty(),
            "duplicate acknowledgment must not update any rows"
        );
        assert!(other.claim(&tenant, 10).await?.is_empty());
        let published: Vec<String> = admin
            .query(
                "SELECT event_id FROM loyalty.outbox WHERE tenant_id = $1 AND published_at IS NOT NULL ORDER BY event_id",
                &[&tenant],
            )
            .await?
            .iter()
            .map(|r| r.get(0))
            .collect();
        assert_eq!(published, ["next", "retry"]);

        let received = requests.lock().await;
        assert_eq!(received.len(), 3);
        assert_eq!(received[0], received[1]);
        assert_eq!(received[1].0, delivered[0].delivery_key);
        assert_eq!(received[1].1["tenant_id"], tenant);
        assert_eq!(received[1].1["wallet_seq"], 2);
        assert_eq!(received[1].1["payload"]["points"], 100);
        server.abort();

        let role_access: bool = admin.query_one(
            "SELECT NOT has_table_privilege('loyalty_outbox_role', 'loyalty.ledger_tx', 'INSERT')
                AND NOT has_column_privilege('loyalty_outbox_role', 'loyalty.outbox', 'payload_json', 'UPDATE')
                AND NOT has_function_privilege('loyalty_app_role', 'loyalty.discover_outbox_relay_tenants(text)', 'EXECUTE')",
            &[],
        ).await?.get(0);
        assert!(role_access);
        admin
            .execute(
                "DELETE FROM loyalty.outbox WHERE tenant_id = $1",
                &[&tenant],
            )
            .await?;
        admin
            .execute(
                "DELETE FROM loyalty.wallet WHERE tenant_id = $1",
                &[&tenant],
            )
            .await?;
        Ok(())
    }

    #[tokio::test]
    async fn maintenance_does_not_drop_unpublished_event() -> Result<()> {
        let mut client = test_connection().await?;
        let tx = client.transaction().await?;
        tx.batch_execute(
            "CREATE TABLE loyalty.outbox_2000_01_01 PARTITION OF loyalty.outbox
                 FOR VALUES FROM ('2000-01-01 00:00+00') TO ('2000-01-02 00:00+00');
             INSERT INTO loyalty.wallet
                 (tenant_id, wallet_id, program_id, member_pseudo_id, wallet_seq, outbox_watermark_seq)
                 VALUES ('retention-check', 'wallet', 'program', 'member', 2, 1);
             INSERT INTO loyalty.outbox
                 (tenant_id, event_id, wallet_id, wallet_seq, event_type, payload_json, created_at)
                 VALUES ('retention-check', 'suppressed', 'wallet', 1, 'EARN', '{}', '2000-01-01 00:00+00'),
                        ('retention-check', 'still-pending', 'wallet', 2, 'EARN', '{}', '2000-01-01 00:00+00');",
        ).await?;
        let check = "SELECT EXISTS(SELECT FROM loyalty.maintain_partitions_and_drop_expired(14)
                         WHERE dropped_partition = 'loyalty.outbox_2000_01_01')";
        assert!(!tx.query_one(check, &[]).await?.get::<_, bool>(0));
        tx.execute(
            "UPDATE loyalty.outbox SET published_at = statement_timestamp() WHERE tenant_id = 'retention-check' AND event_id = 'still-pending'",
            &[],
        ).await?;
        assert!(tx.query_one(check, &[]).await?.get::<_, bool>(0));
        tx.rollback().await?;
        Ok(())
    }

    #[derive(serde::Deserialize)]
    struct ReleaseTrace {
        protocol_version: u32,
        case_id: String,
        old_partition: bool,
        events: Vec<ReleaseEvent>,
        steps: Vec<ReleaseStep>,
    }

    #[derive(serde::Deserialize)]
    struct ReleaseEvent {
        id: String,
        seq: i64,
        watermark: Option<i64>,
        published: bool,
    }

    #[derive(serde::Deserialize)]
    struct ReleaseStep {
        op: String,
        ticket: Option<String>,
        seconds: Option<i32>,
    }

    #[derive(serde::Serialize)]
    struct ReleaseSnapshot {
        id: String,
        published: bool,
        leased: bool,
        active: bool,
    }

    async fn release_snapshot(
        db: &impl tokio_postgres::GenericClient,
        tenant: &str,
    ) -> Result<Vec<ReleaseSnapshot>> {
        db.query(
            "SELECT event_id, published_at IS NOT NULL, lease_owner IS NOT NULL,
                    lease_until IS NOT NULL, coalesce(lease_until > statement_timestamp(), false)
               FROM loyalty.outbox WHERE tenant_id = $1 ORDER BY event_id COLLATE \"C\"",
            &[&tenant],
        )
        .await?
        .into_iter()
        .map(|row| {
            let leased = row.get(2);
            ensure!(
                leased == row.get::<_, bool>(3),
                "Outbox lease is incomplete"
            );
            Ok(ReleaseSnapshot {
                id: row.get(0),
                published: row.get(1),
                leased,
                active: row.get(4),
            })
        })
        .collect()
    }

    const RELEASE_PARTITION: &str = "loyalty.outbox_2001_07_08";

    async fn seed_release_trace(admin: &mut Client, trace: &ReleaseTrace) -> Result<String> {
        let tx = admin.transaction().await?;
        let tenant: String = tx
            .query_one(
                "SELECT 'outbox-release-' || $1::text || '-' || gen_random_uuid()::text",
                &[&trace.case_id],
            )
            .await?
            .get(0);
        if trace.old_partition {
            tx.batch_execute(&format!(
                "CREATE TABLE {RELEASE_PARTITION} PARTITION OF loyalty.outbox
                   FOR VALUES FROM ('2001-07-08 00:00+00') TO ('2001-07-09 00:00+00')"
            ))
            .await?;
        }
        for event in &trace.events {
            let wallet = format!("wallet-{}", event.id);
            if let Some(watermark) = event.watermark {
                tx.execute(
                    "INSERT INTO loyalty.wallet
                        (tenant_id, wallet_id, program_id, member_pseudo_id, wallet_seq, outbox_watermark_seq)
                     VALUES ($1, $2, 'program', 'member', $3, $4)",
                    &[&tenant, &wallet, &event.seq.max(watermark), &watermark],
                )
                .await?;
            }
            tx.execute(
                "INSERT INTO loyalty.outbox
                    (tenant_id, event_id, wallet_id, wallet_seq, event_type, payload_json, created_at, published_at)
                 VALUES ($1, $2, $3, $4, 'EARN', '{}',
                    CASE WHEN $5 THEN TIMESTAMPTZ '2001-07-08 00:00+00' ELSE statement_timestamp() END,
                    CASE WHEN $6 THEN statement_timestamp() ELSE NULL END)",
                &[&tenant, &event.id, &wallet, &event.seq, &trace.old_partition, &event.published],
            )
            .await?;
        }
        tx.commit().await?;
        Ok(tenant)
    }

    async fn execute_release_trace(
        admin: &mut Client,
        relay: &mut Relay,
        tenant: &str,
        trace: &ReleaseTrace,
    ) -> Result<Vec<Value>> {
        let mut tickets = BTreeMap::<&str, LeasedEvent>::new();
        let mut uuids = HashSet::new();
        let mut delivered = HashSet::new();
        let mut snapshots = release_snapshot(admin, tenant).await?;
        let mut steps = Vec::new();
        for step in &trace.steps {
            let mut claimed = false;
            let mut acknowledged = false;
            let mut dropped = false;
            let mut maintained = None;
            let published = snapshots.iter().filter(|event| event.published).count();
            let ticket = || step.ticket.as_deref().context("Missing Outbox ticket");
            match step.op.as_str() {
                "claim" => {
                    if let Some(event) = relay.claim(tenant, 1).await?.pop() {
                        ensure!(uuids.insert(event.lease.clone()), "Outbox lease was reused");
                        ensure!(
                            tickets.insert(ticket()?, event).is_none(),
                            "Duplicate fixture ticket"
                        );
                        claimed = true;
                    }
                }
                "send" => {
                    let ticket = ticket()?;
                    let event = tickets
                        .get(ticket)
                        .context("Outbox ticket was never claimed")?;
                    relay.delivery.send(event).await?;
                    delivered.insert(ticket);
                }
                "ack" => {
                    let ticket = ticket()?;
                    ensure!(
                        delivered.contains(ticket),
                        "Acknowledgment requires successful HTTPS"
                    );
                    let event = tickets
                        .get(ticket)
                        .context("Outbox ticket was never claimed")?;
                    acknowledged = relay
                        .ack(tenant, std::slice::from_ref(event))
                        .await?
                        .contains(&event.lease);
                }
                "tick" => claimed = relay.tick().await?,
                "advance" => {
                    // Move the fixture deadlines, not the worker's SQL clock or comparison.
                    admin.execute(
                        "UPDATE loyalty.outbox SET lease_until = lease_until - $2::int * INTERVAL '1 second'
                          WHERE tenant_id = $1 AND lease_until IS NOT NULL",
                        &[&tenant, &step.seconds.context("Missing fixture time advance")?],
                    ).await?;
                }
                "maintain" => {
                    ensure!(
                        trace.old_partition,
                        "Maintenance requires a fixture partition"
                    );
                    // Observe real detach/drop without changing any other eligible partitions.
                    let tx = admin.transaction().await?;
                    dropped = tx.query_one(
                        "SELECT EXISTS(SELECT FROM loyalty.maintain_partitions_and_drop_expired(14)
                                        WHERE dropped_partition = $1)",
                        &[&RELEASE_PARTITION],
                    ).await?.get(0);
                    let detached: bool = tx
                        .query_one("SELECT to_regclass($1) IS NULL", &[&RELEASE_PARTITION])
                        .await?
                        .get(0);
                    ensure!(
                        detached == dropped,
                        "Maintenance reported a different partition outcome"
                    );
                    maintained = Some(release_snapshot(&tx, tenant).await?);
                    tx.rollback().await?;
                }
                other => bail!("Unsupported Outbox fixture step: {other}"),
            }
            snapshots = match maintained {
                Some(rows) => rows,
                None => release_snapshot(admin, tenant).await?,
            };
            if step.op == "tick" {
                acknowledged = snapshots.iter().filter(|event| event.published).count() > published;
            }
            steps.push(serde_json::json!({
                "claimed": claimed, "acknowledged": acknowledged, "dropped": dropped, "events": snapshots
            }));
        }
        Ok(steps)
    }

    #[tokio::test]
    #[ignore = "run via tests/property/outbox_release_conformance.py with disposable PG17 and HTTPS"]
    async fn release_model_conformance() -> Result<()> {
        let spec =
            env::var_os("OUTBOX_RELEASE_TRACES").context("Missing Outbox fixture input path")?;
        let traces: Vec<ReleaseTrace> = serde_json::from_slice(&std::fs::read(spec)?)?;
        let ca = std::fs::read(
            env::var_os("OUTBOX_DELIVERY_CA_FILE").context("Missing Outbox fixture CA")?,
        )?;
        let base_url = env::var("OUTBOX_RELEASE_HTTPS_URL")?;
        let token = env::var("OUTBOX_DELIVERY_TOKEN")?;
        let mut admin = test_connection().await?;
        let database = admin
            .query_one(
                "SELECT current_setting('server_version_num')::int,
                        EXISTS (
                            SELECT FROM pg_catalog.pg_proc
                             WHERE oid = to_regprocedure('loyalty.maintain_partitions_and_drop_expired(integer)')
                               AND proconfig @> ARRAY['row_security=on', 'search_path=pg_catalog, loyalty']
                        )",
                &[],
            )
            .await?;
        let version: i32 = database.get(0);
        ensure!(
            version / 10_000 == 17,
            "Outbox conformance requires real PostgreSQL 17"
        );
        ensure!(
            database.get::<_, bool>(1),
            "Expected retention from migration 007. Reapplying 002 can overwrite it; \
             recreate the disposable database with all release migrations in order."
        );
        let mut actual = Vec::new();
        for trace in &traces {
            ensure!(
                trace.protocol_version == 1,
                "Unsupported Outbox fixture version"
            );
            let endpoint = Url::parse(&format!("{base_url}/{}", trace.case_id))?;
            let mut relay = Relay {
                db: test_connection().await?,
                delivery: Delivery::new(endpoint, &token, Some(&ca))?,
                scope: Scope::Stamp(String::new()),
                cursor: String::new(),
            };
            let tenant = seed_release_trace(&mut admin, trace).await?;
            relay.scope = Scope::Stamp(tenant.clone());
            let result = execute_release_trace(&mut admin, &mut relay, &tenant, trace).await;
            let cleanup = admin.transaction().await?;
            cleanup
                .execute(
                    "DELETE FROM loyalty.outbox WHERE tenant_id = $1",
                    &[&tenant],
                )
                .await?;
            cleanup
                .execute(
                    "DELETE FROM loyalty.wallet WHERE tenant_id = $1",
                    &[&tenant],
                )
                .await?;
            if trace.old_partition {
                cleanup
                    .batch_execute(&format!("DROP TABLE {RELEASE_PARTITION}"))
                    .await?;
            }
            cleanup.commit().await?;
            actual.push(serde_json::json!({
                "protocol_version": trace.protocol_version, "case_id": trace.case_id,
                "steps": result.with_context(|| format!("Outbox fixture {}", trace.case_id))?
            }));
        }
        println!("OUTBOX_RELEASE_JSON:{}", serde_json::to_string(&actual)?);
        Ok(())
    }
}
