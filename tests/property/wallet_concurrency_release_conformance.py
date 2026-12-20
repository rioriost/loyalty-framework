"""Require overlapping, serialized calls to the real PostgreSQL posting boundary."""

from concurrent.futures import ThreadPoolExecutor
import json
import shutil
from time import monotonic, sleep
from uuid import uuid4

from wallet_atomicity_release_conformance import _PsqlSession, _WRITER, _equal, _psql, _run


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    psql = shutil.which("psql")
    if not psql or not pg_dsn:
        raise ValueError("Wallet concurrency requires psql and a migrated disposable PostgreSQL 17")
    verified = set()
    for label, kind, amounts in (
        ("wallet-concurrent-earn", "Earn", (11, 13)),
        ("wallet-concurrent-redeem", "Redeem", (4, 5)),
        ("wallet-concurrent-double-spend", "Redeem", (7, 7)),
    ):
        _verify(psql, pg_dsn, lean_binary, label, kind, amounts)
        verified.add(label)
    return verified


def _verify(psql, pg_dsn, lean, label, kind, amounts):
    tenant = f"{label}-{uuid4().hex}"
    wallet = {"wallet_seq": 1, "available_balance": 10}
    commands = [
        {
            "kind": op, "points": points, "tx_id": tx, "idempotency_key": tx, "tx_time": 1700000000,
            **({"lot_id": tx, "expires_at": 1700000600} if op == "Earn" else {}),
        }
        for op, points, tx in (("Earn", 10, "seed"), (kind, amounts[0], "first"), (kind, amounts[1], "second"))
    ]
    predicted = json.loads(_run(
        f"{label} Lean model", [str(lean), "--release-model", "wallet-concurrency"],
        json.dumps({"wallet": wallet, "commands": commands[1:]}),
    ))
    _equal(f"{label} model outcome count", len(predicted), 2)
    args = _psql(psql, pg_dsn)
    for name, value in dict(zip(("seed", "first", "second"), map(json.dumps, commands), strict=True)).items():
        args.extend(("-v", f"{name}={value}"))
    args.extend(("-v", f"tenant={tenant}"))

    def post(variable):
        return f"""
SELECT loyalty.post_wallet_command(:'tenant', 'wallet', :'{variable}'::jsonb)::text;
"""

    fields = ("status", "error_code", "wallet_seq", "available_balance")

    def check(step, values, expected):
        line, = values
        observed = json.loads(line)
        _equal(f"{label} {step}", {field: observed[field] for field in fields}, expected)

    with (_PsqlSession(f"{label} first", args) as first,
          _PsqlSession(f"{label} second", args) as second,
          _PsqlSession(f"{label} monitor", args) as monitor):
        version, = monitor.query("SHOW server_version_num;")
        _equal(f"{label} database major version", int(version) // 10000, 17)
        check("seed", first.query(_WRITER + post("seed") + "COMMIT;"),
              {"status": "OK", "error_code": None, **wallet})
        first.query(_WRITER)
        second.query(_WRITER)
        identity = "SELECT pg_backend_pid(), current_user;"
        first_identity, = first.query(identity)
        second_identity, = second.query(identity)
        first_pid, first_role = first_identity.split("|")
        second_pid, second_role = second_identity.split("|")
        _equal(f"{label} production posting roles", (first_role, second_role), ("loyalty_app_role", "loyalty_app_role"))
        if first_pid == second_pid:
            raise ValueError(f"{label}: concurrent posts must use different PostgreSQL backends")
        check("first post", first.query(post("first")), predicted[0])
        with ThreadPoolExecutor(max_workers=1) as executor:
            in_flight = executor.submit(second.query, post("second"))
            deadline = monotonic() + 3
            while monotonic() < deadline and not in_flight.done():
                blocking, = monitor.query(f"SELECT {int(first_pid)} = ANY(pg_blocking_pids({int(second_pid)}));")
                if blocking == "t":
                    break
                sleep(0.02)
            else:
                raise ValueError(f"{label}: second post did not wait for the first transaction")
            first.query("COMMIT;")
            check("second post after handoff", in_flight.result(timeout=5), predicted[1])
        second.query("COMMIT;")
        actual, = monitor.query("""
SELECT jsonb_build_object(
    'wallet_seq', w.wallet_seq,
    'available_balance', w.available_balance,
    'lot_balance', (SELECT SUM(remaining_points)
        FROM loyalty.point_lot l WHERE l.tenant_id = w.tenant_id AND l.wallet_id = w.wallet_id),
    'committed', (SELECT jsonb_agg(jsonb_build_array(t.tx_id, t.wallet_seq) ORDER BY t.wallet_seq)
        FROM loyalty.transaction_record t WHERE t.tenant_id = w.tenant_id AND t.wallet_id = w.wallet_id)
)
FROM loyalty.wallet w WHERE w.tenant_id = :'tenant' AND w.wallet_id = 'wallet';
""")
        final = predicted[-1]
        committed = [["seed", 1]] + [
            [cmd["tx_id"], outcome["wallet_seq"]]
            for cmd, outcome in zip(commands[1:], predicted, strict=True) if outcome["status"] == "OK"
        ]
        _equal(f"{label} committed wallet and ledger", json.loads(actual), {
            "wallet_seq": final["wallet_seq"], "available_balance": final["available_balance"],
            "lot_balance": final["available_balance"], "committed": committed,
        })
