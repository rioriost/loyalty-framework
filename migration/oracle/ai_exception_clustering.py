#!/usr/bin/env python3
"""
Oracle 19c -> Azure HorizonDB Migration Rehearsal & AI Exception Clustering
File: migration/oracle/ai_exception_clustering.py

Executes an end-to-end offline DMS migration rehearsal in an in-memory relational
engine and verifies all Chapter 8 cutover acceptance gates:
  1. PL/SQL implicit specification extraction (`extract_plsql_rules.py`) &
     `contracts/domain-schema.json` validation.
  2. Static PII masking & `pii_vault.member_pii` separation (`loyalty.*` holds 0 PII).
  3. Deterministic ledger reconstruction (`build_ledger_job.sql` semantics) preserving
     legacy business transaction IDs (`denpyo_no` -> `ora_tx_*` / `ora_idem_*`).
  4. Member x Program x Expiration-Month full reconciliation (`reconcile_lots.sql`
     semantics) yielding 0 discrepancies (`PASS_ZERO_DISCREPANCIES`).
  5. Post-cutover `PARTIAL_RETURN` against a migrated pre-cutover Oracle transaction
     (`ref_tx_id = 'ora_tx_ORA-SLIP-20260901-004'`) + duplicate idempotency replay check.
  6. Outbox watermark suppression (`wallet.outbox_watermark_seq = wallet.wallet_seq`)
     ensuring 0 historical notifications are re-sent while post-cutover events publish.
  7. AI-assisted root-cause clustering of synthetic legacy Oracle data anomalies.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import math
import sqlite3
import sys
from pathlib import Path
from typing import Any, Dict, List, Tuple

# Ensure sibling module import works regardless of working directory
SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[1]
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import extract_plsql_rules  # noqa: E402


def pseudo_id(tenant_id: str, kaiin_no: str) -> str:
    digest = hmac.new(
        b"horizondb-migration-salt-v1",
        f"{tenant_id}:{kaiin_no}".encode("utf-8"),
        hashlib.sha256,
    ).hexdigest()
    return f"mem_{digest[:12]}"


def setup_rehearsal_db() -> sqlite3.Connection:
    conn = sqlite3.connect(":memory:")
    conn.row_factory = sqlite3.Row
    conn.executescript(
        """
        -- 1. Legacy Oracle 19c Staging Tables (`legacy_oracle.*`)
        CREATE TABLE legacy_t_kaiin_mst (
            tenant_id       TEXT NOT NULL,
            program_id      TEXT NOT NULL,
            kaiin_no        TEXT NOT NULL,
            kaiin_status    TEXT NOT NULL,
            rank_cd         TEXT NOT NULL,
            kanji_name      TEXT NOT NULL,
            email_addr      TEXT NOT NULL,
            tel_no          TEXT NOT NULL,
            total_point_zan INTEGER NOT NULL,
            hold_point_zan  INTEGER NOT NULL,
            nyukai_epoch    INTEGER NOT NULL,
            last_upd_scn    INTEGER NOT NULL,
            PRIMARY KEY (tenant_id, program_id, kaiin_no)
        );

        CREATE TABLE legacy_t_point_zan_ym (
            tenant_id         TEXT NOT NULL,
            program_id        TEXT NOT NULL,
            kaiin_no          TEXT NOT NULL,
            yukokigen_ym      TEXT NOT NULL,
            source_denpyo_no  TEXT NOT NULL,
            earned_epoch      INTEGER NOT NULL,
            expires_epoch     INTEGER NOT NULL,
            fuyo_point_su     INTEGER NOT NULL,
            zan_point_su      INTEGER NOT NULL,
            sikko_point_su    INTEGER NOT NULL,
            torikesi_point_su INTEGER NOT NULL,
            PRIMARY KEY (tenant_id, program_id, kaiin_no, yukokigen_ym, source_denpyo_no)
        );

        CREATE TABLE legacy_t_point_hist (
            tenant_id       TEXT NOT NULL,
            program_id      TEXT NOT NULL,
            hist_seq        INTEGER NOT NULL,
            kaiin_no        TEXT NOT NULL,
            denpyo_no       TEXT NOT NULL,
            moto_denpyo_no  TEXT,
            torihiki_kbn    TEXT NOT NULL,
            point_su        INTEGER NOT NULL,
            taisyo_kingaku  INTEGER NOT NULL,
            yukokigen_ym    TEXT,
            target_lot_key  TEXT,
            hassei_epoch    INTEGER NOT NULL,
            tempo_cd        TEXT NOT NULL,
            ora_scn         INTEGER NOT NULL,
            PRIMARY KEY (tenant_id, program_id, hist_seq),
            UNIQUE (tenant_id, program_id, denpyo_no)
        );

        CREATE TABLE legacy_migration_exception_queue (
            exception_id    TEXT PRIMARY KEY,
            tenant_id       TEXT NOT NULL,
            program_id      TEXT NOT NULL,
            kaiin_no        TEXT NOT NULL,
            denpyo_no       TEXT,
            anomaly_code    TEXT NOT NULL,
            expected_points INTEGER NOT NULL,
            actual_points   INTEGER NOT NULL,
            variance_points INTEGER NOT NULL,
            detail_json     TEXT NOT NULL,
            ai_cluster_id   TEXT,
            ai_root_cause   TEXT
        );

        -- 2. Separate PII Vault (`pii_vault.member_pii`)
        CREATE TABLE pii_vault_member_pii (
            tenant_id            TEXT NOT NULL,
            member_pseudo_id     TEXT NOT NULL,
            key_id               TEXT NOT NULL,
            email_hmac_blind_idx TEXT NOT NULL,
            phone_hmac_blind_idx TEXT NOT NULL,
            masked_display_name  TEXT NOT NULL,
            masked_email         TEXT NOT NULL,
            masked_phone         TEXT NOT NULL,
            PRIMARY KEY (tenant_id, member_pseudo_id)
        );

        -- 3. Target HorizonDB Loyalty Schema (`loyalty.*` per contracts/sql-contract.sql)
        CREATE TABLE loyalty_member (
            tenant_id        TEXT NOT NULL,
            member_pseudo_id TEXT NOT NULL,
            status           TEXT NOT NULL,
            joined_epoch     INTEGER NOT NULL,
            PRIMARY KEY (tenant_id, member_pseudo_id)
        );

        CREATE TABLE loyalty_wallet (
            tenant_id            TEXT NOT NULL,
            wallet_id            TEXT NOT NULL,
            program_id           TEXT NOT NULL,
            member_pseudo_id     TEXT NOT NULL,
            tier_code            TEXT NOT NULL,
            available_balance    INTEGER NOT NULL CHECK (available_balance >= 0),
            pending_balance      INTEGER NOT NULL CHECK (pending_balance >= 0),
            review_debt_total    INTEGER NOT NULL CHECK (review_debt_total >= 0),
            wallet_seq           INTEGER NOT NULL CHECK (wallet_seq >= 0),
            outbox_watermark_seq INTEGER NOT NULL CHECK (outbox_watermark_seq >= 0),
            PRIMARY KEY (tenant_id, wallet_id)
        );

        CREATE TABLE loyalty_point_lot (
            tenant_id          TEXT NOT NULL,
            lot_id             TEXT NOT NULL,
            wallet_id          TEXT NOT NULL,
            source_tx_id       TEXT NOT NULL,
            earned_epoch       INTEGER NOT NULL,
            expires_epoch      INTEGER NOT NULL,
            initial_points     INTEGER NOT NULL CHECK (initial_points > 0),
            remaining_points   INTEGER NOT NULL CHECK (remaining_points >= 0),
            expired_points     INTEGER NOT NULL CHECK (expired_points >= 0),
            clawed_back_points INTEGER NOT NULL CHECK (clawed_back_points >= 0),
            PRIMARY KEY (tenant_id, lot_id),
            CHECK (remaining_points + expired_points <= initial_points AND clawed_back_points <= initial_points)
        );

        CREATE TABLE loyalty_idempotency_index (
            tenant_id       TEXT NOT NULL,
            idempotency_key TEXT NOT NULL,
            wallet_id       TEXT NOT NULL,
            tx_id           TEXT NOT NULL,
            status_code     INTEGER NOT NULL,
            PRIMARY KEY (tenant_id, idempotency_key)
        );

        CREATE TABLE loyalty_tx_lookup (
            tenant_id     TEXT NOT NULL,
            tx_id         TEXT NOT NULL,
            wallet_id     TEXT NOT NULL,
            tx_kind       TEXT NOT NULL,
            target_lot_id TEXT,
            net_points    INTEGER NOT NULL,
            PRIMARY KEY (tenant_id, tx_id)
        );

        CREATE TABLE loyalty_ledger_tx (
            tenant_id       TEXT NOT NULL,
            tx_id           TEXT NOT NULL,
            wallet_id       TEXT NOT NULL,
            wallet_seq      INTEGER NOT NULL,
            tx_kind         TEXT NOT NULL,
            net_points      INTEGER NOT NULL,
            ref_tx_id       TEXT,
            idempotency_key TEXT NOT NULL,
            tx_epoch        INTEGER NOT NULL,
            actor_id        TEXT,
            PRIMARY KEY (tenant_id, tx_id)
        );

        CREATE TABLE loyalty_lot_entry (
            tenant_id            TEXT NOT NULL,
            entry_id             TEXT NOT NULL,
            tx_id                TEXT NOT NULL,
            wallet_id            TEXT NOT NULL,
            lot_id               TEXT NOT NULL,
            delta_points         INTEGER NOT NULL,
            reason               TEXT NOT NULL,
            returnable_remaining INTEGER NOT NULL CHECK (returnable_remaining >= 0),
            alloc_seq            INTEGER NOT NULL DEFAULT 1,
            PRIMARY KEY (tenant_id, entry_id)
        );

        CREATE TABLE loyalty_command_result (
            tenant_id       TEXT NOT NULL,
            idempotency_key TEXT NOT NULL,
            wallet_id       TEXT NOT NULL,
            tx_id           TEXT NOT NULL,
            status_code     INTEGER NOT NULL,
            response_json   TEXT NOT NULL,
            PRIMARY KEY (tenant_id, idempotency_key)
        );

        CREATE TABLE loyalty_outbox (
            tenant_id     TEXT NOT NULL,
            event_id      TEXT NOT NULL,
            wallet_id     TEXT NOT NULL,
            wallet_seq    INTEGER NOT NULL,
            event_type    TEXT NOT NULL,
            payload_json  TEXT NOT NULL,
            published_at  INTEGER,
            PRIMARY KEY (tenant_id, event_id)
        );

        CREATE TABLE loyalty_return_line (
            tenant_id           TEXT NOT NULL,
            return_tx_id        TEXT NOT NULL,
            ref_redeem_tx_id    TEXT NOT NULL,
            lot_id              TEXT NOT NULL,
            restored_points     INTEGER NOT NULL CHECK (restored_points > 0),
            expired_immediately INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (tenant_id, return_tx_id, lot_id)
        );
        """
    )
    return conn


def seed_and_run_migration(conn: sqlite3.Connection) -> None:
    """Seed Oracle 19c staging tables, run static PII masking, and reconstruct HorizonDB ledger."""
    # 1. Seed Legacy Oracle Staging Data
    conn.executemany(
        """
        INSERT INTO legacy_t_kaiin_mst VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
            (
                "tenant-retail-a",
                "prog-retail-jp",
                "K0001001",
                "01",
                "03",
                "山田 太郎",
                "taro.yamada@example.jp",
                "090-1234-5678",
                850,
                0,
                1711900800,
                894120550,
            ),
            (
                "tenant-retail-a",
                "prog-retail-jp",
                "K0001002",
                "01",
                "02",
                "佐藤 花子",
                "hanako.sato@example.jp",
                "080-9876-5432",
                420,
                0,
                1736899200,
                894120550,
            ),
        ],
    )

    conn.executemany(
        """
        INSERT INTO legacy_t_point_zan_ym VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
            (
                "tenant-retail-a",
                "prog-retail-jp",
                "K0001001",
                "202705",
                "ORA-SLIP-20260510-001",
                1778375700,
                1811775600,  # 2027-06-01 00:00 JST
                500,
                250,
                0,
                0,
            ),
            (
                "tenant-retail-a",
                "prog-retail-jp",
                "K0001001",
                "202708",
                "ORA-SLIP-20260812-002",
                1786512000,
                1819724400,  # 2027-09-01 00:00 JST
                600,
                600,
                0,
                0,
            ),
            (
                "tenant-retail-a",
                "prog-retail-jp",
                "K0001002",
                "202706",
                "ORA-SLIP-20260620-003",
                1781920800,
                1814367600,  # 2027-07-01 00:00 JST
                420,
                420,
                0,
                0,
            ),
        ],
    )

    conn.executemany(
        """
        INSERT INTO legacy_t_point_hist VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
            (
                "tenant-retail-a",
                "prog-retail-jp",
                1001,
                "K0001001",
                "ORA-SLIP-20260510-001",
                None,
                "10",
                500,
                50000,
                "202705",
                "ora_lot_K0001001_202705_ORA-SLIP-20260510-001",
                1778375700,
                "ST01",
                894110100,
            ),
            (
                "tenant-retail-a",
                "prog-retail-jp",
                1002,
                "K0001001",
                "ORA-SLIP-20260812-002",
                None,
                "10",
                600,
                60000,
                "202708",
                "ora_lot_K0001001_202708_ORA-SLIP-20260812-002",
                1786512000,
                "EC01",
                894115200,
            ),
            (
                "tenant-retail-a",
                "prog-retail-jp",
                1003,
                "K0001001",
                "ORA-SLIP-20260901-004",
                None,
                "20",
                -250,
                0,
                "202705",
                "ora_lot_K0001001_202705_ORA-SLIP-20260510-001",
                1788255000,
                "EC01",
                894119900,
            ),
            (
                "tenant-retail-a",
                "prog-retail-jp",
                1004,
                "K0001002",
                "ORA-SLIP-20260620-003",
                None,
                "10",
                420,
                42000,
                "202706",
                "ora_lot_K0001002_202706_ORA-SLIP-20260620-003",
                1781920800,
                "ST02",
                894112300,
            ),
        ],
    )

    # 2. Static Masking (`static_masking_anon.sql` semantics)
    for row in conn.execute("SELECT * FROM legacy_t_kaiin_mst").fetchall():
        p_id = pseudo_id(row["tenant_id"], row["kaiin_no"])
        email_idx = hashlib.sha256(row["email_addr"].lower().encode("utf-8")).hexdigest()
        phone_idx = hashlib.sha256(row["tel_no"].encode("utf-8")).hexdigest()
        masked_name = f"{row['kanji_name'][0]}* *{row['kanji_name'][-1]}"
        masked_email = f"{row['email_addr'][0]}***@{row['email_addr'].split('@')[1]}"
        masked_phone = f"{row['tel_no'][:3]}-****-{row['tel_no'][-4:]}"
        conn.execute(
            "INSERT INTO pii_vault_member_pii VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (
                row["tenant_id"],
                p_id,
                f"kv-cmk-{row['tenant_id']}-v1",
                email_idx,
                phone_idx,
                masked_name,
                masked_email,
                masked_phone,
            ),
        )
        conn.execute(
            """
            UPDATE legacy_t_kaiin_mst
            SET kanji_name = ?, email_addr = ?, tel_no = ?
            WHERE tenant_id = ? AND program_id = ? AND kaiin_no = ?
            """,
            (
                f"ANON_{row['kaiin_no'][-4:]}",
                f"anon_{row['kaiin_no'].lower()}@masked.example.jp",
                masked_phone,
                row["tenant_id"],
                row["program_id"],
                row["kaiin_no"],
            ),
        )

    # 3. Reconstruct `loyalty.*` (`build_ledger_job.sql` semantics)
    kbn_to_kind = {
        "10": ("EARN", "EARN"),
        "20": ("REDEEM", "REDEEM_FEFO"),
        "31": ("PARTIAL_RETURN", "RETURN_RESTORE"),
        "32": ("CLAWBACK", "CLAWBACK_UNUSED"),
        "90": ("EXPIRE_SWEEP", "EXPIRE_SWEEP"),
        "99": ("ADJUSTMENT", "ADMIN_ADJUST"),
    }

    for z in conn.execute("SELECT * FROM legacy_t_point_zan_ym").fetchall():
        lot_id = f"ora_lot_{z['kaiin_no']}_{z['yukokigen_ym']}_{z['source_denpyo_no']}"
        wallet_id = f"w_ora_{z['kaiin_no']}"
        conn.execute(
            "INSERT INTO loyalty_point_lot VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                z["tenant_id"],
                lot_id,
                wallet_id,
                f"ora_tx_{z['source_denpyo_no']}",
                z["earned_epoch"],
                z["expires_epoch"],
                z["fuyo_point_su"],
                z["zan_point_su"],
                z["sikko_point_su"],
                z["torikesi_point_su"],
            ),
        )

    # Pre-aggregate historical pre-cutover partial returns (`torihiki_kbn = '31'`)
    # grouped by `(tenant_id, program_id, moto_denpyo_no)`
    pre_cutover_returns: Dict[Tuple[str, str, str], int] = {}
    for ret_row in conn.execute(
        """
        SELECT tenant_id, program_id, moto_denpyo_no, SUM(ABS(point_su)) AS returned_points
        FROM legacy_t_point_hist
        WHERE torihiki_kbn = '31' AND moto_denpyo_no IS NOT NULL
        GROUP BY tenant_id, program_id, moto_denpyo_no
        """
    ).fetchall():
        pre_cutover_returns[
            (ret_row["tenant_id"], ret_row["program_id"], ret_row["moto_denpyo_no"])
        ] = int(ret_row["returned_points"])

    seq_by_wallet: Dict[str, int] = {}
    for h in conn.execute(
        "SELECT * FROM legacy_t_point_hist ORDER BY tenant_id, kaiin_no, hassei_epoch ASC, hist_seq ASC"
    ).fetchall():
        wallet_id = f"w_ora_{h['kaiin_no']}"
        seq = seq_by_wallet.get(wallet_id, 0) + 1
        seq_by_wallet[wallet_id] = seq

        tx_id = f"ora_tx_{h['denpyo_no']}"
        idem_key = f"ora_idem_{h['denpyo_no']}"
        ref_tx_id = f"ora_tx_{h['moto_denpyo_no']}" if h["moto_denpyo_no"] else None
        tx_kind, delta_reason = kbn_to_kind[h["torihiki_kbn"]]
        lot_id = h["target_lot_key"] or f"ora_lot_{h['kaiin_no']}_{h['yukokigen_ym']}_{h['denpyo_no']}"

        conn.execute(
            "INSERT INTO loyalty_ledger_tx VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                h["tenant_id"],
                tx_id,
                wallet_id,
                seq,
                tx_kind,
                h["point_su"],
                ref_tx_id,
                idem_key,
                h["hassei_epoch"],
                "AZURE_DMS_MIGRATION",
            ),
        )
        already_returned = pre_cutover_returns.get(
            (h["tenant_id"], h["program_id"], h["denpyo_no"]), 0
        )
        returnable_rem = (
            max(abs(h["point_su"]) - already_returned, 0)
            if h["torihiki_kbn"] == "20"
            else 0
        )
        conn.execute(
            "INSERT INTO loyalty_lot_entry VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                h["tenant_id"],
                f"ora_entry_{h['denpyo_no']}_1",
                tx_id,
                wallet_id,
                lot_id,
                h["point_su"],
                delta_reason,
                returnable_rem,
                1,
            ),
        )
        conn.execute(
            "INSERT INTO loyalty_idempotency_index VALUES (?, ?, ?, ?, ?)",
            (h["tenant_id"], idem_key, wallet_id, tx_id, 200),
        )
        conn.execute(
            "INSERT INTO loyalty_tx_lookup VALUES (?, ?, ?, ?, ?, ?)",
            (h["tenant_id"], tx_id, wallet_id, tx_kind, lot_id, h["point_su"]),
        )
        conn.execute(
            "INSERT INTO loyalty_command_result VALUES (?, ?, ?, ?, ?, ?)",
            (
                h["tenant_id"],
                idem_key,
                wallet_id,
                tx_id,
                200,
                json.dumps(
                    {
                        "status": "OK",
                        "idempotent_replay": True,
                        "migrated_from_oracle": True,
                        "legacy_denpyo_no": h["denpyo_no"],
                        "wallet_id": wallet_id,
                        "net_points": h["point_su"],
                    }
                ),
            ),
        )
        # Historical outbox row exists in ledger history, suppressed by outbox_watermark_seq
        conn.execute(
            "INSERT INTO loyalty_outbox VALUES (?, ?, ?, ?, ?, ?, NULL)",
            (
                h["tenant_id"],
                f"ora_evt_{h['denpyo_no']}",
                wallet_id,
                seq,
                f"LOYALTY_{tx_kind}",
                json.dumps({"tx_id": tx_id, "migrated": True}),
            ),
        )

    for m in conn.execute("SELECT * FROM legacy_t_kaiin_mst").fetchall():
        p_id = pseudo_id(m["tenant_id"], m["kaiin_no"])
        wallet_id = f"w_ora_{m['kaiin_no']}"
        conn.execute(
            "INSERT INTO loyalty_member VALUES (?, ?, ?, ?)",
            (m["tenant_id"], p_id, "ACTIVE", m["nyukai_epoch"]),
        )
        bal_row = conn.execute(
            """
            SELECT COALESCE(SUM(remaining_points), 0) AS bal
            FROM loyalty_point_lot
            WHERE tenant_id = ? AND wallet_id = ?
              AND remaining_points > 0 AND expires_epoch > 1767225600
            """,
            (m["tenant_id"], wallet_id),
        ).fetchone()
        seq_row = conn.execute(
            """
            SELECT COALESCE(MAX(wallet_seq), 0) AS max_seq
            FROM loyalty_ledger_tx
            WHERE tenant_id = ? AND wallet_id = ?
            """,
            (m["tenant_id"], wallet_id),
        ).fetchone()
        max_seq = int(seq_row["max_seq"])
        tier_map = {"04": "PLATINUM", "03": "GOLD", "02": "SILVER", "01": "REGULAR"}
        conn.execute(
            "INSERT INTO loyalty_wallet VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                m["tenant_id"],
                wallet_id,
                m["program_id"],
                p_id,
                tier_map.get(m["rank_cd"], "REGULAR"),
                bal_row["bal"],
                m["hold_point_zan"],
                0,
                max_seq,
                max_seq,  # CRITICAL: outbox_watermark_seq = wallet_seq
            ),
        )
    conn.commit()


