"""Durable host state. A queued delivery and the message that created it commit together."""

from __future__ import annotations

import hashlib
import json
from contextlib import contextmanager

from .errors import NotFound
from .members import MemberDirectory
from .models import utc_now_iso
from .round_flow import RoundFlow
from .schema import CONTROL, EFFECT_KINDS, TYPED
from .storage import RoomDatabase, new_id
from .stream_journal import StreamJournal
from .timeline import Timeline, excerpt, record_state


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


class Ledger:
    def __init__(self, db: RoomDatabase):
        self.db = db
        self.sql = db._conn
        self.has_orchestrator = False
        from .base_tables import BINDINGS
        self.sql.execute(BINDINGS)
        self.sql.executescript("""
        CREATE TABLE IF NOT EXISTS host_devices(hash TEXT PRIMARY KEY, name TEXT NOT NULL, created TEXT NOT NULL);

        CREATE TABLE IF NOT EXISTS host_messages(seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE NOT NULL,
            room TEXT NOT NULL, payload TEXT NOT NULL, request_hash TEXT);
        CREATE INDEX IF NOT EXISTS host_messages_room ON host_messages(room,seq);
        CREATE TABLE IF NOT EXISTS host_work(id INTEGER PRIMARY KEY AUTOINCREMENT, room TEXT NOT NULL,
            member TEXT NOT NULL, source TEXT NOT NULL, reply TEXT NOT NULL, task TEXT, state TEXT NOT NULL,
            native_turn TEXT, UNIQUE(source,member));
        CREATE INDEX IF NOT EXISTS host_work_active_room ON host_work(room)
            WHERE state IN ('queued','preparing','working');
        CREATE TABLE IF NOT EXISTS host_objects(kind TEXT NOT NULL, room TEXT NOT NULL, id TEXT NOT NULL,
            payload TEXT NOT NULL, PRIMARY KEY(kind,room,id));
        CREATE TABLE IF NOT EXISTS host_read(device TEXT NOT NULL, room TEXT NOT NULL, seq INTEGER NOT NULL,
            PRIMARY KEY(device,room));
        """)
        if "removed" not in {r[1] for r in self.sql.execute("PRAGMA table_info(host_messages)")}:
            self.sql.execute("ALTER TABLE host_messages ADD COLUMN removed INTEGER NOT NULL DEFAULT 0")
        self.sql.execute("CREATE INDEX IF NOT EXISTS visible_room_messages ON host_messages(room,seq) WHERE removed=0")
        self.profiles = MemberDirectory(self, MEMBERS)
        self.timeline = Timeline(self)
        self.flow = RoundFlow(self)
        if not self.obj("migration", "", "turn-controls-v1"):
            with self.sql:
                self.sql.execute("""
                    UPDATE host_messages AS m SET payload=json_set(payload,'$.deliveryRecords',json((
                        SELECT json_group_object(d.key,json_set(d.value,'$.turnKey',w.reply))
                        FROM json_each(m.payload,'$.deliveryRecords') AS d
                        LEFT JOIN host_work w ON w.room=m.room AND w.source=m.id AND w.member=d.key
                    ))) WHERE json_type(payload,'$.deliveryRecords')='object'
                      AND EXISTS(SELECT 1 FROM host_work w WHERE w.room=m.room AND w.source=m.id)
                """)
                last = self.sql.execute("SELECT type FROM events ORDER BY seq DESC LIMIT 1").fetchone()
                if (not last or last[0] != "resync") and self.sql.execute(
                    "SELECT 1 FROM host_messages LIMIT 1"
                ).fetchone():
                    self.event("resync", None, {})
                self.save("migration", "", "turn-controls-v1", {"version": 1})
        self.replay_epoch = self.sql.execute(
            "SELECT coalesce(max(seq),0) FROM events WHERE type='resync'"
        ).fetchone()[0]
        self._writing = False
        self.rollback_epoch = 0
        from .live_journal import LiveJournal

        self.live = LiveJournal(self)
        self.streams = StreamJournal(self)
        # Existing prototypes stored explicit native bindings in the room record.
        for room in db.list_rooms():
            for member, native in room.sessions.items():
                if member in MEMBERS and native and not self.binding(room.id, member):
                    self.bind(room.id, member, native)
        self.sql.commit()

    @contextmanager
    def transaction(self):
        with self.db.transaction():
            outer = not self._writing
            if outer:
                self._writing = True
            try:
                yield
                if outer:
                    self.timeline.flush()
            except BaseException:
                self.rollback_epoch += 1
                raise
            finally:
                if outer:
                    self._writing = False

    def event(self, kind, room, payload):
        from .host_insights import ATTENTION_EVENTS

        seq = self.db.insert_event(kind, room, payload).lastrowid
        if (
            kind in ATTENTION_EVENTS
            or kind == "message.updated"
            and (
                payload.get("patch", {}).get("state") in ("failed", "uncertain")
                or "purpose" in payload.get("patch", {})
            )
        ):
            self.db.insert_event(
                "attention.updated", room, {"roomId": room, "source": kind, "sourceSeq": seq}
            )
        return seq

    def cursor(self):
        return self.sql.execute(
            "SELECT coalesce((SELECT seq FROM sqlite_sequence WHERE name='events'),0)"
        ).fetchone()[0]

    def obj(self, kind, room, key, default=None):
        if kind in TYPED:
            row = self.sql.execute(
                "SELECT payload FROM " + TYPED[kind] + " WHERE room=? AND id=?", (room, key)
            ).fetchone()
            return json.loads(row[0]) if row else default
        if kind in EFFECT_KINDS:
            row = self.sql.execute(
                "SELECT payload,state,last_error FROM effects WHERE kind=? AND room=? AND key=?",
                (EFFECT_KINDS[kind], room, key),
            ).fetchone()
            return {**json.loads(row[0]), "state": row[1], "error": row[2]} if row else default
        if kind in CONTROL:
            row = self.sql.execute(
                "SELECT payload FROM control_state WHERE kind=? AND room=? AND id=?", (kind, room, key)
            ).fetchone()
            return json.loads(row[0]) if row else default
        row = self.sql.execute(
            "SELECT payload FROM host_objects WHERE kind=? AND room=? AND id=?", (kind, room, key)
        ).fetchone()
        return json.loads(row[0]) if row else default

    def objects(self, kind, room):
        if kind in TYPED:
            return [
                json.loads(r[0])
                for r in self.sql.execute(
                    "SELECT payload FROM " + TYPED[kind] + " WHERE room=? ORDER BY rowid", (room,)
                )
            ]
        if kind in EFFECT_KINDS:
            return [
                {**json.loads(r[0]), "state": r[1], "error": r[2]}
                for r in self.sql.execute(
                    "SELECT payload,state,last_error FROM effects WHERE room=? AND kind=? ORDER BY rowid",
                    (room, EFFECT_KINDS[kind]),
                )
            ]
        return [
            json.loads(r[0])
            for r in self.sql.execute(
                "SELECT payload FROM host_objects WHERE kind=? AND room=? ORDER BY rowid", (kind, room)
            )
        ]

    def save(self, kind, room, key, payload, event=None):
        encoded = json.dumps(payload, ensure_ascii=False)
        if kind in TYPED:
            self.sql.execute(
                "INSERT INTO "
                + TYPED[kind]
                + "(room,id,payload) VALUES(?,?,?) ON CONFLICT(room,id) DO UPDATE SET payload=excluded.payload",
                (room, key, encoded),
            )
        elif kind in CONTROL:
            self.sql.execute(
                "INSERT INTO control_state VALUES(?,?,?,?) ON CONFLICT(kind,room,id) DO UPDATE SET payload=excluded.payload",
                (kind, room, key, encoded),
            )
        elif kind in EFFECT_KINDS:
            self.sql.execute(
                """INSERT INTO effects(kind,room,key,payload,state) VALUES(?,?,?,?,?) ON CONFLICT(kind,room,key)
            DO UPDATE SET payload=excluded.payload,state=excluded.state""",
                (EFFECT_KINDS[kind], room, key, encoded, payload.get("state", "queued")),
            )
        else:
            self.sql.execute(
                """INSERT INTO host_objects VALUES(?,?,?,?) ON CONFLICT(kind,room,id) DO UPDATE SET payload=excluded.payload""",
                (kind, room, key, encoded),
            )
        if kind == "task" and getattr(self, "flow", None):
            self.flow.snapshot_task(room, payload)
        if event:
            self.event(event, room, payload)

    def task(self, room, task_id=None):
        if task_id:
            obj = self.obj("discussionTask", room, task_id)
            if obj:
                return obj
        current = self.obj("task", room, "current", {})
        return current if not task_id or current.get("id") == task_id else {}

    def save_task(self, room, task, *, select=False):
        self.save("discussionTask", room, task["id"], task)
        current = self.obj("task", room, "current", {})
        if select or not current or current.get("id") == task["id"]:
            self.save("task", room, "current", task, "task.updated")
        else:
            self.flow.snapshot_task(room, task)
        self.event("workTask.updated", room, task)

    def binding(self, room, member):
        return self.sql.execute(
            "SELECT * FROM host_bindings WHERE room=? AND member=?", (room, member)
        ).fetchone()

    def bind(self, room, member, native, model=None, *, source=None):
        profile=self.profiles.profile(member)
        previous=self.binding(room,member)
        if source is None:
            source=previous["model_source"] if previous else ("seat" if model and model!=profile["model"] else "profile")
        value=profile["model"] if source=="profile" else model or (previous["model"] if previous else profile["model"])
        self.sql.execute(
            """INSERT INTO host_bindings(room,member,vendor,native,model,model_source) VALUES(?,?,?,?,?,?)
            ON CONFLICT(room,member) DO UPDATE SET native=excluded.native,model=excluded.model,
            model_source=excluded.model_source,verified=CASE WHEN host_bindings.model=excluded.model THEN host_bindings.verified ELSE 0 END""",
            (room,member,profile["vendor"],native,value,source),
        )

    def _activity_sql(self, room_expression):
        work = f"EXISTS (SELECT 1 FROM host_work WHERE room={room_expression} AND state IN ('queued','preparing','working'))"
        if not self.has_orchestrator:
            return work
        runs = f"EXISTS (SELECT 1 FROM orchestrator_runs WHERE room={room_expression} AND state IN ('compiling','running'))"
        return f"({work} OR {runs})"

    def room_active(self, room):
        return bool(self.sql.execute("SELECT " + self._activity_sql(":room"), {"room": room}).fetchone()[0])

    def room_activity_changed(self, room, before):
        active = self.room_active(room)
        if active != before:
            self.event("room.activity.updated", room, {"roomId": room, "active": active})

    def room(self, room, device=""):
        row = self.db.get_room(room)
        if not row:
            raise NotFound("圆桌不存在")
        return self.room_summaries([row], device, only_room=room)[0]

    def room_summaries(self, records, device, *, only_room=None):
        rooms = {row.id: {**row.to_json(), "sessions": {}} for row in records}
        if not rooms:
            return []
        args = (only_room,) if only_room is not None else ()
        bindings = "SELECT room,member,native FROM host_bindings WHERE native IS NOT NULL AND member!='scribe'"
        if only_room is not None:
            bindings += " AND room=?"
        for rid, member, native in self.sql.execute(bindings, args):
            data = rooms.get(rid)
            if data is not None and member in data["memberIds"]:
                data["sessions"][member] = native
        # One indexed latest-message lookup per room inside a single SQLite statement.
        query = f"""
            SELECT r.id, m.id, substr(json_extract(m.payload,'$.body'),1,120),
                   json_extract(m.payload,'$.createdAt'),
                   (SELECT count(*) FROM host_messages u WHERE u.room=r.id AND u.removed=0 AND u.seq>coalesce(h.seq,0)),
                   {self._activity_sql("r.id")}
              FROM rooms r
              LEFT JOIN host_read h ON h.room=r.id AND h.device=?
              LEFT JOIN host_messages m ON m.seq=(
                  SELECT last.seq FROM host_messages last WHERE last.room=r.id AND last.removed=0 ORDER BY last.seq DESC LIMIT 1
              )
        """
        if only_room is not None:
            query += " WHERE r.id=?"
        for rid, mid, preview, at, unread, active in self.sql.execute(query, (device, *args)):
            data = rooms.get(rid)
            if data is None:
                continue
            data["unread"] = unread
            data["active"] = bool(active)
            if mid is not None:
                draft = self.streams.drafts.get((rid, mid))
                if draft:
                    preview = draft.base[:120]
                    for chunk in draft.published:
                        if len(preview) >= 120:
                            break
                        preview += chunk[:120 - len(preview)]
                data.update(lastPreview=preview, lastAt=at)
        return list(rooms.values())

    def message(self, room, mid):
        return self.streams.present(self.raw_message(room, mid))

    def raw_message(self, room, mid):
        row = self.sql.execute(
            "SELECT payload FROM host_messages WHERE room=? AND id=?", (room, mid)
        ).fetchone()
        if not row:
            raise NotFound("此圆桌无该消息")
        return json.loads(row[0])

    def messages(self, room, limit=80, before=None):
        top = (
            self.sql.execute("SELECT seq FROM host_messages WHERE room=? AND id=?", (room, before)).fetchone()
            if before
            else None
        )
        if before and not top:
            raise NotFound("消息游标无效")
        rows = self.sql.execute(
            """SELECT payload FROM host_messages WHERE room=? AND removed=0 AND seq<?
             ORDER BY seq DESC LIMIT ?""",
            (room, top[0] if top else 2**63 - 1, limit),
        ).fetchall()
        return [self.streams.present(json.loads(r[0])) for r in reversed(rows)]

    def post(
        self,
        room,
        author,
        body,
        to=(),
        *,
        mid=None,
        reply_to=None,
        state="done",
        request_hash=None,
        attachment_ids=(),
        process_key=None,
        mode=None,
        kind="chat",
        round_source=None,
        meta=None,
    ):
        mid = mid or new_id("msg")
        now = utc_now_iso()
        root = (
            mid
            if author == "user" and not round_source
            else self.timeline.root_for(room, round_source or reply_to)
        )
        msg = {
            "id": mid,
            "roomId": room,
            "authorId": author,
            "body": body,
            "to": list(to),
            "replyToId": reply_to,
            "createdAt": now,
            "updatedAt": now,
            "state": state,
            "kind": kind,
            "purpose": "normal",
            "roundId": root,
            "revision": 1,
            "excerpt": excerpt(body),
            "deliveries": {},
            "deliveryRecords": {},
            "attachmentIds": list(attachment_ids),
        }
        if author == "system":
            msg["systemPurpose"] = (
                "attention"
                if (meta or {}).get("type") in ("discussion.blocked", "attention")
                else "result"
                if kind == "event"
                else "ack"
            )
        if author == "user":
            msg["mode"] = mode or "group"
        if meta or author == "user":
            msg["meta"] = {**(meta or {}), **({"mode": msg["mode"]} if author == "user" else {})}
        if reply_to:
            self.message(room, reply_to)
        if process_key:
            from .process_trace import empty_card
            from .turn_phase import message_context

            sender, targets, _ = message_context(self, room, mid, reply_to, "message", author, "preparing")

            msg["processRef"] = {
                "turnKey": process_key,
                "defaultCollapsed": True,
                "summary": empty_card(
                    "preparing", "recorded", msg["createdAt"], author=sender, targets=msg["to"] or targets
                ),
            }
        self.sql.execute(
            "INSERT INTO host_messages(id,room,payload,request_hash,round_id) VALUES(?,?,?,?,?)",
            (msg["id"], room, json.dumps(msg, ensure_ascii=False), request_hash, root),
        )
        self.event("message.created", room, msg)
        self.timeline.touch(room, root)
        return msg

    def change(self, room, mid, *, _tool_changes=None, **fields):
        # Reconcile pending public deltas before any patch to this message. Keep the checkpoint
        # body untouched on metadata-only updates so native streaming never rewrites the prefix.
        self.streams.flush(room, mid)
        raw = self.raw_message(room, mid)
        msg = self.streams.present(dict(raw))
        terminal = "body" in fields or fields.get("state") in ("done", "failed", "cancelled", "uncertain")
        if terminal:
            draft = self.streams.finish(room, mid)
            if draft:
                fields.setdefault("body", msg["body"])
            tools = self.streams.final_tools(room, mid)
            if tools:
                fields["toolCalls"] = tools
        if "body" in fields:
            fields["excerpt"] = excerpt(fields["body"])
        patch = {k: v for k, v in fields.items() if (raw if k == "toolCalls" else msg).get(k) != v}
        if terminal and msg.get("state") == "streaming" and "body" in fields:
            patch.update(body=fields["body"], excerpt=fields["excerpt"])
            if fields.get("toolCalls"):
                patch["toolCalls"] = fields["toolCalls"]
        self.timeline.touch(room, msg.get("roundId"))
        if not patch:
            return msg
        patch["updatedAt"] = utc_now_iso()
        raw.update(patch)
        raw["revision"] = msg["revision"] + 1
        self.sql.execute(
            "UPDATE host_messages SET payload=? WHERE room=? AND id=?",
            (json.dumps(raw, ensure_ascii=False), room, mid),
        )
        if _tool_changes:
            patch.pop("toolCalls", None)
            for index, tool in enumerate(_tool_changes):
                self.event(
                    "message.updated",
                    room,
                    {
                        "roomId": room,
                        "messageId": mid,
                        "revision": raw["revision"] + index,
                        "patch": {**patch, "toolCall": tool},
                    },
                )
            if len(_tool_changes) > 1:
                raw["revision"] += len(_tool_changes) - 1
                self.sql.execute(
                    "UPDATE host_messages SET payload=json_set(payload,'$.revision',?) WHERE room=? AND id=?",
                    (raw["revision"], room, mid),
                )
        else:
            self.event(
                "message.updated",
                room,
                {"roomId": room, "messageId": mid, "revision": raw["revision"], "patch": patch},
            )
        return self.streams.present(raw)

    def append_text(self, room, mid, text):
        return self.streams.append(room, mid, text)

    def delivery(self, room, source, member, state):
        msg = self.message(room, source)
        reply = self.sql.execute(
            """SELECT m.id,w.reply FROM host_work w LEFT JOIN host_messages m ON m.room=w.room AND m.id=w.reply
            WHERE w.room=? AND w.source=? AND w.member=?""",
            (room, source, member),
        ).fetchone()
        records = {
            **msg.get("deliveryRecords", {}),
            member: {
                "state": record_state(state),
                "replyId": reply[0] if reply else None,
                "turnKey": reply[1] if reply else None,
            },
        }
        self.change(room, source, deliveries={**msg["deliveries"], member: state}, deliveryRecords=records)

    def enqueue(self, room, source, member, task=None):
        from .work_state import enqueue

        return enqueue(self, room, source, member, task)


MEMBERS = {
    "astra": {"id": "astra", "name": "Astra", "vendor": "openai", "model": "gpt-6.2-astra"},
    "sol": {"id": "sol", "name": "Sol", "vendor": "openai", "model": "gpt-6.2-sol"},
    "carbon": {"id": "carbon", "name": "Carbon", "vendor": "google", "model": "gemini-4-carbon"},
    "scribe": {"id": "scribe", "name": "轻量书记员", "vendor": "openai", "model": "gpt-6-luna"},
}
