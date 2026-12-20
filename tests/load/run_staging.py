#!/usr/bin/env python3
import argparse
import base64
import hashlib
import http.client
import json
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ID = re.compile(r"[A-Za-z0-9_-]{1,40}")
TENANT = re.compile(r"[A-Za-z0-9_.@:-]{1,128}")
DNS_LABEL = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
ACA_DOMAIN = rf"(?:{DNS_LABEL}\.)+japaneast\.azurecontainerapps\.io"
LOAD_ROLES = {"loyalty.read", "loyalty.write"}
HTTP_BUDGET = {"smoke": 90, "hot": 90, "formal": 1230, "replay": 90}
MAX_TOKEN_LIFETIME = 1800
MAX_RESPONSE_BYTES = 64 * 1024
FORMAL_EVIDENCE_SCHEMA = 2
FORMAL_SUMMARY_PREFIX = b"LOYALTY_FORMAL_K6_SUMMARY "
FORMAL_CHECKS = {"earn": "formal earn committed", "redeem": "formal redeem committed",
                 "balance": "balance loaded from real API"}


def setting(env, name, pattern):
    value = env.get(name, "")
    if not pattern.fullmatch(value):
        raise ValueError(f"Missing or invalid {name}")
    return value


def internal_host(env, name, app):
    origin = setting(env, name, re.compile(rf"https://loyalty-{app}\.internal\.{ACA_DOMAIN}/?"))
    return origin.removeprefix("https://").removesuffix("/")


def bearer(env, name, tenant, roles, minimum_remaining):
    token = env.get(name, "")
    if len(token) > 4096 or not re.fullmatch(r"[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+){2}", token):
        raise ValueError(f"{name} must be a short-lived JWT supplied as a secret")

    def decode(part):
        return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))

    try:
        encoded_header, encoded_claims, _ = token.split(".")
        header, claims = decode(encoded_header), decode(encoded_claims)
        if not isinstance(header, dict) or not isinstance(claims, dict):
            raise ValueError()
        issued, expires = claims["iat"], claims["exp"]
        now = int(time.time())
        not_before = claims.get("nbf", issued)
        token_roles = claims["roles"]
        if (header.get("alg") != "HS256" or claims["tenant_id"] != tenant
                or not TENANT.fullmatch(claims["sub"]) or "approval" in claims
                or not isinstance(token_roles, list) or set(token_roles) != roles
                or any(type(stamp) is not int for stamp in (issued, expires, not_before))
                or not (issued <= now and not_before <= now
                        and now + minimum_remaining <= expires <= issued + MAX_TOKEN_LIFETIME)):
            raise ValueError()
    except (KeyError, TypeError, ValueError):
        raise ValueError(f"{name} needs the staging tenant/roles, integer iat and exp, "
                         f"{minimum_remaining}s remaining and at most {MAX_TOKEN_LIFETIME}s lifetime") from None
    # This is only a scope/expiry preflight. The API authenticates the signature, issuer and audience.
    return token


def request(host, method, path, *, token=None, key=None, body=None, tenant=None):
    headers = {"Accept": "application/json"}
    if token is not None:
        headers["Authorization"] = f"Bearer {token}"
    if key is not None:
        headers["Idempotency-Key"] = key
    if tenant is not None:
        headers["X-Tenant-Id"] = tenant
    if body is not None:
        headers["Content-Type"] = "application/json"
        body = canonical_json(body)
    # HTTPSConnection uses system TLS/hostname checks and cannot follow redirects or honor proxy env vars.
    conn = http.client.HTTPSConnection(host, timeout=5)
    try:
        conn.request(method, path, body=body, headers=headers)
        response = conn.getresponse()
        data = response.read(MAX_RESPONSE_BYTES + 1)
        if len(data) > MAX_RESPONSE_BYTES:
            raise ValueError("Oversized HTTPS response")
        return response.status, response.headers, data
    finally:
        conn.close()


def expect(label, response, status):
    observed, headers, body = response
    if observed != status:
        raise ValueError(f"{label}: expected HTTP {status}, got {observed}")
    return headers, body


