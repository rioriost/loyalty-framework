"""Compare Lean Outbox traces with the production relay and PostgreSQL 17 migrations."""

from collections import deque
from contextlib import contextmanager
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import secrets
import shutil
import ssl
import subprocess
from threading import Thread
from uuid import uuid4


ROOT = Path(__file__).resolve().parents[2]
WORKER_OUTPUT = "OUTBOX_RELEASE_JSON:"


def case(case_id, events, steps, *, old_partition=False):
    return {
        "protocol_version": 1, "case_id": case_id, "old_partition": old_partition,
        "events": sorted(
            ({"id": event, "seq": seq, "watermark": watermark, "published": published}
             for event, seq, watermark, published in events),
            key=lambda row: row["id"],
        ),
        "steps": steps,
    }


def release_cases():
    return [
        case("outbox-expired-lease-retry", [("retry", 2, 1, False)], [
            {"op": "claim", "ticket": "first"},
            {"op": "claim", "ticket": "while-live"},
            {"op": "send", "ticket": "first", "status": 204},
            {"op": "advance", "seconds": 30},
            {"op": "ack", "ticket": "first"},
            {"op": "claim", "ticket": "replacement"},
            {"op": "ack", "ticket": "first"},
            {"op": "send", "ticket": "replacement", "status": 201},
            {"op": "ack", "ticket": "replacement"},
            {"op": "ack", "ticket": "replacement"},
            {"op": "claim", "ticket": "after-publish"},
        ]),
        case("outbox-http-success-only", [("deliverable", 2, 1, False)], [
            {"op": "tick", "ticket": "failed", "status": 503},
            {"op": "claim", "ticket": "while-live"},
            {"op": "advance", "seconds": 30},
            {"op": "tick", "ticket": "redirect", "status": 302},
            {"op": "advance", "seconds": 30},
            {"op": "tick", "ticket": "success", "status": 204},
            {"op": "tick", "ticket": "after-publish"},
        ]),
        case("outbox-watermark-retention", [
            ("below", 1, 2, False), ("equal", 2, 2, False),
            ("pending", 3, 2, False), ("published", 4, 2, True),
        ], [
            {"op": "claim", "ticket": "held"},
            {"op": "maintain"},
            {"op": "advance", "seconds": 30},
            {"op": "maintain"},
            {"op": "tick", "ticket": "completion", "status": 204},
            {"op": "tick", "ticket": "only-suppressed"},
            {"op": "maintain"},
        ], old_partition=True),
        case("outbox-retention-missing-wallet", [("orphan", 2, None, False)], [
            {"op": "tick", "ticket": "missing-wallet"},
            {"op": "maintain"},
        ], old_partition=True),
    ]


def run(args, *, cwd=ROOT, input=None, env=None, timeout=30):
    proc = subprocess.run(
        args, cwd=cwd, input=input, env=env, capture_output=True, text=True, timeout=timeout,
    )
    if proc.returncode:
        raise ValueError(f"Outbox {Path(args[0]).name} failed:\n{proc.stdout.strip()}\n{proc.stderr.strip()}")
    return proc.stdout


