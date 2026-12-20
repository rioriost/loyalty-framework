"""Compare Lean admission with production Axum requests and PostgreSQL 17 effects."""

import base64
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import time
from uuid import uuid4


ROOT = Path(__file__).resolve().parents[2]
ISSUER = "release-fixture-issuer"
AUDIENCE = "release-fixture-api"
ACTOR = "fixture:actor@example.test"
APPROVER = "fixture:approver@example.test"
WALLET = "auth-wallet"
OTHER_WALLET = "auth-wallet-only-b"
REVIEW = "auth-review"
OTHER_REVIEW = "auth-review-only-b"
REVIEW_NOTE = "release authorization fixture"

SEED_SQL = """
BEGIN;
SET LOCAL ROLE loyalty_app_role;
SELECT set_config('app.tenant_id', :'tenant', true);
SELECT loyalty.post_wallet_command(:'tenant', :'wallet', jsonb_build_object(
    'kind', 'Earn', 'tx_id', :'earn', 'lot_id', 'seed-lot', 'idempotency_key', :'earn',
    'points', :'points'::int, 'tx_time', :'now'::bigint - 10, 'expires_at', :'now'::bigint + 3600
));
SELECT loyalty.post_wallet_command(:'tenant', :'wallet', jsonb_build_object(
    'kind', 'Redeem', 'tx_id', 'seed-redeem', 'idempotency_key', 'seed-redeem',
    'points', 20, 'tx_time', :'now'::bigint - 9
));
INSERT INTO loyalty.wallet (tenant_id, wallet_id, program_id, member_pseudo_id, tier_code)
    SELECT :'tenant', :'other_wallet', 'prog-std', 'member-b', 'GOLD' WHERE :'suffix' = 'b';
INSERT INTO loyalty.review_case (tenant_id, case_id, wallet_id, source_tx_id, shortfall_points)
    SELECT :'tenant', :'review', :'wallet', :'earn', 5
    UNION ALL SELECT :'tenant', :'other_review', :'wallet', :'earn', 7 WHERE :'suffix' = 'b';
COMMIT;
"""

AUDIT_SQL = """
BEGIN;
SET LOCAL ROLE loyalty_app_role;
SELECT set_config('app.tenant_id', :'tenant', true);
SELECT jsonb_build_object(
    'transactions', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'tenant_id', tenant_id, 'tx_id', tx_id, 'tx_kind', tx_kind, 'wallet_id', wallet_id,
        'net_points', net_points, 'actor_id', actor_id, 'approver_id', approver_id,
        'adjustment_reason', adjustment_reason, 'tx_epoch', tx_epoch
    ) ORDER BY tx_id), '[]') FROM loyalty.ledger_tx WHERE tx_id LIKE 'case-auth-%'),
    'reviews', (SELECT jsonb_object_agg(case_id, jsonb_build_object(
        'status', status, 'resolved_by', resolved_by, 'resolution_note', resolution_note
    )) FROM loyalty.review_case)
);
ROLLBACK;
"""


def call(args, *, text=None, env=None, timeout=30):
    result = subprocess.run(args, input=text, capture_output=True, text=True, cwd=ROOT,
                            env=env, timeout=timeout)
    if result.returncode:
        raise ValueError(f"Authorization fixture command failed ({Path(args[0]).name}):\n"
                         f"{result.stdout}\n{result.stderr}")
    return result.stdout


def psql(dsn, sql, **values):
    executable = shutil.which("psql")
    if executable is None:
        raise ValueError("Authorization conformance requires a psql client")
    args = [executable, "--dbname", dsn, "-XqAt", "-v", "ON_ERROR_STOP=1"]
    for key, value in values.items():
        args.extend(("-v", f"{key}={value}"))
    return call(args, text=sql).splitlines()


def b64(value):
    return base64.urlsafe_b64encode(value).rstrip(b"=")


def bearer(key, claims):
    header = b64(b'{"alg":"HS256","typ":"JWT"}')
    payload = b64(json.dumps(claims, separators=(",", ":")).encode())
    message = b".".join((header, payload))
    return (message + b"." + b64(hmac.digest(key.encode(), message, hashlib.sha256))).decode()