def object_response(label, response):
    _, body = expect(label, response, 200)
    try:
        result = json.loads(body)
    except ValueError:
        raise ValueError(f"{label}: expected a JSON object") from None
    if not isinstance(result, dict):
        raise ValueError(f"{label}: expected a JSON object")
    return result


def snapshot(result, wallet_id, seq, balance, tenant=None):
    return (isinstance(result, dict) and result.get("wallet_id") == wallet_id
            and (tenant is None or result.get("tenant_id") == tenant)
            and type(result.get("wallet_seq")) is int and result["wallet_seq"] == seq
            and type(result.get("available_balance")) is int and result["available_balance"] == balance)


def smoke(api, bff, receiver, tenant, run_id, token):
    headers, _ = expect("BFF health", request(bff, "GET", "/healthz"), 200)
    if headers.get("X-BFF-Engine") != "rust-api-proxy":
        raise ValueError("BFF health did not use the Rust API proxy")
    if object_response("API health", request(api, "GET", "/healthz")).get("backend") != "postgresql":
        raise ValueError("API health did not report PostgreSQL")
    expect("receiver health", request(receiver, "GET", "/healthz"), 200)
    expect("anonymous receiver delivery", request(receiver, "POST", "/outbox"), 401)

    wallet_id = f"bench-smoke-{run_id}-0"
    wallet_path = f"/v1/wallets/{wallet_id}"
    payload = {"tx_id": wallet_id, "wallet_id": wallet_id, "lot_id": wallet_id,
               "points": 100, "expires_epoch": int(time.time()) + 86400}
    expect("anonymous API read", request(api, "GET", wallet_path), 401)
    expect("mismatched tenant", request(bff, "GET", wallet_path, token=token, tenant=tenant + "-other"), 403)
    expect("load role cannot adjust", request(api, "POST", "/v1/adjustments", token=token, body={}), 403)
    expect("load role cannot resolve reviews",
           request(api, "POST", f"/v1/reviews/{wallet_id}/resolve", token=token, body={}), 403)

    for host, replay in ((bff, False), (api, True)):
        result = object_response("smoke earn", request(host, "POST", "/v1/earns",
                                                        token=token, key=wallet_id, body=payload))
        if result.get("idempotent_replay") is not replay or not snapshot(result, wallet_id, 1, 100):
            raise ValueError("Smoke earn or idempotent retry did not return the expected state")
    result = object_response("smoke wallet", request(bff, "GET", wallet_path, token=token))
    if not snapshot(result.get("wallet"), wallet_id, 1, 100, tenant):
        raise ValueError("Smoke wallet did not persist exactly one earn")
    emit({"stage": "smoke", "run_id": run_id, "new_writes": 1, "api_replays": 1,
          "outbox_event_id": f"tx:{wallet_id}", "delivery_verified": False})


