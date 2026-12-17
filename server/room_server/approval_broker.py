from __future__ import annotations

import asyncio

from .approval_rules import inspect_request, proposed_prefix, room_tool, roundtable_request
from .file_store import ApiError
from .models import utc_now_iso
from .storage import new_id


class ApprovalBroker:
    async def approve(self, row, action, params, options):
        room, member = row["room"], row["member"]
        # Read-only sessions may use their scoped roundtable tools but may not escalate OS permissions.
        if not self.f.writable(room, member):
            if (room, member) in self.f.run_workspaces:
                from .orchestrator.conductor import allowed as scoped_tools

                name = room_tool(params, {t["name"] for t in scoped_tools("member")})
            else:
                name = room_tool(params) or ""
            allowed = bool(name and member != "scribe" and action == "session/request_permission")
            decision = next(
                (o["id"] for o in options if o["kind"] == ("allowOnce" if allowed else "rejectOnce")), None
            )
            item_id = params.get("itemId") or params.get("toolCallId")
            with self.s.transaction():
                self.trace.step(
                    room,
                    row["reply"],
                    "approvals",
                    "policy",
                    item_id or str(action) + "/" + name,
                    "圆桌工具授权" if allowed else "只读权限检查",
                    "done" if allowed else "rejected",
                    attributes={
                        "action": action,
                        "mode": "roomPolicy",
                        "decision": decision or "cancelled",
                    },
                    parent=self.trace.step_id(room, row["reply"], "tool", item_id) if item_id else None,
                )
            return decision
        # 圆桌自带的工具（提交立场、读消息、发消息……）由宿主自己校验，不需要你逐个点允许。
        tool = roundtable_request(params) if action == "session/request_permission" else None
        allow = next((o["id"] for o in options if o["kind"] == "allowOnce"), None) if tool else None
        if allow is not None:
            item_id = params.get("itemId") or params.get("toolCallId")
            with self.s.transaction():
                self.trace.step(
                    room,
                    row["reply"],
                    "approvals",
                    "policy",
                    item_id or str(action) + "/" + tool,
                    "圆桌工具授权",
                    "done",
                    attributes={"action": action, "mode": "roomPolicy", "decision": allow, "tool": tool},
                    parent=self.trace.step_id(room, row["reply"], "tool", item_id) if item_id else None,
                )
            return allow
        info = inspect_request(action, params, self.f.workspace(room, member))
        policy, rule_id = self.rules.decide(room, member, info)
        # Some ACP clients still ask the host even when launched for full access.
        # Only apply the override to a peer actually launched under Ultra.
        entry = self.f.peers.get((room, member))
        launch = getattr(entry[0], "settings", {}) if entry else {}
        if launch.get("ultraMode") and launch.get("accessMode") == "danger-full-access":
            if rule_id is None:
                policy, rule_id = "allow", "host/ultra"
        elif policy == "allow" and self.s.obj("agentSettings", room, member, {}).get("permissionPreset") == "askFirst":
            policy = "ask"
        if policy in ("allow", "deny"):
            selected = next(
                (
                    o["id"]
                    for o in options
                    if o["kind"] == ("allowOnce" if policy == "allow" else "rejectOnce")
                ),
                None,
            )
            if selected is not None or policy == "deny":
                with self.s.transaction():
                    self.trace.step(
                        room,
                        row["reply"],
                        "approvals",
                        "policy",
                        new_id("decision"),
                        "审批规则决定",
                        "done" if policy == "allow" else "rejected",
                        attributes={"ruleId": rule_id, "decision": policy, "action": action},
                    )
                return selected
        changes = params.get("changes") or []
        detail = str(params.get("command") or params.get("title") or params.get("reason") or action)
        if changes:
            detail = "\n".join(str(c.get("path", "")) + "\n" + str(c.get("diff", "")) for c in changes)
        aid = new_id("approval")
        item = {
            "id": aid,
            "roomId": room,
            "memberId": member,
            "action": action,
            "detail": detail,
            "commandArgv": info["argv"],
            "changes": changes,
            "grantRoot": params.get("grantRoot"),
            "turnKey": row["reply"],
            "stepId": self.trace.step_id(room, row["reply"], "approval", aid),
            "toolItemId": params.get("itemId") or params.get("toolCallId"),
            "cwd": str(params.get("cwd") or self.f.workspace(room, member)["configuredCwd"]),
            "options": options,
            "risk": info["risk"],
            "suggestedRule": {"match": "commandPrefix", "prefix": info["prefix"], "decision": "allow"}
            if info["prefix"]
            else None,
            "createdAt": utc_now_iso(),
        }
        future = asyncio.get_running_loop().create_future()
        self.answers[aid] = (room, member, future)
        with self.s.transaction():
            parent = (
                self.trace.step_id(room, row["reply"], "tool", item["toolItemId"])
                if item["toolItemId"]
                else None
            )
            self.trace.step(
                room,
                row["reply"],
                "approvals",
                "approval",
                aid,
                "等待操作审批",
                "waiting",
                text=detail,
                attributes={"approvalId": aid, "action": action, "cwd": item["cwd"]},
                parent=parent,
            )
            if not self.s.sql.execute(
                "SELECT 1 FROM process_steps WHERE room=? AND run=? AND id=?",
                (room, row["reply"], item["stepId"]),
            ).fetchone():
                item["stepId"] = None
            self.s.save("approval", room, aid, item, "approval.requested")
            self.status(room, member, "awaitingApproval")
        try:
            return await future
        finally:
            saved = self.s.obj("approval", room, aid)
            if saved and not saved.get("resolvedOptionId"):
                self._resolve_record(room, saved, "expired")
            self.answers.pop(aid, None)

    def resolve(self, aid, choice, prefix=None):
        if aid not in self.answers:
            if self.s.sql.execute("SELECT 1 FROM approvals WHERE id=?", (aid,)).fetchone():
                raise ApiError(409, "approval_closed", "该审批已结束或原生连接已关闭")
            raise ApiError(404, "approval_not_found", "审批不存在")
        room, member, future = self.answers[aid]
        item = self.s.obj("approval", room, aid)
        if future.done() or choice not in [o["id"] for o in item["options"]]:
            raise ApiError(409, "approval_closed", "审批选项已失效")
        native = choice
        selected = next(o for o in item["options"] if o["id"] == choice)
        if selected["kind"] == "allowPrefix":
            original = selected["prefix"]
            chosen = prefix if prefix is not None else original
            info = inspect_request(
                item["action"],
                {"command": item.get("commandArgv") or item["detail"], "cwd": item["cwd"]},
                self.f.workspace(room, member),
            )
            if (
                not proposed_prefix({"proposedExecpolicyAmendment": chosen})
                or chosen[: len(original)] != original
                or info["argv"][: len(chosen)] != chosen
                or not info["simple"]
                or info["blocked"]
            ):
                raise ApiError(
                    400, "invalid_rule_prefix", "前缀必须是当前命令参数的已提议前缀或其更具体的形式"
                )
            rule = {"match": "commandPrefix", "prefix": chosen, "decision": "allow"}
            current = self.rules.get(room, member)
            with self.s.transaction():
                if not any(all(r.get(k) == v for k, v in rule.items()) for r in current["rules"]):
                    self.rules.put(room, member, [*current["rules"], rule], current["etag"])
                item["appliedPrefix"] = chosen
                self._resolve_record(room, item, choice)
            native = {"acceptWithExecpolicyAmendment": {"execpolicy_amendment": chosen}}
        else:
            if prefix is not None:
                raise ApiError(400, "invalid_rule_prefix", "该选项不接受前缀")
            self._resolve_record(room, item, choice)
        future.set_result(native)

    def _resolve_record(self, room, item, choice):
        with self.s.transaction():
            item["resolvedOptionId"] = choice
            if item.get("turnKey"):
                selected = next((o for o in item.get("options", []) if o["id"] == choice), {})
                result = (
                    "expired"
                    if choice == "expired"
                    else "done"
                    if selected.get("kind", "").startswith("allow")
                    else "rejected"
                )
                self.trace.step(
                    room,
                    item["turnKey"],
                    "approvals",
                    "approval",
                    item["id"],
                    "审批结果",
                    result,
                    attributes={"decision": choice},
                )
            self.s.save("approval", room, item["id"], item)
            orch = getattr(self, "orchestrator", None)
            link = orch.linked(room, item["turnKey"]) if orch and item.get("turnKey") else None
            if link:
                run, _ = link
                for pending in run["userItems"]:
                    if not pending["resolved"] and pending["metadata"].get("approvalId") == item["id"]:
                        pending.update(resolved=True, resolvedAt=utc_now_iso(), answer=choice)
                        orch.wake(run, "原生审批已处理")
                        orch.save(run)
                        break
            self.s.event(
                "approval.resolved",
                room,
                {
                    "roomId": room,
                    "approvalId": item["id"],
                    "optionId": choice,
                    "turnKey": item.get("turnKey"),
                    "stepId": item.get("stepId"),
                },
            )

    def expire(self, key):
        self.questions.expire(key)
        for aid, (room, member, future) in list(self.answers.items()):
            if (room, member) == key and not future.done():
                self._resolve_record(room, self.s.obj("approval", room, aid), "expired")
                future.set_result(None)
