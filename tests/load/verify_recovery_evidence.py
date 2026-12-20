#!/usr/bin/env python3
"""Check retained evidence for the single-wallet HorizonDB staging PITR drill."""

import argparse
import csv
from datetime import timedelta
from hashlib import sha256
import json
from pathlib import Path
import re
import subprocess
import sys

from run_local_pitr import historical_commands
from run_staging import ID, TENANT, canonical_json, replay_manifest
from verify_release_evidence import read_record, require_fields
from verify_staging import HEX_DIGEST, RECEIPT_FIELDS, receipt_key, utc_instant


CLUSTER_ID = re.compile(
    r"/subscriptions/([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})/resourceGroups/[a-z0-9_.()-]+"
    r"/providers/Microsoft\.HorizonDb/clusters/[a-z0-9-]+", re.IGNORECASE | re.ASCII
)
LEDGER_KEYS = {
    "wallet", "point_lot", "ledger_tx", "lot_entry", "idempotency_index", "command_result", "tx_lookup", "outbox",
}
TIME_KEYS = ("fault_at", "restore_point_at", "restore_started_at", "restore_completed_at")
PHASES = ("pre-replay", "pre-restart", "complete")


def instant(value):
    if not isinstance(value, str):
        raise ValueError("Expected a UTC timestamp")
    return utc_instant(value)


def rows_by_key(rows, key, expected, label):
    if not isinstance(rows, list) or len(rows) != len(expected):
        raise ValueError(f"{label}: missing or extra rows")
    indexed = {}
    for row in rows:
        name = row.get(key) if isinstance(row, dict) else None
        if not isinstance(name, str) or name not in expected or name in indexed:
            raise ValueError(f"{label}: unexpected or duplicate {key}")
        indexed[name] = row
    return indexed


def read_journal(path, digest, tenant, run_id):
    encoded = path.read_bytes()
    if not HEX_DIGEST.fullmatch(digest) or sha256(encoded).hexdigest() != digest:
        raise ValueError("Request journal does not match its independently retained SHA-256")
    journal = json.loads(encoded)
    wallet = f"bench-replay-{run_id}"
    require_fields(journal, {"schema": 2, "tenant_id": tenant, "wallet_id": wallet}, "Historical journal")
    entries = journal.get("entries")
    if not isinstance(entries, list) or len(entries) != 3 or not all(isinstance(e, dict) for e in entries):
        raise ValueError("Expected three historical journal entries")
    commands = [entry.get("command") for entry in entries]
    expires = commands[0].get("expires_at") if isinstance(commands[0], dict) else None
    if type(expires) is not int or expires <= 0:
        raise ValueError("Historical earn lacks a positive expiry epoch")
    expected = historical_commands(replay_manifest(tenant, run_id, expires), expires)
    times = []
    previous_epoch = 0
    for seq, (entry, command, fields) in enumerate(zip(entries, commands, expected, strict=True), start=1):
        require_fields(entry, {"wallet_seq": seq}, "Historical commit order")
        accepted = instant(entry.get("accepted_at"))
        tx_time = command.get("tx_time") if isinstance(command, dict) else None
        if (type(tx_time) is not int or not 0 < tx_time < expires or tx_time < previous_epoch
                or not tx_time <= accepted.timestamp() < expires or (times and accepted <= times[-1])):
            raise ValueError("Journal times do not record ordered original pre-expiry posts")
        require_fields(command, {**fields, "tx_time": tx_time}, "Historical command")
        optional = command.keys() - fields.keys()
        if optional - {"target_lot_id", "campaign_id"} or any(command[key] is not None for key in optional):
            raise ValueError("Historical command includes fields outside the recovery fixture")
        times.append(accepted)
        previous_epoch = tx_time
    return commands, times, expires


