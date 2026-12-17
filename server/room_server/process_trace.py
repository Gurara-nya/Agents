"""Device-foldable public execution records, independent of private model reasoning."""

from __future__ import annotations

import asyncio
import hashlib
import json
import time
from datetime import datetime

from .file_store import ApiError, number
from .models import utc_now_iso
from .patches import parse_patch
from .process_files import ProcessFiles
from .tool_activity import clean, input_fields, member_ids, phase
from .turn_phase import add_phase, step_info

GROUPS = {
    "run": "运行",
    "plan": "计划",
    "progress": "公开进度",
    "tools": "工具调用",
    "approvals": "审批",
    "changes": "文件变更",
    "usage": "用量与结果",
}
TERMINAL = {"done", "failed", "cancelled", "uncertain", "rejected", "expired"}
STEP_LIMIT = 256
DETAIL_LIMIT = 65536
TURN_LIMIT = 1024 * 1024


def identifier(kind, source):
    return "step_" + hashlib.sha256((kind + "\0" + str(source)).encode()).hexdigest()[:24]


def duration(start, end):
    if not start or not end:
        return None
    return max(
        0, round((datetime.fromisoformat(end) - datetime.fromisoformat(start)).total_seconds() * 1000)
    )


def empty_card(state, availability, started=None, *, author=None, targets=()):
    targets = member_ids(targets)
    code = (
        "delivered"
        if state == "done" and targets
        else state
        if state in ("done", "failed", "cancelled", "uncertain")
        else "received_task"
    )
    return {
        "state": state,
        "revision": 0,
        "availability": availability,
        "startedAt": started,
        "finishedAt": None,
        "durationMs": None,
        "sourceAuthorId": author,
        "targetMemberIds": targets,
        "phase": phase(code, author, targets),
        "counts": {
            "tools": 0,
            "toolsFailed": 0,
            "approvalsPending": 0,
            "changes": 0,
            "steps": 0,
            "filesChanged": 0,
            "filesRead": 0,
            "commands": 0,
        },
        "current": None,
        "latestNarration": None,
        "recentSteps": [],
        "usage": {},
    }


def with_preview(step, text):
    step["detailLength"] = len(text)
    step["previewTail"] = step["group"] == "tools"
    step["preview"] = (
        text if step["group"] == "plan" else text[-400:] if step["previewTail"] else text[:600]
    )
    return step


