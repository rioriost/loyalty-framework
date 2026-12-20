#!/usr/bin/env python3
"""Rehearse PITR, request replay, and receipt deduplication on a disposable PostgreSQL 17.

The historical fixture preserves commit order and business epochs, not physical
write times. Its captured digest is checked against the exact journal file bytes.
"""
import argparse
import base64
from contextlib import closing, contextmanager
from functools import partial
from hashlib import sha256
import hmac
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import sqlite3
import ssl
import subprocess
import tempfile
import threading
import time

from run_staging import canonical_json, replay_manifest, snapshot


ROOT = Path(__file__).resolve().parents[2]
TENANT = "local-pitr-synthetic"
TARGET = "loyalty_pitr_rehearsal_target"
STAMP_ENV = {"ISOLATION_MODE": "DeploymentStamp", "TENANT_ID": TENANT}
LOCAL_ENV = {"PATH": os.environ["PATH"], "LC_ALL": "C"}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(*args, cwd=None, input=None):
    result = subprocess.run(args, cwd=cwd, env=LOCAL_ENV, input=input, text=True, capture_output=True, timeout=60)
    require(result.returncode == 0, f"{args[0]} failed: {(result.stderr or result.stdout).strip()}")
    return result.stdout.strip()


def pg(endpoint, *args, input=None):
    socket, port = endpoint
    return run("psql", "-XwAt", "-v", "ON_ERROR_STOP=1", "-h", socket, "-p", str(port),
               "-U", "postgres", "-d", "postgres", *args, input=input)


def sql(socket, query):
    return pg(socket, "-c", query)


def wait_for(label, check, timeout=20):
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        if value := check():
            return value
        time.sleep(0.1)
    raise RuntimeError(f"Timed out: {label}")


@contextmanager
def postgres(data, endpoint, *options):
    socket, port = endpoint
    opts = shlex.join(["-h", "", "-k", str(socket), "-p", str(port),
                       "-c", "unix_socket_permissions=0700", *options])
    log = data.with_suffix(".log")
    try:
        run("pg_ctl", "-D", data, "-l", log, "-o", opts, "-w", "-t", "25", "start")
        yield
    finally:
        if (data / "postmaster.pid").exists():
            run("pg_ctl", "-D", data, "-w", "-t", "20", "-m", "fast", "stop")


@contextmanager
def service(binary, endpoint, login, log, **settings):
    socket, port = endpoint
    dsn = f"host={socket} port={port} dbname=postgres user={login} sslmode=disable"
    with log.open("w") as output, subprocess.Popen(
        [binary], env={**LOCAL_ENV, **STAMP_ENV, "PG_DSN": dsn, **settings},
        stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
    ) as child:
        try:
            yield child
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()


@contextmanager
def api(binary, socket, log, signing_key):
    with service(binary, socket, "pitr_api", log, LOYALTY_API_MODE="production",
                 LOYALTY_API_BIND="127.0.0.1:0", LOYALTY_AUTH_HS256_KEY=signing_key,
                 LOYALTY_AUTH_ISSUER="local-pitr", LOYALTY_AUTH_AUDIENCE="loyalty-api") as child:
        def listening():
            text = log.read_text()
            require(child.poll() is None, f"API stopped during startup: {text.strip()}")
            return re.search(r"listening on http://127\.0\.0\.1:(\d+)", text)

        yield int(wait_for("API startup", listening)[1])


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def bearer(key):
    header = encode(canonical_json({"alg": "HS256", "typ": "JWT"}))
    claims = encode(canonical_json({
        "iss": "local-pitr", "aud": "loyalty-api", "sub": "pitr-client", "tenant_id": TENANT,
        "exp": int(time.time()) + 300, "roles": ["loyalty.read", "loyalty.write"],
    }))
    data = b".".join((header, claims))
    return (data + b"." + encode(hmac.digest(key.encode(), data, "sha256"))).decode()


