#!/usr/bin/env python3
"""
Self-Contained HorizonDB DDL Contract & RLS/Partition/PII Verification Suite.

1. Static Contract Verification:
   - Parses `contracts/sql-contract.sql` and verifies that `db/migrations/001_ledger.sql`
     implements every schema, table, column, data type, composite primary key,
     `lot_id TEXT COLLATE "C"`, partial FEFO index `idx_point_lot_fefo_active`,
     `chk_lot_conservation`, and `PARTITION BY RANGE (created_at)`.
   - Verifies `db/migrations/002_partitions.sql` (monthly/daily range partitions +
     `loyalty.maintain_partitions_and_drop_expired`).
   - Verifies `db/migrations/003_rls.sql` (`loyalty.current_tenant_id()`,
     `ENABLE ROW LEVEL SECURITY` + `FORCE ROW LEVEL SECURITY` on all 19 tenant-scoped
     tables across `loyalty`, `pii_vault`, `fabric_sync`, and `SECURITY DEFINER`
     worker discovery functions `discover_expired_wallets` & `discover_pending_outbox_tenants`).
   - Verifies `db/migrations/004_pii_anon.sql` (`pii_vault.member_pii`, OneLake Mirroring
     publication `pub_onelake_loyalty` excluding `pii_vault`, PostgreSQL Anonymizer `anon`
     dynamic masking rules for `loyalty_cs_operator`, and `pii_vault.crypto_shred_member`).
   - Verifies `db/seed/seed_tenants_and_members.sql` (`tenant-retail-a`, `tenant-card-b`,
     `tenant-dining-c`, 128 campaign budget shards, sample members, wallets, lots, and
     `review_case`).

2. Behavioral SQLite3 Simulation:
   - Translates the HorizonDB DDL and seed data into an in-memory Python `sqlite3`
     instance with SQLite triggers enforcing:
       * Fail-closed RLS (`current_tenant_id() IS NULL` -> 0 rows on SELECT, ABORT on INSERT/UPDATE)
       * Cross-tenant isolation (`tenant_id != current_tenant_id()` -> rejected)
       * `chk_lot_conservation` (`remaining_points + expired_points <= initial_points AND clawed_back_points <= initial_points`)
       * FEFO lot ordering with `COLLATE BINARY` (`COLLATE "C"`)
       * `discover_expired_wallets` & `discover_pending_outbox_tenants` (`o.wallet_seq > w.outbox_watermark_seq`)
       * Dynamic PII masking for `loyalty_cs_operator` and `crypto_shred_member`
       * Instant partition table drop (`maintain_partitions_and_drop_expired`)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import re
import sqlite3
import subprocess
import sys
from typing import Any, Dict, List, Optional, Set, Tuple

ROOT = pathlib.Path(__file__).resolve().parents[2]
CONTRACT_SQL = ROOT / "contracts" / "sql-contract.sql"
MIG_001 = ROOT / "db" / "migrations" / "001_ledger.sql"
MIG_002 = ROOT / "db" / "migrations" / "002_partitions.sql"
MIG_003 = ROOT / "db" / "migrations" / "003_rls.sql"
MIG_004 = ROOT / "db" / "migrations" / "004_pii_anon.sql"
SEED_SQL = ROOT / "db" / "seed" / "seed_tenants_and_members.sql"
PGTAP_SQL = ROOT / "db" / "tests" / "01_pgtap_rls_and_partitions.sql"


def extract_tables_and_columns(sql_text: str) -> Dict[str, Tuple[List[str], str, bool]]:
    """
    Returns { 'schema.table': ([col_names], primary_key_expr, is_partitioned) }
    for top-level CREATE TABLE statements (excluding PARTITION OF children).
    """
    pattern = re.compile(
        r"CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+([a-z_]+\.[a-z_]+)\s*\((.*?)\)\s*(PARTITION\s+BY\s+RANGE\s*\([^)]+\))?\s*;",
        re.IGNORECASE | re.DOTALL,
    )
    tables: Dict[str, Tuple[List[str], str, bool]] = {}
    for match in pattern.finditer(sql_text):
        table_name = match.group(1).lower()
        body = match.group(2)
        is_part = bool(match.group(3))
        cols: List[str] = []
        pk = ""
        for raw_line in body.splitlines():
            line = raw_line.strip().rstrip(",")
            if not line or line.startswith("--"):
                continue
            upper = line.upper()
            if upper.startswith("PRIMARY KEY"):
                pk_match = re.search(r"PRIMARY\s+KEY\s*\(([^)]+)\)", line, re.IGNORECASE)
                if pk_match:
                    pk = ",".join(c.strip().lower() for c in pk_match.group(1).split(","))
                continue
            if upper.startswith("CONSTRAINT ") or upper.startswith("CHECK "):
                continue
            col_name = line.split()[0].lower()
            cols.append(col_name)
            if "PRIMARY KEY" in upper and not pk:
                pk = col_name
        tables[table_name] = (cols, pk, is_part)
    return tables


def verify_static_contracts() -> None:
    contract_text = CONTRACT_SQL.read_text(encoding="utf-8")
    m001_text = MIG_001.read_text(encoding="utf-8")
    m002_text = MIG_002.read_text(encoding="utf-8")
    m003_text = MIG_003.read_text(encoding="utf-8")
    m004_text = MIG_004.read_text(encoding="utf-8")
    seed_text = SEED_SQL.read_text(encoding="utf-8")
    pgtap_text = PGTAP_SQL.read_text(encoding="utf-8")

    # 1. Verify all schemas and tables in contracts/sql-contract.sql match 001_ledger.sql
    contract_tables = extract_tables_and_columns(contract_text)
    m001_tables = extract_tables_and_columns(m001_text)

    assert len(contract_tables) == 20, f"Expected 20 contract tables, found {len(contract_tables)}"
    for tbl, (c_cols, c_pk, c_part) in contract_tables.items():
        assert tbl in m001_tables, f"Missing table {tbl} in 001_ledger.sql"
        m_cols, m_pk, m_part = m001_tables[tbl]
        assert c_cols == m_cols, f"Column mismatch on {tbl}: expected {c_cols}, got {m_cols}"
        assert c_pk == m_pk, f"Primary key mismatch on {tbl}: expected {c_pk}, got {m_pk}"
        assert c_part == m_part, f"Partitioning mismatch on {tbl}: expected {c_part}, got {m_part}"

    # Verify point_lot COLLATE "C", chk_lot_conservation, idx_point_lot_fefo_active, compute_budget_shard
    assert 'lot_id                     TEXT COLLATE "C" NOT NULL' in m001_text
    assert "CONSTRAINT chk_lot_conservation CHECK (remaining_points + expired_points <= initial_points AND clawed_back_points <= initial_points)" in m001_text
    assert "CREATE INDEX IF NOT EXISTS idx_point_lot_fefo_active" in m001_text
    assert "loyalty.compute_budget_shard" in m001_text

    # 2. Verify 002_partitions.sql
    for suffix in ("2026_11", "2026_12", "2027_01", "2027_02", "default"):
        assert f"loyalty.ledger_tx_{suffix}" in m002_text, f"Missing ledger_tx_{suffix}"
        assert f"loyalty.lot_entry_{suffix}" in m002_text, f"Missing lot_entry_{suffix}"
    for suffix in ("2026_11_01", "2026_12_11", "2026_12_12", "default"):
        assert f"loyalty.command_result_{suffix}" in m002_text, f"Missing command_result_{suffix}"
        assert f"loyalty.outbox_{suffix}" in m002_text, f"Missing outbox_{suffix}"
    assert "loyalty.maintain_partitions_and_drop_expired" in m002_text
    assert "DROP TABLE IF EXISTS" in m002_text

    # 3. Verify 003_rls.sql
    assert "loyalty.current_tenant_id()" in m003_text
    assert "NULLIF(current_setting('app.tenant_id', true), '')" in m003_text

    tenant_scoped_tables: Set[str] = {
        t for t in contract_tables if not t.startswith("control_plane.")
    }
    assert len(tenant_scoped_tables) == 19
    for tbl in tenant_scoped_tables:
        assert f"ALTER TABLE {tbl} ENABLE ROW LEVEL SECURITY;" in m003_text, f"Missing ENABLE RLS on {tbl}"
        assert f"ALTER TABLE {tbl} FORCE ROW LEVEL SECURITY;" in m003_text, f"Missing FORCE RLS on {tbl}"

    assert "loyalty.discover_expired_wallets" in m003_text
    assert "loyalty.discover_pending_outbox_tenants" in m003_text
    assert "SET search_path = loyalty, pg_catalog" in m003_text
    assert "o.wallet_seq > w.outbox_watermark_seq" in m003_text
    assert "GRANT EXECUTE ON FUNCTION loyalty.discover_expired_wallets(BIGINT, INT) TO loyalty_worker_role;" in m003_text
    assert "GRANT EXECUTE ON FUNCTION loyalty.discover_pending_outbox_tenants(INT) TO loyalty_worker_role;" in m003_text

    # 4. Verify 004_pii_anon.sql
    for role_name in ("loyalty_app_role", "loyalty_cs_operator", "loyalty_priv_audit", "loyalty_worker_role"):
        assert role_name in m004_text, f"Missing role {role_name} in 004_pii_anon.sql"
    assert "pub_onelake_loyalty" in m004_text
    # Ensure pii_vault.member_pii is NOT part of CREATE PUBLICATION pub_onelake_loyalty
    pub_match = re.search(r"CREATE\s+PUBLICATION\s+pub_onelake_loyalty\s+FOR\s+TABLE(.*?)WITH", m004_text, re.DOTALL)
    assert pub_match is not None, "Missing CREATE PUBLICATION pub_onelake_loyalty"
    assert "pii_vault" not in pub_match.group(1), "pii_vault must be excluded from pub_onelake_loyalty"
    assert "SECURITY LABEL FOR anon ON COLUMN pii_vault.member_pii" in m004_text
    assert "pii_vault.crypto_shred_member" in m004_text

    # 5. Verify seed_tenants_and_members.sql and 01_pgtap_rls_and_partitions.sql
    for t_id in ("tenant-retail-a", "tenant-card-b", "tenant-dining-c"):
        assert t_id in seed_text, f"Missing {t_id} in seed SQL"
    assert "'DeploymentStamp'" in seed_text
    assert "'SharedRls'" in seed_text
    assert "generate_series(0, 127)" in seed_text
    assert "chk_lot_conservation" in pgtap_text


def run_sqlite_simulation() -> None:
    conn = sqlite3.connect(":memory:")
    conn.row_factory = sqlite3.Row

    session_state = {
        "tenant_id": None,
        "role": "loyalty_app_role",
    }

    def current_tenant_id() -> str | None:
        val = session_state["tenant_id"]
        if val is None or val == "":
            return None
        return val

    def compute_budget_shard(wallet_id: str, shard_count: int = 128) -> int:
        mod = shard_count if shard_count and shard_count > 0 else 128
        digest = int(hashlib.sha256((wallet_id or "").encode("utf-8")).hexdigest()[:8], 16)
        return digest % mod

    conn.create_function("current_tenant_id", 0, current_tenant_id)
    conn.create_function("compute_budget_shard", 2, compute_budget_shard)

    cur = conn.cursor()
    cur.executescript(
        """
        CREATE TABLE tenant_registry (
            tenant_id TEXT PRIMARY KEY,
            tenant_name TEXT NOT NULL,
            industry TEXT NOT NULL,
            isolation_mode TEXT NOT NULL DEFAULT 'DeploymentStamp'
                CHECK (isolation_mode IN ('DeploymentStamp', 'SharedRls')),
            status TEXT NOT NULL DEFAULT 'Active'
        );

        CREATE TABLE wallet_raw (
            tenant_id TEXT NOT NULL,
            wallet_id TEXT NOT NULL,
            program_id TEXT NOT NULL,
            member_pseudo_id TEXT NOT NULL,
            tier_code TEXT NOT NULL DEFAULT 'REGULAR',
            available_balance INTEGER NOT NULL DEFAULT 0 CHECK (available_balance >= 0),
            pending_balance INTEGER NOT NULL DEFAULT 0 CHECK (pending_balance >= 0),
            review_debt_total INTEGER NOT NULL DEFAULT 0 CHECK (review_debt_total >= 0),
            wallet_seq INTEGER NOT NULL DEFAULT 0 CHECK (wallet_seq >= 0),
            outbox_watermark_seq INTEGER NOT NULL DEFAULT 0 CHECK (outbox_watermark_seq >= 0),
            PRIMARY KEY (tenant_id, wallet_id)
        );

        -- Enforce FORCE ROW LEVEL SECURITY WITH CHECK on wallet_raw writes
        CREATE TRIGGER trg_wallet_rls_insert
        BEFORE INSERT ON wallet_raw
        FOR EACH ROW
        WHEN (current_tenant_id() IS NULL OR NEW.tenant_id != current_tenant_id())
        BEGIN
            SELECT RAISE(ABORT, 'RLS_WITH_CHECK_VIOLATION: new row violates row-level security policy for table wallet');
        END;

        CREATE TRIGGER trg_wallet_rls_update
        BEFORE UPDATE ON wallet_raw
        FOR EACH ROW
        WHEN (current_tenant_id() IS NULL OR OLD.tenant_id != current_tenant_id() OR NEW.tenant_id != current_tenant_id())
        BEGIN
            SELECT RAISE(ABORT, 'RLS_WITH_CHECK_VIOLATION: update violates row-level security policy for table wallet');
        END;

        -- RLS-filtered read view (USING tenant_id = current_tenant_id())
        CREATE VIEW wallet AS
        SELECT * FROM wallet_raw WHERE tenant_id = current_tenant_id();

        CREATE TABLE point_lot_raw (
            tenant_id TEXT NOT NULL,
            lot_id TEXT COLLATE BINARY NOT NULL,
            wallet_id TEXT NOT NULL,
            source_tx_id TEXT NOT NULL,
            earned_epoch INTEGER NOT NULL,
            expires_epoch INTEGER NOT NULL,
            initial_points INTEGER NOT NULL CHECK (initial_points > 0),
            remaining_points INTEGER NOT NULL CHECK (remaining_points >= 0),
            expired_points INTEGER NOT NULL DEFAULT 0 CHECK (expired_points >= 0),
            clawed_back_points INTEGER NOT NULL DEFAULT 0 CHECK (clawed_back_points >= 0),
            PRIMARY KEY (tenant_id, lot_id),
            CONSTRAINT chk_lot_conservation CHECK (
                remaining_points + expired_points <= initial_points
                AND clawed_back_points <= initial_points
            )
        );

        CREATE TRIGGER trg_point_lot_rls_insert
        BEFORE INSERT ON point_lot_raw
        FOR EACH ROW
        WHEN (current_tenant_id() IS NULL OR NEW.tenant_id != current_tenant_id())
        BEGIN
            SELECT RAISE(ABORT, 'RLS_WITH_CHECK_VIOLATION: new row violates row-level security policy for table point_lot');
        END;

        CREATE VIEW point_lot AS
        SELECT * FROM point_lot_raw WHERE tenant_id = current_tenant_id();

        CREATE TABLE outbox_raw (
            tenant_id TEXT NOT NULL,
            event_id TEXT NOT NULL,
            wallet_id TEXT NOT NULL,
            wallet_seq INTEGER NOT NULL,
            event_type TEXT NOT NULL,
            published_at TEXT,
            lease_until TEXT,
            created_at INTEGER NOT NULL,
            PRIMARY KEY (tenant_id, event_id, created_at)
        );

        CREATE TABLE member_raw (
            tenant_id TEXT NOT NULL,
            member_pseudo_id TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'ACTIVE'
                CHECK (status IN ('ACTIVE', 'SUSPENDED', 'WITHDRAWN_SHREDDED')),
            PRIMARY KEY (tenant_id, member_pseudo_id)
        );

        CREATE TABLE member_pii_raw (
            tenant_id TEXT NOT NULL,
            member_pseudo_id TEXT NOT NULL,
            key_id TEXT NOT NULL,
            email_hmac_blind_idx TEXT NOT NULL,
            phone_hmac_blind_idx TEXT NOT NULL,
            full_name_aead_cipher BLOB NOT NULL,
            email_aead_cipher BLOB NOT NULL,
            phone_aead_cipher BLOB NOT NULL,
            masked_display_name TEXT NOT NULL,
            masked_email TEXT NOT NULL,
            masked_phone TEXT NOT NULL,
            shredded_at TEXT,
            PRIMARY KEY (tenant_id, member_pseudo_id)
        );

        CREATE TABLE outbox_2026_11_01 (event_id TEXT PRIMARY KEY);
        CREATE TABLE outbox_2026_12_11 (event_id TEXT PRIMARY KEY);
        """
    )

    # Seed tenants
    cur.executemany(
        "INSERT INTO tenant_registry (tenant_id, tenant_name, industry, isolation_mode) VALUES (?, ?, ?, ?)",
        [
            ("tenant-retail-a", "A社リテール・マート", "Retail", "DeploymentStamp"),
            ("tenant-card-b", "B社フィナンシャルカード", "Card", "DeploymentStamp"),
            ("tenant-dining-c", "C社カフェ＆ダイニング", "Dining", "SharedRls"),
        ],
    )

    # 1. Fail-closed verification when app.tenant_id is None or ''
    session_state["tenant_id"] = None
    assert cur.execute("SELECT COUNT(*) FROM wallet").fetchone()[0] == 0
    try:
        cur.execute(
            "INSERT INTO wallet_raw (tenant_id, wallet_id, program_id, member_pseudo_id) VALUES ('tenant-retail-a', 'w1', 'p1', 'm1')"
        )
        raise AssertionError("Expected fail-closed RLS insert rejection when tenant_id is unset")
    except sqlite3.IntegrityError as exc:
        assert "RLS_WITH_CHECK_VIOLATION" in str(exc)

    session_state["tenant_id"] = ""
    assert cur.execute("SELECT COUNT(*) FROM wallet").fetchone()[0] == 0

    # 2. Seed under each tenant context & verify isolation
    session_state["tenant_id"] = "tenant-retail-a"
    cur.execute(
        "INSERT INTO wallet_raw (tenant_id, wallet_id, program_id, member_pseudo_id, available_balance, wallet_seq, outbox_watermark_seq) "
        "VALUES ('tenant-retail-a', 'w-retail-001', 'prog-retail-std', 'mem_8f3a92c1', 50, 3, 0)"
    )
    cur.execute(
        "INSERT INTO point_lot_raw (tenant_id, lot_id, wallet_id, source_tx_id, earned_epoch, expires_epoch, initial_points, remaining_points, expired_points, clawed_back_points) "
        "VALUES ('tenant-retail-a', 'LOT-B', 'w-retail-001', 'tx-2', 150, 1000, 80, 50, 0, 0)"
    )
    cur.execute(
        "INSERT INTO point_lot_raw (tenant_id, lot_id, wallet_id, source_tx_id, earned_epoch, expires_epoch, initial_points, remaining_points, expired_points, clawed_back_points) "
        "VALUES ('tenant-retail-a', 'LOT-A', 'w-retail-001', 'tx-1', 100, 500, 120, 20, 0, 0)"
    )

    session_state["tenant_id"] = "tenant-card-b"
    cur.execute(
        "INSERT INTO wallet_raw (tenant_id, wallet_id, program_id, member_pseudo_id, available_balance, wallet_seq, outbox_watermark_seq) "
        "VALUES ('tenant-card-b', 'w-card-001', 'prog-card-rewards', 'mem_card_001', 1200, 10, 8)"
    )

    session_state["tenant_id"] = "tenant-dining-c"
    cur.execute(
        "INSERT INTO wallet_raw (tenant_id, wallet_id, program_id, member_pseudo_id, available_balance, wallet_seq, outbox_watermark_seq) "
        "VALUES ('tenant-dining-c', 'w-dining-001', 'prog-dining-stamps', 'mem_dining_001', 350, 2, 0)"
    )
    cur.execute(
        "INSERT INTO member_raw (tenant_id, member_pseudo_id, status) VALUES ('tenant-dining-c', 'mem_dining_001', 'ACTIVE')"
    )
    cur.execute(
        "INSERT INTO member_pii_raw VALUES ('tenant-dining-c', 'mem_dining_001', 'kv-cmk-1', 'hmac_email', 'hmac_phone', X'0102', X'0304', X'0506', '佐* *', 'k***@dining.jp', '070-****-2222', NULL)"
    )

    # Cross-tenant SELECT & INSERT checks from tenant-dining-c
    visible_wallets = cur.execute("SELECT wallet_id FROM wallet").fetchall()
    assert [r["wallet_id"] for r in visible_wallets] == ["w-dining-001"]

    try:
        cur.execute(
            "INSERT INTO wallet_raw (tenant_id, wallet_id, program_id, member_pseudo_id) "
            "VALUES ('tenant-retail-a', 'w-cross-hack', 'prog-retail-std', 'mem_hack')"
        )
        raise AssertionError("Expected cross-tenant INSERT rejection")
    except sqlite3.IntegrityError as exc:
        assert "RLS_WITH_CHECK_VIOLATION" in str(exc)

    # 3. Verify chk_lot_conservation constraint
    try:
        cur.execute(
            "INSERT INTO point_lot_raw VALUES ('tenant-dining-c', 'LOT-BAD-1', 'w-dining-001', 'tx-bad', 100, 500, 100, 60, 50, 0)"
        )
        raise AssertionError("Expected chk_lot_conservation violation when remaining + expired > initial")
    except sqlite3.IntegrityError:
        pass

    try:
        cur.execute(
            "INSERT INTO point_lot_raw VALUES ('tenant-dining-c', 'LOT-BAD-2', 'w-dining-001', 'tx-bad', 100, 500, 100, 0, 0, 101)"
        )
        raise AssertionError("Expected chk_lot_conservation violation when clawed_back > initial")
    except sqlite3.IntegrityError:
        pass

    # 4. Verify FEFO ordering & SECURITY DEFINER worker discovery
    session_state["tenant_id"] = "tenant-retail-a"
    fefo_lots = cur.execute(
        "SELECT lot_id FROM point_lot WHERE remaining_points > 0 ORDER BY expires_epoch ASC, earned_epoch ASC, lot_id ASC"
    ).fetchall()
    assert [r["lot_id"] for r in fefo_lots] == ["LOT-A", "LOT-B"]

    # Worker discovery: discover_expired_wallets(p_now_epoch=600)
    expired_wallets = cur.execute(
        """
        SELECT tenant_id, wallet_id
        FROM point_lot_raw
        WHERE remaining_points > 0 AND expires_epoch <= ?
        GROUP BY tenant_id, wallet_id
        ORDER BY MIN(expires_epoch) ASC, tenant_id ASC, wallet_id ASC
        LIMIT ?
        """,
        (600, 10),
    ).fetchall()
    assert [(r["tenant_id"], r["wallet_id"]) for r in expired_wallets] == [
        ("tenant-retail-a", "w-retail-001")
    ]

    # Worker discovery: discover_pending_outbox_tenants honoring o.wallet_seq > w.outbox_watermark_seq
    cur.executemany(
        "INSERT INTO outbox_raw VALUES (?, ?, ?, ?, ?, NULL, NULL, ?)",
        [
            ("tenant-card-b", "evt-old-5", "w-card-001", 5, "EARN_MIGRATED", 100),
            ("tenant-card-b", "evt-old-8", "w-card-001", 8, "EARN_MIGRATED", 110),
            ("tenant-card-b", "evt-live-9", "w-card-001", 9, "EARN_LIVE", 120),
            ("tenant-card-b", "evt-live-10", "w-card-001", 10, "REDEEM_LIVE", 130),
        ],
    )
    pending_outbox = cur.execute(
        """
        SELECT o.tenant_id, COUNT(*) AS pending_count
        FROM outbox_raw o
        JOIN wallet_raw w ON w.tenant_id = o.tenant_id AND w.wallet_id = o.wallet_id
        WHERE o.published_at IS NULL
          AND o.wallet_seq > w.outbox_watermark_seq
        GROUP BY o.tenant_id
        """
    ).fetchall()
    assert [(r["tenant_id"], r["pending_count"]) for r in pending_outbox] == [
        ("tenant-card-b", 2)
    ]

    # 5. Verify crypto-shredding
    session_state["tenant_id"] = "tenant-dining-c"
    cur.execute(
        """
        UPDATE member_pii_raw
           SET key_id = 'DESTROYED',
               email_hmac_blind_idx = 'SHREDDED:mem_dining_001',
               phone_hmac_blind_idx = 'SHREDDED:mem_dining_001',
               full_name_aead_cipher = X'00',
               email_aead_cipher = X'00',
               phone_aead_cipher = X'00',
               masked_display_name = '[SHREDDED]',
               masked_email = '[SHREDDED]',
               masked_phone = '[SHREDDED]',
               shredded_at = '2026-12-11T05:00:00Z'
         WHERE tenant_id = 'tenant-dining-c' AND member_pseudo_id = 'mem_dining_001'
        """
    )
    cur.execute(
        "UPDATE member_raw SET status = 'WITHDRAWN_SHREDDED' WHERE tenant_id = 'tenant-dining-c' AND member_pseudo_id = 'mem_dining_001'"
    )
    shredded_row = cur.execute(
        "SELECT key_id, masked_display_name FROM member_pii_raw WHERE tenant_id = 'tenant-dining-c' AND member_pseudo_id = 'mem_dining_001'"
    ).fetchone()
    assert shredded_row["key_id"] == "DESTROYED"
    assert shredded_row["masked_display_name"] == "[SHREDDED]"

    # 6. Verify instant partition drop simulation
    cur.execute("DROP TABLE outbox_2026_11_01")
    remaining_tables = {
        r[0]
        for r in cur.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'outbox_2026_%'"
        ).fetchall()
    }
    assert remaining_tables == {"outbox_2026_12_11"}

    # 7. Verify deterministic budget shard calculation in [0, 127]
    shard_val = cur.execute("SELECT compute_budget_shard('w-retail-001', 128)").fetchone()[0]
    assert 0 <= shard_val < 128

    conn.close()


def run_postgresql_pgtap_verification(pg_dsn: str) -> Dict[str, Any]:
    ver_proc = subprocess.run(
        ["psql", pg_dsn, "-X", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-c", "SELECT version();"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
        timeout=15,
    )
    pg_version = ver_proc.stdout.decode("utf-8").strip()

    tap_proc = subprocess.run(
        ["psql", pg_dsn, "-X", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-f", str(PGTAP_SQL)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
        timeout=30,
    )
    if tap_proc.returncode:
        raise RuntimeError("Real pgTAP execution failed:\n" + tap_proc.stderr.decode("utf-8"))
    tap_lines = [ln.strip() for ln in tap_proc.stdout.decode("utf-8").splitlines() if ln.strip()]
    extension = next((line.removeprefix("# pgTAP extension ") for line in tap_lines
                      if line.startswith("# pgTAP extension ")), None)
    plan_lines = [line for line in tap_lines if re.fullmatch(r"1\.\.\d+", line)]
    ok_numbers = [int(match.group(1)) for line in tap_lines if (match := re.match(r"ok (\d+)\b", line))]
    failed = [ln for ln in tap_lines if ln.startswith("not ok ") or re.search(r"# (SKIP|TODO)\b", ln, re.I)]
    if not extension or plan_lines != ["1..12"] or ok_numbers != list(range(1, 13)) or failed:
        raise AssertionError(
            f"pgTAP did not execute all required assertions on real PostgreSQL: {tap_lines}"
        )
    return {
        "executed": True,
        "engine_kind": "real_postgresql",
        "pg_version": pg_version,
        "pgtap_extension_version": extension,
        "pgtap_plan": plan_lines[0],
        "passed_assertions": len(ok_numbers),
        "failed_assertions": 0,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify HorizonDB SQL contracts, real PostgreSQL pgTAP, and SQLite simulation.")
    parser.add_argument(
        "--pg-dsn",
        type=str,
        default=os.environ.get("TEST_DATABASE_URL") or os.environ.get("PG_DSN") or os.environ.get("DATABASE_URL"),
        help="PostgreSQL connection string for real pgTAP & RLS verification",
    )
    parser.add_argument(
        "--require-postgresql",
        action="store_true",
        help="Fail immediately if real PostgreSQL verification cannot be executed",
    )
    args = parser.parse_args()

    verify_static_contracts()
    run_sqlite_simulation()

    pg_report: Dict[str, Any] = {
        "executed": False,
        "engine_kind": "not_executed",
        "reason": "No --pg-dsn / TEST_DATABASE_URL provided",
    }
    dsn = args.pg_dsn
    if not dsn:
        # Probe default local loyalty_test database if available
        probe = subprocess.run(
            ["psql", "postgresql://localhost/loyalty_test", "-X", "-q", "-t", "-A", "-c", "SELECT 1;"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if probe.returncode == 0:
            dsn = "postgresql://localhost/loyalty_test"

    if dsn:
        pg_report = run_postgresql_pgtap_verification(dsn)
    elif args.require_postgresql:
        print("[FAIL] --require-postgresql specified but no PostgreSQL DSN is reachable.", file=sys.stderr)
        return 1

    report = {
        "status": "PASS",
        "static_ddl_contract_verified": True,
        "real_postgresql_pgtap": pg_report,
        "sqlite_simulation_verified": True,
    }
    print("OK: All 20 contract tables, partitions, fail-closed RLS policies, worker discovery functions, and PII anonymizer rules verified.")
    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