class ProcessTrace:
    def __init__(self, store):
        self.s = store
        self.sql = store.sql
        self.last_event = {}
        self.delayed = {}
        self.changed = {}
        self.sql.executescript("""
        CREATE TABLE IF NOT EXISTS retired_runs(room TEXT,id TEXT,summary TEXT,retired_at TEXT,PRIMARY KEY(room,id));
        CREATE TABLE IF NOT EXISTS process_runs(
          room TEXT NOT NULL, id TEXT NOT NULL, member TEXT NOT NULL, origin TEXT NOT NULL, source TEXT NOT NULL,
          vendor TEXT NOT NULL,model TEXT NOT NULL,workspace TEXT NOT NULL,state TEXT NOT NULL,started TEXT NOT NULL,
          ended TEXT,native_turn TEXT,attempt INTEGER NOT NULL DEFAULT 1,revision INTEGER NOT NULL DEFAULT 0,limited INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(room,id));
        CREATE INDEX IF NOT EXISTS process_member ON process_runs(room,member,started);
        CREATE TABLE IF NOT EXISTS process_steps(
          seq INTEGER PRIMARY KEY AUTOINCREMENT,room TEXT NOT NULL,run TEXT NOT NULL,id TEXT NOT NULL,
          category TEXT NOT NULL,kind TEXT NOT NULL,title TEXT NOT NULL,state TEXT NOT NULL,parent TEXT,
          started TEXT NOT NULL,ended TEXT,updated TEXT NOT NULL,attributes TEXT NOT NULL,
          chars INTEGER NOT NULL DEFAULT 0,truncated INTEGER NOT NULL DEFAULT 0,UNIQUE(room,run,id),
          FOREIGN KEY(room,run) REFERENCES process_runs(room,id));
        CREATE TABLE IF NOT EXISTS process_chunks(step INTEGER NOT NULL REFERENCES process_steps(seq),
          pos INTEGER NOT NULL,body TEXT NOT NULL,PRIMARY KEY(step,pos));
        CREATE TABLE IF NOT EXISTS process_views(room TEXT NOT NULL,run TEXT NOT NULL,device TEXT NOT NULL,
          payload TEXT NOT NULL,PRIMARY KEY(room,run,device));
        """)
        columns = {r[1] for r in self.sql.execute("PRAGMA table_info(process_steps)")}
        for column in ("step_revision", "text_generation"):
            if column not in columns:
                self.sql.execute(
                    f"ALTER TABLE process_steps ADD COLUMN {column} INTEGER NOT NULL DEFAULT 0"
                )
        self.files = ProcessFiles(self)
        self.hydrate_cards()
        self.sql.commit()

    def _row(self, room, key):
        return self.sql.execute("SELECT * FROM process_runs WHERE room=? AND id=?", (room, key)).fetchone()

    def card(self, row):
        room, key = row["room"], row["id"]
        card = empty_card(row["state"], "recorded", row["started"])
        card.update(
            revision=row["revision"],
            finishedAt=row["ended"],
            durationMs=duration(row["started"], row["ended"]),
        )
        groups = self.sql.execute(
            "SELECT category,state,count(*) FROM process_steps WHERE room=? AND run=? GROUP BY category,state",
            (room, key),
        )
        counts = card["counts"]
        for category, state, n in groups:
            counts["steps"] += n
            if category in ("tools", "changes"):
                counts[category] += n
            if category == "tools" and state in ("failed", "rejected"):
                counts["toolsFailed"] += n
            if category == "approvals" and state in ("pending", "waiting", "running"):
                counts["approvalsPending"] += n
        latest = self.sql.execute(
            """SELECT seq,id,updated FROM process_steps WHERE room=? AND run=? AND category='progress'
            AND kind IN ('summary','narration','toolProgress') AND chars>0 ORDER BY updated DESC,seq DESC LIMIT 1""",
            (room, key),
        ).fetchone()
        if latest:
            card["latestNarration"] = {
                "stepId": latest["id"],
                "text": clean(self._text(latest["seq"]))[:160],
                "at": latest["updated"],
            }
        usage = {}
        fields = {
            "tokens": (
                "inputTokens",
                "outputTokens",
                "cachedInputTokens",
                "cachedReadTokens",
                "cachedWriteTokens",
                "reasoningOutputTokens",
                "totalTokens",
                "modelContextWindow",
            ),
            "context": ("used", "size"),
            "response": ("characters",),
        }
        for kind, attrs in self.sql.execute(
            "SELECT kind,attributes FROM process_steps WHERE room=? AND run=? AND category='usage' ORDER BY seq",
            (room, key),
        ):
            raw = json.loads(attrs)
            for field in fields.get(kind, ()):
                if type(raw.get(field)) is int:
                    usage[field] = raw[field]
        if "cachedReadTokens" in usage:
            usage.setdefault("cachedInputTokens", usage["cachedReadTokens"])
        card["usage"] = usage
        rows = self.sql.execute(
            """SELECT seq,id,category,kind,title,state,started,updated,attributes,chars FROM process_steps
            WHERE room=? AND run=? AND category!='usage' AND (category!='run' OR state IN ('failed','cancelled','uncertain')
            OR kind IN ('modelChange','compaction')) ORDER BY (kind='activity'),started DESC,seq DESC LIMIT 4""",
            (room, key),
        ).fetchall()
        selected = [v for v in rows if v["kind"] != "activity"] or rows
        for v in reversed(selected):
            brief = step_info(self, v)
            preview = (
                self.public_text(v["seq"])[:160]
                if v["category"] in ("progress", "plan", "approvals")
                else (json.loads(v["attributes"]).get("command") or v["title"])[:160]
            )
            card["recentSteps"].append(
                {**brief, "at": v["started"], "updatedAt": v["updated"], "preview": preview}
            )
        files = self.files.evidence(room, key)
        counts.update(
            filesChanged=files["changedCount"],
            filesRead=files["readCount"],
            commands=self.sql.execute(
                """SELECT count(*) FROM process_steps WHERE room=? AND run=? AND category='tools' AND
               (json_extract(attributes,'$.toolKind')='execute' OR json_type(attributes,'$.command')='text'
                OR json_extract(attributes,'$.nativeType')='mcpToolCall' OR (json_type(attributes,'$.server')='text' AND json_type(attributes,'$.tool')='text'))""",
                (room, key),
            ).fetchone()[0],
        )
        return add_phase(
            self, card, room, key, row["source"], row["origin"], row["member"], attempt=row["attempt"]
        )

    def store_card(self, room, key, card):
        ref = {"turnKey": key, "defaultCollapsed": True, "summary": card}
        self.sql.execute(
            "UPDATE host_messages SET payload=json_set(payload,'$.processRef',json(?)) WHERE room=? AND id=?",
            (json.dumps(ref, ensure_ascii=False), room, key),
        )

    def hydrate_cards(self):
        rows = self.sql.execute("""SELECT r.* FROM process_runs r JOIN host_messages m ON r.room=m.room AND r.id=m.id
             WHERE json_extract(m.payload,'$.processRef.summary.revision') IS NOT r.revision OR json_type(m.payload,'$.processRef.summary.phase') IS NULL""").fetchall()
        for row in rows:
            self.store_card(row["room"], row["id"], self.card(row))
        for (
            room,
            key,
        ) in self.sql.execute("""SELECT room,id FROM host_messages m WHERE (json_extract(payload,'$.processRef.summary') IS NULL OR json_type(payload,'$.processRef.summary.phase') IS NULL)
            AND json_extract(payload,'$.authorId') NOT IN ('user','system') AND (json_type(payload,'$.processRef')='object' OR json_array_length(payload,'$.toolCalls')>0
            OR EXISTS(SELECT 1 FROM host_work w WHERE w.room=m.room AND w.reply=m.id))""").fetchall():
            summary, steps = self._legacy(room, key)
            self.store_card(room, key, self.legacy_card(room, key, summary, steps))
        for room, aid, data in self.sql.execute(
            "SELECT room,id,payload FROM approvals WHERE json_type(payload,'$.stepId') IS NULL"
        ).fetchall():
            item = json.loads(data)
            step = self.sql.execute(
                "SELECT id FROM process_steps WHERE room=? AND run=? AND category='approvals' AND json_extract(attributes,'$.approvalId')=? ORDER BY seq DESC LIMIT 1",
                (room, item.get("turnKey"), aid),
            ).fetchone()
            self.s.save("approval", room, aid, {**item, "stepId": step[0] if step else None})

    def legacy_card(self, room, key, summary, steps):
        card = empty_card(summary["state"], summary["availability"])
        card["revision"] = summary.get("revision", 0)
        card["counts"].update(
            steps=len(steps),
            tools=len(steps),
            toolsFailed=sum(step["status"] == "failed" for step, _ in steps),
        )
        return add_phase(
            self, card, room, key, summary.get("sourceId"), summary["origin"], summary["memberId"]
        )

    def remember(self, room, key, ids):
        token = (room, key)
        pending = self.changed.setdefault(token, {})
        if pending is None:
            return
        for sid in ids:
            pending[sid] = None
            if len(pending) > 32:
                self.changed[token] = None
                break

    def remember_open(self, room, key):
        ids = self.sql.execute(
            "SELECT id FROM process_steps WHERE room=? AND run=? AND state IN ('running','pending','waiting')",
            (room, key),
        )
        self.remember(room, key, (r[0] for r in ids))

    def _emit(self, room, key, group, step):
        token = (room, key)
        handle = self.delayed.pop(token, None)
        if handle:
            handle.cancel()
        row = self._row(room, key)
        if not row:
            return
        self.last_event[token] = time.monotonic()
        card = self.card(row)
        self.store_card(room, key, card)
        ids = self.changed.pop(token, {})
        delta = {"overflow": ids is None}
        if ids is not None:
            changes = []
            if ids:
                for item in self.sql.execute(
                    "SELECT seq,id,category,state,text_generation FROM process_steps WHERE room=? AND run=? AND id IN ("
                    + ",".join("?" for _ in ids)
                    + ") ORDER BY seq",
                    (room, key, *ids),
                ):
                    changes.append(
                        {
                            "stepId": item["id"],
                            "group": item["category"],
                            "status": item["state"],
                            "detailLength": len(clean(self._text(item["seq"]))),
                            "textGeneration": item["text_generation"],
                        }
                    )
            delta["changed"] = changes
        self.s.event(
            "turn.process.updated",
            room,
            dict(
                roomId=room,
                turnKey=key,
                memberId=row["member"],
                state=row["state"],
                revision=row["revision"],
                group=group,
                stepId=step,
                summary=card,
                **delta,
            ),
        )

    def _flush(self, room, key):
        with self.s.transaction():
            self._emit(room, key, None, None)

    def close(self):
        for room, key in list(self.delayed):
            self._flush(room, key)
        self.delayed.clear()
        self.last_event.clear()

    def notify(self, room, key, group=None, step=None, *, coalesce=False):
        self.sql.execute("UPDATE process_runs SET revision=revision+1 WHERE room=? AND id=?", (room, key))
        token = (room, key)
        if step:
            self.sql.execute(
                "UPDATE process_steps SET step_revision=(SELECT revision FROM process_runs WHERE room=? AND id=?) WHERE room=? AND run=? AND id=?",
                (room, key, room, key, step),
            )
            self.remember(room, key, [step])
        if group in ("changes", "tools") or group is None:
            self.files.invalidate(room, key)
        wait = 0.2 - (time.monotonic() - self.last_event.get(token, 0))
        if coalesce and wait > 0:
            if token not in self.delayed:
                self.delayed[token] = asyncio.get_running_loop().call_later(wait, self._flush, room, key)
            return
        self._emit(room, key, group, step)

    def begin(self, room, key, member, origin, source, profile, workspace):
        now = utc_now_iso()
        self.sql.execute(
            """INSERT INTO process_runs(room,id,member,origin,source,vendor,model,workspace,state,started)
          VALUES(?,?,?,?,?,?,?,?,'preparing',?) ON CONFLICT(room,id) DO UPDATE SET
          attempt=attempt+1,state='preparing',ended=NULL,native_turn=NULL,model=excluded.model,workspace=excluded.workspace""",
            (
                room,
                key,
                member,
                origin,
                source,
                profile["vendor"],
                profile["model"],
                json.dumps(workspace, ensure_ascii=False),
                now,
            ),
        )
        self.remember_open(room, key)
        self.sql.execute(
            """UPDATE process_steps SET state='uncertain',ended=?,updated=? WHERE room=? AND run=?
            AND state IN ('running','waiting','pending')""",
            (now, now, room, key),
        )
        attempt = self._row(room, key)["attempt"]
        self.step(
            room,
            key,
            "run",
            "setup",
            f"setup-{attempt}",
            "准备原生会话",
            "running",
            attributes={
                "attempt": attempt,
                "configuredCwd": workspace["configuredCwd"],
                "vendor": profile["vendor"],
                "model": profile["model"],
            },
        )

    def ready(self, room, key, workspace, model, settings=None):
        run = self._row(room, key)
        if not run:
            return
        if settings:
            self.s.save("turnSettings", room, key, settings)
        self.sql.execute(
            "UPDATE process_runs SET workspace=?,model=? WHERE room=? AND id=?",
            (json.dumps(workspace, ensure_ascii=False), model, room, key),
        )
        self.step(
            room,
            key,
            "run",
            "setup",
            f"setup-{run['attempt']}",
            "原生会话就绪",
            "done",
            attributes={
                "processCwd": workspace["processCwd"],
                "nativeCwd": workspace["nativeCwd"],
                "evidence": workspace["evidence"],
            },
        )

    def started(self, room, key, native):
        run = self._row(room, key)
        if not run:
            return
        self.sql.execute(
            "UPDATE process_runs SET state='running',native_turn=? WHERE room=? AND id=?",
            (native if run["vendor"] == "openai" else None, room, key),
        )
        self.step(room, key, "run", "execution", f"execute-{run['attempt']}", "模型正在处理", "running")

    def remove_steer(self, room, key, mid):
        """Remove the linked copy of a user's instruction in the live progress feed."""
        row = self.sql.execute(
            """SELECT seq,id FROM process_steps WHERE room=? AND run=? AND kind='userSteer'
               AND json_extract(attributes,'$.messageId')=?""", (room, key, mid)
        ).fetchone()
        if row:
            self.sql.execute("DELETE FROM process_chunks WHERE step=?", (row["seq"],))
            self.sql.execute(
                """UPDATE process_steps SET chars=0,title='插话已移除',updated=?,
                   text_generation=text_generation+1 WHERE seq=?""", (utc_now_iso(), row["seq"])
            )
            self.notify(room, key, "progress", row["id"])

    def step_id(self, room, key, kind, source):
        run = self._row(room, key)
        attempt = run["attempt"] if run else 1
        return identifier(kind, source if attempt == 1 else f"{attempt}/{source}")

    def step(
        self,
        room,
        key,
        category,
        kind,
        source,
        title,
        state=None,
        *,
        text=None,
        append=False,
        attributes=None,
        parent=None,
    ):
        if category not in GROUPS or not self._row(room, key):
            return
        sid = self.step_id(room, key, kind, source)
        row = self.sql.execute(
            "SELECT * FROM process_steps WHERE room=? AND run=? AND id=?", (room, key, sid)
        ).fetchone()
        now = utc_now_iso()
        label = clean(title or kind)[:240]
        attr = {
            k: clean(v)[: 4096 if k in ("command", "arguments", "inputSummary") else 1024]
            if isinstance(v, str)
            else v
            for k, v in (attributes or {}).items()
            if k not in ("paths", "commandActions")
            and v is not None
            and isinstance(v, (str, int, float, bool))
        }
        props = attributes or {}
        if "arguments" in props:
            normalized = input_fields(props["arguments"])
            if normalized:
                attr["arguments"] = normalized["arguments"]
                for name, value in normalized.items():
                    attr.setdefault(name, value)
        if "targetMemberIds" in props or "to" in props:
            attr["targetMemberIds"] = member_ids(props.get("targetMemberIds", props.get("to")))
        if isinstance(props.get("paths"), list):
            attr["paths"] = list(
                dict.fromkeys(clean(v)[:1024] for v in props["paths"][:128] if isinstance(v, str) and v)
            )
        if isinstance(props.get("commandActions"), list):
            attr["commandActions"] = [
                {
                    k: clean(v[k])[:1024]
                    for k in ("type", "path", "query", "name", "command")
                    if isinstance(v.get(k), str)
                }
                for v in props["commandActions"][:32]
                if isinstance(v, dict) and v.get("type") in ("read", "listFiles", "search", "unknown")
            ]
        is_new = row is None
        if not row:
            count = self.sql.execute(
                "SELECT count(*) FROM process_steps WHERE room=? AND run=?", (room, key)
            ).fetchone()[0]
            if count >= STEP_LIMIT:
                if not self._row(room, key)["limited"]:
                    self.sql.execute("UPDATE process_runs SET limited=1 WHERE room=? AND id=?", (room, key))
                    self.notify(room, key)
                return
            state = state or "running"
            self.sql.execute(
                """INSERT INTO process_steps(room,run,id,category,kind,title,state,parent,started,ended,updated,attributes)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?)""",
                (
                    room,
                    key,
                    sid,
                    category,
                    kind,
                    label,
                    state,
                    parent,
                    now,
                    now if state in TERMINAL else None,
                    now,
                    json.dumps(attr, ensure_ascii=False),
                ),
            )
            row = self.sql.execute(
                "SELECT * FROM process_steps WHERE room=? AND run=? AND id=?", (room, key, sid)
            ).fetchone()
            changed = True
        else:
            oldattr = json.loads(row["attributes"])
            state = state or row["state"]
            if row["state"] in TERMINAL and state not in TERMINAL:
                state = row["state"]
            merged = {**oldattr, **attr}
            if category == "usage" and kind == "tokens" and "totalTokens" not in attr and (
                "inputTokens" in attr or "outputTokens" in attr
            ):
                merged.pop("totalTokens", None)
            label = clean(title)[:240] if title else row["title"]
            changed = (
                label != row["title"]
                or state != row["state"]
                or merged != oldattr
                or (parent and parent != row["parent"])
            )
            if changed:
                self.sql.execute(
                    """UPDATE process_steps SET title=?,state=?,parent=coalesce(?,parent),ended=?,updated=?,attributes=? WHERE seq=?""",
                    (
                        label,
                        state,
                        parent,
                        (row["ended"] or now) if state in TERMINAL else None,
                        now,
                        json.dumps(merged, ensure_ascii=False),
                        row["seq"],
                    ),
                )
        if text is not None and (text or not append):
            current = row["chars"]
            exposed_prefix = self.public_text(row["seq"]) if append and current else ""
            used = self.sql.execute(
                "SELECT coalesce(sum(chars),0) FROM process_steps WHERE room=? AND run=?", (room, key)
            ).fetchone()[0]
            budget = max(
                0,
                min(
                    DETAIL_LIMIT - (current if append else 0),
                    TURN_LIMIT - used + (0 if append else current),
                ),
            )
            value = clean(str(text)[: budget + 256])[:budget]
            truncated = int(len(str(text)) > budget or (append and row["truncated"]))
            if not append:
                old = self._text(row["seq"])
                if old == value and row["truncated"] == truncated:
                    if changed:
                        self.notify(room, key, category, sid)
                    return
                if old and not clean(value).startswith(clean(old)):
                    self.sql.execute(
                        "UPDATE process_steps SET text_generation=text_generation+1 WHERE seq=?",
                        (row["seq"],),
                    )
                self.sql.execute("DELETE FROM process_chunks WHERE step=?", (row["seq"],))
                current = 0
            if value:
                self.sql.execute("INSERT INTO process_chunks VALUES(?,?,?)", (row["seq"], current, value))
            if value or not append or truncated != row["truncated"]:
                self.sql.execute(
                    "UPDATE process_steps SET chars=?,truncated=?,updated=? WHERE seq=?",
                    (current + len(value), truncated, now, row["seq"]),
                )
                if exposed_prefix and not self.public_text(row["seq"]).startswith(exposed_prefix):
                    self.sql.execute(
                        "UPDATE process_steps SET text_generation=text_generation+1 WHERE seq=?",
                        (row["seq"],),
                    )
                changed = True
        if changed:
            self.notify(room, key, category, sid, coalesce=append and not is_new and state not in TERMINAL)

    def _text(self, seq):
        return "".join(
            r[0]
            for r in self.sql.execute("SELECT body FROM process_chunks WHERE step=? ORDER BY pos", (seq,))
        )

    def public_text(self, seq):
        return clean(self._text(seq))

    def finish(self, room, key, state, *, model=None, error=None):
        run = self._row(room, key)
        if not run:
            return
        now = utc_now_iso()
        self.sql.execute(
            "UPDATE process_runs SET state=?,ended=?,model=coalesce(?,model) WHERE room=? AND id=?",
            (state, now, model, room, key),
        )
        execution = f"execute-{run['attempt']}"
        if self.sql.execute(
            "SELECT 1 FROM process_steps WHERE room=? AND run=? AND id=?",
            (room, key, self.step_id(room, key, "execution", execution)),
        ).fetchone():
            self.step(room, key, "run", "execution", execution, "模型回合结束", state, text=error)
        elif error:
            self.step(room, key, "run", "error", "setup-error", "会话准备失败", state, text=error)
        self.remember_open(room, key)
        self.sql.execute(
            """UPDATE process_steps SET state=CASE WHEN ?='done' AND (category IN ('tools','approvals') OR kind='roundtableAction') THEN 'uncertain'
            ELSE ? END, ended=?,updated=? WHERE room=? AND run=? AND state IN ('running','pending','waiting')""",
            (state, state, now, now, room, key),
        )
        self.notify(room, key)
        self.last_event.pop((room, key), None)

    def cancel_queued(self, room, key):
        if self._row(room, key):
            self.finish(room, key, "cancelled")
            return
        # A reserved reply id can be cancelled before any message or native process exists.
        summary, steps = self._legacy(room, key)
        card = self.legacy_card(room, key, summary, steps)
        self.store_card(room, key, card)
        self.s.event(
            "turn.process.updated",
            room,
            {
                "roomId": room,
                "turnKey": key,
                "memberId": summary["memberId"],
                "state": "cancelled",
                "revision": card["revision"],
                "group": None,
                "stepId": None,
                "changed": [],
                "overflow": False,
                "summary": card,
            },
        )

    def _summary(self, row):
        return {
            "turnKey": row["id"],
            "roomId": row["room"],
            "memberId": row["member"],
            "origin": row["origin"],
            "sourceId": row["source"],
            "state": row["state"],
            "vendor": row["vendor"],
            "model": row["model"],
            "workspace": json.loads(row["workspace"]),
            "startedAt": row["started"],
            "finishedAt": row["ended"],
            "durationMs": duration(row["started"], row["ended"]),
            "nativeTurnId": row["native_turn"],
            "attempt": row["attempt"],
            "revision": row["revision"],
            "limited": bool(row["limited"]),
            "availability": "recorded",
            "agentSettings": self.s.obj("turnSettings", row["room"], row["id"]),
            "defaultCollapsed": True,
        }

    def list(self, room, query):
        offset = number(query.get("offset"), 0, 0, 5000000, "offset")
        limit = number(query.get("limit"), 50, 1, 200, "limit")
        member = query.get("memberId")
        where = "room=?" if member is None else "room=? AND member=?"
        params = (room,) if member is None else (room, member)
        count = self.sql.execute("SELECT count(*) FROM process_runs WHERE " + where, params).fetchone()[0]
        rows = self.sql.execute(
            "SELECT * FROM process_runs WHERE "
            + where
            + " ORDER BY started DESC,rowid DESC LIMIT ? OFFSET ?",
            (*params, limit, offset),
        )
        return {
            "items": [self._summary(r) for r in rows],
            "total": count,
            "offset": offset,
            "nextOffset": offset + limit if offset + limit < count else None,
        }

    def _legacy(self, room, key):
        job = self.sql.execute(
            "SELECT member,source,state FROM host_work WHERE room=? AND reply=?", (room, key)
        ).fetchone()
        cancelled = bool(job and job["state"] == "cancelled")
        retired=self.sql.execute("SELECT summary FROM retired_runs WHERE room=? AND id=?",(room,key)).fetchone()
        if retired:return json.loads(retired[0]),[]
        try:
            m = self.s.message(room, key)
        except KeyError:
            if not cancelled:
                raise
            m = {
                "authorId": job["member"],
                "replyToId": job["source"],
                "state": "cancelled",
                "kind": "chat",
            }
            available = False
        else:
            available = m["authorId"] not in ("user", "system") and m.get("kind", "chat") == "chat"
        tools = (m.get("toolCalls") or []) if available else []
        steps = []
        for t in tools:
            sid = identifier("tool", t["id"])
            detail = clean(t.get("detail", ""))[:DETAIL_LIMIT]
            steps.append(
                (
                    {
                        "id": sid,
                        "group": "tools",
                        "kind": "tool",
                        "title": clean(t.get("title", "工具")),
                        "status": t.get("status", "uncertain"),
                        "parentId": None,
                        "startedAt": None,
                        "finishedAt": None,
                        "updatedAt": None,
                        "durationMs": None,
                        "hasDetail": True,
                        "hasText": bool(detail),
                        "detailAvailability": "text" if detail else "metadataOnly",
                        "detailLength": len(detail),
                        "truncated": False,
                        "defaultCollapsed": True,
                        "attributes": {"toolKind": t.get("kind", "other")},
                    },
                    detail,
                )
            )
        summary = {
            "turnKey": key,
            "roomId": room,
            "memberId": m["authorId"],
            "origin": "message",
            "sourceId": job["source"] if job else m.get("replyToId"),
            "state": m["state"],
            "vendor": None,
            "model": None,
            "workspace": None,
            "startedAt": None,
            "finishedAt": None,
            "durationMs": None,
            "nativeTurnId": None,
            "attempt": None,
            "revision": 1 if cancelled else 0,
            "limited": False,
            "availability": "legacy" if available else "none",
            "defaultCollapsed": True,
        }
        return summary, steps

    def view(self, room, key, device):
        row = self.sql.execute(
            "SELECT payload FROM process_views WHERE room=? AND run=? AND device=?", (room, key, device)
        ).fetchone()
        return json.loads(row[0]) if row else {"collapsed": True, "groups": {}, "steps": {}}

    def get(self, room, key, device):
        row = self._row(room, key)
        if row:
            summary = self._summary(row)
            totals = list(
                self.sql.execute(
                    """SELECT category,state,count(*) AS n FROM process_steps
                WHERE room=? AND run=? GROUP BY category,state""",
                    (room, key),
                )
            )
        else:
            summary, old = self._legacy(room, key)
            totals = [(step["group"], step["status"], 1) for step, _ in old]
        prefs = self.view(room, key, device)
        groups = []
        for group, title in GROUPS.items():
            counts = {}
            total = 0
            for category, status, n in totals:
                if category == group:
                    counts[status] = counts.get(status, 0) + n
                    total += n
            if total:
                groups.append(
                    {
                        "id": group,
                        "title": title,
                        "count": total,
                        "states": counts,
                        "collapsed": prefs["groups"].get(group, True),
                    }
                )
        source = None
        source_id = summary.get("sourceId")
        if summary.get("origin") == "milestone":
            refs = self.s.obj("scribeJob", room, source_id, {}).get("refs", [])
            source_ids = [
                mid
                for mid in refs
                if isinstance(mid, str)
                and self.sql.execute(
                    "SELECT 1 FROM host_messages WHERE room=? AND id=?", (room, mid)
                ).fetchone()
            ]
        else:
            source_ids = [source_id] if source_id else []
        if source_ids:
            msg = self.sql.execute(
                "SELECT payload FROM host_messages WHERE room=? AND id=?", (room, source_ids[-1])
            ).fetchone()
            if msg:
                raw = json.loads(msg[0])
                source = {
                    k: raw.get(k)
                    for k in (
                        "id",
                        "roomId",
                        "roundId",
                        "authorId",
                        "createdAt",
                        "excerpt",
                        "attachmentIds",
                    )
                }
                source.update(body=raw.get("body", "")[:4096], truncated=len(raw.get("body", "")) > 4096)
        return dict(
            **summary,
            groups=groups,
            view=prefs,
            sourceMessage=source,
            sourceMessageIds=source_ids,
            summary=self.card(row) if row else self.legacy_card(room, key, summary, old),
        )

    def public_step(self, row, text=None, *, structured=False):
        item = {
            "id": row["id"],
            "group": row["category"],
            "kind": row["kind"],
            "title": row["title"],
            "status": row["state"],
            "parentId": row["parent"],
            "startedAt": row["started"],
            "finishedAt": row["ended"],
            "updatedAt": row["updated"],
            "durationMs": duration(row["started"], row["ended"]),
            "attributes": json.loads(row["attributes"]),
            "hasDetail": bool(row["chars"] or json.loads(row["attributes"])),
            "hasText": bool(row["chars"]),
            "detailAvailability": "text"
            if row["chars"]
            else "metadataOnly"
            if json.loads(row["attributes"])
            else "none",
            "detailLength": row["chars"],
            "truncated": bool(row["truncated"]),
            "defaultCollapsed": True,
        }

        text = self.public_text(row["seq"]) if text is None else text
        item["textGeneration"] = row["text_generation"]
        attrs = item["attributes"]
        if row["category"] == "usage" and "cachedReadTokens" in attrs:
            attrs.setdefault("cachedInputTokens", attrs["cachedReadTokens"])
        observed = item["durationMs"]
        native = attrs.get("durationMs")
        item["observedDurationMs"] = observed
        if row["category"] == "tools" and type(native) is int and native >= 0:
            item["durationMs"] = native
            item["durationSource"] = "runtime"
        else:
            item["durationSource"] = "host" if observed is not None else None
        if row["category"] == "changes":
            files = parse_patch(text)
            if files and row["truncated"]:
                files[-1].update(statsComplete=False, additions=None, deletions=None)
            attrs = item["attributes"]
            attrs["fileCount"] = attrs.get("fileCount", attrs.get("files", len(files)))
            attrs["fileChanges"] = files
            if structured:
                attrs["files"] = (
                    [{**f, "patch": text[f["offset"] : f["offset"] + f["length"]]} for f in files]
                    if files
                    else 0
                )
        return with_preview(item, text)

    @staticmethod
    def structured(query):
        fmt = query.get("fileFormat", "compact")
        if fmt not in ("compact", "structured"):
            raise ApiError(400, "invalid_parameter", "fileFormat 应为 compact 或 structured")
        return fmt == "structured"

    def steps(self, room, key, query):
        group = query.get("group")
        structured = self.structured(query)
        if group and group not in GROUPS:
            raise ApiError(400, "invalid_group", "未知过程分组")
        offset = number(query.get("offset"), 0, 0, 10000, "offset")
        limit = number(query.get("limit"), 50, 1, 200, "limit")
        if self._row(room, key):
            where = "room=? AND run=?" + (" AND category=?" if group else "")
            args = (room, key, group) if group else (room, key)
            total = self.sql.execute("SELECT count(*) FROM process_steps WHERE " + where, args).fetchone()[
                0
            ]
            rows = self.sql.execute(
                "SELECT * FROM process_steps WHERE " + where + " ORDER BY seq LIMIT ? OFFSET ?",
                (*args, limit, offset),
            )
            items = [self.public_step(r, structured=structured) for r in rows]
        else:
            values = [
                with_preview(s, text)
                for s, text in self._legacy(room, key)[1]
                if not group or s["group"] == group
            ]
            total = len(values)
            items = values[offset : offset + limit]
        return {
            "items": items,
            "total": total,
            "offset": offset,
            "nextOffset": offset + limit if offset + limit < total else None,
        }

    def detail(self, room, key, sid, query):
        structured = self.structured(query)
        off = number(query.get("offset"), 0, 0, DETAIL_LIMIT, "offset")
        limit = number(query.get("limit"), 4096, 1, 16384, "limit")
        row = self.sql.execute(
            "SELECT * FROM process_steps WHERE room=? AND run=? AND id=?", (room, key, sid)
        ).fetchone()
        if row:
            text = clean(self._text(row["seq"]))
            step = self.public_step(row, text, structured=structured)
        elif not self._row(room, key):
            matching = next((p for p in self._legacy(room, key)[1] if p[0]["id"] == sid), None)
            if not matching:
                raise ApiError(404, "step_not_found", "没有这个过程步骤")
            step, text = matching
            with_preview(step, text)
        else:
            raise ApiError(404, "step_not_found", "没有这个过程步骤")
        generation = step.get("textGeneration", 0)
        if (
            "generation" in query
            and number(query["generation"], 0, 0, 2**63 - 1, "generation") != generation
        ):
            raise ApiError(
                409, "step_text_changed", "步骤正文已被替换，请从头读取", textGeneration=generation
            )
        if "tail" in query:
            if "offset" in query or "limit" in query:
                raise ApiError(400, "invalid_parameter", "tail 与 offset/limit 不能合用")
            limit = number(query["tail"], 4096, 1, 16384, "tail")
            off = max(0, len(text) - limit)
        step.pop("preview", None)
        step.pop("previewTail", None)
        return {
            "step": step,
            "text": text[off : off + limit],
            "offset": off,
            "total": len(text),
            "endOffset": min(len(text), off + limit),
            "textGeneration": generation,
            "nextOffset": off + limit if off + limit < len(text) else None,
        }

    def set_view(self, room, key, device, data):
        if not self._row(room, key):
            self._legacy(room, key)
        if not data or set(data) - {"collapsed", "groups", "steps", "reset"}:
            raise ApiError(400, "invalid_view", "折叠设置无效")
        prefs = (
            {"collapsed": True, "groups": {}, "steps": {}} if data.get("reset") else self.view(room, key, device)
        )
        if "collapsed" in data:
            if type(data["collapsed"]) is not bool:
                raise ApiError(400, "invalid_view", "collapsed 应为布尔值")
            prefs["collapsed"] = data["collapsed"]
        for field in ("groups", "steps"):
            if field not in data:
                continue
            changes = data[field]
            if not isinstance(changes, dict) or len(changes) > STEP_LIMIT:
                raise ApiError(400, "invalid_view", "折叠项格式不正确")
            if field == "groups":
                known = GROUPS
            elif self._row(room, key):
                known = {
                    r[0]
                    for r in self.sql.execute(
                        "SELECT id FROM process_steps WHERE room=? AND run=?", (room, key)
                    )
                }
            else:
                known = {s["id"] for s, _ in self._legacy(room, key)[1]}
            if any(k not in known or type(v) is not bool for k, v in changes.items()):
                raise ApiError(400, "invalid_view", "未知折叠项或值无效")
            prefs[field].update(changes)
        with self.s.transaction():
            self.sql.execute(
                "INSERT INTO process_views VALUES(?,?,?,?) ON CONFLICT(room,run,device) DO UPDATE SET payload=excluded.payload",
                (room, key, device, json.dumps(prefs)),
            )
        return prefs