def snapshot(path, tenant, wallet, commands, expires):
    label = path.name
    record = read_record(path)
    require_fields(record, {"schema": 1, "tenant_id": tenant, "wallet_id": wallet}, label)
    captured_at = instant(record.get("captured_at"))
    ledger = record.get("ledger")
    if not isinstance(ledger, dict) or ledger.keys() != LEDGER_KEYS:
        raise ValueError(f"{label}: incomplete ledger snapshot")

    ids = [cmd["tx_id"] for cmd in commands]
    lot, = rows_by_key(ledger["point_lot"], "lot_id", ids[:1], label).values()
    count = len(ids)
    balance = 100 if count == 1 else 75
    require_fields(rows_by_key(ledger["wallet"], "wallet_id", [wallet], label)[wallet],
                   {"wallet_seq": count, "available_balance": balance, "pending_balance": 0, "review_debt_total": 0},
                   f"{label} wallet")
    require_fields(lot, {"source_tx_id": ids[0], "earned_epoch": commands[0]["tx_time"], "expires_epoch": expires,
                         "initial_points": 100, "remaining_points": balance, "expired_points": 0,
                         "clawed_back_points": 0}, f"{label} lot")

    events = [f"tx:{tx}" for tx in ids]
    by_tx = {key: rows_by_key(ledger[key], "tx_id", ids, f"{label} {key}") for key in (
        "ledger_tx", "lot_entry", "idempotency_index", "command_result", "tx_lookup",
    )}
    outbox = rows_by_key(ledger["outbox"], "event_id", events, f"{label} Outbox")
    deliveries = rows_by_key(record.get("outbox_delivery"), "event_id", events, f"{label} acknowledgments")

    for i, (cmd, event, kind, points, reason) in enumerate(zip(
        commands, events, ("EARN", "REDEEM", "PARTIAL_RETURN"), (100, -40, 15),
        ("EARN", "REDEEM_FEFO", "RETURN_RESTORE"),
    ), start=1):
        tx = cmd["tx_id"]
        deltas = [{"lot_id": ids[0], "delta": points, "reason": reason}]
        write = {"wallet_id": wallet, "wallet_seq": i, "deltas": deltas, "net_points": points}
        require_fields(by_tx["ledger_tx"][tx], {**write, "idempotency_key": cmd["idempotency_key"],
                       "tx_epoch": cmd["tx_time"], "tx_kind": kind}, f"{label} ledger transaction")
        if by_tx["ledger_tx"][tx]["ref_tx_id"] != cmd["ref_tx_id"]:
            raise ValueError(f"{label}: wrong ledger reference")
        require_fields(by_tx["lot_entry"][tx], {"lot_id": ids[0], "delta_points": points, "reason": reason,
                                               "returnable_remaining": 25 if i == 2 else 0}, f"{label} lot entry")
        require_fields(by_tx["tx_lookup"][tx], {"wallet_id": wallet, "tx_kind": kind, "net_points": points},
                       f"{label} transaction lookup")
        for table in ("idempotency_index", "command_result"):
            require_fields(by_tx[table][tx], {"idempotency_key": cmd["idempotency_key"], "status_code": 200},
                           f"{label} {table}")
        request = {"wallet_id": wallet, "command": {k: v for k, v in cmd.items() if k not in ("step", "tx_time")}}
        if canonical_json(by_tx["idempotency_index"][tx]["request_payload"]) != canonical_json(request):
            raise ValueError(f"{label}: persisted request differs from the journal")
        require_fields(outbox[event], {"tenant_id": tenant, "wallet_id": wallet, "wallet_seq": i,
                                       "event_type": kind, "payload": {**write, "tx_id": tx}}, f"{label} Outbox")
    for delivery in deliveries.values():
        digest = delivery.get("payload_sha256")
        if not isinstance(digest, str) or not HEX_DIGEST.fullmatch(digest):
            raise ValueError(f"{label}: invalid Outbox payload digest")
    return captured_at, ledger, deliveries


def read_receipts(path, tenant, deliveries, accepted_at, acknowledged_at):
    result = {}
    with path.open(newline="", encoding="utf-8") as stream:
        reader = csv.DictReader(stream, strict=True)
        if reader.fieldnames != list(RECEIPT_FIELDS):
            raise ValueError(f"{path.name}: unexpected receipt header")
        for row in reader:
            event = row["event_id"]
            if (None in row or event not in deliveries or event in result or row["tenant_id"] != tenant
                    or (row["partition_key"], row["row_key"]) != receipt_key(tenant, event)
                    or row["payload_sha256"] != deliveries[event]["payload_sha256"]
                    or not accepted_at[event] <= instant(row["received_at"]) <= acknowledged_at[event]):
                raise ValueError(f"{path.name}: unexpected, duplicate or mismatched original receipt")
            result[event] = row
    if result.keys() != deliveries.keys():
        raise ValueError(f"{path.name}: missing original receipts")
    return result


