"""Paired-device REST interface and request-scoped upstream cancellation."""

import asyncio
import hashlib
import json
from dataclasses import dataclass

from aiohttp import web

from .autocomplete import Autocomplete
from .autocomplete_catalog import catalog
from .file_store import ApiError


@dataclass
class PendingPrediction:
    signature: bytes
    task: asyncio.Task
    waiters: int = 0
    superseded: bool = False


class AutocompleteApi:
    def __init__(self, ledger):
        self.engine = Autocomplete(ledger)
        self.inflight = set()
        self.editors = {}
        self.closing = False

    @staticmethod
    async def watch(req, task):
        while not task.done():
            if req.transport is None or req.transport.is_closing():
                raise asyncio.CancelledError
            await asyncio.wait((task,), timeout=0.075)
        return await asyncio.shield(task)

    async def connected(self, req, operation):
        task = asyncio.create_task(operation)
        self.inflight.add(task)
        try:
            return await self.watch(req, task)
        finally:
            if not task.done():
                task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            self.inflight.discard(task)

    async def predict(self, req, body, device):
        room = body.get("roomId") or ""
        slot = (device, room, body.get("editorId") or "")
        store = self.engine.store
        context_seq = store.sql.execute(
            "SELECT coalesce(max(seq),0) FROM events WHERE room_id=?", (room,)
        ).fetchone()[0]
        revision = store.config()[0]
        signature = hashlib.sha256(
            json.dumps([revision, context_seq, body], ensure_ascii=False, sort_keys=True).encode()
        ).digest()
        entry = self.editors.get(slot)
        if entry is None or entry.task.done() or entry.signature != signature or body.get("forceFresh"):
            if entry is not None and not entry.task.done():
                entry.superseded = True
                entry.task.cancel()
            entry = PendingPrediction(signature, asyncio.create_task(self.engine.predict(body)))
            self.editors[slot] = entry
            self.inflight.add(entry.task)
        entry.waiters += 1
        try:
            return await self.watch(req, entry.task)
        except asyncio.CancelledError:
            if entry.superseded and req.transport is not None and not req.transport.is_closing():
                return self.engine.superseded()
            raise
        finally:
            entry.waiters -= 1
            if entry.waiters == 0:
                if self.editors.get(slot) is entry:
                    self.editors.pop(slot)
                if not entry.task.done():
                    entry.task.cancel()
                await asyncio.gather(entry.task, return_exceptions=True)
                self.inflight.discard(entry.task)

    async def close(self):
        self.closing = True
        tasks = list(self.inflight)
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await self.engine.network.close()
        self.engine.cache.clear()
        self.engine.context.files.clear()

    async def dispatch(self, req, parts, body, device):
        if self.closing:
            raise ApiError(503, "autocomplete_unavailable", "补全服务正在关闭")
        route = (req.method, "/".join(parts))
        if route == ("GET", "catalog"):
            result = catalog()
        elif route in (("GET", "settings"), ("PATCH", "settings")):
            result = (
                self.engine.store.public()
                if req.method == "GET"
                else self.engine.configure(body, req.headers.get("If-Match"))
            )
            return web.json_response(result, headers={"ETag": result["etag"]})
        elif route == ("POST", "predict"):
            result = await self.predict(req, body, device)
        elif route == ("POST", "models"):
            result = await self.connected(req, self.engine.models(body.get("override")))
        elif route == ("POST", "test"):
            result = await self.connected(req, self.engine.test(body.get("override")))
        elif route == ("GET", "stats"):
            result = self.engine.store.stats()
        elif route == ("POST", "events"):
            result = self.engine.store.event(body["event"], body.get("chars", 0))
        elif route == ("POST", "stats/reset"):
            result = self.engine.store.reset()
        elif route[1] in (
            "catalog",
            "settings",
            "predict",
            "models",
            "test",
            "stats",
            "events",
            "stats/reset",
        ):
            raise ApiError(405, "method_not_allowed", "该补全接口不支持此方法")
        else:
            raise ApiError(404, "route_not_found", "补全接口不存在")
        return web.json_response(result)