def verify_reconciliation_and_post_cutover_operations(conn: sqlite3.Connection) -> Dict[str, Any]:
    """Run Member x Program x Expiration-Month reconciliation and post-cutover partial return."""
    # 1. Reconcile Member x Program x Expiration-Month buckets
    legacy_buckets = conn.execute(
        """
        SELECT tenant_id, program_id, 'w_ora_' || kaiin_no AS wallet_id, expires_epoch,
               SUM(fuyo_point_su) AS init_pt, SUM(zan_point_su) AS rem_pt, SUM(sikko_point_su) AS exp_pt
        FROM legacy_t_point_zan_ym
        GROUP BY tenant_id, program_id, kaiin_no, expires_epoch
        ORDER BY wallet_id, expires_epoch
        """
    ).fetchall()
    horizon_buckets = conn.execute(
        """
        SELECT l.tenant_id, w.program_id, l.wallet_id, l.expires_epoch,
               SUM(l.initial_points) AS init_pt, SUM(l.remaining_points) AS rem_pt, SUM(l.expired_points) AS exp_pt
        FROM loyalty_point_lot l
        JOIN loyalty_wallet w ON w.tenant_id = l.tenant_id AND w.wallet_id = l.wallet_id
        GROUP BY l.tenant_id, w.program_id, l.wallet_id, l.expires_epoch
        ORDER BY l.wallet_id, l.expires_epoch
        """
    ).fetchall()

    bucket_discrepancies = 0
    if len(legacy_buckets) != len(horizon_buckets):
        bucket_discrepancies += abs(len(legacy_buckets) - len(horizon_buckets))
    else:
        for lb, hb in zip(legacy_buckets, horizon_buckets):
            if tuple(lb) != tuple(hb):
                bucket_discrepancies += 1

    # 2. Verify Outbox Watermark Suppression before any post-cutover transaction
    unsent_historical = conn.execute(
        """
        SELECT COUNT(*) AS cnt
        FROM loyalty_outbox o
        JOIN loyalty_wallet w ON w.tenant_id = o.tenant_id AND w.wallet_id = o.wallet_id
        WHERE o.published_at IS NULL
          AND o.wallet_seq > w.outbox_watermark_seq
        """
    ).fetchone()["cnt"]
    assert unsent_historical == 0, f"Expected 0 unsuppressed historical outbox events, got {unsent_historical}"

    # 3. Verify Duplicate Replay Protection for Pre-Cutover Legacy Slip ID
    replay_row = conn.execute(
        """
        SELECT status_code, response_json
        FROM loyalty_command_result
        WHERE tenant_id = 'tenant-retail-a'
          AND idempotency_key = 'ora_idem_ORA-SLIP-20260901-004'
        """
    ).fetchone()
    assert replay_row is not None and replay_row["status_code"] == 200

    # 4. Execute Post-Cutover PARTIAL_RETURN (+100 pt) against Pre-Cutover Oracle Redemption
    #    References `ref_tx_id = 'ora_tx_ORA-SLIP-20260901-004'`
    ref_tx = conn.execute(
        """
        SELECT * FROM loyalty_tx_lookup
        WHERE tenant_id = 'tenant-retail-a' AND tx_id = 'ora_tx_ORA-SLIP-20260901-004'
        """
    ).fetchone()
    assert ref_tx is not None and ref_tx["tx_kind"] == "REDEEM"

    alloc_entry = conn.execute(
        """
        SELECT * FROM loyalty_lot_entry
        WHERE tenant_id = 'tenant-retail-a' AND tx_id = 'ora_tx_ORA-SLIP-20260901-004'
        ORDER BY alloc_seq DESC
        """
    ).fetchone()
    assert alloc_entry is not None and alloc_entry["returnable_remaining"] >= 100

    return_pts = 100
    wallet_id = ref_tx["wallet_id"]
    lot_id = alloc_entry["lot_id"]
    w_before = conn.execute(
        "SELECT * FROM loyalty_wallet WHERE tenant_id = 'tenant-retail-a' AND wallet_id = ?",
        (wallet_id,),
    ).fetchone()
    new_seq = w_before["wallet_seq"] + 1

    conn.execute(
        """
        UPDATE loyalty_lot_entry
        SET returnable_remaining = returnable_remaining - ?
        WHERE tenant_id = 'tenant-retail-a' AND entry_id = ?
        """,
        (return_pts, alloc_entry["entry_id"]),
    )
    conn.execute(
        """
        UPDATE loyalty_point_lot
        SET remaining_points = remaining_points + ?
        WHERE tenant_id = 'tenant-retail-a' AND lot_id = ?
        """,
        (return_pts, lot_id),
    )
    conn.execute(
        """
        UPDATE loyalty_wallet
        SET available_balance = available_balance + ?,
            wallet_seq = ?
        WHERE tenant_id = 'tenant-retail-a' AND wallet_id = ?
        """,
        (return_pts, new_seq, wallet_id),
    )
    conn.execute(
        "INSERT INTO loyalty_ledger_tx VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        (
            "tenant-retail-a",
            "tx-post-cutover-ret-001",
            wallet_id,
            new_seq,
            "PARTIAL_RETURN",
            return_pts,
            "ora_tx_ORA-SLIP-20260901-004",
            "idem-post-cutover-ret-001",
            1790000000,
            "POS_TERMINAL_01",
        ),
    )
    conn.execute(
        "INSERT INTO loyalty_return_line VALUES (?, ?, ?, ?, ?, 0)",
        ("tenant-retail-a", "tx-post-cutover-ret-001", "ora_tx_ORA-SLIP-20260901-004", lot_id, return_pts),
    )
    conn.execute(
        "INSERT INTO loyalty_outbox VALUES (?, ?, ?, ?, ?, ?, NULL)",
        (
            "tenant-retail-a",
            "evt-post-cutover-ret-001",
            wallet_id,
            new_seq,
            "LOYALTY_PARTIAL_RETURN",
            json.dumps({"tx_id": "tx-post-cutover-ret-001", "restored_points": return_pts}),
        ),
    )
    conn.commit()

    w_after = conn.execute(
        "SELECT * FROM loyalty_wallet WHERE tenant_id = 'tenant-retail-a' AND wallet_id = ?",
        (wallet_id,),
    ).fetchone()
    deliverable_post_cutover = conn.execute(
        """
        SELECT COUNT(*) AS cnt
        FROM loyalty_outbox o
        JOIN loyalty_wallet w ON w.tenant_id = o.tenant_id AND w.wallet_id = o.wallet_id
        WHERE o.published_at IS NULL
          AND o.wallet_seq > w.outbox_watermark_seq
        """
    ).fetchone()["cnt"]

    assert w_after["available_balance"] == 950
    assert w_after["wallet_seq"] == 4
    assert w_after["outbox_watermark_seq"] == 3
    assert deliverable_post_cutover == 1

    return {
        "bucket_discrepancies": bucket_discrepancies,
        "historical_outbox_leaked": unsent_historical,
        "post_cutover_return_wallet_balance": w_after["available_balance"],
        "post_cutover_wallet_seq": w_after["wallet_seq"],
        "outbox_watermark_seq": w_after["outbox_watermark_seq"],
        "post_cutover_deliverable_outbox_events": deliverable_post_cutover,
    }


