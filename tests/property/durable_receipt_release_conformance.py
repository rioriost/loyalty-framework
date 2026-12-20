"""Compare Lean receipt traces with the staging receiver and disk-backed Azurite Table."""

import argparse
import asyncio
import base64
from contextlib import ExitStack, contextmanager
from datetime import datetime, timedelta, timezone
from hashlib import sha256
from http.client import HTTPConnection
import json
import multiprocessing
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import time
from uuid import uuid4


ROOT = Path(__file__).resolve().parents[2]
RECEIVER = ROOT / "tests" / "staging-receiver"
HOST = "127.0.0.1"
ACCOUNT = "loyaltyreceipttest"
TABLE = "ReleaseReceipts"
TABLE_OPTIONS = {"retry_total": 0, "connection_timeout": 2, "read_timeout": 3, "use_env_settings": False}


def identity(tenant, event):
    return {"tenant_id": tenant, "event_id": event}


def wire_key(event):
    canonical = json.dumps([event["tenant_id"], event["event_id"]], ensure_ascii=False, separators=(",", ":"))
    return sha256(canonical.encode("utf-8")).hexdigest()


def delivery(event, points=1, *, key_for=None, pretty=False):
    # The worker hashes the identity, not the raw JSON body. The receipt binds both.
    body = json.dumps(
        {**event, "wallet_id": "synthetic-wallet", "wallet_seq": 1, "event_type": "EARN",
         "payload": {"points": points}},
        separators=None if pretty else (",", ":"), ensure_ascii=False,
    )
    return {
        "op": "deliver", "identity": event, "key_identity": event if key_for is None else key_for,
        "payload_sha256": sha256(body.encode("utf-8")).hexdigest(), "body": body,
    }


def release_cases():
    def case(case_id, *steps):
        return {"protocol_version": 1, "case_id": case_id, "steps": steps}

    primary = identity('fixture-日本"\\-', "tx:receipt-同一")
    other = identity("fixture-other", primary["event_id"])
    new_event = identity(primary["tenant_id"], "tx:never-accepted")
    return [
        case("receipt-tenant-binding",
             delivery(primary, key_for=other),
             delivery(primary),
             delivery(other, key_for=primary),
             delivery(other)),
        case("receipt-duplicate-receiver-restart",
             delivery(primary),
             delivery(primary),
             {"op": "restart_receiver"},
             delivery(primary),
             delivery(primary, points=2),
             delivery(primary, pretty=True),
             delivery(primary)),
        case("receipt-storage-failure-and-recovery",
             delivery(primary),
             {"op": "stop_storage"},
             delivery(primary),
             delivery(new_event),
             {"op": "start_storage"},
             delivery(primary),
             delivery(new_event)),
    ]


def serve_receiver(connection, token, ready):
    """Start a fresh interpreter with the production app factory and a real async SDK client."""
    from aiohttp import web
    from azure.data.tables.aio import TableClient

    sys.path.insert(0, str(RECEIVER))
    from receiver import create_app

    async def serve():
        stop = asyncio.Event()
        asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, stop.set)
        async with TableClient.from_connection_string(connection, TABLE, **TABLE_OPTIONS) as table:
            runner = web.AppRunner(create_app(token, table), access_log=None)
            await runner.setup()
            try:
                await web.TCPSite(runner, HOST, 0).start()
                ready.send(runner.addresses[0][1])
                ready.close()
                await stop.wait()
            finally:
                await runner.cleanup()

    asyncio.run(serve())


@contextmanager
def receiver(connection, token):
    context = multiprocessing.get_context("spawn")
    read, write = context.Pipe(duplex=False)
    with read, write:
        process = context.Process(target=serve_receiver, args=(connection, token, write))
        process.start()
        write.close()
        try:
            if not read.poll(15):
                raise ValueError("Staging receipt receiver did not start")
            try:
                port = read.recv()
            except EOFError as error:
                raise ValueError("Staging receipt receiver exited before startup") from error
            yield port
        finally:
            if process.is_alive():
                process.terminate()
                process.join(10)
            if process.is_alive():
                process.kill()
                process.join()
                process.close()
                raise ValueError("Staging receipt receiver did not stop")
            process.join()
            exit_code = process.exitcode
            process.close()
            if exit_code:
                raise ValueError(f"Staging receipt receiver exited with status {exit_code}")


def table_port():
    with socket.socket() as sock:
        sock.bind((HOST, 0))
        return sock.getsockname()[1]


@contextmanager
def azurite(executable, directory, port, key, service):
    from azure.core.exceptions import ServiceRequestError

    log = directory / "azurite.log"
    with log.open("ab") as output:
        process = subprocess.Popen(
            [executable, "--location", str(directory), "--tableHost", HOST, "--tablePort", str(port),
             "--disableProductStyleUrl", "--disableTelemetry"],
            cwd=directory, stdout=output, stderr=subprocess.STDOUT,
            env={**os.environ, "AZURITE_ACCOUNTS": f"{ACCOUNT}:{key}"},
        )
        try:
            deadline = time.monotonic() + 15
            while process.poll() is None and time.monotonic() < deadline:
                try:
                    next(iter(service.list_tables()), None)
                except ServiceRequestError:
                    time.sleep(0.05)
                else:
                    break
            else:
                raise ValueError(f"Azurite Table did not start:\n{log.read_text().strip()}")
            yield
        finally:
            if process.poll() is None:
                # The table-only CLI flushes its disk store on SIGINT, not SIGTERM.
                process.send_signal(signal.SIGINT)
            try:
                exit_code = process.wait(10)
            except subprocess.TimeoutExpired as error:
                process.kill()
                process.wait()
                raise ValueError("Azurite Table did not stop") from error
            if exit_code:
                raise ValueError(f"Azurite Table exited with status {exit_code}:\n{log.read_text().strip()}")


