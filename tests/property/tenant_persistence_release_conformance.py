"""Differential tenant-isolation proof cases on migrated PostgreSQL 17 and the production repository."""

import json
from pathlib import Path
import secrets
import subprocess
import time
from uuid import uuid4

from auth_release_conformance import AUDIENCE, ISSUER, bearer, psql, run_router_cases

FIXTURES = Path(__file__).resolve().parents[2] / "db" / "tests"
PARTITIONED = {
    "loyalty.ledger_tx", "loyalty.lot_entry", "loyalty.command_result", "loyalty.outbox",
}
SCOPED_TABLES = PARTITIONED | {
    "loyalty.program", "loyalty.rule_version", "loyalty.membership_tier",
    "loyalty.campaign_rule", "loyalty.campaign_budget_shard", "loyalty.member",
    "loyalty.wallet", "loyalty.point_lot", "loyalty.idempotency_index", "loyalty.tx_lookup",
    "loyalty.return_line", "loyalty.review_case", "loyalty.policy_chunk",
    "pii_vault.member_pii", "fabric_sync.member_tier_staging",
}
SCOPED_VIEWS = {"loyalty.transaction_record", "pii_vault.v_member_pii_portal"}
GLOBAL_TABLES = {"control_plane.tenant_registry"}
TENANT_PREDICATE = "(tenant_id = loyalty.current_tenant_id())"


def _require(case, actual, expected):
    if actual != expected:
        raise ValueError(f"{case}: expected {expected!r}, got {actual!r}")


def _fixture(pg_dsn, name, **variables):
    line, = psql(pg_dsn, (FIXTURES / name).read_text(), **variables)
    return json.loads(line)


def _lean(lean_binary, *, context, rows, insert_targets=(), assignments=()):
    model = {
        "context": context, "rows": rows, "insert_targets": insert_targets,
        "assignments": [dict(old_tenant=old, new_tenant=new) for old, new in assignments],
    }
    result = subprocess.run(
        [str(lean_binary), "--release-model", "tenant-persistence"],
        input=json.dumps(model), capture_output=True, text=True, timeout=30,
    )
    if result.returncode:
        raise ValueError(f"Lean tenant-persistence model failed: {result.stderr.strip()}")
    return json.loads(result.stdout)


