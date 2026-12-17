"""Room-scoped message pagination, round summaries and device view preferences."""

import json

from .file_store import ApiError, number
from .message_parts import PARSER
from .models import utc_now_iso


def excerpt(body):
    parts = []
    table = False
    for token in PARSER.parse(body):
        if token.type == "table_open":
            parts.append("〔表格〕")
            table = True
        elif token.type == "table_close":
            table = False
        elif not table and token.type in ("fence", "code_block"):
            parts.append("〔代码〕")
        elif not table and token.type == "inline":
            parts.append(
                "".join(
                    " " if t.type in ("hardbreak", "softbreak") else t.content
                    for t in token.children or []
                    if t.type in ("text", "code_inline", "image", "hardbreak", "softbreak")
                )
            )
    return " ".join(" ".join(parts).split())[:140]


def split_filter(value):
    return list(dict.fromkeys(v.strip() for v in (value or "").split(",") if v.strip()))


def record_state(state):
    return "running" if state in ("preparing", "working") else state


class Timeline:
    def __init__(self, store):
        self.s = store
        self.sql = store.sql
        if "round_id" not in {r[1] for r in self.sql.execute("PRAGMA table_info(host_messages)")}:
            self.sql.execute("ALTER TABLE host_messages ADD COLUMN round_id TEXT")
        self.sql.executescript("""
        CREATE INDEX IF NOT EXISTS msg_round_seq ON host_messages(room,round_id,seq);
        CREATE INDEX IF NOT EXISTS msg_author_seq ON host_messages(room,json_extract(payload,'$.authorId'),seq);
        CREATE INDEX IF NOT EXISTS work_room_source ON host_work(room,source);
        CREATE TABLE IF NOT EXISTS host_rounds(room TEXT NOT NULL,id TEXT NOT NULL,seq INTEGER NOT NULL,
            payload TEXT NOT NULL,PRIMARY KEY(room,id));
        CREATE INDEX IF NOT EXISTS rounds_page ON host_rounds(room,seq);
        CREATE TEMP TABLE IF NOT EXISTS changed_rounds(room TEXT NOT NULL,id TEXT NOT NULL,PRIMARY KEY(room,id));
        CREATE TABLE IF NOT EXISTS room_views(room TEXT NOT NULL,device TEXT NOT NULL,payload TEXT NOT NULL,
            PRIMARY KEY(room,device));
        """)
        if not store.obj("migration", "", "rounds-v1"):
            with self.sql:
                for rec in store.db.list_rooms():
                    self.backfill(rec.id)
                self.flush(emit=False)
                store.save("migration", "", "rounds-v1", {"at": utc_now_iso()})

    def backfill(self, room):
        """Use the producing work item before a quoted parent when recovering older MCP posts."""
        origins = {}
        work = {}
        for row in self.sql.execute(
            "SELECT id,source,member,reply,state FROM host_work WHERE room=?", (room,)
        ):
            origins[row["reply"]] = row["source"]
            work[row["source"], row["member"]] = row
        for msg, source in self.sql.execute(
            """SELECT j.value,w.source FROM host_objects o
            JOIN host_work w ON w.room=o.room AND o.id=CAST(w.id AS TEXT), json_each(o.payload) j
            WHERE o.kind='posts' AND o.room=?""",
            (room,),
        ):
            origins[msg] = source
        activity = dict(
            self.sql.execute(
                """SELECT coalesce(json_extract(data_json,'$.id'),json_extract(data_json,'$.messageId')),max(created_at)
            FROM events WHERE room_id=? AND type IN ('message.created','message.updated','message.delta') GROUP BY 1""",
                (room,),
            )
        )
        mapped = {}
        existing = {r[0] for r in self.sql.execute("SELECT id FROM host_messages WHERE room=?", (room,))}
        for row in self.sql.execute(
            "SELECT seq,id,payload FROM host_messages WHERE room=? ORDER BY seq", (room,)
        ):
            msg = json.loads(row["payload"])
            mid = msg["id"]
            user = msg["authorId"] == "user"
            root = mid if user else mapped.get(origins.get(mid) or msg.get("replyToId"))
            mapped[mid] = root
            msg.update(
                roundId=root,
                updatedAt=activity.get(mid) or msg.get("updatedAt") or msg["createdAt"],
                revision=msg.get("revision", 1),
                excerpt=excerpt(msg.get("body", "")),
                deliveryRecords={},
            )
            if user:
                msg["mode"] = self.s.obj(
                    "mode",
                    room,
                    mid,
                    "group" if not msg.get("to") else "direct" if len(msg["to"]) == 1 else "fanout",
                )
            for member, state in msg.get("deliveries", {}).items():
                job = work.get((mid, member))
                msg["deliveryRecords"][member] = {
                    "state": record_state(state),
                    "replyId": job["reply"] if job and job["reply"] in existing else None,
                }
            self.sql.execute(
                "UPDATE host_messages SET round_id=?,payload=? WHERE seq=?",
                (root, json.dumps(msg, ensure_ascii=False), row["seq"]),
            )
            self.touch(room, root)

        task = self.s.obj("task", room, "current", {})
        if task and "roundId" not in task:
            source = self.sql.execute(
                "SELECT source FROM host_work WHERE task=? AND room=? ORDER BY id LIMIT 1",
                (task.get("id"), room),
            ).fetchone()
            if source and mapped.get(source[0]):
                self.s.save("task", room, "current", {**task, "roundId": mapped[source[0]]})

    def root_for(self, room, mid):
        if not mid:
            return None
        row = self.sql.execute(
            "SELECT round_id FROM host_messages WHERE room=? AND id=?", (room, mid)
        ).fetchone()
        if not row:
            raise ApiError(404, "message_not_found", "此圆桌没有该消息")
        return row[0]

    def touch(self, room, root):
        if root:
            self.sql.execute("INSERT OR IGNORE INTO changed_rounds VALUES(?,?)", (room, root))

    def flush(self, emit=True):
        for room, root in self.sql.execute("SELECT room,id FROM changed_rounds").fetchall():
            base = self.sql.execute(
                "SELECT seq,payload FROM host_messages WHERE room=? AND id=?", (room, root)
            ).fetchone()
            if not base:
                continue
            msg = json.loads(base["payload"])
            total, reply_count, last_at = self.sql.execute(
                """SELECT count(*),coalesce(sum(json_extract(payload,'$.authorId')
                NOT IN ('user','system') AND json_extract(payload,'$.kind')!='event'),0),max(coalesce(json_extract(payload,'$.updatedAt'),json_extract(payload,'$.createdAt'))) FROM host_messages WHERE room=? AND round_id=? AND removed=0""",
                (room, root),
            ).fetchone()
            authors = [
                r[0]
                for r in self.sql.execute(
                    """SELECT json_extract(payload,'$.authorId') AS author FROM host_messages WHERE room=? AND round_id=?
                AND removed=0 AND author NOT IN ('user','system') AND json_extract(payload,'$.kind')!='event' GROUP BY author ORDER BY min(seq)""",
                    (room, root),
                )
            ]
            last = self.sql.execute(
                """SELECT id,json_extract(payload,'$.authorId') AS author,json_extract(payload,'$.excerpt') AS excerpt,
                json_extract(payload,'$.createdAt') AS at FROM host_messages WHERE room=? AND round_id=? AND removed=0 ORDER BY seq DESC LIMIT 1""",
                (room, root),
            ).fetchone()
            if not last:
                self.sql.execute("DELETE FROM host_rounds WHERE room=? AND id=?", (room, root))
                continue
            states = {
                r[0]
                for r in self.sql.execute(
                    """SELECT DISTINCT w.state FROM host_messages m JOIN host_work w
                 ON w.room=m.room AND w.source=m.id WHERE m.room=? AND m.round_id=?""",
                    (room, root),
                )
            }
            state = "done"
            if states & {"queued", "preparing", "working"}:
                state = "active"
            elif states & {"failed", "uncertain"}:
                state = "failed"
            elif "cancelled" in states:
                state = "cancelled"
            latest = self.sql.execute(
                "SELECT payload FROM host_objects WHERE kind='discussionTask' AND room=? AND json_extract(payload,'$.roundId')=? ORDER BY rowid DESC LIMIT 1",
                (room, root),
            ).fetchone()
            task = json.loads(latest[0]) if latest else self.s.obj("task", room, "current", {})
            if task.get("roundId") == root:
                if task["status"] in ("running", "paused"):
                    state = "active"
                elif task["status"] == "stopped" and state != "failed":
                    state = "cancelled"
            item = {
                "id": root,
                "roomId": room,
                "mode": msg.get("mode", "group"),
                "recipients": msg.get("to", []),
                "authors": authors,
                "messageCount": total,
                "replyCount": reply_count,
                "startedAt": msg["createdAt"],
                "lastAt": last_at,
                "state": state,
                "last": {"messageId": last["id"], "authorId": last["author"], "excerpt": last["excerpt"]},
            }
            if task.get("roundId") == root and task.get("convergence"):
                item["convergence"] = task["convergence"]
            payload = json.dumps(item, ensure_ascii=False)
            result = self.sql.execute(
                """INSERT INTO host_rounds VALUES(?,?,?,?) ON CONFLICT(room,id)
                 DO UPDATE SET payload=excluded.payload WHERE payload!=excluded.payload""",
                (room, root, base["seq"], payload),
            )
            if emit and result.rowcount:
                self.s.event("round.updated", room, item)
        self.sql.execute("DELETE FROM changed_rounds")

    def page(self, room, query):
        limit = number(query.get("limit"), 80, 1, 500, "limit")
        keys = [k for k in ("before", "after", "around") if query.get(k)]
        if len(keys) > 1:
            raise ApiError(400, "invalid_cursor", "before、after 和 around 只能选择一个")
        include = query.get("includeRoots", "false")
        if include not in ("true", "false"):
            raise ApiError(400, "invalid_parameter", "includeRoots 应为布尔值")
        where = ["room=?", "removed=0"]
        args = [room]
        authors = split_filter(query.get("authorId"))
        if len(authors) > 64:
            raise ApiError(400, "invalid_filter", "作者筛选最多 64 项")
        if authors:
            where.append("json_extract(payload,'$.authorId') IN (" + ",".join("?" for _ in authors) + ")")
            args.extend(authors)
        if kind := query.get("kind"):
            if kind not in ("chat", "event"):
                raise ApiError(400, "invalid_filter", "未知消息类型")
            where.append("json_extract(payload,'$.kind')=?")
            args.append(kind)
        if root := query.get("roundId"):
            where.append("round_id=?")
            args.append(root)
        base = "SELECT seq,id,round_id,payload FROM host_messages WHERE " + " AND ".join(where)

        def page_side(seq, older, count):
            op, direction = ("<", "DESC") if older else (">", "ASC")
            return self.sql.execute(
                base + f" AND seq{op}? ORDER BY seq {direction} LIMIT ?", (*args, seq, count)
            ).fetchall()

        if keys:
            anchor = self.sql.execute(
                "SELECT seq,id,round_id,payload FROM host_messages WHERE room=? AND id=?",
                (room, query[keys[0]]),
            ).fetchone()
            if not anchor or (keys == ["around"] and json.loads(anchor["payload"]).get("meta", {}).get("removed")):
                raise ApiError(404, "message_not_found", "定位消息不在此圆桌")
        if keys == ["around"]:
            left = page_side(anchor["seq"], True, limit - 1)
            right = page_side(anchor["seq"], False, limit - 1)
            l = min(len(left), max((limit - 1) // 2, limit - 1 - len(right)))
            hits = [*reversed(left[:l]), anchor, *right[: limit - 1 - l]]
        elif keys == ["after"]:
            hits = page_side(anchor["seq"], False, limit)
        else:
            hits = list(reversed(page_side(anchor["seq"] if keys else 2**63 - 1, True, limit)))
        before = hits[0]["id"] if hits and page_side(hits[0]["seq"], True, 1) else None
        after = hits[-1]["id"] if hits and page_side(hits[-1]["seq"], False, 1) else None
        selected = {r["id"]: r for r in hits}
        roots = {r["round_id"] for r in hits if r["round_id"]} - selected.keys()
        if include == "true" and roots:
            for r in self.sql.execute(
                "SELECT seq,id,payload FROM host_messages WHERE room=? AND removed=0 AND id IN ("
                + ",".join("?" for _ in roots)
                + ")",
                (room, *roots),
            ):
                selected[r["id"]] = r
        return {
            "items": [
                self.s.streams.present(json.loads(r["payload"]))
                for r in sorted(selected.values(), key=lambda r: r["seq"])
            ],
            "nextBefore": before,
            "nextAfter": after,
            "cursor": self.s.cursor(),
        }

    def rounds(self, room, query):
        limit = number(query.get("limit"), 30, 1, 100, "limit")
        position = 2**63 - 1
        if before := query.get("before"):
            cursor = self.sql.execute(
                "SELECT seq FROM host_rounds WHERE room=? AND id=?", (room, before)
            ).fetchone()
            if not cursor:
                raise ApiError(404, "round_not_found", "此圆桌没有该轮次")
            position = cursor[0]
        rows = self.sql.execute(
            "SELECT id,payload FROM host_rounds WHERE room=? AND seq<? ORDER BY seq DESC LIMIT ?",
            (room, position, limit + 1),
        ).fetchall()
        return {
            "items": [json.loads(r["payload"]) for r in rows[:limit]],
            "nextBefore": rows[limit - 1]["id"] if len(rows) > limit else None,
        }

    def view(self, room, device, changes=None):
        old = self.sql.execute(
            "SELECT payload FROM room_views WHERE room=? AND device=?", (room, device)
        ).fetchone()
        prefs = json.loads(old[0]) if old else {"authorFilter": [], "showEvents": True, "rounds": {}}
        if changes is None:
            return prefs
        if not changes or changes.keys() - prefs.keys():
            raise ApiError(400, "invalid_view", "未知房间偏好")
        if "authorFilter" in changes:
            ids = changes["authorFilter"]
            if (
                not isinstance(ids, list)
                or len(ids) > 64
                or any(not isinstance(i, str) or not 0 < len(i) <= 80 for i in ids)
            ):
                raise ApiError(400, "invalid_view", "作者筛选无效")
            prefs["authorFilter"] = list(dict.fromkeys(ids))
        if "showEvents" in changes:
            if type(changes["showEvents"]) is not bool:
                raise ApiError(400, "invalid_view", "showEvents 应为布尔值")
            prefs["showEvents"] = changes["showEvents"]
        toggles = changes.get("rounds", {})
        if not isinstance(toggles, dict) or len(toggles) > 500:
            raise ApiError(400, "invalid_view", "每次最多修改 500 个轮次偏好")
        for key, value in toggles.items():
            if not self.sql.execute(
                "SELECT 1 FROM host_rounds WHERE room=? AND id=?", (room, key)
            ).fetchone() or (value is not None and type(value) is not bool):
                raise ApiError(400, "invalid_view", "轮次或折叠值无效")
            if value is None:
                prefs["rounds"].pop(key, None)
            else:
                prefs["rounds"][key] = value
        with self.s.transaction():
            self.sql.execute(
                "INSERT INTO room_views VALUES(?,?,?) ON CONFLICT(room,device) DO UPDATE SET payload=excluded.payload",
                (room, device, json.dumps(prefs)),
            )
        return prefs
