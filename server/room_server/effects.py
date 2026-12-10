"""Commit-first side effects. A claim is local, generation checked, and recoverable after restart."""

import asyncio
import json
import logging
import time

from .file_store import ApiError
from .tool_activity import clean


def native_problem(records):
    """A room dependency may need an operator. Unknown or mixed failures retain the retry policy."""
    reasons = []
    blocked = True
    for record in records:
        if record["status"] == "ready":
            continue
        code = record.get("code")
        if code == "workspace_unavailable":
            reason = "恢复项目或成员工作目录后，在圆桌菜单点击“提前启动成员（第一次回复更快）”"
        elif code == "native_thread_not_listed" or (
            code == "native_project_mismatch" and record.get("error") == "Codex 项目未列出有历史的会话"
        ):
            reason = "核对 Codex 登录账号和项目会话可见性后，在圆桌菜单点击“提前启动成员（第一次回复更快）”"
        else:
            blocked = False
            reason = str(code or "native_unavailable")[:80]
        if reason not in reasons:
            reasons.append(reason)
    return blocked and bool(reasons), "；".join(reasons) or "原生项目尚未就绪"


class Effects:
    def __init__(self, host):
        self.h = host
        self.s = host.s
        self.sql = self.s.sql
        self.wake = asyncio.Event()
        self.task = None
        self.running = {}
        self.stopping = False
        self.sql.execute("UPDATE effects SET state='queued' WHERE state='running'")
        self.sql.commit()

    def status(self):
        failures = [
            {"kind": k, "roomId": r, "key": i, "attempts": n, "error": e}
            for k, r, i, n, e in self.sql.execute(
                "SELECT kind,room,key,attempts,last_error FROM effects WHERE state='failed' ORDER BY rowid DESC LIMIT 100"
            )
        ]
        from datetime import datetime, timezone

        degraded = [
            {
                "component": k,
                "roomId": r,
                "failures": n,
                "lastError": e,
                "nextRetryAt": datetime.fromtimestamp(t, timezone.utc).isoformat()
                if st == "queued"
                else None,
            }
            for k, r, n, e, t, st in self.sql.execute(
                "SELECT kind,room,attempts,last_error,due_at,state FROM effects WHERE last_error IS NOT NULL AND state!='done' AND NOT (kind='native_schedule' AND state='blocked') ORDER BY due_at DESC LIMIT 100"
            )
        ]
        for (event, _), (count, error) in self.h.hooks.active_failures.items():
            degraded.append(
                {
                    "component": f"hook:{event}",
                    "roomId": None,
                    "failures": count,
                    "lastError": error,
                    "nextRetryAt": None,
                }
            )
        index = next((item for item in degraded if item["component"] == "search_index"), None)
        index_error = self.h.search.last_error or (index["lastError"] if index else None)
        if index_error and not index:
            degraded.append(
                {
                    "component": "search_index",
                    "roomId": None,
                    "failures": 1,
                    "lastError": index_error,
                    "nextRetryAt": None,
                }
            )
        return {
            "status": "degraded" if degraded else "ok",
            "degraded": degraded,
            "roomIssues": [
                {"roomId": room, "component": "native_schedule", "lastError": reason}
                for room, reason in self.sql.execute(
                    "SELECT room,last_error FROM effects WHERE kind='native_schedule' AND state='blocked' ORDER BY rowid DESC LIMIT 100"
                )
            ],
            "effects": dict(self.sql.execute("SELECT state,count(*) FROM effects GROUP BY state")),
            "failures": failures,
            "hookFailures": len(self.h.hooks.active_failures),
            "indexingError": index_error,
        }

    def enqueue(self, kind, room, key, payload, delay=0):
        encoded = json.dumps(payload, ensure_ascii=False, sort_keys=True)
        self.sql.execute(
            """INSERT INTO effects(kind,room,key,payload,due_at) VALUES(?,?,?,?,?) ON CONFLICT(kind,room,key)
            DO UPDATE SET payload=excluded.payload,state='queued',due_at=excluded.due_at,attempts=0,last_error=NULL,generation=generation+1
            WHERE effects.payload!=excluded.payload OR (effects.kind='native_schedule' AND effects.state IN ('failed','blocked'))""",
            (kind, room, key, encoded, time.time() + delay),
        )
        self.s.db.after_commit(self.wake.set)

    def index_pending(self):
        job = self.sql.execute(
            "SELECT state,generation FROM effects WHERE kind='search_index' AND room='' AND key='dirty'"
        ).fetchone()
        if job and job["state"] != "done":
            return
        self.enqueue("search_index", "", "dirty", {"batch": job["generation"] + 1 if job else 1})

    def native_job(self, room):
        return self.sql.execute(
            "SELECT state,generation,last_error,attempts,due_at FROM effects WHERE kind='native_schedule' AND room=? AND key='roster'",
            (room,),
        ).fetchone()

    def native_pending(self, room, *, startup=False):
        native = self.h.f.native
        if not native.enabled:
            return
        with self.s.transaction():
            rec = self.h.db.get_room(room)
            job = self.native_job(room)
            if startup and job:
                if job["state"] in ("blocked", "queued", "running"):
                    return
                if job["state"] == "failed" and job["last_error"] == "原生项目尚未就绪":
                    try:
                        members, desktops = native.preparation_roster(rec)
                        records = [native.seat(room, mid) for mid in members]
                    except (ApiError, OSError):
                        # Incomplete historical evidence needs a fresh, durable check.
                        records = []
                    if records:
                        records.extend(native.mapping(rec.project_id, v) for v in desktops)
                        blocked, reason = native_problem(records)
                        if blocked:
                            self.update_native_terminal(room, job, "blocked", reason)
                            return
            self.enqueue(
                "native_schedule",
                room,
                "roster",
                {"generation": self.s.cursor(), "members": rec.member_ids},
            )
            if job and job["last_error"]:
                self.s.event("host.health.updated", None, self.status())

    def finish_native_check(self, room, job, result):
        if result["status"] == "ready":
            self.update_native_terminal(room, job, "done", None)
        else:
            blocked, reason = native_problem([*result["members"], *result["projects"]])
            self.update_native_terminal(room, job, "blocked" if blocked else "queued", reason)

    def update_native_terminal(self, room, job, state, reason):
        with self.s.transaction():
            changed = self.sql.execute(
                """UPDATE effects SET state=?,last_error=?,attempts=?,due_at=? WHERE kind='native_schedule' AND room=? AND key='roster'
                   AND generation=? AND state IN ('failed','blocked','done') AND (state!=? OR last_error IS NOT ?)""",
                (
                    state,
                    reason,
                    1 if state == "queued" else job["attempts"],
                    time.time() + 2 if state == "queued" else job["due_at"],
                    room,
                    job["generation"],
                    state,
                    reason,
                ),
            )
            if changed.rowcount:
                self.s.event("host.health.updated", None, self.status())

    def start(self):
        self.stopping = False
        self.task = asyncio.create_task(self.loop())

    async def close(self):
        self.stopping = True
        self.wake.set()
        if self.task:
            await self.task
        jobs = list(self.running.items())
        for (kind, room, key), task in jobs:
            # A cancelled to_thread awaiter cannot terminate its Git child or release SQLite handles.
            if kind not in ("git_refresh", "search_index"):
                task.cancel()
        await asyncio.gather(*(task for _, task in jobs), return_exceptions=True)

    async def loop(self):
        while not self.stopping:
            self.wake.clear()
            now = time.time()
            due = self.sql.execute(
                """SELECT * FROM effects WHERE state='queued' AND (due_at<=? OR
                (kind='scribe' AND attempts=0 AND room IN (SELECT room FROM effects WHERE kind='scribe' AND state='queued' AND attempts=0 GROUP BY room HAVING count(*)>=5)))
                ORDER BY due_at,rowid LIMIT 64""",
                (now,),
            ).fetchall()
            for row in due:
                token = (
                    row["kind"],
                    row["room"],
                    "" if row["kind"] == "scribe" else row["key"],
                )
                if token in self.running or len(self.running) >= 8:
                    continue
                keys = [row]
                if row["kind"] == "scribe":
                    keys = self.sql.execute(
                        """SELECT * FROM effects WHERE kind='scribe' AND room=? AND state='queued' AND
                       (attempts=0 OR due_at<=?) ORDER BY rowid LIMIT 5""",
                        (row["room"], now),
                    ).fetchall()
                with self.s.db.transaction():
                    for job in keys:
                        self.sql.execute(
                            "UPDATE effects SET state='running',attempts=attempts+1 WHERE kind=? AND room=? AND key=?",
                            (job["kind"], job["room"], job["key"]),
                        )
                self.running[token] = asyncio.create_task(self.execute(token, keys))
            try:
                await asyncio.wait_for(self.wake.wait(), 0.25)
            except TimeoutError:
                pass

    async def execute(self, token, jobs):
        kind, room, _ = token
        job = jobs[0]
        errors = None
        blocked = False
        try:
            if kind == "scribe":
                await self.h.q.run_scribe_batch(room, jobs)
            elif kind == "gate":
                await self.h.work_items.gate(room, job["key"], json.loads(job["payload"]))
            elif kind == "brief":
                await self.h.q.flush_brief(room, job["key"])
            elif kind == "git_refresh":
                await self.h.board.refresh_git_status(job["key"])
            elif kind == "native_schedule":
                if self.h.f.native.enabled:
                    task = self.h.f.native.schedule(room)
                    if task:
                        result = await asyncio.shield(task)
                        if result["status"] != "ready":
                            blocked, errors = native_problem([*result["members"], *result["projects"]])
            elif kind == "mirror":
                if job["key"] == "board":
                    self.h.board._write_board_mirror(self.h.board.get_board(room), direct=True)
                elif job["key"] == "memory":
                    self.h.collaboration_api.history.mirror_memory(room)
                else:
                    self.h.minutes._write_markdown_mirror(room, direct=True)
            elif kind == "search_index":
                if self.h.s.db._path == ":memory:":
                    self.h.search.batch(8)
                else:
                    await asyncio.to_thread(self.h.search.batch)
                self.h.search.last_error = None
            else:
                raise ValueError("未知副作用类型")
        except asyncio.CancelledError:
            with self.s.db.transaction():
                for j in jobs:
                    self.sql.execute(
                        """UPDATE effects SET state='queued',attempts=max(0,attempts-1)
                    WHERE kind=? AND room=? AND key=? AND generation=? AND state='running'""",
                        (kind, room, j["key"], j["generation"]),
                    )
            raise
        except Exception as exc:
            logging.getLogger(__name__).debug("Durable effect failed", exc_info=True)
            errors = clean(str(exc))[:800]
            if kind == "search_index":
                self.h.search.last_error = errors
        finally:
            self.running.pop(token, None)
            self.wake.set()
        with self.s.transaction():
            for j in jobs:
                attempt = j["attempts"] + 1
                state = "done" if errors is None else "failed" if attempt >= 3 else "queued"
                if blocked:
                    state = "blocked"
                self.sql.execute(
                    """UPDATE effects SET state=?,last_error=?,due_at=? WHERE kind=? AND room=? AND key=? AND generation=? AND state='running'""",
                    (
                        state,
                        errors,
                        time.time() + min(60, 2**attempt),
                        kind,
                        room,
                        j["key"],
                        j["generation"],
                    ),
                )
                if errors or j["last_error"]:
                    self.s.event("host.health.updated", None, self.status())
            if kind == "scribe":
                self.s.event("scribe.updated", room, self.h.q.scribe_info(room))