def post(port, token, command, *, replay, sequence, balance):
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as conn:
        conn.request("POST", command["path"], body=canonical_json(command["body"]), headers={
            "Authorization": f"Bearer {token}", "Content-Type": "application/json",
            "Idempotency-Key": command["idempotency_key"],
        })
        response = conn.getresponse()
        body = response.read()
        require(response.status == 200, f"Command {sequence} returned HTTP {response.status}: {body!r}")
    result = json.loads(body)
    require(result["idempotent_replay"] is replay
            and snapshot(result, command["body"]["wallet_id"], sequence, balance),
            f"Unexpected result for command {command['idempotency_key']}")


def historical_commands(manifest, expires):
    commands = []
    for offset, (kind, request) in enumerate(zip(
            ("Earn", "Redeem", "PartialReturn"), manifest["commands"], strict=True)):
        body = request["body"]
        commands.append({
            "step": 1, "kind": kind, "tx_id": body["tx_id"], "idempotency_key": request["idempotency_key"],
            "tx_time": expires - 3 + offset, "points": body["points"],
            "lot_id": body.get("lot_id"), "expires_at": body.get("expires_epoch"),
            "ref_tx_id": body.get("ref_tx_id"),
        })
    return commands


def post_fixture_command(database, tenant, wallet, command, *, probe_now=False):
    # Use only the disposable database. The current-time negative control must not leave an idempotency record.
    result = database("-q", "-v", f"tenant={tenant}", "-v", f"wallet={wallet}",
                      "-v", f"command={canonical_json(command).decode()}", "-v", f"probe_now={str(probe_now).lower()}",
                      "-f", "-", input=r"""
BEGIN;
SET LOCAL ROLE loyalty_app_role;
SELECT set_config('app.tenant_id', :'tenant', true) AS tenant_context \gset
WITH fixture AS (
    SELECT CASE WHEN :'probe_now'::boolean
                THEN jsonb_set(:'command'::jsonb, '{tx_time}',
                               to_jsonb(floor(extract(epoch FROM statement_timestamp()))::bigint))
                ELSE :'command'::jsonb END AS command
)
SELECT loyalty.post_wallet_command(:'tenant', :'wallet', command)
       || jsonb_build_object('fixture_tx_time', command->'tx_time')
FROM fixture;
\if :probe_now
ROLLBACK;
\else
COMMIT;
\endif
""")
    return json.loads(result)


def check_fixture_result(result, *, replay, sequence, balance):
    require(result["status"] == "OK" and result["idempotent_replay"] is replay
            and (result["wallet_seq"], result["available_balance"]) == (sequence, balance),
            f"Historical fixture command did not match sequence {sequence} and balance {balance}")


def capture_journal(path, before, tenant, wallet, commands):
    receipts = {row["idempotency_key"]: row for row in before["idempotency_index"]}
    entries = []
    for seq, row in enumerate(sorted(before["ledger_tx"], key=lambda tx: tx["wallet_seq"]), start=1):
        key = row["idempotency_key"]
        receipt = receipts.get(key, {})
        request = receipt.get("request_payload")
        require(row["wallet_id"] == wallet and row["wallet_seq"] == seq
                and receipt.get("tx_id") == row["tx_id"] and receipt.get("status_code") == 200
                and isinstance(request, dict) and request.get("wallet_id") == wallet
                and isinstance(request.get("command"), dict)
                and request["command"].get("idempotency_key") == key
                and request["command"].get("tx_id") == row["tx_id"],
                "Historical fixture lacks the matching successful request in contiguous wallet commit order")
        entries.append({"wallet_seq": seq, "command": {**request["command"], "step": 1, "tx_time": row["tx_epoch"]}})
    require(entries and [entry["command"] for entry in entries] == commands,
            "Captured request payloads and business times differ from the source fixture")
    journal = {"schema": 2, "tenant_id": tenant, "wallet_id": wallet, "entries": entries}
    encoded = canonical_json(journal) + b"\n"
    path.write_bytes(encoded)
    return sha256(encoded).hexdigest()


