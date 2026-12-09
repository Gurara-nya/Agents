"""Host-moderated debate protocol for discuss mode.

立论（并行、盲答）→ 质询（交叉反驳，生成争点）→ 答辩（逐条让步 / 坚持 / 修正）→ 循环 → 主持人裁决。
分歧进争点台账；收敛看全体信号与阻塞争点，不由最后一个发言的人单独决定。设计见仓库根目录 DISCUSSION_DESIGN.md。
"""

from __future__ import annotations

from .fleet import Conflict
from .models import utc_now_iso
from .process_trace import clean

PHASES = ("position", "challenge", "rebuttal", "verdict", "done")
SEVERITIES = ("blocking", "major", "minor")
OUTCOMES = {"concede": "conceded", "defend": "defended", "refine": "refined"}
DEPTHS = {"quick": 1, "standard": 2, "deep": 4}
UNRESOLVED = ("open", "defended", "refined")
TERMINAL_WORK = ("done", "failed", "cancelled", "uncertain", "expired")
CHALLENGES_PER_TURN = 3
# 讨论不设轮数上限：分歧处理完、各方都表示可以收敛，或一轮下来没有新的实质进展时进入裁决。
# 这里只留一个防止无限循环的安全阀，到了也是直接裁决，不会停下来等你。
SAFETY_ROUNDS = 10
PHASE_LABEL = {"position": "立论", "challenge": "质询", "rebuttal": "答辩", "verdict": "裁决", "done": "结束"}
SEVERITY_LABEL = {"blocking": "阻塞", "major": "重要", "minor": "次要"}
STATUS_LABEL = {
    "open": "未决",
    "conceded": "已让步",
    "defended": "已坚持",
    "refined": "已修正",
    "resolved": "已解决",
    "escalated": "交给你",
}


def debate_options(raw, participants, members):
    """校验并补全客户端传来的讨论参数。旧客户端传来的 depth 只做兼容校验，不再限制轮数。"""
    if not isinstance(raw, dict):
        raise ValueError("讨论参数无效")
    if raw.get("protocol", "debate") != "debate":
        raise ValueError("不支持的讨论协议")
    depth = raw.get("depth")
    if isinstance(depth, str):
        depth = DEPTHS.get(depth, 0)
    if depth is not None and (not isinstance(depth, int) or isinstance(depth, bool) or not 0 <= depth <= 64):
        raise ValueError("讨论参数无效")
    moderator = raw.get("moderator") or "auto"
    if moderator == "auto":
        outside = [m for m in members if m not in participants]
        moderator = outside[0] if outside else participants[0]
    elif moderator != "user" and moderator not in members:
        raise ValueError("主持人须是本圆桌成员，或由你裁决")
    blind = raw.get("blind", True)
    advocate = raw.get("devilsAdvocate", "auto")
    if not isinstance(blind, bool) or advocate not in ("auto", "off"):
        raise ValueError("讨论参数无效")
    return {"depth": None, "moderator": moderator, "blind": blind, "devilsAdvocate": advocate}


def debate_budget(participants, opts):
    """安全阀对应的回合数（人数 ×（1 + 2 × 安全轮数）+ 裁决）；只用来防止无限循环，界面上不展示。"""
    return len(participants) * (1 + 2 * SAFETY_ROUNDS) + (0 if opts["moderator"] == "user" else 1)


def new_debate(opts, participants, root):
    return {
        **opts,
        "phase": "position",
        "round": 0,
        "phaseSource": root,
        "phaseMembers": list(participants),
        "advocate": None,
        "positions": {},
        "history": [],
        "issues": [],
        "ready": {},
        "turns": {},
        "verdict": None,
        "maxTurns": debate_budget(participants, opts),
        "usedTurns": 0,
        "startedAt": utc_now_iso(),
    }


def _text(value, label, limit, *, required=True):
    if value is None and not required:
        return ""
    if not isinstance(value, str) or (required and not value.strip()):
        raise ValueError(f"{label}不能为空")
    return clean(value)[:limit]


def _strings(value, label, limit=12, size=600):
    if value is None:
        return []
    if not isinstance(value, list) or len(value) > limit or any(not isinstance(v, str) for v in value):
        raise ValueError(f"{label}须为不超过 {limit} 条的文字列表")
    return [clean(v)[:size] for v in value if v.strip()]


