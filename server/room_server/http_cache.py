"""Smaller, revalidatable HTTP responses for clients far from the host (phones, the relay).

* JSON and text bodies of 1 KB or more are gzip-compressed when the client accepts gzip.
* Every GET JSON response under ``/api/v1/`` carries ``X-Content-Hash``. A client that already
  holds that body asks again with ``X-If-Content-Hash`` and gets ``304`` without the body.
* The global event cursor moves with every event anywhere on the host, so a dict result that
  carries one hashes without it and sends it as ``X-Cursor`` (also on the 304).
* Chat lists show a turn's process card, not its raw tool calls: a message with a
  ``processRef`` leaves ``toolCalls`` out of list and snapshot responses (``/process`` has them).
"""

from __future__ import annotations

import asyncio
import gzip
import hashlib
import json

from aiohttp import web

CONTENT_HASH = "X-Content-Hash"
IF_CONTENT_HASH = "X-If-Content-Hash"
CURSOR = "X-Cursor"
GZIP_MIN = 1024
THREAD_MIN = 128 * 1024
KEEP_ON_304 = (CURSOR, "ETag", "X-Source-ETag")


def content_hash(data: bytes) -> str:
    return hashlib.blake2b(data, digest_size=12).hexdigest()


def slim_message(message):
    if isinstance(message, dict) and message.get("processRef") and message.get("toolCalls"):
        return {k: v for k, v in message.items() if k != "toolCalls"}
    return message


def slim_messages(messages):
    return [slim_message(m) for m in messages]


def json_result(req, result):
    """The JSON response for a route result; a GET dict with an int ``cursor`` hashes without it."""
    if req.method != "GET" or not isinstance(result, dict) or type(result.get("cursor")) is not int:
        return web.json_response(result)
    cursor = result["cursor"]
    rest = json.dumps({k: v for k, v in result.items() if k != "cursor"}).encode()
    body = b'{"cursor": %d%s' % (cursor, b", " + rest[1:] if len(rest) > 2 else b"}")
    response = web.Response(body=body, content_type="application/json")
    response.headers[CONTENT_HASH] = content_hash(rest)
    response.headers[CURSOR] = str(cursor)
    return response


def _gzip(data: bytes) -> bytes:
    return gzip.compress(data, compresslevel=5, mtime=0)


async def finish(req, response):
    """Answer 304 for an unchanged GET body, otherwise compress what is worth compressing."""
    if type(response) is not web.Response or not isinstance(response.body, (bytes, bytearray)):
        return response
    ctype = response.content_type or ""
    if ctype != "application/json" and not ctype.startswith("text/"):
        return response
    body = bytes(response.body)
    if req.method == "GET" and response.status == 200 and req.path.startswith("/api/v1/"):
        digest = response.headers.get(CONTENT_HASH)
        if digest is None:
            digest = response.headers[CONTENT_HASH] = content_hash(body)
        if req.headers.get(IF_CONTENT_HASH) == digest:
            kept = {k: response.headers[k] for k in KEEP_ON_304 if k in response.headers}
            return web.Response(status=304, headers={CONTENT_HASH: digest, **kept})
    if (
        len(body) >= GZIP_MIN
        and req.method != "HEAD"
        and "Content-Encoding" not in response.headers
        and "gzip" in req.headers.get("Accept-Encoding", "").lower()
    ):
        response.body = await asyncio.to_thread(_gzip, body) if len(body) >= THREAD_MIN else _gzip(body)
        response.headers["Content-Encoding"] = "gzip"
    return response
