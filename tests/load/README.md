# Staging stamp load and Outbox evidence

Use only a disposable staging stamp, synthetic tenant and private HTTPS endpoints. These
tools do not provision resources or supply production evidence. The staging
infrastructure contract is in [infra/staging/README.md](../../infra/staging/README.md).

## ACA job executions

Publish `tests/load/Dockerfile` as the reviewed `loyalty-verify@sha256:…` digest.
The manual `loyalty-load` (HTTP) and `loyalty-verify` (Outbox evidence) jobs
in `rg-loyalty-hdb-release-stg` use that same image. Run one execution at a
time, including bootstrap. Neither job has ingress. For an HTTP stage, export
the **full** `loyalty-load` template, edit it as below, and start it in the
approved subscription:

```sh
az containerapp job show --subscription "$APPROVED_SUBSCRIPTION" \
  -g rg-loyalty-hdb-release-stg -n loyalty-load --query properties.template -o yaml > load-job.yaml
# Edit load-job.yaml for one HTTP stage, retaining its immutable image, container name and resources.
az containerapp job start --subscription "$APPROVED_SUBSCRIPTION" \
  -g rg-loyalty-hdb-release-stg -n loyalty-load --yaml load-job.yaml
```

In the exported `containers` entry, use `command: ["python", "/verification/run_staging.py"]`
or leave `command` unset to use the image entrypoint. Set `args` to the array
for the HTTP stage. Keep the existing `TENANT_ID` and add a `LOAD_RUN_ID` of
1–40 ASCII letters, digits, hyphens or underscores. Use a fresh run ID for
each smoke, hot or formal run (then reuse it only for verification of that run).

| Stage `args` | Job and settings | Gate |
| --- | --- | --- |
| `["smoke"]` | `loyalty-load`, plus `BFF_BASE_URL` and `RECEIVER_BASE_URL` | Private HTTPS probes, PostgreSQL upstream, anonymous/tenant/role denials, one new earn through the BFF, direct API idempotent retry, exact wallet readback. |
| `["verify-smoke"]` | `loyalty-verify`, same smoke `LOAD_RUN_ID` | One Outbox acknowledgment and one independently timestamped durable receipt within 60 seconds. Run before sustained load. |
| `["hot"]` | `loyalty-load` | k6 at 20-way hot-wallet concurrency, one same-key commit, redemption limit, no negative state and a single partial return. |
| `["formal"]` | `loyalty-load`, plus `LOAD_FIXTURE_ID` from bootstrap | k6 fixed at 300 new commands/s for 900 seconds, with distinct preseeded wallets. |
| `["verify"]` | `loyalty-verify`, same formal `LOAD_RUN_ID` | Reconcile all 270,000 expected formal live events. This is also the verifier default. |

For **HTTP** executions, the load job has no PostgreSQL credentials, receipt
access, or evidence volume. Keep its identity, RBAC, and persistent container
template unchanged. Add:

```yaml
- name: LEDGER_BASE_URL
  value: https://loyalty-api.internal.<staging-environment-domain>
- name: LEDGER_BEARER_TOKEN
  secretRef: load-bearer
```

For smoke, `BFF_BASE_URL` and `RECEIVER_BASE_URL` use the corresponding
`loyalty-web.internal` and `loyalty-receiver.internal` FQDNs. Copy the actual
origins from the approved staging apps; all three must share the same Japan
East ACA environment domain. HTTP stages use normal CA and hostname validation,
do not follow redirects, and never send the ledger bearer to the receiver.

