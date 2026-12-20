"""Check the Lean migration model against the actual PostgreSQL 17 cutover report."""

import csv
from copy import deepcopy
import json
from pathlib import Path
import shutil
import subprocess
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
RECONCILIATION_SQL = "migration/oracle/reconcile_lots.sql"
FIXTURE_SQL = "db/tests/release_migration_reconciliation_fixture.sql"
CHECK_FIELDS = {
    "lot_discrepancy_count",
    "bucket_discrepancy_count",
    "wallet_discrepancy_count",
    "missing_legacy_tx_id_count",
    "unexpected_legacy_tx_id_count",
    "unsuppressed_outbox_wallet_count",
    "unresolved_exception_count",
    "source_member_count",
    "source_input_gap_count",
}


def _key(tenant, program, member):
    return {"tenant_id": tenant, "program_id": program, "kaiin_no": member}


def _wallet(key, available, pending, seq=0):
    legacy = dict(key, total_point_zan=available, hold_point_zan=pending)
    target = dict(
        tenant_id=key["tenant_id"], program_id=key["program_id"], wallet_id=f"w_ora_{key['kaiin_no']}",
        available_balance=available, pending_balance=pending, wallet_seq=seq, outbox_watermark_seq=seq,
    )
    return legacy, target


def _lot(key, slip, month, expiry, amounts):
    initial, remaining, expired = amounts
    legacy = dict(key, yukokigen_ym=month, source_denpyo_no=slip, expires_epoch=expiry,
                  fuyo_point_su=initial, zan_point_su=remaining, sikko_point_su=expired, torikesi_point_su=0)
    target = dict(tenant_id=key["tenant_id"], wallet_id=f"w_ora_{key['kaiin_no']}",
                  lot_id=f"ora_lot_{key['kaiin_no']}_{month}_{slip}", source_tx_id=f"ora_tx_{slip}",
                  expires_epoch=expiry, initial_points=initial, remaining_points=remaining,
                  expired_points=expired, clawed_back_points=0)
    return legacy, target


def _append_history(snapshot, key, slip, kind="10", lot=None, original=None):
    snapshot["legacy_history"].append(
        dict(key, denpyo_no=slip, torihiki_kbn=kind, target_lot_key=lot, moto_denpyo_no=original)
    )
    tx = dict(tenant_id=key["tenant_id"], tx_id=f"ora_tx_{slip}", wallet_id=f"w_ora_{key['kaiin_no']}")
    snapshot["tx_lookup"].append(tx)
    snapshot["idempotency_index"].append(dict(tx, idempotency_key=f"ora_idem_{slip}"))


def _empty_snapshot():
    return dict(legacy_wallets=[], target_wallets=[], legacy_lots=[], target_lots=[], legacy_history=[],
                tx_lookup=[], idempotency_index=[], unresolved_exceptions=0)


