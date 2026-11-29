"""Authenticated binary delivery and bounded spooled uploads."""

from __future__ import annotations

import asyncio
import hashlib
import os
import re
from urllib.parse import quote

from aiohttp import web

from .file_store import UPLOAD_LIMIT, ApiError
from .previews import classify

CHUNK = 256 * 1024


async def io_job(fn, *args):
    # On cancellation, do not release a writer lock or unlink its stage while the worker is still using it.
    task = asyncio.create_task(asyncio.to_thread(fn, *args))
    try:
        return await asyncio.shield(task)
    except asyncio.CancelledError:
        try:
            await task
        finally:
            raise


async def receive(req, stage):
    if req.content_length is not None and req.content_length > UPLOAD_LIMIT:
        raise ApiError(413, "upload_limit", "文件超过上传限制", maxBytes=UPLOAD_LIMIT)
    count = 0
    h = hashlib.sha256()
    with stage.open("wb") as out:
        async for piece in req.content.iter_chunked(CHUNK):
            count += len(piece)
            if count > UPLOAD_LIMIT:
                raise ApiError(413, "upload_limit", "文件超过上传限制", maxBytes=UPLOAD_LIMIT)
            h.update(piece)
            await io_job(out.write, piece)
        await io_job(out.flush)
        await io_job(os.fsync, out.fileno())
    return count, h.hexdigest()


def byte_range(value, size):
    match = re.fullmatch(r"bytes=(\d*)-(\d*)", value or "")
    if not match or not any(match.groups()) or size == 0:
        raise ApiError(416, "invalid_range", "请输入单一有效字节区间", size=size)
    a, b = match.groups()
    if a:
        start = int(a)
        end = min(int(b), size - 1) if b else size - 1
    else:
        start = max(0, size - int(b))
        end = size - 1
    if start > end or start >= size:
        raise ApiError(416, "invalid_range", "请求的区间超出文件长度", size=size)
    return start, end


async def send_bytes(req, path, name, etag_fn, *, disposition="inline", expected=None, extra=None):
    if not path.is_file():
        raise ApiError(404, "file_not_found", "文件不存在")
    if disposition not in ("attachment", "inline"):
        raise ApiError(400, "invalid_parameter", "disposition 无效")
    with path.open("rb") as stream:
        size = os.fstat(stream.fileno()).st_size
        etag = await io_job(etag_fn, path, stream)
        return await send_stream(req, stream, size, etag, name, disposition, expected, extra)


async def send_stream(req, stream, size, etag, name, disposition, expected=None, extra=None):
    if expected and etag != expected:
        raise ApiError(412, "revision_conflict", "文件已变化，请重新获取预览")
    kind, mime = classify(name)
    if kind not in ("image", "audio", "video", "pdf"):
        disposition = "attachment"
    headers = {
        "ETag": etag,
        "Content-Type": mime if disposition == "inline" else "application/octet-stream",
        "Accept-Ranges": "bytes",
        "Content-Disposition": f"{disposition}; filename*=UTF-8''{quote(name, safe='')}",
        "X-Content-Type-Options": "nosniff",
        "Content-Security-Policy": "sandbox; default-src 'none'",
        "Referrer-Policy": "no-referrer",
        "Cache-Control": "private, no-store",
        **(extra or {}),
    }
    condition = req.headers.get("If-None-Match", "")
    if any(tag.strip().removeprefix("W/") in ("*", etag) for tag in condition.split(",")):
        return web.Response(status=304, headers=headers)
    requested = req.headers.get("Range")
    ranged = bool(requested and req.headers.get("If-Range", etag) == etag)
    start, end = byte_range(requested, size) if ranged else (0, size - 1)
    if ranged:
        headers["Content-Range"] = f"bytes {start}-{end}/{size}"
    remaining = end - start + 1
    headers["Content-Length"] = str(remaining)
    response = web.StreamResponse(status=206 if ranged else 200, headers=headers)
    await response.prepare(req)
    if req.method != "HEAD":
        stream.seek(start)
        while remaining:
            piece = await io_job(stream.read, min(remaining, CHUNK))
            if not piece:
                # External truncation after headers were sent. The incomplete transfer must not be cached as complete.
                if req.transport:
                    req.transport.close()
                return response
            await response.write(piece)
            remaining -= len(piece)
    await response.write_eof()
    return response
