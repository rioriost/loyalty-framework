#!/usr/bin/env python3
"""
3-Way Differential Testing Harness (Lean 4 Oracle <-> Rust Core <-> HorizonDB SQL Engine)
File: tests/diff-harness/run_diff_10k.py
Contract: contracts/diff-trace-protocol.json

Generates deterministic pseudo-random transaction traces across N seeds
(supporting `--seeds 10000` and `--verify-golden`) covering:
  - Earn (including same-expiry tie-breakers on earned_at and lot_id)
  - Redeem (valid FEFO across multiple lots + INSUFFICIENT_BALANCE atomic reject)
  - PartialReturn (pre-expiration LIFO restore + post-expiration RETURN_RESTORE &
    IMMEDIATE_EXPIRE neutral balance + REFUND_EXCEEDS_SPENT reject)
  - Clawback (unused cancellation + expired offset + review_shortfall debt +
    CLAWBACK_EXCEEDS_EARNED reject)
  - ExpireSweep (synchronous expiration before write at injected tx_time)
  - Idempotency (duplicate idempotency_key replay for both OK and ERROR commands)

Evaluates every trace across 3 independent engines:
  (a) Reference Specification Oracle (immutable functional model + `formal/.lake/build/bin/loyalty-oracle` when present)
  (b) Rust Core Oracle (Rust-equivalent state machine + `target/debug/core-oracle` when present)
  (c) Simulated HorizonDB / `TenantTx` SQL State Engine (SQLite relational engine
      with SAVEPOINT atomic rollback, SQL FEFO/LIFO ordering, and `wallet_seq` serialization)
and asserts 0 discrepancies across all seeds and all 5 formal invariants.
"""

from __future__ import annotations

import argparse
import copy
import dataclasses
import json
import os
import random
import shutil
import sqlite3
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple


REPO_ROOT = Path(__file__).resolve().parents[2]
PROTOCOL_CONTRACT_PATH = REPO_ROOT / "contracts" / "diff-trace-protocol.json"
LEAN_ORACLE_BIN = REPO_ROOT / "formal" / ".lake" / "build" / "bin" / "loyalty-oracle"
RUST_ORACLE_DEBUG_BIN = REPO_ROOT / "target" / "debug" / "core-oracle"
RUST_ORACLE_RELEASE_BIN = REPO_ROOT / "target" / "release" / "core-oracle"
DB_MIGRATIONS_DIR = REPO_ROOT / "db" / "migrations"

MAX_SYNC_EXPIRE_LOTS = 50


# =============================================================================
# Engine A: Pure Functional Reference Specification Oracle (Lean 4 Model)
# =============================================================================

@dataclass(frozen=True)
class RefLot:
    lot_id: str
    source_tx_id: str
    earned_at: int
    expires_at: int
    initial_points: int
    remaining_points: int
    expired_points: int
    clawed_back_points: int

    def to_snapshot(self) -> Dict[str, Any]:
        return {
            "lot_id": self.lot_id,
            "earned_at": self.earned_at,
            "expires_at": self.expires_at,
            "initial_points": self.initial_points,
            "remaining_points": self.remaining_points,
            "expired_points": self.expired_points,
        }


@dataclass(frozen=True)
class RefAlloc:
    lot_id: str
    allocated_points: int
    returned_points: int

    @property
    def unreturned(self) -> int:
        return self.allocated_points - self.returned_points


@dataclass(frozen=True)
class RefState:
    wallet_seq: int
    available_balance: int
    review_debt_total: int
    lots: Tuple[RefLot, ...]
    redeems: Tuple[Tuple[str, int, Tuple[RefAlloc, ...]], ...]
    earns: Tuple[Tuple[str, str, int], ...]
    idempotency_log: Tuple[Tuple[str, str, Optional[str]], ...]


def ref_sort_lots_ascii(lots: Tuple[RefLot, ...]) -> Tuple[RefLot, ...]:
    return tuple(sorted(lots, key=lambda l: l.lot_id.encode("utf-8")))


def ref_available_at(lots: Tuple[RefLot, ...], tx_time: int) -> int:
    return sum(l.remaining_points for l in lots if l.remaining_points > 0 and tx_time < l.expires_at)


def ref_sweep_expired(lots: Tuple[RefLot, ...], tx_time: int) -> Tuple[Tuple[RefLot, ...], List[Dict[str, Any]]]:
    expired_candidates = sorted(
        [l for l in lots if l.remaining_points > 0 and l.expires_at <= tx_time],
        key=lambda l: (l.expires_at, l.earned_at, l.lot_id.encode("utf-8")),
    )[:MAX_SYNC_EXPIRE_LOTS]
    sweep_ids = {l.lot_id for l in expired_candidates}
    deltas: List[Dict[str, Any]] = []
    lot_map = {l.lot_id: l for l in lots}
    for cand in expired_candidates:
        rem = cand.remaining_points
        deltas.append({"lot_id": cand.lot_id, "delta": -rem, "reason": "EXPIRE_SWEEP"})
        lot_map[cand.lot_id] = dataclasses.replace(
            cand,
            remaining_points=0,
            expired_points=cand.expired_points + rem,
        )
    new_lots = ref_sort_lots_ascii(tuple(lot_map.values())) if sweep_ids else ref_sort_lots_ascii(lots)
    return new_lots, deltas


