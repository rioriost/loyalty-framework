"""Compare Lean review transitions with the production Axum route and committed PostgreSQL audit."""

import json
from pathlib import Path
import secrets
import time
from uuid import uuid4

from auth_release_conformance import AUDIENCE, ISSUER, bearer, call, psql, require, run_router_cases


SEED_SHORTFALL_SQL = """
BEGIN;
SET LOCAL ROLE loyalty_app_role;
SELECT set_config('app.tenant_id', :'tenant', true);
SELECT loyalty.post_wallet_command(:'tenant', :'wallet', jsonb_build_object(
    'kind', 'Earn', 'tx_id', :'earn', 'lot_id', :'lot', 'idempotency_key', :'earn',
    'points', :'shortfall'::bigint, 'tx_time', :'now'::bigint - 30, 'expires_at', :'now'::bigint + 3600
))->>'status';
SELECT loyalty.post_wallet_command(:'tenant', :'wallet', jsonb_build_object(
    'kind', 'Redeem', 'tx_id', :'redeem', 'idempotency_key', :'redeem',
    'points', :'shortfall'::bigint, 'tx_time', :'now'::bigint - 20
))->>'status';
SELECT loyalty.post_wallet_command(:'tenant', :'wallet', jsonb_build_object(
    'kind', 'Clawback', 'tx_id', :'clawback', 'idempotency_key', :'clawback',
    'points', :'shortfall'::bigint, 'tx_time', :'now'::bigint - 10,
    'ref_tx_id', :'earn', 'target_lot_id', :'lot'
))->>'status';
COMMIT;
"""

LOWER_DEBT_SQL = """
BEGIN;
SET LOCAL ROLE loyalty_app_role;
SELECT set_config('app.tenant_id', :'tenant', true);
UPDATE loyalty.wallet SET review_debt_total = review_debt_total - 1
 WHERE tenant_id = :'tenant' AND wallet_id = :'wallet';
COMMIT;
"""

SNAPSHOT_SQL = """
BEGIN READ ONLY;
SET LOCAL ROLE loyalty_app_role;
SELECT set_config('app.tenant_id', :'tenant', true);
SELECT jsonb_build_object(
    'observed_at', (extract(epoch FROM clock_timestamp()) * 1000000)::bigint,
    'wallets', (SELECT jsonb_object_agg(wallet_id, review_debt_total) FROM loyalty.wallet),
    'reviews', (SELECT jsonb_object_agg(case_id, jsonb_build_object(
        'case_id', case_id, 'wallet_id', wallet_id, 'source_tx_id', source_tx_id,
        'shortfall_points', shortfall_points, 'status', status, 'resolved_by', resolved_by,
        'resolution_note', resolution_note,
        'created_at', (extract(epoch FROM created_at) * 1000000)::bigint,
        'resolved_at', (extract(epoch FROM resolved_at) * 1000000)::bigint
    )) FROM loyalty.review_case)
);
ROLLBACK;
"""


def seed_shortfall(pg_dsn, tenant, wallet, index, points, now):
    prefix = f"{wallet}-{index}"
    clawback = f"{prefix}-clawback"
    seeded = psql(pg_dsn, SEED_SHORTFALL_SQL, tenant=tenant, wallet=wallet, now=now,
                  shortfall=points, earn=f"{prefix}-earn", redeem=f"{prefix}-redeem",
                  clawback=clawback, lot=f"{prefix}-lot")
    require(f"{prefix} posted earn, redemption and clawback", seeded[1:], ["OK"] * 3)
    return {"case_id": f"REV-{clawback}", "wallet_id": wallet, "source_tx_id": clawback,
            "shortfall_points": points}


def review_request(tenant, case_id, label, resolution, key, now):
    model = {
        "id": label, "resolution": resolution, "signed_actor": f"fixture:{label}",
        "supplied_actor": f"untrusted-body:{label}", "note": f"審査: {label} – reviewer's note\n合成データ",
        "server_time": label,
    }
    signed = bearer(key, {"sub": model["signed_actor"], "tenant_id": tenant, "roles": ["loyalty.review"],
                          "iss": ISSUER, "aud": AUDIENCE, "exp": now + 3600})
    wire = {
        "id": label, "method": "POST", "path": f"/v1/reviews/{case_id}/resolve",
        "headers": {"Authorization": f"Bearer {signed}", "Content-Type": "application/json",
                    "X-Actor-Id": f"untrusted-header:{label}", "X-Debug-Tx-Time": "1"},
        "body": {"resolution": resolution, "resolved_by": model["supplied_actor"],
                 "note": model["note"], "resolved_at": "1970-01-01T00:00:01Z"},
    }
    return model, wire