The `load-bearer` **job-level** secret on `loyalty-load` must already resolve to
a protected, short-lived staging JWT via the approved secret procedure.
`secretRef` in the YAML does not create the secret. Do not extend the job
identity's registry pull access. Mint outside ACA using the configured issuer
and audience, with the stamp `tenant_id`, synthetic `sub`, and exactly
`loyalty.read` and `loyalty.write`. Use integer epoch `iat` and `exp`, at most
30 minutes apart. On container start the JWT needs at least 105 seconds left for
smoke/hot/replay and 1,245 seconds for formal, so mint shortly before formal
execution. Reissue for later runs instead of extending its lifetime. Do not put
the bearer in literal YAML values, command arguments, debug logs, or source;
never supply the signing key or the relay's bearer. Remove the job secret
reference when tests are finished under the approved credential procedure.

For **verifier** executions, update only the stored run ID and stage
(`VERIFY_STAGE=verify-smoke` or `VERIFY_STAGE=verify`), then start without
`--yaml`: the start override API does not document support for evidence
volumes or mounts.

```sh
az containerapp job update --subscription "$APPROVED_SUBSCRIPTION" \
  -g rg-loyalty-hdb-release-stg -n loyalty-verify --container-name verify \
  --set-env-vars "LOAD_RUN_ID=$LOAD_RUN_ID" --args "$VERIFY_STAGE" --output none
az containerapp job show --subscription "$APPROVED_SUBSCRIPTION" \
  -g rg-loyalty-hdb-release-stg -n loyalty-verify \
  --query 'properties.{state:provisioningState,template:template}' -o yaml
# Start only after provisioning succeeds and the template retains the intended settings.
az containerapp job start --subscription "$APPROVED_SUBSCRIPTION" \
  -g rg-loyalty-hdb-release-stg -n loyalty-verify
```

Confirm the run ID, args, approved image digest and sizing. Keep the
`release-evidence` volume and mount, `LOYALTY_EVIDENCE_MOUNT`,
`PG_VERIFY_DSN` (`secretRef: verify-dsn`), `AZURE_CLIENT_ID`,
`RECEIPT_TABLE_URL`, and `TENANT_ID` unchanged. Do not include
`LEDGER_BEARER_TOKEN`. No signing key, database admin credentials, relay
bearer, or journal access is needed.

Check each execution's exit status and retain the hot k6 output and formal JSON
record before proceeding. HTTP deadlines are 90 seconds for smoke/hot/replay
and 1,230 seconds for formal. Do not lower thresholds, reuse a consumed formal
fixture, or retry a partial formal run with the same IDs to obtain a pass.
Use the approved drain window (at most 60 seconds after the last commit), then
start the matching verifier. Its SLO still uses database creation and receipt
timestamps, not job start time.

## Fixture and formal load

After migrations 001–009, run the seed once as the bootstrap database user:

```sh
psql -X -v tenant_id="$TENANT_ID" -v fixture_id="$LOAD_FIXTURE_ID" \
  -f tests/load/seed_staging_fixture.sql
```

The fixture creates one million opening wallets and 3.18 million lots in one
transaction (2/4/8/16 lots per wallet at 65/25/9/1%). IDs are
`bench-fixture-${LOAD_FIXTURE_ID}-0` through `-999999`. Each wallet starts at
sequence zero, and a 100-point redemption spans at least two lots. Lot expiries
are staggered, starting two days after seeding. The fixture writes no commands,
transaction history, idempotency records, or Outbox rows. Use a fresh fixture ID
for every formal run. `-v wallet_count=100` is for disposable SQL smoke tests
only; the external k6 gate requires the full fixture.

The packaged runner sets `LOAD_EXTERNAL_FIXTURE=1` for formal. To invoke k6
directly from the private network, with `LEDGER_BASE_URL` and a synthetic,
tenant-scoped `LEDGER_BEARER_TOKEN` already in the environment:

```sh
LOAD_RUN_ID=release-001-hot k6 run tests/load/k6_hot_wallet_20x.js
LOAD_RUN_ID=release-001 LOAD_EXTERNAL_FIXTURE=1 LOAD_FIXTURE_ID="$LOAD_FIXTURE_ID" \
  k6 run tests/load/k6_stamp_300tps.js
```

