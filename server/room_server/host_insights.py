"""Device-facing diagnostics, room attention and measured usage."""

import asyncio
import json
import platform
import socket
import sys
from collections import Counter
from datetime import date

from .file_store import ApiError
from .models import utc_now_iso
from .tool_activity import clean
from .version import HOST_VERSION

ATTENTION_EVENTS = {
    "approval.requested",
    "approval.resolved",
    "question.requested",
    "question.answered",
    "plan.submitted",
    "plan.resolved",
    "review.updated",
    "ownership.conflict",
    "gate.result",
    "memory.proposed",
    "memory.resolved",
    "host.health.updated",
    "suggestion.updated",
    "automation.fired",
    "task.updated",
    "attention.resolved",
}


def rate_limits(raw):
    def window(value):
        if not isinstance(value, dict):
            return None
        return {
            k: value[k]
            for k in ("usedPercent", "windowDurationMins", "resetsAt")
            if isinstance(value.get(k), (float, int))
        }

    def normalize(value):
        return {k: window(value.get(k)) for k in ("primary", "secondary")} if isinstance(value, dict) else {}

    limits = raw.get("rateLimits") or raw
    return {
        "checkedAt": utc_now_iso(),
        "rateLimits": normalize(limits),
        "rateLimitsByLimitId": {
            str(k)[:80]: normalize(v) for k, v in list((raw.get("rateLimitsByLimitId") or {}).items())[:32]
        },
    }