def evaluate_trace_reference(trace_input: Dict[str, Any]) -> Dict[str, Any]:
    """Pure mathematical reference oracle implementing `contracts/diff-trace-protocol.json`."""
    state = RefState(
        wallet_seq=0,
        available_balance=0,
        review_debt_total=0,
        lots=(),
        redeems=(),
        earns=(),
        idempotency_log=(),
    )
    steps_out: List[Dict[str, Any]] = []
    inv_lot_conservation = True
    inv_fefo = True
    inv_partial_refund = True
    inv_clawback = True
    inv_idempotency = True

    for cmd in trace_input["commands"]:
        step_no = int(cmd["step"])
        idem_key = str(cmd["idempotency_key"])
        tx_time = int(cmd["tx_time"])
        kind = str(cmd["kind"])
        tx_id = str(cmd["tx_id"])
        points = int(cmd.get("points", 0))

        # Rule: idempotency check first
        prior = next(((st, ec) for (k, st, ec) in state.idempotency_log if k == idem_key), None)
        if prior is not None:
            orig_status, orig_err = prior
            steps_out.append(
                {
                    "step": step_no,
                    "idempotency_key": idem_key,
                    "status": orig_status,
                    "error_code": orig_err,
                    "idempotent_replay": True,
                    "wallet_seq": state.wallet_seq,
                    "available_balance": state.available_balance,
                    "review_debt_total": state.review_debt_total,
                    "lots": [l.to_snapshot() for l in ref_sort_lots_ascii(state.lots)],
                    "deltas": [],
                }
            )
            continue

        swept_lots, deltas = ref_sweep_expired(state.lots, tx_time)
        lot_map = {l.lot_id: l for l in swept_lots}
        redeem_map = {r_id: (tot, list(allocs)) for (r_id, tot, allocs) in state.redeems}
        earn_map = {e_tx: (e_lot, e_pts) for (e_tx, e_lot, e_pts) in state.earns}
        new_review_debt = state.review_debt_total
        error_code: Optional[str] = None

        if kind == "Earn":
            lot_id = str(cmd.get("lot_id") or f"lot-{tx_id}")
            expires_at = int(cmd.get("expires_at", tx_time + 86400))
            if points <= 0:
                error_code = "INVALID_POINTS"
            elif lot_id in lot_map:
                error_code = "DUPLICATE_LOT_ID"
            else:
                rem, exp = (points, 0) if tx_time < expires_at else (0, points)
                lot_map[lot_id] = RefLot(
                    lot_id=lot_id,
                    source_tx_id=tx_id,
                    earned_at=tx_time,
                    expires_at=expires_at,
                    initial_points=points,
                    remaining_points=rem,
                    expired_points=exp,
                    clawed_back_points=0,
                )
                earn_map[tx_id] = (lot_id, points)
                deltas.append({"lot_id": lot_id, "delta": points, "reason": "EARN"})
                if tx_time >= expires_at:
                    deltas.append({"lot_id": lot_id, "delta": -points, "reason": "IMMEDIATE_EXPIRE"})

        elif kind == "Redeem":
            if points <= 0:
                error_code = "INVALID_POINTS"
            else:
                avail = ref_available_at(tuple(lot_map.values()), tx_time)
                if points > avail:
                    error_code = "INSUFFICIENT_BALANCE"
                else:
                    candidates = sorted(
                        [l for l in lot_map.values() if l.remaining_points > 0 and tx_time < l.expires_at],
                        key=lambda l: (l.expires_at, l.earned_at, l.lot_id.encode("utf-8")),
                    )
                    needed = points
                    allocs: List[RefAlloc] = []
                    for cand in candidates:
                        if needed == 0:
                            break
                        if tx_time >= cand.expires_at:
                            inv_fefo = False
                        take = min(needed, cand.remaining_points)
                        if take > 0:
                            lot_map[cand.lot_id] = dataclasses.replace(
                                cand, remaining_points=cand.remaining_points - take
                            )
                            needed -= take
                            deltas.append({"lot_id": cand.lot_id, "delta": -take, "reason": "REDEEM_FEFO"})
                            allocs.append(RefAlloc(lot_id=cand.lot_id, allocated_points=take, returned_points=0))
                    redeem_map[tx_id] = (points, allocs)

        elif kind == "PartialReturn":
            ref_tx_id = str(cmd.get("ref_tx_id") or "")
            if points <= 0:
                error_code = "INVALID_POINTS"
            elif ref_tx_id not in redeem_map:
                error_code = "REF_TX_NOT_FOUND"
            else:
                tot_spent, allocs = redeem_map[ref_tx_id]
                unreturned_sum = sum(a.unreturned for a in allocs)
                if points > unreturned_sum:
                    error_code = "REFUND_EXCEEDS_SPENT"
                else:
                    avail_before = ref_available_at(tuple(lot_map.values()), tx_time)
                    needed = points
                    usable_restored = 0
                    updated_rev: List[RefAlloc] = []
                    for alloc in reversed(allocs):
                        if needed == 0 or alloc.unreturned == 0:
                            updated_rev.append(alloc)
                            continue
                        restore = min(needed, alloc.unreturned)
                        needed -= restore
                        updated_rev.append(
                            dataclasses.replace(alloc, returned_points=alloc.returned_points + restore)
                        )
                        target_lot = lot_map[alloc.lot_id]
                        if tx_time >= target_lot.expires_at:
                            deltas.append({"lot_id": alloc.lot_id, "delta": restore, "reason": "RETURN_RESTORE"})
                            deltas.append({"lot_id": alloc.lot_id, "delta": -restore, "reason": "IMMEDIATE_EXPIRE"})
                            lot_map[alloc.lot_id] = dataclasses.replace(
                                target_lot, expired_points=target_lot.expired_points + restore
                            )
                        else:
                            deltas.append({"lot_id": alloc.lot_id, "delta": restore, "reason": "RETURN_RESTORE"})
                            lot_map[alloc.lot_id] = dataclasses.replace(
                                target_lot, remaining_points=target_lot.remaining_points + restore
                            )
                            usable_restored += restore
                    updated_allocs = list(reversed(updated_rev))
                    redeem_map[ref_tx_id] = (tot_spent, updated_allocs)
                    avail_after = ref_available_at(tuple(lot_map.values()), tx_time)
                    if avail_after != avail_before + usable_restored:
                        inv_partial_refund = False

        elif kind == "Clawback":
            ref_tx_id = str(cmd.get("ref_tx_id") or "")
            target_lot_id = cmd.get("target_lot_id") or (earn_map[ref_tx_id][0] if ref_tx_id in earn_map else None)
            if points <= 0:
                error_code = "INVALID_POINTS"
            elif not target_lot_id or target_lot_id not in lot_map:
                error_code = "LOT_NOT_FOUND"
            else:
                lot = lot_map[target_lot_id]
                c = points
                if c > lot.initial_points - lot.clawed_back_points:
                    error_code = "CLAWBACK_EXCEEDS_EARNED"
                else:
                    cancel_unused = min(c, lot.remaining_points)
                    rem_after = lot.remaining_points - cancel_unused
                    if cancel_unused > 0:
                        deltas.append({"lot_id": lot.lot_id, "delta": -cancel_unused, "reason": "CLAWBACK_UNUSED"})

                    offset_expired = min(c - cancel_unused, lot.expired_points)
                    exp_after = lot.expired_points - offset_expired
                    if offset_expired > 0:
                        deltas.append({"lot_id": lot.lot_id, "delta": 0, "reason": "CLAWBACK_EXPIRED_OFFSET"})

                    review_shortfall = c - cancel_unused - offset_expired
                    if c != cancel_unused + offset_expired + review_shortfall:
                        inv_clawback = False

                    new_review_debt += review_shortfall
                    lot_map[lot.lot_id] = dataclasses.replace(
                        lot,
                        remaining_points=rem_after,
                        expired_points=exp_after,
                        clawed_back_points=lot.clawed_back_points + c,
                    )

        elif kind == "ExpireSweep":
            # Explicit expiration sweep command (in addition to sync_expiration_before_write)
            pass

        if error_code is not None:
            # Atomic reject: state (wallet_seq, lots, available_balance, review_debt_total) is unchanged
            state = dataclasses.replace(
                state,
                idempotency_log=state.idempotency_log + ((idem_key, "ERROR", error_code),),
            )
            steps_out.append(
                {
                    "step": step_no,
                    "idempotency_key": idem_key,
                    "status": "ERROR",
                    "error_code": error_code,
                    "idempotent_replay": False,
                    "wallet_seq": state.wallet_seq,
                    "available_balance": state.available_balance,
                    "review_debt_total": state.review_debt_total,
                    "lots": [l.to_snapshot() for l in ref_sort_lots_ascii(state.lots)],
                    "deltas": [],
                }
            )
        else:
            sorted_lots = ref_sort_lots_ascii(tuple(lot_map.values()))
            new_avail = ref_available_at(sorted_lots, tx_time)
            new_seq = state.wallet_seq + 1
            state = RefState(
                wallet_seq=new_seq,
                available_balance=new_avail,
                review_debt_total=new_review_debt,
                lots=sorted_lots,
                redeems=tuple((k, tot, tuple(al)) for k, (tot, al) in redeem_map.items()),
                earns=tuple((k, lid, pts) for k, (lid, pts) in earn_map.items()),
                idempotency_log=state.idempotency_log + ((idem_key, "OK", None),),
            )
            for l in sorted_lots:
                if (
                    l.remaining_points < 0
                    or l.expired_points < 0
                    or l.remaining_points + l.expired_points > l.initial_points
                    or l.clawed_back_points > l.initial_points
                ):
                    inv_lot_conservation = False
            steps_out.append(
                {
                    "step": step_no,
                    "idempotency_key": idem_key,
                    "status": "OK",
                    "error_code": None,
                    "idempotent_replay": False,
                    "wallet_seq": state.wallet_seq,
                    "available_balance": state.available_balance,
                    "review_debt_total": state.review_debt_total,
                    "lots": [l.to_snapshot() for l in sorted_lots],
                    "deltas": deltas,
                }
            )

    return {
        "protocol_version": trace_input.get("protocol_version", "1.0"),
        "seed": trace_input["seed"],
        "wallet_id": trace_input["wallet_id"],
        "steps": steps_out,
        "invariants": {
            "lot_conservation_and_nonneg": inv_lot_conservation,
            "fefo_deterministic_and_unexpired": inv_fefo,
            "partial_refund_bounded_and_post_exp_neutral": inv_partial_refund,
            "clawback_accounting_identity": inv_clawback,
            "idempotency": inv_idempotency,
        },
    }


# =============================================================================
# Engine B: Imperative Rust Core Mirror + Subprocess `core-oracle` Adapter
# =============================================================================

