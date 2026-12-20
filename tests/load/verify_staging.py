#!/usr/bin/env python3
import argparse
import csv
import hashlib
import json
import math
import os
import re
import sqlite3
import subprocess
import sys
import tempfile
import time
from contextlib import closing
from datetime import datetime, timedelta, timezone
from pathlib import Path

from receipt_contract import parse_table_url, receipt_key

EXPECTED_WRITES = 300 * 900
WRITES_BY_SCOPE = {"formal": EXPECTED_WRITES, "smoke": 1}
MAX_DELAY = timedelta(seconds=60)
LEDGER_FIELDS = ("tenant_id", "event_id", "created_at", "published_at", "payload_sha256")
RECEIPT_FIELDS = ("tenant_id", "event_id", "received_at", "payload_sha256", "partition_key", "row_key")
HEX_DIGEST = re.compile(r"[0-9a-f]{64}")
SQL_REPORT_PREFIX = "OUTBOX_SLO_JSON "
SQL_COUNT_FIELDS = ("observed_writes", "pending_writes", "invalid_deliveries")
SQL_DELAY_FIELDS = ("max_delivery_seconds", "oldest_pending_seconds")
EVIDENCE_ERRORS = (KeyError, OSError, ValueError, csv.Error, sqlite3.Error, subprocess.TimeoutExpired)
EVIDENCE_MOUNT_ENV = "LOYALTY_EVIDENCE_MOUNT"
LIBPQ_OPTIONS = {
    "host": "PGHOST",
    "port": "PGPORT",
    "dbname": "PGDATABASE",
    "user": "PGUSER",
    "password": "PGPASSWORD",
    "sslmode": "PGSSLMODE",
    "sslrootcert": "PGSSLROOTCERT",
    "connect_timeout": "PGCONNECT_TIMEOUT",
}


def prefix(run_id, scope="formal"):
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,40}", run_id):
        raise ValueError("LOAD_RUN_ID must be 1–40 safe ASCII characters")
    return f"tx:bench-stamp-{run_id}-live-" if scope == "formal" else f"tx:bench-smoke-{run_id}-"


def utc_instant(value):
    instant = datetime.fromisoformat(value)
    if instant.utcoffset() != timedelta(0):
        raise ValueError(f"Expected a UTC timestamp, got {value!r}")
    return instant


def indexed_rows(path, fields, tenant, event_prefix, expected):
    with path.open(newline="", encoding="utf-8") as file:
        rows = csv.DictReader(file, strict=True)
        if rows.fieldnames != list(fields):
            raise ValueError(f"{path.name}: unexpected header {rows.fieldnames!r}")
        for row in rows:
            if (None in row or row["tenant_id"] != tenant
                    or any(value is None or (value == "" and key != "published_at") for key, value in row.items())):
                raise ValueError(f"{path.name}:{rows.line_num}: invalid or incomplete row")
            event = row["event_id"]
            suffix = event[len(event_prefix):]
            if (not event.startswith(event_prefix) or len(suffix) > len(str(expected))
                    or not re.fullmatch(r"0|[1-9][0-9]*", suffix) or int(suffix) >= expected):
                raise ValueError(f"{path.name}:{rows.line_num}: unexpected event {event!r}")
            if not HEX_DIGEST.fullmatch(row["payload_sha256"]):
                raise ValueError(f"{path.name}:{rows.line_num}: invalid payload digest")
            yield int(suffix), row