def release_cases(a, b, now, key):
    paths = {
        "earn": ("POST", "/v1/earns", "loyalty.write"),
        "redeem": ("POST", "/v1/redemptions", "loyalty.write"),
        "return": ("POST", "/v1/returns", "loyalty.write"),
        "adjust": ("POST", "/v1/adjustments", "loyalty.adjust"),
        "wallet": ("GET", f"/v1/wallets/{WALLET}", "loyalty.read"),
        "transaction": ("GET", "/v1/transactions/seed-earn-a", "loyalty.read"),
        "list-reviews": ("GET", "/v1/reviews", "loyalty.read"),
        "resolve-review": ("POST", f"/v1/reviews/{REVIEW}/resolve", "loyalty.review"),
    }
    cases = []

    def add(suffix, op="wallet", *, tenant=a, stamp=None, roles=None, tenant_header=None,
            path=None, method=None, owners=None, headers=None, body_patch=None, claims_patch=None, omit=None,
            token_mode="valid", registered_valid=True, invalid_approval=None):
        label = f"auth-{suffix}"
        tx = {"wallet_id": WALLET, "tx_id": f"case-{label}"}
        bodies = {
            "earn": {**tx, "lot_id": f"lot-{label}", "points": 13, "expires_epoch": now + 3600},
            "redeem": {**tx, "points": 4},
            "return": {**tx, "mode": "PARTIAL_RETURN", "ref_tx_id": "seed-redeem", "points": 3},
            "adjust": {**tx, "lot_id": f"lot-{label}", "delta_points": 11,
                       "expires_epoch": now + 3600, "reason": REVIEW_NOTE},
            "resolve-review": {"resolution": "DEBT_RECORDED", "resolved_by": "untrusted-payload",
                               "note": REVIEW_NOTE},
        }
        route_method, route_path, role = paths[op]
        body = bodies.get(op)
        if body_patch:
            body = {**body, **body_patch}
        approval = {"approver_id": APPROVER, "adjustment": body} if op == "adjust" else None
        if invalid_approval == "absent":
            approval = None
        elif invalid_approval == "same-subject":
            approval = {**approval, "approver_id": ACTOR}
        elif invalid_approval == "different-payload":
            approval = {**approval, "adjustment": {**body, "delta_points": body["delta_points"] + 1}}
        # The authorization model receives the normalized, independently verified approval.
        claims = {"sub": ACTOR, "tenant_id": tenant, "roles": [role] if roles is None else roles,
                  "approval": approval}
        signed = {**claims, "iss": ISSUER, "aud": AUDIENCE, "exp": now + 3600, **(claims_patch or {})}
        if omit:
            signed.pop(omit)
        app_claims = {name: signed[name] for name in claims} if omit not in claims else None
        wire_claims = ({name: value for name, value in signed.items() if name != "approval"}
                       if op == "adjust" else signed)
        token = bearer(key if token_mode != "bad-signature" else key + "invalid", wire_claims)
        if token_mode == "malformed":
            token = "invalid-token"
        wire_headers = dict(headers or {})
        if token_mode != "absent":
            scheme = "Basic" if token_mode == "wrong-scheme" else "bearer"
            wire_headers["Authorization"] = f"{scheme} {token}"
        if approval is not None:
            wire_headers["X-Adjustment-Approval"] = bearer(key, {
                "iss": ISSUER, "aud": AUDIENCE, "iat": now, "exp": now + 300,
                "sub": approval["approver_id"], "tenant_id": tenant, "actor_id": ACTOR,
                "roles": ["loyalty.adjust.approve"], "adjustment": approval["adjustment"],
            })
        if tenant_header is not None:
            wire_headers["X-Tenant-Id"] = tenant_header
        if body is not None:
            wire_headers["Content-Type"] = "application/json"
            wire_headers["Idempotency-Key"] = label
        cases.append((
            {"id": label, "resource_tenants": owners, "request": {
                "operation": op,
                "jwt_valid": token_mode == "valid" and registered_valid,
                "claims": app_claims, "tenant_header": tenant_header, "stamp_tenant": stamp,
                "client_actor": wire_headers.get("X-Actor-Id"),
                "client_approver": wire_headers.get("X-Approver-Id"),
                "client_role": wire_headers.get("X-Actor-Role"),
                "client_isolation_mode": wire_headers.get("X-Isolation-Mode"),
                "adjustment": body if op == "adjust" else None,
            }},
            {"id": label, "method": method or route_method, "path": path or route_path,
             "stamp_tenant": stamp, "headers": wire_headers, "body": body},
        ))

    for mode in ("absent", "wrong-scheme", "malformed", "bad-signature"):
        add(mode, token_mode=mode)
    for name, changes in (
        ("expired", {"exp": now - 120}), ("not-yet-valid", {"nbf": now + 3600}),
        ("wrong-issuer", {"iss": "not-the-fixture-issuer"}),
        ("wrong-audience", {"aud": "not-the-fixture-audience"}),
    ):
        add(name, claims_patch=changes, registered_valid=False)
    for name, changes in (
        ("invalid-subject", {"sub": ""}), ("invalid-tenant", {"tenant_id": "tenant with space"}),
        ("overlong-subject", {"sub": "a" * 129}), ("non-ascii-subject", {"sub": "rôle"}),
    ):
        add(name, claims_patch=changes)
    add("missing-subject", omit="sub", registered_valid=False)
    add("missing-roles", omit="roles")
    add("empty-roles", roles=[])
    add("role-case-mismatch", roles=["LOYALTY.READ"])
    add("multiple-roles-allow", roles=["unrelated", "loyalty.read"], owners=[a, b])
    add("tenant-header-match", tenant_header=a, owners=[a, b])
    add("tenant-header-mismatch", tenant_header=b, owners=[a, b])
    add("tenant-header-empty", tenant_header="", owners=[a, b])
    add("tenant-header-nonascii", tenant_header="ténant", owners=[a, b])
    add("tenant-header-mismatch-write", "earn", tenant_header=b)
    add("shared-other-tenant", tenant=b, owners=[a, b])
    add("shared-other-tenant-transaction", "transaction",
        tenant=b, path="/v1/transactions/seed-earn-b", owners=[b])
    add("shared-other-tenant-list-reviews", "list-reviews", tenant=b)
    add("cross-tenant-wallet-hidden", path=f"/v1/wallets/{OTHER_WALLET}", owners=[b])
    add("cross-tenant-transaction-hidden", "transaction", path="/v1/transactions/seed-earn-b", owners=[b])
    add("cross-tenant-review-hidden", "resolve-review",
        path=f"/v1/reviews/{OTHER_REVIEW}/resolve", owners=[b])
    add("stamp-allow", stamp=a, owners=[a, b], headers={"X-Isolation-Mode": "SharedRls"})
    add("stamp-wrong-tenant", tenant=b, stamp=a, owners=[a, b])
    add("stamp-spoof-isolation", tenant=b, stamp=a, owners=[a, b],
        headers={"X-Isolation-Mode": "SharedRls"})
    add("stamp-wrong-tenant-write", "earn", tenant=b, stamp=a)
    add("stamp-write-allow", "earn", stamp=a, headers={"X-Isolation-Mode": "SharedRls"})
    add("head-allow", method="HEAD", owners=[a, b])
    add("head-wrong-role", method="HEAD", owners=[a, b], roles=["loyalty.write"])

    for op, (_, _, role) in paths.items():
        owners = {"wallet": [a, b], "transaction": [a], "resolve-review": [a, b]}.get(op)
        wrong_role = "loyalty.read" if role == "loyalty.write" else "loyalty.write"
        spoofed = {"X-Actor-Id": "untrusted-actor", "X-Approver-Id": "untrusted-approver",
                   "X-Actor-Role": role, "X-Isolation-Mode": "DeploymentStamp",
                   "X-Debug-Tx-Time": "123"}
        add(f"{op}-wrong-role", op, roles=[wrong_role], owners=owners, headers=spoofed)
        add(f"{op}-allow", op, owners=owners, headers=spoofed)
    clawback = {"mode": "CLAWBACK", "ref_tx_id": "seed-earn-a", "target_lot_id": "seed-lot", "points": 2}
    add("clawback-wrong-role", "return", body_patch=clawback, roles=["loyalty.read"])
    add("clawback-allow", "return", body_patch=clawback)
    for problem in ("absent", "same-subject", "different-payload"):
        add(f"adjust-approval-{problem}", "adjust", invalid_approval=problem,
            headers={"X-Approver-Id": "untrusted-approver", "X-Approved-Adjustment": "untrusted-digest"})
    return cases


