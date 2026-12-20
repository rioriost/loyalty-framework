"""Differential conformance of the real Oracle package, Lean, and the offline PostgreSQL build.

Requires an authorized, disposable local Oracle 19c or Database Free 23.x PDB
with an empty LEGACY_LOYALTY user (CREATE SESSION, CREATE PROCEDURE). Provide
LOYALTY_LEGACY_ORACLE_DSN as //127.0.0.1:port/service and
LOYALTY_LEGACY_ORACLE_PASSWORD as an alphanumeric test password (also ._-%!#$).
LOYALTY_LEGACY_ORACLE_SQLPLUS optionally selects an installed SQL*Plus executable.
The runner never downloads Oracle or substitutes an extractor/fixture for it.
PostgreSQL must be a disposable PG 17 cluster with CREATEDB, pgcrypto and
permission to set session_replication_role. This exercises historical credits
and rule registration, not post-cutover accrual (whose API takes explicit points).
"""

import argparse
from datetime import datetime
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]
PACKAGE_SQL = ROOT / "migration/oracle/PKG_POINT_CALC.sql"
BUILD_SQL = "migration/oracle/build_ledger_job.sql"
FIXTURE_SQL = "db/tests/legacy_rule_release_fixture.sql"
CUTOFF_BEFORE = "2028-12-31T23:59:59+09:00"
CUTOFF_AT = "2029-01-01T00:00:00+09:00"
OMITTED = object()


def _cases():
    def case(name, amount, bonus, date, historical=None):
        t = datetime.fromisoformat(date) if date is not None else None
        return ({
            "id": f"legacy-rule-{name}",
            "amount_jpy": amount,
            "bonus_bps": None if bonus is OMITTED else bonus,
            "earned": dict(year=t.year, month=t.month, day=t.day) if t else None,
            "historical_credit": historical,
            "before_epoch": int(datetime.fromisoformat(CUTOFF_BEFORE).timestamp()),
            "at_epoch": int(datetime.fromisoformat(CUTOFF_AT).timestamp()),
        }, date, bonus is OMITTED)

    return [
        case("base-floor", 2450, None, "2027-06-30T12:45:01"),
        case("two-stage-truncation", 199, 15000, "2028-02-29T23:59:59"),
        case("omitted-bonus", 2650, OMITTED, "2027-06-01T00:00:01"),
        case("null-amount-and-date", None, 15000, None),
        case("zero-amount", 0, 15000, "2027-01-31T01:00:00"),
        case("negative-amount", -1234, 15000, "2027-01-31T01:00:00"),
        case("zero-bonus", 1234, 0, "2027-01-31T01:00:00"),
        case("below-first-credit", 99, OMITTED, "2027-04-30T22:59:59"),
        case("first-credit", 100, OMITTED, "2027-04-01T00:00:00"),
        case("historical-credit", 2450, 10000, "2027-07-31T05:00:00", historical=25),
        case("leap-expiry", 10200, None, "2027-02-28T03:00:00"),
        case("century-leap-expiry", 1100, None, "1999-02-28T03:00:00"),
        case("exclusive-year-rollover", 12500, 15000, "2027-12-31T23:59:59"),
        case("wide-number", 9223372036854775807, 10001, "2028-03-01T01:01:01"),
    ]


def _run_lean(lean_binary, cases):
    result = subprocess.run(
        [str(lean_binary), "--release-model", "legacy-rule-translation"],
        input=json.dumps([case for case, _, _ in cases]), text=True, capture_output=True, timeout=30,
    )
    if result.returncode != 0:
        raise ValueError(f"Lean legacy rule translation failed: {result.stderr.strip()}")
    rows = json.loads(result.stdout)
    _equal("Lean case IDs", [row["id"] for row in rows], [case["id"] for case, _, _ in cases])
    return {row["id"]: row for row in rows}


def _equal(label, actual, expected):
    if json.dumps(actual, sort_keys=True) != json.dumps(expected, sort_keys=True):
        raise ValueError(f"{label}: expected {expected!r}, got {actual!r}")