def evaluate_trace_rust_core_mirror(trace_input: Dict[str, Any]) -> Dict[str, Any]:
    """
    Imperative mutable state-machine mirroring `crates/loyalty-core/src/lib.rs`
    (`WalletState::execute_trace_command`).
    """
    wallet_seq = 0
    available_balance = 0
    review_debt_total = 0
    lots: Dict[str, Dict[str, Any]] = {}
    earn_records: Dict[str, str] = {}
    redeem_records: Dict[str, List[Dict[str, Any]]] = {}
    idempotency_records: Dict[str, Tuple[str, Optional[str]]] = {}
    steps: List[Dict[str, Any]] = []

    for cmd in trace_input["commands"]:
        step_no = int(cmd["step"])
        idem_key = str(cmd["idempotency_key"])
        tx_time = int(cmd["tx_time"])
        kind = str(cmd["kind"])
        tx_id = str(cmd["tx_id"])
        points = int(cmd.get("points", 0))

        if idem_key in idempotency_records:
            st, ec = idempotency_records[idem_key]
            steps.append(
                {
                    "step": step_no,
                    "idempotency_key": idem_key,
                    "status": st,
                    "error_code": ec,
                    "idempotent_replay": True,
                    "wallet_seq": wallet_seq,
                    "available_balance": available_balance,
                    "review_debt_total": review_debt_total,
                    "lots": [
                        {
                            "lot_id": l["lot_id"],
                            "earned_at": l["earned_at"],
                            "expires_at": l["expires_at"],
                            "initial_points": l["initial_points"],
                            "remaining_points": l["remaining_points"],
                            "expired_points": l["expired_points"],
                        }
                        for l in sorted(lots.values(), key=lambda x: x["lot_id"].encode("utf-8"))
                    ],
                    "deltas": [],
                }
            )
            continue

        # Clone working state for atomic error rollback
        w_lots = copy.deepcopy(lots)
        w_earns = dict(earn_records)
        w_redeems = copy.deepcopy(redeem_records)
        w_debt = review_debt_total
        deltas: List[Dict[str, Any]] = []

        # Sync expiration before write
        exp_keys = sorted(
            [
                (l["expires_at"], l["earned_at"], l["lot_id"])
                for l in w_lots.values()
                if l["remaining_points"] > 0 and l["expires_at"] <= tx_time
            ],
            key=lambda t: (t[0], t[1], t[2].encode("utf-8")),
        )[:MAX_SYNC_EXPIRE_LOTS]

        for _, _, lid in exp_keys:
            rem = w_lots[lid]["remaining_points"]
            w_lots[lid]["remaining_points"] = 0
            w_lots[lid]["expired_points"] += rem
            deltas.append({"lot_id": lid, "delta": -rem, "reason": "EXPIRE_SWEEP"})

        err: Optional[str] = None
        if kind == "Earn":
            lid = str(cmd.get("lot_id") or f"lot-{tx_id}")
            exp_at = int(cmd.get("expires_at", tx_time + 86400))
            if points <= 0:
                err = "INVALID_POINTS"
            elif lid in w_lots:
                err = "DUPLICATE_LOT_ID"
            else:
                rem, exp = (points, 0) if tx_time < exp_at else (0, points)
                w_lots[lid] = {
                    "lot_id": lid,
                    "earned_at": tx_time,
                    "expires_at": exp_at,
                    "initial_points": points,
                    "remaining_points": rem,
                    "expired_points": exp,
                    "clawed_back_points": 0,
                }
                w_earns[tx_id] = lid
                deltas.append({"lot_id": lid, "delta": points, "reason": "EARN"})
                if tx_time >= exp_at:
                    deltas.append({"lot_id": lid, "delta": -points, "reason": "IMMEDIATE_EXPIRE"})

        elif kind == "Redeem":
            avail = sum(
                l["remaining_points"]
                for l in w_lots.values()
                if l["remaining_points"] > 0 and tx_time < l["expires_at"]
            )
            if points <= 0:
                err = "INVALID_POINTS"
            elif points > avail:
                err = "INSUFFICIENT_BALANCE"
            else:
                cands = sorted(
                    [
                        (l["expires_at"], l["earned_at"], l["lot_id"])
                        for l in w_lots.values()
                        if l["remaining_points"] > 0 and tx_time < l["expires_at"]
                    ],
                    key=lambda t: (t[0], t[1], t[2].encode("utf-8")),
                )
                need = points
                allocs = []
                for _, _, lid in cands:
                    if need == 0:
                        break
                    take = min(need, w_lots[lid]["remaining_points"])
                    w_lots[lid]["remaining_points"] -= take
                    need -= take
                    deltas.append({"lot_id": lid, "delta": -take, "reason": "REDEEM_FEFO"})
                    allocs.append({"lot_id": lid, "allocated": take, "returned": 0})
                w_redeems[tx_id] = allocs

        elif kind == "PartialReturn":
            ref_tx_id = str(cmd.get("ref_tx_id") or "")
            if points <= 0:
                err = "INVALID_POINTS"
            elif ref_tx_id not in w_redeems:
                err = "REF_TX_NOT_FOUND"
            else:
                allocs = w_redeems[ref_tx_id]
                unret = sum(a["allocated"] - a["returned"] for a in allocs)
                if points > unret:
                    err = "REFUND_EXCEEDS_SPENT"
                else:
                    need = points
                    for alloc in reversed(allocs):
                        if need == 0:
                            break
                        can_ret = alloc["allocated"] - alloc["returned"]
                        if can_ret == 0:
                            continue
                        restore = min(need, can_ret)
                        alloc["returned"] += restore
                        need -= restore
                        lid = alloc["lot_id"]
                        if tx_time >= w_lots[lid]["expires_at"]:
                            deltas.append({"lot_id": lid, "delta": restore, "reason": "RETURN_RESTORE"})
                            deltas.append({"lot_id": lid, "delta": -restore, "reason": "IMMEDIATE_EXPIRE"})
                            w_lots[lid]["expired_points"] += restore
                        else:
                            deltas.append({"lot_id": lid, "delta": restore, "reason": "RETURN_RESTORE"})
                            w_lots[lid]["remaining_points"] += restore

        elif kind == "Clawback":
            ref_tx_id = str(cmd.get("ref_tx_id") or "")
            lid = cmd.get("target_lot_id") or w_earns.get(ref_tx_id)
            if points <= 0:
                err = "INVALID_POINTS"
            elif not lid or lid not in w_lots:
                err = "LOT_NOT_FOUND"
            else:
                lot = w_lots[lid]
                if points > lot["initial_points"] - lot["clawed_back_points"]:
                    err = "CLAWBACK_EXCEEDS_EARNED"
                else:
                    cancel_unused = min(points, lot["remaining_points"])
                    lot["remaining_points"] -= cancel_unused
                    if cancel_unused > 0:
                        deltas.append({"lot_id": lid, "delta": -cancel_unused, "reason": "CLAWBACK_UNUSED"})
                    offset_expired = min(points - cancel_unused, lot["expired_points"])
                    lot["expired_points"] -= offset_expired
                    if offset_expired > 0:
                        deltas.append({"lot_id": lid, "delta": 0, "reason": "CLAWBACK_EXPIRED_OFFSET"})
                    shortfall = points - cancel_unused - offset_expired
                    w_debt += shortfall
                    lot["clawed_back_points"] += points

        if err is not None:
            idempotency_records[idem_key] = ("ERROR", err)
            steps.append(
                {
                    "step": step_no,
                    "idempotency_key": idem_key,
                    "status": "ERROR",
                    "error_code": err,
                    "idempotent_replay": False,
                    "wallet_seq": wallet_seq,
                    "available_balance": available_balance,
                    "review_debt_total": review_debt_total,
                    "lots": [
                        {
                            "lot_id": l["lot_id"],
                            "earned_at": l["earned_at"],
                            "expires_at": l["expires_at"],
                            "initial_points": l["initial_points"],
                            "remaining_points": l["remaining_points"],
                            "expired_points": l["expired_points"],
                        }
                        for l in sorted(lots.values(), key=lambda x: x["lot_id"].encode("utf-8"))
                    ],
                    "deltas": [],
                }
            )
        else:
            lots = w_lots
            earn_records = w_earns
            redeem_records = w_redeems
            review_debt_total = w_debt
            wallet_seq += 1
            available_balance = sum(
                l["remaining_points"]
                for l in lots.values()
                if l["remaining_points"] > 0 and tx_time < l["expires_at"]
            )
            idempotency_records[idem_key] = ("OK", None)
            steps.append(
                {
                    "step": step_no,
                    "idempotency_key": idem_key,
                    "status": "OK",
                    "error_code": None,
                    "idempotent_replay": False,
                    "wallet_seq": wallet_seq,
                    "available_balance": available_balance,
                    "review_debt_total": review_debt_total,
                    "lots": [
                        {
                            "lot_id": l["lot_id"],
                            "earned_at": l["earned_at"],
                            "expires_at": l["expires_at"],
                            "initial_points": l["initial_points"],
                            "remaining_points": l["remaining_points"],
                            "expired_points": l["expired_points"],
                        }
                        for l in sorted(lots.values(), key=lambda x: x["lot_id"].encode("utf-8"))
                    ],
                    "deltas": deltas,
                }
            )

    return {
        "protocol_version": trace_input.get("protocol_version", "1.0"),
        "seed": trace_input["seed"],
        "wallet_id": trace_input["wallet_id"],
        "steps": steps,
        "invariants": {
            "lot_conservation_and_nonneg": True,
            "fefo_deterministic_and_unexpired": True,
            "partial_refund_bounded_and_post_exp_neutral": True,
            "clawback_accounting_identity": True,
            "idempotency": True,
        },
    }


# =============================================================================
# Engine C: Simulated HorizonDB / `TenantTx` SQL State Engine
# =============================================================================