def require(label, actual, expected):
    if actual != expected:
        raise ValueError(f"{label}: expected {expected!r}, got {actual!r}")


ROUTER_TEST = ["cargo", "test", "--locked", "--release", "-p", "loyalty-api", "--lib"]


def prepare_router():
    # Mint short-lived approval tokens only after the initial compile.
    call([*ROUTER_TEST, "--no-run"], timeout=600)


def run_router_cases(pg_dsn, key, requests):
    # Exercise the actual router and PostgreSQL role without imposing the release binary's TLS
    # startup policy on the disposable CI database.
    router_results = call(
        [*ROUTER_TEST, "tests::release_conformance_production_router",
         "--", "--exact", "--ignored", "--nocapture"],
        text=json.dumps({"key": key, "issuer": ISSUER, "audience": AUDIENCE, "requests": requests}),
        env={**os.environ, "RELEASE_AUTH_PG_DSN": str(pg_dsn)}, timeout=600,
    )
    marker = "RELEASE_AUTH_CASES="
    require("production router result count marker", router_results.count(marker), 1)
    return json.loads(router_results.split(marker)[1].splitlines()[0])


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    lean_binary = Path(lean_binary).resolve()
    version, = psql(pg_dsn, "SHOW server_version_num;\n")
    require("authorization fixture PostgreSQL major version", int(version) // 10000, 17)
    prepare_router()
    a, b = (f"auth-release-{uuid4().hex}-{suffix}" for suffix in ("a", "b"))
    now = int(time.time())
    key = secrets.token_hex(32)
    for tenant, suffix, points in ((a, "a", 100), (b, "b", 200)):
        seeded = psql(pg_dsn, SEED_SQL, tenant=tenant, now=now, wallet=WALLET, points=points,
                      earn=f"seed-earn-{suffix}", suffix=suffix, other_wallet=OTHER_WALLET,
                      review=REVIEW, other_review=OTHER_REVIEW)
        require(f"authorization seed {suffix}", [json.loads(row)["status"] for row in seeded[1:]],
                ["OK", "OK"])
    cases = release_cases(a, b, now, key)
    models, requests = map(list, zip(*cases, strict=True))
    expected = json.loads(call(
        [str(lean_binary), "--release-model", "tenant-authorization"],
        text=json.dumps(models),
    ))
    actual = run_router_cases(pg_dsn, key, requests)
    ids = [case["id"] for case in models]
    require("unique authorization case IDs", len(set(ids)), len(ids))
    require("Lean authorization case order", [result["id"] for result in expected], ids)
    require("router authorization case order", [result["id"] for result in actual], ids)

    expected_writes = {a: [], b: []}
    expected_reviews = {
        a: {REVIEW: {"status": "OPEN", "resolved_by": None, "resolution_note": None}},
        b: {case: {"status": "OPEN", "resolved_by": None, "resolution_note": None}
            for case in (REVIEW, OTHER_REVIEW)},
    }
    for model, request, want, got in zip(models, requests, expected, actual, strict=True):
        label, op = model["id"], model["request"]["operation"]
        require(label + " admission status", got["status"], want["status"])
        if request["method"] == "HEAD":
            require(label + " HEAD body", got["body"], None)
            continue
        body = got["body"]
        require(label + " error code", body.get("error_code"), want["error_code"])
        if want["authorization"] is None:
            continue
        context = want["authorization"]
        effective = context["effective"]
        tenant, actor = effective["tenant_id"], effective["actor_id"]
        if op == "wallet":
            require(label + " effective wallet tenant", body["wallet"]["tenant_id"], tenant)
            require(label + " wallet id", body["wallet"]["wallet_id"], WALLET)
            if label == "auth-shared-other-tenant":
                require(label + " nonoverlapping balance", body["wallet"]["available_balance"], 180)
        elif op == "transaction":
            suffix, net = ("a", 100) if tenant == a else ("b", 200)
            require(label + " selected transaction", (body["tx_id"], body["net_points"]),
                    (f"seed-earn-{suffix}", net))
        elif op in ("list-reviews", "resolve-review"):
            require(label + " effective tenant", body["tenant_id"], tenant)
            if op == "list-reviews":
                expected_rows = [(tenant, case) for case in sorted(expected_reviews[tenant])]
                rows = sorted((review["tenant_id"], review["case_id"]) for review in body["reviews"])
                require(label + " tenant review set", rows, expected_rows)
            else:
                review = {"status": "DEBT_RECORDED", "resolved_by": actor, "resolution_note": REVIEW_NOTE}
                expected_reviews[tenant][REVIEW] = review
                require(label + " signed reviewer audit", {field: body[field] for field in review}, review)
        else:
            kind, net = {"earn": ("EARN", 13), "redeem": ("REDEEM", -4),
                         "return": ("PARTIAL_RETURN", 3), "adjust": ("ADJUSTMENT", 11)}[op]
            if request["body"].get("mode") == "CLAWBACK":
                kind, net = "CLAWBACK", -2
            expected_writes[tenant].append({
                "tenant_id": tenant, "tx_id": request["body"]["tx_id"], "tx_kind": kind,
                "wallet_id": WALLET, "net_points": net, "actor_id": actor if op == "adjust" else None,
                "approver_id": context["approver_id"], "adjustment_reason": REVIEW_NOTE if op == "adjust" else None,
            })

    for tenant in a, b:
        snapshot = json.loads(psql(pg_dsn, AUDIT_SQL, tenant=tenant)[-1])
        for transaction in snapshot["transactions"]:
            tx_time = transaction.pop("tx_epoch")
            if not now <= tx_time <= int(time.time()):
                raise ValueError("Authorization fixture must ignore client-supplied transaction epochs")
        require(f"{tenant} authorized production writes", snapshot["transactions"],
                sorted(expected_writes[tenant], key=lambda row: row["tx_id"]))
        require(f"{tenant} authorized review state", snapshot["reviews"], expected_reviews[tenant])
    return set(ids)
