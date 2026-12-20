"""Compare dual-control authorization and audit with production Axum and PostgreSQL."""

import json
from pathlib import Path
import secrets
import time
from uuid import uuid4

from auth_release_conformance import (
    ACTOR, APPROVER, AUDIENCE, ISSUER, bearer, call, prepare_router, psql, require, run_router_cases,
)


SNAPSHOT_SQL = """
BEGIN READ ONLY;
SET LOCAL ROLE loyalty_app_role;
SELECT set_config('app.tenant_id', :'tenant', true);
SELECT jsonb_build_object(
    'counts', jsonb_build_array(
        (SELECT count(*) FROM loyalty.wallet),
        (SELECT count(*) FROM loyalty.point_lot),
        (SELECT count(*) FROM loyalty.ledger_tx),
        (SELECT count(*) FROM loyalty.tx_lookup),
        (SELECT count(*) FROM loyalty.lot_entry),
        (SELECT count(*) FROM loyalty.idempotency_index),
        (SELECT count(*) FROM loyalty.command_result),
        (SELECT count(*) FROM loyalty.outbox),
        (SELECT count(*) FROM loyalty.review_case)
    ),
    'audit', COALESCE((SELECT jsonb_agg(jsonb_build_object(
        'tenant_id', t.tenant_id, 'actor_id', t.actor_id, 'approver_id', t.approver_id,
        'adjustment_reason', t.adjustment_reason, 'wallet_id', t.wallet_id, 'tx_id', t.tx_id,
        'idempotency_key', t.idempotency_key, 'net_points', t.net_points, 'tx_epoch', t.tx_epoch,
        'tx_kind', t.tx_kind, 'lot_id', p.lot_id, 'expires_epoch', p.expires_epoch,
        'wallet_seq', w.wallet_seq, 'available_balance', w.available_balance,
        'event_type', o.event_type, 'event_payload', o.payload_json
    ) ORDER BY t.tx_id)
    FROM loyalty.ledger_tx t
    LEFT JOIN loyalty.wallet w USING (tenant_id, wallet_id)
    LEFT JOIN loyalty.point_lot p
      ON (p.tenant_id, p.wallet_id, p.source_tx_id) = (t.tenant_id, t.wallet_id, t.tx_id)
    LEFT JOIN loyalty.outbox o
      ON o.tenant_id = t.tenant_id AND o.wallet_id = t.wallet_id AND o.event_id = 'tx:' || t.tx_id
    ), '[]'::jsonb)
);
ROLLBACK;
"""

ACTOR_ROLE = "loyalty.adjust"
APPROVAL_ROLE = "loyalty.adjust.approve"
SPOOFED_HEADERS = {
    "X-Actor-Id": "unsigned-actor",
    "X-Approver-Id": "unsigned-approver",
    "X-Approved-Adjustment": "unsigned-digest",
    "X-Actor-Role": APPROVAL_ROLE,
    "X-Debug-Tx-Time": "1",
}


