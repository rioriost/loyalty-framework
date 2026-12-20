#!/usr/bin/env python3
"""Check a formal staging load/Outbox evidence bundle without network or credentials."""

import argparse
from datetime import datetime
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from uuid import UUID

from run_staging import FORMAL_EVIDENCE_SCHEMA, HERE, HTTP_BUDGET, ID, TENANT
from verify_staging import EVIDENCE_ERRORS, MAX_DELAY, artifact, reconcile

CSV_FILES = ("ledger-outbox.csv", "durable-receipts.csv")
DELAY_LIMIT = MAX_DELAY.total_seconds()
STAGING_GROUP = "rg-loyalty-hdb-release-stg"
EXECUTION_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.()-]{0,127}")
RUNNER_COMMAND = ["python", "/verification/run_staging.py"]


def read_record(path):
    record = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(record, dict):
        raise ValueError(f"{path.name} must contain a JSON object")
    return record


def require_fields(record, fields, label):
    if not isinstance(record, dict) or any(
        type(record.get(key)) is not type(value) or record[key] != value for key, value in fields.items()
    ):
        raise ValueError(f"{label}: missing or inconsistent fields")


def bounded(record, key, lower, upper):
    value = record.get(key)
    if type(value) not in (int, float) or not lower <= value <= upper:
        raise ValueError(f"{key}: missing, invalid, or outside release limits")
    return value


def execution_time(value):
    if isinstance(value, str):
        try:
            time = datetime.fromisoformat(value)
            if time.utcoffset() is not None:
                return time
        except ValueError:
            pass
    raise ValueError("Expected an ACA execution timestamp with a timezone")


def verify_execution(record, subscription, container_name, stage, image, env):
    job = f"loyalty-{container_name}"
    name = record.get("name")
    if not isinstance(name, str) or not EXECUTION_NAME.fullmatch(name):
        raise ValueError(f"{job}: invalid execution name")
    execution_id = (f"/subscriptions/{subscription}/resourceGroups/{STAGING_GROUP}"
                    f"/providers/Microsoft.App/jobs/{job}/executions/{name}")
    actual_id = record.get("id")
    if not isinstance(actual_id, str) or actual_id.casefold() != execution_id.casefold():
        raise ValueError(f"{job}: execution is not from the approved staging job")
    properties = record.get("properties")
    require_fields(properties, {"status": "Succeeded"}, f"{job} execution")
    start, end = (execution_time(properties.get(key)) for key in ("startTime", "endTime"))
    if end <= start:
        raise ValueError(f"{job}: execution did not have a valid completed interval")

    template = properties.get("template")
    containers = template.get("containers") if isinstance(template, dict) else None
    if not isinstance(containers, list) or len(containers) != 1 or template.get("initContainers") not in (None, []):
        raise ValueError(f"{job}: expected a single execution container and no init containers")
    container, = containers
    require_fields(container, {"name": container_name, "image": image, "args": [stage]}, f"{job} execution container")
    if container.get("command") not in (None, [], RUNNER_COMMAND):
        raise ValueError(f"{job}: unexpected execution entrypoint")
    variables = container.get("env")
    if not isinstance(variables, list) or not all(isinstance(var, dict) for var in variables):
        raise ValueError(f"{job}: missing execution environment")
    for key, value in env.items():
        matches = [var for var in variables if var.get("name") == key]
        if len(matches) != 1 or matches[0].get("value") != value or matches[0].get("secretRef") is not None:
            raise ValueError(f"{job}: execution did not use the expected {key}")
    return actual_id, start, end


def verify_execution_pair(directory, subscription, image, tenant, run_id, fixture):
    env = {"TENANT_ID": tenant, "LOAD_RUN_ID": run_id}
    load, _, load_end = verify_execution(read_record(directory / "load-execution.json"), subscription,
                                         "load", "formal", image, {**env, "LOAD_FIXTURE_ID": fixture})
    verify, verify_start, _ = verify_execution(read_record(directory / "verify-execution.json"), subscription,
                                               "verify", "verify", image, env)
    if verify_start < load_end:
        raise ValueError("Outbox verification started before the formal load execution completed")
    return {"load_execution_id": load, "verify_execution_id": verify}


