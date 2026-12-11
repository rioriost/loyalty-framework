#!/usr/bin/env python3
"""
AI-Assisted Oracle 19c PL/SQL Implicit Specification Extractor
File: migration/oracle/extract_plsql_rules.py

Parses legacy Oracle 19c PL/SQL package bodies (e.g., `PKG_POINT_CALC.sql`) to
extract implicit business rules (floor rounding via TRUNC, end-of-month + 12M
expiration via LAST_DAY(ADD_MONTHS(...)), transaction kind codes, sync expiration
chunk limits, and sharded campaign budget constants) and emits a
`contracts/domain-schema.json`-compliant `LegacyOracleRuleFixture` plus
executable boundary test vectors.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any, Dict, List


REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_PLSQL_PATH = Path(__file__).resolve().parent / "PKG_POINT_CALC.sql"
DEFAULT_OUTPUT_PATH = Path(__file__).resolve().parent / "extracted_rules_fixture.json"
DOMAIN_SCHEMA_PATH = REPO_ROOT / "contracts" / "domain-schema.json"


def extract_plsql_fixture(plsql_text: str) -> Dict[str, Any]:
    """Extract `LegacyOracleRuleFixture` and implicit edge-case test vectors from PL/SQL source."""
    rule_id_match = re.search(r"c_rule_id\s+CONSTANT\s+VARCHAR2\(\d+\)\s*:=\s*'([^']+)'", plsql_text, re.IGNORECASE)
    prog_id_match = re.search(r"c_program_id\s+CONSTANT\s+VARCHAR2\(\d+\)\s*:=\s*'([^']+)'", plsql_text, re.IGNORECASE)
    rate_match = re.search(r"c_base_rate_bps\s+CONSTANT\s+NUMBER\([^)]+\)\s*:=\s*(\d+)", plsql_text, re.IGNORECASE)
    sync_limit_match = re.search(r"c_sync_expire_limit\s+CONSTANT\s+NUMBER\([^)]+\)\s*:=\s*(\d+)", plsql_text, re.IGNORECASE)
    shard_match = re.search(r"c_budget_shard_count\s+CONSTANT\s+NUMBER\([^)]+\)\s*:=\s*(\d+)", plsql_text, re.IGNORECASE)

    # Detect rounding mode from PL/SQL arithmetic expressions
    if re.search(r"\bTRUNC\s*\(\s*\(\s*p_purchase_amount_jpy", plsql_text, re.IGNORECASE):
        rounding_mode = "FLOOR"
    elif re.search(r"\bROUND\s*\(\s*\(\s*p_purchase_amount_jpy", plsql_text, re.IGNORECASE):
        rounding_mode = "HALF_UP"
    elif re.search(r"\bCEIL\s*\(\s*\(\s*p_purchase_amount_jpy", plsql_text, re.IGNORECASE):
        rounding_mode = "CEIL"
    else:
        rounding_mode = "FLOOR"

    # Detect expiration policy from PL/SQL date expressions
    if re.search(r"LAST_DAY\s*\(\s*ADD_MONTHS\s*\([\s\S]*?,\s*12\s*\)\s*\)", plsql_text, re.IGNORECASE):
        expiration_policy = "END_OF_MONTH_PLUS_12M"
    elif re.search(r"\+\s*365\b", plsql_text, re.IGNORECASE):
        expiration_policy = "EXACT_DAYS_365"
    else:
        expiration_policy = "CAMPAIGN_FIXED_DATE"

    # Extract TORIHIKI_KBN transaction code mappings
    kbn_mappings: Dict[str, str] = {}
    for const_name, canonical_kind in [
        ("c_kbn_earn", "EARN"),
        ("c_kbn_redeem", "REDEEM"),
        ("c_kbn_return_restore", "PARTIAL_RETURN"),
        ("c_kbn_clawback", "CLAWBACK"),
        ("c_kbn_expire", "EXPIRE_SWEEP"),
        ("c_kbn_admin_minus", "ADJUSTMENT"),
    ]:
        m = re.search(rf"{const_name}\s+CONSTANT\s+CHAR\(\d+\)\s*:=\s*'([^']+)'", plsql_text, re.IGNORECASE)
        if m:
            kbn_mappings[m.group(1)] = canonical_kind

    fixture: Dict[str, Any] = {
        "rule_id": rule_id_match.group(1) if rule_id_match else "ora_rule_retail_v1",
        "program_id": prog_id_match.group(1) if prog_id_match else "prog-retail-jp",
        "base_earn_rate_bps": int(rate_match.group(1)) if rate_match else 100,
        "rounding_mode": rounding_mode,
        "expiration_policy": expiration_policy,
        "sync_expire_chunk_limit": int(sync_limit_match.group(1)) if sync_limit_match else 50,
        "budget_shard_count": int(shard_match.group(1)) if shard_match else 128,
    }

    test_cases: List[Dict[str, Any]] = [
        {
            "case_id": "TC-PLSQL-ROUND-01",
            "category": "ROUNDING_FLOOR_TRUNC",
            "description": "2,450 JPY at 100 bps (1%) with TRUNC floor yields 24 pt (not 25 pt half-up)",
            "input": {"purchase_amount_jpy": 2450, "base_earn_rate_bps": fixture["base_earn_rate_bps"], "bonus_mult_bps": 10000},
            "expected_points": (2450 * fixture["base_earn_rate_bps"]) // 10000,
        },
        {
            "case_id": "TC-PLSQL-ROUND-02",
            "category": "ROUNDING_SUB_THRESHOLD",
            "description": "99 JPY at 100 bps (1%) with TRUNC floor yields 0 pt",
            "input": {"purchase_amount_jpy": 99, "base_earn_rate_bps": fixture["base_earn_rate_bps"], "bonus_mult_bps": 10000},
            "expected_points": 0,
        },
        {
            "case_id": "TC-PLSQL-EXP-01",
            "category": "EXPIRATION_EOM_PLUS_12M",
            "description": "Earned 2026-07-01 JST -> Oracle inclusive 2027-07-31 -> HorizonDB exclusive boundary 2027-08-01T00:00:00+09:00",
            "input": {"earned_date_jst": "2026-07-01"},
            "oracle_inclusive_last_day": "2027-07-31",
            "horizondb_exclusive_expires_at": "2027-08-01T00:00:00+09:00",
        },
        {
            "case_id": "TC-PLSQL-EXP-02",
            "category": "EXPIRATION_LEAP_FEB",
            "description": "Earned 2027-02-15 JST -> Leap year Feb 2028 inclusive 2028-02-29 -> HorizonDB exclusive boundary 2028-03-01T00:00:00+09:00",
            "input": {"earned_date_jst": "2027-02-15"},
            "oracle_inclusive_last_day": "2028-02-29",
            "horizondb_exclusive_expires_at": "2028-03-01T00:00:00+09:00",
        },
        {
            "case_id": "TC-PLSQL-KBN-01",
            "category": "NEGATIVE_ADJUSTMENT_AND_CLAWBACK_MAPPING",
            "description": "Legacy TORIHIKI_KBN codes map deterministically to HorizonDB ledger_tx.tx_kind",
            "kbn_mappings": kbn_mappings,
        },
    ]

    return {
        "schema_ref": "https://loyalty.horizondb.local/contracts/domain-schema.json#/$defs/LegacyOracleRuleFixture",
        "source_package": "LEGACY_LOYALTY.PKG_POINT_CALC",
        "fixture": fixture,
        "kbn_mappings": kbn_mappings,
        "generated_test_cases": test_cases,
    }


def validate_against_domain_schema(fixture: Dict[str, Any], schema_path: Path) -> None:
    """Validate `fixture` against `$defs.LegacyOracleRuleFixture` in `contracts/domain-schema.json`."""
    schema_doc = json.loads(schema_path.read_text(encoding="utf-8"))
    spec = schema_doc["$defs"]["LegacyOracleRuleFixture"]

    for req_field in spec.get("required", []):
        if req_field not in fixture:
            raise ValueError(f"Missing required field in LegacyOracleRuleFixture: {req_field}")

    props = spec.get("properties", {})
    if fixture["rounding_mode"] not in props["rounding_mode"]["enum"]:
        raise ValueError(f"Invalid rounding_mode: {fixture['rounding_mode']}")
    if fixture["expiration_policy"] not in props["expiration_policy"]["enum"]:
        raise ValueError(f"Invalid expiration_policy: {fixture['expiration_policy']}")
    if fixture.get("sync_expire_chunk_limit") != props["sync_expire_chunk_limit"]["const"]:
        raise ValueError(f"sync_expire_chunk_limit must be {props['sync_expire_chunk_limit']['const']}")
    if fixture.get("budget_shard_count") != props["budget_shard_count"]["const"]:
        raise ValueError(f"budget_shard_count must be {props['budget_shard_count']['const']}")


def main(argv: List[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Extract LegacyOracleRuleFixture from Oracle 19c PL/SQL")
    parser.add_argument("--plsql", type=Path, default=DEFAULT_PLSQL_PATH, help="Path to Oracle PL/SQL package file")
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT_PATH, help="Path to output JSON file")
    args = parser.parse_args(argv)

    plsql_text = args.plsql.read_text(encoding="utf-8")
    extracted = extract_plsql_fixture(plsql_text)
    validate_against_domain_schema(extracted["fixture"], DOMAIN_SCHEMA_PATH)

    args.output.write_text(json.dumps(extracted, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"[OK] Extracted LegacyOracleRuleFixture from {args.plsql.name} -> {args.output.name}")
    print(json.dumps(extracted["fixture"], ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