def release_cases(a, b, key, now):
    def case(suffix, *, tenant=a, stamp=None, slot=None, actor_patch=None, approval_patch=None,
             actor_mode="valid", approval_mode="valid", omitted=None, payload_patch=None,
             spoof=False, legacy=False):
        label = f"adjustment-{suffix}"
        slot = slot or label
        approved = {"wallet_id": slot, "tx_id": slot, "lot_id": slot,
                    "delta_points": 17, "expires_epoch": now + 3600,
                    "reason": "合成データ – correction approved\nrelease fixture"}
        body = {**approved, **(payload_patch or {})}
        registered = {"iss": ISSUER, "aud": AUDIENCE, "exp": now + 300}
        actor = {"sub": ACTOR, "tenant_id": tenant, "roles": [ACTOR_ROLE], **(actor_patch or {})}
        actor_claims = {**registered, **actor}
        if legacy:
            actor_claims["approval"] = {"approver_id": APPROVER, "adjustment": approved}
        approval_claims = {
            **registered, "iat": now, "sub": APPROVER, "tenant_id": tenant,
            "roles": [APPROVAL_ROLE], "actor_id": actor["sub"], "adjustment": approved,
            **(approval_patch or {}),
        }
        if omitted:
            del approval_claims[omitted]
        actor_token = bearer(key if actor_mode != "invalid-signature" else key + "-other", actor_claims)
        approval_token = bearer(key if approval_mode != "invalid-signature" else key + "-other", approval_claims)
        headers = {"Idempotency-Key": slot, "Content-Type": "application/json"}
        if spoof:
            headers.update(SPOOFED_HEADERS)
        if actor_mode != "missing":
            headers["Authorization"] = f"Bearer {actor_token}"
        if approval_mode != "missing":
            headers["X-Adjustment-Approval"] = {
                "malformed": "invalid-token", "actor-token": actor_token,
            }.get(approval_mode, approval_token)
        if approval_mode == "duplicate-header":
            headers["x-adjustment-approval"] = approval_token
        model_approval = None
        if approval_mode not in {"missing", "malformed", "actor-token", "duplicate-header"} and not omitted:
            model_approval = {
                "principal": {name: approval_claims[name] for name in ("sub", "tenant_id", "roles")},
                "jwt_valid": approval_mode == "valid",
                **{name: approval_claims[name] for name in ("iat", "exp", "actor_id", "adjustment")},
            }
        model = {"id": label, "actor": actor if actor_mode != "missing" else None,
                 "actor_jwt_valid": actor_mode == "valid", "approval": model_approval,
                 "stamp_tenant": stamp, "tenant_header": None, "now": now,
                 "idempotency_key": slot, "adjustment": body}
        wire = {"id": label, "method": "POST", "path": "/v1/adjustments",
                "stamp_tenant": stamp, "headers": headers, "body": body}
        return model, wire

    denied = [
        case("actor-missing", actor_mode="missing"),
        case("actor-invalid-signature", actor_mode="invalid-signature"),
        case("actor-invalid-subject", actor_patch={"sub": ""}),
        case("actor-wrong-role", actor_patch={"roles": [APPROVAL_ROLE]}),
        case("actor-wrong-stamp", stamp=b),
        case("approval-missing", approval_mode="missing"),
        case("approval-legacy-actor-claim", approval_mode="missing", legacy=True, spoof=True),
        case("approval-unsigned-headers", approval_mode="missing", spoof=True),
        case("approval-malformed", approval_mode="malformed"),
        case("approval-invalid-signature", approval_mode="invalid-signature"),
        case("approval-wrong-issuer", approval_mode="invalid-registered", approval_patch={"iss": "other"}),
        case("approval-wrong-audience", approval_mode="invalid-registered", approval_patch={"aud": "other"}),
        case("approval-not-yet-valid", approval_mode="invalid-registered", approval_patch={"nbf": now + 600}),
        case("approval-expired", approval_mode="invalid-registered",
             approval_patch={"iat": now - 240, "exp": now - 120}),
        case("approval-missing-iat", omitted="iat"),
        case("approval-future-iat", approval_patch={"iat": now + 600, "exp": now + 900}),
        case("approval-overlong-lifetime", approval_patch={"exp": now + 301}),
        case("approval-same-subject", approval_patch={"sub": ACTOR}),
        case("approval-invalid-subject", approval_patch={"sub": "approver with space"}),
        case("approval-cross-tenant", approval_patch={"tenant_id": b}),
        case("approval-wrong-actor", approval_patch={"actor_id": "different-actor"}),
        case("approval-missing-role", omitted="roles"),
        case("approval-wrong-role", approval_patch={"roles": [ACTOR_ROLE]}),
        case("approval-no-payload", omitted="adjustment"),
        case("approval-actor-token-reuse", approval_mode="actor-token"),
        case("approval-duplicate-header", approval_mode="duplicate-header"),
    ]
    for field, changed in (
        ("wallet_id", "altered-wallet"), ("tx_id", "altered-tx"), ("lot_id", "altered-lot"),
        ("delta_points", 18), ("expires_epoch", now + 3601), ("reason", "altered reason"),
    ):
        denied.append(case(f"mismatch-{field.replace('_', '-')}", payload_patch={field: changed}))
    slot = "adjustment-commit-signed-audit"
    return [[row] for row in denied] + [
        [case("commit-other-tenant", tenant=b, stamp=b)],
        [
            case("commit-signed-audit", slot=slot, spoof=True),
            case("replay-same-approval", slot=slot),
            case("replay-without-approval", slot=slot, approval_mode="missing"),
            case("replay-different-approver", slot=slot, approval_patch={"sub": "another-approver"}),
            case("replay-different-actor", slot=slot, actor_patch={"sub": "another-actor"}),
        ],
    ]


