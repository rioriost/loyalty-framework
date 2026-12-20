"""Check the Lean fixed-width projection against real PostgreSQL and the production API.

All model states start empty and are reached by fresh production posts except for
the explicit wallet-sequence boundary fixture. The ordinary-value expiry regression
also compares the Rust core, without claiming Rust equivalence at fixed-width limits
or on Oracle-imported state. Supply a migrated, disposable PostgreSQL 17
database: SQL cases roll back, but the authenticated API fixture commits its seed.
"""

import json
from pathlib import Path
import secrets
import shutil
import subprocess
import time
from uuid import uuid4

from auth_release_conformance import ACTOR, AUDIENCE, ISSUER, bearer, run_router_cases


ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "db/tests/wallet_fixed_width_release_posting.sql"
RUST_ORACLE = ROOT / "target/release/core-oracle"
REFUND_BACKLOG_CASE = "fixed-width-expired-refund-with-backlog-ordinary"
I64_MIN = -(2**63)
I64_MAX = 2**63 - 1
I32_MAX = 2**31 - 1
NOW = 1_800_000_000


def command(kind, tx, points=None, *, offset=0, **fields):
    result = {"kind": kind, "tx_id": tx, "idempotency_key": tx, "tx_time": NOW + offset}
    if points is not None:
        result["points"] = points
    return {**result, **fields}


def earn(tx, points, *, offset=0, expires=1000, **fields):
    return command("Earn", tx, points, offset=offset, lot_id=tx, expires_at=NOW + expires, **fields)


def adjust(tx, points, *, lot="big", offset=0):
    return command("AdminAdjust", tx, points, offset=offset, lot_id=lot, expires_at=NOW + 1000)


def cases():
    def case(suffix, seed, commands, **fixtures):
        return {"id": f"fixed-width-{suffix}", "seed": seed, "commands": commands, **fixtures}

    def expiring_smalls(count):
        return [earn(f"small-{i:03}", 1, expires=9) for i in range(count)]

    ordinary_backlog = [
        earn("big", 100, expires=10), command("Redeem", "spent", 30),
        *expiring_smalls(50), earn("live", 7),
        command("PartialReturn", "refund", 20, offset=10, ref_tx_id="spent"),
        command("ExpireSweep", "remaining-expiry", 0, offset=11),
    ]
    ordinary_backlog = [dict(cmd, step=index) for index, cmd in enumerate(ordinary_backlog, 1)]

    return [
        case("balance-aggregation", [earn("big", I64_MAX - 5, expires=90)], [
            earn("small", 5),                     # Exact active sum = BIGINT_MAX.
            earn("overflow", 1),                  # Both lots fit; their sum does not.
            command("Redeem", "spent", I64_MAX),  # Two allocations, net = -BIGINT_MAX.
            command("PartialReturn", "refund", I64_MAX, ref_tx_id="spent"),
        ]),
        case("input-cast", [], [
            earn("same", I64_MAX + 1),            # Even the wallet creation must roll back.
            earn("same", I64_MAX),                # Retry the same tx and key with legal input.
        ]),
        case("signed-command", [earn("big", I64_MAX)], [
            adjust("below-min", I64_MIN - 1),
            adjust("exact-min", I64_MIN),         # Represents an operand, but no lot can fund it.
            adjust("exact-debit", -I64_MAX),      # Exact debit leaves zero, without wrapping.
        ]),
        case("lot-credit", [earn("big", I64_MAX - 1),
                            command("Redeem", "spent", I64_MAX - 1)], [
            adjust("credit-limit", 1),            # Initial points = MAX while available = 1.
            adjust("lot-overflow", 1),            # True per-lot overflow, not available balance.
        ]),
        case("refund-overflow-rollback", [
            earn("big", I64_MAX), command("Redeem", "spent", I64_MAX), earn("one", 1),
        ], [
            command("PartialReturn", "refund", I64_MAX, ref_tx_id="spent"),
            command("PartialReturn", "refund", I64_MAX - 1, ref_tx_id="spent"),
        ]),
        case("review-debt", [
            earn("big", I64_MAX), command("Redeem", "spent-big", I64_MAX),
            earn("one", 1), command("Redeem", "spent-one", 1),
        ], [
            command("Clawback", "debt-limit", I64_MAX, ref_tx_id="big", target_lot_id="big"),
            command("Clawback", "debt-overflow", 1, ref_tx_id="one", target_lot_id="one"),
        ]),
        case("wallet-sequence", [earn("big", 3)], [
            command("Redeem", "last", 1),
            command("Redeem", "seq-overflow", 1),
            adjust("invalid-at-max-seq", I64_MIN),
        ], seed_wallet_seq=I64_MAX - 1),
        case("step-int32", [], [
            earn("same", 1, step=I32_MAX + 1),
            earn("same", 1, step=I32_MAX),
        ]),
        case("net-min-and-preflight", [
            *expiring_smalls(50), earn("heavy", I64_MAX - 50, expires=10),
            earn("big", I64_MAX, offset=10),
        ], [
            # Backdated SQL fixture: the old, unswept lot re-enters the redeem preflight
            # aggregate. It cannot be read into BIGINT, even though spending could reduce it.
            command("Redeem", "preflight-overflow", I64_MAX, offset=8),
            # With both the expired delta and the debit, net is first MIN-1, then MIN.
            adjust("net-limit", -52, offset=11),
            adjust("net-limit", -51, offset=11),
        ]),
        case("net-exact-sum-cancellation", [
            *expiring_smalls(100), earn("old", I64_MAX - 100, expires=10),
            earn("another", I64_MAX, offset=10, expires=20),
            command("ExpireSweep", "second-batch", offset=20),
        ], [
            command("ExpireSweep", "negative-sum-overflow", offset=21),
            # A prefix of the signed deltas falls below MIN, but the exact final sum fits.
            earn("cancellation", I64_MAX, offset=21),
        ]),
        case("expired-refund-with-backlog", [
            earn("big", I64_MAX, expires=10), command("Redeem", "spent", 50),
            *expiring_smalls(50),
        ], [
            command("PartialReturn", "refund", 50, offset=10, ref_tx_id="spent"),
            command("ExpireSweep", "remaining-expiry", offset=10),
        ]),
        case("expired-refund-with-backlog-ordinary", ordinary_backlog[:-2], ordinary_backlog[-2:]),
        case("expiry-and-clawback-cap", [earn("big", I64_MAX, expires=0)], [
            command("Clawback", "full-expired-offset", I64_MAX, ref_tx_id="big", target_lot_id="big"),
            command("Clawback", "exceeds-cap", 1, ref_tx_id="big", target_lot_id="big"),
        ]),
    ]