External mode makes two read-only fixture probes, then walks distinct wallets
across the fixture without sending any seed commands. The gate remains **300
commands/s for 900 seconds**, **270,000 new commits**, no dropped iterations, and
the thresholds in [`formal_load.json`](formal_load.json). k6 still enforces
those thresholds natively.

For release evidence use the packaged `formal` execution, not the direct k6
commands above. Retain its single `stage: "formal"`, `schema: 2` JSON line
from job console logs alongside the execution result and matching Outbox
verification. It includes the tenant, run and fixture IDs, configured rate and
duration, observed k6 run duration, expected and observed commits, dropped
iterations, each operation's sample count, p95/p99 milliseconds and error
fraction, the overall unexpected-error fraction, and the native thresholds
and their verdicts. The error-rate threshold still applies to the combined
rate; per-operation error fractions are diagnostic.

Require both a zero exit status and `status: "passed"` on the matching record.
The runner checks the v2.4.0 k6 summary against the formal settings, verifies
sample and error counts, and rejects missing, invalid or inconsistent
summaries (reported as `summary_error`, with no invented metric values).
A failed or interrupted execution cannot be used as pass evidence; if k6
cannot start or reaches its deadline, there is no completed record. Neither
local/synthetic runs nor a direct external-fixture k6 run emit this record.

Without `LOAD_EXTERNAL_FIXTURE`, the script preserves the 256-wallet HTTP seed
and accepts `LOAD_WRITE_RATE` and `LOAD_DURATION_SECONDS` for local checks.

## Receiver and verification job

Build both images from the repository root:

```sh
docker build --platform linux/amd64 -f tests/staging-receiver/Dockerfile -t staging-receiver .
docker build --platform linux/amd64 -f tests/load/Dockerfile -t staging-verification .
```

The verifier builds k6 v2.4.0 from the upstream Go module with Go 1.27.5 and
`golang.org/x/net` v0.64.0 rather than copying the upstream release binary.
The load scenarios and thresholds are unchanged. Both images use Alpine and
remove pip and the bundled `ensurepip` wheel after installing and checking
Python dependencies. Before rollout, scan each complete `linux/amd64` image
by digest, including the base OS and Python packages.

* Receiver: ACA **internal HTTPS ingress** terminates TLS and targets HTTP port
  `8080`. Point `OUTBOX_DELIVERY_URL` at `https://<receiver-fqdn>/outbox`;
  use `GET /healthz` for the process probe. Configure `OUTBOX_DELIVERY_TOKEN`,
  receiver `AZURE_CLIENT_ID`, and `RECEIPT_TABLE_URL` (e.g.
  `https://<account>.table.core.windows.net/<receiptTable>`, without SAS).
  Provision the table privately and grant the identity insert and read access
  to it. The receiver writes one row keyed by tenant and event identity before
  returning `201`, and returns `204` only when an existing row agrees with the
  original SHA-256 digest. The Azure-generated UTC `Timestamp` is the durable
  receipt time; duplicate delivery never refreshes it. `/healthz` does not
  verify storage access; prove that with an authenticated delivery.
* Verifier: the PostgreSQL DSN must contain host, dbname, and user for the
  dedicated **read-only** login; TLS uses `verify-full` and defaults to the
  system trust bundle. Specify `sslrootcert` when using a private CA. The
  verifier identity needs only Table Data Reader access to receipts.

The job runs `verify_outbox_slo.sql` with a consistent read-only snapshot and exports
`ledger-outbox.csv` from PostgreSQL and `durable-receipts.csv` from paged Table
reads. It matches every expected live event ID and payload digest once and
checks each independent Table timestamp against database event creation. It
fails for missing, extra, duplicate, inconsistent, unacknowledged, or late
events. It never writes to the receipt table or ledger. A completed SQL check
that fails the SLO still triggers the independent Table read. A failed
PostgreSQL connection, query, export or SQL report does not.