def verify_bundle(directory, sha, tenant, run_id, source_id, restored_id, digest, max_rpo, max_rto, *,
                  phase="complete"):
    if phase not in PHASES:
        raise ValueError(f"Unknown recovery evidence phase: {phase}")
    source_match, restored_match = (CLUSTER_ID.fullmatch(value) for value in (source_id, restored_id))
    if (not source_match or not restored_match or source_id.casefold() == restored_id.casefold()
            or source_match[1].casefold() != restored_match[1].casefold()):
        raise ValueError("Expected distinct source and restored HorizonDB cluster IDs in the same subscription")
    if not TENANT.fullmatch(tenant) or not ID.fullmatch(run_id):
        raise ValueError("Invalid tenant or run ID")
    identity = {"source_sha": sha, "tenant_id": tenant, "run_id": run_id,
                "source_cluster_id": source_id, "restored_cluster_id": restored_id}
    drill = read_record(directory / "drill.json")
    require_fields(drill, {**identity, "schema": 1, "environment": "azure-horizondb-staging"}, "Recovery drill")
    fault, point, start, completed = (instant(drill.get(key)) for key in TIME_KEYS)
    commands, accepted, expires = read_journal(directory / "historical-journal.json", digest, tenant, run_id)
    if not (accepted[0] < point < accepted[1] < accepted[2] < fault <= start < completed
            and fault.timestamp() > expires and start - point >= timedelta(minutes=5)):
        raise ValueError("Invalid recovery timeline or restore point outside the earn-only interval")

    wallet = f"bench-replay-{run_id}"
    source_at, source, before = snapshot(directory / "source.json", tenant, wallet, commands, expires)
    target_at, target, prefix = snapshot(directory / "restore-target.json", tenant, wallet, commands[:1], expires)
    if not fault <= source_at <= start < completed <= target_at:
        raise ValueError("Snapshot timestamps do not match the recovery timeline")
    for table in LEDGER_KEYS - {"wallet", "point_lot"}:
        if canonical_json(target[table][0]) not in {canonical_json(row) for row in source[table]}:
            raise ValueError(f"Restored earn is not the frozen source prefix in {table}")

    acknowledged_at = {event: instant(row["published_at"]) for event, row in before.items()}
    earn_event, = prefix
    if (prefix[earn_event]["published_at"] is not None
            or prefix[earn_event]["payload_sha256"] != before[earn_event]["payload_sha256"]
            or acknowledged_at[earn_event] <= point):
        raise ValueError("Restore target did not retain the original earn before its delivery acknowledgment")
    accepted_at = {f"tx:{cmd['tx_id']}": when for cmd, when in zip(commands, accepted, strict=True)}
    if any(not accepted_at[event] <= when < fault for event, when in acknowledged_at.items()):
        raise ValueError("Original Outbox acknowledgments must follow acceptance and precede the fault")
    receipts_before = read_receipts(directory / "receipts-before.csv", tenant, before, accepted_at, acknowledged_at)

    result = {**identity, "schema": 1, "environment": drill["environment"], "journal_sha256": digest,
              "restore_gap_seconds": (fault - point).total_seconds(),
              "max_rpo_seconds": max_rpo, "max_rto_seconds": max_rto}
    if phase == "pre-replay":
        observed_at = target_at
        result.update(status="pre_replay_verified", restored_prefix_commits=len(prefix),
                      pending_replay_commits=len(commands) - len(prefix))
    else:
        recovered_at, recovered, after = snapshot(directory / "recovered.json", tenant, wallet, commands, expires)
        if recovered_at <= target_at:
            raise ValueError("Snapshot timestamps do not match the recovery timeline")
        if canonical_json(source) != canonical_json(recovered):
            raise ValueError("Recovered ledger, wallet, lots, idempotency or Outbox differs from the frozen source")
        for event, row in after.items():
            if (row["payload_sha256"] != before[event]["payload_sha256"]
                    or not target_at < instant(row["published_at"]) <= recovered_at):
                raise ValueError("Missing or inconsistent Outbox acknowledgment after replay")
        if receipts_before != read_receipts(directory / "receipts-after.csv", tenant, before,
                                            accepted_at, acknowledged_at):
            raise ValueError("Original durable receipts changed on redelivery")
        result.update(recovered_commits=len(commands), missing_commits=0, matched_receipts=len(after))
        if phase == "pre-restart":
            observed_at = recovered_at
            result["status"] = "pre_restart_verified"
        else:
            if "service_ready_at" not in drill:
                raise ValueError("Recovery completion requires service_ready_at")
            observed_at = instant(drill["service_ready_at"])
            if observed_at < recovered_at:
                raise ValueError("Service cannot be ready before the recovered snapshot")
            result["status"] = "passed"

    rpo, rto = (fault - accepted[-1]).total_seconds(), (observed_at - fault).total_seconds()
    if rpo > max_rpo or rto > max_rto:
        if phase != "complete":
            raise ValueError(f"Recovery already exceeded approved budgets: RPO lower bound {rpo:g}s, "
                             f"elapsed at snapshot {rto:g}s")
        raise ValueError(f"Recovery exceeded approved budgets: observed RPO {rpo:g}s, RTO {rto:g}s")
    if phase == "complete":
        result.update(rpo_seconds=rpo, rto_seconds=rto)
    return result


def main(argv=None):
    from scripts.verify_release_source import clean_revision

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence-dir", type=Path, required=True)
    parser.add_argument("--phase", choices=PHASES, default="complete",
                        help="Verify retained evidence before replay, before restart, or after service readiness")
    for name in ("tenant-id", "run-id", "source-cluster-id", "restored-cluster-id", "journal-sha256"):
        parser.add_argument(f"--{name}", required=True)
    parser.add_argument("--max-rpo-seconds", type=int, required=True)
    parser.add_argument("--max-rto-seconds", type=int, required=True)
    args = parser.parse_args(argv)
    if args.max_rpo_seconds < 0 or args.max_rto_seconds <= 0:
        parser.error("Recovery budgets require a nonnegative RPO and positive RTO")
    try:
        sha = clean_revision()
        result = verify_bundle(args.evidence_dir, sha, args.tenant_id, args.run_id, args.source_cluster_id,
                               args.restored_cluster_id, args.journal_sha256, args.max_rpo_seconds,
                               args.max_rto_seconds, phase=args.phase)
        if clean_revision() != sha:
            raise ValueError("Local revision changed during verification")
        print(canonical_json(result).decode("ascii"))
        return 0
    except (csv.Error, KeyError, OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        print(f"Recovery evidence failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