def _oracle_client():
    dsn = os.environ.get("LOYALTY_LEGACY_ORACLE_DSN", "")
    password = os.environ.get("LOYALTY_LEGACY_ORACLE_PASSWORD", "")
    sqlplus = shutil.which(os.environ.get("LOYALTY_LEGACY_ORACLE_SQLPLUS", "sqlplus"))
    local_dsn = re.fullmatch(r"//127\.0\.0\.1:([1-9][0-9]{0,4})/[A-Za-z][A-Za-z0-9_.-]{0,127}", dsn)
    if not sqlplus or not local_dsn or int(local_dsn.group(1)) > 65535 or not re.fullmatch(
        r"[A-Za-z0-9._%!#$-]{1,64}", password
    ):
        raise ValueError(
            "Legacy rule translation requires SQL*Plus and an authorized disposable local "
            "Oracle PDB via LOYALTY_LEGACY_ORACLE_DSN and LOYALTY_LEGACY_ORACLE_PASSWORD"
        )

    def oracle(label, sql):
        script = f"""set echo off
set define off
set verify off
set feedback off
set heading off
set pagesize 0
set linesize 32767
whenever oserror exit failure rollback
whenever sqlerror exit failure rollback
connect LEGACY_LOYALTY/"{password}"@{dsn}
set serveroutput on size unlimited
{sql}
exit success rollback
"""
        result = subprocess.run(
            [sqlplus, "-L", "-S", "/nolog"], cwd=ROOT, input=script,
            text=True, capture_output=True, timeout=60,
        )
        errors = sorted(set(re.findall(r"\b(?:ORA|PLS|SP2)-[0-9]{4,5}\b", result.stdout + result.stderr)))
        if result.returncode or errors:
            raise ValueError(f"{label}: SQL*Plus failed (exit {result.returncode}; codes {errors})")
        return [line.strip().split("|")[1:] for line in result.stdout.splitlines() if line.startswith("LEGACY_RULE|")]

    return oracle


def _observe_oracle(oracle, cases):
    preflight = oracle("Verify empty Oracle schema", """
DECLARE
    object_count PLS_INTEGER;
BEGIN
    IF sys_context('USERENV', 'SESSION_USER') <> 'LEGACY_LOYALTY' OR
       sys_context('USERENV', 'CURRENT_SCHEMA') <> 'LEGACY_LOYALTY' OR
       sys_context('USERENV', 'CON_NAME') IN ('CDB$ROOT', 'PDB$SEED') THEN
        raise_application_error(-20000, 'A dedicated legacy conformance PDB schema is required');
    END IF;
    SELECT COUNT(*) INTO object_count FROM user_objects;
    IF object_count <> 0 OR dbms_db_version.version NOT IN (19, 23) THEN
        raise_application_error(-20001, 'Use an empty Oracle 19c or 23.x schema');
    END IF;
    dbms_output.put_line('LEGACY_RULE|READY|' || dbms_db_version.version);
END;
/
""")
    if preflight not in ([["READY", "19"]], [["READY", "23"]]):
        raise ValueError("No supported Oracle engine identified by SQL*Plus preflight")

    def expression(value):
        return "NULL" if value is None else str(value)

    calls = []
    for case, earned_at, omit_bonus in cases:
        amount = expression(case["amount_jpy"])
        bonus = "" if omit_bonus else ", " + expression(case["bonus_bps"])
        earned = "NULL" if earned_at is None else f"to_date('{earned_at}', 'YYYY-MM-DD\"T\"HH24:MI:SS')"
        calls.append(
            f"    emit_case('{case['id']}', pkg_point_calc.fn_calc_earn_points({amount}{bonus}),"
            f" pkg_point_calc.fn_calc_expiry_date({earned}));"
        )
    package = PACKAGE_SQL.read_text(encoding="utf-8")
    try:
        lines = oracle("Compile and execute the checked-in Oracle package", f"""
alter session set nls_calendar = 'GREGORIAN';
alter session set nls_numeric_characters = '.,';
{package}
DECLARE
    valid_objects PLS_INTEGER;
    PROCEDURE emit_case(id VARCHAR2, points NUMBER, expiry DATE) IS
    BEGIN
        dbms_output.put_line('LEGACY_RULE|CASE|' || id || '|' || to_char(points, 'TM9') ||
                             '|' || to_char(expiry, 'YYYY-MM-DD"T"HH24:MI:SS'));
    END;
BEGIN
    SELECT COUNT(*) INTO valid_objects FROM user_objects
    WHERE object_name = 'PKG_POINT_CALC' AND status = 'VALID'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY');
    IF valid_objects <> 2 THEN
        raise_application_error(-20002, 'Oracle package compilation is invalid');
    END IF;
    dbms_output.put_line('LEGACY_RULE|META|' || pkg_point_calc.c_rule_id ||
        '|' || pkg_point_calc.c_program_id || '|' || pkg_point_calc.c_base_rate_bps ||
        '|' || pkg_point_calc.c_sync_expire_limit || '|' || pkg_point_calc.c_budget_shard_count ||
        '|' || pkg_point_calc.c_kbn_earn);
{chr(10).join(calls)}
END;
/
""")
    finally:
        oracle("Remove the test package", """
BEGIN
    EXECUTE IMMEDIATE 'DROP PACKAGE LEGACY_LOYALTY.PKG_POINT_CALC';
EXCEPTION WHEN OTHERS THEN
    IF SQLCODE <> -4043 THEN RAISE; END IF;
END;
/
""")
    if len(lines) != len(cases) + 1 or len(lines[0]) != 7 or lines[0][0] != "META":
        raise ValueError("Oracle package did not emit one metadata row and all requested case rows")
    for row, (case, _, _) in zip(lines[1:], cases, strict=True):
        if len(row) != 4 or row[:2] != ["CASE", case["id"]]:
            raise ValueError(f"{case['id']}: missing or malformed Oracle package observation")
    return lines[0][1:], [(row[1], int(row[2]), row[3] or None) for row in lines[1:]]