The verifier writes and prints `evidence-summary.json` on either completed outcome.
Schema 2 includes the overall `status`, separate SQL/export/reconciliation
statuses, SQL observed/pending/invalid counts and delay metrics, and (where
comparable) receipt counts and early, late, missing or unmatched rows. The
`artifacts` object records byte counts and SHA-256 hashes of available CSVs.
An errored export may leave a partial CSV and hash; an incomplete receipt
export is not counted as missing deliveries. An on-time receipt does not
override a failed SQL acknowledgment or backlog gate, and either gate failure
returns a nonzero exit.

The staging verifier requires the private file share mounted at
`LOYALTY_EVIDENCE_MOUNT`. It refuses to query either source if the mount is
missing or the destination is overridden. Each execution creates a fresh
directory on the share, even when repeating verification for the same run ID.
Find it by the `evidence_directory` name in the verifier's JSON, or by the
`<scope>-<run-id>-` directory prefix if the execution was interrupted. The
verifier flushes the CSVs and atomically publishes the summary last. A
directory without `evidence-summary.json` is incomplete, not a pass. The
SQLite index stays on local scratch storage. Verify the smoke files are
readable after the job exits, then copy the formal files via the approved
private reader before teardown. Capture the formal k6 JSON and both execution
results separately. Do not dump CSVs into logs or give the verifier write
privileges to the database or receipt table. Outside the staging job,
explicitly select a local directory for `verify` with `--evidence-dir` or
`EVIDENCE_DIR`. With the exported files and same tenant and run ID, repeat
reconciliation offline:

```sh
PYTHONPATH=tests/staging-receiver python3 tests/load/verify_staging.py compare \
  --evidence-dir path/to/exported-evidence
```

Use `--scope smoke` for a smoke export. `compare` reports only the CSV
reconciliation; it cannot recheck the SQL backlog gate or replace the original
verification verdict.

### Formal evidence gate

Before accepting formal performance and delivery evidence, retain the exact
execution names returned by the two start commands. Capture the single
`stage: "formal"` JSON object from that `loyalty-load` execution as
`formal-load.json`, and the single `stage: "verify"` JSON object from that
`loyalty-verify` execution as `verify-output.json`. Use the approved console
log sink filtered by execution and container, or `az containerapp job logs
show --execution … --container …` while the named replica's logs are still
available. Never substitute the latest execution's logs. Copy the original
`evidence-summary.json` and both CSVs from the indicated share directory
without editing them.

After the jobs finish, export their execution snapshots into the same private
directory, outside the checkout. The query retains execution identity,
status, timestamps, image, command, args and only the three fixture-related
environment variables. It does not export credential values or references
for other variables:

```sh
EXEC_QUERY='{id:id,name:name,properties:properties.{
  status:status,startTime:startTime,endTime:endTime,template:template.{
    initContainers:initContainers[].{name:name},containers:containers[].{
      name:name,image:image,command:command,args:args,
      env:env[?contains(`["TENANT_ID","LOAD_RUN_ID","LOAD_FIXTURE_ID"]`,name)].{name:name,value:value,secretRef:secretRef}
    }
  }
}}'
az containerapp job execution show --subscription "$APPROVED_SUBSCRIPTION" \
  -g rg-loyalty-hdb-release-stg -n loyalty-load --job-execution-name "$LOAD_EXECUTION" \
  --query "$EXEC_QUERY" -o json > "$FORMAL_EVIDENCE_DIR/load-execution.json" || exit 1
az containerapp job execution show --subscription "$APPROVED_SUBSCRIPTION" \
  -g rg-loyalty-hdb-release-stg -n loyalty-verify --job-execution-name "$VERIFY_EXECUTION" \
  --query "$EXEC_QUERY" -o json > "$FORMAL_EVIDENCE_DIR/verify-execution.json" || exit 1
```

