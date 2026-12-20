import hashlib
import json
import re
from urllib.parse import urlsplit


def parse_table_url(url):
    parts = urlsplit(url)
    if (parts.scheme != "https" or not parts.hostname or parts.username is not None
            or parts.port not in (None, 443) or "?" in url or "#" in url
            or not re.fullmatch(r"/[A-Za-z][A-Za-z0-9]{2,62}", parts.path)):
        raise ValueError("RECEIPT_TABLE_URL must be an HTTPS table resource URL without credentials or SAS")
    return f"https://{parts.netloc}", parts.path[1:]


def receipt_key(tenant_id, event_id):
    # This is the relay's SHA-256 of compact UTF-8 JSON [tenant_id, event_id].
    identity = json.dumps([tenant_id, event_id], ensure_ascii=False, separators=(",", ":"))
    key = hashlib.sha256(identity.encode("utf-8")).hexdigest()
    return key[:2], key
