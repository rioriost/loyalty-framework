"""Differential coverage of campaign budget posting on real PostgreSQL 17."""

from dataclasses import dataclass
import json
from pathlib import Path
import shutil
import subprocess
from uuid import uuid4


_FIXTURE = Path(__file__).resolve().parents[2] / "db" / "tests" / "campaign_release_posting.sql"
_CAMPAIGN = "budget-release"
_DECOY = "budget-decoy"
_START = 1_700_000_000
_END = _START + 100
_ERRORS = {
    "inactive": {"sqlstate": "L0004", "message": "CAMPAIGN_NOT_ACTIVE"},
    "exhausted": {"sqlstate": "L0005", "message": "CAMPAIGN_BUDGET_EXHAUSTED"},
    "conflict": {"sqlstate": "L0001", "message": "IDEMPOTENCY_CONFLICT"},
}


@dataclass(frozen=True)
class _Case:
    id: str
    shard: int
    balances: tuple[int | None, ...]
    commands: tuple[dict, ...]
    outcomes: tuple[tuple[str, int | None], ...]


def _earn(i, time, points):
    return {
        "step": i, "kind": "Earn", "campaign_id": _CAMPAIGN, "tx_time": time,
        "tx_id": f"tx-{i}", "lot_id": f"lot-{i}", "idempotency_key": f"key-{i}",
        "points": points, "expires_at": _END + 3600,
    }


def _cases():
    balances = (12, 7, 17)
    first = _earn(1, _START + 10, 3)
    return (
        _Case("campaign-start-boundary", 1, balances,
              (_earn(1, _START - 1, 3), _earn(1, _START, 3)),
              (("inactive", 7), ("posted", 4))),
        _Case("campaign-end-boundary", 2, balances,
              (_earn(1, _END - 1, 4), _earn(2, _END, 4)),
              (("posted", 13), ("inactive", 13))),
        _Case("campaign-exhausted-rollback", 1, balances,
              (_earn(1, _START + 10, 8), _earn(1, _START + 10, 7), _earn(2, _START + 11, 1)),
              (("exhausted", 7), ("posted", 0), ("exhausted", 0))),
        _Case("campaign-exact-retry", 1, balances,
              (first, first, _earn(2, _START + 11, 4), {**first, "points": 2}, first),
              (("posted", 4), ("replay", 4), ("posted", 0), ("conflict", 0), ("replay", 0))),
        _Case("campaign-missing-shard", 2, (12, 7, None),
              (_earn(1, _START + 10, 1),), (("exhausted", None),)),
    )


def _equal(label, actual, expected):
    if json.dumps(actual, sort_keys=True) != json.dumps(expected, sort_keys=True):
        raise ValueError(f"{label}: expected {expected!r}, got {actual!r}")


def _run(label, argv, payload=None):
    try:
        proc = subprocess.run(argv, input=payload, text=True, capture_output=True, timeout=30)
    except subprocess.TimeoutExpired:
        raise ValueError(f"{label}: timed out") from None
    if proc.returncode != 0:
        raise ValueError(f"{label}: failed ({proc.returncode}):\n{proc.stderr.strip()}")
    return proc.stdout


def _shards(balances):
    return [{"shard_id": i, "remaining_points": points}
            for i, points in enumerate(balances) if points is not None]


def _budget(snapshot, campaign=_CAMPAIGN):
    return [{key: row[key] for key in ("shard_id", "remaining_points")}
            for row in snapshot["shards"] if row["campaign_id"] == campaign]