def read_verified_journal(path, digest, tenant, wallet):
    encoded = path.read_bytes()
    require(hmac.compare_digest(sha256(encoded).hexdigest(), digest),
            "Historical replay journal does not match the captured SHA-256")
    journal = json.loads(encoded)
    require(isinstance(journal, dict) and journal.get("schema") == 2
            and journal.get("tenant_id") == tenant and journal.get("wallet_id") == wallet
            and isinstance(journal.get("entries"), list) and journal["entries"],
            "Historical replay journal does not match the expected schema and tenant wallet")
    commands = []
    keys, transactions = set(), set()
    for seq, entry in enumerate(journal["entries"], start=1):
        command = entry.get("command") if isinstance(entry, dict) else None
        require(isinstance(command, dict) and type(entry.get("wallet_seq")) is int and entry["wallet_seq"] == seq
                and type(command.get("tx_time")) is int and command["tx_time"] >= 0
                and command.get("step") == 1,
                "Historical replay journal is missing an entry, commit sequence, or business epoch")
        key, tx_id = command.get("idempotency_key"), command.get("tx_id")
        require(isinstance(key, str) and key and key not in keys
                and isinstance(tx_id, str) and tx_id and tx_id not in transactions,
                "Historical replay journal contains missing or duplicate posting identifiers")
        keys.add(key)
        transactions.add(tx_id)
        commands.append(command)
    return commands


def replay_historical_journal(database, path, digest, tenant, wallet, *, prefix_length):
    # Validate the entire captured file before the first write, even if the prefix is already present.
    commands = read_verified_journal(path, digest, tenant, wallet)
    require(type(prefix_length) is int and 0 <= prefix_length <= len(commands),
            "Restored prefix length is outside the captured journal")
    results = []
    for seq, command in enumerate(commands, start=1):
        result = post_fixture_command(database, tenant, wallet, command)
        already_present = seq <= prefix_length
        require(result["status"] == "OK" and result["idempotent_replay"] is already_present
                and result["wallet_seq"] == max(seq, prefix_length)
                and (result["deltas"] == [] if already_present
                     else result["transaction"]["tx_time"] == command["tx_time"]),
                f"Historical replay diverged at journal commit sequence {seq}")
        results.append(result)
    return results


def store_rows(store, statement):
    with closing(sqlite3.connect(store)) as conn:
        return conn.execute(statement).fetchall()


