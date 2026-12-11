"""Transactional run projections. All mutations are owned by Ledger.transaction()."""

import base64
import json
from datetime import datetime

from ..file_store import ApiError
from ..models import utc_now_iso
from ..storage import new_id

FINISHED = ("done", "stopped", "failed")
DETAILS = {
    "plan",
    "planEtag",
    "approvedCheckGrants",
    "checkCandidates",
    "integration",
    "tasks",
    "channels",
    "discussions",
    "checks",
    "iterations",
    "userItems",
    "notes",
    "budget",
    "usage",
    "summary",
    "memorySyncState",
}


def dump(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def summary(run):
    from .checks import estimate

    return {
        "estimate": run["estimate"] if "estimate" in run else estimate(run.get("plan")),
        **{k: v for k, v in run.items() if k not in DETAILS and not k.startswith("_")},
    }


def public(run):
    return {
        **{k: v for k, v in run.items() if not k.startswith("_")},
        "tasks": [{k: v for k, v in t.items() if not k.startswith("_")} for t in run["tasks"]],
    }


def blank_usage():
    return {
        "turns": 0,
        "measuredTurns": 0,
        "conductorTurns": 0,
        "totalTokens": 0,
        "inputTokens": 0,
        "outputTokens": 0,
        "cachedInputTokens": 0,
        "reasoningOutputTokens": 0,
        "durationMs": 0,
        "estimatedUsd": None,
        "byMember": [],
        "byTask": [],
        "byIteration": [],
    }


class Store:
    def __init__(self, host):
        self.h, self.s, self.sql = host, host.s, host.s.sql
        self.s.has_orchestrator = True

    def new(self, room, mid, title, options):
        now = utc_now_iso()
        r = {
            "id": new_id("run"),
            "roomId": room,
            "title": title[:180],
            "state": "compiling",
            "observeOnly": options.get("observeOnly", False),
            "iteration": 1,
            "maxIterations": 1,
            "planVersion": 0,
            "revision": 0,
            "rootMessageId": mid,
            "planCardMessageId": None,
            "createdAt": now,
            "updatedAt": now,
            "finishedAt": None,
            "plan": None,
            "planEtag": '"plan-0"',
            "approvedCheckGrants": [],
            "checkCandidates": [],
            "estimate": None,
            "integration": {"branch": None, "commit": None, "state": "none", "conflicts": []},
            "tasks": [],
            "channels": [],
            "checks": [],
            "discussions": [],
            "iterations": [],
            "notes": [],
            "userItems": [],
            "budget": {
                "turnsUsed": 0,
                "maxTurns": 0,
                "conductorTurns": 0,
                "elapsedMinutes": 0,
                "maxMinutes": 0,
                "maxParallel": 1,
                "warningIssued": False,
            },
            "usage": blank_usage(),
            "summary": None,
            "memorySyncState": "none",
            "_options": options,
        }
        self.save(r)
        return r

    def get(self, room, rid):
        row = self.sql.execute(
            "SELECT payload FROM orchestrator_runs WHERE id=? AND room=?", (rid, room)
        ).fetchone()
        if not row:
            raise ApiError(404, "not_found", "运行不存在")
        return json.loads(row[0])

    def save(self, r):
        room, rid = r["roomId"], r["id"]
        old = self.get(room, rid) if r["revision"] else {}
        if old and old["revision"] != r["revision"]:
            raise ApiError(409, "invalid_run_state", "运行已变化")
        from .usage import aggregate

        r["usage"] = aggregate(self.sql, rid)
        now = utc_now_iso()
        if r["state"] in FINISHED and not r["finishedAt"]:
            r["finishedAt"] = now
        elapsed = (
            datetime.fromisoformat(r["finishedAt"] or now) - datetime.fromisoformat(r["createdAt"])
        ).total_seconds()
        r["budget"]["elapsedMinutes"] = int(elapsed // 60)
        current = {(t["iteration"], t["taskId"]): t for t in r["tasks"]}.values()
        r.update(
            revision=r["revision"] + 1,
            updatedAt=now,
            totalTaskCount=len(current),
            activeTaskCount=sum(t["state"] == "working" for t in current),
            doneTaskCount=sum(t["state"] == "done" for t in current),
            pendingUserItemCount=sum(not x["resolved"] for x in r["userItems"]),
            totalTokens=r["usage"]["totalTokens"],
            estimatedUsd=r["usage"]["estimatedUsd"],
        )
        r.update({k: r["budget"][k] for k in ("turnsUsed", "maxTurns", "elapsedMinutes", "maxMinutes")})
        r["etag"] = f'"run-{r["revision"]}"'
        activity_changed = (old.get("state") in ("compiling", "running")) != (r["state"] in ("compiling", "running"))
        was_active = self.s.room_active(room) if activity_changed else False
        self.sql.execute(
            """INSERT INTO orchestrator_runs VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET state=excluded.state,revision=excluded.revision,
            plan_version=excluded.plan_version,updated_at=excluded.updated_at,payload=excluded.payload""",
            (rid, room, r["state"], r["revision"], r["planVersion"], now, dump(r)),
        )
        if activity_changed:
            self.s.room_activity_changed(room, was_active)
        meta = {"roomId": room, "runId": rid, "revision": r["revision"]}
        if not old:
            self.s.event("run.created", room, {"roomId": room, "run": summary(r)})
            return
        patch = {
            k: v
            for k, v in public(r).items()
            if old.get(k) != v and k not in ("plan", "tasks", "channels", "checks", "userItems")
        }
        self.s.event("run.updated", room, {**meta, "patch": patch})
        if r["planVersion"] != old["planVersion"]:
            actor, note = r["_planEdit"]
            self.sql.execute(
                "INSERT INTO orchestrator_plan_versions VALUES(?,?,?,?,?,?)",
                (rid, r["planVersion"], actor, note, now, dump(r["plan"])),
            )
            self.s.event(
                "run.plan.updated",
                room,
                {
                    **meta,
                    "planVersion": r["planVersion"],
                    "planEtag": r["planEtag"],
                    "plan": r["plan"],
                    "actor": actor,
                    "note": note,
                },
            )
        attention = r["state"] != old["state"] and r["state"] in ("draft", "waiting_user", "paused")
        for field, event, key in (
            ("tasks", "run.task.updated", "task"),
            ("channels", "run.channel.updated", "channel"),
            ("checks", "run.check.recorded", "check"),
            ("userItems", "run.user_item.updated", "item"),
        ):
            for obj in r[field]:
                if obj in old[field]:
                    continue
                if field == "tasks":
                    self.sql.execute(
                        "INSERT OR REPLACE INTO orchestrator_task_runs VALUES(?,?,?,?,?,?,?,?,?,?)",
                        (
                            rid,
                            obj["taskId"],
                            obj["iteration"],
                            obj["attempt"],
                            room,
                            obj["ownerId"],
                            obj["state"],
                            obj["turnKey"],
                            obj["boardItemId"],
                            dump(obj),
                        ),
                    )
                    attention |= obj["state"] in ("blocked", "uncertain", "failed")
                elif field == "userItems":
                    self.sql.execute(
                        "INSERT OR REPLACE INTO orchestrator_user_items VALUES(?,?,?,?,?,?)",
                        (obj["id"], rid, room, obj["blocking"], obj["resolved"], dump(obj)),
                    )
                    attention = True
                elif field == "channels":
                    scope = r["iteration"] if obj["scope"] == "perIteration" else 0
                    self.sql.execute(
                        "INSERT OR REPLACE INTO orchestrator_channel_use VALUES(?,?,?,?,?)",
                        (rid, obj["id"], scope, obj["usedMessages"], dump(obj)),
                    )
                self.s.event(
                    event, room, {**meta, key: {k: v for k, v in obj.items() if not k.startswith("_")}}
                )
        if attention:
            self.s.event("attention.updated", room, {"roomId": room, "source": "run.updated"})

    def log(self, r, kind, title, actor="host", **fields):
        entry = dict(
            id=new_id("rlog"),
            runId=r["id"],
            at=utc_now_iso(),
            iteration=r["iteration"],
            kind=kind,
            actor=actor,
            title=title,
            detail=fields.pop("detail", ""),
            **fields,
        )
        cur = self.sql.execute(
            "INSERT INTO orchestrator_logs(run_id,kind,payload) VALUES(?,?,?)", (r["id"], kind, dump(entry))
        )
        entry["seq"] = cur.lastrowid
        self.s.event("run.log", r["roomId"], {"roomId": r["roomId"], "runId": r["id"], "entry": entry})

    def page(self, room, state="all", limit=30, before=None):
        where = ["room=?"]
        args = [room]
        if state not in ("all", "active", "finished"):
            raise ApiError(400, "invalid_request", "运行筛选无效")
        if state != "all":
            where.append("state " + ("NOT " if state == "active" else "") + "IN ('done','stopped','failed')")
        if before:
            try:
                cursor = json.loads(base64.urlsafe_b64decode(before))
                if (
                    not isinstance(cursor, list)
                    or len(cursor) != 2
                    or not all(isinstance(x, str) for x in cursor)
                ):
                    raise ValueError()
            except (ValueError, TypeError):
                raise ApiError(400, "invalid_request", "无效的运行游标") from None
            where.append("(updated_at,id)<(?,?)")
            args.extend(cursor)
        rows = self.sql.execute(
            "SELECT payload FROM orchestrator_runs WHERE "
            + " AND ".join(where)
            + " ORDER BY updated_at DESC,id DESC LIMIT ?",
            (*args, limit + 1),
        ).fetchall()
        values = [summary(json.loads(x[0])) for x in rows[:limit]]
        cursor = None
        if len(rows) > limit:
            cursor = base64.urlsafe_b64encode(
                dump([values[-1]["updatedAt"], values[-1]["id"]]).encode()
            ).decode()
        return {"runs": values, "nextBefore": cursor}
