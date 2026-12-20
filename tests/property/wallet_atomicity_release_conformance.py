"""Check MVCC visibility of real wallet posts against the Lean transaction model.

The DSN must point to a disposable PostgreSQL 17 test server. The late-failure
case requires CREATEDB (and privileges for the migrations): its deliberately
colliding Outbox row is only inserted into a newly migrated private database.
"""

from contextlib import contextmanager
from dataclasses import dataclass
import json
import os
from pathlib import Path
import selectors
import shutil
import subprocess
from time import monotonic
from uuid import uuid4


_ROOT = Path(__file__).resolve().parents[2]
_SNAPSHOT_SQL = _ROOT / "db" / "tests" / "wallet_posting_atomicity_snapshot.sql"
_ROLE = "loyalty_app_role"
_WALLET = "wallet-atomicity"
_TIMEOUT = 15
_META = """
SELECT jsonb_build_object(
    'version', current_setting('server_version_num')::integer,
    'database', current_database(),
    'pid', pg_backend_pid(),
    'role', current_user,
    'tenant', current_setting('app.tenant_id'),
    'isolation', current_setting('transaction_isolation'),
    'read_only', current_setting('transaction_read_only')
)::text;
"""
_READ = "SELECT pg_temp.wallet_posting_atomicity_snapshot(:'tenant')::text;"
_POST = "SELECT loyalty.post_wallet_command(:'tenant', :'wallet', :'command'::jsonb)->>'status';"
_ENTER = """
SET LOCAL ROLE loyalty_app_role;
SET LOCAL app.tenant_id = :'tenant';
SET LOCAL statement_timeout = '5s';
SET LOCAL lock_timeout = '5s';
"""
_WRITER = "BEGIN ISOLATION LEVEL READ COMMITTED;\n" + _ENTER
_READER = "BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY;\n" + _ENTER


@dataclass(frozen=True)
class _Case:
    id: str
    seed: tuple[dict, ...]
    command: dict
    ending: str


def _command(step, kind, tx_id, points, **fields):
    return {
        "step": step, "kind": kind, "tx_id": tx_id, "idempotency_key": f"key:{tx_id}",
        "tx_time": 1_700_000_000 + step, "points": points, **fields,
    }


def _cases():
    earned = _command(1, "Earn", "earn", 10, lot_id="lot", expires_at=1_700_000_500)
    redeemed = _command(2, "Redeem", "redeem", 7)
    clawed = _command(3, "Clawback", "clawback", 6, ref_tx_id="earn", target_lot_id="lot")
    return (
        _Case("wallet-atomicity-earn-commit", (), earned, "commit"),
        _Case("wallet-atomicity-review-commit", (earned, redeemed), clawed, "commit"),
        _Case("wallet-atomicity-review-rollback", (earned, redeemed), clawed, "rollback"),
        _Case("wallet-atomicity-outbox-failure", (earned, redeemed), clawed, "outbox-failure"),
    )


def _psql(psql, dsn):
    return [psql, "-XqAtw", "-v", "ON_ERROR_STOP=1", "--dbname", dsn]


def _run(label, argv, sql=None):
    try:
        proc = subprocess.run(argv, input=sql, text=True, capture_output=True, timeout=30)
    except subprocess.TimeoutExpired:
        raise ValueError(f"{label}: timed out") from None
    if proc.returncode:
        raise ValueError(f"{label}: {proc.stderr.strip()}")
    return proc.stdout


class _PsqlSession:
    """Keep a real backend transaction open between independent connections' queries."""

    def __init__(self, label, argv):
        self.label = label
        self.process = subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
        )
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.buffer = b""

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.selector.close()
        self.process.stdin.close()
        try:
            self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.process.stdout.close()

    def query(self, sql):
        marker = f"atomicity-{uuid4().hex}"
        lines = []
        try:
            self.process.stdin.write(f"{sql.rstrip()}\n\\echo {marker}\n".encode())
            self.process.stdin.flush()
        except BrokenPipeError:
            raise ValueError(f"{self.label}: psql connection closed") from None
        deadline = monotonic() + _TIMEOUT
        while True:
            while b"\n" in self.buffer:
                raw, self.buffer = self.buffer.split(b"\n", 1)
                line = raw.decode()
                if line == marker:
                    return lines
                lines.append(line)
            if not self.selector.select(max(0, deadline - monotonic())):
                raise ValueError(f"{self.label}: timed out waiting for psql")
            chunk = os.read(self.process.stdout.fileno(), 65536)
            if not chunk:
                raise ValueError(f"{self.label}: psql closed unexpectedly:\n" + "\n".join(lines))
            self.buffer += chunk