def _confidence(value):
    if value is None:
        return None
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not 0 <= value <= 1:
        raise ValueError("置信度须为 0 到 1 之间的数")
    return round(float(value), 2)


def _short(text, limit):
    text = " ".join(str(text or "").split())
    return text if len(text) <= limit else text[: limit - 1] + "…"


class DebateMachine:
    # ------------------------------------------------------------------ helpers

    def _debate_turn(self, room, member):
        """当前成员正在进行的讨论回合：(row, task, debate, phase)。"""
        row = self.active.get((room, member))
        task = self.s.task(room, row["task"]) if row and row["task"] else {}
        if not row or task.get("protocol") != "debate" or task.get("id") != row["task"]:
            raise Conflict("当前不是讨论回合")
        if task.get("status") not in ("running", "paused"):
            raise Conflict("讨论已结束")
        debate = task["debate"]
        turn = debate["turns"].get(row["reply"])
        phase = turn["phase"] if turn else (debate["phase"] if row["source"] == debate["phaseSource"] else None)
        if not phase:
            raise Conflict("这个回合不属于当前讨论阶段")
        return row, task, debate, phase

    def _debate_save(self, room, task):
        self._debate_convergence(task)
        self.s.save_task(room, task)
        self.s.timeline.touch(room, task["roundId"])

    def _debate_convergence(self, task):
        debate = task["debate"]
        people = task["participantIds"]
        blocking = [
            i for i in debate["issues"] if i["severity"] == "blocking" and i["status"] in UNRESOLVED
        ]
        task["convergence"] = {
            "ready": sum(1 for m in people if debate["ready"].get(m)),
            "total": len(people),
            "blockingConcerns": [f"{i['id']}：{_short(i['objection'], 80)}" for i in blocking],
        }

    # ------------------------------------------------------------------ tools

    def debate_position(self, room, member, args):
        row, task, debate, phase = self._debate_turn(room, member)
        if phase == "verdict" or member not in task["participantIds"]:
            raise Conflict("只有讨论参与者可以在立论、质询、答辩阶段提交立场")
        ready = args.get("readyToConverge")
        if ready is not None and not isinstance(ready, bool):
            raise ValueError("readyToConverge 须为布尔值")
        position = {
            "stance": _text(args.get("stance"), "立场", 2000),
            "arguments": _strings(args.get("arguments"), "论据"),
            "assumptions": _strings(args.get("assumptions"), "假设"),
            "confidence": _confidence(args.get("confidence")),
            "wouldChangeMind": _text(args.get("wouldChangeMind"), "改变主意的条件", 600, required=False),
            "messageId": row["reply"],
            "round": debate["round"],
            "phase": phase,
            "at": utc_now_iso(),
        }
        with self.s.transaction():
            debate["positions"][member] = position
            debate["history"].append(
                {
                    "member": member,
                    "round": debate["round"],
                    "phase": phase,
                    "stance": _short(position["stance"], 200),
                    "confidence": position["confidence"],
                    "messageId": row["reply"],
                }
            )
            if ready is not None:
                debate["ready"][member] = ready
            self._debate_save(room, task)
        return {"recorded": True, "round": debate["round"], "phase": phase}

    def debate_challenge(self, room, member, args):
        row, task, debate, phase = self._debate_turn(room, member)
        if phase != "challenge":
            raise Conflict("只能在质询阶段提出质询")
        severity = args.get("severity", "major")
        if severity not in SEVERITIES:
            raise ValueError("severity 须为 blocking、major 或 minor")
        objection = _text(args.get("objection"), "反驳内容", 2000)
        evidence = _text(args.get("evidence"), "证据", 1500, required=False)
        issue_id = args.get("issueId")
        with self.s.transaction():
            if issue_id:
                issue = next((i for i in debate["issues"] if i["id"] == issue_id), None)
                if not issue or issue["raisedBy"] != member:
                    raise ValueError("只能继续追问自己提出过的争点")
                if issue["status"] not in ("defended", "refined"):
                    raise Conflict("这条争点不需要继续追问")
                issue.update(
                    status="open",
                    severity=severity,
                    objection=objection,
                    evidence=evidence,
                    round=debate["round"],
                    reraised=debate["round"],
                    challengeMessageId=row["reply"],
                )
                issue["messageIds"].append(row["reply"])
            else:
                target = self.s.profiles.names(room).one(args.get("target"))
                if target == member:
                    raise ValueError("不能质询自己")
                if target not in task["participantIds"]:
                    raise ValueError("只能质询本次讨论的其他参与者")
                mine = [
                    i
                    for i in debate["issues"]
                    if i["raisedBy"] == member and i.get("challengeMessageId") == row["reply"]
                ]
                if len(mine) >= CHALLENGES_PER_TURN:
                    raise Conflict(f"每轮最多提出 {CHALLENGES_PER_TURN} 条质询，请挑最关键的")
                issue_id = f"iss_{len(debate['issues']) + 1}"
                debate["issues"].append(
                    {
                        "id": issue_id,
                        "raisedBy": member,
                        "target": target,
                        "claim": _text(args.get("claim"), "被质询的论点", 1000),
                        "objection": objection,
                        "evidence": evidence,
                        "severity": severity,
                        "status": "open",
                        "round": debate["round"],
                        "challengeMessageId": row["reply"],
                        "messageIds": [row["reply"]],
                        "answer": None,
                    }
                )
            self._debate_save(room, task)
        return {"issueId": issue_id, "status": "open"}

    def debate_answer(self, room, member, args):
        row, task, debate, phase = self._debate_turn(room, member)
        if phase != "rebuttal":
            raise Conflict("只能在答辩阶段回应争点")
        outcome = args.get("outcome")
        if outcome not in OUTCOMES:
            raise ValueError("outcome 须为 concede、defend 或 refine")
        explanation = _text(args.get("explanation"), "回应说明", 2000)
        evidence = _text(args.get("evidence"), "证据", 1500, required=False)
        if outcome == "defend" and not (evidence or len(explanation) >= 40):
            raise ValueError("坚持立场需要给出新的论据或证据")
        with self.s.transaction():
            issue = next((i for i in debate["issues"] if i["id"] == args.get("issueId")), None)
            if not issue or issue["target"] != member:
                raise ValueError("只能回应指向你的争点")
            if issue["status"] not in UNRESOLVED:
                raise Conflict("这条争点已经处理过")
            issue["status"] = OUTCOMES[outcome]
            issue["answer"] = {
                "outcome": outcome,
                "explanation": explanation,
                "evidence": evidence,
                "messageId": row["reply"],
                "round": debate["round"],
            }
            issue["messageIds"].append(row["reply"])
            self._debate_save(room, task)
        return {"issueId": issue["id"], "status": issue["status"]}

    def debate_verdict(self, room, member, args):
        row, task, debate, phase = self._debate_turn(room, member)
        if phase != "verdict" or member != debate["moderator"]:
            raise Conflict("只有主持人可以在裁决阶段提交裁决")
        dissent = args.get("dissent") or []
        if not isinstance(dissent, list) or len(dissent) > 12:
            raise ValueError("dissent 须为不超过 12 条的列表")
        cleaned = []
        for d in dissent:
            if not isinstance(d, dict):
                raise ValueError("dissent 每一项须包含 member 与 argument")
            cleaned.append(
                {"member": _text(d.get("member"), "成员", 80), "argument": _text(d.get("argument"), "论据", 800)}
            )
        needs = args.get("needsUser", False)
        if not isinstance(needs, bool):
            raise ValueError("needsUser 须为布尔值")
        verdict = {
            "recommendation": _text(args.get("recommendation"), "推荐结论", 2000),
            "rationale": _text(args.get("rationale"), "理由", 3000, required=False),
            "consensus": _strings(args.get("consensus"), "共识"),
            "dissent": cleaned,
            "openQuestions": _strings(args.get("openQuestions"), "未决问题"),
            "confidence": _confidence(args.get("confidence")),
            "needsUser": needs,
            "messageId": row["reply"],
            "by": member,
            "at": utc_now_iso(),
        }
        with self.s.transaction():
            debate["verdict"] = verdict
            self._debate_save(room, task)
        return {"recorded": True}

    # ------------------------------------------------------------------ lifecycle

    def debate_recipients(self, task, row):
        """讨论回合的收件人：立论 / 质询 / 答辩写给其他参与者，裁决写给用户。"""
        debate = task["debate"]
        turn = debate["turns"].get(row["reply"])
        phase = turn["phase"] if turn else (debate["phase"] if row["source"] == debate["phaseSource"] else None)
        if phase == "verdict":
            return ["user"]
        return [m for m in task["participantIds"] if m != row["member"]]

    def debate_settled(self, row, state, answer=""):
        """一个讨论回合结束（完成 / 失败 / 取消都算），记录并在本阶段全部结束时推进。须在事务内调用。"""
        room = row["room"]
        task = self.s.task(room, row["task"])
        if task.get("protocol") != "debate" or task.get("id") != row["task"]:
            return
        debate = task["debate"]
        member = row["member"]
        turn = debate["turns"].get(row["reply"])
        if turn is None:
            if row["source"] != debate["phaseSource"]:
                return
            turn = {"member": member, "phase": debate["phase"], "round": debate["round"]}
            debate["usedTurns"] += 1
        turn["state"] = state
        debate["turns"][row["reply"]] = turn
        task["handoffs"] = debate["usedTurns"]
        if state == "done":
            if turn["phase"] == "position" and member not in debate["positions"]:
                # 没调用 debate_position 时，用正文开头兜底记一条立场。
                debate["positions"][member] = {
                    "stance": _short(answer, 300),
                    "arguments": [],
                    "assumptions": [],
                    "confidence": None,
                    "wouldChangeMind": "",
                    "messageId": row["reply"],
                    "round": debate["round"],
                    "phase": "position",
                    "inferred": True,
                    "at": utc_now_iso(),
                }
            if turn["phase"] == "verdict" and not debate["verdict"]:
                debate["verdict"] = {
                    "recommendation": _short(answer, 1200),
                    "rationale": "",
                    "consensus": [],
                    "dissent": [],
                    "openQuestions": [],
                    "confidence": None,
                    "needsUser": False,
                    "messageId": row["reply"],
                    "by": member,
                    "inferred": True,
                    "at": utc_now_iso(),
                }
        self._debate_stamp(room, row["reply"], task, turn)
        pending = self.s.sql.execute(
            "SELECT count(*) FROM host_work WHERE room=? AND task=? AND source=? AND state NOT IN ("
            + ",".join("?" for _ in TERMINAL_WORK)
            + ")",
            (room, task["id"], debate["phaseSource"], *TERMINAL_WORK),
        ).fetchone()[0]
        if pending == 0 and row["source"] == debate["phaseSource"] and task["status"] in ("running", "paused"):
            self._debate_advance(room, task)
        self._debate_save(room, task)

    def _debate_stamp(self, room, reply, task, turn):
        """把本回合在讨论里的角色写进回复的 meta，回合流程据此画出交叉质询的连线。"""
        debate = task["debate"]
        info = {"taskId": task["id"], "phase": turn["phase"], "round": turn["round"]}
        position = debate["positions"].get(turn["member"])
        if position and position.get("messageId") == reply:
            info.update(stance=_short(position["stance"], 240), confidence=position["confidence"])
        challenges = [
            {"issueId": i["id"], "target": i["target"], "severity": i["severity"], "objection": _short(i["objection"], 160)}
            for i in debate["issues"]
            if i.get("challengeMessageId") == reply
        ]
        answers = [
            {
                "issueId": i["id"],
                "outcome": i["answer"]["outcome"],
                "challenger": i["raisedBy"],
                "challengeMessageId": i.get("challengeMessageId"),
            }
            for i in debate["issues"]
            if i.get("answer") and i["answer"].get("messageId") == reply
        ]
        if challenges:
            info["challenges"] = challenges
        if answers:
            info["answers"] = answers
        if turn["phase"] == "challenge" and debate.get("advocate") == turn["member"]:
            info["advocate"] = True
        if turn["phase"] != "verdict" and turn["member"] in debate["ready"]:
            info["ready"] = bool(debate["ready"][turn["member"]])
        if turn["phase"] == "verdict" and debate.get("verdict"):
            info["verdict"] = {
                "recommendation": _short(debate["verdict"]["recommendation"], 240),
                "needsUser": debate["verdict"]["needsUser"],
                "confidence": debate["verdict"]["confidence"],
            }
        try:
            msg = self.s.message(room, reply)
        except KeyError:
            return
        self.s.change(room, reply, meta={**(msg.get("meta") or {}), "debate": info})

    def _debate_advance(self, room, task):
        debate = task["debate"]
        people = task["participantIds"]
        phase = debate["phase"]
        source_turns = [t for t in debate["turns"].values() if t["phase"] == phase and t["round"] == debate["round"]]
        if phase in PHASES[:4] and not any(t.get("state") == "done" for t in source_turns):
            # 本阶段没有人成功发言（多半是运行时临时故障）：先自动重来一次，仍失败再停下来说明原因。
            retries = debate.setdefault("retries", {})
            key = f"{phase}:{debate['round']}"
            if retries.get(key, 0) < 1:
                retries[key] = retries.get(key, 0) + 1
                self._debate_phase(room, task, phase, debate["round"], list(debate["phaseMembers"]), retry=True)
                return
            if phase == "verdict":
                self._debate_finish(room, task)
                return
            self._debate_halt(room, task, phase)
            return
        if phase == "position":
            self._debate_phase(room, task, "challenge", 1, people)
        elif phase == "challenge":
            # 上一轮被坚持 / 修正、这一轮质询者没有继续追问的争点，视为接受答辩。
            for issue in debate["issues"]:
                if issue["status"] in ("defended", "refined") and issue.get("reraised") != debate["round"]:
                    issue["status"] = "resolved"
            targets = [m for m in people if any(i["target"] == m and i["status"] == "open" for i in debate["issues"])]
            if targets:
                self._debate_phase(room, task, "rebuttal", debate["round"], targets)
            else:
                self._debate_next(room, task)
        elif phase == "rebuttal":
            for issue in debate["issues"]:
                if issue["status"] == "conceded":
                    issue["status"] = "resolved"
            self._debate_next(room, task)
        elif phase == "verdict":
            self._debate_finish(room, task)

    @staticmethod
    def _debate_progress(debate, round_no):
        """这一轮（质询 + 答辩）有没有实质进展：新的重要 / 阻塞争点、让步或修正、置信度明显变化。

        只是把上一轮的争点再追问一遍、对方继续坚持，不算进展——双方僵持时就该交给主持人裁决。
        """
        for i in debate["issues"]:
            if i.get("round") == round_no and i.get("reraised") != round_no and i["severity"] != "minor":
                return True
            answer = i.get("answer") or {}
            if answer.get("round") == round_no and answer.get("outcome") in ("concede", "refine"):
                return True
        before, now = {}, {}
        for h in debate["history"]:
            if h.get("confidence") is None:
                continue
            if h["round"] == round_no:
                now[h["member"]] = h["confidence"]
            elif h["round"] < round_no:
                before[h["member"]] = h["confidence"]
        return any(abs(now[m] - before[m]) >= 0.05 for m in now if m in before)

    def _debate_next(self, room, task):
        """一轮质询 + 答辩结束：还有值得争的就继续下一轮，否则进入裁决。不设轮数上限。"""
        debate = task["debate"]
        people = task["participantIds"]
        unresolved = [i for i in debate["issues"] if i["status"] in UNRESOLVED]
        blocking = any(i["severity"] == "blocking" for i in unresolved)
        all_ready = all(debate["ready"].get(m) for m in people)
        # 有进展就再给一轮：成员可以继续追问、提出新分歧或表示可以收敛；一轮下来没有新进展就裁决。
        if (
            (not blocking and all_ready)
            or not self._debate_progress(debate, debate["round"])
            or debate["round"] >= SAFETY_ROUNDS
        ):
            self._debate_verdict_phase(room, task)
        else:
            self._debate_phase(room, task, "challenge", debate["round"] + 1, people)

    def _debate_phase(self, room, task, phase, round_no, members, *, retry=False):
        debate = task["debate"]
        people = task["participantIds"]
        debate.update(phase=phase, round=round_no, phaseMembers=list(members))
        debate["advocate"] = (
            people[(round_no - 1) % len(people)]
            if phase == "challenge" and debate["devilsAdvocate"] == "auto" and len(people) > 1
            else None
        )
        names = lambda ids: "、".join(self.s.profiles.profile(m)["name"] for m in ids)  # noqa: E731
        open_count = sum(1 for i in debate["issues"] if i["status"] == "open")
        text = {
            "challenge": f"第 {round_no} 轮 · 质询：每位成员先复述最强的对立观点，再指名反驳 1–{CHALLENGES_PER_TURN} 个具体论点"
            + (f"（反方：{names([debate['advocate']])}）" if debate["advocate"] else ""),
            "rebuttal": f"第 {round_no} 轮 · 答辩：{names(members)} 逐条回应 {open_count} 条未决争点",
            "verdict": f"裁决：由 {names(members)} 主持，给出结论、保留分歧与需要你决定的点",
            "position": f"立论：{names(members)} 各自独立作答",
        }[phase]
        if retry:
            text += "（上次本阶段没有成员成功发言，自动重来一次）"
        event = self.s.post(
            room,
            "system",
            text,
            kind="event",
            round_source=task["roundId"],
            meta={
                "type": "debate.phase",
                "mode": "discuss",
                "taskId": task["id"],
                "phase": phase,
                "round": round_no,
                "members": list(members),
                "advocate": debate["advocate"],
                "moderator": debate["moderator"],
                **({"retry": True} if retry else {}),
            },
        )
        debate["phaseSource"] = event["id"]
        task["holderId"] = members[0] if len(members) == 1 else None
        for member in members:
            self.s.enqueue(room, event["id"], member, task["id"])
        self.task_card(room, task, "doing", members[0])

    def _debate_verdict_phase(self, room, task):
        debate = task["debate"]
        if debate["moderator"] == "user":
            debate["phase"] = "verdict"
            self._debate_finish(room, task)
            return
        self._debate_phase(room, task, "verdict", debate["round"], [debate["moderator"]])

    def _debate_finish(self, room, task):
        debate = task["debate"]
        verdict = debate.get("verdict")
        needs = not verdict or verdict.get("needsUser")
        for issue in debate["issues"]:
            if issue["status"] in UNRESOLVED and (needs or issue["severity"] == "blocking"):
                issue["status"] = "escalated"
        debate["phase"] = "done"
        debate["finishedAt"] = utc_now_iso()
        task.update(status="awaitingUser", holderId="user")
        task["criteria"][0]["done"] = bool(verdict) and not needs
        escalated = [i for i in debate["issues"] if i["status"] == "escalated"]
        if verdict and not verdict.get("needsUser"):
            text = f"讨论结束：{self.s.profiles.profile(verdict['by'])['name']} 已给出结论"
        elif verdict:
            text = (
                f"讨论结束：{self.s.profiles.profile(verdict['by'])['name']} 已给出结论，"
                + (f"有 {len(escalated)} 个分歧" if escalated else "有几点")
                + "需要你拍板（直接在输入框回复你的决定即可）"
            )
        else:
            text = "讨论结束：没能形成裁决" + (
                f"，{len(escalated)} 个分歧留给你决定（直接在输入框回复即可）" if escalated else ""
            )
        self.s.post(
            room,
            "system",
            text,
            kind="event",
            round_source=task["roundId"],
            meta={
                "type": "debate.done",
                "mode": "discuss",
                "taskId": task["id"],
                "needsUser": bool(needs),
                "escalated": [i["id"] for i in escalated],
            },
        )
        bullets = []
        if verdict:
            bullets.append("结论：" + verdict["recommendation"])
            bullets += ["共识：" + c for c in verdict["consensus"]]
            bullets += [f"保留分歧（{d['member']}）：{d['argument']}" for d in verdict["dissent"]]
            bullets += ["未决：" + q for q in verdict["openQuestions"]]
        bullets += [f"交给你：{i['id']} {_short(i['objection'], 160)}" for i in escalated]
        if bullets:
            anchor = (verdict or {}).get("messageId") or task["roundId"]
            self.s.save(
                "briefJob",
                room,
                anchor,
                {
                    "room_id": room,
                    "author_id": (verdict or {}).get("by") or "system",
                    "title": "讨论裁决：" + _short(task["goal"], 40),
                    "bullets": bullets[:12],
                    "kind": "progress",
                    "milestone_id": "ms_" + anchor,
                    "ref_message_ids": [anchor],
                    "to_member_id": None,
                },
            )
        self.task_card(room, task, "review", "user")

    def _debate_halt(self, room, task, phase):
        """自动重来一次后本阶段仍没有任何成员发言成功：停下来，说明原因和接下来怎么做。"""
        debate = task["debate"]
        label = PHASE_LABEL[phase] if phase == "position" else f"第 {debate['round']} 轮{PHASE_LABEL[phase]}"
        task.update(status="awaitingUser", holderId="user")
        self.s.post(
            room,
            "system",
            f"讨论在「{label}」中断：参与的成员都没能完成发言（已自动重试一次）。"
            "点「重试本阶段」继续，或直接发新消息重新开始。",
            kind="event",
            round_source=task["roundId"],
            meta={
                "type": "debate.halted",
                "mode": "discuss",
                "taskId": task["id"],
                "phase": phase,
                "round": debate["round"],
            },
        )
        self.task_card(room, task, "blocked", "user")

    def debate_retry(self, room, task):
        """「重试本阶段」：中断的讨论从当前阶段重新开始。须在事务内调用。"""
        debate = task["debate"]
        if task.get("status") != "awaitingUser" or debate["phase"] == "done":
            raise Conflict("讨论没有中断，不需要重试")
        task.update(status="running")
        self._debate_phase(room, task, debate["phase"], debate["round"], list(debate["phaseMembers"]), retry=True)
        self._debate_save(room, task)

    # ------------------------------------------------------------------ prompt & visibility

    def debate_hidden(self, room, member, message):
        """立论阶段盲答：同一阶段其他参与者的立论对本成员不可见。"""
        task = self.s.task(room)
        if task.get("protocol") != "debate" or task.get("status") not in ("running", "paused"):
            return False
        debate = task["debate"]
        return (
            debate["phase"] == "position"
            and debate["blind"]
            and member in task["participantIds"]
            and message.get("authorId") in task["participantIds"]
            and message.get("authorId") != member
            and message.get("replyToId") == debate["phaseSource"]
        )

    def debate_brief(self, room, member, task, row):
        debate = task["debate"]
        turn = debate["turns"].get(row["reply"]) or {"phase": debate["phase"], "round": debate["round"]}
        phase, round_no = turn["phase"], turn["round"]
        name = lambda m: self.s.profiles.profile(m)["name"] if m not in ("user", "system") else m  # noqa: E731
        people = task["participantIds"]
        moderator = "你（用户）" if debate["moderator"] == "user" else name(debate["moderator"])
        lines = [
            "你正在参加一场由宿主主持的圆桌讨论。这不是接力：不需要“接棒”、复述上一位或替所有人做汇总。",
            f"问题见 [request]。参与者：{'、'.join(name(m) for m in people)}；主持人：{moderator}。现在是："
            + ("立论" if phase == "position" else "裁决" if phase == "verdict" else f"第 {round_no} 轮 · {PHASE_LABEL[phase]}")
            + "。",
            "",
            "本阶段任务：",
        ]
        if phase == "position":
            lines += [
                "独立作答：给出你的立场、核心论据、关键假设、置信度（0–1），以及什么证据会让你改主意。",
                "不要猜测别人会怎么说"
                + ("；本阶段你看不到其他成员的立论。" if debate["blind"] else "。"),
                "结束前调用 debate_position 提交立场（stance、arguments、assumptions、confidence、wouldChangeMind）。",
            ]
        elif phase == "challenge":
            pick = (
                f"2. 再挑最薄弱的 1–{CHALLENGES_PER_TURN} 个具体论点，用 debate_challenge 逐条提出反驳或尖锐追问："
                if round_no <= 1
                else f"2. 只在还有会改变结论的分歧时，才用 debate_challenge 提出新的质询（最多 {CHALLENGES_PER_TURN} 条）；"
                "没有就直接说明“我没有新的实质分歧”，并用 debate_position 设 readyToConverge=true，"
                "不要为了质询而质询。质询时"
            )
            lines += [
                "1. 先用一段话复述你最不同意的那个观点的最强版本（steelman），证明你理解了它。",
                pick + "写明 target（席位名）、claim（被质询的原话或论点）、objection（为什么不成立）、evidence（如有）；"
                "会推翻结论的标 severity=blocking。不得质询自己。",
                "3. 你之前提出、对方已答辩但你仍不接受的争点，用 debate_challenge 带上 issueId 继续追问；不追问即视为接受答辩。",
                "4. 如果你的看法变了，用 debate_position 更新立场与置信度，并用 readyToConverge 表明是否可以收敛。",
            ]
            if debate.get("advocate") == member:
                lines.append(
                    "本轮你被指定为反方：无论你个人立场如何，都要论证与当前多数立场相反的最强方案，并据此提出质询。"
                )
        elif phase == "rebuttal":
            lines += [
                "逐条回应下面“指向你的未决争点”，每条调用一次 debate_answer："
                "concede（让步，写明被哪条论据说服）、defend（坚持，必须给出新的论据或证据）、refine（修正立场）。",
                "最后用 debate_position 更新你的立场与置信度，并通过 readyToConverge 表明是否可以收敛。",
            ]
        else:
            lines += [
                "你是主持人。基于论据而不是人数做裁决：给出推荐结论与依据、已达成的共识、仍存在的分歧及各方最强论据、"
                "未决问题、置信度；需要用户拍板时设置 needsUser=true 并写清选项。",
                "不要和稀泥，也不要偏袒你自己在讨论中的立场。用 debate_verdict 提交，正文写给用户看。",
            ]
        lines += [
            "",
            "讨论规则：",
            "- 不要“同意并补充”式发言：每次发言要么提出实质性质疑，要么明确让步（说明被哪条论据说服）或表示可以收敛。",
            "- 引用别人的观点先准确复述，并带消息 ID；可用 get_message 查原文。",
            "- 区分事实与推测；能实测的就实测（读代码、跑测试、查原始消息）。",
            "- 置信度要诚实：改变立场不丢分，固执不加分。",
            "- 正文写给所有参与者看；结构化内容用上面的工具提交，宿主据此维护争点台账。",
            "- 讨论不设轮数上限：分歧都处理完、各方都表示可以收敛，或一轮下来没有新的实质进展时，主持人就会裁决。",
        ]
        if not (phase == "position" and debate["blind"]):
            positions = debate["positions"]
            if positions:
                lines += ["", "当前立场（最新）："]
                for m in people:
                    p = positions.get(m)
                    if p:
                        conf = "?" if p["confidence"] is None else f"{p['confidence']:.2f}"
                        lines.append(f"- {name(m)}（置信度 {conf}）[{p['messageId']}]：{_short(p['stance'], 320)}")
            unresolved = [i for i in debate["issues"] if i["status"] in UNRESOLVED]
            mine = [i for i in unresolved if i["target"] == member]
            others = [i for i in unresolved if i["target"] != member]

            def issue_line(i):
                answer = i.get("answer") or {}
                tail = f"；对方已{STATUS_LABEL.get(i['status'], i['status'])}：{_short(answer.get('explanation'), 160)}" if answer else ""
                return (
                    f"- {i['id']} [{SEVERITY_LABEL[i['severity']]}·{STATUS_LABEL[i['status']]}] "
                    f"{name(i['raisedBy'])} → {name(i['target'])}：“{_short(i['claim'], 120)}” —— {_short(i['objection'], 220)}{tail}"
                )

            if mine:
                lines += ["", "指向你的未决争点："] + [issue_line(i) for i in mine]
            if others:
                lines += ["", "其他未决争点："] + [issue_line(i) for i in others]
            if phase == "verdict":
                settled = [i for i in debate["issues"] if i["status"] not in UNRESOLVED]
                if settled:
                    lines += ["", "已处理的争点："] + [
                        f"- {i['id']} {name(i['raisedBy'])} → {name(i['target'])}：{STATUS_LABEL[i['status']]}"
                        for i in settled
                    ]
                moves = [h for h in debate["history"] if h["confidence"] is not None]
                if moves:
                    lines += ["", "置信度变化："] + [
                        f"- {name(h['member'])} 第 {h['round']} 轮{PHASE_LABEL[h['phase']]}：{h['confidence']:.2f}"
                        for h in moves[-12:]
                    ]
        return "\n".join(lines)