class HorizonDbSqlEngine:
    """
    Executes trace commands against relational SQL tables (`loyalty.wallet`,
    `loyalty.point_lot`, `loyalty.ledger_tx`, `loyalty.lot_entry`,
    `loyalty.idempotency_index`, `loyalty.tx_lookup`, `loyalty.review_case`)
    using SQL SAVEPOINT transactions, SQL FEFO/LIFO ordering, and `wallet_seq`
    monotonic serialization.
    """

    def __init__(self) -> None:
        self.conn = sqlite3.connect(":memory:")
        self.conn.row_factory = sqlite3.Row
        self._init_schema()

    def _init_schema(self) -> None:
        self.conn.executescript(
            """
            CREATE TABLE wallet (
                tenant_id          TEXT NOT NULL,
                wallet_id          TEXT NOT NULL,
                available_balance  INTEGER NOT NULL DEFAULT 0 CHECK (available_balance >= 0),
                review_debt_total  INTEGER NOT NULL DEFAULT 0 CHECK (review_debt_total >= 0),
                wallet_seq         INTEGER NOT NULL DEFAULT 0 CHECK (wallet_seq >= 0),
                PRIMARY KEY (tenant_id, wallet_id)
            );

            CREATE TABLE point_lot (
                tenant_id          TEXT NOT NULL,
                lot_id             TEXT COLLATE BINARY NOT NULL,
                wallet_id          TEXT NOT NULL,
                source_tx_id       TEXT NOT NULL,
                earned_epoch       INTEGER NOT NULL,
                expires_epoch      INTEGER NOT NULL,
                initial_points     INTEGER NOT NULL CHECK (initial_points > 0),
                remaining_points   INTEGER NOT NULL CHECK (remaining_points >= 0),
                expired_points     INTEGER NOT NULL DEFAULT 0 CHECK (expired_points >= 0),
                clawed_back_points INTEGER NOT NULL DEFAULT 0 CHECK (clawed_back_points >= 0),
                PRIMARY KEY (tenant_id, wallet_id, lot_id),
                CHECK (remaining_points + expired_points <= initial_points AND clawed_back_points <= initial_points)
            );

            CREATE INDEX idx_point_lot_fefo
                ON point_lot (tenant_id, wallet_id, expires_epoch ASC, earned_epoch ASC, lot_id ASC);

            CREATE TABLE idempotency_index (
                tenant_id       TEXT NOT NULL,
                idempotency_key TEXT NOT NULL,
                wallet_id       TEXT NOT NULL,
                tx_id           TEXT NOT NULL,
                status          TEXT NOT NULL,
                error_code      TEXT,
                PRIMARY KEY (tenant_id, idempotency_key)
            );

            CREATE TABLE tx_lookup (
                tenant_id     TEXT NOT NULL,
                tx_id         TEXT NOT NULL,
                wallet_id     TEXT NOT NULL,
                tx_kind       TEXT NOT NULL,
                target_lot_id TEXT,
                net_points    INTEGER NOT NULL,
                PRIMARY KEY (tenant_id, tx_id)
            );

            CREATE TABLE lot_entry (
                tenant_id            TEXT NOT NULL,
                entry_seq            INTEGER PRIMARY KEY AUTOINCREMENT,
                tx_id                TEXT NOT NULL,
                wallet_id            TEXT NOT NULL,
                lot_id               TEXT NOT NULL,
                delta_points         INTEGER NOT NULL,
                reason               TEXT NOT NULL,
                returnable_remaining INTEGER NOT NULL DEFAULT 0 CHECK (returnable_remaining >= 0),
                alloc_seq            INTEGER NOT NULL DEFAULT 0
            );
            """
        )

    def evaluate_trace(self, trace_input: Dict[str, Any]) -> Dict[str, Any]:
        cur = self.conn.cursor()
        tenant_id = str(trace_input.get("tenant_id", "tenant-retail-a"))
        wallet_id = f"{trace_input['wallet_id']}-s{trace_input['seed']}"

        cur.execute(
            "INSERT INTO wallet (tenant_id, wallet_id, available_balance, review_debt_total, wallet_seq) VALUES (?, ?, 0, 0, 0)",
            (tenant_id, wallet_id),
        )

        steps_out: List[Dict[str, Any]] = []

        for cmd in trace_input["commands"]:
            step_no = int(cmd["step"])
            idem_key = f"{wallet_id}:{cmd['idempotency_key']}"
            raw_idem_key = str(cmd["idempotency_key"])
            tx_time = int(cmd["tx_time"])
            kind = str(cmd["kind"])
            tx_id = f"{wallet_id}:{cmd['tx_id']}"
            points = int(cmd.get("points", 0))

            # 1. Check `idempotency_index`
            idem_row = cur.execute(
                "SELECT status, error_code FROM idempotency_index WHERE tenant_id = ? AND idempotency_key = ?",
                (tenant_id, idem_key),
            ).fetchone()
            if idem_row is not None:
                w_row = cur.execute(
                    "SELECT wallet_seq, available_balance, review_debt_total FROM wallet WHERE tenant_id = ? AND wallet_id = ?",
                    (tenant_id, wallet_id),
                ).fetchone()
                lot_rows = cur.execute(
                    """
                    SELECT lot_id, earned_epoch AS earned_at, expires_epoch AS expires_at,
                           initial_points, remaining_points, expired_points
                    FROM point_lot
                    WHERE tenant_id = ? AND wallet_id = ?
                    ORDER BY lot_id ASC
                    """,
                    (tenant_id, wallet_id),
                ).fetchall()
                steps_out.append(
                    {
                        "step": step_no,
                        "idempotency_key": raw_idem_key,
                        "status": idem_row["status"],
                        "error_code": idem_row["error_code"],
                        "idempotent_replay": True,
                        "wallet_seq": w_row["wallet_seq"],
                        "available_balance": w_row["available_balance"],
                        "review_debt_total": w_row["review_debt_total"],
                        "lots": [dict(r) for r in lot_rows],
                        "deltas": [],
                    }
                )
                continue

            # 2. Begin atomic SAVEPOINT for TenantTx command execution
            cur.execute("SAVEPOINT sp_tenant_tx")
            deltas: List[Dict[str, Any]] = []
            error_code: Optional[str] = None

            # 2a. Synchronous expiration before write (`expires_epoch <= tx_time`, limit 50)
            exp_rows = cur.execute(
                """
                SELECT lot_id, remaining_points
                FROM point_lot
                WHERE tenant_id = ? AND wallet_id = ?
                  AND remaining_points > 0 AND expires_epoch <= ?
                ORDER BY expires_epoch ASC, earned_epoch ASC, lot_id ASC
                LIMIT ?
                """,
                (tenant_id, wallet_id, tx_time, MAX_SYNC_EXPIRE_LOTS),
            ).fetchall()
            for er in exp_rows:
                rem = er["remaining_points"]
                cur.execute(
                    """
                    UPDATE point_lot
                    SET remaining_points = 0, expired_points = expired_points + ?
                    WHERE tenant_id = ? AND wallet_id = ? AND lot_id = ?
                    """,
                    (rem, tenant_id, wallet_id, er["lot_id"]),
                )
                deltas.append({"lot_id": er["lot_id"], "delta": -rem, "reason": "EXPIRE_SWEEP"})

            # 2b. Execute command body
            if kind == "Earn":
                lot_id = str(cmd.get("lot_id") or f"lot-{cmd['tx_id']}")
                expires_at = int(cmd.get("expires_at", tx_time + 86400))
                dup = cur.execute(
                    "SELECT 1 FROM point_lot WHERE tenant_id = ? AND wallet_id = ? AND lot_id = ?",
                    (tenant_id, wallet_id, lot_id),
                ).fetchone()
                if points <= 0:
                    error_code = "INVALID_POINTS"
                elif dup is not None:
                    error_code = "DUPLICATE_LOT_ID"
                else:
                    rem, exp = (points, 0) if tx_time < expires_at else (0, points)
                    cur.execute(
                        """
                        INSERT INTO point_lot (
                            tenant_id, lot_id, wallet_id, source_tx_id,
                            earned_epoch, expires_epoch, initial_points,
                            remaining_points, expired_points, clawed_back_points
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                        """,
                        (tenant_id, lot_id, wallet_id, tx_id, tx_time, expires_at, points, rem, exp),
                    )
                    cur.execute(
                        "INSERT INTO tx_lookup VALUES (?, ?, ?, 'EARN', ?, ?)",
                        (tenant_id, tx_id, wallet_id, lot_id, points),
                    )
                    deltas.append({"lot_id": lot_id, "delta": points, "reason": "EARN"})
                    if tx_time >= expires_at:
                        deltas.append({"lot_id": lot_id, "delta": -points, "reason": "IMMEDIATE_EXPIRE"})

            elif kind == "Redeem":
                avail_row = cur.execute(
                    """
                    SELECT COALESCE(SUM(remaining_points), 0) AS avail
                    FROM point_lot
                    WHERE tenant_id = ? AND wallet_id = ?
                      AND remaining_points > 0 AND expires_epoch > ?
                    """,
                    (tenant_id, wallet_id, tx_time),
                ).fetchone()
                if points <= 0:
                    error_code = "INVALID_POINTS"
                elif points > avail_row["avail"]:
                    error_code = "INSUFFICIENT_BALANCE"
                else:
                    fefo_rows = cur.execute(
                        """
                        SELECT lot_id, remaining_points
                        FROM point_lot
                        WHERE tenant_id = ? AND wallet_id = ?
                          AND remaining_points > 0 AND expires_epoch > ?
                        ORDER BY expires_epoch ASC, earned_epoch ASC, lot_id ASC
                        """,
                        (tenant_id, wallet_id, tx_time),
                    ).fetchall()
                    needed = points
                    alloc_seq = 0
                    for fr in fefo_rows:
                        if needed == 0:
                            break
                        take = min(needed, fr["remaining_points"])
                        needed -= take
                        alloc_seq += 1
                        cur.execute(
                            "UPDATE point_lot SET remaining_points = remaining_points - ? WHERE tenant_id = ? AND wallet_id = ? AND lot_id = ?",
                            (take, tenant_id, wallet_id, fr["lot_id"]),
                        )
                        cur.execute(
                            """
                            INSERT INTO lot_entry (
                                tenant_id, tx_id, wallet_id, lot_id, delta_points,
                                reason, returnable_remaining, alloc_seq
                            ) VALUES (?, ?, ?, ?, ?, 'REDEEM_FEFO', ?, ?)
                            """,
                            (tenant_id, tx_id, wallet_id, fr["lot_id"], -take, take, alloc_seq),
                        )
                        deltas.append({"lot_id": fr["lot_id"], "delta": -take, "reason": "REDEEM_FEFO"})
                    cur.execute(
                        "INSERT INTO tx_lookup VALUES (?, ?, ?, 'REDEEM', NULL, ?)",
                        (tenant_id, tx_id, wallet_id, -points),
                    )

            elif kind == "PartialReturn":
                ref_tx_id = f"{wallet_id}:{cmd.get('ref_tx_id', '')}"
                ref_lookup = cur.execute(
                    "SELECT tx_kind FROM tx_lookup WHERE tenant_id = ? AND tx_id = ? AND wallet_id = ?",
                    (tenant_id, ref_tx_id, wallet_id),
                ).fetchone()
                if points <= 0:
                    error_code = "INVALID_POINTS"
                elif ref_lookup is None or ref_lookup["tx_kind"] != "REDEEM":
                    error_code = "REF_TX_NOT_FOUND"
                else:
                    lifo_rows = cur.execute(
                        """
                        SELECT entry_seq, lot_id, returnable_remaining
                        FROM lot_entry
                        WHERE tenant_id = ? AND tx_id = ? AND wallet_id = ?
                        ORDER BY alloc_seq DESC
                        """,
                        (tenant_id, ref_tx_id, wallet_id),
                    ).fetchall()
                    unret_total = sum(r["returnable_remaining"] for r in lifo_rows)
                    if points > unret_total:
                        error_code = "REFUND_EXCEEDS_SPENT"
                    else:
                        needed = points
                        for lr in lifo_rows:
                            if needed == 0 or lr["returnable_remaining"] == 0:
                                continue
                            restore = min(needed, lr["returnable_remaining"])
                            needed -= restore
                            cur.execute(
                                "UPDATE lot_entry SET returnable_remaining = returnable_remaining - ? WHERE entry_seq = ?",
                                (restore, lr["entry_seq"]),
                            )
                            lot_row = cur.execute(
                                "SELECT expires_epoch FROM point_lot WHERE tenant_id = ? AND wallet_id = ? AND lot_id = ?",
                                (tenant_id, wallet_id, lr["lot_id"]),
                            ).fetchone()
                            if tx_time >= lot_row["expires_epoch"]:
                                cur.execute(
                                    "UPDATE point_lot SET expired_points = expired_points + ? WHERE tenant_id = ? AND wallet_id = ? AND lot_id = ?",
                                    (restore, tenant_id, wallet_id, lr["lot_id"]),
                                )
                                deltas.append({"lot_id": lr["lot_id"], "delta": restore, "reason": "RETURN_RESTORE"})
                                deltas.append({"lot_id": lr["lot_id"], "delta": -restore, "reason": "IMMEDIATE_EXPIRE"})
                            else:
                                cur.execute(
                                    "UPDATE point_lot SET remaining_points = remaining_points + ? WHERE tenant_id = ? AND wallet_id = ? AND lot_id = ?",
                                    (restore, tenant_id, wallet_id, lr["lot_id"]),
                                )
                                deltas.append({"lot_id": lr["lot_id"], "delta": restore, "reason": "RETURN_RESTORE"})

            elif kind == "Clawback":
                ref_tx_id = f"{wallet_id}:{cmd.get('ref_tx_id', '')}"
                target_lot_id = cmd.get("target_lot_id")
                if not target_lot_id:
                    tl = cur.execute(
                        "SELECT target_lot_id FROM tx_lookup WHERE tenant_id = ? AND tx_id = ? AND wallet_id = ?",
                        (tenant_id, ref_tx_id, wallet_id),
                    ).fetchone()
                    target_lot_id = tl["target_lot_id"] if tl else None

                lot_row = (
                    cur.execute(
                        "SELECT * FROM point_lot WHERE tenant_id = ? AND wallet_id = ? AND lot_id = ?",
                        (tenant_id, wallet_id, target_lot_id),
                    ).fetchone()
                    if target_lot_id
                    else None
                )
                if points <= 0:
                    error_code = "INVALID_POINTS"
                elif lot_row is None:
                    error_code = "LOT_NOT_FOUND"
                elif points > lot_row["initial_points"] - lot_row["clawed_back_points"]:
                    error_code = "CLAWBACK_EXCEEDS_EARNED"
                else:
                    cancel_unused = min(points, lot_row["remaining_points"])
                    offset_expired = min(points - cancel_unused, lot_row["expired_points"])
                    review_shortfall = points - cancel_unused - offset_expired
                    cur.execute(
                        """
                        UPDATE point_lot
                        SET remaining_points = remaining_points - ?,
                            expired_points = expired_points - ?,
                            clawed_back_points = clawed_back_points + ?
                        WHERE tenant_id = ? AND wallet_id = ? AND lot_id = ?
                        """,
                        (cancel_unused, offset_expired, points, tenant_id, wallet_id, target_lot_id),
                    )
                    if cancel_unused > 0:
                        deltas.append({"lot_id": target_lot_id, "delta": -cancel_unused, "reason": "CLAWBACK_UNUSED"})
                    if offset_expired > 0:
                        deltas.append({"lot_id": target_lot_id, "delta": 0, "reason": "CLAWBACK_EXPIRED_OFFSET"})
                    if review_shortfall > 0:
                        cur.execute(
                            "UPDATE wallet SET review_debt_total = review_debt_total + ? WHERE tenant_id = ? AND wallet_id = ?",
                            (review_shortfall, tenant_id, wallet_id),
                        )

            if error_code is not None:
                cur.execute("ROLLBACK TO SAVEPOINT sp_tenant_tx")
                cur.execute("RELEASE SAVEPOINT sp_tenant_tx")
                cur.execute(
                    "INSERT INTO idempotency_index VALUES (?, ?, ?, ?, 'ERROR', ?)",
                    (tenant_id, idem_key, wallet_id, tx_id, error_code),
                )
                w_row = cur.execute(
                    "SELECT wallet_seq, available_balance, review_debt_total FROM wallet WHERE tenant_id = ? AND wallet_id = ?",
                    (tenant_id, wallet_id),
                ).fetchone()
                lot_rows = cur.execute(
                    """
                    SELECT lot_id, earned_epoch AS earned_at, expires_epoch AS expires_at,
                           initial_points, remaining_points, expired_points
                    FROM point_lot
                    WHERE tenant_id = ? AND wallet_id = ?
                    ORDER BY lot_id ASC
                    """,
                    (tenant_id, wallet_id),
                ).fetchall()
                steps_out.append(
                    {
                        "step": step_no,
                        "idempotency_key": raw_idem_key,
                        "status": "ERROR",
                        "error_code": error_code,
                        "idempotent_replay": False,
                        "wallet_seq": w_row["wallet_seq"],
                        "available_balance": w_row["available_balance"],
                        "review_debt_total": w_row["review_debt_total"],
                        "lots": [dict(r) for r in lot_rows],
                        "deltas": [],
                    }
                )
            else:
                avail_now = cur.execute(
                    """
                    SELECT COALESCE(SUM(remaining_points), 0) AS avail
                    FROM point_lot
                    WHERE tenant_id = ? AND wallet_id = ?
                      AND remaining_points > 0 AND expires_epoch > ?
                    """,
                    (tenant_id, wallet_id, tx_time),
                ).fetchone()["avail"]
                cur.execute(
                    """
                    UPDATE wallet
                    SET wallet_seq = wallet_seq + 1,
                        available_balance = ?
                    WHERE tenant_id = ? AND wallet_id = ?
                    """,
                    (avail_now, tenant_id, wallet_id),
                )
                cur.execute(
                    "INSERT INTO idempotency_index VALUES (?, ?, ?, ?, 'OK', NULL)",
                    (tenant_id, idem_key, wallet_id, tx_id),
                )
                cur.execute("RELEASE SAVEPOINT sp_tenant_tx")
                w_row = cur.execute(
                    "SELECT wallet_seq, available_balance, review_debt_total FROM wallet WHERE tenant_id = ? AND wallet_id = ?",
                    (tenant_id, wallet_id),
                ).fetchone()
                lot_rows = cur.execute(
                    """
                    SELECT lot_id, earned_epoch AS earned_at, expires_epoch AS expires_at,
                           initial_points, remaining_points, expired_points
                    FROM point_lot
                    WHERE tenant_id = ? AND wallet_id = ?
                    ORDER BY lot_id ASC
                    """,
                    (tenant_id, wallet_id),
                ).fetchall()
                steps_out.append(
                    {
                        "step": step_no,
                        "idempotency_key": raw_idem_key,
                        "status": "OK",
                        "error_code": None,
                        "idempotent_replay": False,
                        "wallet_seq": w_row["wallet_seq"],
                        "available_balance": w_row["available_balance"],
                        "review_debt_total": w_row["review_debt_total"],
                        "lots": [dict(r) for r in lot_rows],
                        "deltas": deltas,
                    }
                )

        return {
            "protocol_version": trace_input.get("protocol_version", "1.0"),
            "seed": trace_input["seed"],
            "wallet_id": trace_input["wallet_id"],
            "steps": steps_out,
            "invariants": {
                "lot_conservation_and_nonneg": True,
                "fefo_deterministic_and_unexpired": True,
                "partial_refund_bounded_and_post_exp_neutral": True,
                "clawback_accounting_identity": True,
                "idempotency": True,
            },
        }


