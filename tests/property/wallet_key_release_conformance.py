"""Differential conformance for production wallet keys and reference scope."""

import json
from pathlib import Path
import secrets
import shutil
import subprocess
import time
from uuid import uuid4

from auth_release_conformance import AUDIENCE, ISSUER, bearer, psql as query, run_router_cases

_FIXTURE = Path(__file__).resolve().parents[2] / "db" / "tests" / "wallet_key_release_posting.sql"
_NOW = 1_795_000_000
_EXPIRY = _NOW + 100


def _command(kind, tx, points, **fields):
    return {"step": 1, "idempotency_key": f"key-{tx}", "tx_time": _NOW, "kind": kind,
            "tx_id": tx, "points": points, **fields}


def _earn(tx="earn", lot="lot", **fields):
    return _command("Earn", tx, 40, **{"lot_id": lot, "expires_at": _EXPIRY, **fields})


def _adjust(tx, lot, points, **fields):
    return _command("AdminAdjust", tx, points, **{
        "lot_id": lot, "expires_at": _EXPIRY, "actor_id": "operator", "approver_id": "approver",
        "adjustment_reason": "correction", **fields,
    })


def _cases():
    def a(cmd):
        return ("a", "primary", cmd)

    def other(cmd):
        return ("a", "secondary", cmd)

    def b(cmd):
        return ("b", "primary", cmd)

    base = _earn()
    duplicate_lot = _earn("same-lot")
    yield "wallet-key-tenant-namespace", [
        a(base),
        other(base),
        other({**base, "tx_id": "changed"}),
        other({**base, "idempotency_key": "new-key"}),
        a({**base, "idempotency_key": "new-key"}),
        a(_earn("same-wallet-lot")),
        other(duplicate_lot),
        other({**duplicate_lot, "step": 8, "tx_time": _NOW + 1}),
        other({**duplicate_lot, "idempotency_key": "new-key", "lot_id": "free-lot"}),
        (*b(base), "a"),
        b(base),
    ]

    extended = {**base, "campaign_id": None, "business_extension": {
        "rate": 1, "sequence": [1, 2], "tx_time": _NOW,
    }}
    retry = dict(reversed(list(extended.items())))
    retry.update(step=7, tx_time=_EXPIRY + 1, business_extension={
        "tx_time": _NOW, "sequence": [1, 2], "rate": 1.0,
    })
    adjust = _adjust("adjust", "lot", 5)
    yield "wallet-key-full-business-payload", [
        a(extended),
        a(_command("Redeem", "redeem", 2)),
        a(retry),
        *(a({**extended, name: changed}) for name, changed in (
            ("tx_id", "changed"), ("expires_at", _EXPIRY + 1), ("points", 41),
            ("lot_id", "changed"), ("campaign_id", "changed"), ("kind", "AdminAdjust"),
            ("business_extension", {**extended["business_extension"], "sequence": [2, 1]}),
            ("business_extension", {**extended["business_extension"], "tx_time": _NOW + 1}),
        )),
        a({k: v for k, v in extended.items() if k != "campaign_id"}),
        a(adjust),
        a({**adjust, "step": 17, "tx_time": _NOW + 1}),
        *(a({**adjust, name: changed}) for name, changed in (
            ("actor_id", "another-operator"), ("approver_id", "another-approver"),
            ("adjustment_reason", "changed"),
        )),
    ]

    restore = _command("PartialReturn", "return", 3, ref_tx_id="redeem")
    yield "wallet-return-wallet-reference", [
        a(base),
        a(_command("Redeem", "redeem", 9)),
        a(_command("Redeem", "redeem2", 6)),
        other(_earn("other-earn", "other-lot")),
        other(restore),
        b(base),
        b(restore),
        a(_command("PartialReturn", "wrong-kind", 3, ref_tx_id="earn")),
        a(_command("PartialReturn", "no-target", 3, ref_tx_id="missing")),
        a({**restore, "idempotency_key": "key-correct-return"}),
        a({**restore, "idempotency_key": "key-correct-return", "ref_tx_id": "redeem2"}),
        b(_command("Redeem", "redeem", 8)),
        b({**restore, "step": 4, "tx_time": _NOW + 1}),
        b({**restore, "idempotency_key": "key-correct-return"}),
    ]

    def claw(tx, ref, **target):
        return _command("Clawback", tx, 2, ref_tx_id=ref, **target)

    implicit = claw("implicit", "earn")
    yield "wallet-clawback-original-earn", [
        a(base),
        a(_earn("earn2", "lot2")),
        a(_adjust("adjustment", "adj-only", 30)),
        other(_earn("other-earn", "other-lot")),
        b(_earn("tenant-b-earn", "lot")),
        b(claw("cross-tenant", "earn", target_lot_id="lot")),
        other(claw("cross-wallet", "earn", target_lot_id="other-lot")),
        a(claw("wrong-kind", "adjustment", target_lot_id="adj-only")),
        a(claw("different-earn", "earn", target_lot_id="lot2")),
        a(claw("different-wallet-lot", "earn", target_lot_id="other-lot")),
        a(claw("missing-lot", "earn", target_lot_id="missing")),
        a(implicit),
        a({**implicit, "target_lot_id": "lot"}),
        a({**implicit, "ref_tx_id": "earn2"}),
        a(claw("explicit", "earn2", target_lot_id="lot2")),
        b(claw("explicit", "tenant-b-earn", target_lot_id="lot")),
    ]

    credit = _adjust("credit", "lot", 5)
    debit = _adjust("debit", "lot", -3)
    yield "wallet-adjustment-lot-reference", [
        a(base),
        other(credit),
        other(debit),
        b(debit),
        a(credit),
        a(debit),
        b(credit),
        b(debit),
        a(_adjust("expired", "lot", -1, tx_time=_EXPIRY)),
        a(_adjust("missing", "missing", -1)),
    ]

    default_earn = _command("Earn", "default-earn", 5, expires_at=_EXPIRY)
    default_credit = _adjust("default-credit", None, 5)
    default_debit = _adjust("default-debit", "", -1)
    yield "wallet-key-effective-lot-id", [
        a(default_earn),
        other(_earn("duplicate-explicit", "lot-default-earn")),
        a(_earn("explicit-credit-basis", "adj-default-credit")),
        a(_earn("explicit-debit-basis", "adj-default-debit")),
        other(default_credit),
        other(default_debit),
        a(default_credit),
        a({**default_credit, "lot_id": ""}),
        a(default_debit),
        b(default_earn),
        b(_adjust("new-default-adjustment", None, 7)),
    ]

    required = _earn("required", "required-lot")
    yield "wallet-key-required-identifiers", [
        b({}),
        (*b({}), "a"),
        *(b({**required, key: invalid})
          for key in ("tx_id", "idempotency_key") for invalid in ("", None)),
        *(b({k: v for k, v in required.items() if k != key})
          for key in ("tx_id", "idempotency_key")),
        a({**required, "tx_id": ""}),
        a({**required, "idempotency_key": ""}),
        a(required),
        a({**required, "tx_id": ""}),
        a({**required, "idempotency_key": ""}),
        a({**required, "step": 2, "tx_time": _NOW + 1}),
    ]