@contextmanager
def receiver(scratch, cases, requests, errors):
    run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
         "-subj", "/CN=Loyalty Outbox Release CA", "-addext", "basicConstraints=critical,CA:TRUE",
         "-keyout", "ca.key", "-out", "ca.pem"], cwd=scratch)
    run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
         "-subj", "/CN=loyalty-outbox-release", "-keyout", "receiver.key", "-out", "receiver.csr"], cwd=scratch)
    (scratch / "receiver.ext").write_text(
        "basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1\n"
    )
    run(["openssl", "x509", "-req", "-in", "receiver.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
         "-CAcreateserial", "-days", "1", "-extfile", "receiver.ext", "-out", "receiver.pem"], cwd=scratch)

    token = secrets.token_hex(32)
    plan = {trace["case_id"]: deque(step["status"] for step in trace["steps"] if "status" in step)
            for trace in cases}
    events = {trace["case_id"]: {row["id"]: row for row in trace["events"]} for trace in cases}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_POST(self):
            try:
                case_id = self.path.removeprefix("/events/")
                if not self.path.startswith("/events/") or self.headers["Authorization"] != f"Bearer {token}":
                    raise ValueError("Unexpected Outbox receiver path or credential")
                size = int(self.headers["Content-Length"])
                if not 0 < size <= 65536:
                    raise ValueError("Unexpected Outbox event size")
                body = json.loads(self.rfile.read(size))
                event_id = body["event_id"]
                tenant = body["tenant_id"]
                event = events[case_id][event_id]
                key = sha256(json.dumps([tenant, event_id], separators=(",", ":")).encode()).hexdigest()
                if (not tenant.startswith(f"outbox-release-{case_id}-")
                        or key != self.headers["Idempotency-Key"]
                        or body != {"tenant_id": tenant, "event_id": event_id, "wallet_id": f"wallet-{event_id}",
                                    "wallet_seq": event["seq"], "event_type": "EARN", "payload": {}}):
                    raise ValueError("Unexpected Outbox fixture event")
                status = plan[case_id].popleft()
                requests.append({"case_id": case_id, "event_id": event_id, "status": status})
            except (KeyError, IndexError, ValueError, TypeError, OSError) as error:
                errors.append(f"{self.path}: {error}")
                status = 400
            self.send_response(status)
            self.end_headers()

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(scratch / "receiver.pem", scratch / "receiver.key")
        server.socket = context.wrap_socket(server.socket, server_side=True)
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05})
        thread.start()
        try:
            yield {
                "OUTBOX_RELEASE_HTTPS_URL": f"https://127.0.0.1:{server.server_port}/events",
                "OUTBOX_DELIVERY_CA_FILE": str(scratch / "ca.pem"),
                "OUTBOX_DELIVERY_TOKEN": token,
            }
        finally:
            server.shutdown()
            thread.join()


def run_release_cases(pg_dsn, lean_binary) -> set[str]:
    """Require exact trace equality on disposable PG17 with release migrations applied in order."""
    if not pg_dsn:
        raise ValueError("Outbox release conformance requires a disposable PostgreSQL 17 DSN")
    cases = release_cases()
    expected = []
    expected_requests = []
    for trace in cases:
        result = json.loads(run(
            [str(Path(lean_binary).resolve()), "--release-model", "outbox"], input=json.dumps(trace),
        ))
        case_id = trace["case_id"]
        if (set(result) != {"protocol_version", "case_id", "steps", "requests"}
                or result["protocol_version"] != trace["protocol_version"]
                or result["case_id"] != case_id or len(result["steps"]) != len(trace["steps"])):
            raise ValueError(f"{case_id}: invalid Lean release-model response")
        expected_requests.extend({"case_id": case_id, **request} for request in result.pop("requests"))
        expected.append(result)

    scratch = ROOT / f".outbox-release-https-{uuid4().hex}"
    scratch.mkdir(mode=0o700)
    requests, errors = [], []
    try:
        fixtures = scratch / "traces.json"
        fixtures.write_text(json.dumps(cases))
        with receiver(scratch, cases, requests, errors) as settings:
            output = run(
                ["cargo", "test", "--locked", "-p", "loyalty-worker", "--bin", "loyalty-worker",
                 "relay::tests::release_model_conformance", "--", "--ignored", "--exact", "--nocapture"],
                env={**os.environ, **settings, "TEST_DATABASE_URL": pg_dsn, "OUTBOX_RELEASE_TRACES": str(fixtures)},
                timeout=600,
            )
    finally:
        shutil.rmtree(scratch)

    reports = [line.split(WORKER_OUTPUT, 1)[1] for line in output.splitlines() if WORKER_OUTPUT in line]
    if len(reports) != 1 or errors:
        raise ValueError(f"Outbox relay conformance produced {len(reports)} reports; HTTPS errors: {errors}")
    actual = json.loads(reports[0])
    if len(actual) != len(expected):
        raise ValueError(f"Outbox relay emitted {len(actual)} cases, expected {len(expected)}")
    for want, got in zip(expected, actual, strict=True):
        case_id = want["case_id"]
        if set(got) != set(want) or any(got[key] != want[key] for key in ("case_id", "protocol_version")):
            raise ValueError(f"{case_id}: unexpected Outbox relay report")
        if len(got["steps"]) != len(want["steps"]):
            raise ValueError(f"{case_id}: unexpected Outbox relay step count")
        for number, (want_step, got_step) in enumerate(zip(want["steps"], got["steps"], strict=True), 1):
            if got_step != want_step:
                raise ValueError(f"{case_id} step {number}: expected {want_step!r}, got {got_step!r}")
    if requests != expected_requests:
        raise ValueError(f"Outbox HTTPS requests: expected {expected_requests!r}, got {requests!r}")
    return {trace["case_id"] for trace in cases}