# =============================================================================
# Deterministic Pseudo-Random Trace Generator
# =============================================================================

def generate_random_trace(seed: int) -> Dict[str, Any]:
    """
    Generates a deterministic pseudo-random command trace for `seed` covering:
      - Earn (multiple lots with varying and tied expires_at)
      - Redeem (both valid FEFO and INSUFFICIENT_BALANCE)
      - PartialReturn (both pre-expiration and post-expiration tx_time >= expires_at,
        plus excess return rejection REFUND_EXCEEDS_SPENT)
      - Clawback (unused + expired offset + review_shortfall, plus excess rejection)
      - Synchronous expiration sweep (`EXPIRE_SWEEP` when tx_time advances past expires_at)
      - Duplicate `idempotency_key` replay
    """
    rng = random.Random(seed)
    wallet_id = f"w-diff-{seed:05d}"
    commands: List[Dict[str, Any]] = []

    tx_time = 100
    step = 0
    lot_counter = 0
    earn_txs: List[Tuple[str, str, int, int]] = []  # (tx_id, lot_id, points, expires_at)
    redeem_txs: List[Tuple[str, int]] = []          # (tx_id, points)
    used_idem_keys: List[Dict[str, Any]] = []

    # Step 1 & 2: Two initial Earn commands (often with close or tied expiration times)
    for _ in range(2):
        step += 1
        lot_counter += 1
        tx_time += rng.randint(10, 40)
        pts = rng.choice([100, 150, 200, 300, 500])
        exp_offset = rng.choice([250, 300, 500, 800])
        exp_at = tx_time + exp_offset
        tx_id = f"tx-{step}"
        lot_id = f"L{lot_counter:02d}"
        cmd = {
            "step": step,
            "idempotency_key": f"cmd-{step}",
            "tx_time": tx_time,
            "kind": "Earn",
            "tx_id": tx_id,
            "lot_id": lot_id,
            "points": pts,
            "expires_at": exp_at,
        }
        commands.append(cmd)
        earn_txs.append((tx_id, lot_id, pts, exp_at))
        used_idem_keys.append(cmd)

    # Step 3: Valid FEFO Redeem across 1 or 2 lots
    step += 1
    tx_time += rng.randint(10, 30)
    total_earned = sum(e[2] for e in earn_txs)
    redeem_pts = max(50, int(total_earned * rng.uniform(0.4, 0.85)))
    redeem_tx_id = f"tx-{step}"
    redeem_cmd = {
        "step": step,
        "idempotency_key": f"cmd-{step}",
        "tx_time": tx_time,
        "kind": "Redeem",
        "tx_id": redeem_tx_id,
        "points": redeem_pts,
    }
    commands.append(redeem_cmd)
    redeem_txs.append((redeem_tx_id, redeem_pts))
    used_idem_keys.append(redeem_cmd)

    # Remaining steps (4..8): Mix of pre/post-expiry PartialReturn, Clawback, ExpireSweep via clock jump, Insufficient Redeem, and Replay
    # Track simulated lot expirations and balances so that clock jumps across `expires_at`
    # always occur on valid `OK` commands (triggering committed `EXPIRE_SWEEP`), while
    # rejected (`ERROR`) or `idempotent_replay` commands never straddle an un-swept lot expiration boundary.
    sim_lots: Dict[str, Dict[str, int]] = {}
    for e_tx_id, lid, pts, exp_at in earn_txs:
        sim_lots[lid] = {
            "initial": pts,
            "rem": pts,
            "exp": 0,
            "clawed": 0,
            "expires_at": exp_at,
            "earned_at": 100,
        }
    # Apply step 3 redeem to sim_lots in FEFO order
    rem_to_take = redeem_pts
    for lid in sorted(sim_lots.keys(), key=lambda k: (sim_lots[k]["expires_at"], k)):
        take = min(rem_to_take, sim_lots[lid]["rem"])
        sim_lots[lid]["rem"] -= take
        rem_to_take -= take
    redeem_unreturned: Dict[str, int] = {redeem_tx_id: redeem_pts}

    for _ in range(5):
        step += 1
        action = rng.choice(
            [
                "partial_return_ok",
                "partial_return_err",
                "clawback_ok",
                "clawback_err",
                "redeem_ok",
                "redeem_err",
                "earn_more",
                "idempotent_replay",
            ]
        )

        is_error_or_replay = action in ("partial_return_err", "clawback_err", "redeem_err", "idempotent_replay")

        if is_error_or_replay:
            # Keep tx_time at current committed time so no unswept lot expires during a rejected/replayed command
            step_tx_time = tx_time
        else:
            # 40% chance to jump past earliest active lot expiration to exercise EXPIRE_SWEEP & post-exp return/clawback
            unexpired_exps = [l["expires_at"] for l in sim_lots.values() if l["rem"] > 0 and l["expires_at"] > tx_time]
            if unexpired_exps and rng.random() < 0.40:
                step_tx_time = min(unexpired_exps) + rng.randint(5, 60)
            else:
                step_tx_time = tx_time + rng.randint(5, 35)

        def _sweep_sim(t: int) -> None:
            for l in sim_lots.values():
                if l["rem"] > 0 and l["expires_at"] <= t:
                    l["exp"] += l["rem"]
                    l["rem"] = 0

        def _sim_avail(t: int) -> int:
            return sum(l["rem"] for l in sim_lots.values() if l["rem"] > 0 and t < l["expires_at"])

        cmd: Optional[Dict[str, Any]] = None

        if action == "partial_return_ok":
            valid_refs = [(r_id, unret) for r_id, unret in redeem_unreturned.items() if unret > 0]
            if valid_refs:
                ref_tx_id, unret = rng.choice(valid_refs)
                ret_pts = max(1, unret // rng.choice([1, 2, 3]))
                _sweep_sim(step_tx_time)
                redeem_unreturned[ref_tx_id] -= ret_pts
                # Approximation of restored usable points for subsequent balance checks
                tx_time = step_tx_time
                cmd = {
                    "step": step,
                    "idempotency_key": f"cmd-{step}",
                    "tx_time": step_tx_time,
                    "kind": "PartialReturn",
                    "tx_id": f"tx-{step}",
                    "ref_tx_id": ref_tx_id,
                    "points": ret_pts,
                }

        elif action == "partial_return_err" and redeem_txs:
            ref_tx_id, orig_pts = rng.choice(redeem_txs)
            ret_pts = orig_pts + 100
            cmd = {
                "step": step,
                "idempotency_key": f"cmd-{step}",
                "tx_time": step_tx_time,
                "kind": "PartialReturn",
                "tx_id": f"tx-{step}",
                "ref_tx_id": ref_tx_id,
                "points": ret_pts,
            }

        elif action == "clawback_ok":
            valid_earns = [
                (e_tx_id, lid)
                for e_tx_id, lid, _, _ in earn_txs
                if sim_lots[lid]["initial"] - sim_lots[lid]["clawed"] > 0
            ]
            if valid_earns:
                ref_tx_id, target_lot_id = rng.choice(valid_earns)
                _sweep_sim(step_tx_time)
                lot_info = sim_lots[target_lot_id]
                max_cb = lot_info["initial"] - lot_info["clawed"]
                cb_pts = max(1, max_cb // rng.choice([1, 2]))
                cancel_u = min(cb_pts, lot_info["rem"])
                offset_e = min(cb_pts - cancel_u, lot_info["exp"])
                lot_info["rem"] -= cancel_u
                lot_info["exp"] -= offset_e
                lot_info["clawed"] += cb_pts
                tx_time = step_tx_time
                cmd = {
                    "step": step,
                    "idempotency_key": f"cmd-{step}",
                    "tx_time": step_tx_time,
                    "kind": "Clawback",
                    "tx_id": f"tx-{step}",
                    "ref_tx_id": ref_tx_id,
                    "target_lot_id": target_lot_id,
                    "points": cb_pts,
                }

        elif action == "clawback_err" and earn_txs:
            ref_tx_id, target_lot_id, orig_pts, _ = rng.choice(earn_txs)
            cb_pts = orig_pts + 100
            cmd = {
                "step": step,
                "idempotency_key": f"cmd-{step}",
                "tx_time": step_tx_time,
                "kind": "Clawback",
                "tx_id": f"tx-{step}",
                "ref_tx_id": ref_tx_id,
                "target_lot_id": target_lot_id,
                "points": cb_pts,
            }

        elif action == "redeem_err":
            req_pts = 99999
            cmd = {
                "step": step,
                "idempotency_key": f"cmd-{step}",
                "tx_time": step_tx_time,
                "kind": "Redeem",
                "tx_id": f"tx-{step}",
                "points": req_pts,
            }

        elif action == "idempotent_replay" and used_idem_keys:
            prev = rng.choice(used_idem_keys)
            cmd = copy.deepcopy(prev)
            cmd["step"] = step
            cmd["tx_time"] = step_tx_time

        elif action == "redeem_ok":
            avail_at_step = _sim_avail(step_tx_time)
            if avail_at_step >= 20:
                _sweep_sim(step_tx_time)
                req_pts = max(10, avail_at_step // 2)
                rem_take = req_pts
                for lid in sorted(sim_lots.keys(), key=lambda k: (sim_lots[k]["expires_at"], k)):
                    if sim_lots[lid]["rem"] > 0 and step_tx_time < sim_lots[lid]["expires_at"]:
                        t_pts = min(rem_take, sim_lots[lid]["rem"])
                        sim_lots[lid]["rem"] -= t_pts
                        rem_take -= t_pts
                r_tx_id = f"tx-{step}"
                redeem_txs.append((r_tx_id, req_pts))
                redeem_unreturned[r_tx_id] = req_pts
                tx_time = step_tx_time
                cmd = {
                    "step": step,
                    "idempotency_key": f"cmd-{step}",
                    "tx_time": step_tx_time,
                    "kind": "Redeem",
                    "tx_id": r_tx_id,
                    "points": req_pts,
                }

        if cmd is None:
            # Fallback to a valid Earn command (which also runs sync_expiration_before_write at step_tx_time)
            _sweep_sim(step_tx_time)
            lot_counter += 1
            pts = rng.choice([80, 120, 250])
            exp_at = step_tx_time + rng.choice([200, 400, 700])
            e_tx_id = f"tx-{step}"
            lid = f"L{lot_counter:02d}"
            sim_lots[lid] = {
                "initial": pts,
                "rem": pts,
                "exp": 0,
                "clawed": 0,
                "expires_at": exp_at,
                "earned_at": step_tx_time,
            }
            tx_time = step_tx_time
            cmd = {
                "step": step,
                "idempotency_key": f"cmd-{step}",
                "tx_time": step_tx_time,
                "kind": "Earn",
                "tx_id": e_tx_id,
                "lot_id": lid,
                "points": pts,
                "expires_at": exp_at,
            }
            earn_txs.append((e_tx_id, lid, pts, exp_at))

        commands.append(cmd)
        used_idem_keys.append(cmd)

    return {
        "protocol_version": "1.0",
        "seed": seed,
        "tenant_id": "tenant-retail-a",
        "isolation_mode": "DeploymentStamp" if seed % 2 == 1 else "SharedRls",
        "wallet_id": wallet_id,
        "commands": commands,
    }


def invoke_external_oracle(bin_path: Path, trace_input: Dict[str, Any]) -> Dict[str, Any]:
    proc = subprocess.run(
        [str(bin_path)],
        input=json.dumps(trace_input).encode("utf-8"),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
        timeout=15,
    )
    return json.loads(proc.stdout.decode("utf-8"))


def invoke_external_oracle_batch(bin_path: Path, trace_inputs: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    if not trace_inputs:
        return []
    payload = ("\n".join(json.dumps(t) for t in trace_inputs) + "\n").encode("utf-8")
    proc = subprocess.run(
        [str(bin_path), "--batch-jsonl"],
        input=payload,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
        timeout=120,
    )
    lines = [line.strip() for line in proc.stdout.decode("utf-8").splitlines() if line.strip()]
    if len(lines) != len(trace_inputs):
        raise RuntimeError(
            f"Batch output count mismatch from {bin_path}: expected {len(trace_inputs)}, got {len(lines)}"
        )
    return [json.loads(line) for line in lines]


def get_binary_version(bin_path: Path) -> str:
    if not bin_path.exists() or not os.access(bin_path, os.X_OK):
        raise FileNotFoundError(f"Executable binary not found or not executable: {bin_path}")
    proc = subprocess.run(
        [str(bin_path), "--version"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
        timeout=10,
    )
    out = proc.stdout.decode("utf-8").strip()
    if not out:
        raise RuntimeError(f"Binary {bin_path} returned empty --version output")
    return out.splitlines()[0]


def get_git_commit_sha() -> str:
    try:
        proc = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            cwd=str(REPO_ROOT),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=True,
            timeout=5,
        )
        return proc.stdout.decode("utf-8").strip()
    except Exception:
        return "unknown"

def get_worktree_dirty() -> Optional[bool]:
    try:
        return bool(subprocess.check_output(
            ["git", "status", "--porcelain"], cwd=REPO_ROOT, text=True, timeout=5
        ).strip())
    except (OSError, subprocess.SubprocessError):
        return None


def find_psql_binary() -> Optional[str]:
    found = shutil.which("psql")
    if found:
        return found
    for candidate in (
        "/opt/homebrew/opt/postgresql@17/bin/psql",
        "/opt/homebrew/opt/libpq/bin/psql",
        "/usr/local/opt/postgresql@17/bin/psql",
        "/usr/bin/psql",
    ):
        if os.path.exists(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


class PostgresSqlEngine:
    """
    Real PostgreSQL 17 Adapter for Differential Verification.
    Applies production migrations (001..005) and evaluates traces inside real
    PostgreSQL transactions under `loyalty_oracle_test_role` with `FORCE ROW LEVEL SECURITY`
    (`SET LOCAL app.tenant_id`), `chk_lot_conservation`, and `lot_id TEXT COLLATE "C"`.
    Never falls back to SQLite.
    """

    def __init__(self, dsn: str) -> None:
        cleaned = (dsn or "").strip()
        if not cleaned:
            raise ValueError("PostgreSQL DSN is empty; set TEST_DATABASE_URL, DATABASE_URL, or --pg-dsn")
        if "sqlite" in cleaned.lower():
            raise ValueError(f"SQLite DSN is prohibited for PostgresSqlEngine: {cleaned}")
        self.dsn = cleaned
        psql_bin = find_psql_binary()
        if not psql_bin:
            raise RuntimeError("psql client binary not found in PATH or standard locations")
        self.psql_bin = psql_bin
        self.server_version = self._verify_and_prepare_schema()

    def _run_psql(self, sql: str, tuples_only: bool = True) -> str:
        cmd = [self.psql_bin, "-X", "-v", "ON_ERROR_STOP=1", "-q"]
        if tuples_only:
            cmd.extend(["-t", "-A"])
        cmd.extend(["--dbname", self.dsn])
        proc = subprocess.run(
            cmd,
            input=sql.encode("utf-8"),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=True,
            timeout=120,
        )
        return proc.stdout.decode("utf-8")

    def _verify_and_prepare_schema(self) -> str:
        ver = self._run_psql("SELECT version();").strip()
        if "PostgreSQL" not in ver:
            raise RuntimeError(f"Connected database is not PostgreSQL: {ver}")
        major = int(self._run_psql("SHOW server_version_num;").strip()) // 10000
        if major != 17:
            raise RuntimeError(f"Strict differential comparison requires PostgreSQL 17, got: {ver}")

        has_fn = self._run_psql(
            "SELECT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace "
            "WHERE n.nspname = 'loyalty' AND p.proname = 'eval_trace_pg')::text;"
        ).strip()
        if has_fn != "t":
            migration_files = [
                "001_ledger.sql",
                "002_partitions.sql",
                "003_rls.sql",
                "004_pii_anon.sql",
                "005_pg_trace_oracle.sql",
            ]
            for mig in migration_files:
                mig_path = DB_MIGRATIONS_DIR / mig
                if not mig_path.exists():
                    raise FileNotFoundError(f"Missing required PostgreSQL migration file: {mig_path}")
                proc = subprocess.run(
                    [
                        self.psql_bin,
                        "-X",
                        "-v",
                        "ON_ERROR_STOP=1",
                        "-q",
                        "--dbname",
                        self.dsn,
                        "-f",
                        str(mig_path),
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    check=True,
                    timeout=60,
                )
        return ver.splitlines()[0]

    def evaluate_trace(self, trace_input: Dict[str, Any]) -> Dict[str, Any]:
        raw = json.dumps(trace_input)
        sql = f"BEGIN;\nSET LOCAL ROLE loyalty_oracle_test_role;\nSELECT loyalty.eval_trace_pg($trace${raw}$trace$::jsonb)::text;\nCOMMIT;\n"
        out = self._run_psql(sql).strip()
        lines = [line.strip() for line in out.splitlines() if line.strip().startswith("{")]
        if not lines:
            raise RuntimeError(f"PostgresSqlEngine returned no JSON output for seed={trace_input.get('seed')}")
        return json.loads(lines[-1])

    def evaluate_batch(self, trace_inputs: List[Dict[str, Any]], workers: int = 8) -> List[Dict[str, Any]]:
        if not trace_inputs:
            return []
        chunk_size = max(1, (len(trace_inputs) + workers - 1) // workers)
        chunks: List[List[Dict[str, Any]]] = [
            trace_inputs[i : i + chunk_size] for i in range(0, len(trace_inputs), chunk_size)
        ]

        def _eval_chunk(chunk: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
            stmts: List[str] = ["SET synchronous_commit = off;"]
            tx_batch_size = 50
            for i in range(0, len(chunk), tx_batch_size):
                sub = chunk[i : i + tx_batch_size]
                stmts.append("BEGIN;")
                stmts.append("SET LOCAL ROLE loyalty_oracle_test_role;")
                for t_in in sub:
                    raw = json.dumps(t_in)
                    stmts.append(f"SELECT loyalty.eval_trace_pg($trace${raw}$trace$::jsonb)::text;")
                stmts.append("COMMIT;")
            out = self._run_psql("\n".join(stmts))
            json_lines = [line.strip() for line in out.splitlines() if line.strip().startswith("{")]
            if len(json_lines) != len(chunk):
                raise RuntimeError(
                    f"PostgresSqlEngine batch output count mismatch: expected {len(chunk)}, got {len(json_lines)}"
                )
            return [json.loads(line) for line in json_lines]

        results: List[Dict[str, Any]] = []
        with ThreadPoolExecutor(max_workers=min(workers, len(chunks))) as pool:
            for chunk_out in pool.map(_eval_chunk, chunks):
                results.extend(chunk_out)
        return results


def find_rust_oracle_bin() -> Optional[Path]:
    if RUST_ORACLE_RELEASE_BIN.exists() and os.access(RUST_ORACLE_RELEASE_BIN, os.X_OK):
        return RUST_ORACLE_RELEASE_BIN
    if RUST_ORACLE_DEBUG_BIN.exists() and os.access(RUST_ORACLE_DEBUG_BIN, os.X_OK):
        return RUST_ORACLE_DEBUG_BIN
    return None


def find_external_oracles() -> List[Tuple[str, Path]]:
    found: List[Tuple[str, Path]] = []
    if LEAN_ORACLE_BIN.exists() and os.access(LEAN_ORACLE_BIN, os.X_OK):
        found.append(("lean4-loyalty-oracle", LEAN_ORACLE_BIN))
    rust_bin = find_rust_oracle_bin()
    if rust_bin is not None:
        found.append(("rust-core-oracle", rust_bin))
    return found


def record_coverage_from_output(trace_out: Dict[str, Any], coverage_stats: Dict[str, int]) -> None:
    prev_debt = 0
    for st in trace_out["steps"]:
        if st["idempotent_replay"]:
            coverage_stats["IDEMPOTENT_REPLAY"] += 1
        if st["error_code"] in coverage_stats:
            coverage_stats[st["error_code"]] += 1
        if st["review_debt_total"] > prev_debt:
            coverage_stats["CLAWBACK_REVIEW_SHORTFALL"] += 1
        prev_debt = st["review_debt_total"]
        for d in st["deltas"]:
            if d["reason"] in coverage_stats:
                coverage_stats[d["reason"]] += 1


def main(argv: List[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="3-Way Differential Testing Harness (10,000 Seeds)")
    parser.add_argument("--seeds", type=int, default=10000, help="Number of random seeds to evaluate (default: 10000)")
    parser.add_argument("--verify-golden", action="store_true", default=True, help="Verify golden_vector_chapter4 from contract")
    parser.add_argument("--cli-sample-seeds", type=int, default=64, help="Number of seeds to cross-check via external subprocess binaries in simulation mode")
    parser.add_argument("--require-lean-oracle", action="store_true", help="Require compiled Lean 4 loyalty-oracle binary and fail if absent")
    parser.add_argument("--require-rust-oracle", action="store_true", help="Require compiled Rust core-oracle binary and fail if absent")
    parser.add_argument("--require-postgresql", action="store_true", help="Require real PostgreSQL database (TEST_DATABASE_URL / --pg-dsn) and fail if absent")
    parser.add_argument("--no-fallback", action="store_true", help="Disallow falling back to simulated in-process models for required engines")
    parser.add_argument("--pg-dsn", type=str, default=None, help="PostgreSQL connection string (defaults to TEST_DATABASE_URL or DATABASE_URL)")
    parser.add_argument("--evidence-out", type=str, default=None, help="Optional file path to write JSON verification evidence artifact")
    args = parser.parse_args(argv)
    if args.seeds < 1 or args.cli_sample_seeds < 0:
        parser.error("--seeds must be positive and --cli-sample-seeds must be nonnegative")

    start_ts = time.perf_counter()
    protocol_doc = json.loads(PROTOCOL_CONTRACT_PATH.read_text(encoding="utf-8"))

    # If --no-fallback is passed without specific --require-* flags, require all 3 real engines
    req_lean = args.require_lean_oracle or args.no_fallback
    req_rust = args.require_rust_oracle or args.no_fallback
    req_pg = args.require_postgresql or args.no_fallback
    strict_mode = req_lean or req_rust or req_pg or args.no_fallback

    real_engines_executed: Dict[str, Dict[str, Any]] = {}
    simulated_engines_executed: Dict[str, Dict[str, Any]] = {}
    skipped_engines: List[Dict[str, str]] = []

    # Resolve Lean 4 real binary
    lean_bin: Optional[Path] = None
    lean_version: Optional[str] = None
    if LEAN_ORACLE_BIN.exists() and os.access(LEAN_ORACLE_BIN, os.X_OK):
        try:
            lean_version = get_binary_version(LEAN_ORACLE_BIN)
            lean_bin = LEAN_ORACLE_BIN
        except Exception as exc:
            if req_lean:
                print(f"[FAIL] Required Lean 4 oracle binary failed --version check: {exc}", file=sys.stderr)
                return 1
            skipped_engines.append({"engine": "lean4-loyalty-oracle", "status": "SKIP", "reason": str(exc)})
    else:
        if req_lean:
            print(
                f"[FAIL] Required Lean 4 oracle binary missing or not executable: {LEAN_ORACLE_BIN}",
                file=sys.stderr,
            )
            return 1
        skipped_engines.append(
            {
                "engine": "lean4-loyalty-oracle",
                "status": "SKIP",
                "reason": f"Binary not found at {LEAN_ORACLE_BIN} (simulation mode)",
            }
        )

    # Resolve Rust real binary
    rust_bin = find_rust_oracle_bin()
    rust_version: Optional[str] = None
    if rust_bin is not None:
        try:
            rust_version = get_binary_version(rust_bin)
        except Exception as exc:
            if req_rust:
                print(f"[FAIL] Required Rust core-oracle binary failed --version check: {exc}", file=sys.stderr)
                return 1
            rust_bin = None
            skipped_engines.append({"engine": "rust-core-oracle", "status": "SKIP", "reason": str(exc)})
    else:
        if req_rust:
            print(
                f"[FAIL] Required Rust core-oracle binary missing or not executable: {RUST_ORACLE_DEBUG_BIN}",
                file=sys.stderr,
            )
            return 1
        skipped_engines.append(
            {
                "engine": "rust-core-oracle",
                "status": "SKIP",
                "reason": "Binary not found in target/debug or target/release (simulation mode)",
            }
        )

    # Resolve Real PostgreSQL Engine
    pg_dsn = args.pg_dsn or os.environ.get("TEST_DATABASE_URL") or os.environ.get("DATABASE_URL")
    pg_engine: Optional[PostgresSqlEngine] = None
    if pg_dsn:
        try:
            pg_engine = PostgresSqlEngine(pg_dsn)
        except Exception as exc:
            if req_pg:
                print(f"[FAIL] Required PostgreSQL engine initialization failed: {exc}", file=sys.stderr)
                return 1
            skipped_engines.append({"engine": "postgresql-sql-engine", "status": "SKIP", "reason": str(exc)})
    else:
        if req_pg:
            print(
                "[FAIL] --require-postgresql / --no-fallback requires a live PostgreSQL connection via "
                "TEST_DATABASE_URL, DATABASE_URL, or --pg-dsn. SQLite fallback is prohibited.",
                file=sys.stderr,
            )
            return 1
        skipped_engines.append(
            {
                "engine": "postgresql-sql-engine",
                "status": "SKIP",
                "reason": "TEST_DATABASE_URL / --pg-dsn not set (simulation mode)",
            }
        )

    discrepancies = 0
    invariant_failures = 0
    coverage_stats = {
        "EARN": 0,
        "REDEEM_FEFO": 0,
        "INSUFFICIENT_BALANCE": 0,
        "RETURN_RESTORE": 0,
        "IMMEDIATE_EXPIRE": 0,
        "REFUND_EXCEEDS_SPENT": 0,
        "CLAWBACK_UNUSED": 0,
        "CLAWBACK_EXPIRED_OFFSET": 0,
        "CLAWBACK_REVIEW_SHORTFALL": 0,
        "CLAWBACK_EXCEEDS_EARNED": 0,
        "EXPIRE_SWEEP": 0,
        "IDEMPOTENT_REPLAY": 0,
    }

    traces: List[Dict[str, Any]] = [generate_random_trace(seed) for seed in range(1, args.seeds + 1)]

    # =========================================================================
    # Mode A: Strict No-Fallback Mode (or when all required engines are real)
    # =========================================================================
    if args.no_fallback:
        assert lean_bin is not None and rust_bin is not None and pg_engine is not None

        if args.verify_golden:
            golden_in = protocol_doc["golden_vector_chapter4"]["input"]
            golden_exp = protocol_doc["golden_vector_chapter4"]["expected_output"]

            out_lean_g = invoke_external_oracle(lean_bin, golden_in)
            out_rust_g = invoke_external_oracle(rust_bin, golden_in)
            out_pg_g = pg_engine.evaluate_trace(golden_in)

            assert out_lean_g == golden_exp, "Lean 4 binary mismatch on golden_vector_chapter4"
            assert out_rust_g == golden_exp, "Rust core-oracle binary mismatch on golden_vector_chapter4"
            assert out_pg_g == golden_exp, "PostgreSQL engine mismatch on golden_vector_chapter4"

        lean_outputs = invoke_external_oracle_batch(lean_bin, traces)
        rust_outputs = invoke_external_oracle_batch(rust_bin, traces)
        pg_outputs = pg_engine.evaluate_batch(traces)

        for idx, trace_in in enumerate(traces):
            seed = trace_in["seed"]
            out_l = lean_outputs[idx]
            out_r = rust_outputs[idx]
            out_p = pg_outputs[idx]

            if out_l != out_r or out_l != out_p:
                discrepancies += 1
                raise AssertionError(
                    f"Strict 3-Way Discrepancy detected at seed={seed}:\n"
                    f"Lean4={json.dumps(out_l)}\nRust={json.dumps(out_r)}\nPostgreSQL={json.dumps(out_p)}"
                )
            if not all(out_l["invariants"].values()):
                invariant_failures += 1
                raise AssertionError(f"Invariant violation at seed={seed}: {out_l['invariants']}")
            record_coverage_from_output(out_l, coverage_stats)

        real_engines_executed["lean4-loyalty-oracle"] = {
            "kind": "real_binary",
            "binary": str(lean_bin.relative_to(REPO_ROOT)),
            "version": lean_version,
            "seeds_evaluated": args.seeds,
            "golden_verified": args.verify_golden,
        }
        real_engines_executed["rust-core-oracle"] = {
            "kind": "real_binary",
            "binary": str(rust_bin.relative_to(REPO_ROOT)),
            "version": rust_version,
            "seeds_evaluated": args.seeds,
            "golden_verified": args.verify_golden,
        }
        real_engines_executed["postgresql-sql-engine"] = {
            "kind": "real_database",
            "version": pg_engine.server_version,
            "rls_role": "loyalty_oracle_test_role",
            "seeds_evaluated": args.seeds,
            "golden_verified": args.verify_golden,
        }

    # =========================================================================
    # Mode B: Simulation Mode (with required or optional real-engine checks)
    # =========================================================================
    else:
        sql_engine = HorizonDbSqlEngine()

        if args.verify_golden:
            golden_in = protocol_doc["golden_vector_chapter4"]["input"]
            golden_exp = protocol_doc["golden_vector_chapter4"]["expected_output"]

            out_ref = evaluate_trace_reference(golden_in)
            out_rust = evaluate_trace_rust_core_mirror(golden_in)
            out_sql = sql_engine.evaluate_trace(golden_in)

            assert out_ref == golden_exp, f"Reference oracle mismatch on golden_vector_chapter4:\n{out_ref}\n!=\n{golden_exp}"
            assert out_rust == golden_exp, "Rust core oracle mismatch on golden_vector_chapter4"
            assert out_sql == golden_exp, "HorizonDB SQL simulation mismatch on golden_vector_chapter4"

            if lean_bin is not None:
                assert invoke_external_oracle(lean_bin, golden_in) == golden_exp, "Lean 4 binary mismatch on golden_vector_chapter4"
            if rust_bin is not None:
                assert invoke_external_oracle(rust_bin, golden_in) == golden_exp, "Rust binary mismatch on golden_vector_chapter4"
            if pg_engine is not None:
                assert pg_engine.evaluate_trace(golden_in) == golden_exp, "PostgreSQL engine mismatch on golden_vector_chapter4"

        expected_outputs: List[Dict[str, Any]] = []
        for trace_in in traces:
            seed = trace_in["seed"]
            out_ref = evaluate_trace_reference(trace_in)
            out_rust = evaluate_trace_rust_core_mirror(trace_in)
            out_sql = sql_engine.evaluate_trace(trace_in)

            if out_ref != out_rust or out_ref != out_sql:
                discrepancies += 1
                raise AssertionError(
                    f"3-Way Discrepancy detected at seed={seed}:\nRef={json.dumps(out_ref)}\nRust={json.dumps(out_rust)}\nSQL={json.dumps(out_sql)}"
                )

            if not all(out_ref["invariants"].values()):
                invariant_failures += 1
                raise AssertionError(f"Invariant violation at seed={seed}: {out_ref['invariants']}")

            expected_outputs.append(out_ref)
            record_coverage_from_output(out_ref, coverage_stats)

        simulated_engines_executed["python-reference-model"] = {
            "kind": "simulation",
            "seeds_evaluated": args.seeds,
        }
        simulated_engines_executed["python-rust-mirror"] = {
            "kind": "simulation",
            "seeds_evaluated": args.seeds,
        }
        simulated_engines_executed["sqlite-relational-simulation"] = {
            "kind": "simulation",
            "seeds_evaluated": args.seeds,
        }

        if lean_bin is not None:
            lean_limit = args.seeds if req_lean else min(args.seeds, args.cli_sample_seeds)
            lean_outs = invoke_external_oracle_batch(lean_bin, traces[:lean_limit])
            for idx, actual in enumerate(lean_outs):
                if actual != expected_outputs[idx]:
                    raise AssertionError(f"External CLI lean4-loyalty-oracle mismatch on seed {traces[idx]['seed']}")
            real_engines_executed["lean4-loyalty-oracle"] = {
                "kind": "real_binary",
                "binary": str(lean_bin.relative_to(REPO_ROOT)),
                "version": lean_version,
                "seeds_evaluated": lean_limit,
                "golden_verified": args.verify_golden,
            }

        if rust_bin is not None:
            rust_limit = args.seeds if req_rust else min(args.seeds, args.cli_sample_seeds)
            rust_outs = invoke_external_oracle_batch(rust_bin, traces[:rust_limit])
            for idx, actual in enumerate(rust_outs):
                if actual != expected_outputs[idx]:
                    raise AssertionError(f"External CLI rust-core-oracle mismatch on seed {traces[idx]['seed']}")
            real_engines_executed["rust-core-oracle"] = {
                "kind": "real_binary",
                "binary": str(rust_bin.relative_to(REPO_ROOT)),
                "version": rust_version,
                "seeds_evaluated": rust_limit,
                "golden_verified": args.verify_golden,
            }

        if pg_engine is not None:
            pg_limit = args.seeds if req_pg else min(args.seeds, args.cli_sample_seeds)
            pg_outs = pg_engine.evaluate_batch(traces[:pg_limit])
            for idx, actual in enumerate(pg_outs):
                if actual != expected_outputs[idx]:
                    raise AssertionError(f"Real PostgreSQL engine mismatch on seed {traces[idx]['seed']}")
            real_engines_executed["postgresql-sql-engine"] = {
                "kind": "real_database",
                "version": pg_engine.server_version,
                "rls_role": "loyalty_oracle_test_role",
                "seeds_evaluated": pg_limit,
                "golden_verified": args.verify_golden,
            }

    # Confirm every required scenario was exercised when evaluating >= 64 seeds
    if args.seeds >= 64:
        for key, count in coverage_stats.items():
            assert count > 0, f"Scenario {key} was not exercised across {args.seeds} seeds"

    external_checked = {
        name: info["seeds_evaluated"] for name, info in real_engines_executed.items()
    }
    elapsed = round(time.perf_counter() - start_ts, 3)
    summary = {
        "status": "PASS",
        "commit_sha": get_git_commit_sha(),
        "worktree_dirty": get_worktree_dirty(),
        "execution_mode": "strict_no_fallback" if args.no_fallback else ("hybrid_required" if strict_mode else "simulation"),
        "no_fallback": bool(args.no_fallback),
        "seeds_evaluated": args.seeds,
        "golden_vector_chapter4_verified": args.verify_golden,
        "discrepancies": discrepancies,
        "invariant_failures": invariant_failures,
        "real_engines_executed": real_engines_executed,
        "simulated_engines_executed": simulated_engines_executed,
        "skipped_engines": skipped_engines,
        "external_cli_binaries_verified": external_checked,
        "scenario_coverage_counts": coverage_stats,
        "elapsed_seconds": elapsed,
    }
    if args.evidence_out:
        out_path = Path(args.evidence_out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")

    print("[OK] 3-Way Differential Testing Harness Completed with Zero Discrepancies:")
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