def reconcile(ledger_csv, receipt_csv, index_path, tenant, run_id, expected=EXPECTED_WRITES, scope="formal"):
    event_prefix = prefix(run_id, scope)
    # Reserve the scratch path exclusively; a second run cannot overwrite it.
    index_path.touch(exist_ok=False)
    try:
        with closing(sqlite3.connect(index_path)) as index, index:
            index.execute("""
                CREATE TABLE ledger (
                    id INTEGER PRIMARY KEY,
                    created_at TEXT NOT NULL,
                    digest TEXT NOT NULL
                )
            """)
            index.execute("CREATE TABLE receipts (id INTEGER PRIMARY KEY)")

            max_ack_delay = timedelta(0)
            pending_acks = late_acks = early_acks = 0

            def ledger_records():
                nonlocal max_ack_delay, pending_acks, late_acks, early_acks
                for number, row in indexed_rows(ledger_csv, LEDGER_FIELDS, tenant, event_prefix, expected):
                    created = utc_instant(row["created_at"])
                    if row["published_at"]:
                        delay = utc_instant(row["published_at"]) - created
                        late_acks += delay > MAX_DELAY
                        early_acks += delay < timedelta(0)
                        max_ack_delay = max(max_ack_delay, delay)
                    else:
                        pending_acks += 1
                    yield number, row["created_at"], row["payload_sha256"]

            try:
                ledger_count = index.executemany("INSERT INTO ledger (id, created_at, digest) VALUES (?, ?, ?)",
                                                 ledger_records()).rowcount
            except sqlite3.IntegrityError:
                raise ValueError("Duplicate event ID in ledger export") from None
            max_delay = timedelta(0)
            receipt_count = matched_count = late_receipts = early_receipts = 0
            for number, row in indexed_rows(receipt_csv, RECEIPT_FIELDS, tenant, event_prefix, expected):
                event = row["event_id"]
                if receipt_key(tenant, event) != (row["partition_key"], row["row_key"]):
                    raise ValueError(f"Wrong storage key for receipt: {event}")
                if index.execute("INSERT OR IGNORE INTO receipts VALUES (?)", (number,)).rowcount != 1:
                    raise ValueError(f"Duplicate receipt: {event}")
                received = utc_instant(row["received_at"])
                receipt_count += 1
                matching = index.execute("SELECT created_at, digest FROM ledger WHERE id = ?", (number,)).fetchone()
                if matching is None:
                    continue
                created_at, digest = matching
                if digest != row["payload_sha256"]:
                    raise ValueError(f"Receipt payload digest mismatch: {event}")
                delay = received - utc_instant(created_at)
                late_receipts += delay > MAX_DELAY
                early_receipts += delay < timedelta(0)
                max_delay = max(max_delay, delay)
                matched_count += 1

            outcomes = {
                "missing_ledger_rows": expected - ledger_count,
                "missing_receipt_rows": expected - receipt_count,
                "ledger_without_receipt_rows": ledger_count - matched_count,
                "receipt_without_ledger_rows": receipt_count - matched_count,
                "pending_ack_rows": pending_acks, "late_ack_rows": late_acks, "early_ack_rows": early_acks,
                "late_receipt_rows": late_receipts, "early_receipt_rows": early_receipts,
            }
            return {
                "reconciliation_status": "failed" if any(outcomes.values()) else "passed",
                "ledger_rows": ledger_count, "receipt_rows": receipt_count, "matched_rows": matched_count, **outcomes,
                "max_ack_seconds": max_ack_delay.total_seconds(), "max_receipt_seconds": max_delay.total_seconds(),
            }
    finally:
        index_path.unlink()


def sql_report(stderr, expected):
    reports = [line.removeprefix(SQL_REPORT_PREFIX) for line in stderr.splitlines()
               if line.startswith(SQL_REPORT_PREFIX)]
    if len(reports) != 1:
        raise ValueError("PostgreSQL did not return exactly one Outbox SLO report")
    try:
        report = json.loads(reports[0])
        if (not isinstance(report, dict) or type(report.get("passed")) is not bool
                or any(type(report[name]) is not int or report[name] < 0 for name in SQL_COUNT_FIELDS)
                or any(type(report[name]) not in (int, float) or not math.isfinite(report[name])
                       for name in SQL_DELAY_FIELDS)):
            raise ValueError()
        observed, pending, invalid = (report[name] for name in SQL_COUNT_FIELDS)
        passed = (observed == expected and expected > 0 and pending == invalid == 0
                  and report["oldest_pending_seconds"] <= 60)
        if report["passed"] is not passed or pending + invalid > observed:
            raise ValueError()
    except (KeyError, ValueError, OverflowError):
        raise ValueError("Invalid PostgreSQL Outbox SLO report") from None
    return {"status": "passed" if passed else "slo_failed",
            **{name: report[name] for name in (*SQL_COUNT_FIELDS, *SQL_DELAY_FIELDS)}}