def canonical_json(record):
    return json.dumps(record, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("ascii")


def emit(record):
    print(canonical_json(record).decode("ascii"), flush=True)


def replay_manifest(tenant, run_id, expires):
    wallet_id = f"bench-replay-{run_id}"
    earn, redeem, returned = (f"{wallet_id}-{name}" for name in ("earn", "redeem", "return"))
    commands = [
        ("earns", earn, {"lot_id": earn, "points": 100, "expires_epoch": expires}, 100),
        ("redemptions", redeem, {"points": 40}, 60),
        ("returns", returned, {"ref_tx_id": redeem, "mode": "PARTIAL_RETURN", "points": 15}, 75),
    ]
    return {
        "schema": 1, "tenant_id": tenant, "run_id": run_id, "wallet_id": wallet_id,
        "commands": [
            {"path": f"/v1/{endpoint}", "idempotency_key": tx_id, "balance_after": balance,
             "body": {"tx_id": tx_id, "wallet_id": wallet_id, **body}}
            for endpoint, tx_id, body, balance in commands
        ],
    }


def replay_check(api, token, manifest, digest):
    wallet_id, tenant, run_id = (manifest[name] for name in ("wallet_id", "tenant_id", "run_id"))
    commands = manifest["commands"]
    wallet_path = f"/v1/wallets/{wallet_id}"

    def prefix_length(response):
        result = object_response("synthetic replay wallet", response)
        wallet = result.get("wallet")
        seq = wallet.get("wallet_seq") if isinstance(wallet, dict) else None
        txs = result.get("recent_transactions")
        if (type(seq) is not int or not 1 <= seq <= len(commands)
                or not snapshot(wallet, wallet_id, seq, commands[seq - 1]["balance_after"], tenant)
                or not isinstance(txs, list) or len(txs) != seq
                or {tx.get("tx_id") for tx in txs if isinstance(tx, dict)}
                != {command["idempotency_key"] for command in commands[:seq]}):
            raise ValueError("Synthetic replay wallet does not match a manifest prefix")
        return seq

    before = request(api, "GET", wallet_path, token=token)
    existing = 0 if before[0] == 404 else prefix_length(before)
    for seq, command in enumerate(commands, start=1):
        current_seq = max(seq, existing)
        for retry in (False, True):
            result = object_response("synthetic replay command", request(
                api, "POST", command["path"], token=token, key=command["idempotency_key"], body=command["body"]))
            # The API reports the current wallet state on replay, not the original post-command snapshot.
            if (result.get("idempotent_replay") is not (retry or seq <= existing)
                    or not snapshot(result, wallet_id, current_seq, commands[current_seq - 1]["balance_after"])):
                raise ValueError(f"Synthetic replay command {seq} or retry diverged")
    if prefix_length(request(api, "GET", wallet_path, token=token)) != len(commands):
        raise ValueError("Synthetic replay did not persist every command")
    emit({"stage": "replay", "run_id": run_id, "manifest_sha256": digest,
          "new_writes": len(commands) - existing, "previously_committed": existing,
          "idempotent_retries": len(commands)})


def formal_summary(stdout, identity, gate):
    lines = [line.removeprefix(FORMAL_SUMMARY_PREFIX) for line in stdout.splitlines()
             if line.startswith(FORMAL_SUMMARY_PREFIX)]
    if len(lines) != 1:
        raise ValueError("Expected exactly one formal k6 summary")
    try:
        summary = json.loads(lines[0])
    except ValueError:
        raise ValueError("Invalid formal k6 summary JSON") from None
    if not isinstance(summary, dict) or any(
        type(summary.get(key)) is not type(value) or summary[key] != value for key, value in identity.items()
    ):
        raise ValueError("Formal k6 summary does not match the run, fixture or workload")

    def number(source, key, *, count=False):
        value = source[key]
        if type(value) not in ((int,) if count else (int, float)) or not 0 <= value < float("inf"):
            raise ValueError(f"Invalid k6 summary number: {key}")
        return value

    def metric(name, kind, unit):
        item = summary["metrics"][name]
        if (item["type"], item["contains"]) != (kind, unit):
            raise ValueError(f"Unexpected k6 metric type: {name}")
        return item

    outcomes = {}

    def verify_thresholds(name, item, expected):
        actual = item["thresholds"]
        if set(actual) != set(expected) or any(actual[expression]["ok"] is not ok
                                               for expression, ok in expected.items()):
            raise ValueError(f"Missing or inconsistent k6 thresholds: {name}")
        outcomes[name] = expected

    def counter(name, limit):
        item = metric(name, "counter", "default")
        count = number(item["values"], "count", count=True)
        verify_thresholds(name, item, {f"count=={limit}": count == limit})
        return count

    expected_commits = identity["write_rate_per_second"] * identity["duration_seconds"]
    observed = counter("loyalty_committed_writes", expected_commits)
    dropped = counter("dropped_iterations", 0)
    raw_checks = summary["checks"]
    checks = {check["name"]: check for check in raw_checks}
    if len(checks) != len(raw_checks) or set(checks) != set(FORMAL_CHECKS.values()):
        raise ValueError("Missing or duplicate formal operation checks")
    operations = {}
    for operation, check_name in FORMAL_CHECKS.items():
        name = f"loyalty_{operation}_duration_ms"
        item = metric(name, "trend", "time")
        values = item["values"]
        p95, p99 = (number(values, stat) for stat in ("p(95)", "p(99)"))
        samples = number(values, "count", count=True)
        passed = number(checks[check_name], "passes", count=True)
        failed = number(checks[check_name], "fails", count=True)
        if samples == 0 or samples != passed + failed or p95 > p99:
            raise ValueError(f"Missing or inconsistent k6 samples: {operation}")
        limits = gate["latency_ms"][operation]
        verify_thresholds(name, item, {f"p(95)<={limits['p(95)']}": p95 <= limits["p(95)"],
                                      f"p(99)<={limits['p(99)']}": p99 <= limits["p(99)"]})
        operations[operation] = {"p95_ms": p95, "p99_ms": p99, "samples": samples,
                                 "errors": failed, "error_rate": failed / samples}

    name = "loyalty_unexpected_error_rate"
    item = metric(name, "rate", "default")
    rate = number(item["values"], "rate")
    # k6 Rate "passes" are true samples; this metric adds true for an error.
    errors = number(item["values"], "passes", count=True)
    successes = number(item["values"], "fails", count=True)
    samples = sum(op["samples"] for op in operations.values())
    commits = sum(operations[op]["samples"] - operations[op]["errors"] for op in ("earn", "redeem"))
    if (errors != sum(op["errors"] for op in operations.values()) or errors + successes != samples
            or rate != errors / samples or observed != commits):
        raise ValueError("k6 error or commit counts do not match operation samples")
    limit = gate["unexpected_error_rate"]
    verify_thresholds(name, item, {f"rate<{limit}": rate < limit})
    duration = number(summary, "k6_test_duration_ms")
    complete = (duration >= identity["duration_seconds"] * 1000
                and all(op["samples"] == expected_commits // 2 for op in operations.values()))
    return {"observed_commits": observed, "dropped_iterations": dropped, "operations": operations,
            "unexpected_error_rate": rate, "k6_test_duration_ms": duration, "thresholds": outcomes,
            "workload_complete": complete}


def run_load(stage, env, host, token, tenant, run_id):
    # Avoid inherited k6 overrides, TLS/proxy flags, cloud output and unrelated secrets.
    child_env = {"PATH": os.defpath, "HOME": str(HERE),
                 "LEDGER_BASE_URL": f"https://{host}", "LEDGER_BEARER_TOKEN": token, "LOAD_RUN_ID": run_id}
    command = ["/usr/local/bin/k6", "run", "--quiet", "--no-color", "--log-output=none"]
    if stage == "hot":
        result = subprocess.run([*command, str(HERE / "k6_hot_wallet_20x.js")],
                                env=child_env, timeout=HTTP_BUDGET[stage], check=False)
        emit({"stage": stage, "run_id": run_id, "k6_exit_code": result.returncode})
        return result.returncode if result.returncode >= 0 else 1

    fixture_id = setting(env, "LOAD_FIXTURE_ID", ID)
    gate = json.loads((HERE / "formal_load.json").read_text(encoding="utf-8"))
    identity = {"run_id": run_id, "fixture_id": fixture_id, "fixture_mode": "external",
                **{key: gate[key] for key in ("write_rate_per_second", "duration_seconds")}}
    child_env.update(LOAD_EXTERNAL_FIXTURE="1", LOAD_FIXTURE_ID=fixture_id, LOAD_FORMAL_EVIDENCE="1")
    # Pin the v2.4.0 handleSummary input shape and request actual Trend sample counts.
    result = subprocess.run([*command, "--no-usage-report", "--new-machine-readable-summary=false",
                             "--summary-trend-stats=count,p(95),p(99)", str(HERE / "k6_stamp_300tps.js")],
                            env=child_env, timeout=HTTP_BUDGET[stage], check=False, stdout=subprocess.PIPE)
    record = {"schema": FORMAL_EVIDENCE_SCHEMA, "stage": "formal", "tenant_id": tenant,
              **identity, "k6_exit_code": result.returncode,
              "expected_commits": gate["write_rate_per_second"] * gate["duration_seconds"], "status": "failed"}
    try:
        evidence = formal_summary(result.stdout or b"", identity, gate)
    except (KeyError, TypeError):
        record["summary_error"] = "Incomplete or malformed formal k6 summary"
    except ValueError as error:
        record["summary_error"] = str(error)
    else:
        record.update(evidence)
        if (result.returncode == 0 and evidence["workload_complete"]
                and all(all(verdicts.values()) for verdicts in evidence["thresholds"].values())):
            record["status"] = "passed"
    emit(record)
    return result.returncode if result.returncode > 0 else int(record["status"] != "passed")


def deadline(_sig, _frame):
    raise TimeoutError("HTTPS stage exceeded its deadline")


def run_http(stage, env):
    if any(name in env for name in ("PG_VERIFY_DSN", "PG_DSN", "PG_ADMIN_DSN", "OUTBOX_DELIVERY_TOKEN",
                                    "LOYALTY_AUTH_HS256_KEY")):
        raise ValueError("Remove database credentials, the relay bearer and the signing key from HTTP executions")
    tenant = setting(env, "TENANT_ID", TENANT)
    run_id = setting(env, "LOAD_RUN_ID", ID)
    host = internal_host(env, "LEDGER_BASE_URL", "api")
    token = bearer(env, "LEDGER_BEARER_TOKEN", tenant, LOAD_ROLES, HTTP_BUDGET[stage] + 15)
    if stage in ("hot", "formal"):
        return run_load(stage, env, host, token, tenant, run_id)
    previous = signal.signal(signal.SIGALRM, deadline)
    signal.alarm(HTTP_BUDGET[stage])
    try:
        if stage == "smoke":
            bff = internal_host(env, "BFF_BASE_URL", "web")
            receiver = internal_host(env, "RECEIVER_BASE_URL", "receiver")
            if not (host.split(".", 1)[1] == bff.split(".", 1)[1] == receiver.split(".", 1)[1]):
                raise ValueError("Smoke origins must be in the same ACA environment")
            smoke(host, bff, receiver, tenant, run_id, token)
        else:
            manifest, digest = manifest_record(env)
            if env.get("REPLAY_MANIFEST_SHA256") != digest:
                raise ValueError("REPLAY_MANIFEST_SHA256 does not match the retained synthetic manifest")
            replay_check(host, token, manifest, digest)
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)
    return 0


def manifest_record(env):
    tenant = setting(env, "TENANT_ID", TENANT)
    run_id = setting(env, "LOAD_RUN_ID", ID)
    expires = int(setting(env, "REPLAY_EXPIRES_EPOCH", re.compile(r"[1-9][0-9]{0,9}")))
    now = int(time.time())
    if not now + 105 <= expires <= now + 7 * 86400:
        raise ValueError("REPLAY_EXPIRES_EPOCH must be 105 seconds to seven days in the future")
    manifest = replay_manifest(tenant, run_id, expires)
    return manifest, hashlib.sha256(canonical_json(manifest)).hexdigest()


def main(argv=None):
    parser = argparse.ArgumentParser(description="Run one bounded synthetic staging gate.")
    parser.add_argument("stage", nargs="?", default="verify",
                        choices=("smoke", "hot", "formal", "verify", "verify-smoke", "compare",
                                 "replay-manifest", "replay"))
    parser.add_argument("--evidence-dir", type=Path)
    parser.add_argument("--scope", choices=("formal", "smoke"), help="select the offline compare scope")
    args = parser.parse_args(argv)
    try:
        if args.stage in ("verify", "verify-smoke", "compare"):
            from verify_staging import main as verify

            if "LEDGER_BEARER_TOKEN" in os.environ:
                raise ValueError("Do not give the evidence verifier API tokens")
            mode = "compare" if args.stage == "compare" else "verify"
            scope = "smoke" if args.stage == "verify-smoke" else args.scope or "formal"
            if args.scope and mode != "compare":
                raise ValueError("--scope is only valid for compare")
            options = [mode, "--scope", scope]
            if args.evidence_dir is not None:
                options += ["--evidence-dir", str(args.evidence_dir)]
            return verify(options)
        if args.evidence_dir is not None or args.scope is not None:
            raise ValueError("Evidence directory and scope only apply to verification")
        if args.stage == "replay-manifest":
            manifest, digest = manifest_record(os.environ)
            emit({"manifest_sha256": digest, "manifest": manifest})
            return 0
        return run_http(args.stage, os.environ)
    except ValueError as error:
        print(f"Staging {args.stage} failed: {error}", file=sys.stderr)
    except (OSError, http.client.HTTPException, subprocess.TimeoutExpired) as error:
        # Do not log request/response data or child-process environment.
        print(f"Staging {args.stage} failed: {type(error).__name__}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
