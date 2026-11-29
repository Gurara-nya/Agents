"""Commit-first side effects. A claim is local, generation checked, and recoverable after restart."""

import asyncio
import json
import logging
import time

from .tool_activity import clean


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
                "SELECT kind,room,attempts,last_error,due_at,state FROM effects WHERE last_error IS NOT NULL AND state!='done' ORDER BY due_at DESC LIMIT 100"
            )
        ]
        return {
            "status": "degraded" if degraded or self.h.search.last_error or self.h.hooks.failures else "ok",
            "degraded": degraded,
            "effects": dict(self.sql.execute("SELECT state,count(*) FROM effects GROUP BY state")),
            "failures": failures,
            "hookFailures": self.h.hooks.failures,
            "indexingError": self.h.search.last_error,
        }

    def enqueue(self, kind, room, key, payload, delay=0):
        encoded = json.dumps(payload, ensure_ascii=False, sort_keys=True)
        self.sql.execute(
            """INSERT INTO effects(kind,room,key,payload,due_at) VALUES(?,?,?,?,?) ON CONFLICT(kind,room,key)
            DO UPDATE SET payload=excluded.payload,state='queued',due_at=excluded.due_at,attempts=0,last_error=NULL,generation=generation+1
            WHERE effects.payload!=excluded.payload""",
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

    def native_pending(self, room):
        if self.h.f.native.enabled:
            with self.s.transaction():
                self.enqueue(
                    "native_schedule",
                    room,
                    "roster",
                    {"generation": self.s.cursor(), "members": self.h.db.get_room(room).member_ids},
                )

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
                token = (row["kind"], row["room"], "" if row["kind"] == "scribe" else row["key"])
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
                    if task and (await asyncio.shield(task))["status"] != "ready":
                        raise RuntimeError("原生项目尚未就绪")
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
                self.sql.execute(
                    """UPDATE effects SET state=?,last_error=?,due_at=? WHERE kind=? AND room=? AND key=? AND generation=? AND state='running'""",
                    (state, errors, time.time() + min(60, 2**attempt), kind, room, j["key"], j["generation"]),
                )
                if errors or j["last_error"]:
                    self.s.event("host.health.updated", None, self.status())
            if kind == "scribe":
                self.s.event("scribe.updated", room, self.h.q.scribe_info(room))