SNAPSHOT_SQL = """
SELECT jsonb_agg(jsonb_build_object(
    'id', s.id, 'available', w.available_balance, 'initial_points', COALESCE(l.initial_points, 0),
    'remaining_points', COALESCE(l.remaining_points, 0),
    'expires_epoch', l.expires_epoch, 'net_points', t.net_points, 'kind', t.tx_kind,
    'lookup_points', x.net_points, 'lookup_kind', x.tx_kind,
    'entry_delta', le.delta_points, 'entry_reason', le.reason
) ORDER BY s.id COLLATE "C")
FROM legacy_oracle.release_rule_case s
JOIN loyalty.wallet w ON w.tenant_id = 'tenant-retail-a' AND w.wallet_id = 'w_ora_' || s.member_id
LEFT JOIN loyalty.point_lot l ON l.tenant_id = w.tenant_id AND l.wallet_id = w.wallet_id
    AND l.source_tx_id = 'ora_tx_' || s.member_id
LEFT JOIN loyalty.ledger_tx t ON t.tenant_id = w.tenant_id AND t.wallet_id = w.wallet_id
    AND t.tx_id = 'ora_tx_' || s.member_id
LEFT JOIN loyalty.tx_lookup x ON x.tenant_id = w.tenant_id AND x.wallet_id = w.wallet_id
    AND x.tx_id = 'ora_tx_' || s.member_id AND x.target_lot_id = l.lot_id
LEFT JOIN loyalty.lot_entry le ON le.tenant_id = w.tenant_id AND le.wallet_id = w.wallet_id
    AND le.tx_id = 'ora_tx_' || s.member_id AND le.lot_id = l.lot_id
"""


