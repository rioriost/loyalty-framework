#!/usr/bin/env python3
"""
Infrastructure Contract & Security Validator (SA-5: infra/validate_infra.py)

Validates:
1. Bicep templates (`infra/bicep/main.bicep`, `modules/deployment-stamp.bicep`,
   `modules/shared-rls.bicep`, `parameters.stamp.json`, `parameters.rls.json`)
   against `contracts/openapi-cp-v1.yaml` (`bicep_outputs` & provisioning schema),
   including `az bicep build --stdout` ARM compilation check when available.
2. Microsoft Fabric OneLake Mirroring (`infra/fabric/onelake-mirroring.json`),
   OneLake Security RLS/CLS (`infra/fabric/onelake-rls.sql`), Copy Job definition
   (`infra/fabric/copyjob-tier-return.json`), and idempotent staging merge
   procedure (`infra/fabric/apply_fabric_staging.sql`), verifying strict exclusion
   of `pii_vault.member_pii` and inclusion of all 7 non-PII ledger tables.
3. HorizonDB Built-in AI (`infra/ai/005_ai_diskann.sql`) extensions (`azure_ai`,
   `pg_diskann`), DiskANN vector index with `tenant_id` filtering, and exact SQL
   function signatures against `contracts/sql-contract.sql`.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Dict, List, Set, Tuple

ROOT_DIR = Path(__file__).resolve().parent.parent
CONTRACTS_DIR = ROOT_DIR / "contracts"
INFRA_DIR = ROOT_DIR / "infra"


class ValidationError(Exception):
    """Raised when an infrastructure contract check fails."""


def assert_true(condition: bool, message: str) -> None:
    if not condition:
        raise ValidationError(message)


def parse_openapi_cp_required_bicep_outputs(openapi_cp_path: Path) -> List[str]:
    """Extract required properties under `bicep_outputs` from `contracts/openapi-cp-v1.yaml`."""
    text = openapi_cp_path.read_text(encoding="utf-8")
    match = re.search(
        r"bicep_outputs:\s*\n"
        r"(?:\s+type:\s*object\s*\n)?"
        r"\s+required:\s*\n"
        r"((?:\s+-\s+[A-Za-z0-9_]+\s*\n)+)",
        text,
    )
    assert_true(
        match is not None,
        f"Failed to parse bicep_outputs.required from {openapi_cp_path}",
    )
    required_block = match.group(1)
    outputs = [
        line.strip().lstrip("-").strip()
        for line in required_block.strip().splitlines()
        if line.strip().startswith("-")
    ]
    assert_true(len(outputs) > 0, "No required bicep_outputs found in openapi-cp-v1.yaml")
    return outputs


def parse_bicep_outputs_and_params(bicep_path: Path) -> Tuple[Dict[str, str], Dict[str, str]]:
    """Extract top-level `param <name> <type>` and `output <name> <type>` from a Bicep file."""
    text = bicep_path.read_text(encoding="utf-8")
    params: Dict[str, str] = {}
    outputs: Dict[str, str] = {}

    for match in re.finditer(r"^\s*param\s+([A-Za-z0-9_]+)\s+([A-Za-z0-9_]+)", text, re.MULTILINE):
        params[match.group(1)] = match.group(2)

    for match in re.finditer(r"^\s*output\s+([A-Za-z0-9_]+)\s+([A-Za-z0-9_]+)", text, re.MULTILINE):
        outputs[match.group(1)] = match.group(2)

    return params, outputs


def validate_bicep_contracts() -> None:
    openapi_cp_path = CONTRACTS_DIR / "openapi-cp-v1.yaml"
    main_bicep = INFRA_DIR / "bicep" / "main.bicep"
    stamp_bicep = INFRA_DIR / "bicep" / "modules" / "deployment-stamp.bicep"
    rls_bicep = INFRA_DIR / "bicep" / "modules" / "shared-rls.bicep"
    params_stamp = INFRA_DIR / "bicep" / "parameters.stamp.json"
    params_rls = INFRA_DIR / "bicep" / "parameters.rls.json"

    for p in (openapi_cp_path, main_bicep, stamp_bicep, rls_bicep, params_stamp, params_rls):
        assert_true(p.is_file(), f"Missing required file: {p}")

    required_outputs = parse_openapi_cp_required_bicep_outputs(openapi_cp_path)
    expected_outputs = {
        "isolationMode",
        "stampId",
        "writerFqdn",
        "readerFqdn",
        "keyVaultUri",
        "managedIdentityClientId",
        "onelakeWorkspaceId",
    }
    assert_true(
        set(required_outputs) == expected_outputs,
        f"Contract bicep_outputs mismatch: {required_outputs} != {sorted(expected_outputs)}",
    )

    main_text = main_bicep.read_text(encoding="utf-8")
    assert_true(
        re.search(
            r"@allowed\(\[\s*'DeploymentStamp'\s*'SharedRls'\s*\]\)\s*param\s+isolationMode\s+string\s*=\s*'DeploymentStamp'",
            main_text,
            re.DOTALL,
        )
        is not None,
        "main.bicep must declare @allowed(['DeploymentStamp', 'SharedRls']) param isolationMode string = 'DeploymentStamp'",
    )

    for bicep_file in (main_bicep, stamp_bicep, rls_bicep):
        _, file_outputs = parse_bicep_outputs_and_params(bicep_file)
        for req_out in required_outputs:
            assert_true(
                req_out in file_outputs,
                f"{bicep_file.name} is missing required Control Plane output: {req_out}",
            )
            assert_true(
                file_outputs[req_out] == "string",
                f"{bicep_file.name} output '{req_out}' must be type 'string', got '{file_outputs[req_out]}'",
            )

    # Verify DeploymentStamp module provisions dedicated HorizonDB (1 Writer + 1..15 Readers, 128 TB),
    # Key Vault CMK, Managed Identity, VNet + Private Endpoints, Container Apps + Jobs, Confidential Ledger
    stamp_text = stamp_bicep.read_text(encoding="utf-8")
    required_stamp_patterns = [
        (r"Microsoft\.DBforPostgreSQL/flexibleServers@", "HorizonDB cluster resource"),
        (r"@minValue\(1\)\s*@maxValue\(15\)\s*param\s+readerReplicas\s+int", "1..15 Read Replicas parameter"),
        (r"131072", "128 TB (131072 GB) Auto-Scale Storage"),
        (r"nvmeCache", "NVMe SSD cache configuration"),
        (r"Microsoft\.KeyVault/vaults@", "Dedicated Key Vault"),
        (r"Microsoft\.KeyVault/vaults/keys@", "Customer-Managed Key (CMK) for AEAD PII + crypto-shredding"),
        (r"enablePurgeProtection:\s*true", "Key Vault Purge Protection enabled"),
        (r"Microsoft\.ManagedIdentity/userAssignedIdentities@", "User-Assigned Managed Identity"),
        (r"Microsoft\.Network/virtualNetworks@", "Dedicated VNet"),
        (r"Microsoft\.Network/privateEndpoints@", "Private Endpoints"),
        (r"Microsoft\.App/containerApps@", "Container Apps (loyalty-api)"),
        (r"Microsoft\.App/jobs@", "Container Apps Jobs (loyalty-worker)"),
        (r"Microsoft\.ConfidentialLedger/ledgers@", "Azure Confidential Ledger binding"),
    ]
    for pattern, desc in required_stamp_patterns:
        assert_true(
            re.search(pattern, stamp_text, re.DOTALL) is not None,
            f"deployment-stamp.bicep missing {desc} (pattern: {pattern})",
        )

    # Verify SharedRls module provisions per-tenant Key Vault CMK key, Managed Identity, and RLS registration
    rls_text = rls_bicep.read_text(encoding="utf-8")
    required_rls_patterns = [
        (r"Microsoft\.KeyVault/vaults/keys@", "Per-tenant Key Vault CMK key"),
        (r"Microsoft\.ManagedIdentity/userAssignedIdentities@", "Tenant-scoped Managed Identity"),
        (r"FORCE_ROW_LEVEL_SECURITY|force_row_level_security", "RLS FORCE ROW LEVEL SECURITY metadata"),
        (r"app\.tenant_id", "RLS session variable app.tenant_id"),
        (r"TenantTx", "Rust TenantTx wrapper registration"),
    ]
    for pattern, desc in required_rls_patterns:
        assert_true(
            re.search(pattern, rls_text, re.DOTALL) is not None,
            f"shared-rls.bicep missing {desc} (pattern: {pattern})",
        )

    # Validate parameter JSON files
    stamp_params_json = json.loads(params_stamp.read_text(encoding="utf-8"))
    rls_params_json = json.loads(params_rls.read_text(encoding="utf-8"))
    assert_true(
        stamp_params_json["parameters"]["isolationMode"]["value"] == "DeploymentStamp",
        "parameters.stamp.json must set isolationMode = 'DeploymentStamp'",
    )
    assert_true(
        rls_params_json["parameters"]["isolationMode"]["value"] == "SharedRls",
        "parameters.rls.json must set isolationMode = 'SharedRls'",
    )

    main_params, _ = parse_bicep_outputs_and_params(main_bicep)
    for param_file_name, param_obj in (
        ("parameters.stamp.json", stamp_params_json),
        ("parameters.rls.json", rls_params_json),
    ):
        for param_key in param_obj["parameters"]:
            assert_true(
                param_key in main_params,
                f"{param_file_name} specifies parameter '{param_key}' not declared in main.bicep",
            )

    # Compile Bicep files via `az bicep build --stdout` if `az` CLI is installed
    az_bin = shutil.which("az")
    if az_bin:
        for bicep_file in (stamp_bicep, rls_bicep, main_bicep):
            proc = subprocess.run(
                [az_bin, "bicep", "build", "--file", str(bicep_file), "--stdout"],
                capture_output=True,
                text=True,
                check=False,
            )
            assert_true(
                proc.returncode == 0,
                f"az bicep build failed for {bicep_file}:\n{proc.stderr}",
            )
            compiled_arm = json.loads(proc.stdout)
            arm_outputs = set(compiled_arm.get("outputs", {}).keys())
            assert_true(
                expected_outputs.issubset(arm_outputs),
                f"Compiled ARM template for {bicep_file.name} missing outputs: {expected_outputs - arm_outputs}",
            )

    print("[PASS] 1. Bicep templates & parameter files match contracts/openapi-cp-v1.yaml")


def validate_fabric_contracts() -> None:
    mirroring_path = INFRA_DIR / "fabric" / "onelake-mirroring.json"
    onelake_rls_path = INFRA_DIR / "fabric" / "onelake-rls.sql"
    copyjob_path = INFRA_DIR / "fabric" / "copyjob-tier-return.json"
    apply_staging_path = INFRA_DIR / "fabric" / "apply_fabric_staging.sql"

    for p in (mirroring_path, onelake_rls_path, copyjob_path, apply_staging_path):
        assert_true(p.is_file(), f"Missing required Fabric file: {p}")

    mirroring = json.loads(mirroring_path.read_text(encoding="utf-8"))
    sec_policy = mirroring.get("securityPolicy", {})
    assert_true(
        sec_policy.get("allowPiiReplication") is False,
        "onelake-mirroring.json must set securityPolicy.allowPiiReplication = false",
    )
    excluded_tables = set(sec_policy.get("excludedTables", []))
    excluded_schemas = set(sec_policy.get("excludedSchemas", []))
    assert_true(
        "pii_vault.member_pii" in excluded_tables,
        "onelake-mirroring.json must explicitly exclude 'pii_vault.member_pii'",
    )
    assert_true(
        "pii_vault" in excluded_schemas,
        "onelake-mirroring.json must exclude 'pii_vault' schema",
    )

    included_tables: Set[str] = {
        entry["fullTableName"] for entry in mirroring.get("includedTables", [])
    }
    required_mirrored_tables = {
        "loyalty.program",
        "loyalty.wallet",
        "loyalty.point_lot",
        "loyalty.ledger_tx",
        "loyalty.lot_entry",
        "loyalty.return_line",
        "loyalty.review_case",
    }
    assert_true(
        required_mirrored_tables.issubset(included_tables),
        f"onelake-mirroring.json missing required non-PII tables: {required_mirrored_tables - included_tables}",
    )
    assert_true(
        "pii_vault.member_pii" not in included_tables,
        "SECURITY VIOLATION: pii_vault.member_pii must NEVER appear in includedTables!",
    )
    for entry in mirroring.get("includedTables", []):
        assert_true(
            entry["schema"] != "pii_vault" and entry.get("containsPii") is False,
            f"Table {entry.get('fullTableName')} in includedTables violates PII exclusion policy",
        )
        assert_true(
            entry["primaryKey"][0] == "tenant_id",
            f"Table {entry.get('fullTableName')} primaryKey must start with 'tenant_id'",
        )

    # Verify OneLake RLS & CLS SQL
    rls_sql = onelake_rls_path.read_text(encoding="utf-8")
    assert_true(
        "CREATE SECURITY POLICY" in rls_sql,
        "onelake-rls.sql must contain CREATE SECURITY POLICY",
    )
    for tbl in required_mirrored_tables:
        assert_true(
            f"ADD FILTER PREDICATE sec.fn_tenant_rls_predicate(tenant_id) ON {tbl}" in rls_sql,
            f"onelake-rls.sql missing RLS filter predicate for {tbl}",
        )
    assert_true(
        "DENY SELECT" in rls_sql and "GRANT SELECT" in rls_sql,
        "onelake-rls.sql must define Column-Level Security (GRANT/DENY SELECT)",
    )

    # Verify Copy Job JSON & apply_fabric_staging.sql
    copyjob = json.loads(copyjob_path.read_text(encoding="utf-8"))
    assert_true(
        copyjob.get("sink", {}).get("fullTableName") == "fabric_sync.member_tier_staging",
        "copyjob-tier-return.json sink must target fabric_sync.member_tier_staging",
    )
    assert_true(
        "fabric_sync.apply_member_tier_staging"
        in copyjob.get("postCopyScript", {}).get("invocationSql", ""),
        "copyjob-tier-return.json must invoke fabric_sync.apply_member_tier_staging",
    )

    staging_sql = apply_staging_path.read_text(encoding="utf-8")
    assert_true(
        re.search(
            r"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+fabric_sync\.apply_member_tier_staging\s*\(\s*"
            r"p_tenant_id\s+TEXT\s*,\s*p_fabric_batch_id\s+TEXT\s*\)",
            staging_sql,
            re.IGNORECASE | re.DOTALL,
        )
        is not None,
        "apply_fabric_staging.sql must define fabric_sync.apply_member_tier_staging(p_tenant_id TEXT, p_fabric_batch_id TEXT)",
    )
    assert_true(
        "UPDATE loyalty.wallet" in staging_sql and "tier_code" in staging_sql,
        "apply_fabric_staging.sql must merge computed_tier_code into loyalty.wallet.tier_code",
    )

    print("[PASS] 2. Microsoft Fabric OneLake Mirroring (pii_vault excluded), RLS/CLS, and Copy Job verified")


def parse_sql_contract_ai_signatures(sql_contract_path: Path) -> List[Tuple[str, str, str]]:
    """
    Parse the required Built-in AI function comments from `contracts/sql-contract.sql`:
      -- loyalty.ai_draft_cs_response(p_tenant_id TEXT, p_wallet_id TEXT, p_query TEXT) -> JSONB
      -- loyalty.ai_text_to_campaign_dsl(p_tenant_id TEXT, p_natural_text TEXT) -> JSONB
      -- loyalty.ai_summarize_review_case(p_tenant_id TEXT, p_case_id TEXT) -> TEXT
    """
    text = sql_contract_path.read_text(encoding="utf-8")
    pattern = re.compile(
        r"--\s*(loyalty\.ai_[a-z0-9_]+)\(([^)]+)\)\s*->\s*([A-Z0-9_]+)"
    )
    matches = pattern.findall(text)
    assert_true(
        len(matches) == 3,
        f"Expected 3 AI function signatures in contracts/sql-contract.sql, found {len(matches)}",
    )
    return matches


def normalize_sql_args(args_str: str) -> str:
    tokens = [ re.sub(r"\s+", " ", part.strip().upper()) for part in args_str.split(",") ]
    return ", ".join(tokens)


def validate_ai_diskann_sql() -> None:
    sql_contract_path = CONTRACTS_DIR / "sql-contract.sql"
    ai_sql_path = INFRA_DIR / "ai" / "005_ai_diskann.sql"

    assert_true(ai_sql_path.is_file(), f"Missing required AI SQL file: {ai_sql_path}")
    ai_sql = ai_sql_path.read_text(encoding="utf-8")

    # 1. Verify extensions azure_ai and pg_diskann
    assert_true(
        re.search(r"CREATE\s+EXTENSION\s+IF\s+NOT\s+EXISTS\s+azure_ai\b", ai_sql, re.IGNORECASE)
        is not None,
        "005_ai_diskann.sql must enable extension 'azure_ai'",
    )
    assert_true(
        re.search(r"CREATE\s+EXTENSION\s+IF\s+NOT\s+EXISTS\s+pg_diskann\b", ai_sql, re.IGNORECASE)
        is not None,
        "005_ai_diskann.sql must enable extension 'pg_diskann'",
    )

    # 2. Verify DiskANN index on loyalty.policy_chunk + tenant_id filter index
    assert_true(
        re.search(
            r"ON\s+loyalty\.policy_chunk\s+USING\s+diskann\s*\(\s*embedding_vec\s+vector_cosine_ops\s*\)\s*"
            r"WITH\s*\(\s*max_neighbors\s*=\s*32\s*,\s*l_value_ib\s*=\s*64\s*\)",
            ai_sql,
            re.IGNORECASE | re.DOTALL,
        )
        is not None,
        "005_ai_diskann.sql must create DiskANN index on loyalty.policy_chunk "
        "USING diskann (embedding_vec vector_cosine_ops) WITH (max_neighbors = 32, l_value_ib = 64)",
    )
    assert_true(
        re.search(
            r"CREATE\s+INDEX\s+IF\s+NOT\s+EXISTS\s+\w+\s+ON\s+loyalty\.policy_chunk\s*\(\s*tenant_id\s*\)",
            ai_sql,
            re.IGNORECASE | re.DOTALL,
        )
        is not None,
        "005_ai_diskann.sql must create tenant_id filter index on loyalty.policy_chunk (tenant_id)",
    )

    # 3. Verify all 3 AI functions match contracts/sql-contract.sql signatures
    contract_sigs = parse_sql_contract_ai_signatures(sql_contract_path)
    for fn_name, expected_args, expected_ret in contract_sigs:
        fn_regex = re.compile(
            rf"CREATE\s+OR\s+REPLACE\s+FUNCTION\s+{re.escape(fn_name)}\s*\(([^)]+)\)\s*RETURNS\s+([A-Za-z0-9_]+)",
            re.IGNORECASE | re.DOTALL,
        )
        match = fn_regex.search(ai_sql)
        assert_true(
            match is not None,
            f"005_ai_diskann.sql missing function definition for {fn_name}",
        )
        actual_args, actual_ret = match.group(1), match.group(2).upper()
        assert_true(
            normalize_sql_args(actual_args) == normalize_sql_args(expected_args),
            f"Signature argument mismatch for {fn_name}: expected ({expected_args}), got ({actual_args})",
        )
        assert_true(
            actual_ret == expected_ret.upper(),
            f"Return type mismatch for {fn_name}: expected {expected_ret}, got {actual_ret}",
        )

    # Verify azure_ai.generate and 128-shard plan presence
    assert_true(
        "azure_ai.generate" in ai_sql,
        "005_ai_diskann.sql must invoke azure_ai.generate",
    )
    assert_true(
        "128" in ai_sql and "campaign_budget_shard" in ai_sql,
        "005_ai_diskann.sql must include 128-shard campaign_budget_shard allocation plan",
    )

    print("[PASS] 3. 005_ai_diskann.sql extensions, DiskANN index, and 3 AI function signatures match contracts/sql-contract.sql")


def main() -> int:
    try:
        validate_bicep_contracts()
        validate_fabric_contracts()
        validate_ai_diskann_sql()
        print("\nALL INFRASTRUCTURE, FABRIC, AND AI CONTRACT VALIDATIONS PASSED.")
        return 0
    except ValidationError as exc:
        print(f"\n[FAIL] Infrastructure contract validation error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