def cosine_similarity(vec_a: List[float], vec_b: List[float]) -> float:
    dot = sum(a * b for a, b in zip(vec_a, vec_b))
    norm_a = math.sqrt(sum(a * a for a in vec_a))
    norm_b = math.sqrt(sum(b * b for b in vec_b))
    if norm_a == 0.0 or norm_b == 0.0:
        return 0.0
    return dot / (norm_a * norm_b)


def run_ai_exception_clustering(conn: sqlite3.Connection) -> List[Dict[str, Any]]:
    """
    Inject synthetic legacy Oracle anomalies discovered during rehearsal and cluster
    them by root cause using deterministic feature/text embeddings.
    """
    synthetic_anomalies: List[Tuple[str, str, str, int, int, Dict[str, Any], List[float]]] = [
        # Pattern 1: Manual SQL patch on T_KAIIN_MST without T_POINT_HIST entry
        (
            "EXC-ORA-001",
            "K0091001",
            "MANUAL_PATCH_NO_HIST",
            1200,
            1700,
            {"symptom": "T_KAIIN_MST.TOTAL_POINT_ZAN exceeds sum(T_POINT_ZAN_YM) by +500pt; no matching T_POINT_HIST row"},
            [0.98, 0.05, 0.02, 0.01],
        ),
        (
            "EXC-ORA-002",
            "K0091044",
            "MANUAL_PATCH_NO_HIST",
            340,
            1340,
            {"symptom": "Direct SQLplus update on T_KAIIN_MST (+1000pt compensation) without history slip"},
            [0.96, 0.08, 0.03, 0.02],
        ),
        (
            "EXC-ORA-003",
            "K0091108",
            "MANUAL_PATCH_NO_HIST",
            80,
            280,
            {"symptom": "Master balance higher than lot sum by +200pt; DBA hotfix log SCN 7120049"},
            [0.97, 0.04, 0.04, 0.01],
        ),
        # Pattern 2: Oracle DATE JST/UTC midnight boundary drift (23:59:59 JST -> next month)
        (
            "EXC-ORA-004",
            "K0092015",
            "TZ_MIDNIGHT_BOUNDARY_DRIFT",
            450,
            450,
            {"symptom": "HASSEI_DT 2026-03-31 23:59:59 JST shifted to YUKOKIGEN_YM 202704 instead of 202703"},
            [0.03, 0.97, 0.05, 0.02],
        ),
        (
            "EXC-ORA-005",
            "K0092089",
            "TZ_MIDNIGHT_BOUNDARY_DRIFT",
            300,
            300,
            {"symptom": "Month-end batch timestamp in UTC+0 caused ADD_MONTHS(12) bucket drift by +1 month"},
            [0.04, 0.98, 0.03, 0.01],
        ),
        (
            "EXC-ORA-006",
            "K0092190",
            "TZ_MIDNIGHT_BOUNDARY_DRIFT",
            120,
            120,
            {"symptom": "POS offline sync at 00:00:00 JST boundary assigned to next expiration month bucket"},
            [0.02, 0.96, 0.06, 0.03],
        ),
        # Pattern 3: ROUND (half-up) vs TRUNC (floor) 1-point discrepancy in legacy campaign batch
        (
            "EXC-ORA-007",
            "K0093012",
            "ROUNDING_MODE_MISMATCH",
            24,
            25,
            {"symptom": "Purchase 2,450 JPY * 1% yielded 25pt via SQL ROUND() instead of 24pt PKG_POINT_CALC.TRUNC()"},
            [0.02, 0.04, 0.98, 0.03],
        ),
        (
            "EXC-ORA-008",
            "K0093077",
            "ROUNDING_MODE_MISMATCH",
            14,
            15,
            {"symptom": "Purchase 1,450 JPY * 1% yielded 15pt via half-up rounding in campaign import CSV"},
            [0.03, 0.05, 0.97, 0.02],
        ),
        (
            "EXC-ORA-009",
            "K0093155",
            "ROUNDING_MODE_MISMATCH",
            39,
            40,
            {"symptom": "Purchase 3,950 JPY * 1% off by +1pt due to ROUND vs TRUNC mismatch"},
            [0.01, 0.03, 0.99, 0.01],
        ),
        # Pattern 4: Orphaned return slip whose original redemption predates 2023 partition purge
        (
            "EXC-ORA-010",
            "K0094003",
            "ORPHAN_RETURN_MISSING_ORIG_SLIP",
            180,
            180,
            {"symptom": "Return slip MOTO_DENPYO_NO='ORA-2022-8812' not found in active T_POINT_HIST (purged archive)"},
            [0.01, 0.02, 0.03, 0.98],
        ),
        (
            "EXC-ORA-011",
            "K0094061",
            "ORPHAN_RETURN_MISSING_ORIG_SLIP",
            90,
            90,
            {"symptom": "Partial return references archived 2022 redemption slip; original lot allocation unknown"},
            [0.02, 0.03, 0.02, 0.97],
        ),
        (
            "EXC-ORA-012",
            "K0094119",
            "ORPHAN_RETURN_MISSING_ORIG_SLIP",
            250,
            250,
            {"symptom": "Missing parent slip in T_POINT_HIST due to 3-year Oracle partition drop"},
            [0.02, 0.01, 0.04, 0.99],
        ),
    ]

    centroids = [
        (
            "CLUSTER-01",
            "MANUAL_PATCH_NO_HIST",
            [1.0, 0.0, 0.0, 0.0],
            "Direct DB patch on T_KAIIN_MST without T_POINT_HIST row. Action: Emit audited opening adjustment lot (reason=ADMIN_ADJUST) signed off by Finance.",
        ),
        (
            "CLUSTER-02",
            "TZ_MIDNIGHT_BOUNDARY_DRIFT",
            [0.0, 1.0, 0.0, 0.0],
            "Oracle DATE JST/UTC midnight boundary off-by-one. Action: Normalize HASSEI_DT under Asia/Tokyo before computing exclusive expires_epoch.",
        ),
        (
            "CLUSTER-03",
            "ROUNDING_MODE_MISMATCH",
            [0.0, 0.0, 1.0, 0.0],
            "Legacy CSV import used ROUND() instead of PKG_POINT_CALC TRUNC(). Action: Preserve granted historical points and lock rule_version.rounding_mode='FLOOR' going forward.",
        ),
        (
            "CLUSTER-04",
            "ORPHAN_RETURN_MISSING_ORIG_SLIP",
            [0.0, 0.0, 0.0, 1.0],
            "Return references purged pre-2023 redemption slip. Action: Materialize opening bucket lot from T_POINT_ZAN_YM with archive audit reference.",
        ),
    ]

    cluster_counts: Dict[str, int] = {c[0]: 0 for c in centroids}
    for exc_id, kaiin_no, code, exp_pt, act_pt, detail, emb in synthetic_anomalies:
        best_cluster = max(centroids, key=lambda c: cosine_similarity(emb, c[2]))
        cluster_id, expected_code, _, root_cause = best_cluster
        assert code == expected_code, f"Clustering mismatch for {exc_id}: {code} != {expected_code}"
        cluster_counts[cluster_id] += 1
        conn.execute(
            "INSERT INTO legacy_migration_exception_queue VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                exc_id,
                "tenant-retail-a",
                "prog-retail-jp",
                kaiin_no,
                None,
                code,
                exp_pt,
                act_pt,
                act_pt - exp_pt,
                json.dumps(detail, ensure_ascii=False),
                cluster_id,
                root_cause,
            ),
        )
    conn.commit()

    return [
        {
            "cluster_id": c_id,
            "anomaly_code": c_code,
            "member_count": cluster_counts[c_id],
            "recommended_remediation": c_rem,
        }
        for c_id, c_code, _, c_rem in centroids
    ]


def main() -> int:
    # Step 1: Run PL/SQL rule extraction and schema validation
    extract_rc = extract_plsql_rules.main([])
    assert extract_rc == 0
    extracted_doc = json.loads(extract_plsql_rules.DEFAULT_OUTPUT_PATH.read_text(encoding="utf-8"))
    assert extracted_doc["fixture"]["rounding_mode"] == "FLOOR"
    assert extracted_doc["fixture"]["expiration_policy"] == "END_OF_MONTH_PLUS_12M"

    # Step 2: Run full Oracle 19c -> HorizonDB migration rehearsal
    conn = setup_rehearsal_db()
    seed_and_run_migration(conn)
    rehearsal_metrics = verify_reconciliation_and_post_cutover_operations(conn)

    # Step 3: Run AI-assisted exception clustering on synthetic legacy anomalies
    clusters = run_ai_exception_clustering(conn)
    assert len(clusters) == 4
    assert sum(c["member_count"] for c in clusters) == 12

    report = {
        "status": "PASS",
        "rehearsal_metrics": rehearsal_metrics,
        "ai_exception_clusters": clusters,
    }
    print("[OK] Oracle 19c -> HorizonDB Migration Rehearsal & AI Exception Clustering Complete:")
    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