def _observe_postgres(pg_dsn, observations, metadata, model):
    psql = shutil.which("psql")
    if not psql or not pg_dsn or not pg_dsn.strip():
        raise ValueError("Legacy rule translation requires psql and a disposable PostgreSQL 17 DSN")

    def postgres(label, *args, script=None, expect_error=None):
        result = subprocess.run(
            [psql, "-XwqAt", "-v", "ON_ERROR_STOP=1", "--dbname", pg_dsn, *args],
            cwd=ROOT, input=script, text=True, capture_output=True, timeout=45,
        )
        if expect_error and result.returncode and expect_error in result.stderr:
            return None
        if result.returncode or expect_error:
            raise ValueError(f"{label}: PostgreSQL did not produce the expected result: {result.stderr.strip()}")
        return result.stdout

    version = postgres("PostgreSQL version", "-c", "SHOW server_version_num").strip()
    if int(version) // 10000 != 17:
        raise ValueError(f"Legacy rule translation requires PostgreSQL 17, got {version!r}")
    database = f"legacy_rule_release_{uuid4().hex}"
    postgres("Create private legacy rule fixture database", "-c",
             f"CREATE DATABASE {database} TEMPLATE template0 LOCALE_PROVIDER libc LOCALE 'C' ENCODING 'UTF8'")
    try:
        postgres("Restrict private legacy rule fixture database", "-c",
                 f"REVOKE CONNECT, TEMPORARY ON DATABASE {database} FROM PUBLIC")
        connect = f"\\connect -reuse-previous=on {database}\n"
        postgres(
            "Load Oracle observations into staging", "-v", f"observations={json.dumps(observations)}", "-f", "-",
            script=connect + (
                "BEGIN;\nSET LOCAL legacy_oracle.seed_rehearsal = 'off';\n"
                "\\ir db/migrations/001_ledger.sql\n"
                "\\ir db/migrations/002_partitions.sql\n"
                "\\ir migration/oracle/legacy_staging.sql\n"
                f"\\ir {FIXTURE_SQL}\nCOMMIT;\n"
            ),
        )
        for cutoff, field in ((CUTOFF_BEFORE, "available_before"), (CUTOFF_AT, "available_at")):
            snapshot = postgres(
                f"Build ledger at {cutoff}", "-f", "-", script=connect + (
                    "SET TIME ZONE 'America/Los_Angeles';\n"
                    f"SET legacy_oracle.cutover_at = '{cutoff}';\n\\ir {BUILD_SQL}\n{SNAPSHOT_SQL};\n"
                ),
            )
            rows = json.loads(snapshot)
            _equal("PostgreSQL case IDs", [r["id"] for r in rows], sorted(model))
            for row in rows:
                expected = model[row["id"]]
                credit = expected["initial_points"]
                tx_points, kind = (credit, "EARN") if credit else (None, None)
                _equal(
                    f"PostgreSQL {row['id']} {cutoff}", row,
                    dict(id=row["id"], available=expected[field], initial_points=credit, remaining_points=credit,
                         expires_epoch=expected["expires_epoch"], net_points=tx_points, kind=kind,
                         lookup_points=tx_points, lookup_kind=kind, entry_delta=tx_points, entry_reason=kind),
                )
        row = postgres("Read imported legacy rule configuration", "-f", "-", script=connect + """
SELECT jsonb_build_array(r.rule_id, r.program_id, r.base_earn_rate_bps, r.rounding_mode,
       r.expiration_policy, r.rule_dsl_json->'sync_expire_chunk_limit',
       r.rule_dsl_json->'budget_shard_count', r.rule_dsl_json->'source')
FROM loyalty.rule_version r
JOIN loyalty.program p USING (tenant_id, program_id)
WHERE r.tenant_id = 'tenant-retail-a' AND r.version_no = 1;
""")
        rule, program, rate, sync_limit, shards, kind = metadata
        _equal("Imported Oracle earn kind", kind, "10")
        _equal("Imported Oracle rule", json.loads(row),
               [rule, program, int(rate), "FLOOR", "END_OF_MONTH_PLUS_12M",
                int(sync_limit), int(shards), "LEGACY_LOYALTY.PKG_POINT_CALC"])
        postgres(
            "Reject contradictory raw and normalized expiry", "-f", "-", script=connect + (
                f"SET legacy_oracle.cutover_at = '{CUTOFF_AT}';\n"
                "UPDATE legacy_oracle.t_point_zan_ym SET expires_dt = expires_dt + INTERVAL '1 second';\n"
                f"\\ir {BUILD_SQL}\n"
            ), expect_error="Oracle inclusive expiry disagrees with the expiry month or exclusive timestamp",
        )
    finally:
        postgres("Drop private legacy rule fixture database", "-c", f"DROP DATABASE {database} WITH (FORCE)")


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    oracle = _oracle_client()  # Missing Oracle is a blocker, not an empty/successful case set.
    cases = _cases()
    model = _run_lean(lean_binary, cases)
    metadata, source = _observe_oracle(oracle, cases)
    observations = []
    for idx, ((case, earned_at, _), (case_id, points, expiry)) in enumerate(zip(cases, source, strict=True), 1):
        date = datetime.fromisoformat(expiry) if expiry else None
        if date and (date.hour or date.minute or date.second or date.microsecond or date.tzinfo):
            raise ValueError(f"{case_id}: Oracle expiry DATE was not date-only")
        _equal(f"Oracle {case_id} points", points, model[case_id]["calculated_points"])
        _equal(f"Oracle {case_id} inclusive expiry",
               dict(year=date.year, month=date.month, day=date.day) if date else None,
               model[case_id]["inclusive_expiry"])
        observations.append(
            dict(id=case_id, member_id=f"RULE{idx:03d}", amount_jpy=case["amount_jpy"],
                 earned_at=f"{earned_at}+09:00" if earned_at else None,
                 inclusive=date.date().isoformat() if date else None,
                 credit=points if case["historical_credit"] is None else case["historical_credit"],
                 earn_kind=metadata[-1]),
        )
    _observe_postgres(pg_dsn, observations, metadata, model)
    return {*model, "legacy-rule-conflicting-expiry"}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pg-dsn", default=os.environ.get("TEST_DATABASE_URL") or os.environ.get("PG_DSN"))
    parser.add_argument("--lean-binary", type=Path, default=ROOT / "formal/.lake/build/bin/loyalty-oracle")
    args = parser.parse_args()
    if not args.pg_dsn:
        parser.error("A disposable PostgreSQL 17 DSN is required")
    try:
        print(json.dumps(sorted(run_release_cases(args.pg_dsn, args.lean_binary.resolve()))))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Legacy rule conformance failed: {error}\n")