From the same clean candidate checkout, pass the retained source and image
gate evidence and the approved subscription UUID:

```sh
PYTHONPATH=.:tests/staging-receiver python3 tests/load/verify_release_evidence.py \
  --evidence-dir "$FORMAL_EVIDENCE_DIR" --image-evidence-dir "$EVIDENCE_DIR/published-images" \
  --source-evidence "$EVIDENCE_DIR/source-gate.json" --subscription-id "$APPROVED_SUBSCRIPTION" \
  --tenant-id "$TENANT_ID" \
  --run-id "$LOAD_RUN_ID" --fixture-id "$LOAD_FIXTURE_ID"
```

The gate rechecks the six retained scan reports and requires both successful,
ordered executions to use the scanned verifier digest and the specified
tenant and run (and the fixture on the load job). It matches the verifier's
console result to the mounted summary, reapplies load thresholds, verifies
the original SQL success and CSV hashes, and independently reconciles all
270,000 delivery and acknowledgment records. A failed or missing check cannot
be replaced with a passing `compare` report or a smoke run. The exports must
come from the authorized operator; this offline consistency check does not
authenticate the exports, check which application revisions served traffic,
query the live backlog, or replace approval and recovery gates.

## Optional synthetic API replay check (not PITR)

Set `TENANT_ID`, a new `LOAD_RUN_ID` and `REPLAY_EXPIRES_EPOCH` (an absolute UNIX
second sufficiently beyond the planned check, no more than seven days ahead).
Generate the three-command synthetic earn/redemption/partial-return manifest
offline, with no bearer:

```sh
python3 tests/load/run_staging.py replay-manifest
```

Retain its compact JSON and `manifest_sha256` outside the job; the hash covers
the canonical, sorted, compact JSON bytes of `manifest`. Execute `args:
["replay"]` with the HTTP environment above and the same `LOAD_RUN_ID`,
`REPLAY_EXPIRES_EPOCH` and `REPLAY_MANIFEST_SHA256`. It rejects a mismatched
manifest hash, reuses the same request bodies and idempotency keys, checks each
response and retry, and verifies transaction IDs, wallet sequence and balance.
On an untouched stamp it should apply three writes; a second run with the same
manifest should apply none. A partially present prefix can be completed.

This only checks synthetic command replay through the current API. It does not
write or read `requestjournal` (`JOURNAL_TABLE_URL` is not used), recover the
full accepted request stream, freeze writers/relay, restore PostgreSQL, or
prove restored Outbox receipt deduplication, RPO or RTO. Those require the
separately approved journal, restore, and evidence-export procedure.

## Local physical PITR rehearsal

The local rehearsal uses PostgreSQL 17 utilities on `PATH`, OpenSSL, Python 3,
and the built API and worker:

```sh
cargo build --release --locked --workspace
python3 tests/load/run_local_pitr.py --evidence-dir /path/to/new-evidence-directory
```

The script starts a disposable cluster on a private Unix socket, takes and
verifies a physical base backup, commits a synthetic earn, and sets a named
WAL restore point. It then commits a redemption and partial return and waits
for the real worker to deliver all three events over local HTTPS. It stops
the source, restores the backup plus archived WAL to the named point, and
checks the read-only prefix before enabling writes. All commands are retried
with the original payload and idempotency key: one is already present and two
must be reapplied. The recovered ledger, wallet, lot, idempotency, and Outbox
business fields must match the source, with sequence 3 and balance 75.

The independent local receiver commits its receipts to a file outside both
clusters before returning 2xx. The restored worker must acknowledge all three
redeliveries without changing any receipt body or original timestamp. The
evidence directory retains the manifest, both snapshots, restore point,
receipt store, and summary. This is a synthetic PostgreSQL rehearsal, not
HorizonDB recovery evidence or an RPO/RTO measurement. It keeps the lot
unexpired throughout. The steady-state 60-second delivery gate does not apply
to PITR receipts, which may predate the recreated Outbox rows.

