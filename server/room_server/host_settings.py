"""Host policy defaults, disk accounting and explicit process-history retention."""

import json
import os
from pathlib import Path

from .file_store import ApiError
from .models import utc_now_iso
from .orchestrator.settings import DEFAULTS, checked


class HostSettings:
    def __init__(self, store):
        self.s = store
        if not store.obj("hostSettings", "", "current"):
            with store.transaction():
                store.save(
                    "hostSettings",
                    "",
                    "current",
                    {
                        "revision": 1,
                        "defaultMembers": ["astra", "sol", "carbon"],
                        "scribeModel": store.profiles.profile("scribe")["model"],
                        "idleMinutes": 30,
                        "contextBudgetTokens": 4096,
                        "scribeBatchSeconds": 25,
                        "retentionDays": 0,
                        "retentionTurns": 0,
                        "maxParallel": 5,
                    },
                )
        self.s.sql.execute(
            "CREATE TABLE IF NOT EXISTS retired_runs(room TEXT,id TEXT,summary TEXT,retired_at TEXT,PRIMARY KEY(room,id))"
        )

    def get(self):
        item = self.s.obj("hostSettings", "", "current")
        return {
            "ultraMode": False,
            **item,
            "orchestrator": {**DEFAULTS, **item.get("orchestrator", {})},
            "etag": f'"host-{item["revision"]}"',
        }

    def patch(self, body, tag):
        limits = {
            "idleMinutes": (1, 1440),
            "contextBudgetTokens": (512, 64000),
            "scribeBatchSeconds": (0, 30),
            "retentionDays": (0, 3650),
            "retentionTurns": (0, 100000),
            "maxParallel": (1, 32),
        }
        if not body or body.keys() - (limits.keys() | {"defaultMembers", "scribeModel", "orchestrator", "ultraMode"}):
            raise ApiError(400, "invalid_host_settings", "配置字段无效")
        for k, (lo, hi) in limits.items():
            if k in body and (type(body[k]) is not int or not lo <= body[k] <= hi):
                raise ApiError(400, "invalid_host_settings", "配置超出范围", field=k)
        if "ultraMode" in body and type(body["ultraMode"]) is not bool:
            raise ApiError(400, "invalid_host_settings", "Ultra 开关须为布尔值", field="ultraMode")
        if "defaultMembers" in body:
            ids = body["defaultMembers"]
            if not isinstance(ids, list) or len(ids) > 32 or len(set(ids)) != len(ids):
                raise ApiError(400, "invalid_host_settings", "默认名单无效")
            for mid in ids:
                self.s.profiles.eligible(mid)
        if "scribeModel" in body and (
            not isinstance(body["scribeModel"], str)
            or not body["scribeModel"].strip()
            or len(body["scribeModel"]) > 200
        ):
            raise ApiError(400, "invalid_host_settings", "默认书记员模型无效")
        with self.s.transaction():
            prior = self.get()
            self.s.profiles.check_tag(tag, prior["etag"])
            prior.pop("etag")
            if "orchestrator" in body:
                body = {
                    **body,
                    "orchestrator": {**prior["orchestrator"], **checked(body["orchestrator"], store=self.s)},
                }
            prior.update(body)
            prior["revision"] += 1
            self.s.save("hostSettings", "", "current", prior)
            if "scribeModel" in body:
                self.s.sql.execute(
                    "UPDATE member_profiles SET model=?,version=version+1 WHERE id='scribe'",
                    (body["scribeModel"],),
                )
            out = self.get()
            self.s.event("host.settings.updated", None, out)
            if "orchestrator" in body:
                self.s.event("orchestrator.settings.updated", None, {"settings": out["orchestrator"]})
        return out

    def storage(self):
        import sqlite3

        conn = self.s.sql
        tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        try:
            sizes = dict(conn.execute("SELECT name,sum(pgsize) FROM dbstat GROUP BY name"))
            method = "dbstat"
        except sqlite3.DatabaseError:
            # Windows SQLite builds may omit dbstat. Report logical byte counts with an explicit basis.
            method = "logicalBytes"
            sizes = {}

            def quote(name):
                return '"' + name.replace('"', '""') + '"'

            for table in tables:
                cols = conn.execute("PRAGMA table_info(" + quote(table) + ")").fetchall()
                lengths = ["coalesce(length(CAST(" + quote(c[1]) + " AS BLOB)),0)" for c in cols]
                if lengths:
                    try:
                        sizes[table] = conn.execute(
                            "SELECT coalesce(sum(" + "+".join(lengths) + "),0) FROM " + quote(table)
                        ).fetchone()[0]
                    except sqlite3.DatabaseError:
                        sizes[table] = None
        path = Path(self.s.db._path)
        return {
            "tables": [{"name": name, "bytes": sizes.get(name)} for name in sorted(tables)],
            "bytes": conn.execute("PRAGMA page_count").fetchone()[0]
            * conn.execute("PRAGMA page_size").fetchone()[0],
            "walBytes": os.path.getsize(str(path) + "-wal") if os.path.exists(str(path) + "-wal") else 0,
            "sizeSource": method,
            "retentionDays": self.get()["retentionDays"],
            "retentionTurns": self.get()["retentionTurns"],
        }

    def prune(self, trace):
        cfg = self.get()
        days = cfg["retentionDays"]
        turns = cfg["retentionTurns"]
        if not days and not turns:
            return 0
        rows = self.s.sql.execute(
            """SELECT * FROM (SELECT r.*,row_number() OVER(PARTITION BY room ORDER BY ended DESC,rowid DESC) AS rank
            FROM process_runs r WHERE ended IS NOT NULL) WHERE (? AND julianday('now')-julianday(ended)>?) OR (? AND rank>?) LIMIT 200""",
            (days, days, turns, turns),
        ).fetchall()
        with self.s.transaction():
            for row in rows:
                room, key = row["room"], row["id"]
                summary = trace._summary(row)
                summary["usage"] = trace.card(row)["usage"]
                summary.update(availability="legacy", limited=True, revision=row["revision"] + 1)
                self.s.sql.execute(
                    "INSERT OR REPLACE INTO retired_runs VALUES(?,?,?,?)",
                    (room, key, json.dumps(summary, ensure_ascii=False), utc_now_iso()),
                )
                self.s.sql.execute(
                    "DELETE FROM process_chunks WHERE step IN (SELECT seq FROM process_steps WHERE room=? AND run=?)",
                    (room, key),
                )
                for table, col in (
                    ("process_views", "run"),
                    ("process_steps", "run"),
                    ("process_runs", "id"),
                ):
                    self.s.sql.execute(f"DELETE FROM {table} WHERE room=? AND {col}=?", (room, key))
                self.s.sql.execute(
                    "DELETE FROM host_objects WHERE room=? AND id=? AND kind IN ('turnContext','turnSettings')",
                    (room, key),
                )
                trace.files.invalidate(room, key)
                from .process_trace import empty_card

                card = empty_card(row["state"], "legacy", row["started"])
                card.update(revision=summary["revision"], finishedAt=row["ended"])
                trace.store_card(room, key, card)
                self.s.event(
                    "turn.process.updated",
                    room,
                    {
                        "roomId": room,
                        "turnKey": key,
                        "memberId": row["member"],
                        "revision": summary["revision"],
                        "state": row["state"],
                        "group": None,
                        "stepId": None,
                        "summary": card,
                        "overflow": True,
                    },
                )
        return len(rows)
