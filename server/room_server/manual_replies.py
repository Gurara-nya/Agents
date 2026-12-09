"""人工席位：解析、预览并提交用户粘贴回来的外部回复。

回复正文发布为席位的发言；回复里的结构化块按本轮的身份生效：
- 交付块（handoff）：发布后按 send_message 的同一路径交给下一位；
- 任务报告块（report）：指挥者派的任务，代席位调用 task_report；
- 立场 / 质询 / 答辩 / 裁决块：讨论回合，代席位调用对应的 debate_* 方法。
dryRun 只解析和校验，什么都不记录。
"""

from .collaboration_fields import strings, words
from .debate import CHALLENGES_PER_TURN, UNRESOLVED
from .file_store import ApiError
from .fleet import Conflict
from .manual_seat import first_paragraph, mentions, parse, resolve
from .member_calls import intent_of

REPORT_STATUSES = ("done", "blocked", "failed", "progress")
_REJECTED = (ApiError, Conflict, ValueError, KeyError, StopIteration)


def _reason(exc):
    return getattr(exc, "message", None) or str(exc) or type(exc).__name__


class ManualReplies:
    async def manual_reply(self, room, member, body):
        if self.s.profiles.profile(member)["vendor"] != "manual":
            raise ApiError(409, "not_manual_seat", "只有人工席位可以提交外部回复")
        text = words(body.get("body"), "body", 200000)
        key = words(body.get("turnKey"), "turnKey", 180)
        row = self.active(room, member)
        if row["reply"] != key:
            raise ApiError(409, "turn_not_active", "回合已切换")
        roster = []
        for mid in self.h.db.get_room(room).member_ids:
            profile = self.s.profiles.profile(mid)
            roster.append({"id": mid, "name": profile["name"], "aliases": profile.get("aliases") or []})
        parsed = parse(text, roster)
        reply = parsed["body"]
        if not reply:
            raise ApiError(400, "invalid_request", "回复正文不能为空", field="body")
        orch = getattr(self.q, "orchestrator", None)
        linked = orch.linked(room, key) if orch else None
        problems = []
        handoff = self._manual_handoff(room, member, row, roster, parsed, body, problems)
        task, report = self._manual_task(linked, parsed, body, reply, problems)
        debate = self._manual_debate(room, member, row, parsed, problems)
        result = {
            "turnKey": key,
            "body": reply,
            "handoff": handoff,
            "suggested": [m for m in mentions(reply, roster) if m not in (*handoff["to"], "user", member)],
            "task": task,
            "report": report,
            "debate": debate,
            "problems": problems,
            "applied": [],
            "accepted": False,
        }
        if body.get("dryRun") is True:
            return result
        entry = self.h.f.peers.get((room, member))
        peer = entry[0] if entry else None
        if not peer or not getattr(peer, "waiting", False):
            raise ApiError(409, "turn_not_ready", "这一轮还没开始等待回复，或已经收到回复")
        # 结构化内容要在回合结束前记录（讨论台账和任务报告都只接受进行中的回合）。
        applied, failed = self._manual_apply(room, member, key, report, debate)
        delivery = {"to": handoff["to"], "note": handoff["note"], "intent": handoff["intent"]}
        if not peer.submit(reply, delivery if handoff["deliver"] else None):
            raise ApiError(409, "turn_not_ready", "这一轮已经收到回复")
        result.update(applied=applied, problems=problems + failed, accepted=True)
        return result

    # ------------------------------------------------------------------ handoff

    def _manual_handoff(self, room, member, row, roster, parsed, body, problems):
        override = body.get("handoff")
        request = parsed["handoff"]
        if override is not None:
            if not isinstance(override, dict):
                raise ApiError(400, "invalid_request", "交付参数无效", field="handoff")
            names = strings(override["to"], "handoff.to") if "to" in override else (request or {}).get("names", [])
            # 只改了收件人或方式、没写说明时，沿用回复里交付块写的说明。
            note = (
                override["note"].strip()
                if isinstance(override.get("note"), str)
                else (request["note"] if request else "")
            )
            source = "override"
            intent = override.get("intent")
            if intent is not None and intent_of(intent) is None:
                raise ApiError(400, "invalid_request", "intent 须为 talk、challenge 或 ask", field="handoff.intent")
            # 只改了收件人、没选方式时，沿用回复里交付块写的方式。
            intent = intent_of(intent) if intent is not None else (request or {}).get("intent")
        else:
            names = request["names"] if request else []
            note = request["note"] if request else ""
            source = request["source"] if request else None
            intent = request.get("intent") if request else None
            if request and request.get("intentRaw"):
                problems.append(f"看不懂交付块的 intent（{request['intentRaw']}），按“交流”处理")
        to, unknown = resolve(names, roster)
        targets = [m for m in to if m not in ("user", member)]
        reason = self.q.manual_handoff_block(room, row) if targets else None
        return {
            "to": targets,
            "note": note[:6000],
            "intent": intent or "talk",
            "unknown": unknown,
            "source": source,
            "deliver": bool(targets) and reason is None and body.get("deliver", True) is not False,
            "reason": reason,
        }

    # ------------------------------------------------------------------ orchestrator task report

    def _manual_task(self, linked, parsed, body, reply, problems):
        override = body.get("report")
        if override is not None and not isinstance(override, dict):
            raise ApiError(400, "invalid_request", "任务报告参数无效", field="report")
        if not linked or "discussion" in linked[1]:
            if parsed["report"] or override:
                problems.append("这一轮不是指挥者派的任务，任务报告已忽略")
            return None, None
        from .orchestrator.engine import spec_for

        r, t = linked
        spec = spec_for(r, t["taskId"])
        task = {
            "runId": r["id"],
            "runTitle": r["title"],
            "taskId": t["taskId"],
            "title": spec["title"],
            "kind": spec["kind"],
            "access": spec["access"],
        }
        base = parsed["report"] or {}
        if base.get("statusRaw"):
            problems.append(f"任务报告的 status 看不懂（{base['statusRaw']}），请选择任务结果")
        override = override or {}
        status = override.get("status")
        if status is not None and status not in REPORT_STATUSES:
            raise ApiError(400, "invalid_request", "任务结果须为 done、blocked、failed 或 progress", field="report.status")
        summary = override.get("summary")
        if summary is not None:
            summary = words(summary, "report.summary", 4000)
        lists = {}
        for k in ("risks", "needs", "artifacts"):
            lists[k] = strings(override[k], "report." + k) if k in override else base.get(k, [])
        numbers = {}
        for k in ("failures", "total"):
            value = override.get(k, base.get(k))
            if value is not None and (isinstance(value, bool) or not isinstance(value, int) or value < 0):
                raise ApiError(400, "invalid_request", "测试计数须为非负整数", field="report." + k)
            numbers[k] = value
        approved = override.get("approved", base.get("approved"))
        if approved is not None and not isinstance(approved, bool):
            raise ApiError(400, "invalid_request", "approved 须为布尔值", field="report.approved")
        report = {
            "status": status or base.get("status") or "done",
            "summary": (summary or base.get("summary") or first_paragraph(reply))[:4000],
            **lists,
            "approved": approved,
            **numbers,
            "source": "override" if status else ("block" if base.get("status") else "default"),
        }
        if None not in (numbers["failures"], numbers["total"]) and numbers["failures"] > numbers["total"]:
            problems.append("测试计数不一致：failures 大于 total")
        if spec["kind"] == "test" and report["status"] == "done" and numbers["total"] is None:
            problems.append("测试任务最好写明 failures 和 total")
        if spec["kind"] == "review" and approved is None:
            problems.append("审阅任务最好写明 approved: yes 或 no")
        return task, report

    def _file_report(self, room, member, key, report):
        """代人工席位调用 task_report（与成员通过 MCP 调用走同一个入口）。"""
        e = self.q.orchestrator
        args = {"status": report["status"], "summary": report["summary"]}
        for k in ("risks", "needs", "artifacts"):
            if report[k]:
                args[k] = report[k]
        for k in ("approved", "failures", "total"):
            if report[k] is not None:
                args[k] = report[k]
        with e.s.transaction():
            r, t = e.linked(room, key)
            r = e.get(room, r["id"])
            task = next(x for x in [*r["tasks"], *r.get("_aux", [])] if x["turnKey"] == t["turnKey"])
            args["task"] = task["taskId"]
            e.log(r, "tool_call", "task_report", actor=member, tool="task_report", toolArgs=args)
            e.member_tool(r, task, "task_report", args)
            e.save(r)

    # ------------------------------------------------------------------ debate

    def _manual_debate(self, room, member, row, parsed, problems):
        structured = parsed["position"] or parsed["challenges"] or parsed["answers"] or parsed["verdict"]
        task = self.s.task(room, row["task"]) if row["task"] else {}
        if not (task.get("protocol") == "debate" and task.get("id") == row["task"]):
            if structured:
                problems.append("这一轮不是讨论回合，立场、质询、答辩、裁决块只作为正文发布")
            return None
        d = task["debate"]
        turn = d["turns"].get(row["reply"])
        phase = turn["phase"] if turn else (d["phase"] if row["source"] == d["phaseSource"] else None)
        people = task["participantIds"]
        issues = {i["id"]: i for i in d["issues"]}

        def check(item, problem):
            item["ok"] = problem is None
            item["problem"] = problem
            if problem:
                problems.append(problem)
            return item

        position = parsed["position"]
        if position:
            check(
                position,
                "裁决阶段不提交立场，请改用裁决块"
                if phase == "verdict"
                else "你不是这场讨论的参与者，立场不会记录"
                if member not in people
                else "立场块缺少 stance"
                if not position["stance"]
                else None,
            )
        fresh = sum(1 for i in d["issues"] if i["raisedBy"] == member and i.get("challengeMessageId") == row["reply"])
        for c in parsed["challenges"]:
            issue = issues.get(c["issueId"]) if c["issueId"] else None
            problem = None
            if phase != "challenge":
                problem = "只有质询阶段可以提出质询"
            elif not c["objection"]:
                problem = "质询块缺少 objection"
            elif c.get("severityRaw"):
                problem = f"看不懂质询的 severity（{c['severityRaw']}），请写 blocking、major 或 minor"
            elif c["issueId"] and not c["target"]:
                if not issue or issue["raisedBy"] != member:
                    problem = f"只能继续追问自己提过的争点（{c['issueId']}）"
                elif issue["status"] not in ("defended", "refined"):
                    problem = f"争点 {c['issueId']} 不需要继续追问"
            elif not c["targetId"]:
                problem = f"质询对象“{c['target'] or '（未写）'}”不在本桌"
            elif c["targetId"] == member or c["targetId"] not in people:
                problem = "只能质询本次讨论的其他参与者"
            elif not c["claim"]:
                problem = "质询块缺少 claim（被质询的论点）"
            else:
                fresh += 1
                if fresh > CHALLENGES_PER_TURN:
                    problem = f"每轮最多 {CHALLENGES_PER_TURN} 条质询，多出的不会记录"
            check(c, problem)
        for a in parsed["answers"]:
            issue = issues.get(a["issueId"])
            problem = None
            if phase != "rebuttal":
                problem = "只有答辩阶段可以回应争点"
            elif not issue or issue["target"] != member:
                problem = f"争点 {a['issueId'] or '（未写）'} 不是指向你的"
            elif issue["status"] not in UNRESOLVED:
                problem = f"争点 {a['issueId']} 已经处理过"
            elif not a["outcome"]:
                problem = "答辩块的 outcome 须为 concede、defend 或 refine"
            elif not a["explanation"]:
                problem = "答辩块缺少 explanation"
            elif a["outcome"] == "defend" and not (a["evidence"] or len(a["explanation"]) >= 40):
                problem = "坚持立场需要给出新的论据或证据"
            check(a, problem)
        verdict = parsed["verdict"]
        if verdict:
            check(
                verdict,
                "只有主持人在裁决阶段可以提交裁决"
                if phase != "verdict" or member != d["moderator"]
                else "裁决块缺少 recommendation"
                if not verdict["recommendation"]
                else None,
            )
        return {
            "phase": phase,
            "position": position,
            "challenges": parsed["challenges"],
            "answers": parsed["answers"],
            "verdict": verdict,
        }

    # ------------------------------------------------------------------ apply on submit

    def _manual_apply(self, room, member, key, report, debate):
        applied, failed = [], []

        def attempt(label, call):
            try:
                result = call()
            except _REJECTED as exc:
                failed.append(f"{label}没有记录：{_reason(exc)}")
                return None
            applied.append(label + "已记录")
            return result

        if debate:
            for c in debate["challenges"]:
                if not c["ok"]:
                    continue
                args = {"objection": c["objection"], "severity": c["severity"] or "major"}
                if c["evidence"]:
                    args["evidence"] = c["evidence"]
                if c["issueId"] and not c["target"]:
                    args["issueId"] = c["issueId"]
                else:
                    args.update(target=c["targetId"], claim=c["claim"])
                attempt("质询", lambda args=args: self.q.debate_challenge(room, member, args))
            for a in debate["answers"]:
                if a["ok"]:
                    args = {"issueId": a["issueId"], "outcome": a["outcome"], "explanation": a["explanation"]}
                    if a["evidence"]:
                        args["evidence"] = a["evidence"]
                    attempt(f"答辩 {a['issueId']} ", lambda args=args: self.q.debate_answer(room, member, args))
            p = debate["position"]
            if p and p["ok"]:
                args = {"stance": p["stance"], "arguments": p["arguments"], "assumptions": p["assumptions"]}
                if p["confidence"] is not None:
                    args["confidence"] = p["confidence"]
                if p["wouldChangeMind"]:
                    args["wouldChangeMind"] = p["wouldChangeMind"]
                if p["readyToConverge"] is not None:
                    args["readyToConverge"] = p["readyToConverge"]
                attempt("立场", lambda: self.q.debate_position(room, member, args))
            v = debate["verdict"]
            if v and v["ok"]:
                args = {
                    "recommendation": v["recommendation"],
                    "consensus": v["consensus"],
                    "dissent": [x for x in v["dissent"] if x["member"] and x["argument"]],
                    "openQuestions": v["openQuestions"],
                }
                if v["rationale"]:
                    args["rationale"] = v["rationale"]
                if v["confidence"] is not None:
                    args["confidence"] = v["confidence"]
                if v["needsUser"] is not None:
                    args["needsUser"] = v["needsUser"]
                attempt("裁决", lambda: self.q.debate_verdict(room, member, args))
        if report:
            attempt("任务报告", lambda: self._file_report(room, member, key, report))
        if applied or failed:
            with self.s.transaction():
                self.q.trace.step(
                    room,
                    key,
                    "run",
                    "manual",
                    "manual-structured",
                    "已记录回复里的结构化内容" if not failed else "回复里有内容没有记录",
                    "failed" if failed else "done",
                    text="\n".join([*("✓ " + v for v in applied), *("✗ " + v for v in failed)])[:4000],
                )
        return applied, failed