def checked_run(args, *, stdin=None):
    result = subprocess.run(args, input=stdin, cwd=ROOT, capture_output=True, text=True, timeout=90)
    if result.returncode:
        raise ValueError(f"Fixed-width fixture command failed ({Path(args[0]).name}):\n{result.stderr}")
    return result.stdout


def require(label, actual, expected):
    if actual != expected:
        raise ValueError(f"{label}: expected {expected!r}, got {actual!r}")


def evaluate_model(lean_binary, inputs):
    return json.loads(checked_run(
        [str(Path(lean_binary).resolve()), "--release-model", "wallet-fixed-width"], stdin=inputs,
    ))


def verify_refund_backlog_regression(lean_binary, scenario, postgres):
    trace = {
        "protocol_version": "1.0", "seed": 51, "wallet_id": scenario["id"],
        "commands": scenario["seed"] + scenario["commands"],
    }
    inputs = json.dumps(trace)
    lean = json.loads(checked_run([str(Path(lean_binary).resolve())], stdin=inputs))
    rust = json.loads(checked_run([str(RUST_ORACLE)], stdin=inputs))
    pg_steps = postgres["seed_results"] + postgres["results"]
    fields = ("step", "status", "error_code", "wallet_seq", "available_balance", "review_debt_total", "lots", "deltas")
    for index, (wanted, actual, pg) in enumerate(zip(lean["steps"], rust["steps"], pg_steps, strict=True), 1):
        require(f"{scenario['id']} step {index} Rust", actual, wanted)
        require(f"{scenario['id']} step {index} PostgreSQL",
                {field: pg[field] for field in fields}, {field: wanted[field] for field in fields})
    require("refund backlog step count", len(pg_steps), len(trace["commands"]))

    refund, sweep = pg_steps[-2:]
    for stage, row, quantities in (("refund", refund, (70, 20)), ("later sweep", sweep, (0, 90))):
        lot, = [lot for lot in row["lots"] if lot["lot_id"] == "big"]
        require(f"refund backlog {stage} stored points", (lot["remaining_points"], lot["expired_points"]), quantities)
        require(f"refund backlog {stage} available balance", row["available_balance"], 7)
    require("refund backlog synchronous cap",
            [d["lot_id"] for d in refund["deltas"] if d["reason"] == "EXPIRE_SWEEP"],
            [f"small-{i:03}" for i in range(50)])
    require("refund backlog restore deltas", refund["deltas"][-2:], [
        {"lot_id": "big", "delta": 20, "reason": "RETURN_RESTORE"},
        {"lot_id": "big", "delta": -20, "reason": "IMMEDIATE_EXPIRE"},
    ])
    require("refund backlog later sweep delta", sweep["deltas"],
            [{"lot_id": "big", "delta": -70, "reason": "EXPIRE_SWEEP"}])


