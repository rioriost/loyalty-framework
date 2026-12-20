#!/usr/bin/env python3
"""Compare boundary traces and run source mutants and TLC against the checked-in models."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests" / "diff-harness"))
from run_diff_10k import (  # noqa: E402
    LEAN_ORACLE_BIN, PostgresSqlEngine, find_rust_oracle_bin, get_binary_version,
    get_git_commit_sha,
    get_worktree_dirty, invoke_external_oracle_batch,
)

CORE_SOURCE = Path("crates/loyalty-core/src/lib.rs")
TLA_DIR = ROOT / "formal" / "tla"
TLA_MODULE = "OutboxWorkerLease"
SOURCE_MUTANTS = {
    "FEFO_WRONG_TIEBREAK": (
        "candidates.sort_by(|a, b| {\n                            a.0.cmp(&b.0)\n"
        "                                .then_with(|| a.1.cmp(&b.1))\n"
        "                                .then_with(|| a.2.as_bytes().cmp(b.2.as_bytes()))",
        "candidates.sort_by(|a, b| {\n                            a.0.cmp(&b.0)\n"
        "                                .then_with(|| a.1.cmp(&b.1))\n"
        "                                .then_with(|| b.2.as_bytes().cmp(a.2.as_bytes()))",
    ),
    "EXPIRATION_OFF_BY_ONE": (
        ".filter(|l| l.remaining_points > 0 && l.expires_at <= tx_time)",
        ".filter(|l| l.remaining_points > 0 && l.expires_at < tx_time)",
    ),
    "PARTIAL_RETURN_FIFO": ("redeem_rec.allocations.iter_mut().rev()", "redeem_rec.allocations.iter_mut()"),
    "CLAWBACK_DROPS_DEBT": ("working.review_debt_total += review_shortfall;", "working.review_debt_total += 0;"),
    "SYNC_EXPIRATION_OVER_LIMIT": (
        "pub const MAX_SYNC_EXPIRE_LOTS: usize = 50;", "pub const MAX_SYNC_EXPIRE_LOTS: usize = 51;",
    ),
    "IDEMPOTENCY_IGNORES_PAYLOAD": (
        "if !existing.payload_sig.is_empty() && existing.payload_sig != payload_sig {", "if false {",
    ),
    "REDEEM_REJECTS_EXACT_BALANCE": ("if cmd.points > available {", "if cmd.points >= available {"),
}


def make_trace(wallet, seed, *commands):
    return {
        "protocol_version": "1.0",
        "seed": seed,
        "tenant_id": "tenant-property-ci",
        "isolation_mode": "SharedRls",
        "wallet_id": wallet,
        "commands": [
            {"step": step, "tx_id": f"tx-{step}", "idempotency_key": f"k-{step}", **command}
            for step, command in enumerate(commands, 1)
        ],
    }


def earn(tx_time, lot_id, points, expires_at):
    return dict(kind="Earn", tx_time=tx_time, lot_id=lot_id, points=points, expires_at=expires_at)


def redeem(tx_time, points):
    return dict(kind="Redeem", tx_time=tx_time, points=points)


def clawback(tx_time, ref_tx_id, points, **metadata):
    return dict(kind="Clawback", tx_time=tx_time, ref_tx_id=ref_tx_id, points=points, **metadata)


def adjust(tx_time, lot_id, points, **metadata):
    return dict(kind="AdminAdjust", tx_time=tx_time, lot_id=lot_id, points=points, **metadata)


def sweep(tx_time):
    return dict(kind="ExpireSweep", tx_time=tx_time, points=0)


def boundary_cases():
    return [
        (make_trace("integer", 90001,
                    earn(100, "L1", 0, 1000), earn(100, "L1", -1, 1000),
                    earn(100, "L1", 2**63 - 1, 1000), redeem(110, 2**63 - 1)),
         lambda steps: [s["error_code"] for s in steps] == ["INVALID_POINTS", "INVALID_POINTS", None, None]
         and steps[-2]["available_balance"] == 2**63 - 1 and steps[-1]["available_balance"] == 0),
        (make_trace("expiration", 90002,
                    earn(100, "L1", 300, 200), redeem(199, 100), earn(200, "L2", 50, 400)),
         lambda steps: steps[1]["available_balance"] == 200 and steps[2]["available_balance"] == 50
         and steps[2]["deltas"][0] == {"lot_id": "L1", "delta": -200, "reason": "EXPIRE_SWEEP"}),
        (make_trace("fefo-lifo", 90003,
                    earn(100, "L2", 200, 500), earn(100, "L1", 200, 500), redeem(120, 250),
                    dict(kind="PartialReturn", tx_time=130, ref_tx_id="tx-3", points=25),
                    dict(kind="PartialReturn", tx_time=500, ref_tx_id="tx-3", points=30),
                    dict(kind="PartialReturn", tx_time=501, ref_tx_id="tx-3", points=201)),
         lambda steps: [d["lot_id"] for d in steps[2]["deltas"]] == ["L1", "L2"]
         and steps[3]["deltas"] == [{"lot_id": "L2", "delta": 25, "reason": "RETURN_RESTORE"}]
         and steps[4]["deltas"][-4:] == [
             {"lot_id": "L2", "delta": 25, "reason": "RETURN_RESTORE"},
             {"lot_id": "L2", "delta": -25, "reason": "IMMEDIATE_EXPIRE"},
             {"lot_id": "L1", "delta": 5, "reason": "RETURN_RESTORE"},
             {"lot_id": "L1", "delta": -5, "reason": "IMMEDIATE_EXPIRE"},
         ]
         and steps[4]["available_balance"] == 0
         and steps[5]["error_code"] == "REFUND_EXCEEDS_SPENT"
         and steps[5]["wallet_seq"] == steps[4]["wallet_seq"] and not steps[5]["deltas"]),
        (make_trace("clawback", 90004,
                    earn(100, "L1", 100, 200), redeem(150, 90),
                    dict(kind="Clawback", tx_time=199, ref_tx_id="tx-1", target_lot_id="L1", points=5),
                    dict(kind="Clawback", tx_time=200, ref_tx_id="tx-1", target_lot_id="L1", points=70),
                    dict(kind="Clawback", tx_time=201, ref_tx_id="tx-1", target_lot_id="L1", points=26)),
         lambda steps: steps[2]["deltas"] == [{"lot_id": "L1", "delta": -5, "reason": "CLAWBACK_UNUSED"}]
         and steps[2]["review_debt_total"] == 0
         and steps[3]["deltas"] == [
             {"lot_id": "L1", "delta": -5, "reason": "EXPIRE_SWEEP"},
             {"lot_id": "L1", "delta": 0, "reason": "CLAWBACK_EXPIRED_OFFSET"},
         ]
         and steps[3]["lots"][0]["expired_points"] == 0 and steps[3]["review_debt_total"] == 65
         and steps[4]["error_code"] == "CLAWBACK_EXCEEDS_EARNED"),
        (make_trace("idempotency", 90005,
                    earn(100, "L1", 50, 200),
                    {**earn(101, "L1", 50, 200), "idempotency_key": "k-1", "tx_id": "tx-1"},
                    {**earn(101, "L1", 51, 200), "idempotency_key": "k-1", "tx_id": "tx-1"},
                    {**earn(200, "L1", 50, 200), "idempotency_key": "k-1", "tx_id": "tx-1"},
                    redeem(201, 51), {**redeem(202, 51), "idempotency_key": "k-5", "tx_id": "tx-5"}),
         lambda steps: [s["idempotent_replay"] for s in steps] == [False, True, False, True, False, True]
         and [s["error_code"] for s in steps] == [
             None, None, "IDEMPOTENCY_CONFLICT", None, "INSUFFICIENT_BALANCE", "INSUFFICIENT_BALANCE",
         ]
         and all(not s["deltas"] and s["available_balance"] == 50 for s in steps[1:])
         and all(s["wallet_seq"] == 1 for s in steps)),
        (make_trace("bounded-sweep", 90006,
                    *(earn(100, f"L{i:03}", 10, 200) for i in range(55)),
                    earn(100, "L999", 25, 300), redeem(200, 25)),
         lambda steps: steps[-1]["available_balance"] == 0
         and sum(d["reason"] == "EXPIRE_SWEEP" for d in steps[-1]["deltas"]) == 50
         and steps[-1]["deltas"][-1] == {"lot_id": "L999", "delta": -25, "reason": "REDEEM_FEFO"}),
        (make_trace("adjustment", 90007,
                    adjust(100, "L1", 40, expires_at=200, actor_id="operator", approver_id="approver"),
                    adjust(120, "L1", 10, expires_at=999),
                    adjust(199, "L1", -15), adjust(199, "L1", -36),
                    adjust(199, "L1", -(2**63)),
                    adjust(200, "L1", 0), adjust(200, "L1", 7),
                    adjust(200, "L2", 6, expires_at=200)),
         lambda steps: [s["error_code"] for s in steps] ==
         [None, None, None, "INSUFFICIENT_BALANCE", "INSUFFICIENT_BALANCE", "INVALID_POINTS", None, None]
         and [s["available_balance"] for s in steps] == [40, 50, 35, 35, 35, 35, 0, 0]
         and [s["wallet_seq"] for s in steps] == [1, 2, 3, 3, 3, 3, 4, 5]
         and steps[2]["deltas"] == [{"lot_id": "L1", "delta": -15, "reason": "ADMIN_ADJUST"}]
         and steps[-2]["deltas"] == [
             {"lot_id": "L1", "delta": -35, "reason": "EXPIRE_SWEEP"},
             {"lot_id": "L1", "delta": 7, "reason": "ADMIN_ADJUST"},
         ]
         and [lot["expired_points"] for lot in steps[-1]["lots"]] == [42, 6]),
        (make_trace("adjustment-expired-debit", 90009, earn(100, "L1", 40, 200),
                    adjust(199, "missing", -1), adjust(200, "L1", -1)),
         lambda steps: [s["error_code"] for s in steps] == [None, "LOT_NOT_FOUND", "LOT_NOT_FOUND"]
         and all(s["wallet_seq"] == 1 and s["available_balance"] == 40 and not s["deltas"] for s in steps[1:])),
        (make_trace("explicit-sweep", 90008,
                    *(earn(100, f"L{i:03}", 10, 200) for i in reversed(range(51))),
                    earn(100, "L999", 25, 300), sweep(200),
                    {**sweep(201), "idempotency_key": "k-53", "tx_id": "tx-53"}, sweep(202), sweep(203)),
         lambda steps:
         [d["lot_id"] for d in steps[-4]["deltas"]] == [f"L{i:03}" for i in range(50)]
         and all(d["reason"] == "EXPIRE_SWEEP" and d["delta"] == -10 for d in steps[-4]["deltas"])
         and steps[-3]["idempotent_replay"] and not steps[-3]["deltas"]
         and steps[-2]["deltas"] == [{"lot_id": "L050", "delta": -10, "reason": "EXPIRE_SWEEP"}]
         and not steps[-1]["deltas"]
         and [s["wallet_seq"] for s in steps[-4:]] == [53, 53, 54, 55]
         and all(s["available_balance"] == 25 for s in steps[-4:])),
        (make_trace("fefo-order", 90010,
                    earn(100, "A-later-expiry", 10, 500), earn(110, "z-older", 10, 400),
                    earn(120, "a-tie", 10, 400), earn(120, "B-tie", 10, 400), redeem(130, 35)),
         lambda steps: steps[-1]["deltas"] == [
             {"lot_id": lot_id, "delta": delta, "reason": "REDEEM_FEFO"}
             for lot_id, delta in (("z-older", -10), ("B-tie", -10), ("a-tie", -10), ("A-later-expiry", -5))
         ] and steps[-1]["available_balance"] == 5),
        (make_trace("redeem-quantity", 90011,
                    earn(100, "expired", 25, 200), earn(100, "live", 35, 500), redeem(200, 36), redeem(201, 35)),
         lambda steps: steps[2]["error_code"] == "INSUFFICIENT_BALANCE" and not steps[2]["deltas"]
         and all(steps[2][field] == steps[1][field] for field in ("lots", "wallet_seq", "available_balance"))
         and steps[3]["status"] == "OK" and steps[3]["available_balance"] == 0
         and steps[3]["deltas"] == [
             {"lot_id": "expired", "delta": -25, "reason": "EXPIRE_SWEEP"},
             {"lot_id": "live", "delta": -35, "reason": "REDEEM_FEFO"},
         ]),
        (make_trace("clawback-admission", 90012,
                    earn(100, "L1", 40, 500), earn(100, "L2", 25, 500), adjust(101, "A", 10),
                    clawback(102, "tx-1", 1, target_lot_id="L2"),
                    clawback(102, "missing", 1, target_lot_id="L1"),
                    clawback(102, "tx-3", 1, target_lot_id="A"),
                    adjust(103, "L1", 5), clawback(104, "tx-1", 15),
                    clawback(105, "tx-1", 30, target_lot_id="L1"), clawback(106, "tx-1", 1)),
         lambda steps: [s["error_code"] for s in steps] ==
         [None, None, None, "LOT_NOT_FOUND", "LOT_NOT_FOUND", "LOT_NOT_FOUND", None, None, None,
          "CLAWBACK_EXCEEDS_EARNED"]
         and [s["wallet_seq"] for s in steps] == [1, 2, 3, 3, 3, 3, 4, 5, 6, 6]
         and [s["available_balance"] for s in steps] == [40, 65, 75, 75, 75, 75, 80, 65, 35, 35]
         and steps[7]["deltas"] == [{"lot_id": "L1", "delta": -15, "reason": "CLAWBACK_UNUSED"}]
         and steps[8]["deltas"] == [{"lot_id": "L1", "delta": -30, "reason": "CLAWBACK_UNUSED"}]
         and steps[9]["lots"] == steps[8]["lots"] and not steps[9]["deltas"]),
    ]


def replace_once(source, before, after):
    if source.count(before) != 1:
        raise RuntimeError(f"Mutation anchor is missing or ambiguous: {before!r}")
    return source.replace(before, after, 1)


def run_mutants(cases, expected):
    with tempfile.TemporaryDirectory(prefix="loyalty-mutants-") as scratch:
        temp = Path(scratch)
        for filename in ("Cargo.toml", "Cargo.lock"):
            shutil.copy2(ROOT / filename, temp / filename)
        shutil.copytree(ROOT / "crates", temp / "crates")
        shutil.copytree(ROOT / "contracts", temp / "contracts")
        source_path = temp / CORE_SOURCE
        original = source_path.read_text()
        results = []
        for name, (old, new) in SOURCE_MUTANTS.items():
            source_path.write_text(replace_once(original, old, new))
            subprocess.run(
                ["cargo", "build", "--locked", "--quiet", "-p", "loyalty-core", "--bin", "core-oracle"],
                cwd=temp, env={**os.environ, "CARGO_TARGET_DIR": str(temp / "target")},
                check=True, timeout=300,
            )
            binary = temp / "target" / "debug" / ("core-oracle.exe" if os.name == "nt" else "core-oracle")
            actual = invoke_external_oracle_batch(binary, cases)
            changed = next((i for i, (a, b) in enumerate(zip(expected, actual)) if a != b), None)
            result = {"mutant": name, "source": str(CORE_SOURCE), "status": "SURVIVED"}
            if changed is not None:
                trace = cases[changed]
                step = next(i for i, (a, b) in enumerate(zip(expected[changed]["steps"], actual[changed]["steps"])) if a != b)
                result.update(status="KILLED", trace={**trace, "commands": trace["commands"][:step + 1]},
                              expected=expected[changed]["steps"][step], actual=actual[changed]["steps"][step])
            print(f"Rust source mutation {name}: {result['status']}", flush=True)
            results.append(result)
        return results


def run_tlc(jar):
    with tempfile.TemporaryDirectory(prefix="loyalty-tlc-") as scratch:
        temp = Path(scratch)
        tla_file = temp / f"{TLA_MODULE}.tla"
        shutil.copy2(TLA_DIR / tla_file.name, tla_file)
        shutil.copy2(TLA_DIR / f"{TLA_MODULE}.cfg", temp / f"{TLA_MODULE}.cfg")
        cmd = ["java", "-cp", str(jar.resolve()), "tlc2.TLC", "-workers", "1", TLA_MODULE]

        def check():
            run = subprocess.run(cmd, cwd=temp, text=True, stderr=subprocess.STDOUT,
                                 stdout=subprocess.PIPE, timeout=60)
            print(run.stdout, end="")
            return run

        baseline = check()
        if baseline.returncode != 0 or "Model checking completed. No error has been found." not in baseline.stdout:
            raise RuntimeError("TLC did not verify the checked-in TLA+ specification")
        tla_file.write_text(replace_once(tla_file.read_text(), "IF s = consumer_watermark + 1", "IF TRUE"))
        mutant = check()
        if mutant.returncode == 0 or "Invariant Inv_WatermarkIdempotency is violated." not in mutant.stdout:
            raise RuntimeError("TLC did not find the expected watermark counterexample")
    return {"baseline": baseline.stdout, "watermark_guard_source_mutant": mutant.stdout, "scope": "bounded safety only"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-dsn", default=os.environ.get("TEST_DATABASE_URL") or os.environ.get("PG_DSN"))
    parser.add_argument("--tlc-jar", type=Path, required=True)
    parser.add_argument("--evidence-out", type=Path)
    args = parser.parse_args()
    rust_bin = find_rust_oracle_bin()
    if not args.pg_dsn or not args.tlc_jar.is_file() or rust_bin is None:
        parser.error("PostgreSQL DSN, TLC jar and both built oracles are required")
    cases = boundary_cases()
    inputs = [trace for trace, _ in cases]
    lean = invoke_external_oracle_batch(LEAN_ORACLE_BIN, inputs)
    rust = invoke_external_oracle_batch(rust_bin, inputs)
    pg = PostgresSqlEngine(args.pg_dsn)
    postgres = pg.evaluate_batch(inputs)
    for (trace, predicate), a, b, c in zip(cases, lean, rust, postgres):
        if a != b or a != c or not predicate(a["steps"]):
            raise AssertionError(f"Boundary check failed for {trace['wallet_id']}: {a} / {b} / {c}")
    mutants = run_mutants(inputs, lean)
    killed = sum(result["status"] == "KILLED" for result in mutants)
    report = {
        "status": "PASS" if killed == len(mutants) else "FAIL",
        "commit_sha": get_git_commit_sha(),
        "worktree_dirty": get_worktree_dirty(),
        "boundary_cases_verified": [trace["wallet_id"] for trace in inputs],
        "engines": [get_binary_version(LEAN_ORACLE_BIN), get_binary_version(rust_bin), pg.server_version],
        "rust_source_mutation": {"killed": killed, "total": len(mutants), "results": mutants},
        "tlc": run_tlc(args.tlc_jar),
    }
    if args.evidence_out:
        args.evidence_out.write_text(json.dumps(report, indent=2) + "\n")
    print(f"{report['status']}: {len(inputs)} boundary cases, {killed}/{len(mutants)} Rust source mutants killed, TLC baseline and watermark mutation checked.")
    return int(report["status"] != "PASS")


if __name__ == "__main__":
    sys.exit(main())