def verify_persistence(pg_dsn, tenant, audits, now):
    rows = json.loads(psql(pg_dsn, SNAPSHOT_SQL, tenant=tenant)[-1])
    require(f"{tenant} committed row counts", rows["counts"], [len(audits)] * 8 + [0])
    expected = []
    for audit in sorted(audits, key=lambda row: row["tx_id"]):
        points = audit["net_points"]
        expected.append({
            **audit, "tx_kind": "ADJUSTMENT", "wallet_seq": 1, "available_balance": points,
            "event_type": "ADJUSTMENT", "event_payload": {
                "tx_id": audit["tx_id"], "wallet_id": audit["wallet_id"], "wallet_seq": 1,
                "net_points": points, "deltas": [{"lot_id": audit["lot_id"], "delta": points,
                                                   "reason": "ADMIN_ADJUST"}],
            },
        })
    for row in rows["audit"]:
        require("server-controlled adjustment epoch", now <= row.pop("tx_epoch") <= int(time.time()), True)
    require(f"{tenant} committed ledger and Outbox audit", rows["audit"], expected)


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    version, = psql(pg_dsn, "SHOW server_version_num;\n")
    require("adjustment fixture PostgreSQL major version", int(version) // 10000, 17)
    prepare_router()
    a, b = (f"adjustment-release-{uuid4().hex}-{suffix}" for suffix in ("a", "b"))
    now, key = int(time.time()), secrets.token_hex(32)
    scenarios = release_cases(a, b, key, now)
    models = [[model for model, _ in scenario] for scenario in scenarios]
    expected = json.loads(call(
        [str(Path(lean_binary).resolve()), "--release-model", "adjustment-dual-control"],
        text=json.dumps(models),
    ))
    ids = [[model["id"] for model in scenario] for scenario in models]
    verified = {label for group in ids for label in group}
    require("unique dual-control case IDs", len(verified), sum(map(len, ids)))
    require("Lean dual-control case order", [[row["id"] for row in group] for group in expected], ids)
    committed = {}
    for phase in range(max(map(len, scenarios))):
        pairs = [(scenario[phase][1], outcomes[phase])
                 for scenario, outcomes in zip(scenarios, expected, strict=True) if phase < len(scenario)]
        actual = run_router_cases(pg_dsn, key, [wire for wire, _ in pairs])
        require("router dual-control case order", [row["id"] for row in actual],
                [wire["id"] for wire, _ in pairs])
        for (wire, want), got in zip(pairs, actual, strict=True):
            label = wire["id"]
            require(f"{label} HTTP status", got["status"], want["status"])
            require(f"{label} HTTP error code", got["body"].get("error_code"), want["error_code"])
            if want["status"] == 200:
                require(f"{label} replay flag", got["body"]["idempotent_replay"], want["idempotent_replay"])
                require(f"{label} wallet balance", got["body"]["available_balance"], want["audit"]["net_points"])
                require(f"{label} no external ledger receipt", got["body"]["confidential_ledger_proof"], None)
            if (audit := want["audit"]) is not None:
                committed[audit["tenant_id"], audit["tx_id"]] = audit
        for tenant in a, b:
            verify_persistence(pg_dsn, tenant, [audit for audit in committed.values()
                                               if audit["tenant_id"] == tenant], now)
    return verified