To exercise a lot that expired before recovery, use a separate evidence directory:

```sh
python3 tests/load/run_local_pitr.py --historical-expiry --evidence-dir /path/to/new-expiry-evidence
```

This mode seeds the disposable database with three commands at business times
before a synthetic lot's expiry. It captures the committed request payloads and
`tx_epoch` values in `historical-journal.json` in contiguous wallet commit order.
It verifies the exact file SHA-256, wallet identity, and ordered entries before
promoting the restored database and again before replay. A rolled-back probe submits the missing
redemption using the current clock and must return `INSUFFICIENT_BALANCE`
without changing the restored state. Using the captured business times instead
must recover the original transaction epochs, wallet, lots, ledger, and Outbox;
all three HTTPS redeliveries must also leave the original receipts unchanged.

The Lean release conformance runner compares this journal handling and real
PostgreSQL replay from two logical prefix snapshots with the Lean wallet model.
That check does not replace the physical WAL rehearsal above.

Historical commands go through the ledger SQL function only in the disposable
cluster; no production API option accepts a supplied business time. A journal
captured from this synthetic source is not proof of a complete, independent
production request journal. HorizonDB still needs an approved journal, a
write freeze, historical policy validation, reconciliation, and measured RPO/RTO.

## Same-region HorizonDB staging PITR drill

This is a separate release gate for **one synthetic wallet** in approved,
private HorizonDB staging. It is not a production recovery, a cross-region
failover, or part of the load test. The SQL exporter and offline verifier do
not provision Azure resources, change access, or execute replay. Only
authorized operators may run the drill under the approved change, cost,
cleanup, and RPO/RTO limits. Stop if any prerequisite or capture fails.

### Before the drill

- Agree on the source and a distinct restored cluster in the same approved
  subscription and region, the private diagnostic path, the write/relay
  fences, and the recovery budgets. Retain the candidate's full Git SHA and
  use synchronized UTC clocks across the journal, Azure, and application.
- Choose a fresh `RUN_ID` of 1–40 ASCII letters, digits, hyphens or
  underscores for the synthetic `TENANT_ID`. Use `WALLET_ID="bench-replay-$RUN_ID"`.
  Reserve this wallet and its event prefix `tx:$WALLET_ID-` exclusively for
  the drill; check for prefix collisions with other runs.
- Arrange the separately approved writer for the independent `requestjournal`
  and a separately reviewed historical replay procedure scoped to this
  tenant, wallet, and the restored cluster. Neither is provided by the
  staging jobs or normal API. The journal must survive loss of the source
  database and record the complete accepted command sequence independently
  of its SQL snapshot. Validate that the historical path preserves the
  original authorized request and business time under the approved policy.
  Do not substitute the local SQL fixture, the current-time API replay
  check, or direct table edits.
- Confirm an approved **SELECT-only** PostgreSQL login on both endpoints
  with `CONNECT`, `USAGE` on `loyalty`, and `SELECT` on `wallet`, `point_lot`,
  `ledger_tx`, `lot_entry`, `idempotency_index`, `command_result`, `tx_lookup`,
  and `outbox`. The stock `loyalty_stage_verify` from the load bootstrap
  lacks `idempotency_index` and `tx_lookup` access. If no approved identity
  has the required read access, stop; do not add grants, use the app or relay
  role, or bypass RLS. Use a separate approved Table Data Reader for receipts.

### Drill and capture order

1. Keep the relay fenced while establishing the restore point. Accept exactly
   these original commands in order, with no interfering writes or expiry sweep:

   | Wallet sequence | Command | Transaction ID and idempotency key | Balance |
   | --- | --- | --- | --- |
   | 1 | Earn 100 | `$WALLET_ID-earn` (also the lot ID) | 100 |
   | 2 | Redeem 40 | `$WALLET_ID-redeem` | 60 |
   | 3 | PartialReturn 15 against the redeem | `$WALLET_ID-return` | 75 |

   Record `restore_point_at` **after** the Earn was accepted and committed,
   **before** the Redeem was accepted and committed, and **before** the Earn's
   delivery acknowledgment. Leave enough time between commits to select that
   point unambiguously. The three original business times and acceptances must
   precede the Earn lot's expiry; the expiry must precede the fault.
