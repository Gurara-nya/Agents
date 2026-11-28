"""Coalesced public text. Only published code points appear in snapshots and replay."""

import asyncio
import json
import time
from dataclasses import dataclass, field

from .models import utc_now_iso


@dataclass
class Draft:
    base: str
    revision: int
    updated: str
    length: int
    published: list[str] = field(default_factory=list)
    pending: list[str] = field(default_factory=list)
    size: int = 0
    checkpoint: int = 0
    last_checkpoint: float = field(default_factory=time.monotonic)
    timer: asyncio.TimerHandle | None = None


class StreamJournal:
    def __init__(self, store):
        self.s = store
        self.drafts = {}
        self.tools = {}
        self.tool_timers = {}
        self.last_tool = {}
        store.sql.executescript("""
        CREATE TABLE IF NOT EXISTS stream_heads(room TEXT,mid TEXT,seq INTEGER NOT NULL,PRIMARY KEY(room,mid));
        CREATE TABLE IF NOT EXISTS stream_parts(room TEXT,mid TEXT,pos INTEGER,text TEXT NOT NULL,PRIMARY KEY(room,mid,pos));
        CREATE INDEX IF NOT EXISTS delta_by_message ON events(room_id,json_extract(data_json,'$.messageId'),seq)
            WHERE type='message.delta';
        """)
        with store.db.transaction():
            cols = {r[1] for r in store.sql.execute("PRAGMA table_info(stream_heads)")}
            for name, definition in (("revision", "INTEGER DEFAULT 0"), ("updated", "TEXT")):
                if name not in cols:
                    store.sql.execute(f"ALTER TABLE stream_heads ADD COLUMN {name} {definition}")
            for room, mid, seq, checkpoint_revision, updated in store.sql.execute(
                "SELECT room,mid,seq,revision,updated FROM stream_heads"
            ).fetchall():
                msg = store.raw_message(room, mid)
                chunks = [msg["body"]]
                length = len(chunks[0])
                rev = max(msg["revision"], checkpoint_revision or 0)
                if updated:
                    msg["updatedAt"] = max(msg["updatedAt"], updated)
                for pos, text in store.sql.execute(
                    "SELECT pos,text FROM stream_parts WHERE room=? AND mid=? ORDER BY pos", (room, mid)
                ):
                    if pos != length:
                        break
                    chunks.append(text)
                    length += len(text)
                for (data,) in store.sql.execute(
                    """SELECT data_json FROM events WHERE type='message.delta' AND room_id=?
                     AND json_extract(data_json,'$.messageId')=? AND seq>? ORDER BY seq""",
                    (room, mid, seq),
                ):
                    delta = json.loads(data)
                    offset = delta["offset"]
                    if offset > length:
                        break
                    tail = delta["text"][length - offset :]
                    chunks.append(tail)
                    length += len(tail)
                    rev = max(rev, delta["revision"])
                    msg["updatedAt"] = max(msg["updatedAt"], delta["updatedAt"])
                msg.update(body="".join(chunks), revision=rev)
                store.sql.execute(
                    "UPDATE host_messages SET payload=? WHERE room=? AND id=?",
                    (json.dumps(msg, ensure_ascii=False), room, mid),
                )
                self.drop_rows(room, mid)

    def drop_rows(self, room, mid):
        for table in ("stream_parts", "stream_heads"):
            self.s.sql.execute("DELETE FROM " + table + " WHERE room=? AND mid=?", (room, mid))

    def present(self, msg):
        draft = self.drafts.get((msg["roomId"], msg["id"]))
        if draft:
            msg["body"] = draft.base + "".join(draft.published)
            msg["revision"] = max(msg["revision"], draft.revision)
            msg["updatedAt"] = max(msg["updatedAt"], draft.updated)
        if calls := self.tools.get((msg["roomId"], msg["id"])):
            msg["toolCalls"] = list(calls.values())
        return msg

    def append(self, room, mid, text):
        if not text:
            return False
        key = room, mid
        draft = self.drafts.get(key)
        if not draft:
            m = self.s.raw_message(room, mid)
            draft = Draft(m["body"], m["revision"], m["updatedAt"], len(m["body"]))
            self.drafts[key] = draft
            self.s.db.on_rollback(lambda: self.drafts.pop(key, None))
        first = not draft.length and not draft.pending
        pending = draft.pending
        size = draft.size
        n = len(pending)
        pending.append(text)
        draft.size += len(text.encode("utf8"))

        def undo():
            del pending[n:]
            draft.size = size

        self.s.db.on_rollback(undo)
        if first or draft.size >= 1024:
            self.flush(room, mid)
        elif not draft.timer:
            try:
                loop = asyncio.get_running_loop()
            except RuntimeError:
                self.flush(room, mid)
            else:
                draft.timer = loop.call_later(0.2, self.flush, room, mid)
        return first

    def flush(self, room, mid):
        draft = self.drafts.get((room, mid))
        if not draft:
            return
        if draft.timer:
            draft.timer.cancel()
            draft.timer = None
        if not draft.pending:
            return
        with self.s.transaction():
            batch = draft.pending
            size = draft.size
            start = draft.length
            rev = draft.revision
            updated = draft.updated
            cp = draft.checkpoint
            last = draft.last_checkpoint

            def undo():
                draft.published.pop()
                draft.pending = batch + draft.pending
                draft.size += size
                draft.length = start
                draft.revision = rev
                draft.updated = updated
                draft.checkpoint = cp
                draft.last_checkpoint = last
                if not draft.timer:
                    try:
                        draft.timer = asyncio.get_running_loop().call_later(0.2, self.flush, room, mid)
                    except RuntimeError:
                        pass

            value = "".join(batch)
            stored = self.s.sql.execute(
                "SELECT json_extract(payload,'$.revision') FROM host_messages WHERE room=? AND id=?",
                (room, mid),
            ).fetchone()[0]
            draft.revision = max(rev, stored) + 1
            draft.updated = utc_now_iso()
            draft.published.append(value)
            draft.pending = []
            draft.size = 0
            draft.length += len(value)
            self.s.db.on_rollback(undo)
            data = {
                "roomId": room,
                "messageId": mid,
                "offset": start,
                "text": value,
                "revision": draft.revision,
                "updatedAt": draft.updated,
            }
            live = self.s.live.enabled()
            seq = (
                self.s.live.emit("message.delta", data) if live else self.s.event("message.delta", room, data)
            )
            self.s.sql.execute(
                "INSERT OR IGNORE INTO stream_heads(room,mid,seq) VALUES(?,?,?)", (room, mid, seq - 1)
            )
            if live or time.monotonic() - last >= 1:
                tail = "".join(draft.published[cp:])
                self.s.sql.execute(
                    "INSERT INTO stream_parts VALUES(?,?,?,?)", (room, mid, draft.length - len(tail), tail)
                )
                self.s.sql.execute(
                    "UPDATE stream_heads SET seq=?,revision=?,updated=? WHERE room=? AND mid=?",
                    (seq, draft.revision, draft.updated, room, mid),
                )
                draft.checkpoint = len(draft.published)
                draft.last_checkpoint = time.monotonic()

    def finish(self, room, mid):
        key = (room, mid)
        self.flush(*key)
        draft = self.drafts.pop(key, None)
        if draft:
            self.s.db.on_rollback(lambda: self.drafts.__setitem__(key, draft))
            self.drop_rows(*key)
        return draft

    def observe_tool(self, room, mid, data):
        key = (room, mid)
        calls = self.tools.get(key)
        if calls is None:
            calls = {v["id"]: v for v in self.s.raw_message(room, mid).get("toolCalls", [])}
            self.tools[key] = calls
        old = calls.get(data["id"], {})
        item = {**old, **{k: v for k, v in data.items() if k in ("id", "title", "kind", "status")}}
        if data.get("detail"):
            from .tool_activity import clean

            item["detail"] = clean(data["detail"])[-400:]
        self.s.db.on_rollback(
            lambda: calls.__setitem__(item["id"], old) if old else calls.pop(item["id"], None)
        )
        calls[item["id"]] = item
        if all(item.get(k) == old.get(k) for k in ("title", "kind", "status")):
            return
        delay = 1 - (time.monotonic() - self.last_tool.get(key, 0))
        if delay <= 0:
            self.flush_tools(*key)
        elif key not in self.tool_timers:
            self.tool_timers[key] = asyncio.get_running_loop().call_later(delay, self.flush_tools, *key)

    def flush_tools(self, room, mid):
        key = (room, mid)
        timer = self.tool_timers.pop(key, None)
        if timer:
            timer.cancel()
        calls = self.tools.get(key)
        if calls:
            with self.s.transaction():
                saved = {v["id"]: v for v in self.s.raw_message(room, mid).get("toolCalls", [])}
                changed = [v for k, v in calls.items() if v != saved.get(k)]
                if changed:
                    self.s.change(room, mid, _tool_changes=changed, toolCalls=list(calls.values()))
            self.last_tool[key] = time.monotonic()

    def final_tools(self, room, mid):
        key = (room, mid)
        timer = self.tool_timers.pop(key, None)
        if timer:
            timer.cancel()
        calls = self.tools.pop(key, None)
        self.last_tool.pop(key, None)
        if calls:
            self.s.db.on_rollback(lambda: self.tools.__setitem__(key, calls))
        return list(calls.values()) if calls else None

    def close(self):
        for key in tuple(self.tool_timers):
            self.flush_tools(*key)
        for key in tuple(self.drafts):
            self.flush(*key)
        self.tools.clear()
        self.drafts.clear()
        self.last_tool.clear()