def verify_posting_cases(pg_dsn, lean_binary):
    psql = shutil.which("psql")
    if not psql or not pg_dsn:
        raise ValueError("Fixed-width conformance requires a migrated, disposable PostgreSQL 17 database")
    scenarios = cases()
    inputs = json.dumps(scenarios, separators=(",", ":"))
    expected = evaluate_model(lean_binary, inputs)
    metadata, rows = map(json.loads, checked_run(
        [psql, "-XqAtw", "-v", "ON_ERROR_STOP=1", "--dbname", str(pg_dsn),
         "-v", f"namespace=width-{uuid4().hex}", "-v", f"cases={inputs}", "-f", str(FIXTURE)],
    ).splitlines())
    require("fixed-width PostgreSQL major version", metadata["server_version_num"] // 10000, 17)
    require("fixed-width effective PostgreSQL role", metadata["role"], "loyalty_app_role")
    ids = [case["id"] for case in scenarios]
    require("unique fixed-width test IDs", len(set(ids)), len(ids))
    require("fixed-width Lean test IDs", [case["id"] for case in expected], ids)
    require("fixed-width PostgreSQL test IDs", [case["id"] for case in rows], ids)
    for scenario, model, actual in zip(scenarios, expected, rows, strict=True):
        for phase in ("seed_results", "results"):
            require(f"{model['id']} {phase} length", len(actual[phase]), len(model[phase]))
            for index, (wanted, observed) in enumerate(zip(model[phase], actual[phase], strict=True), 1):
                for field in wanted.keys() | observed.keys():
                    require(f"{model['id']} {phase}[{index}].{field}", observed.get(field), wanted.get(field))
                require(f"{model['id']} {phase}[{index}] result keys", set(observed), set(wanted))
        if scenario["id"] == REFUND_BACKLOG_CASE:
            verify_refund_backlog_regression(lean_binary, scenario, actual)
    return set(ids)


def verify_api_mapping(pg_dsn, lean_binary):
    tenant, wallet = f"width-http-{uuid4().hex}", "width-wallet"
    now = int(time.time())
    key = secrets.token_hex(32)
    token = bearer(key, {"sub": ACTOR, "tenant_id": tenant, "roles": ["loyalty.write", "loyalty.read"],
                         "iss": ISSUER, "aud": AUDIENCE, "exp": now + 3600})
    scenario = {
        "id": "fixed-width-api-22003", "seed": [],
        "commands": [command("Earn", tx, points, tx_time=now, lot_id=tx, expires_at=now + 3600)
                     for tx, points in (("width-limit", I64_MAX), ("width-overflow", 1))],
    }
    model, = evaluate_model(lean_binary, json.dumps([scenario]))
    require("fixed-width API Lean scenario", model["id"], scenario["id"])
    limit, rejection = model["results"]
    require("fixed-width API Lean success", limit["status"], "OK")
    require("fixed-width API Lean rejection", rejection, {"sqlstate": "22003"})

    def request(cmd):
        tx = cmd["tx_id"]
        return {"id": tx, "method": "POST", "path": "/v1/earns", "stamp_tenant": None,
                "headers": {"Authorization": f"Bearer {token}", "Content-Type": "application/json",
                            "Idempotency-Key": cmd["idempotency_key"]},
                "body": {"wallet_id": wallet, "tx_id": tx, "lot_id": cmd["lot_id"], "points": cmd["points"],
                         "expires_epoch": cmd["expires_at"]}}

    requests = [*(request(cmd) for cmd in scenario["commands"]),
                {"id": "width-readback", "method": "GET", "path": f"/v1/wallets/{wallet}",
                 "stamp_tenant": None, "headers": {"Authorization": f"Bearer {token}"}, "body": None}]
    results = run_router_cases(pg_dsn, key, requests)
    require("fixed-width API request IDs", [case["id"] for case in results], [case["id"] for case in requests])
    require("fixed-width API status sequence", [case["status"] for case in results], [200, 409, 200])
    require("fixed-width API error mapping", results[1]["body"]["error_code"], "POINTS_OUT_OF_RANGE")
    state = results[2]["body"]
    require("fixed-width API wallet unchanged", (state["wallet"]["available_balance"],
                                                 state["wallet"]["wallet_seq"]),
            (limit["available_balance"], limit["wallet_seq"]))
    return {scenario["id"]}


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    return verify_posting_cases(pg_dsn, lean_binary) | verify_api_mapping(pg_dsn, lean_binary)