def _check_catalog(catalog):
    _require("tenant persistence PostgreSQL version", catalog["version"] // 10000, 17)
    _require("loyalty_app_role restricted", catalog["restricted_app"], True)
    relations = catalog["relations"]
    # A new relation in these schemas must be classified before release; the registry is global.
    _require("tenant persistence relation inventory", set(relations),
             SCOPED_TABLES | SCOPED_VIEWS | GLOBAL_TABLES)
    for name in sorted(SCOPED_TABLES):
        relation = relations[name]
        _require(f"{name} relation kind", relation["kind"], "p" if name in PARTITIONED else "r")
        _require(f"{name} non-null tenant key", relation["tenant_key"], True)
        _require(f"{name} forced RLS", (relation["rls"], relation["forced"]), (True, True))
        _require(f"{name} app ownership or deletion privileges",
                 (relation["app_owner"], relation["app_delete_or_truncate"]), (False, False))
        _require(f"{name} effective app policies", relation["policies"],
                 [["*", True, TENANT_PREDICATE, TENANT_PREDICATE]])
    for name in sorted(SCOPED_VIEWS):
        relation = relations[name]
        _require(f"{name} security-invoker tenant view",
                 (relation["kind"], relation["invoker"], relation["tenant_key"]), ("v", True, True))
    _require("app access to security-definer functions", catalog["app_definers"], [])
    _require("app access to trace reset function", catalog["app_trace_reset"], False)


def _check_partitions(catalog):
    children = catalog["children"]
    _require("guarded partition parents", set(children), PARTITIONED)
    direct_access = sorted(child for leaves in children.values() for child, has_access in leaves.items()
                           if has_access)
    _require("non-owner or runtime role access to direct partitions", direct_access, [])


def _check_partition_provisioning(pg_dsn):
    prefix = f"tenant-persistence-partition-{uuid4().hex}"
    actual = _fixture(pg_dsn, "tenant_persistence_release_partition_provision.sql",
                      tenant_prefix=prefix, tenant=f"{prefix}-a")
    _require("tenant-persistence-future-partitions", actual["provisioning"], {
        "app_role": "loyalty_app_role",
        "ledger": "loyalty.ledger_tx_2099_05",
        "lot": "loyalty.lot_entry_2099_05",
        "receipt": "loyalty.command_result_2099_05_01",
        "future_outbox": "loyalty.outbox_2099_05_01",
        "expired_outbox": "loyalty.outbox_2000_01_02",
        "attached": "loyalty.tenant_persistence_release_attached",
        "direct_child_acl": False,
        "provision_app_execute": False,
        "restrict_app_execute": False,
        "app_pii_usage": False,
        "app_relay_execute": False,
        "app_retention_execute": False,
    })
    _require("tenant-persistence-partition-relay-retention", actual["relay_retention"], {
        "role": "loyalty_outbox_role",
        "discovered": True,
        "restricted": True,
        "leased": True,
        "published": True,
        "retained_pending": True,
        "dropped_published": True,
        "future_preserved": True,
    })


def _run_policy_cases(pg_dsn, lean_binary):
    fixture = f"tenant-persistence-{uuid4().hex}"
    a, b, c = (f"{fixture}-{suffix}" for suffix in "abc")
    rows = [dict(tenant=tenant, balance=points) for tenant, points in (("", 3), (a, 11), (b, 29))]
    case_ids = set()
    for suffix, context in (("unset", None), ("empty", ""), ("tenant-a", a), ("tenant-b", b),
                            ("no-matching-rows", c)):
        case = f"tenant-persistence-{suffix}"
        expected = _lean(
            lean_binary, context=context, rows=rows, insert_targets=("", a, b, c),
            assignments=((a, b), (b, a), (a, a), (b, b), ("", a)),
        )
        actual = _fixture(
            pg_dsn, "tenant_persistence_release_rls.sql", fixture=fixture,
            tenant_a=a, tenant_b=b, tenant_c=c, set_context=int(context is not None),
            context=context or "",
        )
        _require(f"{case} effective role and raw context",
                 (actual.pop("role"), actual.pop("rls_active"), actual.pop("raw_context")),
                 ("loyalty_app_role", True, context))
        _require(f"{case} partitioned ledger parent", actual.pop("ledger_selected"), expected["selected"])
        _require(f"{case} transaction view", actual.pop("view_selected"), expected["selected"])
        _require(case, actual, expected)
        case_ids.add(case)
    return case_ids


_CLEANUP = """
BEGIN;
DELETE FROM loyalty.outbox WHERE tenant_id IN (:'tenant_a', :'tenant_b');
DELETE FROM loyalty.command_result WHERE tenant_id IN (:'tenant_a', :'tenant_b');
DELETE FROM loyalty.lot_entry WHERE tenant_id IN (:'tenant_a', :'tenant_b');
DELETE FROM loyalty.ledger_tx WHERE tenant_id IN (:'tenant_a', :'tenant_b');
DELETE FROM loyalty.tx_lookup WHERE tenant_id IN (:'tenant_a', :'tenant_b');
DELETE FROM loyalty.idempotency_index WHERE tenant_id IN (:'tenant_a', :'tenant_b');
DELETE FROM loyalty.point_lot WHERE tenant_id IN (:'tenant_a', :'tenant_b');
DELETE FROM loyalty.wallet WHERE tenant_id IN (:'tenant_a', :'tenant_b');
COMMIT;
"""


def _check_repository(pg_dsn, lean_binary):
    # Shared IDs and a single production router exercise independent tenant contexts on one pool.
    fixture = f"tenant-persistence-repository-{uuid4().hex}"
    a, b = f"{fixture}-a", f"{fixture}-b"
    now = int(time.time())
    key = secrets.token_hex(32)
    requests, expectations, rows = [], [], []
    for suffix, tenant, operation, points in (
        ("earn-a", a, "earn", 11), ("wallet-hidden-from-b", b, "wallet", None),
        ("transaction-hidden-from-b", b, "transaction", None), ("earn-b", b, "earn", 29),
        ("wallet-a", a, "wallet", None), ("transaction-b", b, "transaction", None),
        ("wallet-b", b, "wallet", None), ("transaction-a", a, "transaction", None),
    ):
        case = f"tenant-persistence-repository-{suffix}"
        model = _lean(lean_binary, context=tenant, rows=rows, insert_targets=(tenant,))
        writing = operation == "earn"
        token = bearer(key, {"iss": ISSUER, "aud": AUDIENCE, "exp": now + 3600,
                             "tenant_id": tenant, "sub": "release-fixture",
                             "roles": ["loyalty.write" if writing else "loyalty.read"]})
        headers = {"Authorization": f"Bearer {token}"}
        if writing:
            headers.update({"Content-Type": "application/json", "Idempotency-Key": fixture})
            body = {"wallet_id": fixture, "tx_id": fixture, "lot_id": fixture,
                    "points": points, "expires_epoch": now + 3600}
            path = "/v1/earns"
            _require(f"{case} model admits write", model["insert"], ["applied"])
            rows.append(dict(tenant=tenant, balance=points))
        else:
            body = None
            resource = "wallets" if operation == "wallet" else "transactions"
            path = f"/v1/{resource}/{fixture}"
            points = next((row["balance"] for row in rows if row["tenant"] in model["selected"]), None)
        requests.append({"id": case, "method": "POST" if writing else "GET", "path": path,
                         "stamp_tenant": None, "headers": headers, "body": body})
        expectations.append((case, operation, tenant, points))

    try:
        results = run_router_cases(pg_dsn, key, requests)
        for (case, operation, tenant, points), result in zip(expectations, results, strict=True):
            _require(f"{case} result ID", result["id"], case)
            _require(f"{case} status", result["status"], 404 if points is None else 200)
            body = result["body"]
            if operation == "earn":
                _require(case, (body["status"], body["available_balance"]), ("OK", points))
            elif points is None:
                _require(case, body["error_code"], "NOT_FOUND")
            elif operation == "wallet":
                wallet = body["wallet"]
                _require(case, (wallet["tenant_id"], wallet["wallet_id"], wallet["available_balance"]),
                         (tenant, fixture, points))
            else:
                _require(case, (body["tx_id"], body["wallet_id"], body["net_points"]),
                         (fixture, fixture, points))
    finally:
        psql(pg_dsn, _CLEANUP, tenant_a=a, tenant_b=b)


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    """Requires migrated, disposable PostgreSQL 17 and a fixture DSN able to seed forced-RLS tables."""
    lean_binary = Path(lean_binary).resolve()
    catalog = _fixture(pg_dsn, "tenant_persistence_release_catalog.sql")
    _check_catalog(catalog)
    _check_partitions(catalog)
    _check_partition_provisioning(pg_dsn)
    policy_cases = _run_policy_cases(pg_dsn, lean_binary)
    _check_repository(pg_dsn, lean_binary)
    return policy_cases | {
        "tenant-persistence-policy-catalog", "tenant-persistence-partition-acls",
        "tenant-persistence-future-partitions", "tenant-persistence-partition-relay-retention",
        "tenant-persistence-repository",
    }