2. Retain `historical-journal.json` from the independent writer, using the
   historical journal schema `2`: `tenant_id`, `wallet_id`, and `entries` in
   wallet commit order. Each entry has `wallet_seq`, the original `command`
   (including `step: 1` and `tx_time` as the business epoch), and `accepted_at`
   (the UTC ISO 8601 time of durable original acceptance, not request arrival
   or a replay timestamp). Retain the SHA-256 of the **exact file bytes**
   independently, before restore or replay. Do not regenerate the journal
   from the source SQL export or reformat it after hashing.
3. Let the original relay deliver all three events to the independent
   receiver. Each receipt timestamp must fall between original acceptance and
   its SQL delivery acknowledgment. Confirm that all three acknowledgments
   committed **before** `fault_at`. Once the lot has expired,
   induce the approved simulated outage and record `fault_at`; fence source
   writes and the relay while keeping the private diagnostic read path.
   With the source frozen, export `source.json` and `receipts-before.csv`
   **before submitting** the restore. The frozen wallet must have sequence 3,
   balance 75, and three acknowledged Outbox events.
4. Follow the official [Azure HorizonDB point-in-time restore procedure][hdb-pitr]:
   select **a custom restore point** and restore to a **new cluster in the same
   region**. Check the source's configured [backup retention][hdb-retention];
   the point must be within retention and at least five minutes before
   submission. Record `restore_started_at` and `restore_completed_at` from
   the actual operation. Keep normal writers and the target relay fenced.
   After successful restore, export `restore-target.json` **before** any
   replay or redelivery. Require just the original Earn (sequence 1, balance
   100, one pending Outbox event with `published_at: null`).