def _cases():
    a = _key("tenant-a", "program-a", "member")
    b = _key("tenant-b", "program-b", "member")
    zero = _key("tenant-a", "program-a", "zero")
    base = _empty_snapshot()
    for legacy, target in (_wallet(a, 14, 2, 5), _wallet(b, 3, 0, 1)):
        base["legacy_wallets"].append(legacy)
        base["target_wallets"].append(target)
    for key, slip, month, expiry, amounts in (
        (a, "A", "202607", 1785510000, (10, 7, 1)),
        (a, "B", "202607", 1785510000, (5, 3, 0)),
        (a, "C", "202608", 1788188400, (6, 4, 1)),
        (b, "A", "202607", 1785510000, (8, 3, 2)),
    ):
        legacy, target = _lot(key, slip, month, expiry, amounts)
        base["legacy_lots"].append(legacy)
        base["target_lots"].append(target)
        _append_history(base, key, slip)
    _append_history(base, a, "D", "20", lot="ora_lot_member_202607_A")
    _append_history(base, a, "E", "31", original="D")
    # A similar-looking native wallet must not enter the migrated scope.
    base["target_wallets"].append(dict(base["target_wallets"][0], wallet_id="wXoraYnative", wallet_seq=1))
    base["target_lots"].append(dict(base["target_lots"][0], wallet_id="wXoraYnative", lot_id="native-lot"))
    # Native IDs also stay out of scope on a migrated wallet. Underscores are literal.
    native_tx = dict(base["tx_lookup"][0], tx_id="oraXtxYnative")
    base["tx_lookup"].append(native_tx)
    base["idempotency_index"].append(dict(native_tx, idempotency_key="oraXidemYnative"))
    empty = _empty_snapshot()
    no_activity = _empty_snapshot()
    legacy, target = _wallet(zero, 0, 0)
    no_activity["legacy_wallets"].append(legacy)
    no_activity["target_wallets"].append(target)

    cases = []

    def add(suffix, snapshot, *, members=2, lots=0, bucket=0, wallet=0, tx=0, unexpected=0,
            outbox=0, exceptions=0, gaps=0):
        total = lots + bucket + wallet + tx + unexpected + outbox + exceptions + gaps + (members == 0)
        case_id = f"migration-reconciliation-{suffix}"
        expected = {
            "id": case_id,
            "checks": dict(lot_discrepancy_count=lots, bucket_discrepancy_count=bucket, wallet_discrepancy_count=wallet,
                           missing_legacy_tx_id_count=tx, unexpected_legacy_tx_id_count=unexpected,
                           unsuppressed_outbox_wallet_count=outbox,
                           unresolved_exception_count=exceptions, source_member_count=members,
                           source_input_gap_count=gaps),
            "total_discrepancies": total,
            "cutover_gate_decision": "FAIL_HOLD_CUTOVER" if total else "PASS_ZERO_DISCREPANCIES",
        }
        cases.append(({"id": case_id, "snapshot": snapshot}, expected))

    add("matching", base)
    add("zero-activity", no_activity, members=1)
    add("empty-source", empty, members=0)

    s = deepcopy(base)
    s["legacy_wallets"].append(legacy)
    add("missing-wallet", s, members=3, wallet=1)
    s = deepcopy(base)
    s["target_wallets"].append(target)
    add("extra-wallet", s, wallet=1)

    s = deepcopy(base)
    s["target_wallets"][0]["tenant_id"] = "tenant-c"
    for lot in s["target_lots"][:3]:
        lot["tenant_id"] = "tenant-c"
    add("tenant-scope", s, lots=6, bucket=4, wallet=2)
    s = deepcopy(base)
    s["target_wallets"][0]["program_id"] = "program-c"
    add("program-scope", s, lots=6, bucket=4, wallet=2)
    s = deepcopy(base)
    s["target_lots"][2]["expires_epoch"] += 1
    add("expiry-scope", s, lots=1, bucket=2)
    s = deepcopy(base)
    # A wallet with the same ID in another tenant cannot absorb this orphan.
    s["target_lots"].append(dict(s["target_lots"][0], tenant_id="tenant-c"))
    add("orphan-lot", s, lots=1, bucket=1)
    s = deepcopy(base)
    s["target_lots"][0]["lot_id"] = "ora_lot_member_202607_wrong"
    add("wrong-lot-id", s, lots=2)
    s = deepcopy(base)
    s["target_lots"][0]["source_tx_id"] = "ora_tx_B"
    add("wrong-lot-source", s, lots=2)

    s = deepcopy(base)
    s["target_lots"][0]["initial_points"] += 1
    add("bucket-initial", s, lots=1, bucket=1)
    s = deepcopy(base)
    s["target_lots"][0]["remaining_points"] += 1
    s["target_lots"][2]["remaining_points"] -= 1
    add("bucket-remaining", s, lots=2, bucket=2)  # Equal overall and wallet balances cannot mask this.
    s = deepcopy(base)
    s["target_lots"][0]["expired_points"] += 1
    add("bucket-expired", s, lots=1, bucket=1)
    s = deepcopy(base)
    s["target_lots"][0]["remaining_points"] += 1
    s["target_lots"][1]["remaining_points"] -= 1
    add("same-bucket-offset", s, lots=2)
    s = deepcopy(base)
    s["target_lots"][0]["clawed_back_points"] += 1
    add("lot-clawed-back", s, lots=1)

    s = deepcopy(base)
    s["target_wallets"][0]["available_balance"] += 1
    add("wallet-available", s, wallet=1)
    s = deepcopy(base)
    s["target_wallets"][0]["pending_balance"] += 1
    add("wallet-pending", s, wallet=1)

    s = deepcopy(base)
    del s["tx_lookup"][0]  # The same slip in tenant-b must not satisfy this key.
    del s["idempotency_index"][1]
    add("missing-tx-ids", s, tx=2)
    s = deepcopy(base)
    s["tx_lookup"][0]["wallet_id"] = "w_ora_wrong"
    s["idempotency_index"][1]["wallet_id"] = "w_ora_wrong"
    s["idempotency_index"][2]["tx_id"] = "ora_tx_A"
    add("misbound-tx-ids", s, tx=3, unexpected=3)

    s = deepcopy(base)
    orphan = dict(native_tx, tx_id="ora_tx_orphan", wallet_id="wXoraYnative")
    s["tx_lookup"].append(orphan)
    s["idempotency_index"].append(dict(orphan, idempotency_key="ora_idem_orphan"))
    add("orphan-tx-ids", s, unexpected=2)
    s = deepcopy(base)
    s["tx_lookup"].append(dict(s["tx_lookup"][0], tenant_id="tenant-c"))
    s["idempotency_index"].append(dict(s["idempotency_index"][0], tenant_id="tenant-c"))
    add("cross-tenant-tx-ids", s, unexpected=2)
    s = deepcopy(base)
    s["idempotency_index"].append(dict(s["idempotency_index"][0], idempotency_key="native-receipt"))
    add("reserved-receipt-tx-only", s, unexpected=1)
    s = deepcopy(base)
    s["idempotency_index"].append(dict(native_tx, idempotency_key="ora_idem_orphan"))
    add("reserved-receipt-key-only", s, unexpected=1)

    s = deepcopy(base)
    s["target_wallets"][0]["outbox_watermark_seq"] -= 1
    add("outbox-watermark", s, outbox=1)
    s = deepcopy(base)
    s["unresolved_exceptions"] = 1
    s["target_wallets"][0]["available_balance"] += 1
    add("unresolved-exception", s, exceptions=1, wallet=1)
    s = deepcopy(base)
    del s["legacy_history"][1]  # A lot without its source slip.
    s["legacy_history"][-2]["target_lot_key"] = None
    s["legacy_history"][-1]["moto_denpyo_no"] = "A"  # An original earn is not a redemption.
    _append_history(s, _key("tenant-a", "program-a", "absent"), "F")
    add("source-gaps", s, gaps=4, unexpected=2)

    return cases


