import hashlib
import hmac
import json
import logging
import os

from aiohttp import web
from azure.core.exceptions import AzureError, ResourceExistsError
from azure.data.tables.aio import TableClient
from azure.identity.aio import ManagedIdentityCredential

from receipt_contract import parse_table_url, receipt_key

MAX_BODY = 1024 * 1024
ROUTE = "/outbox"
LOG = logging.getLogger(__name__)


def create_app(token, table):
    if not token or any(not 33 <= ord(c) <= 126 for c in token):
        raise ValueError("OUTBOX_DELIVERY_TOKEN must be nonempty visible ASCII")
    bearer = f"Bearer {token}".encode("ascii")

    async def health(_request):
        return web.Response(text="ok\n")

    async def deliver(request):
        authorization = [value for name, value in request.raw_headers if name.lower() == b"authorization"]
        if len(authorization) != 1 or not hmac.compare_digest(authorization[0], bearer):
            raise web.HTTPUnauthorized(headers={"WWW-Authenticate": "Bearer"})
        if request.content_type != "application/json" or "Content-Encoding" in request.headers:
            raise web.HTTPUnsupportedMediaType()
        body = await request.read()
        try:
            event = json.loads(body.decode("utf-8"))
            tenant, event_id = event["tenant_id"], event["event_id"]
            if not all(isinstance(value, str) and 0 < len(value) <= 512 for value in (tenant, event_id)):
                raise ValueError()
            partition, key = receipt_key(tenant, event_id)
        except (ValueError, KeyError, TypeError):
            raise web.HTTPBadRequest(text="Invalid event identity") from None
        if request.headers.getall("Idempotency-Key", []) != [key]:
            raise web.HTTPBadRequest(text="Invalid Idempotency-Key")

        digest = hashlib.sha256(body).hexdigest()
        entity = {
            "PartitionKey": partition,
            "RowKey": key,
            "TenantId": tenant,
            "EventId": event_id,
            "PayloadSha256": digest,
        }
        try:
            try:
                # Insert only: a retry must not update the service-generated UTC Timestamp.
                await table.create_entity(entity)
            except ResourceExistsError:
                existing = await table.get_entity(partition_key=partition, row_key=key)
                if any(existing.get(field) != value for field, value in entity.items()):
                    raise web.HTTPConflict(text="Receipt identity or payload does not match")
                return web.Response(status=204)
        except AzureError as error:
            LOG.warning("Receipt storage operation failed: %s", type(error).__name__)
            raise web.HTTPServiceUnavailable(text="Receipt storage unavailable") from None
        return web.Response(status=201)

    app = web.Application(client_max_size=MAX_BODY, handler_args={"auto_decompress": False})
    app.router.add_get("/healthz", health)
    app.router.add_post(ROUTE, deliver)
    return app


async def production_app():
    endpoint, table_name = parse_table_url(os.environ["RECEIPT_TABLE_URL"])
    client_id = os.environ["AZURE_CLIENT_ID"]
    if not client_id.strip():
        raise ValueError("AZURE_CLIENT_ID must identify the user-assigned managed identity")
    credential = ManagedIdentityCredential(client_id=client_id)
    table = TableClient(endpoint, table_name, credential=credential, retry_total=0,
                        connection_timeout=2, read_timeout=3)
    app = create_app(os.environ["OUTBOX_DELIVERY_TOKEN"], table)

    async def storage_lifetime(_app):
        async with credential, table:
            yield

    app.cleanup_ctx.append(storage_lifetime)
    return app


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    web.run_app(production_app(), host="0.0.0.0", port=8080, access_log=None)