def verify_load(load, identity, fixture, gate, expected):
    rate, duration = (gate[key] for key in ("write_rate_per_second", "duration_seconds"))
    require_fields(load, {
        **identity, "schema": FORMAL_EVIDENCE_SCHEMA, "stage": "formal", "status": "passed",
        "fixture_id": fixture, "fixture_mode": "external", "k6_exit_code": 0,
        "write_rate_per_second": rate, "duration_seconds": duration,
        "expected_commits": expected, "observed_commits": expected, "dropped_iterations": 0,
        "workload_complete": True,
    }, "Formal load evidence")
    if "summary_error" in load:
        raise ValueError("Formal load evidence reports a summary error")
    bounded(load, "k6_test_duration_ms", duration * 1000, HTTP_BUDGET["formal"] * 1000)
    operations = load.get("operations")
    if not isinstance(operations, dict) or operations.keys() != gate["latency_ms"].keys():
        raise ValueError("Formal load evidence must include Earn, Redeem and balance metrics")
    samples = expected // 2
    total_errors = 0
    thresholds = {
        "loyalty_committed_writes": {f"count=={expected}": True},
        "dropped_iterations": {"count==0": True},
        "loyalty_unexpected_error_rate": {f"rate<{gate['unexpected_error_rate']}": True},
    }
    for operation, limits in gate["latency_ms"].items():
        metrics = operations[operation]
        require_fields(metrics, {"samples": samples}, f"{operation} samples")
        error_count = metrics.get("errors")
        if type(error_count) is not int or not 0 <= error_count <= (samples if operation == "balance" else 0):
            raise ValueError(f"{operation}: invalid error count for a successful workload")
        p95 = bounded(metrics, "p95_ms", 0, limits["p(95)"])
        bounded(metrics, "p99_ms", p95, limits["p(99)"])
        bounded(metrics, "error_rate", error_count / samples, error_count / samples)
        total_errors += error_count
        thresholds[f"loyalty_{operation}_duration_ms"] = {f"{stat}<={limit}": True for stat, limit in limits.items()}
    error_rate = total_errors / (len(operations) * samples)
    bounded(load, "unexpected_error_rate", error_rate, error_rate)
    if error_rate >= gate["unexpected_error_rate"]:
        raise ValueError("Formal load exceeded the unexpected error rate limit")
    reported = load.get("thresholds")
    for metric, limits in thresholds.items():
        require_fields(reported.get(metric) if isinstance(reported, dict) else None, limits, f"{metric} thresholds")


def verify_bundle(directory, tenant, run_id, fixture, gate):
    if not TENANT.fullmatch(tenant) or not ID.fullmatch(run_id) or not ID.fullmatch(fixture):
        raise ValueError("Invalid tenant, run, or fixture ID")
    expected = gate["write_rate_per_second"] * gate["duration_seconds"]
    identity = {"tenant_id": tenant, "run_id": run_id}
    load = read_record(directory / "formal-load.json")
    verify_load(load, identity, fixture, gate, expected)

    summary = read_record(directory / "evidence-summary.json")
    require_fields(summary, {
        **identity, "schema": 2, "scope": "formal", "stage": "verify", "status": "passed",
        "expected_rows": expected, "receipt_export_status": "complete", "errors": {},
    }, "Original Outbox verification")
    evidence_directory = summary.get("evidence_directory")
    if not isinstance(evidence_directory, str) or not re.fullmatch(
        rf"formal-{re.escape(run_id)}-[a-z0-9_]+", evidence_directory
    ):
        raise ValueError("Original Outbox summary lacks the mounted evidence directory")
    console = read_record(directory / "verify-output.json")
    if json.dumps(console, sort_keys=True) != json.dumps(summary, sort_keys=True):
        raise ValueError("Mounted Outbox summary differs from the verifier execution output")
    sql = summary.get("sql")
    require_fields(sql, {"status": "passed", "observed_writes": expected, "pending_writes": 0,
                         "invalid_deliveries": 0}, "Original PostgreSQL Outbox verification")
    bounded(sql, "oldest_pending_seconds", 0, DELAY_LIMIT)
    max_ack = bounded(sql, "max_delivery_seconds", 0, DELAY_LIMIT)
    paths = [directory / name for name in CSV_FILES]
    checksums = {path.name: artifact(path) for path in paths}
    require_fields(summary, {"artifacts": checksums}, "Retained Outbox exports")
    with tempfile.TemporaryDirectory(prefix="loyalty-release-evidence-") as scratch:
        observed = reconcile(*paths, Path(scratch) / "receipts.sqlite", tenant, run_id, expected)
    if observed["reconciliation_status"] != "passed" or observed["max_ack_seconds"] != max_ack:
        raise ValueError("Independent Outbox reconciliation failed")
    require_fields(summary, observed, "Original and repeated Outbox reconciliation")
    if any(artifact(path) != checksums[path.name] for path in paths):
        raise ValueError("Retained Outbox exports changed during reconciliation")
    return {"status": "passed", **identity, "fixture_id": fixture, "matched_rows": observed["matched_rows"],
            "max_ack_seconds": max_ack, "max_receipt_seconds": observed["max_receipt_seconds"]}


def main(argv=None):
    from scripts.verify_release_images import verify_retained_images
    from scripts.verify_release_source import clean_revision

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence-dir", type=Path, required=True)
    parser.add_argument("--image-evidence-dir", type=Path, required=True)
    parser.add_argument("--source-evidence", type=Path, required=True)
    parser.add_argument("--subscription-id", required=True, help="UUID of the approved staging subscription")
    parser.add_argument("--tenant-id", required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--fixture-id", required=True)
    args = parser.parse_args(argv)
    try:
        sha = clean_revision()
        images = verify_retained_images(args.image_evidence_dir, args.source_evidence, sha)
        executions = verify_execution_pair(args.evidence_dir, str(UUID(args.subscription_id)), images["verify"],
                                           args.tenant_id, args.run_id, args.fixture_id)
        gate = read_record(HERE / "formal_load.json")
        require_fields(gate, {"write_rate_per_second": 300, "duration_seconds": 900}, "Formal workload")
        result = verify_bundle(args.evidence_dir, args.tenant_id, args.run_id, args.fixture_id, gate)
        if clean_revision() != sha:
            raise ValueError("Local revision changed during verification")
        print(json.dumps({**result, **executions, "source_sha": sha, "verifier_image": images["verify"]},
                         sort_keys=True, separators=(",", ":")))
        return 0
    except (*EVIDENCE_ERRORS, subprocess.CalledProcessError) as error:
        print(f"Staging release evidence failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