5. Run the [offline gate](#retained-evidence-and-offline-gate) with
   `--phase pre-replay` while the target is still fenced. Require
   `pre_replay_verified` before using the approved historical procedure to
   replay only the missing suffix (Redeem, then PartialReturn), preserving
   original IDs, request payloads and business epochs despite the lot having
   expired by recovery time. The existing Earn must not create another write.
   Use only the restored relay and the original durable receipt store for
   redelivery. Require three restored SQL acknowledgments and corroborate
   deduplication at the receiver (204, not a new 201); original receipt keys,
   digests, and UTC timestamps must be unchanged. The steady-state 60-second
   delivery SLO is not applicable to these original receipts, which predate
   the replay.
6. After replay and redelivery complete, export `recovered.json` from the
   restored cluster and `receipts-after.csv` from the same independent store.
   Run the offline gate with `--phase pre-restart` and require
   `pre_restart_verified` **before** restarting the private application
   service against the restored cluster. Run the approved smoke check
   without changing the drill wallet or its receipts. Record
   `service_ready_at` only after reconciliation and the restart smoke
   succeed; restore completion is not service readiness. Then run the
   complete gate and require `passed`.

[hdb-pitr]: https://learn.microsoft.com/azure/horizondb/backup-restore/how-to-restore-custom-restore-point
[hdb-retention]: https://learn.microsoft.com/azure/horizondb/backup-restore/concepts-backup-restore

### Retained evidence and offline gate

Store all evidence outside the checkout in a fresh, approved private directory
(`EVIDENCE_DIR`). From the private diagnostic path, configure libpq for the
intended endpoint and approved login with `sslmode=verify-full` and trusted CA.
Do not put credentials on the command line or in exports or logs. Run from the
repository root (shown for the source; select the restored endpoint and the
corresponding filenames for the next two captures):

```sh
(
  umask 077
  set -C
  psql -XwqAt -v tenant_id="$TENANT_ID" -v wallet_id="$WALLET_ID" \
    -f tests/load/export_recovery_snapshot.sql > "$EVIDENCE_DIR/source.json"
)
```

Require a successful exit and one JSON object; an empty or partial file is
not evidence. The exporter runs one repeatable-read, read-only transaction
with tenant RLS context and UTC timestamps. It retains only the eight
historical ledger business projections and `outbox_delivery` (event ID, UTC
acknowledgment time or `null`, and SHA-256 of the exact worker-envelope
`jsonb::text`). An unknown wallet yields empty lists, not a valid drill
snapshot. The exporter rejects IDs outside the `bench-replay-` naming
convention. This is a safeguard against accidental input, not proof that the
wallet is synthetic; never point this at member data. Physical write times
and member records are not part of the ledger comparison.

Use [`verify_staging.collect_receipts`](verify_staging.py) with the tenant,
start prefix `tx:$WALLET_ID-`, and `expected=3`, or an approved equivalent
read-only export of the same three events. Retain the exact `RECEIPT_FIELDS`
header and original Table timestamps in both CSVs:

```csv
tenant_id,event_id,received_at,payload_sha256,partition_key,row_key
```

Do not assemble those rows from SQL, refresh their timestamps, or discard
unexpected matches to force a count. Retain the independent journal/hash,
the raw Azure operation originals (resource IDs, region, selected timestamp,
operation status and timing), the authorization records, and the application
and receiver outcomes separately under operator control. They substantiate
the normalized timeline; do not infer a live restore, same-region placement,
authentic evidence, or approvals from an offline pass.

Create `drill.json` with `schema: 1`, `environment: "azure-horizondb-staging"`,
`source_sha`, `tenant_id`, `run_id`, `source_cluster_id`, `restored_cluster_id`,
and the UTC ISO 8601 fields `fault_at`, `restore_point_at`, `restore_started_at`
and `restore_completed_at`. Add `service_ready_at` only after the restart
smoke check. Use the full Azure resource IDs and the exact candidate commit
SHA. Run from the clean candidate checkout, replacing `complete` with the
phase for the current step:

```sh
PYTHONPATH=.:tests/staging-receiver python3 tests/load/verify_recovery_evidence.py \
  --phase complete --evidence-dir "$EVIDENCE_DIR" --tenant-id "$TENANT_ID" --run-id "$RUN_ID" \
  --source-cluster-id "$SOURCE_CLUSTER_ID" --restored-cluster-id "$RESTORED_CLUSTER_ID" \
  --journal-sha256 "$JOURNAL_SHA256" \
  --max-rpo-seconds "$MAX_RPO_SECONDS" --max-rto-seconds "$MAX_RTO_SECONDS"
```

Take the IDs, digest, and limits from the approved records, not solely from
the evidence under test. Retain the verdict from each phase separately:

| Phase | Evidence required | Success status |
| --- | --- | --- |
| `pre-replay` | Drill timeline through restore, original journal and receipts, frozen source and restored prefix | `pre_replay_verified` |
| `pre-restart` | All pre-replay evidence plus recovered snapshot and receipts after redelivery | `pre_restart_verified` |
| `complete` (default) | All pre-restart evidence plus `service_ready_at` after the restart smoke | `passed` |

Intermediate phases fail if the evidence already exceeds either budget,
but they do not report final RPO/RTO or count as release evidence. They
neither authorize nor execute a replay or restart. The conservative
observed **RPO** is `fault_at` minus the last recovered original `accepted_at`;
report that separately from the **zero lost drill commits** and the backup
gap (`fault_at` minus `restore_point_at`). Observed **RTO** is `service_ready_at`
minus `fault_at`, including any wait to submit, restore, replay, reconciliation,
and restart smoke. Neither measurement represents a production guarantee.