def _require_equal(label, actual, expected):
    if json.dumps(actual, sort_keys=True) != json.dumps(expected, sort_keys=True):
        raise ValueError(f"{label}: expected {expected!r}, got {actual!r}")


def _pg_report(stdout, case_id):
    rows = list(csv.reader(stdout.splitlines()))
    fields = CHECK_FIELDS | {"total_discrepancies", "cutover_gate_decision"}
    if len(rows) != 2 or set(rows[0]) != fields or len(rows[0]) != len(fields):
        raise ValueError(f"{case_id}: expected exactly one reconciliation SQL report, got {rows!r}")
    values = dict(zip(rows[0], rows[1], strict=True))
    return {
        "id": case_id,
        "checks": {k: int(values[k]) for k in CHECK_FIELDS},
        "total_discrepancies": int(values["total_discrepancies"]),
        "cutover_gate_decision": values["cutover_gate_decision"],
    }


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    """Use a disposable PG 17 cluster; requires CREATEDB and staging-DDL privileges."""
    psql = shutil.which("psql")
    if not psql or not pg_dsn or not pg_dsn.strip():
        raise ValueError("Migration reconciliation requires psql and a disposable PostgreSQL 17 DSN")
    cases = _cases()
    expected = [report for _, report in cases]
    model = subprocess.run(
        [str(lean_binary), "--release-model", "migration-reconciliation"],
        input=json.dumps([case for case, _ in cases]), text=True, capture_output=True, timeout=30,
    )
    if model.returncode != 0:
        raise ValueError(f"Lean migration reconciliation failed: {model.stderr.strip()}")
    reports = json.loads(model.stdout)
    if not isinstance(reports, list):
        raise ValueError("Expected an array of Lean migration reconciliation reports")
    _require_equal("Lean migration reconciliation report count", len(reports), len(expected))
    for actual, report in zip(reports, expected, strict=True):
        _require_equal(f"Lean {report['id']}", actual, report)

    def postgres(label, *args, script=None):
        proc = subprocess.run(
            [psql, "-Xwq", "-v", "ON_ERROR_STOP=1", "--dbname", pg_dsn, *args],
            cwd=ROOT, input=script, text=True, capture_output=True, timeout=30,
        )
        if proc.returncode != 0:
            raise ValueError(f"{label}: PostgreSQL fixture failed:\n{proc.stderr.strip()}")
        return proc.stdout

    version = postgres("PostgreSQL version", "-Atc", "SHOW server_version_num").strip()
    if int(version) // 10000 != 17:
        raise ValueError(f"Migration reconciliation requires real PostgreSQL 17, got {version!r}")

    database = f"migration_release_{uuid4().hex}"
    postgres("Create private migration fixture database", "-c",
             f"CREATE DATABASE {database} TEMPLATE template0 LOCALE_PROVIDER libc LOCALE 'C' ENCODING 'UTF8'")
    try:
        postgres("Restrict private migration fixture database", "-c",
                 f"REVOKE CONNECT, TEMPORARY ON DATABASE {database} FROM PUBLIC")
        connect = f"\\connect -reuse-previous=on {database}\n"
        postgres("Install migration fixture DDL", "-f", "-", script=connect + (
            "BEGIN;\n"
            "SET LOCAL legacy_oracle.seed_rehearsal = 'off';\n"
            "\\ir db/migrations/001_ledger.sql\n"
            "\\ir migration/oracle/legacy_staging.sql\n"
            "COMMIT;\n"
        ))
        verified = set()
        for case, report in cases:
            case_id = case["id"]
            stdout = postgres(
                case_id, "--csv", "-v", f"snapshot={json.dumps(case['snapshot'])}", "-f", "-",
                script=connect + f"BEGIN;\n\\ir {FIXTURE_SQL}\n\\ir {RECONCILIATION_SQL}\nROLLBACK;\n",
            )
            _require_equal(f"PostgreSQL {case_id}", _pg_report(stdout, case_id), report)
            verified.add(case_id)
        return verified
    finally:
        postgres("Drop private migration fixture database", "-c", f"DROP DATABASE {database} WITH (FORCE)")