def collect_ledger(path, tenant, event_prefix, expected):
    from psycopg import Error
    from psycopg.conninfo import conninfo_to_dict

    try:
        options = conninfo_to_dict(os.environ["PG_VERIFY_DSN"])
    except Error:
        raise ValueError("Invalid PG_VERIFY_DSN") from None
    if unsupported := options.keys() - LIBPQ_OPTIONS.keys():
        raise ValueError(f"Unsupported PG_VERIFY_DSN options: {', '.join(sorted(unsupported))}")
    if not all(options.get(name) for name in ("host", "dbname", "user")):
        raise ValueError("PG_VERIFY_DSN must specify host, dbname, and user")
    if options.get("sslmode", "verify-full") != "verify-full":
        raise ValueError("PG_VERIFY_DSN requires sslmode=verify-full")
    options.update(sslmode="verify-full")
    options.setdefault("sslrootcert", "/etc/ssl/certs/ca-certificates.crt")
    options["connect_timeout"] = "10"
    env = {"PATH": os.environ.get("PATH", os.defpath), "PGPASSFILE": "/dev/null"}
    env.update({LIBPQ_OPTIONS[key]: value for key, value in options.items()})
    env["PGCLIENTENCODING"] = "UTF8"
    with path.open("xb") as file:
        result = subprocess.run(
            ["psql", "-X", "-w", "-q", "-v", f"tenant_id={tenant}", "-v", f"event_prefix={event_prefix}",
             "-v", f"expected_writes={expected}", "-v", "select_only_login=1", "-v", "export_csv=1", "-v", "report_slo=1",
             "-f", str(Path(__file__).with_name("verify_outbox_slo.sql"))],
            stdout=file, stderr=subprocess.PIPE, text=True, env=env, timeout=600, check=False,
        )
    if result.returncode != 0:
        raise ValueError(f"PostgreSQL Outbox query/export failed (psql exit {result.returncode})")
    return sql_report(result.stderr, expected)


def collect_receipts(path, tenant, start, expected):
    from azure.core.exceptions import AzureError
    from azure.data.tables import TableClient
    from azure.identity import ManagedIdentityCredential

    endpoint, table_name = parse_table_url(os.environ["RECEIPT_TABLE_URL"])
    client_id = os.environ["AZURE_CLIENT_ID"]
    if not client_id.strip():
        raise ValueError("AZURE_CLIENT_ID must identify the user-assigned managed identity")
    end = start[:-1] + "."  # Exclusive successor of the ASCII '-' ending the prefix.
    deadline = time.monotonic() + 40 * 60
    try:
        with ManagedIdentityCredential(client_id=client_id) as credential, \
                TableClient(endpoint, table_name, credential=credential, connection_timeout=5,
                            read_timeout=20, retry_total=2) as table, \
                path.open("x", newline="", encoding="utf-8") as file:
            writer = csv.writer(file)
            writer.writerow(RECEIPT_FIELDS)
            entities = table.query_entities(
                "TenantId eq @tenant and EventId ge @start and EventId lt @end",
                parameters={"tenant": tenant, "start": start, "end": end},
                select=["TenantId", "EventId", "Timestamp", "PayloadSha256", "PartitionKey", "RowKey"],
                results_per_page=1000,
            )
            count = 0
            for page in entities.by_page():
                if time.monotonic() >= deadline:
                    raise ValueError("Receipt export exceeded 40 minutes")
                for entity in page:
                    count += 1
                    if count > expected:
                        raise ValueError(f"Receipt export exceeded {expected} expected rows")
                    stamp = entity.metadata["timestamp"]
                    if not isinstance(stamp, datetime) or stamp.utcoffset() is None:
                        raise ValueError("Table Storage returned an invalid UTC timestamp")
                    writer.writerow((entity["TenantId"], entity["EventId"], stamp.astimezone(timezone.utc).isoformat(),
                                     entity["PayloadSha256"], entity["PartitionKey"], entity["RowKey"]))
            return count
    except AzureError as error:
        raise ValueError(f"Receipt export failed: {type(error).__name__}") from None


def artifact(path):
    with path.open("rb") as file:
        digest = hashlib.file_digest(file, "sha256").hexdigest()
        return {"sha256": digest, "bytes": file.tell()}


