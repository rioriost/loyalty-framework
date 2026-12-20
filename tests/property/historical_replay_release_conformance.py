"""Compare the real PITR journal helpers with Lean after restoring a logical prefix.

Run only against a disposable PostgreSQL 17 server with CREATEDB and sufficient
permissions for the production migrations. Physical WAL, RPO, and RTO are separate.
"""

from contextlib import contextmanager
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import sys
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests" / "load"))
from run_local_pitr import (  # noqa: E402
    TENANT,
    canonical_json,
    capture_journal,
    historical_commands,
    post_fixture_command,
    read_verified_journal,
    replay_historical_journal,
    replay_manifest,
    tenant_snapshot,
)

_ORDERED = "historical-replay-ordered-prefix"
_CLOCK = "historical-replay-current-clock"
_INTEGRITY = "historical-replay-journal-integrity"
_KINDS = {"Earn": "EARN", "Redeem": "REDEEM", "PartialReturn": "PARTIAL_RETURN", "ExpireSweep": "EXPIRE_SWEEP"}


def _run(label, argv, payload):
    result = subprocess.run(argv, input=payload, text=True, capture_output=True, timeout=30)
    if result.returncode:
        raise ValueError(f"{label}: {result.stderr.strip()}")
    return result.stdout.strip()


def _equal(label, actual, expected):
    if canonical_json(actual) != canonical_json(expected):
        raise ValueError(f"{label}: expected {expected!r}, got {actual!r}")


@contextmanager
def _private_database(psql, name, template="template0"):
    # Identifiers are generated in this runner, never derived from a journal or DSN.
    _run(f"create {name}", psql, f"CREATE DATABASE {name} TEMPLATE {template};\n")
    try:
        _run(f"restrict {name}", psql, f"REVOKE CONNECT ON DATABASE {name} FROM PUBLIC;\n")

        def database(*args, input):
            return _run(name, [*psql, *args], f"\\connect -reuse-previous=on {name}\n" + input)

        identity = database("-f", "-", input="SELECT current_database();\n")
        _equal("private database connection", identity, name)
        yield database
    finally:
        _run(f"drop {name}", psql, f"DROP DATABASE {name} WITH (FORCE);\n")


def _snapshot(database):
    return tenant_snapshot(database, TENANT, historical_expiry=True)


def _lean(lean_binary, wallet, commands):
    request = {"protocol_version": "1.0", "seed": 1, "wallet_id": wallet, "commands": commands}
    output = json.loads(_run("Lean historical-replay trace", [str(lean_binary)], json.dumps(request)))
    _equal("Lean historical trace identity", {k: output[k] for k in ("protocol_version", "seed", "wallet_id")},
           {k: request[k] for k in ("protocol_version", "seed", "wallet_id")})
    _equal("Lean historical trace length", len(output["steps"]), len(commands))
    return output["steps"]


def _step(label, sql_result, model):
    _equal(label, {k: v for k, v in sql_result.items() if k not in ("transaction", "fixture_tx_time")}, model)


def _rejects_tampered_journal(path, digest, wallet, database, prefix):
    original = path.read_bytes()
    journal = json.loads(original)
    modified = json.loads(original)
    modified["entries"][1]["command"]["tx_time"] += 1
    journal["entries"][1:3] = reversed(journal["entries"][1:3])
    reordered = canonical_json(journal) + b"\n"

    def no_post(*args, **kwargs):
        raise AssertionError("Unverified journal reached the posting function")

    try:
        for label, encoded, expected_digest, message in (
            ("mutated epoch", canonical_json(modified) + b"\n", digest, "SHA-256"),
            ("reordered entries", reordered, digest, "SHA-256"),
            ("different file bytes", original + b" ", digest, "SHA-256"),
            ("matching digest but invalid order", reordered, sha256(reordered).hexdigest(), "commit sequence"),
        ):
            path.write_bytes(encoded)
            try:
                replay_historical_journal(no_post, path, expected_digest, TENANT, wallet, prefix_length=1)
            except RuntimeError as error:
                if message not in str(error):
                    raise ValueError(f"{label}: unexpected journal verification error: {error}") from error
            else:
                raise ValueError(f"{label}: corrupted journal was accepted")
        _equal("tampered journal left restored database unchanged", _snapshot(database), prefix)
    finally:
        path.write_bytes(original)


def _verify_ledger(wallet, snapshot, source_steps, commands):
    ledger = sorted(snapshot["ledger_tx"], key=lambda row: row["wallet_seq"])
    for command, step, row in zip(commands, source_steps, ledger, strict=True):
        expected = {
            "wallet_id": wallet, "tx_id": command["tx_id"], "idempotency_key": command["idempotency_key"],
            "ref_tx_id": command.get("ref_tx_id"), "tx_epoch": command["tx_time"], "wallet_seq": step["wallet_seq"],
            "tx_kind": _KINDS[command["kind"]], "net_points": sum(delta["delta"] for delta in step["deltas"]),
            "deltas": step["deltas"],
        }
        _equal("persisted transaction uses the Lean deltas and recorded epoch",
               {k: row[k] for k in expected}, expected)