def _equal(label, actual, expected):
    if json.dumps(actual, sort_keys=True) != json.dumps(expected, sort_keys=True):
        raise ValueError(f"{label}: expected {expected!r}, got {actual!r}")


def _snapshot(session):
    line, = session.query(_READ)
    return json.loads(line)


def _equal_snapshot(label, actual, expected):
    # Tables are unordered multisets. Nested arrays (especially deltas) are ordered.
    def canonical(snapshot):
        if snapshot is None:
            return None
        return {key: sorted(value, key=lambda row: json.dumps(row, sort_keys=True))
                if isinstance(value, list) else value for key, value in snapshot.items()}

    _equal(label, canonical(actual), canonical(expected))


def _identity(session, tenant, *, read_only, private_database):
    line, = session.query(_META)
    info = json.loads(line)
    _equal(f"{session.label} PostgreSQL major version", info["version"] // 10000, 17)
    _equal(f"{session.label} role", info["role"], _ROLE)
    _equal(f"{session.label} tenant", info["tenant"], tenant)
    _equal(f"{session.label} isolation", info["isolation"], "read committed")
    _equal(f"{session.label} read-only setting", info["read_only"], "on" if read_only else "off")
    if private_database is not None:
        _equal(f"{session.label} dedicated private database", info["database"], private_database)
    return info["pid"]


def _model(lean_binary, case, ending):
    payload = json.dumps({
        "wallet_id": _WALLET, "seed": case.seed, "command": case.command, "ending": ending,
    })
    model = json.loads(_run(
        f"{case.id} Lean model", [str(lean_binary), "--release-model", "wallet-posting-atomicity"], payload
    ))
    _equal(f"{case.id} Lean fields", sorted(model),
           ["observer_finished", "observer_pending", "sqlstate", "writer_pending"])
    return model


@contextmanager
def _private_database(psql, dsn):
    name = f"wallet_atomicity_{uuid4().hex}"
    argv = _psql(psql, dsn)
    _run("create private wallet atomicity database", argv, f"CREATE DATABASE {name} TEMPLATE template0;\n")
    try:
        _run("restrict private wallet atomicity database", argv, f"REVOKE CONNECT ON DATABASE {name} FROM PUBLIC;\n")
        connection = f"\\connect -reuse-previous=on {name}\n"
        for migration in sorted((_ROOT / "db" / "migrations").glob("*.sql")):
            _run(f"private wallet atomicity migration {migration.name}", argv, connection + migration.read_text())
        yield name
    finally:
        _run("drop private wallet atomicity database", argv, f"DROP DATABASE {name} WITH (FORCE);\n")


def _late_outbox_failure(writer):
    # Outbox uses transaction_timestamp() via its created_at default and PK.
    # Reserve the exact key in the writer's transaction; no schema changes or triggers.
    return writer.query(r"""
INSERT INTO loyalty.outbox (tenant_id, event_id, wallet_id, wallet_seq, event_type, payload_json)
VALUES (:'tenant', 'tx:' || (:'command'::jsonb->>'tx_id'), :'wallet', 0, 'TEST_COLLISION', '{}');
\set ON_ERROR_STOP off
\set VERBOSITY verbose
""" + _POST + r"""
\echo first :SQLSTATE
SELECT 1;
\echo next :SQLSTATE
\set VERBOSITY default
\set ON_ERROR_STOP on
""")


def _verify_case(psql, dsn, lean_binary, case, *, private_database=None):
    if (case.ending == "outbox-failure") != (private_database is not None):
        raise ValueError("Outbox fault injection requires a dedicated private database")
    label = case.id
    tenant = f"{label}-{uuid4().hex}"
    argv = _psql(psql, dsn)
    for name, value in {
        "tenant": tenant, "wallet": _WALLET, "seed": json.dumps(case.seed), "command": json.dumps(case.command),
    }.items():
        argv.extend(["-v", f"{name}={value}"])
    model = _model(lean_binary, case, case.ending)
    fixture = _SNAPSHOT_SQL.read_text()
    if private_database is not None:
        fixture = f"\\connect -reuse-previous=on {private_database}\n" + fixture
    with _PsqlSession(f"{label} writer", argv) as writer, _PsqlSession(f"{label} observer", argv) as observer:
        _equal(f"{label} writer setup", writer.query(fixture), [])
        _equal(f"{label} observer setup", observer.query(fixture), [])
        if case.seed:
            seeds = "\n".join(
                f"SELECT loyalty.post_wallet_command(:'tenant', :'wallet', "
                f"(:'seed'::jsonb)->{idx})->>'status';" for idx in range(len(case.seed))
            )
            _equal(f"{label} committed seed", writer.query(f"{_WRITER}{seeds}\nCOMMIT;"),
                   ["OK"] * len(case.seed))

        _equal(f"{label} observer begins", observer.query(_READER), [])
        observer_pid = _identity(observer, tenant, read_only=True, private_database=private_database)
        baseline = _snapshot(observer)
        _equal_snapshot(f"{label} baseline", baseline, model["observer_pending"])
        _equal(f"{label} writer begins", writer.query(_WRITER), [])
        if _identity(writer, tenant, read_only=False, private_database=private_database) == observer_pid:
            raise ValueError(f"{label}: observer must be an independent PostgreSQL backend")

        if case.ending == "outbox-failure":
            failure = _late_outbox_failure(writer)
            first = [line.removeprefix("first ") for line in failure if line.startswith("first ")]
            next_state = [line for line in failure if line.startswith("next ")]
            _equal(f"{label} SQLSTATE", first, [model["sqlstate"]])
            _equal(f"{label} transaction is aborted", next_state, ["next 25P02"])
            if not any("23505" in line and '"outbox_' in line for line in failure):
                raise ValueError(f"{label}: failure must occur at the real Outbox uniqueness constraint: {failure!r}")
            _equal(f"{label} unavailable writer view", model["writer_pending"], None)
        else:
            _equal(f"{label} post status", writer.query(_POST), ["OK"])
            _equal(f"{label} SQLSTATE", model["sqlstate"], None)
            _equal_snapshot(f"{label} writer sees staged effects", _snapshot(writer), model["writer_pending"])
        _equal_snapshot(f"{label} observer during post", _snapshot(observer), model["observer_pending"])

        end = "COMMIT;" if case.ending == "commit" else "ROLLBACK;"
        _equal(f"{label} transaction end", writer.query(end), [])
        _equal_snapshot(f"{label} observer after {end}", _snapshot(observer), model["observer_finished"])

        if case.ending != "commit":
            retry_model = _model(lean_binary, case, "commit")
            _equal(f"{label} retry begins", writer.query(_WRITER), [])
            _equal(f"{label} retry status", writer.query(_POST), ["OK"])
            _equal_snapshot(f"{label} retry stages the whole bundle", _snapshot(writer), retry_model["writer_pending"])
            _equal_snapshot(f"{label} retry before commit", _snapshot(observer), retry_model["observer_pending"])
            _equal(f"{label} retry commits", writer.query("COMMIT;"), [])
            _equal_snapshot(f"{label} retry after commit", _snapshot(observer), retry_model["observer_finished"])
        _equal(f"{label} observer commits", observer.query("COMMIT;"), [])


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    """Return case IDs only if real production posting matches all modeled cuts."""
    psql = shutil.which("psql")
    if not psql or not pg_dsn:
        raise ValueError("Wallet atomicity requires psql and a migrated disposable PostgreSQL 17")
    cases = _cases()
    for case in cases:
        if case.ending == "outbox-failure":
            with _private_database(psql, pg_dsn) as database:
                _verify_case(psql, pg_dsn, lean_binary, case, private_database=database)
        else:
            _verify_case(psql, pg_dsn, lean_binary, case)
    return {case.id for case in cases}
