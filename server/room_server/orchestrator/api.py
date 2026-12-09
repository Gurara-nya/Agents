"""Device-authenticated Run routes. Mutations compare revisions within the write unit."""

import json

from aiohttp import web

from ..collaboration_api import response
from ..file_store import ApiError, number
from ..models import utc_now_iso
from ..storage import new_id
from . import plan as plans
from .checks import upgrade_stored
from .engine import Engine, require
from .settings import checked
from .store import dump, public
from .usage import aggregate


class OrchestratorAPI:
    def __init__(self, h):
        self.h = h
        self.e = Engine(h)
        self.s = h.s
        self.sql = self.s.sql

    def dispatch(self, req, p, b):
        method, q, tag = req.method, req.query, req.headers.get("If-Match")
        room = p[1] if len(p) >= 3 and p[0] == "rooms" else None
        path = p[2:] if room else p
        if room and path == ["messages"] and method == "POST" and b.get("mode") == "orchestrate":
            if not self.h.db.get_room(room):
                raise ApiError(404, "not_found", "圆桌不存在")
            receipt = self.e.send(room, b)
            receipt["message"] = self.s.message(room, receipt["id"])
            return web.json_response(receipt, status=202)
        if path[:1] not in (["orchestrator"], ["runs"]) or not room and path[:1] == ["runs"]:
            return None
        if room and not self.h.db.get_room(room):
            raise ApiError(404, "not_found", "圆桌不存在")
        try:
            with self.s.transaction():
                if path[0] == "orchestrator":
                    return self.resources(room, path[1:], method, q, b, tag)
                if path == ["runs"] and method == "GET":
                    return response(
                        self.e.page(
                            room,
                            q.get("state", "all"),
                            number(q.get("limit"), 30, 1, 100, "limit"),
                            q.get("before"),
                        )
                    )
                if len(path) < 2:
                    return None
                r = self.e.get(room, path[1])
                tail = path[2:]
                if method == "GET":
                    if not tail:
                        return response(public(r))
                    if tail == ["usage"]:
                        return response(aggregate(self.sql, r["id"]))
                    if tail == ["logs"]:
                        n = number(q.get("limit"), 100, 1, 500, "limit")
                        seq = number(q.get("beforeSeq"), 2**63 - 1, 1, 2**63 - 1, "beforeSeq")
                        rows = self.sql.execute(
                            """SELECT seq,payload FROM orchestrator_logs WHERE run_id=? AND seq<?
                            AND (? IS NULL OR kind=?) ORDER BY seq DESC LIMIT ?""",
                            (r["id"], seq, q.get("kind"), q.get("kind"), n + 1),
                        ).fetchall()
                        return response(
                            {
                                "logs": [{**json.loads(v), "seq": s} for s, v in rows[:n]],
                                "nextBeforeSeq": rows[n - 1][0] if len(rows) > n else None,
                            }
                        )
                    return None
                plan_tag = tail == ["plan"] or tail == ["confirm"] and tag == r["planEtag"]
                self.s.profiles.check_tag(tag, r["planEtag"] if plan_tag else r["etag"])
                result = None
                if method == "PATCH" and tail == ["plan"]:
                    self.e.patch(r, b["ops"], "user", b.get("note", ""))
                elif (
                    method == "POST" and len(tail) == 1 and tail[0] in ("confirm", "pause", "resume", "stop")
                ):
                    self.e.lifecycle(r, tail[0], b)
                elif method == "POST" and len(tail) == 3 and tail[0] == "tasks" and tail[2] == "action":
                    result = {"task": self.e.action(r, tail[1], b)}
                elif method == "POST" and tail == ["answers"]:
                    result = {"item": self.e.answer(r, b)}
                elif method == "POST" and tail == ["worktrees", "merge"]:
                    result = self.e.integrate(r, b)
                elif method == "POST" and tail == ["sync-memory"]:
                    require(r["state"] == "done", "运行尚未交付")
                    history = self.h.collaboration_api.history
                    memory = history.memory(room)
                    value = (
                        memory["markdown"].rstrip()
                        + "\n\n"
                        + (b.get("markdown") or r["summary"] or r["title"])
                    )
                    result = {}
                    if b.get("mode", "propose") == "append":
                        if r["memorySyncState"] != "synced":
                            history.save_memory(room, {"markdown": value}, memory["etag"])
                        r["memorySyncState"] = "synced"
                    else:
                        proposal = history.propose(
                            room, r["id"], {"markdown": value, "reason": "指挥运行交付总结"}
                        )
                        self.s.save("orchestratorMemory", room, proposal["id"], {"runId": r["id"]})
                        result["proposalId"] = proposal["id"]
                        r["memorySyncState"] = "proposed"
                    result["memorySyncState"] = r["memorySyncState"]
                else:
                    return None
                self.e.save(r)
                if r["state"] == "running":
                    self.s.db.after_commit(self.h.q.kick)
                data = public(r)
                return web.json_response(
                    data if result is None else {"run": data, **result}, headers={"ETag": r["etag"]}
                )
        except (plans.PlanError, plans.LockedError) as exc:
            raise ApiError(400, "invalid_request", str(exc)) from exc

    def habits(self, room):
        self.sql.execute(
            "INSERT OR IGNORE INTO orchestrator_habits VALUES(?,0,?,'')",
            ("room:" + room if room else "host", utc_now_iso()),
        )
        row = self.sql.execute(
            "SELECT * FROM orchestrator_habits WHERE scope_key=?", ("room:" + room if room else "host",)
        ).fetchone()
        rev = row["revision"]
        return {
            "scope": "room" if room else "host",
            "roomId": room,
            "revision": rev,
            "etag": f'"habits-{rev}"',
            "updatedAt": row["updated_at"],
            "markdown": row["markdown"],
        }

    def save_habits(self, room, text):
        rev = self.habits(room)["revision"] + 1
        self.sql.execute(
            "INSERT OR REPLACE INTO orchestrator_habits VALUES(?,?,?,?)",
            ("room:" + room if room else "host", rev, utc_now_iso(), text),
        )
        value = self.habits(room)
        self.s.event("orchestrator.habits.updated", room, {"roomId": room, "habits": value})
        return value

    def resources(self, room, p, method, q, b, tag):
        if p == ["settings"] and room:
            value = self.e.settings(room)
            if method == "PATCH":
                self.s.profiles.check_tag(tag, value["etag"])
                overrides = {
                    k: v
                    for k, v in {**value["overrides"], **checked(b, inherit=True, store=self.s)}.items()
                    if v is not None
                }
                self.s.save(
                    "orchestratorSettings",
                    room,
                    "current",
                    {"revision": value["revision"] + 1, "overrides": overrides},
                )
                value = self.e.settings(room)
                self.s.event("orchestrator.settings.updated", room, {"roomId": room, "settings": value})
            elif method != "GET":
                return None
            return response(value)
        if p == ["habits"]:
            value = self.habits(room)
            if method == "PUT":
                self.s.profiles.check_tag(tag, value["etag"])
                value = self.save_habits(room, b["markdown"])
            elif method != "GET":
                return None
            return response(value)
        if room:
            return None
        if p == ["habits", "suggestions"] and method == "GET":
            rows = self.sql.execute(
                """SELECT payload FROM orchestrator_habit_suggestions WHERE (? IS NULL OR room=?) AND state=?""",
                (q.get("roomId"), q.get("roomId"), q.get("state", "pending")),
            )
            return response({"suggestions": [json.loads(v[0]) for v in rows]})
        if len(p) == 4 and p[:2] == ["habits", "suggestions"] and p[-1] == "resolve" and method == "POST":
            value = self.resolve_suggestion(p[2], b)
            r = self.e.get(value["roomId"], value["runId"])
            for item in r["userItems"]:
                if not item["resolved"] and item["metadata"].get("suggestionId") == p[2]:
                    item.update(resolved=True, answer=value["state"], resolvedAt=utc_now_iso())
                    self.e.save(r)
            return response(value)
        return self.templates(p, method, q, b, tag)

    def resolve_suggestion(self, suggestion_id, b):
        row = self.sql.execute(
            "SELECT payload FROM orchestrator_habit_suggestions WHERE id=?", (suggestion_id,)
        ).fetchone()
        if not row:
            raise ApiError(404, "not_found", "建议不存在")
        value = json.loads(row[0])
        if value["state"] == "pending":
            scope = b.get("scope", value["scope"])
            value.update(state="accepted" if b["decision"] == "accept" else "dismissed", scope=scope)
            if value["state"] == "accepted":
                rid = value["roomId"] if scope == "room" else None
                self.save_habits(rid, (self.habits(rid)["markdown"] + "\n" + value["proposedText"]).strip())
            self.sql.execute(
                "UPDATE orchestrator_habit_suggestions SET state=?,payload=? WHERE id=?",
                (value["state"], dump(value), suggestion_id),
            )
        return value

    def templates(self, p, method, q, b, tag):
        if p == ["templates"] and method == "GET":
            rows = self.sql.execute(
                "SELECT payload FROM orchestrator_templates WHERE room IS NULL OR ? IS NULL OR room=?",
                (q.get("roomId"), q.get("roomId")),
            )
            templates = [json.loads(v[0]) for v in rows]
            for template in templates:
                template["planSkeleton"] = upgrade_stored(template["planSkeleton"])
            return response({"templates": templates})
        if p[:1] != ["templates"]:
            return None
        if len(p) == 1 and method == "POST":
            plan = b.get("planSkeleton")
            if rid := b.get("sourceRunId"):
                row = self.sql.execute("SELECT room FROM orchestrator_runs WHERE id=?", (rid,)).fetchone()
                if not row:
                    raise ApiError(404, "not_found", "来源运行不存在")
                r = self.e.get(row[0], rid)
                require(r["state"] == "done", "仅可保存已完成的运行")
                plan = r["plan"]
            if not plan:
                raise ApiError(400, "invalid_request", "缺少模板计划")
            value = {
                "id": new_id("tpl"),
                "roomId": b.get("roomId"),
                "name": b["name"],
                "description": b.get("description", ""),
                "tags": b.get("tags", []),
                "sourceRunId": rid,
                "planSkeleton": plan,
                "useCount": 0,
                "createdAt": utc_now_iso(),
                "revision": 0,
            }
        elif len(p) == 2 and method in ("PATCH", "DELETE"):
            row = self.sql.execute(
                "SELECT payload FROM orchestrator_templates WHERE id=?", (p[1],)
            ).fetchone()
            if not row:
                raise ApiError(404, "not_found", "模板不存在")
            value = json.loads(row[0])
            self.s.profiles.check_tag(tag, value["etag"])
            if method == "DELETE":
                self.sql.execute("DELETE FROM orchestrator_templates WHERE id=?", (p[1],))
                self.s.event(
                    "orchestrator.template.updated",
                    value["roomId"],
                    {"roomId": value["roomId"], "id": p[1], "deleted": True},
                )
                return web.Response(status=204)
            value["planSkeleton"] = upgrade_stored(value["planSkeleton"])
            value.update(b)
        else:
            return None
        if not plans.VALIDATOR.is_valid(value["planSkeleton"]):
            raise ApiError(400, "invalid_request", "模板安排结构无效")
        value["revision"] += 1
        value.update(etag=f'"tpl-{value["revision"]}"', updatedAt=utc_now_iso())
        self.sql.execute(
            "INSERT OR REPLACE INTO orchestrator_templates VALUES(?,?,?,?)",
            (value["id"], value["roomId"], value["revision"], dump(value)),
        )
        self.s.event(
            "orchestrator.template.updated",
            value["roomId"],
            {"roomId": value["roomId"], "id": value["id"], "template": value},
        )
        return web.json_response(
            value, status=201 if method == "POST" else 200, headers={"ETag": value["etag"]}
        )