def _compare_recovery(lean_binary, db, journal, digest, wallet, commands, cut, source, prefix):
    _equal(f"restored cut {cut} equals committed prefix", _snapshot(db), prefix)
    recovered = replay_historical_journal(db, journal, digest, TENANT, wallet, prefix_length=cut)
    committed = _snapshot(db)
    _equal(f"source and restored ledger, lots, receipts and Outbox at cut {cut}", committed, source)
    for table in ("command_result", "idempotency_index"):
        _equal(f"recovery preserved prefix {table}",
               [row for row in committed[table] if row["idempotency_key"] in
                {entry["idempotency_key"] for entry in commands[:cut]}], prefix[table])
    retried = replay_historical_journal(db, journal, digest, TENANT, wallet, prefix_length=len(commands))
    expectations = _lean(lean_binary, wallet, commands[:cut] + commands + commands)[cut:]
    for seq, (actual, model) in enumerate(zip(recovered + retried, expectations, strict=True), 1):
        _step(f"cut {cut} SQL replay step {seq} matches Lean", actual, model)
    _equal(f"full retry preserved recovered ledger and receipts at cut {cut}", _snapshot(db), committed)


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    psql = [shutil.which("psql") or "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "--dbname", pg_dsn]
    version = int(_run("read PostgreSQL server version", psql, "SHOW server_version_num;\n"))
    _equal("PostgreSQL server major", version // 10000, 17)
    tag = uuid4().hex
    source_name = f"historical_replay_{tag}"
    scratch = ROOT / f".historical-replay-{tag}"
    scratch.mkdir(mode=0o700)
    journal = scratch / "journal.json"
    try:
        with _private_database(psql, source_name) as source_db:
            for migration in sorted((ROOT / "db" / "migrations").glob("*.sql")):
                source_db("-f", "-", input=migration.read_text())
            # Derive business epochs from this test server, never from a production HTTP clock override.
            expires = int(source_db("-f", "-", input="SELECT floor(extract(epoch FROM now()))::bigint - 600;\n"))
            manifest = replay_manifest(TENANT, "release-historical", expires)
            wallet = manifest["wallet_id"]
            commands = historical_commands(manifest, expires)
            for kind, name, epoch, fields in (
                ("ExpireSweep", "sweep", expires, {}),
                ("PartialReturn", "late-return", expires + 1, {"ref_tx_id": commands[1]["tx_id"], "points": 5}),
            ):
                tx_id = f"{wallet}-{name}"
                commands.append({"step": 1, "kind": kind, "tx_id": tx_id,
                                 "idempotency_key": tx_id, "tx_time": epoch, **fields})
            source_steps = _lean(lean_binary, wallet, commands)
            _equal("original history consists of committed transactions",
                   [(s["status"], s["idempotent_replay"], s["available_balance"]) for s in source_steps],
                   [("OK", False, balance) for balance in (100, 60, 75, 0, 0)])

            _step("source earn", post_fixture_command(source_db, TENANT, wallet, commands[0]), source_steps[0])
            prefix_one = _snapshot(source_db)
            with _private_database(psql, f"{source_name}_one", source_name) as one:
                _step("source redemption", post_fixture_command(source_db, TENANT, wallet, commands[1]), source_steps[1])
                prefix_two = _snapshot(source_db)
                with _private_database(psql, f"{source_name}_two", source_name) as two:
                    for index, command in enumerate(commands[2:], 2):
                        _step("source suffix", post_fixture_command(source_db, TENANT, wallet, command), source_steps[index])
                    source = _snapshot(source_db)
                    _verify_ledger(wallet, source, source_steps, commands)
                    digest = capture_journal(journal, source, TENANT, wallet, commands)
                    captured = read_verified_journal(journal, digest, TENANT, wallet)
                    _equal("source capture identity", captured, commands)
                    _equal("logical restored prefix before negative controls", _snapshot(one), prefix_one)
                    _rejects_tampered_journal(journal, digest, wallet, one, prefix_one)

                    probe = post_fixture_command(one, TENANT, wallet, captured[1], probe_now=True)
                    clock = probe["fixture_tx_time"]
                    if clock < expires:
                        raise ValueError("Current-clock probe did not cross the lot's expiry")
                    clock_command = {**captured[1], "tx_time": clock}
                    model_probe = _lean(lean_binary, wallet, [captured[0], clock_command])[-1]
                    _step("expired current-clock redemption matches Lean", probe, model_probe)
                    _equal("expired current-clock redemption fails", probe["error_code"], "INSUFFICIENT_BALANCE")
                    _equal("current-clock probe was rolled back", _snapshot(one), prefix_one)

                    for cut, db, prefix in ((1, one, prefix_one), (2, two, prefix_two)):
                        _compare_recovery(lean_binary, db, journal, digest, wallet, captured, cut, source, prefix)
    finally:
        shutil.rmtree(scratch)
    return {_ORDERED, _CLOCK, _INTEGRITY}