@contextmanager
def receiver(scratch, store, token, failures):
    run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
        "-subj", "/CN=Loyalty PITR CA", "-addext", "basicConstraints=critical,CA:TRUE",
        "-keyout", "ca.key", "-out", "ca.pem", cwd=scratch)
    run("openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=loyalty-pitr",
        "-keyout", "receiver.key", "-out", "receiver.csr", cwd=scratch)
    extensions = scratch / "receiver.ext"
    extensions.write_text("basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\n"
                          "subjectAltName=IP:127.0.0.1\n")
    run("openssl", "x509", "-req", "-in", "receiver.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "1", "-extfile", extensions,
        "-out", "receiver.pem", cwd=scratch)
    with closing(sqlite3.connect(store)) as conn, conn:
        conn.executescript("""
            CREATE TABLE receipt (id TEXT PRIMARY KEY, body TEXT NOT NULL, received_ns INTEGER NOT NULL);
            CREATE TABLE attempts (id TEXT NOT NULL, status INTEGER NOT NULL);
        """)

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_POST(self):
            status = 500
            try:
                require(self.path == "/events" and self.headers["Authorization"] == f"Bearer {token}",
                        "Unexpected local receiver destination or token")
                size = int(self.headers["Content-Length"])
                require(0 < size <= 65536, "Unexpected local event size")
                event = json.loads(self.rfile.read(size))
                key = sha256(canonical_json([TENANT, event["event_id"]])).hexdigest()
                require(event["tenant_id"] == TENANT and key == self.headers["Idempotency-Key"],
                        "Mismatched tenant or delivery idempotency key")
                body = canonical_json(event).decode()
                with closing(sqlite3.connect(store)) as conn, conn:
                    stored = conn.execute("SELECT body FROM receipt WHERE id = ?", (key,)).fetchone()
                    if stored is None:
                        conn.execute("INSERT INTO receipt VALUES (?, ?, ?)", (key, body, time.time_ns()))
                        status = 201
                    else:
                        require(stored[0] == body, f"Replayed event differs: {event['event_id']}")
                        status = 204
                    conn.execute("INSERT INTO attempts VALUES (?, ?)", (key, status))
            except (KeyError, ValueError, RuntimeError, OSError, sqlite3.Error) as error:
                failures.append(str(error))
                status = 500
            self.send_response(status)
            self.end_headers()

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(scratch / "receiver.pem", scratch / "receiver.key")
        server.socket = context.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            yield {
                "LOYALTY_WORKER_MODE": "outbox",
                "OUTBOX_DELIVERY_URL": f"https://127.0.0.1:{server.server_port}/events",
                "OUTBOX_DELIVERY_TOKEN": token,
                "OUTBOX_DELIVERY_CA_FILE": str(scratch / "ca.pem"),
            }
        finally:
            server.shutdown()
            thread.join()


def tenant_snapshot(database, tenant, *, historical_expiry):
    # Historical replay preserves the business clock, not physical write or delivery timestamps.
    projections = {
        "wallet": "wallet_id, wallet_seq, available_balance, pending_balance, review_debt_total",
        "point_lot": "lot_id, source_tx_id, earned_epoch, expires_epoch, initial_points,"
                     " remaining_points, expired_points, clawed_back_points",
        "ledger_tx": "wallet_id, tx_id, wallet_seq, tx_kind, net_points, ref_tx_id, idempotency_key, deltas,"
                     " actor_id, approver_id, review_shortfall, adjustment_reason",
        "lot_entry": "entry_id, tx_id, lot_id, delta_points, reason, returnable_remaining, alloc_seq",
        "idempotency_index": "idempotency_key, tx_id, status_code, request_payload",
        "command_result": "wallet_id, idempotency_key, tx_id, status_code, response_json",
        "tx_lookup": "wallet_id, tx_id, tx_kind, net_points",
        "outbox": "tenant_id, event_id, wallet_id, wallet_seq, event_type, payload_json AS payload",
    }
    if historical_expiry:
        projections["ledger_tx"] += ", tx_epoch"
    snapshot_fields = ", ".join(
        f"'{table}', (SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)), '[]') "
        f"FROM (SELECT {fields} FROM loyalty.{table} WHERE tenant_id = :'tenant') r)"
        for table, fields in projections.items()
    )
    return json.loads(database("-q", "-v", f"tenant={tenant}", "-f", "-",
                               input=f"SELECT jsonb_build_object({snapshot_fields});"))


def wait_for_ack(socket, worker, log, failures, count):
    def acknowledged():
        if failures:
            raise RuntimeError(f"Receiver error: {failures[0]}")
        if (status := worker.poll()) is not None:
            raise RuntimeError(f"Outbox worker exited ({status}): {log.read_text().strip()}")
        return sql(socket, "SELECT count(*) FROM loyalty.outbox "
                   f"WHERE tenant_id = '{TENANT}' AND published_at IS NOT NULL") == str(count)

    wait_for(f"all {count} events acknowledged", acknowledged)


