from __future__ import annotations

import asyncio
import json

from .debate import debate_budget, debate_options, new_debate
from .fleet import Conflict
from .ledger import digest
from .member_calls import allows_member_calls
from .models import BoardItemStatus, utc_now_iso
from .process_trace import clean
from .round_flow import handoff_meta
from .storage import new_id
from .work_state import transition

# 接力 / 旧式讨论的防死循环安全阀（成员反复互相点名时才可能碰到），界面上不展示。
RELAY_SAFETY_HOPS = 64


class DiscussionMachine:
    def send(self, room, body):
        mid = body.get("clientMessageId")
        if not isinstance(mid, str) or not mid or len(mid) > 180:
            raise ValueError("clientMessageId 无效")
        mode = body.get("mode", "group")
        allow_member_calls = body.get("allowMemberCalls", True)
        if type(allow_member_calls) is not bool:
            raise ValueError("allowMemberCalls 须为布尔值")
        independent = not allow_member_calls and mode in ("group", "direct", "fanout")
        text = body.get("body", "")
        to = body.get("recipients", [])
        attached = body.get("attachmentIds", [])
        if (
            not isinstance(attached, list)
            or len(attached) > 16
            or any(not isinstance(x, str) for x in attached)
            or len(set(attached)) != len(attached)
        ):
            raise ValueError("attachmentIds 须为最多 16 个不同的附件 ID")
        if (
            not isinstance(text, str)
            or (not text.strip() and not attached)
            or not isinstance(to, list)
            or not all(isinstance(x, str) for x in to)
        ):
            raise ValueError("请填写正文并选择成员")
        bounds = {
            "group": (0, 0),
            "board": (1, 32),
            "direct": (1, 1),
            "fanout": (2, 32),
            "relay": (2, 32),
            "discuss": (2, 32),
        }
        if mode not in bounds or not bounds[mode][0] <= len(to) <= bounds[mode][1] or len(to) != len(set(to)):
            raise ValueError("所选成员与发言模式不匹配")
        signature = digest(json.dumps([room, body], sort_keys=True, ensure_ascii=False))
        with self.s.transaction():
            existing = self.s.sql.execute(
                "SELECT request_hash FROM host_messages WHERE id=?", (mid,)
            ).fetchone()
            if existing:
                if signature != existing[0]:
                    raise Conflict("同一消息编号已用于不同请求")
                return mid
            for aid in attached:
                self.files.attachments.get(room, aid)
            for member in to:
                self.participant(room, member)
            self.s.post(
                room,
                "user",
                text,
                to,
                mid=mid,
                reply_to=body.get("replyToId"),
                request_hash=signature,
                attachment_ids=attached,
                mode=mode,
                meta={"allowMemberCalls": False} if independent else None,
            )
            task_id = None
            recipients = to
            if mode == "board":
                self.work_items.start(room, body, mid)
                recipients = []
            if mode in ("relay", "discuss"):
                previous = self.s.obj("task", room, "current", {})
                if previous.get("status") in ("running", "paused") and not body.get("workItemId"):
                    raise Conflict("本桌已有讨论，请先暂停并停止或等待完成")
                opts = body.get("relay") or {}
                # 新客户端用 discussion 参数开启“立论 → 质询 → 答辩 → 裁决”协议；不带时保持原来的接力式讨论。
                debate = (
                    debate_options(body["discussion"], to, self.s.db.get_room(room).member_ids)
                    if mode == "discuss" and body.get("discussion") is not None
                    else None
                )
                if debate:
                    limit = debate_budget(to, debate)
                else:
                    # 接力不再让你设交接次数：每人一棒走完（或成员指定下一位）就结束；
                    # 旧客户端传来的上限照旧生效，没传时只留一个防止无限循环的安全阀。
                    limit = int(opts.get("handoffLimit") or RELAY_SAFETY_HOPS)
                    if not 2 <= limit <= RELAY_SAFETY_HOPS or limit < len(to):
                        raise ValueError(f"轮次上限须覆盖全部参与者，且不超过 {RELAY_SAFETY_HOPS}")
                goal = opts.get("doneWhen") or (
                    "给出结论：共识、保留分歧与需要你决定的点" if debate else "汇总各方结论、分歧和待办"
                )
                task = {
                    "id": new_id("task"),
                    "roomId": room,
                    "roundId": mid,
                    "mode": mode,
                    "goal": text,
                    "ownerId": "user",
                    "participantIds": to,
                    "workItemId": body.get("workItemId"),
                    "handoffs": 0,
                    "handoffLimit": limit,
                    "status": "running",
                    "holderId": to[0],
                    "criteria": [{"text": goal, "done": False}],
                    "chain": [],
                }
                task_id = task["id"]
                recipients = to[:1]
                start_text = "圆桌接力开始" if mode == "relay" else "圆桌讨论开始"
                start_meta = {"type": mode + ".start", "mode": mode, "taskId": task_id, "limit": limit}
                if debate:
                    # 立论：全体并行、各自独立作答（盲答），来源是你的原始问题。
                    task.update(protocol="debate", debate=new_debate(debate, to, mid), holderId=None)
                    recipients = to
                    moderator = (
                        "由你裁决"
                        if debate["moderator"] == "user"
                        else f"由 {self.s.profiles.profile(debate['moderator'])['name']} 裁决"
                    )
                    start_text += (
                        f"：先各自{'独立' if debate['blind'] else ''}立论，再交叉质询与答辩，"
                        f"直到分歧处理完或不再有新进展，{moderator}"
                    )
                    start_meta.update(
                        protocol="debate",
                        phase="position",
                        round=0,
                        moderator=debate["moderator"],
                        blind=debate["blind"],
                    )
                self.s.save_task(room, task, select=True)
                self.s.post(
                    room,
                    "system",
                    start_text,
                    kind="event",
                    round_source=mid,
                    meta=start_meta,
                )
            for member in recipients:
                self.s.enqueue(room, mid, member, task_id)
            self.s.save("mode", room, mid, mode)
            self.s.event("room.updated", room, self.s.room(room))
        if mode == "group" and not independent and self.f.peers:
            task_inject = asyncio.create_task(self.inject_idle(room))
            self.background.add(task_inject)
            task_inject.add_done_callback(self.background.discard)
        if task_id:
            self.task_card(room, task, "doing", to[0])
        self.kick()
        return mid

    def _is_debate(self, task, row):
        return bool(row["task"] and task.get("id") == row["task"] and task.get("protocol") == "debate")

    def task_card(self, room, task, status, owner):
        key = task["id"]
        snapshot = self.board.get_board(room)
        current = next((item for item in snapshot.items if item.id == key), None)
        _, board = self.s.db.upsert_board_item(
            room,
            item_id=key,
            title=current.title if current else task["goal"][:100],
            status=BoardItemStatus(status),
            owner_id=owner,
            summary=task["criteria"][0]["text"],
            artifact_ids=current.artifact_ids if current else [],
            updated_by="system",
        )
        if not board.focus_item_id:
            board = self.s.db.set_board_meta(room, focus_item_id=key)
        self.board._write_board_mirror(board)

    def discussion_signal(self, room, member, args):
        row = self.active.get((room, member))
        task = self.s.task(room, row["task"] if row else None)
        if (
            not row
            or not row["task"]
            or row["task"] != task.get("id")
            or task.get("mode") != "discuss"
            or task.get("status") == "stopped"
        ):
            raise Conflict("仅当前互评回合可以提交收敛信号")
        args = dict(args)
        args.setdefault("converged", args.get("readyToConverge"))
        args.setdefault("summary", args.get("stance"))
        args.setdefault("disagreements", args.get("blockingConcerns", []))
        if (
            type(args.get("converged")) is not bool
            or not isinstance(args.get("summary"), str)
            or not args["summary"].strip()
        ):
            raise ValueError("需要明确的结论和摘要")
        signal = {"converged": args["converged"], "summary": clean(args["summary"])[:2000]}
        for k in ("agreements", "disagreements", "openQuestions"):
            v = args.get(k, [])
            if not isinstance(v, list) or len(v) > 32 or any(not isinstance(i, str) for i in v):
                raise ValueError("讨论要点格式无效")
            signal[k] = [clean(i)[:500] for i in v]
        with self.s.transaction():
            self.s.save("discussionSignal", room, row["reply"], signal)
            votes = task.setdefault("signals", {})
            votes[member] = signal
            task["convergence"] = {
                "ready": sum(v["converged"] for v in votes.values()),
                "total": len(task["participantIds"]),
                "blockingConcerns": list(
                    dict.fromkeys(v for s in votes.values() for v in s["disagreements"])
                ),
            }
            if task.get("protocol") == "debate":
                # 讨论协议：信号只算作本人的收敛表态，是否收敛由全体与阻塞争点共同决定。
                task["debate"]["ready"][member] = signal["converged"]
                self._debate_convergence(task)
            self.s.save_task(room, task)
            self.s.timeline.touch(room, task["roundId"])
        return signal

    async def finish(self, row, answer, seen, model):
        room, member, mid = row["room"], row["member"], row["reply"]
        signal = self.s.obj("discussionSignal", room, mid)
        # Legacy clients may send a standalone marker. Quoted lines/code blocks are not decisions.
        lines = answer.rstrip().splitlines()
        legacy = bool(
            lines
            and lines[-1].rstrip().endswith("[CONVERGED]")
            and not any(c in lines[-1] for c in (">", "\x60", "“", "”", "\x22", "引用", "原话", "quote"))
            and sum(l.lstrip().startswith(("```", "~~~")) for l in lines[:-1]) % 2 == 0
        )
        converged = signal["converged"] if signal else legacy
        if legacy:
            answer = answer.rstrip().removesuffix("[CONVERGED]").strip() or answer
        outgoing = self.s.obj("posts", room, str(row["id"]), [])
        anchor = outgoing[-1] if outgoing else mid
        next_member = None
        task = self.s.task(room, row["task"])
        debating = self._is_debate(task, row)
        structured = bool(
            not debating
            and task.get("mode") in ("relay", "discuss")
            and not self.s.obj("planRequest", room, mid)
            and row["task"]
            and task.get("id") == row["task"]
            and task.get("status") != "stopped"
        )
        wake = None
        with self.s.transaction():
            if debating:
                self.s.change(room, mid, body=answer, state="done", to=self.debate_recipients(task, row))
            elif not structured:
                # 成员之间的点名：回复交回发起者，质疑 / 求助时再唤醒 TA 一次（见 member_calls）。
                to, extra, wake = self.call_route(row)
                fields = {"meta": {**(self.s.message(room, mid).get("meta") or {}), **extra}} if extra else {}
                self.s.change(room, mid, body=answer, state="done", to=to, **fields)
            self.trace.step(
                room,
                mid,
                "usage",
                "response",
                "answer",
                "最终答复",
                "done",
                attributes={"characters": len(answer), "messageId": mid},
            )
            self.s.delivery(room, row["source"], member, "done")
            transition(self.s, row["id"], "done")
            if wake:
                self.s.save("depth", room, mid, self.s.obj("depth", room, row["source"], 0) + 1)
                self.s.enqueue(room, mid, wake)
            if debating:
                self.debate_settled(row, "done", answer)
            scoped = getattr(self, "orchestrator", None) and self.orchestrator.linked(room, mid)
            if not scoped:
                self.s.sql.execute(
                    "UPDATE host_bindings SET verified=(model=?),last_seen=max(last_seen,?) WHERE room=? AND member=?",
                    (model, seen, room, member),
                )
                self.commit_context(room, member, mid)
            requested = model if scoped else self.s.binding(room, member)["model"]
            self.status(
                room, member, "idle", None if requested == model else f"运行时将 {requested} 改派至 {model}"
            )
            if structured:
                people = task["participantIds"]
                n = task["handoffs"] + 1
                done = n >= task["handoffLimit"] or (
                    n >= len(people) and not task.get("nextMember") and (task["mode"] == "relay" or converged)
                )
                next_member = None if done else task.pop("nextMember", None) or people[n % len(people)]
                if next_member:
                    anchor = next(
                        (
                            post
                            for post in reversed(outgoing)
                            if next_member in self.s.message(room, post)["to"]
                        ),
                        mid,
                    )
                self.s.change(room, mid, body=answer, state="done", to=[next_member or "user"])
                task.update(handoffs=n, holderId=next_member or "user")
                task["chain"].append(
                    dict(
                        at=utc_now_iso(),
                        messageId=anchor,
                        fromTurnKey=mid,
                        **({"signal": signal} if signal else {}),
                        **{"from": member, "to": next_member or "user"},
                    )
                )
                if done:
                    task["status"] = "awaitingUser"
                    task["criteria"][0]["done"] = converged
                self.s.save_task(room, task)
                if next_member:
                    self.s.enqueue(room, anchor, next_member, task["id"])
                hop = task["chain"][-1]
                self.s.post(
                    room,
                    "system",
                    (
                        f"{self.s.profiles.profile(member)['name']} → {self.s.profiles.profile(next_member)['name']}"
                        if next_member
                        else ("接力" if task["mode"] == "relay" else "讨论")
                        + f"完成：{self.s.profiles.profile(member)['name']} 的回复就是本轮结果"
                    ),
                    kind="event",
                    round_source=row["source"],
                    meta=handoff_meta(task, hop, n, self.s.flow.target_reply(room, task["id"], hop)),
                )
            self.trace.finish(room, mid, "done", model=model)
            if scoped:
                self.orchestrator.completed(room, mid, "done")
            assignment = self.s.obj("assignment", room, mid)
            if assignment and task.get("status") != "stopped" and not self.s.obj("planRequest", room, mid):
                item = self.work_items.get(room, assignment["itemId"])
                if item["status"] == "doing" and item["claimedBy"] == member:
                    self.work_items.update(room, item["id"], member, "done", answer[:1200], item["version"])
                self.work_items.schedule(room, assignment["taskId"])
            self.work_items.conflicts(room, mid, member)
            self.collab.finish_turn(row, answer)
            if self.s.message(room, mid).get("artifactIds"):
                self.effects.enqueue(
                    "git_refresh", room, self.f.workspace_project(room, member).id, {"turn": mid}
                )
            self.s.event("room.updated", room, self.s.room(room))
            if structured:
                self.s.save(
                    "briefJob",
                    room,
                    mid,
                    {
                        "room_id": room,
                        "author_id": member,
                        "title": f"{self.s.profiles.profile(member)['name']} → {next_member or '用户'}",
                        "bullets": (
                            [
                                signal["summary"],
                                *signal["agreements"],
                                *signal["disagreements"],
                                *signal["openQuestions"],
                            ]
                            if signal
                            else [answer[:1800]]
                        ),
                        "kind": "handoff" if next_member else "progress",
                        "milestone_id": "ms_" + mid,
                        "ref_message_ids": list(dict.fromkeys([anchor, mid])),
                        "to_member_id": next_member,
                    },
                )
        if structured:
            self.task_card(room, task, "doing" if next_member else "review", next_member or "user")
            self.effects.wake.set()
        if wake:
            self.kick()

    def control(self, room, command, task_id=None):
        task = self.s.task(room, task_id)
        allowed = {
            "pause": ("running", "paused"),
            "resume": ("paused", "running"),
            "stop": (None, "stopped"),
        }
        if command == "retry" and task and task.get("protocol") == "debate":
            # 讨论在某个阶段中断（成员都没能发言）：从这个阶段重新开始。
            with self.s.transaction():
                self.debate_retry(room, task)
            self.kick()
            return
        if command not in allowed or not task:
            raise ValueError("无有效接力操作")
        expected, state = allowed[command]
        if expected and expected != task["status"]:
            raise Conflict("任务状态已变化")
        with self.s.transaction():
            task["status"] = state
            self.s.save_task(room, task)
            label = "讨论" if task.get("mode") == "discuss" else "接力"
            self.s.post(
                room,
                "system",
                {"pause": f"{label}已暂停", "resume": f"{label}已恢复", "stop": f"{label}已停止"}[command],
                kind="event",
                round_source=task.get("roundId"),
                meta={
                    "type": "relay." + command,
                    "mode": task["mode"],
                    "taskId": task["id"],
                    "limit": task["handoffLimit"],
                },
            )
            if state == "stopped":
                queued = self.s.sql.execute(
                    "SELECT source,member FROM host_work WHERE task=? AND state='queued'", (task["id"],)
                ).fetchall()
                for source, member in queued:
                    self.s.delivery(room, source, member, "cancelled")
                for r in self.s.sql.execute(
                    "SELECT id FROM host_work WHERE task=? AND state='queued'", (task["id"],)
                ).fetchall():
                    transition(self.s, r[0], "cancelled", expected="queued")
        if state == "stopped" and task["mode"] != "board":
            self.task_card(room, task, "blocked", "user")
        if task["mode"] == "board" and state == "running":
            with self.s.transaction():
                self.work_items.schedule(room, task["id"])
        self.kick()

    def tool_message(self, room, member, args):
        row = self.active.get((room, member))
        if not row:
            raise Conflict("当前没有可发言的回合")
        if self.s.obj("cancel", room, str(row["id"]), False):
            raise Conflict("回合正在停止")
        to = args.get("to", [])
        if not isinstance(to, list) or not isinstance(args.get("body"), str) or not args["body"].strip():
            raise ValueError("正文或收件人无效")
        if any(not isinstance(v, str) for v in to):
            raise ValueError("收件人须为圆桌成员名或路由编号")
        to, unknown = self.s.profiles.names(room).many(to)
        if unknown:
            raise ValueError("收件人未找到或有重名：" + "、".join(unknown))
        for m in to:
            if m != "user":
                self.participant(room, m)
        source = row["source"]
        depth = self.s.obj("depth", room, source, 0)
        if depth >= 32 and not row["task"]:
            raise Conflict("已达到交接上限，请将结论交给用户")
        # 对话模式（点名、各自作答）里成员可以自由点名彼此：交流、质疑或求助（见 member_calls）。
        targets = [m for m in to if m != "user"]
        if targets and not row["task"] and not allows_member_calls(self.s.raw_message(room, source)):
            raise Conflict("本轮已关闭成员交流")
        if row["task"]:
            task = self.s.task(room, row["task"])
            planned = (
                task.get("nextMember")
                or task["participantIds"][(task["handoffs"] + 1) % len(task["participantIds"])]
            )
            if task["mode"] != "board" and any(m not in (planned, "user") for m in to):
                raise Conflict(f"本轮按顺序交给 {self.s.profiles.profile(planned)['name']}，或直接向用户发言")
            if task["status"] == "stopped" or any(
                m not in task["participantIds"] and m != "user" for m in to
            ):
                raise Conflict("只可在本次讨论范围内交接")
        mid = "post_" + digest(json.dumps([row["reply"], to, args], sort_keys=True, ensure_ascii=False))[:24]
        call = None
        with self.s.transaction():
            existing = self.s.obj("posts", room, str(row["id"]), [])
            if mid in existing:
                call = (self.s.message(room, mid).get("meta") or {}).get("call")
            else:
                call = self.new_call(room, member, row, targets, args) if targets and not row["task"] else None
                self.s.post(
                    room,
                    member,
                    args["body"],
                    to,
                    mid=mid,
                    reply_to=args.get("replyTo") or args.get("reply_to") or source,
                    round_source=source,
                    meta={"producerTurnKey": row["reply"], **({"call": call} if call else {})},
                )
                self.s.save("posts", room, str(row["id"]), [*existing, mid])
                self.s.save("depth", room, mid, depth + 1)
                if not row["task"]:
                    for target in targets:
                        self.s.enqueue(room, mid, target)
        self.kick()
        receipt = {"id": mid, "accepted": True, "to": to}
        if call:
            names = "、".join(self.s.profiles.profile(m)["name"] for m in call["targets"])
            receipt.update(
                intent=call["intent"],
                expectReply=call["expectReply"],
                next=f"已唤醒 {names}；"
                + ("TA 的回复会交回给你，并再唤醒你一次。" if call["expectReply"] else "TA 的回复会交给你，但不会唤醒你。")
                + "现在可以照常写完你的回复。",
            )
        return receipt
