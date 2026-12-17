"""Incremental literal search over room messages and the already-public process transcript."""

import asyncio
import json
import re
import sqlite3
from contextlib import closing

from .file_store import ApiError, number
from .process_trace import clean
from .timeline import split_filter


class TimelineSearch:
    def __init__(self, store, trace):
        self.s = store
        self.sql = store.sql
        self.trace = trace
        self.task = None
        self.stopping = False
        self.wake = asyncio.Event()
        self.loop_lag_ms = 0.0
        self.last_error = None
        self.sql.executescript("""
        CREATE TABLE IF NOT EXISTS search_dirty(room TEXT,scope TEXT,source INTEGER,PRIMARY KEY(room,scope,source));
        CREATE TABLE IF NOT EXISTS search_docs(id INTEGER PRIMARY KEY,room TEXT NOT NULL,scope TEXT NOT NULL,
            source INTEGER NOT NULL,author TEXT NOT NULL,message TEXT,run TEXT,step TEXT,at TEXT NOT NULL,
            body TEXT NOT NULL,UNIQUE(scope,source));
        CREATE INDEX IF NOT EXISTS search_room_time ON search_docs(room,at DESC);
        CREATE VIRTUAL TABLE IF NOT EXISTS timeline_fts USING fts5(body,content='search_docs',content_rowid='id',tokenize='trigram');
        CREATE TRIGGER IF NOT EXISTS timeline_fts_i AFTER INSERT ON search_docs BEGIN
            INSERT INTO timeline_fts(rowid,body) VALUES(new.id,new.body); END;
        CREATE TRIGGER IF NOT EXISTS timeline_fts_d AFTER DELETE ON search_docs BEGIN
            INSERT INTO timeline_fts(timeline_fts,rowid,body) VALUES('delete',old.id,old.body); END;
        CREATE TRIGGER IF NOT EXISTS timeline_fts_u AFTER UPDATE OF body ON search_docs WHEN old.body!=new.body BEGIN
            INSERT INTO timeline_fts(timeline_fts,rowid,body) VALUES('delete',old.id,old.body);
            INSERT INTO timeline_fts(rowid,body) VALUES(new.id,new.body); END;
        CREATE TRIGGER IF NOT EXISTS msg_index_i AFTER INSERT ON host_messages BEGIN
            INSERT OR IGNORE INTO search_dirty VALUES(new.room,'messages',new.seq); END;
        CREATE TRIGGER IF NOT EXISTS msg_index_u AFTER UPDATE OF payload ON host_messages
            WHEN json_extract(new.payload,'$.body') IS NOT json_extract(old.payload,'$.body') BEGIN
            INSERT OR IGNORE INTO search_dirty VALUES(new.room,'messages',new.seq); END;
        CREATE TRIGGER IF NOT EXISTS msg_index_d AFTER DELETE ON host_messages BEGIN
            INSERT OR IGNORE INTO search_dirty VALUES(old.room,'messages',old.seq); END;
        DROP TRIGGER IF EXISTS step_index_i;
        DROP TRIGGER IF EXISTS step_index_u;
        CREATE TRIGGER step_index_i AFTER INSERT ON process_steps WHEN new.state NOT IN ('pending','running','waiting') BEGIN
            INSERT OR IGNORE INTO search_dirty VALUES(new.room,'process',new.seq); END;
        CREATE TRIGGER step_index_u AFTER UPDATE ON process_steps WHEN new.state NOT IN ('pending','running','waiting') BEGIN
            INSERT OR IGNORE INTO search_dirty VALUES(new.room,'process',new.seq); END;
        CREATE TRIGGER IF NOT EXISTS step_index_d AFTER DELETE ON process_steps BEGIN
            INSERT OR IGNORE INTO search_dirty VALUES(old.room,'process',old.seq); END;
        """)
        if not store.obj("migration", "", "search-v1"):
            with self.sql:
                self.sql.execute(
                    "INSERT OR IGNORE INTO search_dirty SELECT room,'messages',seq FROM host_messages"
                )
                self.sql.execute(
                    "INSERT OR IGNORE INTO search_dirty SELECT room,'process',seq FROM process_steps"
                )
                store.save("migration", "", "search-v1", {"version": 1})

    @staticmethod
    def document(sql, room, scope, seq):
        if scope == "messages":
            row = sql.execute(
                "SELECT payload FROM host_messages WHERE room=? AND removed=0 AND seq=?", (room, seq)
            ).fetchone()
            if row:
                msg = json.loads(row[0])
                doc = (
                    msg["authorId"],
                    msg["id"],
                    (msg.get("processRef") or {}).get("turnKey"),
                    None,
                    msg["createdAt"],
                    msg["body"],
                )
        else:
            row = sql.execute(
                """SELECT s.*,r.member,r.origin,r.source FROM process_steps s JOIN process_runs r
                ON s.room=r.room AND s.run=r.id WHERE s.room=? AND s.seq=?
                AND NOT EXISTS (SELECT 1 FROM host_messages m WHERE m.room=s.room AND m.id=s.run AND m.removed=1)""",
                (room, seq),
            ).fetchone()
            if row:
                source = row["run"] if row["origin"] == "message" else None
                if not source:
                    saved = sql.execute(
                        "SELECT payload FROM effects WHERE kind='scribe' AND room=? AND key=?",
                        (room, row["source"]),
                    ).fetchone()
                    refs = json.loads(saved[0]).get("refs", []) if saved else []
                    source = next(
                        (
                            r
                            for r in reversed(refs)
                            if isinstance(r, str)
                            and sql.execute(
                                "SELECT 1 FROM host_messages WHERE room=? AND id=?", (room, r)
                            ).fetchone()
                        ),
                        None,
                    )
                attrs = json.loads(row["attributes"])
                fields = [
                    row["title"],
                    *(
                        v
                        for k, v in attrs.items()
                        if k in ("command", "path", "cwd", "file", "toolName") and isinstance(v, str)
                    ),
                    "".join(
                        r[0]
                        for r in sql.execute(
                            "SELECT body FROM process_chunks WHERE step=? ORDER BY pos", (seq,)
                        )
                    ),
                ]
                fields.extend(v for v in attrs.get("paths", []) if isinstance(v, str))
                fields.extend(
                    v
                    for action in attrs.get("commandActions", [])
                    if isinstance(action, dict)
                    for k, v in action.items()
                    if k in ("path", "query", "command") and isinstance(v, str)
                )
                doc = (
                    row["member"],
                    source,
                    row["run"],
                    row["id"],
                    row["started"],
                    clean("\n".join(v for v in fields if v)),
                )
        return (
            dict(zip(("author", "message", "run", "step", "at", "body"), doc), scope=scope) if row else None
        )

    def sync(self, room, scope, seq, sql=None):
        sql = sql or self.sql
        doc = self.document(sql, room, scope, seq)
        if doc:
            sql.execute(
                """INSERT INTO search_docs(room,scope,source,author,message,run,step,at,body) VALUES(?,?,?,?,?,?,?,?,?)
                ON CONFLICT(scope,source) DO UPDATE SET author=excluded.author,message=excluded.message,run=excluded.run,
                step=excluded.step,at=excluded.at,body=excluded.body""",
                (room, scope, seq, *(doc[k] for k in ("author", "message", "run", "step", "at", "body"))),
            )
        else:
            sql.execute("DELETE FROM search_docs WHERE room=? AND scope=? AND source=?", (room, scope, seq))
        sql.execute("DELETE FROM search_dirty WHERE room=? AND scope=? AND source=?", (room, scope, seq))

    def batch(self, limit=200):
        def fill(conn):
            done = 0
            while done < limit and not self.stopping:
                with conn:
                    conn.execute("BEGIN IMMEDIATE")
                    rows = conn.execute(
                        "SELECT room,scope,source FROM search_dirty ORDER BY rowid LIMIT ?",
                        (min(8, limit - done),),
                    ).fetchall()
                    for room, scope, seq in rows:
                        self.sync(room, scope, seq, conn)
                if not rows:
                    break
                done += len(rows)
            return done

        if self.s.db._path == ":memory:":
            return fill(self.sql)
        with closing(sqlite3.connect(self.s.db._path, timeout=0.15)) as conn:
            conn.row_factory = sqlite3.Row
            return fill(conn)

    def start(self):
        self.stopping = False

        async def worker():
            loop = asyncio.get_running_loop()
            while not self.stopping:
                try:
                    if effects := getattr(self.s.db, "effects", None):
                        with self.s.transaction():
                            if self.sql.execute("SELECT 1 FROM search_dirty LIMIT 1").fetchone():
                                effects.index_pending()
                    elif self.s.db._path == ":memory:":
                        self.batch(8)
                    else:
                        await asyncio.to_thread(self.batch)
                except sqlite3.Error as exc:
                    self.last_error = str(exc)
                else:
                    self.last_error = None
                due = loop.time() + 2
                try:
                    await asyncio.wait_for(self.wake.wait(), 2)
                except TimeoutError:
                    self.loop_lag_ms = max(0, (loop.time() - due) * 1000)

        self.task = asyncio.create_task(worker())

    async def close(self):
        self.stopping = True
        self.wake.set()
        if self.task:
            await self.task

    async def query(self, room, query):
        term = query.get("q", "").strip()
        if not 1 <= len(term) <= 240 or "\x00" in term:
            raise ApiError(400, "invalid_search", "搜索词需为 1–240 个字符")
        scopes = split_filter(query.get("scope", "messages,process"))
        authors = split_filter(query.get("authorId"))
        if not scopes or set(scopes) - {"messages", "process"} or len(authors) > 64:
            raise ApiError(400, "invalid_filter", "搜索范围或作者筛选无效")
        limit = number(query.get("limit"), 20, 1, 100, "limit")
        scope_sql = "scope IN (" + ",".join("?" for _ in scopes) + ")"
        pending = self.sql.execute(
            "SELECT count(*) FROM search_dirty WHERE room=? AND " + scope_sql, (room, *scopes)
        ).fetchone()[0]
        overlay = self.sql.execute(
            "SELECT scope,source FROM search_dirty WHERE room=? AND "
            + scope_sql
            + " ORDER BY rowid DESC LIMIT 32",
            (room, *scopes),
        ).fetchall()
        if "process" in scopes:
            overlay = [
                *overlay,
                *(
                    ("process", r[0])
                    for r in self.sql.execute(
                        "SELECT seq FROM process_steps WHERE room=? AND state IN ('running','waiting','pending') ORDER BY seq DESC LIMIT 256",
                        (room,),
                    )
                ),
            ]
        where = [
            "d.room=?",
            "d." + scope_sql,
            "NOT EXISTS(SELECT 1 FROM host_messages m WHERE m.room=d.room AND m.id=d.message AND m.removed=1)",
            "NOT EXISTS(SELECT 1 FROM search_dirty q WHERE q.room=d.room AND q.scope=d.scope AND q.source=d.source)",
        ]
        args = [room, *scopes]
        source = "search_docs d"
        if authors:
            where.append("d.author IN (" + ",".join("?" for _ in authors) + ")")
            args.extend(authors)
        if len(term) >= 3:
            source += " JOIN timeline_fts ON timeline_fts.rowid=d.id"
            where.append("timeline_fts MATCH ?")
            args.append('"' + term.replace('"', '""') + '"')
        else:
            where.append("instr(lower(d.body),lower(?))>0")
            args.append(term)
        pattern = re.compile(re.escape(term), re.IGNORECASE)
        results = []
        candidates = list(
            self.sql.execute(
                "SELECT d.* FROM "
                + source
                + " WHERE "
                + " AND ".join(where)
                + " ORDER BY d.at DESC,d.id DESC LIMIT ?",
                (*args, limit),
            )
        )
        fresh = {tuple(r) for r in overlay}
        candidates = [r for r in candidates if (r["scope"], r["source"]) not in fresh]
        for scope, seq in fresh:
            r = self.document(self.sql, room, scope, seq)
            if r and (not authors or r["author"] in authors):
                candidates.append({**r, "source": seq})
        for r in sorted(candidates, key=lambda x: (x["at"], x["scope"], x["source"]), reverse=True):
            match = pattern.search(r["body"])
            if not match:
                continue
            start = max(0, match.start() - 55)
            snippet = r["body"][start : max(start + 180, match.end() + 40)]
            results.append(
                {
                    "scope": r["scope"],
                    "messageId": r["message"],
                    "turnKey": r["run"],
                    "stepId": r["step"],
                    "authorId": r["author"],
                    "createdAt": r["at"],
                    "snippet": snippet,
                    "highlights": [[m.start(), m.end()] for m in pattern.finditer(snippet)],
                }
            )
        return {"items": results[:limit], "indexing": {"pending": pending}}