def save(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def rehearse(scratch, socket_dir, evidence, bin_dir, *, historical_expiry):
    source, restored, archive = (
        scratch / name for name in ("source", "restored", "archive")
    )
    primary_socket, restore_socket = ((socket_dir / name, 5432) for name in ("primary", "restore"))
    for directory, _ in (primary_socket, restore_socket):
        directory.mkdir(mode=0o700)
    source_db, restored_db = (partial(pg, endpoint) for endpoint in (primary_socket, restore_socket))
    archive.mkdir()
    quoted_archive = shlex.quote(str(archive))
    store = evidence / "receipt-store.sqlite"
    signing_key = secrets.token_hex(32)
    expires = int(time.time()) + (-600 if historical_expiry else 3600)
    manifest = replay_manifest(TENANT, "local-pitr", expires)
    digest = sha256(canonical_json(manifest)).hexdigest()
    save(evidence / "manifest.json", {"manifest": manifest, "sha256": digest})
    commands = manifest["commands"]
    wallet = manifest["wallet_id"]
    journal_path = evidence / "historical-journal.json"
    historical = historical_commands(manifest, expires) if historical_expiry else []
    journal_digest = None
    token = bearer(signing_key)
    failures = []
    receipts_sql = "SELECT id, body, received_ns FROM receipt ORDER BY id"
    start = time.monotonic()
    run("initdb", "-D", source, "-A", "trust", "-U", "postgres", "--no-locale", "--encoding=UTF8")

    with receiver(scratch, store, secrets.token_hex(32), failures) as worker_settings:
        with postgres(source, primary_socket, "-c", "archive_mode=on", "-c",
                      f"archive_command=test ! -f {quoted_archive}/%f && cp %p {quoted_archive}/%f"):
            for migration in sorted((ROOT / "db/migrations").glob("*.sql")):
                pg(primary_socket, "-f", migration)
            pg(primary_socket, "-c", """
                CREATE ROLE pitr_api LOGIN NOINHERIT NOBYPASSRLS;
                GRANT loyalty_app_role TO pitr_api;
                CREATE ROLE pitr_worker LOGIN NOINHERIT NOBYPASSRLS;
                GRANT loyalty_outbox_role TO pitr_worker;
            """)
            run("pg_basebackup", "-w", "-h", primary_socket[0], "-p", str(primary_socket[1]),
                "-U", "postgres", "-D", restored, "-X", "stream", "-c", "fast")
            run("pg_verifybackup", restored)
            if historical_expiry:
                for seq, (command, request) in enumerate(zip(historical, commands, strict=True), start=1):
                    result = post_fixture_command(source_db, TENANT, wallet, command)
                    check_fixture_result(result, replay=False, sequence=seq, balance=request["balance_after"])
                    if seq == 1:
                        lsn = sql(primary_socket, f"SELECT pg_create_restore_point('{TARGET}')")
            else:
                with api(bin_dir / "loyalty-api", primary_socket, scratch / "api-source.log", signing_key) as port:
                    post(port, token, commands[0], replay=False, sequence=1, balance=100)
                    lsn = sql(primary_socket, f"SELECT pg_create_restore_point('{TARGET}')")
                    for seq, command in enumerate(commands[1:], start=2):
                        post(port, token, command, replay=False, sequence=seq, balance=command["balance_after"])
            log = scratch / "worker-source.log"
            with service(bin_dir / "loyalty-worker", primary_socket, "pitr_worker", log, **worker_settings) as worker:
                wait_for_ack(primary_socket, worker, log, failures, 3)
            before = tenant_snapshot(source_db, TENANT, historical_expiry=historical_expiry)
            if historical_expiry:
                journal_digest = capture_journal(journal_path, before, TENANT, wallet, historical)
            receipts = store_rows(store, receipts_sql)
            require(len(before["outbox"]) == len(receipts) == 3
                    and all(event["wallet_seq"] == i for i, event in enumerate(
                        sorted(before["outbox"], key=lambda event: event["wallet_seq"]), start=1)),
                    "Original wallet did not produce three distinct events")
            require(sorted(json.loads(body)["event_id"] for _, body, _ in receipts)
                    == sorted(event["event_id"] for event in before["outbox"])
                    and all(json.loads(body) in before["outbox"] for _, body, _ in receipts),
                    "Original SQL events do not match independent receipts")
            save(evidence / "source.json", {"ledger": before, "receipts": receipts})
            last_segment = sql(primary_socket, "SELECT pg_walfile_name(pg_current_wal_insert_lsn())")
            sql(primary_socket, "SELECT pg_switch_wal()")
            wait_for("archive of the WAL segment with the original delivery acknowledgments",
                     lambda: (source / "pg_wal/archive_status" / f"{last_segment}.done").is_file()
                     and (archive / last_segment).is_file())

        restore_started = time.monotonic()
        (restored / "recovery.signal").touch()
        with postgres(restored, restore_socket, "-c", "archive_mode=off",
                      "-c", f"restore_command=cp {quoted_archive}/%f %p",
                      "-c", f"recovery_target_name={TARGET}", "-c", "recovery_target_action=pause"):
            wait_for("WAL recovery paused at the named target", lambda: sql(restore_socket,
                "SELECT pg_is_in_recovery() AND pg_get_wal_replay_pause_state() = 'paused'") == "t")
            replay_lsn = sql(restore_socket, "SELECT pg_last_wal_replay_lsn()")
            require(replay_lsn == lsn, f"WAL replay stopped at {replay_lsn}, expected {lsn}")
            prefix = tenant_snapshot(restored_db, TENANT, historical_expiry=historical_expiry)
            require(prefix["wallet"] == [{**before["wallet"][0], "wallet_seq": 1, "available_balance": 100}]
                    and len(prefix["ledger_tx"]) == len(prefix["idempotency_index"]) == len(prefix["outbox"]) == 1
                    and prefix["ledger_tx"][0]["tx_id"] == commands[0]["idempotency_key"]
                    and prefix["point_lot"][0]["remaining_points"] == 100
                    and sql(restore_socket, "SELECT count(*) FROM loyalty.outbox WHERE published_at IS NOT NULL") == "0",
                    "Restore target must retain just the earn, before its Outbox acknowledgment")
            save(evidence / "restore-target.json", {"name": TARGET, "lsn": lsn, "ledger": prefix})
            if historical_expiry:
                entries = read_verified_journal(journal_path, journal_digest, TENANT, wallet)
            sql(restore_socket, "SELECT pg_wal_replay_resume()")
            wait_for("restored database promotion", lambda: sql(restore_socket, "SELECT NOT pg_is_in_recovery()") == "t")
            expiry_evidence = {}
            if historical_expiry:
                probe = post_fixture_command(restored_db, TENANT, wallet, entries[1], probe_now=True)
                save(evidence / "current-time-probe.json", probe)
                require(probe["fixture_tx_time"] >= expires and probe["status"] == "ERROR"
                        and probe["error_code"] == "INSUFFICIENT_BALANCE",
                        "Current-time replay of the historical redemption must fail after lot expiry")
                require(tenant_snapshot(restored_db, TENANT, historical_expiry=True) == prefix,
                        "The rolled-back current-time probe changed the restored state")
                replayed = replay_historical_journal(
                    restored_db, journal_path, journal_digest, TENANT, wallet, prefix_length=1
                )
                for seq, (result, request) in enumerate(zip(replayed, commands, strict=True), start=1):
                    check_fixture_result(result, replay=(seq == 1), sequence=seq, balance=request["balance_after"])
                committed = tenant_snapshot(restored_db, TENANT, historical_expiry=True)
                for result in replay_historical_journal(
                        restored_db, journal_path, journal_digest, TENANT, wallet, prefix_length=len(entries)):
                    check_fixture_result(result, replay=True, sequence=len(entries), balance=75)
                require(tenant_snapshot(restored_db, TENANT, historical_expiry=True) == committed,
                        "Reissuing the committed journal changed the recovered ledger or receipts")
                expiry_evidence = {"journal_sha256": journal_digest, "lot_expires_epoch": expires,
                                   "current_time_probe": probe["error_code"],
                                   "current_time_probe_tx_epoch": probe["fixture_tx_time"]}
            else:
                with api(bin_dir / "loyalty-api", restore_socket, scratch / "api-restore.log", signing_key) as port:
                    for seq, command in enumerate(commands, start=1):
                        post(port, token, command, replay=(seq == 1), sequence=seq, balance=command["balance_after"])
                    for command in commands:
                        post(port, token, command, replay=True, sequence=3, balance=75)
            after = tenant_snapshot(restored_db, TENANT, historical_expiry=historical_expiry)
            save(evidence / "restored.json", {"ledger": after})
            different = [table for table in before if before[table] != after[table]]
            require(not different, f"Recovered state differs in: {', '.join(different)}")
            log = scratch / "worker-restore.log"
            with service(bin_dir / "loyalty-worker", restore_socket, "pitr_worker", log, **worker_settings) as worker:
                wait_for_ack(restore_socket, worker, log, failures, 3)
            require(store_rows(store, receipts_sql) == receipts, "Redelivery changed independent receipts")
            attempts = store_rows(store, "SELECT id, status FROM attempts ORDER BY id, status")
            require(attempts == [(key, code) for key, _, _ in receipts for code in (201, 204)],
                    "Each original delivery must produce one new receipt and one deduplicated redelivery")
            save(evidence / "restored.json", {"ledger": after, "attempts": attempts})
            return {
                "environment": "postgresql-17-local-synthetic",
                "manifest_sha256": digest, "target_lsn": lsn, "restored_prefix": 1,
                "replayed_writes": 2, "outbox_acknowledged": 3, "deduplicated_redeliveries": 3,
                "balance": 75, "restore_replay_reconcile_seconds": round(time.monotonic() - restore_started, 3),
                "rehearsal_seconds": round(time.monotonic() - start, 3),
                **expiry_evidence,
            }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin-dir", type=Path, default=ROOT / "target/release")
    parser.add_argument("--evidence-dir", type=Path, required=True, help="New directory for synthetic evidence")
    parser.add_argument("--historical-expiry", action="store_true",
                        help="Exercise expired-lot replay using a synthetic journal in the disposable database")
    args = parser.parse_args()
    bin_dir = args.bin_dir.resolve()
    binaries = {}
    for name in (("loyalty-worker",) if args.historical_expiry else ("loyalty-api", "loyalty-worker")):
        binary = bin_dir / name
        require(binary.is_file(), f"Build {name} first with cargo build --release --locked --workspace")
        with binary.open("rb") as stream:
            binaries[name] = sha256(stream.read()).hexdigest()
    postgres_version = run("initdb", "--version")
    require(re.search(r"\b17\.", postgres_version), "PostgreSQL 17 tools must be on PATH")
    evidence = args.evidence_dir.resolve()
    evidence.mkdir(mode=0o700)
    scratch = ROOT / f".pitr-{secrets.token_hex(6)}"
    scratch.mkdir(mode=0o700)
    try:
        try:
            # Keep sockets private and below macOS's path limit, even from a long checkout path.
            with tempfile.TemporaryDirectory(prefix="loyalty-pitr-sockets-", dir="/tmp") as socket_dir:
                summary = {**rehearse(scratch, Path(socket_dir), evidence, bin_dir,
                                      historical_expiry=args.historical_expiry), "status": "passed"}
        except (RuntimeError, TimeoutError, subprocess.TimeoutExpired, ValueError, OSError) as error:
            for log in scratch.glob("*.log"):
                (evidence / log.name).write_bytes(log.read_bytes())
            summary = {"status": "failed", "error": str(error)}
        summary.update(binary_sha256=binaries, postgres_version=postgres_version)
        save(evidence / "summary.json", summary)
        print(canonical_json(summary).decode())
    finally:
        shutil.rmtree(scratch)
    return 0 if summary["status"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