def release_cases(pg_dsn, tenant, key, now):
    scenarios = []
    wire_requests = []
    debts = {}
    reviews = {}
    for wallet, shortfalls, requests in (
        ("waived", (13, 7), (("review-waived", "WAIVED"), ("review-waived-already-resolved", "RECOVERED"))),
        ("debt-recorded", (11, 5), (("review-debt-recorded", "DEBT_RECORDED"),
                                    ("review-debt-recorded-already-resolved", "WAIVED"))),
        ("recovered", (17,), (("review-recovered", "RECOVERED"),
                              ("review-recovered-already-resolved", "RECOVERED"))),
        ("invalid", (19,), (("review-invalid-resolution", "OPEN"),)),
        ("missing", (21,), (("review-missing-case", "RECOVERED"),)),
        ("underflow", (23,), (("review-debt-underflow-rolls-back", "WAIVED"),)),
    ):
        seeded = [seed_shortfall(pg_dsn, tenant, wallet, i, points, now)
                  for i, points in enumerate(shortfalls)]
        debt = sum(shortfalls)
        if wallet == "underflow":
            # Deliberately inconsistent scratch data makes the wallet's CHECK fail after the audit UPDATE.
            psql(pg_dsn, LOWER_DEBT_SQL, tenant=tenant, wallet=wallet)
            debt -= 1
        target = None if wallet == "missing" else seeded[0]
        case_id = target["case_id"] if target else "not-a-review"
        models, wires = map(list, zip(*(review_request(tenant, case_id, label, resolution, key, now)
                                       for label, resolution in requests), strict=True))
        scenarios.append({"review": target, "review_debt_total": debt, "requests": models})
        wire_requests.append((wallet, wires))
        debts[wallet] = debt
        reviews.update((row["case_id"], {**row, "status": "OPEN", "resolved_by": None,
                        "resolution_note": None, "resolved_at": None}) for row in seeded)
    return scenarios, wire_requests, debts, reviews


def verify_snapshot(snapshot, before, debts, reviews, resolved_times):
    require("persisted wallet debts", snapshot["wallets"], debts)
    require("persisted review case IDs", set(snapshot["reviews"]), set(reviews))
    for case_id, expected in reviews.items():
        actual = dict(snapshot["reviews"][case_id])
        created_at = actual.pop("created_at")
        timestamp_marker = expected["resolved_at"]
        if before is not None:
            require(f"{case_id} original creation time", created_at, before["reviews"][case_id]["created_at"])
        if timestamp_marker is not None and timestamp_marker not in resolved_times:
            stamp = actual["resolved_at"]
            require(f"{timestamp_marker} database-generated resolution time in the request window",
                    isinstance(stamp, int) and max(created_at, before["observed_at"])
                    <= stamp <= snapshot["observed_at"], True)
            resolved_times[timestamp_marker] = stamp
        require(f"{case_id} persisted review audit", actual,
                {**expected, "resolved_at": resolved_times.get(timestamp_marker)})


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    version, = psql(pg_dsn, "SHOW server_version_num;\n")
    require("review lifecycle PostgreSQL major version", int(version) // 10000, 17)
    tenant = f"review-release-{uuid4().hex}"
    now = int(time.time())
    key = secrets.token_hex(32)
    scenarios, wire_requests, debts, reviews = release_cases(pg_dsn, tenant, key, now)
    expected = json.loads(call(
        [str(Path(lean_binary).resolve()), "--release-model", "review-lifecycle"],
        text=json.dumps(scenarios),
    ))
    ids = [[request["id"] for request in scenario["requests"]] for scenario in scenarios]
    verified = {label for group in ids for label in group}
    require("unique review lifecycle IDs", len(verified), sum(map(len, ids)))
    require("Lean review lifecycle case order", [[row["id"] for row in group] for group in expected], ids)

    def snapshot():
        return json.loads(psql(pg_dsn, SNAPSHOT_SQL, tenant=tenant)[-1])

    before = snapshot()
    resolved_times = {}
    verify_snapshot(before, None, debts, reviews, resolved_times)
    for phase in range(max(map(len, ids))):
        requests = [(wallet, wires[phase], outcomes[phase])
                    for (wallet, wires), outcomes in zip(wire_requests, expected, strict=True)
                    if phase < len(wires)]
        actual = run_router_cases(pg_dsn, key, [wire for _, wire, _ in requests])
        require("router review lifecycle case order", [row["id"] for row in actual],
                [wire["id"] for _, wire, _ in requests])
        for (wallet, wire, want), got in zip(requests, actual, strict=True):
            label = wire["id"]
            require(f"{label} HTTP status", got["status"], want["status"])
            require(f"{label} HTTP error code", got["body"].get("error_code"), want["error_code"])
            review = want["review"]
            if want["error_code"] is None:
                fields = {name: value for name, value in review.items() if name != "resolved_at"}
                fields["tenant_id"] = tenant
                require(f"{label} successful response audit", {name: got["body"][name] for name in fields}, fields)
            if review is not None:
                reviews[review["case_id"]] = review
            debts[wallet] = want["review_debt_total"]

        # A separate connection observes only what the production handler actually committed.
        committed = snapshot()
        verify_snapshot(committed, before, debts, reviews, resolved_times)
        before = committed
    return verified