def _check_steps(case, tenant, wallet, baseline, pg_steps, model_steps):
    posted = []
    previous = baseline
    for i, (cmd, plan, pg, model) in enumerate(
        zip(case.commands, case.outcomes, pg_steps, model_steps, strict=True), 1
    ):
        label = f"{case.id} step {i}"
        outcome, remaining = plan
        budget = _shards(remaining if sh == case.shard else points
                         for sh, points in enumerate(case.balances))
        _equal(f"{label} Lean model", model, {"outcome": outcome, "shards": budget})
        result, snapshot = pg["result"], pg["snapshot"]
        _equal(f"{label} PostgreSQL shards", _budget(snapshot), model["shards"])

        if outcome in _ERRORS:
            _equal(f"{label} SQL error", result, _ERRORS[outcome])
        else:
            deltas = []
            if outcome == "posted":
                posted.append(cmd)
                deltas = [{"lot_id": cmd["lot_id"], "delta": cmd["points"], "reason": "EARN"}]
            points = sum(earn["points"] for earn in posted)
            wallet_state = {"wallet_seq": len(posted), "available_balance": points, "review_debt_total": 0}
            expected = {
                **wallet_state, "step": cmd["step"], "idempotency_key": cmd["idempotency_key"],
                "status": "OK", "error_code": None, "idempotent_replay": outcome == "replay",
                "deltas": deltas,
                "lots": [{
                    "lot_id": earn["lot_id"], "earned_at": earn["tx_time"], "expires_at": earn["expires_at"],
                    "initial_points": earn["points"], "remaining_points": earn["points"], "expired_points": 0,
                } for earn in sorted(posted, key=lambda earn: earn["lot_id"])],
            }
            if outcome == "posted":
                expected["transaction"] = {
                    "tenant_id": tenant, "wallet_id": wallet, "tx_id": cmd["tx_id"],
                    "wallet_seq": len(posted), "tx_kind": "EARN", "net_points": cmd["points"],
                    "ref_tx_id": None, "idempotency_key": cmd["idempotency_key"], "tx_time": cmd["tx_time"],
                    "actor_id": None, "approver_id": None, "deltas": deltas, "review_shortfall": 0,
                }
            _equal(f"{label} SQL response", result, expected)

        if outcome == "posted":
            before_shards = previous["shards"]
            after_shards = snapshot["shards"]
            for before, after in zip(before_shards, after_shards, strict=True):
                if (before["campaign_id"], before["shard_id"]) == (_CAMPAIGN, case.shard):
                    before = {**before, "remaining_points": remaining, "updated_at": after["updated_at"]}
                _equal(f"{label} shard row", after, before)
            _equal(f"{label} persisted wallet", [
                {key: row[key] for key in ["wallet_id", *wallet_state]} for row in snapshot["wallets"]
            ], [{"wallet_id": wallet, **wallet_state}])
            for table in ("lots", "keys", "receipts", "transactions", "ledger", "entries", "outbox"):
                _equal(f"{label} persisted {table} count", len(snapshot[table]), len(posted))
            _equal(f"{label} unexpected reviews", snapshot["reviews"], [])
        else:
            _equal(f"{label} unchanged snapshot", snapshot, previous)
        previous = snapshot


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    """Raise on any missing or disagreeing evidence; return only verified case IDs."""
    psql = shutil.which("psql")
    if not psql or not pg_dsn:
        raise ValueError("Campaign conformance requires psql and a migrated PostgreSQL 17 database")
    cases = _cases()
    for case in cases:
        tenant = f"tenant-campaign-release-{uuid4().hex}"
        initial = _shards(case.balances)
        values = {
            "tenant": tenant, "selected_shard": case.shard, "starts_at": _START,
            "ends_at": _END, "shards": json.dumps(initial), "commands": json.dumps(case.commands),
        }
        argv = [psql, "-XqAtw", "-v", "ON_ERROR_STOP=1", "--dbname", pg_dsn, "-f", str(_FIXTURE)]
        for key, value in values.items():
            argv.extend(["-v", f"{key}={value}"])
        lines = _run(f"{case.id} PostgreSQL", argv).splitlines()
        _equal(f"{case.id} SQL output count", len(lines), len(case.commands) + 2)
        seed, *pg_steps, rolled_back = map(json.loads, lines)
        _equal(f"{case.id} PostgreSQL major version", seed["server_version_num"] // 10000, 17)
        _equal(f"{case.id} posting role", seed["role"], "loyalty_app_role")
        _equal(f"{case.id} effective tenant", seed["tenant"], tenant)
        _equal(f"{case.id} wallet shard", seed["selected_shard"], case.shard)
        wallet, baseline = seed["wallet_id"], seed["snapshot"]
        _equal(f"{case.id} initial shards", _budget(baseline), initial)
        _equal(f"{case.id} decoy shard", _budget(baseline, _DECOY),
               [{"shard_id": case.shard, "remaining_points": 100}])
        for table in ("wallets", "lots", "keys", "receipts", "transactions", "ledger", "entries", "outbox", "reviews"):
            _equal(f"{case.id} initial {table}", baseline[table], [])

        model_input = {
            "window": {"starts_at": _START, "ends_at": _END},
            "wallet_id": wallet, "selected_shard": seed["selected_shard"], "shards": _budget(baseline),
            "commands": [{
                "idempotency_key": cmd["idempotency_key"], "tx_time": cmd["tx_time"],
                "request": {"wallet_id": wallet, **{key: cmd[key] for key in ("tx_id", "lot_id", "expires_at", "points")}},
            } for cmd in case.commands],
        }
        model = json.loads(_run(
            f"{case.id} Lean", [str(lean_binary), "--release-model", "campaign-budget"], json.dumps(model_input)
        ))
        if not isinstance(model, dict) or model.keys() != {"steps"} or not isinstance(model["steps"], list):
            raise ValueError(f"{case.id}: invalid Lean campaign model response")
        _check_steps(case, tenant, wallet, baseline, pg_steps, model["steps"])
        _equal(f"{case.id} explicit savepoint rollback", rolled_back, baseline)
    return {case.id for case in cases}
