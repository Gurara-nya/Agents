from __future__ import annotations

from .member_calls import DEFAULT_NOTES, INTENTS
from .models import utc_now_iso
from .process_trace import clean
from .work_state import native_started, transition


class TurnRunner:
    async def _turn(self, row):
        room, member = row["room"], row["member"]
        with self.s.transaction():
            claimed = transition(self.s, row["id"], "preparing", expected="queued")
            if not claimed.rowcount:
                return
            # 被点名、或点名得到回应的回合：一开始就写明交给谁、因何而来，界面在回复过程中就能标出往来。
            to, extra, _ = self.call_route(row)
            if self.s.sql.execute(
                "SELECT 1 FROM host_messages WHERE room=? AND id=?", (room, row["reply"])
            ).fetchone():
                fields = {}
                if extra:
                    meta = self.s.message(room, row["reply"]).get("meta") or {}
                    fields = {"to": to, "meta": {**meta, **extra}}
                self.s.change(room, row["reply"], body="", state="streaming", **fields)
            else:
                self.s.post(
                    room,
                    member,
                    "",
                    to if extra else (),
                    mid=row["reply"],
                    reply_to=row["source"],
                    state="streaming",
                    process_key=row["reply"],
                    meta=extra or None,
                )
            self.collab.prepare_turn(row)
            profile = self.member(room, member)
            self.trace.begin(
                room, row["reply"], member, "message", row["source"], profile, profile["workspace"]
            )
            self.s.delivery(room, row["source"], member, "working")
            self.status(room, member, "thinking")
        orch = getattr(self, "orchestrator", None)
        scoped = orch and orch.linked(room, row["reply"])
        if scoped:
            from .orchestrator.member_runtime import launch

            peer = await launch(orch, row)
        else:
            peer = await self.f.ensure(room, member)
        with self.s.transaction():
            self.trace.step(
                room,
                row["reply"],
                "run",
                "startup",
                "latency",
                "原生进程启动耗时",
                "done",
                attributes={
                    "coldStartMs": getattr(peer, "cold_start_ms", 0),
                    "reused": getattr(peer, "reused", False),
                },
            )
            self.trace.ready(
                room,
                row["reply"],
                self.f.workspace(room, member),
                peer.model,
                getattr(peer, "applied", None),
            )
        if self.s.obj("cancel", room, str(row["id"]), False):
            raise InterruptedError("回合已取消")
        text, seen = self.prompt(row)
        if scoped:
            from .orchestrator.member_runtime import prompt

            if self.s.profiles.profile(member)["vendor"] == "manual":
                text = self.manual_task_brief(row, text, prompt(orch, row, ""))
            else:
                text = prompt(orch, row, text)
        with self.s.transaction():
            transition(self.s, row["id"], "working")
        peer.question = lambda method, params: self.questions.ask(row, method, params)
        peer.review_context = self.s.obj("reviewContext", room, row["reply"])
        answer = await peer.run(
            text,
            lambda kind, data: self.update(row, kind, data),
            lambda method, params, opts: self.approve(row, method, params, opts),
        )
        peer.question = None
        if self.s.obj("cancel", room, str(row["id"]), False):
            raise InterruptedError("回合已取消")
        if not answer:
            calls = self.s.obj("posts", room, str(row["id"]), [])
            if not calls:
                raise ValueError("运行时结束但未返回公开正文")
            answer = self.s.message(room, calls[-1])["body"]
        try:
            await self.record_worktree_diff(row)
        except (OSError, ValueError, TimeoutError) as exc:
            with self.s.transaction():
                self.trace.step(
                    room,
                    row["reply"],
                    "changes",
                    "diff",
                    "baseline-unavailable",
                    "隔离工作树差异未取得",
                    "failed",
                    text=str(exc)[:1000],
                )
        if self.s.obj("cancel", room, str(row["id"]), False):
            raise InterruptedError("回合已取消")
        await self.finish(row, answer, seen, peer.model)
        if handoff := getattr(peer, "handoff", None):
            peer.handoff = None
            self.manual_handoff(row, handoff)
        if (
            self.f.native.enabled
            and self.f.native.seat(room, member).get("nativeVisibility") == "afterFirstMessage"
        ):
            with self.s.transaction():
                self.effects.native_pending(room)

    def manual_task_brief(self, row, text, envelope):
        """指挥者派给人工席位的任务：把派单写进可复制的 Markdown，并更新留存的上下文记录。"""
        from .manual_seat import with_task
        from .orchestrator.engine import spec_for

        room, key = row["room"], row["reply"]
        r, t = self.orchestrator.linked(room, key)
        if "discussion" in t:
            return text
        text = with_task(text, envelope, spec_for(r, t["taskId"])["kind"])
        record = self.s.obj("turnContext", room, key)
        if record:
            record.update(text=text, charCount=len(text), characters=len(text), estimatedTokens=(len(text) + 3) // 4)
            with self.s.transaction():
                self.s.save("turnContext", room, key, record)
        return text

    def manual_handoff(self, row, handoff):
        """人工席位的回复里要求交付时，在正文发布后按 send_message 的同一条路径交出去。"""
        room, member, key = row["room"], row["member"], row["reply"]
        names = "、".join(self.s.profiles.profile(m)["name"] for m in handoff["to"])
        intent = handoff.get("intent") or "talk"
        try:
            sent = self.tool_message(
                room,
                member,
                {
                    "to": handoff["to"],
                    "body": handoff.get("note") or DEFAULT_NOTES.get(intent, DEFAULT_NOTES["talk"]),
                    "replyTo": key,
                    **({"intent": intent} if intent != "talk" else {}),
                },
            )
        except Exception as exc:  # Conflict / NotFound / ValueError all mean the host refused the handoff.
            with self.s.transaction():
                self.trace.step(
                    room, key, "run", "handoff", "manual-handoff", "按回复要求交付失败", "failed", text=str(exc)[:500]
                )
            return None
        verb = {"challenge": f"已按回复要求质疑 {names}", "ask": f"已按回复要求向 {names} 求助"}.get(
            intent, f"已按回复要求交给 {names}"
        )
        with self.s.transaction():
            self.trace.step(
                room,
                key,
                "run",
                "handoff",
                "manual-handoff",
                verb,
                "done",
                attributes={
                    "messageId": sent["id"],
                    "to": handoff["to"],
                    "callIntent": intent,
                    "intentLabel": INTENTS[intent],
                },
            )
        return sent

    def trace_update(self, room, key, kind, data):
        if kind == "started":
            self.trace.started(room, key, data)
        elif kind == "process":
            fields = dict(data)
            if fields.get("kind") == "modelChange":
                settings = self.s.obj("turnSettings", room, key)
                attrs = fields.get("attributes") or {}
                if settings and "agyMode" in settings:
                    updated = {k: attrs[k] for k in ("model", "reasoningEffort", "agyMode") if k in attrs}
                    if updated:
                        self.s.save("turnSettings", room, key, {**settings, **updated})
                        if updated.get("model"):
                            self.s.sql.execute(
                                "UPDATE process_runs SET model=? WHERE room=? AND id=?",
                                (updated["model"], room, key),
                            )
            if fields.get("parent"):
                fields["parent"] = self.trace.step_id(room, key, *fields["parent"])
            self.trace.step(room, key, **fields)
        elif kind == "tool":
            attrs = {
                **(data.get("attributes") or {}),
                "toolKind": data.get("kind", "other"),
                "nativeItemId": data["id"],
            }
            self.trace.step(
                room,
                key,
                "tools",
                "tool",
                data["id"],
                data.get("title"),
                data.get("status"),
                text=data.get("detail") or None,
                attributes=attrs,
            )
        elif kind == "diff" and isinstance(data, str):
            coverage = self.s.sql.execute(
                "SELECT coalesce(max(step_revision),0) FROM process_steps WHERE room=? AND run=? AND kind='appliedEdit'",
                (room, key),
            ).fetchone()[0]
            self.trace.step(
                room,
                key,
                "changes",
                "diff",
                "turn-patch",
                "工作树差异",
                "done",
                text=data,
                attributes={"artifactId": "patch_" + key, "patchScope": "turn", "coversThrough": coverage},
            )
        elif kind == "filePatch":
            self.trace.step(
                room,
                key,
                "changes",
                "appliedEdit",
                data["id"],
                "已应用文件修改",
                "done",
                text=data["text"],
                attributes={
                    "artifactId": "patch_" + key,
                    "patchScope": "item",
                    "fileCount": data.get("fileCount"),
                },
                parent=self.trace.step_id(room, key, "tool", data["id"]),
            )

    async def update(self, row, kind, data):
        room, mid = row["room"], row["reply"]
        if kind == "started" and self.s.obj("cancel", room, str(row["id"]), False):
            await self.f.peers[room, row["member"]][0].cancel()
        if kind == "manual":
            from .manual_seat import STEP

            with self.s.transaction():
                self.trace.step(
                    room,
                    mid,
                    "run",
                    "manual",
                    STEP,
                    "等待你把输入交给外部助手并粘贴回复",
                    "waiting",
                    attributes={"characters": data.get("characters")},
                )
                self.status(room, row["member"], "awaitingReply", "等待你粘贴外部助手的回复")
            # 等你粘贴可能要很久：这个席位不再占用并行名额，排队的其他成员可以先开工。
            self.kick()
            return
        if kind == "text":
            if self.s.append_text(room, mid, data) and self.trace._row(room, mid):
                with self.s.transaction():
                    self.trace.notify(room, mid)
            return
        with self.s.transaction():
            self.trace_update(room, mid, kind, data)
            if kind == "started":
                native_started(self.s, row["id"], data)
            elif kind == "tool":
                self.s.streams.observe_tool(room, mid, data)
            elif kind in ("diff", "filePatch"):
                aid = "patch_" + mid
                prior = self.s.obj("artifact", room, aid, {})
                patch = (
                    clean(data[: 1024 * 1024])
                    if kind == "diff"
                    else self.trace.files.retained_patch(room, mid)
                )
                if not patch and not prior:
                    return
                manifest = self.trace.files.evidence(room, mid)
                applied = [f for f in manifest["items"] if f["changed"]]
                item = {
                    "id": aid,
                    "roomId": room,
                    "kind": "patch",
                    "projectId": self.f.workspace_project(room, row["member"]).id,
                    "workspaceCwd": self.f.workspace(room, row["member"])["configuredCwd"],
                    "title": "本轮文件差异",
                    "authorId": row["member"],
                    "createdAt": prior.get("createdAt") or utc_now_iso(),
                    "diff": patch,
                    "additions": sum(f["additions"] or 0 for f in applied),
                    "deletions": sum(f["deletions"] or 0 for f in applied),
                    "statsComplete": manifest["complete"] and all(f["statsComplete"] for f in applied),
                }
                self.s.save("artifact", room, aid, item, "artifact.created")
                ids = self.s.message(room, mid).get("artifactIds", [])
                if aid not in ids:
                    self.s.change(room, mid, artifactIds=[*ids, aid])

    def _failed(self, row, state, error):
        error = clean(error)
        room, member = row["room"], row["member"]
        with self.s.transaction():
            self.s.streams.flush(room, row["reply"])
            try:
                msg = self.s.message(room, row["reply"])
            except KeyError:
                msg = self.s.post(room, member, "", mid=row["reply"], reply_to=row["source"])
            self.s.change(
                room,
                row["reply"],
                body=(msg["body"] + "\n" + error).strip(),
                state=state,
                purpose="blocker" if state in ("failed", "uncertain") else "normal",
            )
            self.trace.finish(room, row["reply"], state, error=error)
            self.s.delivery(room, row["source"], member, state)
            transition(self.s, row["id"], state)
            self.status(room, member, "idle" if state == "cancelled" else "error", error)
            self.collab.finish_turn(row, error, state)
            if orch := getattr(self, "orchestrator", None):
                orch.completed(room, row["reply"], state)
            task = self.s.task(room, row["task"])
            if row["task"] and task.get("id") == row["task"] and task.get("status") != "stopped":
                if task.get("protocol") == "debate":
                    # 讨论里一位成员失败只算本阶段弃权，其他人的发言照常推进。
                    self.debate_settled(row, state)
                else:
                    task.update(status="awaitingUser", holderId="user")
                    self.s.save_task(room, task)
