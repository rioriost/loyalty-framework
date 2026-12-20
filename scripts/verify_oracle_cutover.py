#!/usr/bin/env python3
"""Check a frozen Oracle import against independent counts and the cutover SQL."""

import argparse
import csv
import json
import subprocess

from .verify_release_source import ROOT, clean_revision

RECONCILIATION_SQL = ROOT / "migration/oracle/reconcile_lots.sql"
SOURCE_COUNTS = ("source_members", "source_lots", "source_transactions")
CHECKS = {
    "bucket_discrepancy_count", "wallet_discrepancy_count", "missing_legacy_tx_id_count",
    "unexpected_legacy_tx_id_count", "unsuppressed_outbox_wallet_count", "total_discrepancies",
    "unresolved_exception_count", "source_input_gap_count", "lot_discrepancy_count",
}
INVENTORY_SQL = """
WITH members AS (
    SELECT count(*) AS n, count(*) FILTER (WHERE last_upd_scn NOT BETWEEN 0 AND :'final_scn'::bigint) AS invalid
    FROM legacy_oracle.t_kaiin_mst
), transactions AS (
    SELECT count(*) AS n, count(*) FILTER (WHERE ora_scn NOT BETWEEN 0 AND :'final_scn'::bigint) AS invalid
    FROM legacy_oracle.t_point_hist
)
SELECT members.n AS source_members,
       (SELECT count(*) FROM legacy_oracle.t_point_zan_ym) AS source_lots,
       transactions.n AS source_transactions,
       members.invalid + transactions.invalid AS invalid_source_scn_rows
FROM members, transactions;
"""


def whole_number(value):
    if not value.isascii() or not value.isdecimal() or len(value) > 19 or int(value) > (1 << 63) - 1:
        raise ValueError("Expected a nonnegative PostgreSQL bigint")
    return int(value)


def _report(header, row, fields, label):
    if set(header) != fields or len(header) != len(fields) or len(row) != len(header):
        raise ValueError(f"Unexpected {label} SQL report schema")
    return dict(zip(header, row, strict=True))


def verify_report(output, expected):
    rows = list(csv.reader(output.splitlines(), strict=True))
    if len(rows) != 4:
        raise ValueError("Expected one source inventory and one reconciliation SQL row")
    inventory = _report(*rows[:2], {*SOURCE_COUNTS, "invalid_source_scn_rows"}, "source inventory")
    reconciliation = _report(
        *rows[2:], CHECKS | {"source_member_count", "cutover_gate_decision"}, "reconciliation"
    )
    decision = reconciliation.pop("cutover_gate_decision")
    counts = {key: whole_number(inventory[key]) for key in SOURCE_COUNTS}
    invalid_scn = whole_number(inventory["invalid_source_scn_rows"])
    if invalid_scn:
        raise ValueError(f"{invalid_scn} imported rows have an SCN outside the approved snapshot")
    if counts != expected or not counts["source_members"]:
        raise ValueError(f"Oracle source counts are empty or do not match: expected {expected}, observed {counts}")
    if whole_number(reconciliation.pop("source_member_count")) != counts["source_members"]:
        raise ValueError("Reconciliation did not use the complete source member inventory")
    checks = {key: whole_number(value) for key, value in reconciliation.items()}
    failures = {key: value for key, value in checks.items() if value}
    if decision != "PASS_ZERO_DISCREPANCIES" or failures:
        raise ValueError(f"Cutover reconciliation did not pass ({decision}): {failures}")
    return {"source_counts": counts, "reconciliation_checks": checks, "cutover_gate_decision": decision}


def read_cutover_report(final_scn):
    command = [
        "psql", "-Xwq", "--csv", "--single-transaction", "-v", "ON_ERROR_STOP=1", "-v", f"final_scn={final_scn}",
        "-c", "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY; SET LOCAL row_security = off;",
        "-f", "-", "-f", str(RECONCILIATION_SQL),
    ]
    return subprocess.run(command, input=INVENTORY_SQL, text=True, capture_output=True, check=True).stdout


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--final-scn", required=True, type=whole_number, help="approved Oracle snapshot SCN")
    for field in SOURCE_COUNTS:
        parser.add_argument("--" + field.replace("_", "-"), required=True, type=whole_number,
                            help="row count from the independent Oracle export at that SCN")
    args = parser.parse_args(argv)
    if not args.final_scn or not args.source_members:
        parser.error("--final-scn and --source-members must be positive")
    expected = {key: getattr(args, key) for key in SOURCE_COUNTS}
    try:
        sha = clean_revision()
        report = verify_report(read_cutover_report(args.final_scn), expected)
        if clean_revision() != sha:
            raise ValueError("Local revision changed during verification")
        result = {"schema": 1, "status": "passed", "source_sha": sha, "oracle_final_scn": args.final_scn, **report}
    except subprocess.CalledProcessError as error:
        parser.exit(1, f"Oracle cutover check failed: {error.cmd[0]}: {error.stderr.strip()}\n")
    except (csv.Error, ValueError, OSError) as error:
        parser.exit(1, f"Oracle cutover check failed: {error}\n")
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