class Insights:
    def __init__(self, h):
        self.h = h
        self.s = h.s

    async def diagnostics(self):
        runtimes = []
        errors = []
        for r in await self.h.f.runtimes():
            tail = []
            for (room, member), (peer, _, token) in list(self.h.f.peers.items()):
                if self.s.profiles.profile(member)["vendor"] == r["id"]:
                    for line in list(
                        getattr(peer, "stderr_lines", [])
                        or getattr(getattr(peer, "client", None), "stderr_lines", [])
                    )[-5:]:
                        text = clean(str(line))[-600:]
                        tail.append(text.replace(token, "[redacted]") if token else text)
            runtimes.append(
                {
                    "vendor": r["id"],
                    "binary": r.get("path") or r["id"],
                    "version": r.get("version"),
                    "status": "ok" if r.get("available") else "unavailable",
                    "recentStderr": tail[-12:],
                }
            )
        for room, payload in self.s.sql.execute(
            "SELECT room,payload FROM host_objects WHERE kind='runtimeFailure' ORDER BY rowid DESC LIMIT 40"
        ):
            v = json.loads(payload)
            errors.append(
                {
                    "at": v["at"],
                    "source": "scheduler",
                    "roomId": room,
                    "code": "runtime_failure",
                    "message": v["reason"],
                }
            )
        size = self.s.sql.execute(
            "SELECT coalesce(sum(size),0) FROM (SELECT max(size) AS size FROM file_attachments GROUP BY sha)"
        ).fetchone()[0]
        db = (
            self.s.sql.execute("PRAGMA page_count").fetchone()[0]
            * self.s.sql.execute("PRAGMA page_size").fetchone()[0]
        )
        return {
            "generatedAt": utc_now_iso(),
            "host": {
                "name": socket.gethostname(),
                "version": HOST_VERSION,
                "python": platform.python_version(),
                "platform": sys.platform,
            },
            "runtimes": runtimes,
            "recentErrors": errors,
            "storage": {"attachmentsBytes": size, "dbBytes": db},
            "loopLagMs": self.h.search.loop_lag_ms,
            "searchError": self.h.effects.status()["indexingError"],
            "hookFailures": self.h.hooks.failures,
            "runtimeFailures": [{"roomId": e["roomId"], "reason": e["message"], "at": e["at"]} for e in errors],
            "work": dict(self.s.sql.execute("SELECT state,count(*) FROM host_work GROUP BY state")),
        }

    def attention(self, room=None):
        if room and not self.s.db.get_room(room):
            raise ApiError(404, "room_not_found", "圆桌不存在")
        items = []
        for rec in [self.s.db.get_room(room)] if room else self.s.db.list_rooms():
            rid = rec.id

            def add(kind, key, title, priority=2, *, rid=rid, **fields):
                ident = kind + "_" + str(key)
                if not self.s.obj("attentionSeen", rid, ident):
                    items.append(
                        dict(
                            id=ident,
                            kind=kind,
                            roomId=rid,
                            priority=priority,
                            title=str(title)[:300],
                            **fields,
                        )
                    )

            native = self.h.effects.native_job(rid)
            if native and native["state"] == "blocked":
                add("blocker", "native_" + str(native["generation"]), native["last_error"], 1)
            for payload, run_id in self.s.sql.execute(
                "SELECT payload,run_id FROM orchestrator_user_items WHERE room=? AND resolved=0", (rid,)
            ):
                item = json.loads(payload)
                add(
                    item["kind"],
                    item["id"],
                    item["title"],
                    1 if item["blocking"] else 2,
                    runId=run_id,
                    userItemId=item["id"],
                    blocking=item["blocking"],
                    createdAt=item["createdAt"],
                )
            for mid in rec.member_ids:
                entry = self.h.f.peers.get((rid, mid))
                if not entry or not getattr(entry[0], "waiting", False):
                    continue
                work = self.s.sql.execute(
                    "SELECT reply FROM host_work WHERE room=? AND member=? AND state='working' ORDER BY id DESC LIMIT 1",
                    (rid, mid),
                ).fetchone()
                if work:
                    add(
                        "manual_reply",
                        work["reply"],
                        f"等你转交：{self.s.profiles.profile(mid)['name']}",
                        1,
                        memberId=mid,
                        messageId=work["reply"],
                        createdAt=getattr(entry[0], "since", None),
                    )
            for (payload,) in self.s.sql.execute(
                "SELECT payload FROM approvals WHERE room=? AND resolved IS NULL", (rid,)
            ):
                a = json.loads(payload)
                add(
                    "approval",
                    a["id"],
                    a.get("title") or a.get("action", "待审批"),
                    1,
                    approvalId=a["id"],
                    memberId=a.get("memberId"),
                    messageId=a.get("turnKey"),
                    createdAt=a.get("createdAt"),
                )
            for k, kind, state in (
                ("question", "question", "pending"),
                ("plan", "decision", "pending"),
                ("memoryProposal", "decision", "pending"),
                ("suggestion", "suggestion", "observed"),
                ("ownershipConflict", "blocker", None),
            ):
                for a in self.s.objects(k, rid):
                    if state and a.get("state") != state:
                        continue
                    key = a.get("id") or a["turnKey"] + "/" + a["itemId"]
                    title = (
                        (a.get("questions") or [{}])[0].get("question")
                        or a.get("reason")
                        or a.get("title")
                        or ("审核执行计划" if k == "plan" else "工作项文件归属冲突")
                    )
                    add(
                        kind,
                        key,
                        title,
                        1 if k in ("question", "plan") else 2,
                        memberId=a.get("memberId"),
                        messageId=a.get("turnKey"),
                        questionId=key if k == "question" else None,
                        source=k,
                        sourceId=key,
                        **({"paths": a.get("paths", [])} if k == "ownershipConflict" else {}),
                        createdAt=a.get("createdAt") or a.get("at"),
                    )
            for key, member, stamp, state in self.s.sql.execute(
                "SELECT id,member,ended,state FROM process_runs WHERE room=? AND state IN ('failed','uncertain')",
                (rid,),
            ):
                add(
                    "failed_turn",
                    key,
                    "回合失败" if state == "failed" else "回合待核对",
                    1,
                    memberId=member,
                    messageId=key,
                    createdAt=stamp,
                )
            for (raw,) in self.s.sql.execute(
                "SELECT payload FROM reviews WHERE room=? AND state='done'", (rid,)
            ):
                a = json.loads(raw)
                add(
                    "review",
                    a["id"],
                    "审阅完成 " + a["target"],
                    reviewId=a["id"],
                    memberId=a["reviewerId"],
                    messageId=a["turnKey"],
                    createdAt=a["finishedAt"],
                )
            for key, err in self.s.sql.execute(
                "SELECT key,last_error FROM effects WHERE kind='scribe' AND room=? AND state='failed'", (rid,)
            ):
                add("blocker", "scribe_" + key, err or "书记员失败", 1, memberId="scribe", milestoneId=key)
            for a in self.s.objects("gateResult", rid):
                if a["exitCode"]:
                    add(
                        "blocker",
                        "gate_" + a["itemId"],
                        a["output"],
                        1,
                        itemId=a["itemId"],
                        createdAt=a["at"],
                    )
            for key, raw in self.s.sql.execute(
                """SELECT id,payload FROM host_messages WHERE room=? AND json_extract(payload,'$.purpose') IN ('decision_needed','blocker','handoff_to_user')""",
                (rid,),
            ):
                a = json.loads(raw)
                if a.get("state") in ("failed", "uncertain"):
                    continue
                add(
                    "blocker" if a["purpose"] == "blocker" else "decision",
                    key,
                    a["excerpt"],
                    memberId=a["authorId"],
                    messageId=key,
                    createdAt=a["updatedAt"],
                )
        items.sort(key=lambda v: (v["priority"], v.get("createdAt") or "", v["id"]))
        counts = Counter(v["kind"] for v in items)
        return {
            "items": items,
            "counts": {
                "total": len(items),
                "orchestrator": sum("runId" in v for v in items),
                "approvals": counts["approval"],
                "questions": counts["question"],
                "blockers": counts["blocker"],
                "decisions": counts["decision"],
                "manualReplies": counts["manual_reply"],
            },
        }

    async def usage(self, query, *, tokens_only=False):
        room = query.get("roomId")
        where = []
        params = []
        if room:
            where.append("room=?")
            params.append(room)
        for field, op in (("from", ">="), ("to", "<=")):
            if field in query:
                try:
                    d = date.fromisoformat(query[field])
                except ValueError:
                    raise ApiError(400, "invalid_filter", "日期应为 YYYY-MM-DD")
                where.append("substr(started,1,10)" + op + "?")
                params.append(d.isoformat())
        if query.get("from", "") > query.get("to", "9999"):
            raise ApiError(400, "invalid_filter", "日期范围无效")
        if query.get("runId"):
            where.append(
                "EXISTS (SELECT 1 FROM orchestrator_turn_links l WHERE l.room=u.room AND l.turn_key=u.id AND l.run_id=?)"
            )
            params.append(query["runId"])
        condition = " WHERE " + " AND ".join(where) if where else ""
        groups = {}
        rows = self.s.sql.execute(
            """SELECT room,id,member,model,started,ended,NULL AS retired_usage FROM process_runs u"""
            + condition
            + """ UNION ALL SELECT room,id,member,model,started,ended,retired_usage FROM (
            SELECT room,id,json_extract(summary,'$.memberId') AS member,json_extract(summary,'$.model') AS model,
            json_extract(summary,'$.startedAt') AS started,json_extract(summary,'$.finishedAt') AS ended,json_extract(summary,'$.usage') AS retired_usage FROM retired_runs) u"""
            + condition,
            (*params, *params),
        )
        for r in rows:
            ident = (r["room"], r["member"], r["model"], r["started"][:10])
            g = groups.setdefault(
                ident,
                dict(
                    zip(("roomId", "memberId", "model", "day"), ident),
                    turns=0,
                    measuredTurns=0,
                    durationMs=0,
                    inputTokens=0,
                    outputTokens=0,
                    totalTokens=0,
                    cachedInputTokens=0,
                    reasoningOutputTokens=0,
                ),
            )
            g["turns"] += 1
            from .process_trace import duration

            g["durationMs"] += duration(r["started"], r["ended"]) or 0
            last = self.s.sql.execute(
                "SELECT attributes FROM process_steps WHERE room=? AND run=? AND category='usage' AND kind='tokens' ORDER BY updated DESC,seq DESC LIMIT 1",
                (r["room"], r["id"]),
            ).fetchone()
            a = json.loads(r["retired_usage"] or "{}") if not last else json.loads(last[0])
            if any(type(a.get(k)) is int for k in ("totalTokens", "inputTokens", "outputTokens")):
                g["measuredTurns"] += 1
                for k in (
                    "inputTokens",
                    "outputTokens",
                    "totalTokens",
                    "cachedInputTokens",
                    "reasoningOutputTokens",
                ):
                    g[k] += int(
                        a.get(k)
                        or (
                            (a.get("inputTokens") or 0) + (a.get("outputTokens") or 0)
                            if k == "totalTokens"
                            else 0
                        )
                    )
        if tokens_only:
            return {
                "measuredTurns": sum(g["measuredTurns"] for g in groups.values()),
                "totalTokens": sum(g["totalTokens"] for g in groups.values()),
            }
        error = None
        peer = next(
            (
                p
                for (r, m), (p, _, _) in self.h.f.peers.items()
                if self.s.profiles.profile(m)["vendor"] == "openai"
                and hasattr(p, "request")
                and p.proc.returncode is None
            ),
            None,
        )
        if peer:
            try:
                self.h.f.record_limits(
                    "openai", await asyncio.wait_for(peer.request("account/rateLimits/read", {}), 3)
                )
            except (RuntimeError, OSError, TimeoutError):
                error = "rate_limits_unavailable"
        limits = self.s.obj("rateLimits", "", "openai")
        from .orchestrator.usage import aggregate

        owners = self.s.sql.execute(
            "SELECT id FROM orchestrator_runs WHERE (? IS NULL OR room=?) AND (? IS NULL OR id=?)",
            (room, room, query.get("runId"), query.get("runId")),
        )
        return {
            "byRun": [{"runId": rid, **aggregate(self.s.sql, rid, query)} for (rid,) in owners],
            "groups": list(groups.values()),
            "rateLimits": limits,
            "limitsStatus": error
            or ("live" if peer and limits else "cached" if limits else "no_active_account"),
        }