def diagnose(mode, ledger, receipt, tenant, run_id, scope, expected, event_prefix):
    evidence = {"sql": {"status": "not_run"}, "receipt_export_status": "not_run",
                "reconciliation_status": "not_run", "errors": {}, "artifacts": {}}
    errors = evidence["errors"]
    can_reconcile = mode == "compare"
    if mode == "verify":
        try:
            evidence["sql"] = collect_ledger(ledger, tenant, event_prefix, expected)
        except EVIDENCE_ERRORS as error:
            evidence["sql"] = {"status": "error"}
            errors["sql"] = str(error)
        else:
            # A completed SQL SLO failure still permits the independent receipt read.
            try:
                evidence["receipt_rows"] = collect_receipts(receipt, tenant, event_prefix, expected)
                evidence["receipt_export_status"] = "complete"
                can_reconcile = True
            except EVIDENCE_ERRORS as error:
                evidence["receipt_export_status"] = "error"
                errors["receipt_export"] = str(error)
    if can_reconcile:
        try:
            # SQLite must not depend on locking over the network evidence share.
            with tempfile.TemporaryDirectory(prefix="loyalty-outbox-index-") as scratch:
                evidence.update(reconcile(ledger, receipt, Path(scratch) / "receipts.sqlite",
                                          tenant, run_id, expected, scope))
        except EVIDENCE_ERRORS as error:
            evidence["reconciliation_status"] = "error"
            errors["reconciliation"] = str(error)
    for path in (ledger, receipt):
        try:
            evidence["artifacts"][path.name] = artifact(path)
        except FileNotFoundError:
            if can_reconcile:
                errors[path.name] = "Artifact missing"
        except OSError as error:
            errors[path.name] = str(error)
    passed = (not errors and evidence["reconciliation_status"] == "passed"
              and (mode == "compare" or evidence["sql"]["status"] == "passed"))
    evidence["status"] = "passed" if passed else "failed"
    return evidence


def publish_mounted_summary(path, summary, artifacts):
    for name in artifacts:
        with (path.parent / name).open("rb+") as file:
            os.fsync(file.fileno())
    pending = path.with_suffix(".pending")
    with pending.open("x", encoding="utf-8") as file:
        file.write(summary + "\n")
        file.flush()
        os.fsync(file.fileno())
    pending.rename(path)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Reconcile the staging stamp's durable receipts.")
    parser.add_argument("mode", choices=("verify", "compare"), nargs="?", default="verify",
                        help="verify exports both independent sources; compare uses previously exported CSVs")
    parser.add_argument("--evidence-dir", type=Path)
    parser.add_argument("--scope", choices=WRITES_BY_SCOPE, default="formal")
    args = parser.parse_args(argv)
    try:
        tenant = os.environ["TENANT_ID"]
        run_id = os.environ["LOAD_RUN_ID"]
        event_prefix = prefix(run_id, args.scope)
        expected = WRITES_BY_SCOPE[args.scope]
        if not tenant or len(tenant) > 512:
            raise ValueError("TENANT_ID must be 1–512 characters")
        use_mount = args.mode == "verify" and EVIDENCE_MOUNT_ENV in os.environ
        local_dir = args.evidence_dir or os.environ.get("EVIDENCE_DIR")
        if use_mount:
            root = Path(os.environ[EVIDENCE_MOUNT_ENV])
            if args.evidence_dir is not None or "EVIDENCE_DIR" in os.environ:
                raise ValueError("Do not override the staging evidence mount")
            if not root.is_absolute() or not root.is_mount():
                raise ValueError(f"{EVIDENCE_MOUNT_ENV} must identify a mounted filesystem")
            evidence = Path(tempfile.mkdtemp(prefix=f"{args.scope}-{run_id}-", dir=root))
        else:
            if args.mode == "verify" and not local_dir:
                raise ValueError(f"Set {EVIDENCE_MOUNT_ENV} or explicitly select a local evidence directory")
            evidence = Path(local_dir or "evidence")
        ledger, receipt = evidence / "ledger-outbox.csv", evidence / "durable-receipts.csv"
        summary_path = evidence / "evidence-summary.json"
        if args.mode == "verify" and not use_mount:
            evidence.mkdir(parents=True, exist_ok=True)
            if any(path.exists() for path in (ledger, receipt, summary_path)):
                raise ValueError("Use a fresh per-execution evidence directory")
        diagnosis = diagnose(args.mode, ledger, receipt, tenant, run_id, args.scope, expected, event_prefix)
        summary = json.dumps({
            "schema": 2, "stage": args.mode, "scope": args.scope, "tenant_id": tenant, "run_id": run_id,
            "expected_rows": expected, **diagnosis,
            **({"evidence_directory": evidence.name} if use_mount else {}),
        }, sort_keys=True, separators=(",", ":"))
        if use_mount:
            publish_mounted_summary(summary_path, summary, diagnosis["artifacts"])
        elif args.mode == "verify":
            with summary_path.open("x", encoding="utf-8") as file:
                file.write(summary + "\n")
        print(summary, flush=True)
        return 0 if diagnosis["status"] == "passed" else 1
    except EVIDENCE_ERRORS as error:
        print(f"Staging Outbox verification failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
