"""Project public room history into causal, ID-addressed nodes for the Windows flow view."""

import json

from .file_store import ApiError, number
from .timeline import record_state


def handoff_meta(task, hop, ordinal, target=None):
    return {
        "type": "handoff",
        "mode": task["mode"],
        "taskId": task["id"],
        "from": hop["from"],
        "to": hop["to"],
        "n": ordinal,
        "limit": task.get("handoffLimit"),
        "fromMessageId": hop["messageId"],
        "toMessageId": target,
        "fromTurnKey": hop.get("fromTurnKey"),
    }


class RoundFlow:
    def __init__(self, store):
        self.s = store
        self.sql = store.sql
        self.sql.execute("CREATE INDEX IF NOT EXISTS work_room_reply ON host_work(room,reply)")
        if not store.obj("migration", "", "flow-v1"):
            with self.sql:
                self.backfill()
                store.save("migration", "", "flow-v1", {"version": 1})
                if self.sql.execute("SELECT 1 FROM host_messages LIMIT 1").fetchone():
                    store.event("resync", None, {})

    def snapshot_task(self, room, task):
        root = task.get("roundId")
        if not root:
            row = self.sql.execute(
                """SELECT m.round_id FROM host_work w JOIN host_messages m
                ON m.room=w.room AND m.id=w.source WHERE w.room=? AND w.task=? ORDER BY w.id LIMIT 1""",
                (room, task.get("id")),
            ).fetchone()
            root = row[0] if row else None
        if root:
            snap = {
                k: task.get(k)
                for k in ("id", "mode", "status", "handoffLimit", "holderId", "participantIds", "chain")
            }
            snap["roundId"] = root
            self.s.save("flowTask", room, root, snap)
        return root

    def target_reply(self, room, task_id, hop):
        if hop.get("to") == "user":
            return None
        row = self.sql.execute(
            "SELECT reply FROM host_work WHERE room=? AND task=? AND source=? AND member=?",
            (room, task_id, hop.get("messageId"), hop.get("to")),
        ).fetchone()
        return row[0] if row else None

    def backfill(self):
        self.sql.execute("""UPDATE host_messages SET payload=json_set(payload,'$.meta.mode',json_extract(payload,'$.mode'))
            WHERE json_extract(payload,'$.authorId')='user' AND json_type(payload,'$.mode')='text'""")
        # The producing work item is independent of a quoted message's replyToId.
        for room, mid, producer in self.sql.execute("""SELECT o.room,j.value,w.reply FROM host_objects o
            JOIN host_work w ON w.room=o.room AND o.id=CAST(w.id AS TEXT),json_each(o.payload) j WHERE o.kind='posts'""").fetchall():
            self.sql.execute(
                "UPDATE host_messages SET payload=json_set(payload,'$.meta.producerTurnKey',?) WHERE room=? AND id=?",
                (producer, room, mid),
            )
        latest = {}
        for row in self.sql.execute("""SELECT type,room_id,
            CASE WHEN type='task.updated' THEN data_json ELSE json_extract(data_json,'$.id') END AS data
            FROM events WHERE type='task.updated' OR (type='message.created' AND json_extract(data_json,'$.kind')='event')
            ORDER BY seq""").fetchall():
            room = row["room_id"]
            if row["type"] == "task.updated":
                task = json.loads(row["data"])
                root = self.snapshot_task(room, task)
                if root:
                    latest[room] = (root, task)
                continue
            if room not in latest:
                continue
            root, task = latest[room]
            event = self.sql.execute(
                "SELECT payload FROM host_messages WHERE room=? AND round_id=? AND id=?",
                (room, root, row["data"]),
            ).fetchone()
            if not event:
                continue
            msg = json.loads(event[0])
            if (msg.get("meta") or {}).get("type"):
                continue
            text = msg["body"]
            chain = task.get("chain") or []
            lifecycle = {
                "圆桌接力开始": "relay.start",
                "圆桌讨论开始": "discuss.start",
                "接力已暂停": "relay.pause",
                "接力已恢复": "relay.resume",
                "接力已停止": "relay.stop",
            }
            meta = None
            if text in lifecycle:
                meta = {
                    "type": lifecycle[text],
                    "mode": task["mode"],
                    "taskId": task["id"],
                    "limit": task.get("handoffLimit"),
                }
            elif chain:
                hop = chain[-1]
                if text == (f"{hop['from']} → {hop['to']}" if hop["to"] != "user" else "本轮已交回用户"):
                    meta = handoff_meta(task, hop, len(chain), self.target_reply(room, task["id"], hop))
            if meta:
                self.sql.execute(
                    "UPDATE host_messages SET payload=json_set(payload,'$.meta',json(?)) WHERE room=? AND id=?",
                    (json.dumps({**(msg.get("meta") or {}), **meta}, ensure_ascii=False), room, msg["id"]),
                )
        for room, data in self.sql.execute(
            "SELECT room,payload FROM host_objects WHERE kind='task' AND id='current'"
        ).fetchall():
            self.snapshot_task(room, json.loads(data))

    def get(self, room, root, query):
        summary = self.sql.execute(
            "SELECT payload FROM host_rounds WHERE room=? AND id=?", (room, root)
        ).fetchone()
        if not summary:
            raise ApiError(404, "round_not_found", "此圆桌没有该轮次")
        limit = number(query.get("limit"), 100, 1, 500, "limit")
        after = 0
        if cursor := query.get("after"):
            anchor = self.sql.execute(
                "SELECT seq FROM host_messages WHERE room=? AND round_id=? AND id=?", (room, root, cursor)
            ).fetchone()
            if not anchor:
                raise ApiError(404, "message_not_found", "游标不属于此轮次")
            after = anchor[0]
        page = self.sql.execute(
            "SELECT seq,payload FROM host_messages WHERE room=? AND round_id=? AND removed=0 AND seq>? ORDER BY seq LIMIT ?",
            (room, root, after, limit + 1),
        ).fetchall()
        messages = [json.loads(row["payload"]) for row in page[:limit]]
        visible = {m["id"] for m in messages}
        task = self.s.obj("flowTask", room, root, {})
        jobs = (
            self.sql.execute(
                """SELECT w.*,actual.seq AS posted FROM host_work w JOIN host_messages src ON src.room=w.room AND src.id=w.source
            LEFT JOIN host_messages actual ON actual.room=w.room AND actual.id=w.reply
            WHERE w.room=? AND src.round_id=? AND src.removed=0 AND coalesce(actual.removed,0)=0 AND (actual.seq BETWEEN ? AND ? OR
            (actual.seq IS NULL AND src.seq BETWEEN ? AND ?)) ORDER BY w.id""",
                (
                    room,
                    root,
                    page[0]["seq"],
                    page[len(messages) - 1]["seq"],
                    page[0]["seq"],
                    page[len(messages) - 1]["seq"],
                ),
            ).fetchall()
            if messages
            else []
        )
        nodes = []
        edges = []
        hops = {(h["messageId"], h["to"]): (i, h) for i, h in enumerate(task.get("chain") or [], 1)}
        handled = set()
        for m in messages:
            nodes.append(
                {
                    "id": "msg:" + m["id"],
                    "turnKey": (m.get("processRef") or {}).get("turnKey"),
                    "messageId": m["id"],
                    "kind": "root" if m["id"] == root else m["kind"],
                    "authorId": m["authorId"],
                    "state": m["state"],
                    "excerpt": m["excerpt"],
                    "at": m["createdAt"],
                    "processRef": m.get("processRef"),
                    "replyToId": m.get("replyToId"),
                    "meta": m.get("meta", {}),
                }
            )
        def call_of(source, member):
            """成员之间的点名往来：这条投递是被点名（call）还是回应交回发起者（reply）。"""
            row = self.sql.execute(
                "SELECT json_extract(payload,'$.meta') FROM host_messages WHERE room=? AND id=?", (room, source)
            ).fetchone()
            meta = json.loads(row[0]) if row and row[0] else {}
            call, back = meta.get("call"), meta.get("callReply")
            if isinstance(call, dict) and member in (call.get("targets") or []):
                return {"direction": "call", "intent": call.get("intent"), "expectReply": call.get("expectReply")}
            if isinstance(back, dict) and back.get("caller") == member:
                return {"direction": "reply", "intent": back.get("intent"), "expectReply": back.get("wakes")}
            return None

        for w in jobs:
            if w["posted"] is None:
                nodes.append(
                    {
                        "id": "msg:" + w["reply"],
                        "turnKey": w["reply"],
                        "messageId": None,
                        "kind": "delivery",
                        "authorId": w["member"],
                        "state": record_state(w["state"]),
                        "excerpt": "",
                        "at": None,
                    }
                )
            handled.add(w["reply"])
            hop = hops.get((w["source"], w["member"]))
            edge = {
                "id": "work:" + str(w["id"]),
                "source": "msg:" + w["source"],
                "target": "msg:" + w["reply"],
                "kind": "handoff" if hop else "dispatch" if w["source"] == root else "reply",
                "handoff": handoff_meta(task, hop[1], hop[0], w["reply"]) if hop else None,
            }
            if not hop and w["task"] is None and (call := call_of(w["source"], w["member"])):
                edge["call"] = call
            edges.append(edge)
        for m in messages:
            if m["id"] == root or m["kind"] == "event" or m["id"] in handled:
                continue
            producer = (m.get("meta") or {}).get("producerTurnKey")
            parent = producer or m.get("replyToId")
            if (
                parent
                and self.sql.execute(
                    "SELECT 1 FROM host_messages WHERE room=? AND round_id=? AND id=? AND removed=0", (room, root, parent)
                ).fetchone()
            ):
                edges.append(
                    {
                        "id": "reply:" + m["id"],
                        "source": "msg:" + parent,
                        "target": "msg:" + m["id"],
                        "kind": "post" if producer else "reply",
                        "handoff": None,
                    }
                )
        for i, hop in enumerate(task.get("chain") or [], 1):
            if hop["to"] == "user" and hop["messageId"] in visible:
                key = "return:" + task["id"] + ":" + str(i)
                nodes.append(
                    {
                        "id": key,
                        "messageId": None,
                        "kind": "return",
                        "authorId": "user",
                        "state": "done",
                        "excerpt": "交回用户",
                        "at": hop.get("at"),
                    }
                )
                edges.append(
                    {
                        "id": key,
                        "source": "msg:" + hop["messageId"],
                        "target": key,
                        "kind": "return",
                        "handoff": handoff_meta(task, hop, i),
                    }
                )
        return {
            "round": json.loads(summary[0]),
            "nodes": nodes,
            "edges": edges,
            "nextAfter": messages[-1]["id"] if len(page) > limit else None,
            "cursor": self.s.cursor(),
        }