def post(port, token, request):
    connection = HTTPConnection(HOST, port, timeout=10)
    try:
        connection.request("POST", "/outbox", body=request["body"].encode("utf-8"), headers={
            "Authorization": f"Bearer {token}", "Content-Type": "application/json",
            "Idempotency-Key": wire_key(request["key_identity"]),
        })
        with connection.getresponse() as response:
            response.read()
            return response.status
    finally:
        connection.close()


def read_receipts(table, first_seen, number):
    rows = []
    for entity in table.list_entities():
        tenant, event = entity["TenantId"], entity["EventId"]
        event_identity = identity(tenant, event)
        key = wire_key(event_identity)
        if (entity["PartitionKey"], entity["RowKey"]) != (key[:2], key):
            raise ValueError(f"Stored receipt identity is not tenant-bound: {event_identity!r}")
        stamp = entity.metadata["timestamp"]
        etag = entity.metadata["etag"]
        if not isinstance(stamp, datetime) or stamp.utcoffset() != timedelta(0) or not etag:
            raise ValueError(f"Missing service-generated UTC Timestamp or ETag for {event_identity!r}")
        first_step, first_stamp, first_etag = first_seen.setdefault((tenant, event), (number, stamp, etag))
        if (stamp, etag) != (first_stamp, first_etag):
            raise ValueError(f"Receipt Timestamp or ETag was rewritten for {event_identity!r}")
        if number == first_step and abs(datetime.now(timezone.utc) - stamp) > timedelta(seconds=30):
            raise ValueError(f"Unexpected first receipt timestamp for {event_identity!r}: {stamp!r}")
        rows.append({
            "identity": event_identity, "payload_sha256": entity["PayloadSha256"],
            "first_received_at_step": first_step,
        })
    return sorted(rows, key=lambda row: row["first_received_at_step"])


def run_case(executable, directory, trace):
    from azure.data.tables import TableServiceClient

    port = table_port()
    key = base64.b64encode(secrets.token_bytes(32)).decode("ascii")
    token = secrets.token_hex(32)
    connection = (
        f"DefaultEndpointsProtocol=http;AccountName={ACCOUNT};AccountKey={key};"
        f"TableEndpoint=http://{HOST}:{port}/{ACCOUNT};"
    )
    steps, first_seen = [], {}
    with TableServiceClient.from_connection_string(connection, **TABLE_OPTIONS) as service, \
            ExitStack() as storage_lifetime, ExitStack() as receiver_lifetime:
        storage_lifetime.enter_context(azurite(executable, directory, port, key, service))
        service.create_table(TABLE)
        online = True
        receiver_port = receiver_lifetime.enter_context(receiver(connection, token))
        with service.get_table_client(TABLE) as table:
            for number, step in enumerate(trace["steps"], 1):
                status = None
                op = step["op"]
                if op == "deliver":
                    status = post(receiver_port, token, step)
                elif op == "restart_receiver":
                    receiver_lifetime.close()
                    receiver_port = receiver_lifetime.enter_context(receiver(connection, token))
                elif op == "stop_storage":
                    storage_lifetime.close()
                    online = False
                elif op == "start_storage":
                    # Reopen the same disk directory, without recreating the table or rows.
                    storage_lifetime.enter_context(azurite(executable, directory, port, key, service))
                    online = True
                else:
                    raise ValueError(f"Unknown receipt operation: {op}")
                receipts = read_receipts(table, first_seen, number) if online else None
                steps.append({"status": status, "receipts": receipts})
                if status == 201:
                    # Make a same-millisecond Timestamp rewrite observable in the emulator.
                    time.sleep(0.02)
    return {"protocol_version": trace["protocol_version"], "case_id": trace["case_id"], "steps": steps}


def run_release_cases(_pg_dsn, lean_binary) -> set[str]:
    """Require exact trace equality through live local receiver and Azurite processes."""
    executable = shutil.which("azurite-table")
    if not executable:
        raise ValueError("Durable receipt conformance requires azurite-table from azurite@3.35.0")
    executable = str(Path(executable).resolve())
    binary = str(Path(lean_binary).resolve())
    scratch = ROOT / f".durable-receipt-release-{uuid4().hex}"
    scratch.mkdir(mode=0o700)
    cases = release_cases()
    try:
        for trace in cases:
            case_id = trace["case_id"]
            model = subprocess.run(
                [binary, "--release-model", "durable-receipt"], input=json.dumps(trace),
                capture_output=True, text=True, timeout=30, check=False,
            )
            if model.returncode:
                raise ValueError(f"{case_id}: Lean durable receipt model failed: {model.stderr.strip()}")
            expected = json.loads(model.stdout)
            directory = scratch / case_id
            directory.mkdir()
            actual = run_case(executable, directory, trace)
            if (set(expected) != set(actual)
                    or expected["protocol_version"] != actual["protocol_version"]
                    or expected["case_id"] != actual["case_id"]
                    or len(expected["steps"]) != len(actual["steps"])):
                raise ValueError(f"{case_id}: invalid Lean durable receipt response: {expected!r}")
            for number, (want, got) in enumerate(zip(expected["steps"], actual["steps"], strict=True), 1):
                if got != want:
                    raise ValueError(f"{case_id} step {number}: expected {want!r}, got {got!r}")
    finally:
        shutil.rmtree(scratch)
    return {trace["case_id"] for trace in cases}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lean_binary")
    args = parser.parse_args()
    print(json.dumps(sorted(run_release_cases(None, args.lean_binary))))
