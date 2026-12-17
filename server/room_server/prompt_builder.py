"""Bounded host-authored context. Store the exact text provided to the adapter, not native private history."""

import json
from dataclasses import dataclass

from .ledger import digest
from .member_calls import allows_member_calls
from .member_names import MemberNames, public_authors
from .models import utc_now_iso
from .tool_activity import clean


@dataclass
class Segment:
    kind: str
    text: str
    messageIds: list

    def public(self):
        return {
            "kind": self.kind,
            "text": self.text,
            "messageIds": self.messageIds,
            "characters": len(self.text),
            "chars": len(self.text),
            "title": self.kind,
            "preview": self.text[:240],
            "estimatedTokens": (len(self.text) + 3) // 4,
        }


class PromptBuilder:
    def manual_handoff_block(self, room, row):
        """人工席位这一轮不能按回复交付的原因；能交付时为 None。与 manual-reply 的判断一致。"""
        orch = getattr(self, "orchestrator", None)
        if orch and orch.linked(room, row["reply"]):
            return "这是指挥者派的任务，结果交给指挥者，由它安排下一步"
        if row["task"]:
            return "本轮属于接力或讨论任务，宿主会按任务顺序交给下一位"
        if not allows_member_calls(self.s.raw_message(room, row["source"])):
            return "本轮只需提交自己的答复"
        if self.s.obj("depth", room, row["source"], 0) >= 8:
            return "已达到交接上限，请把结论交回给用户"
        return None

    def prompt(self, row):
        room, member, key = row["room"], row["member"], row["reply"]
        src = self.s.message(room, row["source"])
        independent = not allows_member_calls(src)
        task = self.s.task(room, row["task"]) if row["task"] else {}
        # 讨论协议的回合：本轮指令始终是你的原始问题，再附一段宿主讨论简报；不再把上一位的发言当“接力棒”。
        debating = bool(task and task.get("id") == row["task"] and task.get("protocol") == "debate")
        question = self.s.message(room, task["roundId"]) if debating else src
        profile = self.s.profiles.profile(member)
        # 人工席位背后没有保留上下文的原生会话：每轮都带全量前文，并整理成可直接复制的 Markdown。
        manual = profile["vendor"] == "manual"
        binding = self.s.binding(room, member)
        native = binding["native"] if binding else None
        cursor = 0 if manual else binding["last_seen"] if binding else 0
        roster = self.s.profiles.roster(room)
        names = public_authors(roster)
        addresses = MemberNames(roster)
        routing = [
            {"name": p["name"]} if addresses.one(p["name"]) == p["id"]
            else {"name": p["name"], "toolId": p["id"]}
            for p in roster
        ] if not independent else []
        role = json.dumps(
            {k: profile[k] for k in ("name", "description", "instructions")}, ensure_ascii=False
        )
        signature = digest(json.dumps([native, role, routing], ensure_ascii=False))
        previous = self.s.obj("contextStamp", room, member, {})
        budget = self.settings.get()["contextBudgetTokens"] * 4 * (4 if manual else 1)
        sections = []
        remaining = budget

        def add(kind, body, ids=(), quota=None):
            nonlocal remaining
            text = clean(str(body))[: min(quota or budget, max(0, remaining - len(kind) - 5))]
            if not text:
                return
            section = Segment(kind, text, list(ids))
            sections.append(section)
            remaining -= len(text) + len(kind) + 5

        add("seat", f"本轮你在圆桌上的名字是「{profile['name']}」。被问到名字时直接用这个名字回答。公开发言和点名都使用当前席位名。")
        if profile["vendor"] == "deepseek" and not independent:
            add("toolRouting", "圆桌工具由 roundtable MCP 提供。在 DS 中请用 mcp__roundtable__send_message 给席位发消息，to 可以填席位名。其他圆桌工具也使用 mcp__roundtable__ 前缀。")
        if manual:
            from .manual_seat import DELIVERY_NOTE

            add("delivery", f"[Agents delivery {row['id']} / {key}]\n" + ("" if independent else DELIVERY_NOTE))
        else:
            add(
                "delivery",
                f"[Agents delivery {row['id']} / {key}]\n"
                + (
                    "按席位职责参与圆桌讨论。用 get_message 查原话，attachment_preview 查附件；"
                    "立场、质询、答辩与裁决用 debate_position / debate_challenge / debate_answer / debate_verdict 提交。"
                    if debating
                    else "按席位职责参与圆桌。你的最终回复就是你本轮的公开发言，宿主会发布到圆桌（接力 / 讨论时同时交给下一位）；"
                    "不要再用 send_message 重复发布同样的内容，send_message 只用于回合中途另外点名、唤醒其他成员。"
                    "用 get_message 查原话，attachment_preview 查附件，互评用 discussion_signal 提交结论。"
                    if row["task"]
                    else "你的最终回复会发布到圆桌。"
                    if independent
                    else "按席位职责参与圆桌。你的最终回复就是你本轮的公开发言，宿主会发布到圆桌；"
                    "不要再用 send_message 重复发布同样的内容。"
                    "需要和其他成员交流、质疑（反驳）或求助时，调用 send_message 点名对方，intent 写 talk（交流）、"
                    "challenge（质疑）或 ask（求助）：对方会被唤醒并回复你，质疑和求助的回复会交回给你、再唤醒你一次。"
                    "用 get_message 查原话，attachment_preview 查附件。"
                ),
            )
        add("request", question["body"], [question["id"]], budget // 3)
        if debating:
            add("debate", self.debate_brief(room, member, task, row), [src["id"]], budget // 4)
        elif not independent and (call := self.call_brief(room, member, src, row, manual=manual)):
            add("call", call, [src["id"]], budget // 8)
        if manual or previous.get("signature") != signature:
            add("roleInstructions", role, quota=budget // 8)
            if not independent:
                add("roster", json.dumps(routing, ensure_ascii=False), quota=budget // 16)
        if not manual:
            add("workspace", self.f.workspace(room, member)["configuredCwd"])
        if not independent:
            board = self.board.get_board(room)
            add(
                "board",
                json.dumps({"goal": board.goal, "focusItemId": board.focus_item_id}, ensure_ascii=False),
                quota=budget // 12,
            )
            memory = self.s.obj("memory", room, "current", {}).get("markdown", "")
            if memory:
                add("memory", memory, quota=budget // 10)
        origin = question if debating else src
        if origin.get("attachmentIds"):
            add(
                "attachments",
                json.dumps(
                    [
                        {
                            k: v
                            for k, v in self.files.attachments.get(room, a).items()
                            if k in ("id", "name", "mime", "size", "sha256")
                        }
                        for a in origin["attachmentIds"]
                    ],
                    ensure_ascii=False,
                ),
                quota=budget // 12,
            )
        if src.get("replyToId") and not debating:
            quoted = self.s.message(room, src["replyToId"])
            add("quote", quoted["body"], [quoted["id"]], budget // 8)
        if task and not debating:
            hop = (task.get("chain") or [{}])[-1]
            signal = hop.get("signal") or {}
            add(
                "handoff",
                json.dumps(
                    {
                        "mode": task["mode"],
                        "goal": task["goal"][:600],
                        "turn": task["handoffs"] + 1,
                        "limit": task["handoffLimit"],
                        "conclusion": signal.get("summary", src.get("excerpt", "")),
                        "sourceId": src["id"],
                    },
                    ensure_ascii=False,
                ),
                [src["id"]],
                budget // 10,
            )
        if assignment := self.s.obj("assignment", room, key):
            add(
                "workItem",
                json.dumps(self.work_items.get(room, assignment["itemId"]), ensure_ascii=False),
                quota=budget // 8,
            )
        if plan := self.s.obj("approvedPlan", room, key):
            add("approvedPlan", json.dumps(plan, ensure_ascii=False), quota=budget // 6)
        if review := self.s.obj("reviewContext", room, key):
            add("review", json.dumps(review, ensure_ascii=False), quota=budget // 5)
        if self.s.obj("planRequest", room, key) and not manual:
            add("planGate", "本轮只读。使用 plan_submit 提交 steps、files 和 risks，等待设备审批。")
        if not independent and not previous and (warm := self.s.obj("forkSummary", room, member)):
            add("forkSource", warm.get("text", ""), warm.get("messageIds", []), budget // 8)
        recent = self.s.sql.execute(
            """SELECT seq,id,json_extract(payload,'$.authorId') AS author,substr(json_extract(payload,'$.body'),1,1800) AS body,
            json_extract(payload,'$.replyToId') AS reply_to
            FROM host_messages WHERE room=? AND removed=0 AND seq>? AND id!=? AND json_extract(payload,'$.state')='done'
            AND NOT EXISTS (SELECT 1 FROM host_work w WHERE w.source=host_messages.id AND w.state='queued')
            AND (NOT ? OR json_extract(payload,'$.authorId') IN ('user',?))
            ORDER BY seq DESC LIMIT 128""",
            (room, cursor, key, independent, member),
        ).fetchall()
        # Reserve room for an explicit description of any range compacted out of the prompt.
        available = max(0, remaining - 800)
        selected = []
        hidden = []
        for m in recent:
            if m["id"] in (src["id"], question["id"]):
                continue
            if debating and self.debate_hidden(room, member, {"authorId": m["author"], "replyToId": m["reply_to"]}):
                # 盲答期间被隐藏的立论不算“已读”，下一阶段仍会出现在公开消息里。
                hidden.append(m["seq"])
                continue
            author = names.get(m["author"], "已离桌成员")
            if manual:
                line = f"**{author}**：{m['body']}\n"
            else:
                line = f"{author} [{m['id']}] {m['body']}"
            if len(line) + 1 > available:
                break
            selected.append((m, line))
            available -= len(line) + 1
        first = selected[-1][0]["seq"] if selected else (recent[0]["seq"] + 1 if recent else cursor + 1)
        omitted = self.s.sql.execute(
            "SELECT min(seq),max(seq) FROM host_messages WHERE room=? AND seq>? AND seq<? AND id NOT IN (?,?)",
            (room, cursor, first, src["id"], key),
        ).fetchone()
        if not independent and omitted[0] is not None:
            notes = self.s.sql.execute(
                "SELECT title,bullets_json,id FROM minutes_entries WHERE room_id=? AND track='scribe' ORDER BY seq DESC LIMIT 2",
                (room,),
            ).fetchall()
            add(
                "compressed",
                (
                    f"更早的 {omitted[1] - omitted[0] + 1} 条以内公开消息没有全文附上。最近的书记员简报：\n"
                    + "\n".join(f"- {n[0]}：{' '.join(json.loads(n[1]))}" for n in notes)
                )
                if manual
                else f"公开消息序号 {omitted[0]}–{omitted[1]} 已省略，可按 ID 取原文。最近书记员简报："
                + json.dumps([n[0] + ": " + " ".join(json.loads(n[1])) for n in notes], ensure_ascii=False),
                quota=700,
            )
        if selected:
            add(
                "publicMessages",
                "\n".join(v for _, v in reversed(selected)),
                [r["id"] for r, _ in reversed(selected)],
            )
        if manual:
            from .manual_seat import render

            phase = None
            if debating:
                turn = task["debate"]["turns"].get(key)
                phase = turn["phase"] if turn else task["debate"]["phase"]
            text = render(
                self.s.db.get_room(room).name,
                {"id": member, "name": profile["name"]},
                sections,
                [] if independent else roster,
                debating=debating,
                phase=phase,
                handoff=self.manual_handoff_block(room, row),
            )
        else:
            text = "\n".join("[" + seg.kind + "] " + seg.text for seg in sections)
        record = {
            "roomId": room,
            "turnKey": key,
            "memberId": member,
            "at": utc_now_iso(),
            "segments": [s.public() for s in sections],
            "mode": (task or {}).get("mode") or src.get("mode", "direct"),
            "text": text,
            "charCount": len(text),
            "characters": len(text),
            "estimatedTokens": (len(text) + 3) // 4,
            "budgetTokens": budget // 4,
            "replacedRange": list(omitted) if not independent and omitted[0] is not None else None,
            "signature": signature,
        }
        for seg in record["segments"]:
            if seg["kind"] == "attachments":
                seg["attachmentIds"] = origin.get("attachmentIds", [])
            if seg["kind"] == "board":
                seg["focusItemId"] = board.focus_item_id
            if seg["kind"] == "compressed":
                seg["minuteIds"] = [n[2] for n in notes]
            seg["title"] = {
                "roleInstructions": "席位职责",
                "roster": "成员名单",
                "request": "本轮指令",
                "delivery": "圆桌指令",
                "workspace": "工作目录",
                "board": "看板焦点",
                "memory": "圆桌记忆",
                "publicMessages": "公开消息",
                "compressed": "前序消息与纪要",
                "attachments": "附件引用",
                "quote": "引用原文",
                "handoff": "交接结论",
                "call": "成员往来",
                "debate": "讨论简报",
                "workItem": "工作项",
                "approvedPlan": "已批准计划",
                "review": "审阅目标",
                "planGate": "只读计划",
                "forkSource": "分叉摘要",
            }.get(seg["kind"], seg["kind"])
        with self.s.transaction():
            self.s.save("turnContext", room, key, record)
        seen = max((m["seq"] for m in recent), default=cursor)
        if hidden:
            seen = max(cursor, min(seen, min(hidden) - 1))
        return text, seen

    def commit_context(self, room, member, key):
        record = self.s.obj("turnContext", room, key)
        if record:
            self.s.save("contextStamp", room, member, {"signature": record["signature"]})

    async def inject_idle(self, room):
        names = None
        for (rid, mid), (peer, _, _) in list(self.f.peers.items()):
            if (
                rid != room
                or mid == "scribe"
                or not hasattr(peer, "inject_public")
                or self.f.locks[rid, mid].locked()
            ):
                continue
            async with self.f.locks[rid, mid]:
                binding = self.s.binding(rid, mid)
                if not binding or binding["native"] != peer.sid:
                    continue
                rows = self.s.sql.execute(
                    """SELECT m.seq,m.payload,json_extract(root.payload,'$.meta.allowMemberCalls') AS allow_calls
                    FROM host_messages m LEFT JOIN host_messages root ON root.id=m.round_id
                    WHERE m.room=? AND m.removed=0 AND m.seq>?
                    AND NOT EXISTS (SELECT 1 FROM host_work w WHERE w.source=m.id AND w.state='queued')
                    ORDER BY m.seq LIMIT 16""",
                    (rid, binding["last_seen"]),
                ).fetchall()
                messages = []
                seen = binding["last_seen"]
                for r in rows:
                    if r["allow_calls"] == 0:
                        seen = r["seq"]
                        continue
                    m = json.loads(r["payload"])
                    if m["state"] == "streaming" or self.debate_hidden(room, mid, m):
                        break
                    seen = r["seq"]
                    if names is None:
                        names = public_authors(self.s.profiles.roster(room))
                    messages.append(
                        {"id": m["id"], "author": names.get(m["authorId"], "已离桌成员"), "excerpt": m.get("excerpt", "")}
                    )
                if messages:
                    try:
                        await peer.inject_public(messages)
                    except (RuntimeError, OSError, TimeoutError):
                        continue
                if seen > binding["last_seen"]:
                    with self.s.transaction():
                        self.s.sql.execute(
                            "UPDATE host_bindings SET last_seen=max(last_seen,?) WHERE room=? AND member=? AND native=?",
                            (seen, rid, mid, peer.sid),
                        )