def _run(label, args, command_input=None):
    proc = subprocess.run(args, input=command_input, capture_output=True, text=True, timeout=30)
    if proc.returncode:
        raise ValueError(f"{label} failed:\n{proc.stderr.strip()}")
    return proc.stdout


def _equal(label, observed, expected):
    if observed != expected:
        raise ValueError(f"{label}:\nExpected: {expected!r}\nObserved: {observed!r}")


def _verify_required_identifiers_http(pg_dsn):
    tenant = f"wallet-key-http-{uuid4().hex}"
    now = int(time.time())
    key = secrets.token_hex(32)
    token = bearer(key, {"sub": "release-fixture-writer", "tenant_id": tenant,
                         "roles": ["loyalty.write"], "iss": ISSUER, "aud": AUDIENCE, "exp": now + 600})
    requests = []
    for label, tx_id, idem in (
        ("empty-transaction", "", "present"),
        ("empty-key", "present", ""),
        ("missing-key", "present", None),
    ):
        headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
        if idem is not None:
            headers["Idempotency-Key"] = idem
        requests.append({
            "id": label, "method": "POST", "path": "/v1/earns", "headers": headers,
            "body": {"wallet_id": "wallet", "tx_id": tx_id, "lot_id": label,
                     "points": 8, "expires_epoch": now + 3600},
        })
    observed = run_router_cases(pg_dsn, key, requests)
    _equal("invalid posting identifiers HTTP outcomes",
           [(result["id"], result["status"], result["body"]["error_code"]) for result in observed],
           [(request["id"], 400, "INVALID_REQUEST") for request in requests])
    _equal("invalid HTTP posts create no wallet", query(pg_dsn, """
SELECT count(*) FROM loyalty.wallet WHERE tenant_id = :'tenant';
""", tenant=tenant), ["0"])


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    """Raise on any disagreement; return only cases verified on PostgreSQL 17."""
    psql = shutil.which("psql")
    if not psql or not pg_dsn:
        raise ValueError("Wallet scope conformance requires psql and a migrated PostgreSQL 17 database")
    passed = set()
    for case_id, case in _cases():
        prefix = f"wallet-key-release-{uuid4().hex}"
        tenants = {slot: f"{prefix}-{slot}" for slot in ("a", "b")}
        posts = []
        for slot, wallet, command, *context in case:
            post = {"tenant_id": tenants[slot], "wallet_id": wallet, "command": command}
            if context:
                post["context"] = tenants[context[0]]
            posts.append(post)
        input_json = {"tenants": list(tenants.values()), "posts": posts}
        modeled = json.loads(_run(
            f"{case_id}: Lean", [str(Path(lean_binary).resolve()), "--release-model", "wallet-key-scope"],
            json.dumps(input_json),
        ))
        # Tenant B creates these lots only via fallback; no explicit-ID post can mask a wrong lock.
        lot_locks = [[tenants["b"], lot] for lot in ("lot-default-earn", "adj-new-default-adjustment")
                     if case_id == "wallet-key-effective-lot-id"]
        lines = _run(f"{case_id}: PostgreSQL", [
            psql, "-XqAtw", "-v", "ON_ERROR_STOP=1", "--dbname", pg_dsn, "-f", str(_FIXTURE),
            "-v", f"tenants={json.dumps(input_json['tenants'])}", "-v", f"posts={json.dumps(posts)}",
            "-v", f"lot_locks={json.dumps(lot_locks)}",
        ]).splitlines()
        info, steps, snapshot, locks_held = (json.loads(line) for line in lines)
        if info["server_version_num"] // 10000 != 17 or info["role"] != "loyalty_app_role":
            raise ValueError(f"{case_id}: expected PostgreSQL 17 using loyalty_app_role, got {info!r}")
        _equal(f"{case_id}: PostgreSQL result count", len(steps), len(posts))
        _equal(f"{case_id}: Lean result count", len(modeled["steps"]), len(posts))
        for i, (post, actual, expected) in enumerate(zip(posts, steps, modeled["steps"], strict=True), 1):
            command = post["command"]
            _equal(f"{case_id}/{i} ({command.get('kind')} {command.get('tx_id')})", actual, expected)
        _equal(f"{case_id}: persisted scope and request identity", snapshot, modeled["snapshots"])
        _equal(f"{case_id}: canonical advisory lot locks", locks_held, [True] * len(lot_locks))
        if case_id == "wallet-key-required-identifiers":
            _verify_required_identifiers_http(pg_dsn)
        passed.add(case_id)
    return passed
