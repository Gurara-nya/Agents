"""Durable actions and supervision for a single orchestration run."""

import asyncio
import json
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path

from ..approval_rules import argv, inspect_request
from ..file_store import ApiError
from ..models import utc_now_iso
from ..storage import new_id
from .checks import OBSERVE_QUERIES
from .store import FINISHED, dump


def age(timestamp):
    return (datetime.now(timezone.utc) - datetime.fromisoformat(timestamp)).total_seconds() / 60


def unsettled(task):
    return bool(
        task.get("_cancelPending")
        or task["state"] == "working"
        or task["state"] == "uncertain"
        and not task.get("_reconciled")
    )


class Operations:
    def completed(self, room, key, state):
        from .engine import spec_for

        linked = self.linked(room, key)
        if not linked:
            return
        r, t = linked
        if t.pop("_cancelPending", False):
            if state != "uncertain":
                state = "cancelled"
        elif t["state"] != "working":
            return
        if "discussion" in t:
            return self.finish_aux(r, t, key, state)
        spec = spec_for(r, t["taskId"])
        report = t["report"]
        if t.get("worktree"):
            from ..worktrees import git

            tree = t["worktree"]
            try:
                self.h.f.worktrees.verify(self.trees.root(r), Path(tree["worktreeRoot"]), tree["branch"])
                tree.update(
                    headCommit=git(tree["worktreeRoot"], "rev-parse", "HEAD"),
                    dirty=bool(git(tree["worktreeRoot"], "status", "--porcelain")),
                )
            except (OSError, ValueError, ApiError):
                state = "uncertain"
        final = {"cancelled": "skipped", "uncertain": "uncertain", "failed": "failed"}.get(state)
        if not final:
            final = report["status"] if report and report["status"] != "progress" else "blocked"
        if report and final == "done":
            warnings = []
            if spec["kind"] == "implement":
                evidence = self.h.q.trace.files.evidence(room, key)
                if not any(x["changed"] for x in evidence["items"]) and not any(
                    self.s.obj("artifact", room, p + key) for p in ("patch_", "worktree_")
                ):
                    warnings.append("未找到此回合的修改证据")
            if spec["kind"] == "test":
                checks = [v for v in r["checks"] if v["iteration"] == t["iteration"]]
                commands = [
                    json.loads(row[0])
                    for row in self.sql.execute(
                        "SELECT attributes FROM process_steps WHERE room=? AND run=? AND state='done' AND json_type(attributes,'$.exitCode')='integer'",
                        (room, key),
                    )
                ]
                candidate = next(
                    (c for c in r["checkCandidates"] if c["id"] == spec["acceptanceCheckId"]), None
                )
                if candidate:
                    args, path = candidate["argv"], candidate["workspace"]
                    commands = [
                        v for v in commands if argv(v.get("command")) == args and v.get("cwd") == path
                    ]
                    checks = [
                        v
                        for v in checks
                        if v["argv"] == args
                        and r.get("_checkWorkspaces", {}).get(v["id"], v["workspace"]) == path
                    ]
                if (
                    report.get("failures") is None
                    or report.get("total") is None
                    or (
                        report.get("failures") == 0
                        and not (
                            checks[-1]["passed"] if checks else any(v.get("exitCode") == 0 for v in commands)
                        )
                    )
                ):
                    warnings.append("测试报告缺少对应的成功执行记录")
            if spec["kind"] == "review" and type(report.get("approved")) is not bool:
                warnings.append("缺少审阅结论")
            report.update(evidenceWarnings=warnings, evidenceStatus="warning" if warnings else "verified")
            it = next(i for i in r["iterations"] if i["iteration"] == t["iteration"])
            if spec["kind"] == "test":
                current = {x["taskId"]: x for x in r["tasks"] if x["iteration"] == t["iteration"]}
                tests = [
                    x["report"]
                    for x in current.values()
                    if (x.get("report") or {}).get("status") == "done"
                    and any(p["id"] == x["taskId"] and p["kind"] == "test" for p in r["plan"]["tasks"])
                ]
                failures = sum(v.get("failures", 0) for v in tests)
                total = sum(v.get("total", 0) for v in tests)
                it.update(testsFailed=failures, testsTotal=total, testsPassed=max(0, total - failures))
            if spec["kind"] == "review":
                it.update(
                    reviewerId=t["ownerId"], approved=report.get("approved"), reviewSummary=report["summary"]
                )
        t.update(state=final, finishedAt=utc_now_iso())
        if final != "uncertain":
            self.release(r, t)
        if final in ("uncertain", "failed", "blocked") and r["state"] not in FINISHED:
            self.item(
                r,
                "task_escalated",
                "任务需要核对：" + t["taskId"],
                metadata={"taskId": t["taskId"], "attempt": t["attempt"]},
            )
        for cp in r["plan"]["checkpoints"]:
            if cp["after"] == t["taskId"] and final == "done":
                self.item(r, "checkpoint", "检查点：" + t["taskId"], blocking=cp["action"] == "askUser")
        self.board(r, t)
        self.drain_mail(r)
        verdict = (
            final != "done"
            or spec["kind"] in ("test", "review")
            or not any(x["state"] in ("planned", "waiting_member", "working") for x in r["tasks"])
        )
        self.wake(r, "任务回合结束：" + t["taskId"], "planning" if verdict else "routine")
        self.log(r, "report", final, taskId=t["taskId"])
        self.save(r)
        for (rid,) in self.sql.execute(
            """SELECT DISTINCT run_id FROM orchestrator_task_runs WHERE room=?
                            AND owner=? AND state='waiting_member' AND run_id!=?""",
            (room, t["ownerId"], r["id"]),
        ):
            self.wake(self.get(room, rid), "成员已释放")

    def release(self, r, t):
        self.sql.execute(
            "DELETE FROM orchestrator_member_locks WHERE run_id=? AND task_id=? AND iteration=? AND attempt=?",
            (r["id"], t["taskId"], t["iteration"], t["attempt"]),
        )
        self.sql.execute(
            "DELETE FROM orchestrator_desktop_lock WHERE run_id=? AND task_id=?", (r["id"], t["taskId"])
        )
        self.sql.execute(
            "DELETE FROM orchestrator_scopes WHERE room=? AND turn_key=?", (r["roomId"], t["turnKey"])
        )

    async def reconcile_turn(self, row):
        """Inspect the exact native turn without reconnecting a writer or resending input."""
        room, turn = row["room"], row["reply"]
        receipt = self.s.obj("runNative", room, turn)
        if not receipt or receipt["vendor"] != "openai" or not row["native_turn"]:
            return False
        reader = self.h.f.factory("openai", self.h.f.root)
        try:
            await reader.start()
            state = await reader.recorded_status(receipt["thread"], row["native_turn"])
            if state in ("failed", "interrupted"):
                self.h.q._failed(
                    row, "cancelled" if state == "interrupted" else "failed", "原生运行时已确认终态"
                )
                return True
            marker = f"[Agents delivery {row['id']} / {turn}]"
            answer = await reader.completed_answer(receipt["thread"], row["native_turn"], marker)
            if answer:
                key = (room, row["member"])
                self.h.f.run_workspaces[key] = receipt["workspace"]
                try:
                    await self.h.q.record_worktree_diff(row)
                    await self.h.q.finish(row, answer, 0, receipt["model"])
                finally:
                    self.h.f.run_workspaces.pop(key, None)
                return True
        except (RuntimeError, ConnectionError, TimeoutError, ValueError, OSError):
            return False
        finally:
            await reader.close()
        return False

    def recover(self):
        with self.s.transaction():
            self.sql.execute("UPDATE orchestrator_sessions SET token_hash=NULL")
            self.sql.execute("DELETE FROM orchestrator_scopes")
            for row in self.sql.execute(
                "SELECT * FROM orchestrator_check_jobs WHERE state='executing'"
            ).fetchall():
                r = self.get(row["room"], row["run_id"])
                self.sql.execute(
                    "UPDATE orchestrator_check_jobs SET state='uncertain' WHERE id=?", (row["id"],)
                )
                self.item(
                    r, "task_escalated", "检查结果待核对：" + row["argv"], metadata={"checkJobId": row["id"]}
                )
                self.save(r)
            for row in self.sql.execute("""SELECT w.room,w.reply,w.state FROM host_work w JOIN orchestrator_turn_links l
                    ON w.room=l.room AND w.reply=l.turn_key WHERE w.state IN ('done','failed','uncertain','cancelled')""").fetchall():
                self.completed(*row)
            for room, rid in self.sql.execute(
                "SELECT room,id FROM orchestrator_runs WHERE state NOT IN ('done','stopped','failed')"
            ).fetchall():
                r = self.get(room, rid)
                try:
                    self.trees.reconcile(r)
                except (ValueError, OSError, ApiError) as exc:
                    self.item(r, "worktree_conflict", "恢复时需核对工作树：" + str(exc))
                self.save(r)
                self.wake(r, "宿主已恢复，请核对在途回合与工作树", "planning")

    def action(self, r, tid, b):
        from .engine import require, task_for

        t = task_for(r, tid)
        require(
            r["state"] not in FINISHED or t["state"] == "uncertain" and b["action"] == "skip", "运行已结束"
        )
        require(
            t["iteration"] == b["iteration"] and t["attempt"] == b.get("attempt", t["attempt"]),
            "任务尝试已变化",
            "stale_task_attempt",
        )
        op = b["action"]
        require(not t.get("_cancelPending"), "正在取消此执行尝试")
        if op in ("skip", "retry", "cancel"):
            for item in r["userItems"]:
                if (
                    item["kind"] == "task_escalated"
                    and not item["resolved"]
                    and item["metadata"].get("taskId") == tid
                ):
                    item.update(resolved=True, resolvedAt=utc_now_iso(), answer=op)
            if r["state"] == "waiting_user" and not any(
                i["blocking"] and not i["resolved"] for i in r["userItems"]
            ):
                r["state"] = "running"
        if op == "retry":
            require(t["state"] in ("blocked", "uncertain", "failed", "skipped"), "当前无法重试")
            self.release(r, t)
            t["_reconciled"] = True
            t = {
                "_cancelPending": False,
                **t,
                "attempt": t["attempt"] + 1,
                "state": "planned",
                "turnKey": None,
                "report": None,
                "finishedAt": None,
                "startedAt": None,
                "lastActivityAt": None,
                "nudges": 0,
                "lastNudgeAt": None,
                "stallFlagged": False,
            }
            t.pop("_reconciled", None)
            r["tasks"].append(t)
        elif op in ("cancel", "skip"):
            if t["state"] == "working":
                require(op == "cancel", "请取消在途任务")
                t.update(state="blocked", _cancelPending=True)
                self.cancel_later(r, t)
            else:
                self.release(r, t)
                t.update(state="skipped", finishedAt=utc_now_iso())
        elif op == "reassign":
            if not b.get("ownerId"):
                raise ApiError(400, "invalid_request", "需要新负责人 ownerId")
            require(t["state"] in ("planned", "waiting_member"), "只能重新分配待执行任务")
            self.patch(
                r,
                [{"op": "set", "path": "tasks." + tid + ".owner", "value": b["ownerId"]}],
                "user",
                "重新分配",
            )
        elif op == "nudge":
            self.nudge(r, t, b.get("instruction") or "请报告进展")
        else:
            raise ApiError(400, "invalid_request", "未知任务动作")
        self.board(r, t)
        self.wake(r, "设备更新任务 " + tid)
        return t

    def cancel_later(self, r, t):
        queue = self.h.q
        self.s.db.after_commit(
            lambda: self.conductor.background(queue.cancel(r["roomId"], t["ownerId"], t["turnKey"]))
        )

    def nudge(self, r, t, text):
        from .engine import require

        require(t["state"] == "working", "任务尚未开始")
        t.update(lastNudgeAt=utc_now_iso(), nudges=t["nudges"] + 1, stallFlagged=False)
        room, member, key = r["roomId"], t["ownerId"], t["turnKey"]
        message = self.s.post(
            room,
            "system",
            text,
            [member],
            reply_to=r["rootMessageId"],
            round_source=r["rootMessageId"],
            meta={"type": "orchestrator.followUp", "runId": r["id"], "turnKey": key},
        )
        if self.s.profiles.profile(member)["vendor"] == "openai":
            self.s.db.after_commit(
                lambda: self.conductor.background(self.conductor.steer(room, member, key, text))
            )
        else:
            self.notify_member(r, member, text, wake=True, source=message["id"])

    def tick(self):
        with self.s.transaction():
            for timer in self.sql.execute(
                "SELECT * FROM orchestrator_timers WHERE fired=0 AND due_at<=?", (time.time(),)
            ).fetchall():
                row = self.sql.execute(
                    "SELECT room FROM orchestrator_runs WHERE id=?", (timer["run_id"],)
                ).fetchone()
                self.sql.execute("UPDATE orchestrator_timers SET fired=1 WHERE id=?", (timer["id"],))
                self.wake(self.get(row[0], timer["run_id"]), timer["note"])
            for (raw,) in self.sql.execute(
                "SELECT payload FROM orchestrator_runs WHERE state='running'"
            ).fetchall():
                r = json.loads(raw)
                pending = len(r.get("_mail", []))
                self.drain_mail(r)
                changed = pending != len(r.get("_mail", []))
                waiting = [t for t in r["tasks"] if t["state"] == "waiting_member"]
                if (
                    waiting
                    and not self.sql.execute(
                        "SELECT 1 FROM orchestrator_wakes WHERE run_id=?", (r["id"],)
                    ).fetchone()
                ):
                    free = any(
                        not self.sql.execute(
                            "SELECT 1 FROM host_work WHERE room=? AND member=? AND state IN ('queued','preparing','working')",
                            (r["roomId"], t["ownerId"]),
                        ).fetchone()
                        for t in waiting
                    )
                    if free:
                        self.wake(r, "等待资源的任务可重新仲裁")
                if age(r["createdAt"]) >= r["budget"]["maxMinutes"]:
                    self.item(r, "budget_exhausted", "运行时间已耗尽")
                    changed = True
                policy = r["plan"]["supervision"]
                for t in r["tasks"]:
                    if t["state"] != "working":
                        continue
                    activity = self.sql.execute(
                        "SELECT max(updated) FROM process_steps WHERE room=? AND run=?",
                        (r["roomId"], t["turnKey"]),
                    ).fetchone()[0]
                    if activity and activity > t["lastActivityAt"]:
                        t["lastActivityAt"] = activity
                        t["stallFlagged"] = False
                        changed = True
                    approvals = [
                        a
                        for a in self.s.objects("approval", r["roomId"])
                        if a.get("memberId") == t["ownerId"] and not a.get("resolvedOptionId")
                    ]
                    if approvals:
                        a = approvals[-1]
                        if (
                            age(a["createdAt"])
                            >= self.settings(r["roomId"])["effective"]["approvalWaitWarnMinutes"]
                        ):
                            self.item(
                                r,
                                "approval_waiting",
                                "原生审批等待中：" + t["taskId"],
                                False,
                                {"approvalId": a["id"]},
                            )
                            changed = True
                        continue
                    if (
                        age(t["lastActivityAt"]) < policy["stallMinutes"]
                        or t["lastNudgeAt"]
                        and age(t["lastNudgeAt"]) < policy["followUpMinutes"]
                    ):
                        continue
                    t["stallFlagged"] = True
                    if t["nudges"] >= policy["maxNudges"]:
                        self.item(r, "task_escalated", "任务长时间无进展：" + t["taskId"])
                    else:
                        t["stallFlagged"] = True
                        self.nudge(r, t, "请汇报进展与阻塞")
                    changed = True
                if changed:
                    self.wake(r, "监管检查")
                    self.save(r)

    def lifecycle(self, r, op, b):
        from .engine import require

        state = r["state"]
        if op == "confirm":
            self.confirm(r, b)
        elif op == "pause":
            require(state in ("running", "waiting_user"), "当前无法暂停")
            r["_pausedFrom"] = state
            r["state"] = "paused"
        elif op == "resume":
            require(state == "paused", "当前无法恢复")
            r["state"] = (
                "waiting_user"
                if any(i["blocking"] and not i["resolved"] for i in r["userItems"])
                else ("running" if r["plan"] else "compiling")
            )
            self.wake(r, "用户继续运行")
        elif op == "stop":
            require(state not in FINISHED, "运行已经结束")
            if state == "compiling" or (state == "draft" and r["id"] in self.conductor.active):
                self.compile_interrupted(r, b.get("reason") or "用户已取消编译")
                self.conductor.stop_after_commit(r["id"])
                return
            r["state"] = "stopped"
            self.sql.execute("DELETE FROM orchestrator_wakes WHERE run_id=?", (r["id"],))
            self.sql.execute("UPDATE orchestrator_sessions SET token_hash=NULL WHERE run_id=?", (r["id"],))
            for t in [*r["tasks"], *r.get("_aux", [])]:
                if t["state"] == "working":
                    work = self.sql.execute(
                        "SELECT state FROM host_work WHERE room=? AND reply=?", (r["roomId"], t["turnKey"])
                    ).fetchone()
                    if b.get("cancelActiveTurns", True) or work and work[0] == "queued":
                        self.cancel_later(r, t)
                if t["state"] in ("planned", "waiting_member"):
                    t.update(state="skipped", finishedAt=utc_now_iso())
                    self.board(r, t)
            for i in r["userItems"]:
                if not i["resolved"]:
                    i.update(resolved=True, answer="stopped", resolvedAt=utc_now_iso())
            self.conductor.stop_after_commit(r["id"])
        self.log(r, "user_action", op, actor="user")

    def answer(self, r, b):
        from .engine import require

        i = next((x for x in r["userItems"] if x["id"] == b["userItemId"]), None)
        if not i:
            raise ApiError(404, "not_found", "待办不存在")
        require(
            not i["resolved"] and (r["state"] not in FINISHED or i["kind"] == "habit_suggestion"),
            "待办已结束",
        )
        if i["kind"] == "habit_suggestion":
            self.h.orchestrator.resolve_suggestion(
                i["metadata"]["suggestionId"], {"decision": "accept" if b.get("approve") else "dismiss"}
            )
            i.update(
                resolved=True,
                answer="accepted" if b.get("approve") else "dismissed",
                resolvedAt=utc_now_iso(),
            )
            return i
        require(i["kind"] != "plan_confirm", "请使用 confirm 接口确认计划")
        meta = i["metadata"]
        if i["kind"] == "approval_waiting" and b.get("approve") and "argv" in meta:
            self.grant(r, meta["argv"], meta["workspace"])
        if i["kind"] == "plan_proposal" and b.get("approve"):
            require(r["planVersion"] == meta["version"], "提案基线已变化")
            self.patch(r, meta["ops"], "user", "批准提案")
        if i["kind"] == "budget_exhausted":
            r["budget"]["warningIssued"] = False
            for name, key in (("extendTurns", "maxTurns"), ("extendMinutes", "maxMinutes")):
                r["budget"][key] += b.get(name, 0)
        if i["kind"] == "iteration_exhausted":
            r["maxIterations"] += b.get("extendIterations", 0)
        if i["kind"] in ("question", "checkpoint") and b.get("approve"):
            r["_userApproval"] = r["iteration"]
        i.update(
            resolved=True,
            answer=b.get("text", b.get("option", str(b.get("approve", "")))),
            resolvedAt=utc_now_iso(),
        )
        if r["state"] == "waiting_user" and not any(
            x["blocking"] and not x["resolved"] for x in r["userItems"]
        ):
            r["state"] = "running"
        if meta.get("checkJobId") and i["kind"] == "task_escalated":
            self.sql.execute(
                "UPDATE orchestrator_check_jobs SET state='reconciled' WHERE id=? AND run_id=?",
                (meta["checkJobId"], r["id"]),
            )
        if "turnKey" in meta and i["kind"] == "task_escalated" and b.get("approve"):
            aux = next(
                (
                    t
                    for t in r.get("_aux", [])
                    if t["turnKey"] == meta["turnKey"] and t["state"] == "uncertain"
                ),
                None,
            )
            if aux:
                aux["state"] = "skipped"
                self.release(r, aux)
        self.wake(r, "用户裁决：" + i["answer"], "planning")
        return i

    def integrate(self, r, b):
        from .engine import require

        require(
            not any(unsettled(t) and t.get("_writePath") for t in r["tasks"]),
            "仍有未核对的写任务",
        )
        result = self.trees.combine(r, b["action"], b.get("target", "integration"), b.get("memberId"))
        for v in result["results"]:
            for t in r["tasks"]:
                if t.get("worktree") and t["ownerId"] == v["memberId"]:
                    t["worktree"].update(
                        mergeState=v["state"] if v["state"] in ("conflict", "clean", "merged") else "none",
                        dirty=v["dirty"],
                        conflicts=v["conflicts"],
                    )
            if not v["ok"]:
                item = self.item(r, "worktree_conflict", "工作树需要处理：" + v["memberId"], metadata=v)
                self.s.event(
                    "run.worktree.conflict",
                    r["roomId"],
                    {
                        "roomId": r["roomId"],
                        "runId": r["id"],
                        "revision": r["revision"] + 1,
                        "memberId": v["memberId"],
                        "branch": v["branch"],
                        "conflicts": v["conflicts"],
                        "userItem": item,
                    },
                )
        if any(not v["ok"] for v in result["results"]):
            r["integration"].update(
                state="conflict", conflicts=[p for v in result["results"] for p in v["conflicts"]]
            )
        elif b["action"] == "merge" and not b.get("memberId"):
            r["integration"].update(
                state="published" if result["target"] == "workspace" else "clean",
                commit=result["integrationCommit"],
                branch=f"agents/{r['roomId']}/integrations/{r['id']}",
                conflicts=[],
            )
        if b["action"] == "merge" and result["results"] and all(v["ok"] for v in result["results"]):
            members = {v["memberId"] for v in result["results"]}
            for item in r["userItems"]:
                if (
                    not item["resolved"]
                    and item["kind"] == "worktree_conflict"
                    and item["metadata"].get("memberId") in members
                ):
                    item.update(resolved=True, resolvedAt=utc_now_iso(), answer="merged")
            if r["state"] == "waiting_user" and not any(
                i["blocking"] and not i["resolved"] for i in r["userItems"]
            ):
                r["state"] = "running"
                self.wake(r, "工作树已集成")
        return result

    def member_tool(self, r, t, name, a):
        from .engine import require

        require(t["state"] == "working" and r["state"] not in FINISHED, "任务凭证过期")
        t["lastActivityAt"] = utc_now_iso()
        if name == "task_report":
            require("discussion" not in t, "辅助回合没有任务报告权限")
            require(a["task"] == t["taskId"], "报告不属于当前任务")
            if (
                any(a.get(k, 0) < 0 for k in ("failures", "total"))
                or "failures" in a
                and "total" in a
                and a["failures"] > a["total"]
            ):
                raise ApiError(400, "invalid_request", "测试计数不一致")
            t["report"] = {
                "artifacts": [],
                "risks": [],
                "needs": [],
                **a,
                "at": utc_now_iso(),
                "evidenceStatus": "unverified",
                "evidenceWarnings": [],
            }
            self.wake(r, "成员报告：" + a["summary"])
        elif name == "ask_conductor":
            self.wake(r, t["ownerId"] + "：" + a["question"])
        else:
            recipients, unknown = self.s.profiles.names(r["roomId"]).many(a["to"])
            require(not unknown, "交流收件人未找到或有重名")
            require(bool(recipients) and t["ownerId"] not in recipients, "交流收件人无效")
            for m in recipients:
                ch = next(
                    (
                        c
                        for c in [*r["channels"], *r["discussions"]]
                        if {m, t["ownerId"]} <= set(c["members"]) and c.get("state", "active") == "active"
                    ),
                    None,
                )
                require(ch is not None, "未授权此交流渠道")
                count = ch.get("usedMessages", 0)
                limit = ch.get("effectiveLimit", ch.get("roundsLimit"))
                require(count < limit * len(ch["members"]), "交流轮次已用尽")
                ch["usedMessages"] = count + 1
                ch["usedRounds"] = (count + len(ch["members"])) // len(ch["members"])
                if "unreadByMember" in ch:
                    ch["unreadByMember"][m] += 1
                elif ch["usedMessages"] == limit * len(ch["members"]):
                    ch.update(state="done", summary=a["body"])
            message = self.s.post(
                r["roomId"],
                t["ownerId"],
                a["body"],
                recipients,
                round_source=r["rootMessageId"],
                meta={"runId": r["id"]},
            )
            for m in recipients:
                self.notify_member(r, m, a["body"], wake=True, source=message["id"])
            self.wake(r, "收到同伴消息：" + a["body"])
        return {"accepted": True}

    def tool(self, r, name, a):
        from .engine import require, task_for

        room = r["roomId"]
        if name == "propose_plan":
            require(r["state"] in ("compiling", "draft"), "编译阶段已结束")
            self.adopt(r, a["plan"], "conductor", "安排卡")
            return {"planVersion": r["planVersion"]}
        require(r["state"] not in FINISHED, "运行已结束")
        if name == "update_plan":
            try:
                self.patch(r, a["ops"], "conductor", a["reason"])
            except PermissionError:
                return self.item(
                    r, "plan_proposal", a["reason"], metadata={"ops": a["ops"], "version": r["planVersion"]}
                )
        elif name == "assign":
            return self.assign(r, a["task"], a.get("instruction", ""))
        elif name == "ask_user":
            return self.item(r, "question", a["question"], a.get("blocking", True), options=a.get("options"))
        elif name == "set_timer":
            self.sql.execute(
                "INSERT INTO orchestrator_timers VALUES(?,?,?,?,0)",
                (new_id("timer"), r["id"], time.time() + 60 * a["minutes"], a["note"]),
            )
        elif name == "note":
            r["notes"].append({"id": new_id("note"), "at": utc_now_iso(), "text": a["text"]})
        elif name == "report_to_user":
            if a.get("level") == "warning" or time.time() - r.get("_lastReport", 0) >= 600:
                self.s.post(
                    room,
                    "system",
                    a["text"],
                    round_source=r["rootMessageId"],
                    kind="event",
                    meta={"runId": r["id"]},
                )
                r["_lastReport"] = time.time()
        elif name in ("message", "request_report"):
            targets, unknown = self.s.profiles.names(room).many(a.get("to") or [a.get("member")])
            require(not unknown and "user" not in targets, "成员不在本桌或有重名")
            text = a.get("text") or a.get("about") or "请报告进展"
            for m in targets:
                require(
                    any(p["owner"] == m for p in r["plan"]["tasks"])
                    or any(p["member"] == m for p in r["plan"]["roles"]),
                    "成员未加入此运行",
                )
                t = next((t for t in r["tasks"] if t["state"] == "working" and t["ownerId"] == m), None)
                if t and (a.get("kind") == "followUp" or name == "request_report"):
                    self.nudge(r, t, text)
                elif (
                    t
                    and self.s.profiles.profile(m)["vendor"] == "openai"
                    and self.sql.execute(
                        "SELECT 1 FROM host_work WHERE reply=? AND state='working' AND native_turn IS NOT NULL",
                        (t["turnKey"],),
                    ).fetchone()
                ):
                    self.notify_member(r, m, text, wake=False)
                    self.s.db.after_commit(
                        lambda m=m, key=t["turnKey"]: self.conductor.background(
                            self.conductor.steer(room, m, key, text)
                        )
                    )
                else:
                    self.notify_member(r, m, text, wake=a.get("wake", False) or name == "request_report")
        elif name == "open_discussion":
            people, unknown = self.s.profiles.names(room).many(a["members"])
            require(not unknown, "讨论成员未找到或有重名")
            participants = {p["owner"] for p in r["plan"]["tasks"]} | {
                p["member"] for p in r["plan"]["roles"]
            }
            require(len(people) >= 2 and set(people) <= participants, "讨论成员无效")
            limit = a["rounds"] or self.settings(room)["effective"]["unlimitedChannelSafetyCap"]
            require(limit > 0, "讨论轮次无效")
            r["discussions"].append(
                {
                    "id": new_id("disc"),
                    "topic": a["topic"],
                    "members": people,
                    "roundsLimit": limit,
                    "usedRounds": 0,
                    "state": "active",
                    "summary": None,
                }
            )
            self.notify_member(r, people[0], a["topic"], wake=True, discussion=r["discussions"][-1]["id"])
        elif name == "mark_done":
            require(
                any(x["id"] == a["condition"] and x["kind"] == "custom" for x in r["plan"]["doneWhen"])
                and bool(a["evidence"].strip()),
                "需要自定义标准及证据",
            )
            r.setdefault("_evidence", {})[a["condition"]] = a["evidence"]
        elif name == "start_iteration":
            require(
                r["state"] == "running" and r["plan"]["cycle"] and not any(unsettled(t) for t in r["tasks"]),
                "当前不可开始迭代",
            )
            if r["iteration"] >= r["maxIterations"]:
                if r["plan"]["cycle"]["onExhausted"] == "stop":
                    self.lifecycle(r, "stop", {})
                    return {"state": "stopped"}
                return self.item(r, "iteration_exhausted", "已到迭代上限，是否继续？")
            for task in r["tasks"]:
                if task["state"] in ("planned", "waiting_member"):
                    task["state"] = "skipped"
                    self.board(r, task)
            r["iterations"][-1]["finishedAt"] = utc_now_iso()
            r["iteration"] += 1
            for c in r["channels"]:
                if c["scope"] == "perIteration":
                    c.update(usedMessages=0, usedRounds=0, unreadByMember=dict.fromkeys(c["members"], 0))
            self.materialize(r)
            self.start_record(r)
        elif name == "finish":
            require(
                r["state"] == "running" and not any(unsettled(t) for t in r["tasks"]),
                "存在未核对任务",
            )
            if not a.get("force"):
                require(
                    all(
                        t["state"] in ("done", "skipped") for t in r["tasks"] if t == task_for(r, t["taskId"])
                    ),
                    "任务未全部完成",
                )
                for c in r["plan"]["doneWhen"]:
                    it = r["iterations"][-1]
                    done = {
                        "custom": c["id"] in r.get("_evidence", {}),
                        "testsPass": it["testsTotal"] > 0 and it["testsFailed"] == 0,
                        "approvedBy": it["approved"] and it["reviewerId"] == c["member"],
                        "userApproves": r.get("_userApproval") == r["iteration"],
                    }
                    require(done[c["kind"]], "完成条件未满足：" + c["id"])
                    if c["kind"] == "testsPass":
                        require(
                            not any(
                                x["iteration"] == r["iteration"]
                                and (x.get("report") or {}).get("evidenceWarnings")
                                for x in r["tasks"]
                            )
                            or any(
                                check["passed"] and check["iteration"] == r["iteration"]
                                for check in r["checks"]
                            ),
                            "测试证据需复核",
                        )
            require(
                not any(t["state"] in ("working", "uncertain") for t in r.get("_aux", [])), "辅助回合尚未结束"
            )
            r.update(state="done", summary=a["summary"])
            self.s.post(
                room,
                "system",
                a["summary"],
                round_source=r["rootMessageId"],
                kind="event",
                meta={"type": "orchestrator.finished", "runId": r["id"]},
            )
            roles = r["plan"]["roles"]
            if roles:
                text = "；".join(role["member"] + "：" + role["responsibility"] for role in roles)
                v = {
                    "id": new_id("habit"),
                    "runId": r["id"],
                    "roomId": room,
                    "scope": "room",
                    "proposedText": text,
                    "reason": "本次运行的实际分工",
                    "state": "pending",
                    "createdAt": utc_now_iso(),
                }
                self.sql.execute(
                    "INSERT INTO orchestrator_habit_suggestions VALUES(?,?,?,?,?)",
                    (v["id"], r["id"], room, "pending", dump(v)),
                )
                self.item(r, "habit_suggestion", "保存本次分工习惯？", False, {"suggestionId": v["id"]})
            r["iterations"][-1]["finishedAt"] = utc_now_iso()
        elif name != "wait":
            raise ApiError(400, "invalid_request", "未知指挥工具")
        return {"accepted": True}

    async def check(self, room, rid, a):
        from .engine import require, workspace

        r = self.get(room, rid)
        require(r["state"] == "running", "当前无法执行检查")
        args = argv(a["command"])
        command = subprocess.list2cmdline(args) if isinstance(a["command"], list) else a["command"]
        root = self.trees.root(r)
        cwd = workspace(root, a.get("workspace"))
        info = inspect_request(
            "gate", {"command": args, "cwd": str(cwd)}, {"configuredCwd": str(cwd), "projectRoot": str(root)}
        )
        seat = self.sql.execute(
            "SELECT id FROM member_profiles WHERE builtin=1 AND id IN ('orchestrator','@orchestrator')"
        ).fetchone()[0]
        decision, _ = self.h.q.rules.decide(room, seat, info)
        require(info["simple"] and decision != "deny", "审批规则禁止此命令")
        granted = any(g["argv"] == args and g["workspace"] == str(cwd) for g in r["approvedCheckGrants"])
        if r["observeOnly"]:
            # Fixed native Git query with no hooks, pagers, optional index writes or user-supplied options.
            require(args in OBSERVE_QUERIES, "观察运行仅可执行受限的只读 Git 查询", "readonly_unsupported")
        if not granted and decision != "allow":
            with self.s.transaction():
                item = self.item(
                    r,
                    "approval_waiting",
                    "批准检查：" + command,
                    metadata={"argv": args, "workspace": str(cwd)},
                )
                self.save(r)
                return {"pendingApproval": item["id"]}
        actual = cwd
        if r["integration"]["commit"]:
            actual = workspace(
                self.trees.checkout(r, "check", r["integration"]["commit"]), cwd.relative_to(root)
            )
        job = new_id("checkjob")
        with self.s.transaction():
            already = self.sql.execute(
                "SELECT id FROM orchestrator_check_jobs WHERE run_id=? AND iteration=? AND argv=? AND workspace=? AND state IN ('executing','uncertain')",
                (rid, r["iteration"], dump(args), str(actual)),
            ).fetchone()
            require(not already, "之前的检查仍在执行或待核对")
            self.sql.execute(
                "INSERT INTO orchestrator_check_jobs VALUES(?,?,?,?,?,?,'executing')",
                (job, rid, room, r["iteration"], dump(args), str(actual)),
            )
        if r["observeOnly"]:
            from ..worktrees import git

            code, output = git(actual, *args[1:], check=False)
            output = output[-2000:]
        else:
            try:
                code, output = await self.h.work_items.run_gate(args, str(actual))
            except asyncio.CancelledError:
                with self.s.transaction():
                    self.sql.execute(
                        "UPDATE orchestrator_check_jobs SET state='uncertain' WHERE id=?", (job,)
                    )
                    current = self.get(room, rid)
                    if current["state"] not in FINISHED:
                        self.item(
                            current,
                            "task_escalated",
                            "检查已中断，请核对执行结果",
                            metadata={"checkJobId": job},
                        )
                    self.save(current)
                raise
            except OSError as exc:
                code, output = 127, str(exc)[:2000]
        with self.s.transaction():
            current = self.get(room, rid)
            check = {
                "id": new_id("chk"),
                "iteration": r["iteration"],
                "argv": args,
                "command": command,
                "workspace": str(actual),
                "preApproved": granted,
                "exitCode": code,
                "passed": code == 0,
                "summary": output[-300:],
                "outputExcerpt": output,
                "at": utc_now_iso(),
            }
            self.sql.execute("UPDATE orchestrator_check_jobs SET state='done' WHERE id=?", (job,))
            from ..write_receipts import checkpoint

            checkpoint(self.s.db, "run_check", check)
            current.setdefault("_checkWorkspaces", {})[check["id"]] = str(cwd)
            current["checks"].append(check)
            self.log(current, "check", command)
            self.save(current)
            return check
