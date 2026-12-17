"""Room-scoped work, plans, reviews and in-flight instructions."""

import json

from .collaboration_fields import relative, strings, words
from .file_store import ApiError
from .ledger import digest
from .manual_replies import ManualReplies
from .models import utc_now_iso
from .review_service import ReviewService
from .write_receipts import checkpoint


class Collaboration(ReviewService, ManualReplies):
    def __init__(self, h):
        self.h = h
        self.s = h.s
        self.q = h.q

    def active(self, room, member):
        row = self.q.active.get((room, member))
        if not row:
            raise ApiError(409, "turn_not_active", "席位没有运行中的回合")
        return row

    def tool(self, name, room, member, args):
        row = self.active(room, member)
        with self.s.transaction():
            if name == "plan_submit":
                result = self.submit_plan(row, args)
            elif name == "review_comment":
                review = self.s.obj("reviewContext", room, row["reply"])
                if not review:
                    raise ApiError(403, "outside_review", "此回合未被委派审阅")
                result = self.comment(room, review["id"], review.get("artifactId"), member, args)
            else:
                task = self.s.task(room, row["task"]) if row["task"] else {}
                if not task or member not in task["participantIds"] or task["status"] != "running":
                    raise ApiError(403, "outside_mandate", "当前回合无此授权")
                if name == "handoff":
                    if task.get("protocol") == "debate":
                        raise ApiError(
                            400, "debate_protocol", "讨论由宿主按阶段安排发言，请用 debate_challenge 指名质询"
                        )
                    to = self.s.profiles.names(room).one(args.get("to"))
                    if (
                        task["mode"] not in ("discuss", "relay")
                        or to == member
                        or to not in task["participantIds"]
                    ):
                        raise ApiError(400, "invalid_recipient", "交接对象必须是本任务的其他参与者")
                    reason = words(args.get("reason"), "reason")
                    task["nextMember"] = to
                    self.s.save_task(room, task)
                    self.s.post(
                        room,
                        member,
                        reason,
                        [to],
                        reply_to=row["reply"],
                        meta={"type": "handoff.request", "taskId": task["id"]},
                    )
                    result = {"to": to, "reason": reason}
                else:
                    assignment = self.s.obj("assignment", room, row["reply"])
                    if task["mode"] != "board" or not assignment:
                        raise ApiError(403, "outside_mandate", "此回合不是看板任务")
                    own = self.h.work_items.get(room, assignment["itemId"])
                    if name == "task_create":
                        result = self.h.work_items.create(room, args, own["mandate"], False)
                    else:
                        iid = args.get("id")
                        item = self.h.work_items.get(room, iid)
                        if (item.get("mandate") or {}).get("taskId") != task["id"]:
                            raise ApiError(403, "outside_mandate", "工作项属于另一项任务")
                        if name == "task_claim":
                            result = self.h.work_items.claim(room, iid, member, args.get("expectedVersion"))
                        else:
                            if self.s.obj("planRequest", room, row["reply"]):
                                raise ApiError(409, "plan_pending", "此回合只能提交计划")
                            result = self.h.work_items.update(
                                room,
                                iid,
                                member,
                                args["status"],
                                args.get("summary", ""),
                                args.get("expectedVersion"),
                            )
            checkpoint(self.s.db, name, result)
        return result

    def scope(self, room, member):
        ws = self.h.f.workspace(room, member)
        return {
            "cwd": ws["configuredCwd"],
            "projectId": ws["projectId"],
            "settingsRevision": self.h.f.settings.view(room, member)["revision"],
            "policyRevision": self.q.rules.get(room, member)["revision"],
        }

    def prepare_turn(self, row):
        room, member, key = row["room"], row["member"], row["reply"]
        review = self.s.obj("reviewContext", room, key)
        config = self.h.f.settings.view(room, member)
        # The host override is temporary. Keep seat preferences for when Ultra ends.
        gate = config["effective"].get("planGate", config["requested"]["planGate"])
        needs = gate == "always" or (gate == "onWrite" and config["requested"]["accessMode"] != "read-only")
        approved = self.s.obj("approvedPlan", room, key)
        if approved and approved["scope"] != self.scope(room, member):
            needs = True
            approved = None
        readonly = bool(review or (needs and not approved))
        if readonly and not review:
            self.s.save("planRequest", room, key, {"scope": self.scope(room, member)})
        self.h.f.turn_policy[room, member] = "read-only" if readonly else "execute"

    def submit_plan(self, row, args):
        room, key = row["room"], row["reply"]
        request = self.s.obj("planRequest", room, key)
        if not request:
            raise ApiError(409, "plan_not_requested", "只有计划回合可以提交计划")
        pid = "plan_" + key
        existing = self.s.obj("plan", room, pid)
        if existing and existing["state"] != "pending":
            raise ApiError(409, "plan_closed", "计划已处理")
        plan = {
            "id": pid,
            "roomId": room,
            "turnKey": key,
            "memberId": row["member"],
            "sourceId": row["source"],
            "taskId": row["task"],
            "scope": request["scope"],
            "steps": strings(args.get("steps"), "steps", required=True),
            "files": [relative(v) for v in strings(args.get("files", []), "files")],
            "risks": strings(args.get("risks", []), "risks"),
            "state": "pending",
            "createdAt": utc_now_iso(),
            "revision": (existing or {}).get("revision", 0) + 1,
        }
        self.s.save("plan", room, pid, plan, "plan.submitted")
        self.q.trace.step(room, key, "plan", "submitted", pid, "提交计划", "done", attributes={"planId": pid})
        return plan

    def resolve_plan(self, pid, args, scoped=None):
        decision = args.get("decision")
        if decision not in ("approve", "revise", "reject"):
            raise ApiError(400, "invalid_decision", "计划处理方式无效")
        with self.s.transaction():
            rec = self.s.sql.execute(
                "SELECT room,payload FROM host_objects WHERE kind='plan' AND id=?", (pid,)
            ).fetchone()
            if not rec or scoped and scoped != rec[0]:
                raise ApiError(404, "plan_not_found", "没有找到该计划")
            room, plan = rec[0], json.loads(rec[1])
            member = plan["memberId"]
            if plan["state"] != "pending":
                if plan["state"] == decision:
                    return plan
                raise ApiError(409, "plan_closed", "计划已处理")
            if args.get("expectedVersion", plan["revision"]) != plan["revision"]:
                raise ApiError(409, "plan_changed", "计划版本已更新")
            if decision == "approve" and self.scope(room, member) != plan["scope"]:
                raise ApiError(409, "plan_scope_changed", "项目目录或席位策略已经改变，请修订计划")
            comments = args.get("comments", [])
            if not isinstance(comments, (str, list)) or len(json.dumps(comments, ensure_ascii=False)) > 8000:
                raise ApiError(400, "invalid_comments", "计划反馈过长")
            plan.update(state=decision, comments=comments, resolvedAt=utc_now_iso())
            if decision != "reject":
                msg = self.s.post(
                    room,
                    "system",
                    ("按已批准计划执行" if decision == "approve" else "修订计划并重新提交")
                    + " "
                    + json.dumps(comments, ensure_ascii=False),
                    [member],
                    round_source=plan["sourceId"],
                    kind="event",
                    meta={"planId": pid},
                )
                key = self.s.enqueue(room, msg["id"], member, plan["taskId"])
                plan["followupTurnKey"] = key
                if assignment := self.s.obj("assignment", room, plan["turnKey"]):
                    self.s.save("assignment", room, key, assignment)
                if decision == "approve":
                    self.s.save("approvedPlan", room, key, dict(plan))
            elif plan["taskId"]:
                task = self.s.task(room, plan["taskId"])
                task.update(status="awaitingUser", holderId="user")
                self.s.save_task(room, task)
            self.s.save("plan", room, pid, plan, "plan.resolved")
        self.q.kick()
        return plan

    def finish_turn(self, row, answer, state="done"):
        room, key = row["room"], row["reply"]
        if review := self.s.obj("reviewContext", room, key):
            data = self.review(room, review["id"])
            data.pop("comments")
            data.update(state=state, result=answer[:6000], finishedAt=utc_now_iso())
            self.s.sql.execute(
                "UPDATE reviews SET state=?,payload=? WHERE room=? AND id=?",
                (state, json.dumps(data, ensure_ascii=False), room, data["id"]),
            )
            self.s.event("review.updated", room, data)
        if self.s.obj("planRequest", room, key) and not self.s.obj("plan", room, "plan_" + key):
            self.s.change(room, key, purpose="decision_needed")
        if self.s.obj("scheduledRound", room, self.s.message(room, row["source"])["roundId"]):
            self.s.change(room, key, purpose="handoff_to_user")

    async def steer(self, room, member, body):
        text = words(body.get("text"), "text")
        key = words(body.get("turnKey"), "turnKey", 180)
        receipt = body.get("clientMessageId") or digest(json.dumps([member, key, text]))
        async with self.h.steer_locks[room, member]:
            prior = self.s.obj("steer", room, receipt)
            if prior:
                if (key, member, text) != (prior["turnKey"], prior["memberId"], prior["text"]):
                    raise ApiError(409, "steer_conflict", "请求编号已用于其他插话")
                return prior
            row = self.active(room, member)
            if row["reply"] != key:
                raise ApiError(409, "turn_not_active", "回合已切换")
            entry = self.h.f.peers.get((room, member))
            peer = entry[0] if entry else None
            native = self.s.sql.execute(
                "SELECT native_turn FROM host_work WHERE room=? AND reply=? AND state='working'", (room, key)
            ).fetchone()
            data = {"roomId": room, "memberId": member, "turnKey": key, "text": text, "delivered": False}
            if self.s.profiles.profile(member)["vendor"] == "openai":
                if not peer or not native or not native[0] or not hasattr(peer, "request"):
                    raise ApiError(409, "turn_not_active", "原生回合还未就绪")
                data["mode"] = "uncertain"
                with self.s.transaction():
                    self.s.save("steer", room, receipt, data)
                await peer.request(
                    "turn/steer",
                    {
                        "threadId": peer.sid,
                        "expectedTurnId": native[0],
                        "input": [{"type": "text", "text": text}],
                    },
                )
                data.update(delivered=True, mode="live")
            else:
                data["mode"] = "queued_next_turn"
            with self.s.transaction():
                msg = self.s.post(
                    room,
                    "user",
                    text,
                    [member],
                    reply_to=key,
                    round_source=row["source"],
                    mode="direct",
                    meta={"type": "userSteer", "turnKey": key},
                )
                data["messageId"] = msg["id"]
                if not data["delivered"]:
                    data["nextTurnKey"] = self.s.enqueue(room, msg["id"], member)
                self.s.save("steer", room, receipt, data)
                self.s.event("room.updated", room, self.s.room(room))
                self.q.trace.step(
                    room,
                    key,
                    "progress",
                    "userSteer",
                    receipt,
                    "用户插话",
                    "done",
                    text=text,
                    attributes={"delivered": data["delivered"], "messageId": msg["id"]},
                )
            self.q.kick()
            return data
