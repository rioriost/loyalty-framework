import asyncio
import json
import unittest
from datetime import datetime, timezone

from aiohttp.test_utils import TestClient, TestServer
from azure.core.exceptions import ResourceExistsError, ServiceRequestError

from receipt_contract import parse_table_url, receipt_key
from receiver import create_app


class TableDouble:
    def __init__(self):
        self.entities = {}
        self.error = False

    async def create_entity(self, entity):
        await asyncio.sleep(0)
        if self.error:
            raise ServiceRequestError("unavailable")
        key = entity["PartitionKey"], entity["RowKey"]
        if key in self.entities:
            raise ResourceExistsError("already inserted")
        self.entities[key] = {**entity, "Timestamp": datetime.now(timezone.utc)}

    async def get_entity(self, *, partition_key, row_key):
        return self.entities[partition_key, row_key]


class ReceiverTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.table = TableDouble()
        self.client = TestClient(TestServer(create_app("test-token", self.table)))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    async def send(self, payload=1, *, tenant="stage", token="test-token", key=None):
        event = "tx:run-0"
        headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json",
                   "Idempotency-Key": key or receipt_key(tenant, event)[1]}
        body = json.dumps({"tenant_id": tenant, "event_id": event, "payload": {"points": payload}})
        async with self.client.post("/outbox", headers=headers, data=body) as response:
            return response.status

    async def test_concurrent_retries_apply_once_and_do_not_replace_timestamp(self):
        statuses = await asyncio.gather(*(self.send() for _ in range(10)))
        self.assertEqual(statuses.count(201), 1)
        self.assertEqual(statuses.count(204), 9)
        self.assertEqual(len(self.table.entities), 1)
        first = next(iter(self.table.entities.values())).copy()
        self.assertEqual(await self.send(payload=2), 409)
        self.assertEqual(await self.send(), 204)
        self.assertEqual(next(iter(self.table.entities.values())), first)
        self.assertEqual(await self.send(tenant="another-stage"), 201)
        self.assertEqual(len(self.table.entities), 2)

    async def test_unauthorized_wrong_key_and_storage_failure_never_acknowledge(self):
        async with self.client.get("/healthz") as response:
            self.assertEqual(response.status, 200)
        self.assertEqual(await self.send(token="wrong"), 401)
        self.assertEqual(await self.send(key="wrong"), 400)
        self.table.error = True
        self.assertEqual(await self.send(), 503)
        self.assertFalse(self.table.entities)
        self.table.error = False
        self.assertEqual(await self.send(), 201)

    def test_table_resource_url_rejects_sas_account_only_and_plain_http(self):
        self.assertEqual(parse_table_url("https://example.table.core.windows.net/Receipts"),
                         ("https://example.table.core.windows.net", "Receipts"))
        for invalid in ("https://example.table.core.windows.net", "http://example.test/Receipts",
                        "https://example.test/Receipts?sig=credential"):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                parse_table_url(invalid)


if __name__ == "__main__":
    unittest.main()
