"""Commit a replayable MCP response with the underlying domain mutation."""

import asyncio
import hashlib
import json
from contextvars import ContextVar

from .file_store import ApiError

current = ContextVar("roundtable_write_receipt", default=None)


def digest(value):
    return hashlib.sha256(
        json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
    ).hexdigest()


def checkpoint(db, name, result):
    record = current.get()
    if record and record[2] == name:
        room, key, _, signature = record
        db._conn.execute(
            "INSERT OR REPLACE INTO mcp_receipts VALUES(?,?,?,?)",
            (room, key, signature, json.dumps(result, ensure_ascii=False)),
        )


class WriteReceipts:
    def __init__(self, db):
        self.db = db
        self.pending = {}
        db._conn.execute(
            "CREATE TABLE IF NOT EXISTS mcp_receipts(room TEXT,key TEXT,signature TEXT,response TEXT,PRIMARY KEY(room,key))"
        )

    async def call(self, room, member, turn, name, args, native_id, invoke):
        signature = digest([name, args])
        key = digest([member, turn, native_id or signature])
        token = room, key
        stored = self.db._conn.execute(
            "SELECT signature,response FROM mcp_receipts WHERE room=? AND key=?", token
        ).fetchone()
        if stored:
            if stored[0] != signature:
                raise ApiError(409, "tool_replay_conflict", "同一调用编号已用于其他参数")
            return json.loads(stored[1])
        if token in self.pending:
            old, f = self.pending[token]
            if old != signature:
                raise ApiError(409, "tool_replay_conflict", "并发调用参数不匹配")
            return await asyncio.shield(f)
        f = asyncio.get_running_loop().create_future()
        self.pending[token] = (signature, f)
        ctx = current.set((room, key, name, signature))
        try:
            result = await invoke()
            with self.db.transaction():
                checkpoint(self.db, name, result)
            f.set_result(result)
            return result
        except BaseException as exc:
            if isinstance(exc, asyncio.CancelledError):
                f.cancel()
            else:
                f.set_exception(exc)
                f.exception()
            raise
        finally:
            current.reset(ctx)
            self.pending.pop(token, None)
