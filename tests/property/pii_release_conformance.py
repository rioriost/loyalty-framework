"""Check vault privileges and real masked SQL projections against Lean."""

import json
from pathlib import Path
import shutil
import subprocess
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "db" / "tests" / "pii_release_projection.sql"


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    psql = shutil.which("psql")
    if not psql or not pg_dsn:
        raise ValueError("PII conformance requires psql and a migrated disposable PostgreSQL 17 database")
    passed = set()
    for case, role, db_role in (
        ("pii-ledger", "ledger", "loyalty_app_role"),
        ("pii-relay", "relay", "loyalty_outbox_role"),
        ("pii-support", "support", "loyalty_cs_operator"),
        ("pii-support-changed-private-fields", "support", "loyalty_cs_operator"),
        ("pii-privileged-auditor", "auditor", "loyalty_priv_audit"),
    ):
        private = [f"email-index-{case}", f"phone-index-{case}", uuid4().hex, uuid4().hex, uuid4().hex]
        masked = {
            "masked_display_name": "S*** C***",
            "masked_email": "s***@example.invalid",
            "masked_phone": "000-****-0000",
        }
        model = subprocess.run(
            [str(lean_binary), "--release-model", "pii-projection"],
            input=json.dumps({"role": role, "record": {"masked": masked, "private_fields": private}}),
            capture_output=True, text=True, timeout=30,
        )
        if model.returncode:
            raise ValueError(f"{case}: Lean projection failed: {model.stderr.strip()}")
        variables = {
            "tenant": f"pii-release-{uuid4().hex}", "role": db_role,
            **dict(zip(("email_idx", "phone_idx", "name_cipher", "email_cipher", "phone_cipher"), private, strict=True)),
            "masked_name": masked["masked_display_name"], "masked_email": masked["masked_email"],
            "masked_phone": masked["masked_phone"],
        }
        postgres = subprocess.run(
            [psql, "-XqAtw", "-v", "ON_ERROR_STOP=1", "--dbname", pg_dsn, "-f", str(FIXTURE),
             *(arg for key, value in variables.items() for arg in ("-v", f"{key}={value}"))],
            capture_output=True, text=True, timeout=30,
        )
        if postgres.returncode:
            raise ValueError(f"{case}: PostgreSQL projection failed: {postgres.stderr.strip()}")
        access, projection = map(json.loads, postgres.stdout.splitlines())
        if access.pop("server_version_num") // 10000 != 17 or access.pop("role") != db_role:
            raise ValueError(f"{case}: expected PostgreSQL 17 and effective role {db_role}")
        actual, expected = {**access, "projection": projection}, json.loads(model.stdout)
        if actual != expected:
            raise ValueError(f"{case}: expected {expected!r}, got {actual!r}")
        passed.add(case)
    return passed
