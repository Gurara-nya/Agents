"""Host-owned state transitions; model calls never own resource or permission decisions."""

import json
import re
import shutil
from pathlib import Path

from ..file_store import ApiError
from ..ledger import digest
from ..models import utc_now_iso
from ..storage import new_id
from ..worktrees import git
from . import checks
from . import plan as plans
from .communication import Communication
from .operations import Operations
from .store import FINISHED, Store, dump, summary
from .worktrees import RunTrees


def require(ok, message, code="invalid_run_state"):
    if not ok:
        raise ApiError(409, code, message)


def task_for(r, tid):
    tasks = [t for t in r["tasks"] if t["taskId"] == tid and t["iteration"] <= r["iteration"]]
    if not tasks:
        raise ApiError(404, "not_found", "任务不存在")
    return max(tasks, key=lambda t: (t["iteration"], t["attempt"]))


def spec_for(r, tid):
    if any(t["taskId"] == tid for t in r.get("_aux", [])):
        return {
            "id": tid,
            "access": "read-only",
            "kind": "discussion",
            "workspace": None,
            "instruction": "阅读消息并回复",
        }
    return next(t for t in r["plan"]["tasks"] if t["id"] == tid)


def workspace(root, relative):
    root = Path(root).resolve()
    path = (root / (relative or ".")).resolve()
    if not path.is_relative_to(root) or not path.is_dir():
        raise ApiError(400, "invalid_request", "工作目录须位于项目内")
    return path


class Engine(Communication, Operations, Store):
    def __init__(self, h):
        super().__init__(h)
        self.trees = RunTrees(h)
        from .conductor import Conductor

        self.conductor = Conductor(self)

    def get(self, room, rid):
        r = super().get(room, rid)
        r["plan"] = checks.upgrade_stored(r["plan"])
        r.setdefault("estimate", checks.estimate(r["plan"]))
        r["checkCandidates"] = checks.candidates(self, r, r["plan"]) if r["plan"] else []
        return r

    def settings(self, room):
        overrides = self.s.obj("orchestratorSettings", room, "current", {"revision": 0, "overrides": {}})
        effective = {**self.h.settings.get()["orchestrator"], **overrides["overrides"]}
        return dict(roomId=room, **overrides, effective=effective, etag=f'"settings-{overrides["revision"]}"')

    def send(self, room, b):
        mid = b["clientMessageId"]
        text = b.get("body", "")
        opts = b.get("orchestrate", {})
        if "autoStart" not in opts and re.search(
            r"(?:^|[，。！？,;；\n])\s*(?:直接开始|跳过确认)\s*(?:$|[，。！？,;；])", text
        ):
            opts = {**opts, "autoStart": True}
        if not 1 <= len(mid) <= 180 or b.get("recipients") or not (text.strip() or b.get("attachmentIds")):
            raise ApiError(400, "invalid_request", "请提供有效的消息和运行参数")
        signature = digest(json.dumps([room, b], sort_keys=True, ensure_ascii=False))
        with self.s.transaction():
            old = self.sql.execute("SELECT request_hash FROM host_messages WHERE id=?", (mid,)).fetchone()
            if old:
                require(old[0] == signature, "消息编号已占用", "conflict")
                link = self.sql.execute(
                    "SELECT run_id FROM orchestrator_messages WHERE message=?", (mid,)
                ).fetchone()
                return {"id": mid, "run": summary(self.get(room, link[0]))}
            for aid in b.get("attachmentIds", []):
                self.h.files.attachments.get(room, aid)
            rid = opts.get("runId")
            scheduled = self.s.obj("scheduledRound", room, mid)
            if not rid and not scheduled and "@指挥者" in text:
                ids = [
                    v[0]
                    for v in self.sql.execute(
                        "SELECT id FROM orchestrator_runs WHERE room=? AND state NOT IN ('done','failed','stopped')",
                        (room,),
                    )
                ]
                if len(ids) > 1:
                    raise ApiError(409, "ambiguous_run", "请选择运行", candidateRunIds=ids)
                rid = next(iter(ids), None)
            r = self.get(room, rid) if rid else None
            if r:
                require(r["state"] not in FINISHED, "运行已结束")
                require(not opts.get("observeOnly") or r["observeOnly"], "只读观察请求不能进入可写运行")
            if not r:
                limit = self.h.settings.get()["orchestrator"]["maxActiveRunsPerRoom"]
                active = self.page(room, "active", limit=2147483646)["runs"]
                if len(active) >= limit:
                    raise ApiError(
                        409, "run_limit", "本桌进行中的运行已达上限", limit=limit, activeRuns=active
                    )
            self.s.post(
                room,
                "user",
                text,
                mid=mid,
                request_hash=signature,
                mode="orchestrate",
                attachment_ids=b.get("attachmentIds", []),
                reply_to=b.get("replyToId"),
                round_source=r["rootMessageId"] if r else None,
            )
            if not r:
                if opts.get("templateId"):
                    row = self.sql.execute(
                        "SELECT payload FROM orchestrator_templates WHERE id=? AND (room IS NULL OR room=?)",
                        (opts["templateId"], room),
                    ).fetchone()
                    if not row:
                        raise ApiError(404, "not_found", "模板不存在")
                    template = json.loads(row[0])
                    template["useCount"] += 1
                    template["revision"] += 1
                    template.update(updatedAt=utc_now_iso(), etag=f'"tpl-{template["revision"]}"')
                    self.sql.execute(
                        "UPDATE orchestrator_templates SET revision=?,payload=? WHERE id=?",
                        (template["revision"], dump(template), template["id"]),
                    )
                    self.s.event(
                        "orchestrator.template.updated",
                        template["roomId"],
                        {"roomId": template["roomId"], "id": template["id"], "template": template},
                    )
                    opts = {**opts, "skeleton": checks.upgrade_stored(template["planSkeleton"])}
                r = self.new(room, mid, text, opts)
            self.sql.execute("INSERT INTO orchestrator_messages VALUES(?,?)", (mid, r["id"]))
            self.wake(r, text, "planning" if r["state"] in ("draft", "compiling") else "routine")
            return {"id": mid, "run": summary(r)}

    def wake(self, r, reason, tier="routine"):
        if r["state"] in FINISHED:
            return
        self.sql.execute(
            "INSERT INTO orchestrator_wakes(run_id,tier,reason) VALUES(?,?,?)", (r["id"], tier, reason)
        )
        self.s.db.after_commit(lambda: self.conductor.schedule(r["roomId"], r["id"]))

    def item(self, r, kind, question, blocking=True, metadata=None, options=None):
        for i in r["userItems"]:
            if not i["resolved"] and (kind, question) == (i["kind"], i["question"]):
                return i
        item = {
            "id": new_id("ui"),
            "kind": kind,
            "title": question[:120],
            "question": question,
            "options": options or [],
            "blocking": blocking,
            "resolved": False,
            "answer": None,
            "metadata": metadata or {},
            "createdAt": utc_now_iso(),
            "resolvedAt": None,
        }
        r["userItems"].append(item)
        if blocking and r["state"] == "running":
            r["state"] = "waiting_user"
        return item

    def adopt(self, r, plan, actor, note):
        if r["_options"].get("templateId"):
            plan = {**plan, "templateId": r["_options"]["templateId"]}
        if r["observeOnly"] or plan.get("readOnlyObserve") is True:
            r["observeOnly"] = True
            plan = {**plan, "readOnlyObserve": True}
        if not r["planVersion"] and r["_options"].get("worktreeMode"):
            plan = {**plan, "worktreeMode": r["_options"]["worktreeMode"]}
        plans.checked(plan, self.s.db.get_room(r["roomId"]).member_ids, r["observeOnly"])
        r["estimate"] = checks.estimate(plan)
        r["checkCandidates"] = checks.candidates(self, r, plan)
        for spec in plan["tasks"]:
            workspace(self.trees.root(r), spec["workspace"])
        for t in r["tasks"]:
            new = next((p for p in plan["tasks"] if p["id"] == t["taskId"]), None)
            if t["state"] == "working":
                require(new == spec_for(r, t["taskId"]), "执行中的任务不能修改")
        old_plan = r["plan"]
        old_max = r["maxIterations"]
        r["planVersion"] += 1
        plan = {**plan, "version": r["planVersion"]}
        r.update(
            plan=plan,
            planEtag=f'"plan-{r["planVersion"]}"',
            title=plan["goal"][:180],
            _planEdit=[actor, note],
            maxIterations=(plan["cycle"] or {}).get("maxIterations", 1),
        )
        if old_plan and old_plan["cycle"] == plan["cycle"]:
            r["maxIterations"] = old_max
        for field, value in plan["budget"].items():
            if not old_plan or old_plan["budget"][field] != value:
                r["budget"][field] = value
        old = {c["id"]: c for c in r["channels"]}
        r["channels"] = [
            {
                **c,
                "effectiveLimit": c["rounds"]
                or self.settings(r["roomId"])["effective"]["unlimitedChannelSafetyCap"],
                "usedMessages": old.get(c["id"], {}).get("usedMessages", 0),
                "usedRounds": old.get(c["id"], {}).get("usedRounds", 0),
                "unreadByMember": {
                    m: old.get(c["id"], {}).get("unreadByMember", {}).get(m, 0) for m in c["members"]
                },
            }
            for c in plan["channels"]
        ]
        if r["state"] in ("draft", "compiling"):
            if not r["planCardMessageId"]:
                card = self.s.post(
                    r["roomId"],
                    "system",
                    plan["goal"],
                    round_source=r["rootMessageId"],
                    kind="event",
                    meta={"type": "orchestrator.plan", "runId": r["id"], "planVersion": r["planVersion"]},
                )
                r["planCardMessageId"] = card["id"]
            else:
                self.s.change(
                    r["roomId"],
                    r["planCardMessageId"],
                    body=plan["goal"],
                    meta={"type": "orchestrator.plan", "runId": r["id"], "planVersion": r["planVersion"]},
                )
            r["state"] = "draft"
            if (
                r["_options"].get("autoStart")
                and not plan["questions"]
                and not any(t["computerUse"] for t in plan["tasks"])
            ):
                self.confirm(r, {}, device=False)
            else:
                self.item(r, "plan_confirm", "确认工作安排")
        else:
            self.materialize(r)

    def patch(self, r, ops, actor, note):
        require(r["plan"] is not None and r["state"] not in FINISHED, "当前无法修改安排")
        plan = plans.apply_patch(
            r["plan"], ops, actor=actor, roster=self.s.db.get_room(r["roomId"]).member_ids
        )
        if actor == "conductor":
            old = {t["id"]: t for t in r["plan"]["tasks"]}
            for t in plan["tasks"]:
                prior = old.get(t["id"], {})
                require(
                    not (
                        t["access"] == "write"
                        and prior.get("access") != "write"
                        or t["computerUse"]
                        and not prior.get("computerUse")
                    ),
                    "权限扩大须由设备确认",
                )
                if prior and t["access"] == "write":
                    root = self.trees.root(r)
                    require(
                        workspace(root, t["workspace"]).is_relative_to(workspace(root, prior["workspace"])),
                        "扩大写目录须经设备确认",
                    )
            require(
                all(plan["budget"][k] <= r["budget"][k] for k in ("maxParallel", "maxTurns", "maxMinutes")),
                "提高预算须经设备确认",
            )
        self.adopt(r, plan, actor, note)

    def materialize(self, r):
        specs = r["plan"]["tasks"]
        iteration = r["iteration"]
        for spec in specs:
            it = iteration if spec["inCycle"] else 1
            prior = next(
                (t for t in reversed(r["tasks"]) if t["taskId"] == spec["id"] and t["iteration"] == it), None
            )
            if prior:
                if prior["state"] in ("planned", "waiting_member"):
                    prior["ownerId"] = spec["owner"]
                continue
            r["tasks"].append(
                {
                    "taskId": spec["id"],
                    "iteration": it,
                    "attempt": 1,
                    "ownerId": spec["owner"],
                    "state": "planned",
                    "startedAt": None,
                    "finishedAt": None,
                    "lastActivityAt": None,
                    "lastNudgeAt": None,
                    "nudges": 0,
                    "stallFlagged": False,
                    "turnKey": None,
                    "boardItemId": new_id("ticket"),
                    "worktree": None,
                    "report": None,
                }
            )
        for spec in specs:
            self.board(r, task_for(r, spec["id"]), publish=False)
        for t in r["tasks"]:
            if t["taskId"] not in {s["id"] for s in specs} and t["state"] in ("planned", "waiting_member"):
                t["state"] = "skipped"
                self.sql.execute(
                    "UPDATE board_items SET status='done',version=version+1 WHERE id=?", (t["boardItemId"],)
                )

        self.publish_board(r["roomId"])

    def publish_board(self, room):
        self.sql.execute(
            "UPDATE board_meta SET version=version+1,updated_at=? WHERE room_id=?", (utc_now_iso(), room)
        )
        self.s.db._commit_board(room)

    def board(self, r, t, publish=True):
        spec = spec_for(r, t["taskId"])
        status = {
            "working": "doing",
            "done": "done",
            "skipped": "done",
            "blocked": "blocked",
            "failed": "blocked",
            "uncertain": "blocked",
        }.get(t["state"], "todo")
        self.sql.execute(
            """INSERT INTO board_items(id,room_id,title,status,owner_id,summary,priority,artifact_ids_json,updated_by,
          updated_at,version,depends_on,paths,run_id,orchestrator_task_id,iteration) VALUES(?,?,?,?,?,?,0,'[]','orchestrator',?,1,?,?,?,?,?)
          ON CONFLICT(id) DO UPDATE SET title=excluded.title,status=excluded.status,owner_id=excluded.owner_id,summary=excluded.summary,
          depends_on=excluded.depends_on,paths=excluded.paths,version=board_items.version+1,updated_at=excluded.updated_at""",
            (
                t["boardItemId"],
                r["roomId"],
                spec["title"],
                status,
                t["ownerId"],
                spec["instruction"],
                utc_now_iso(),
                dump([task_for(r, d)["boardItemId"] for d in spec["dependsOn"]]),
                dump([spec["workspace"]] if spec["workspace"] else []),
                r["id"],
                t["taskId"],
                t["iteration"],
            ),
        )
        if publish:
            self.publish_board(r["roomId"])

    def compile_interrupted(self, r, reason):
        r["state"] = "draft"
        self.item(
            r,
            "question",
            reason + "。可在本运行补充说明并重新编译。",
            blocking=False,
            metadata={"compileInterrupted": True},
        )
        self.sql.execute("DELETE FROM orchestrator_wakes WHERE run_id=?", (r["id"],))
        self.sql.execute("UPDATE orchestrator_sessions SET token_hash=NULL WHERE run_id=?", (r["id"],))

    def confirm(self, r, body, device=True):
        require(r["state"] == "draft" and r["plan"] is not None, "需要先完成安排编译")
        if body.get("worktreeMode") and body["worktreeMode"] != r["plan"]["worktreeMode"]:
            changed = {**r["plan"], "worktreeMode": body["worktreeMode"]}
            self.adopt(r, changed, "user", "确认隔离方式")
        answers = body.get("answers", {})
        require(set(answers) <= {q["id"] for q in r["plan"]["questions"]}, "未知的安排卡问题")
        r["_answers"] = {q["id"]: answers.get(q["id"], q["default"]) for q in r["plan"]["questions"]}
        if device:
            r["_desktopApproved"] = [t["id"] for t in r["plan"]["tasks"] if t["computerUse"]]
            r["checkCandidates"] = checks.candidates(self, r, r["plan"])
            by_id = {c["id"]: c for c in r["checkCandidates"]}
            for cid in body.get("checkIds", []):
                candidate = by_id.get(cid)
                if not candidate or not candidate["grantable"]:
                    raise ApiError(
                        400,
                        "invalid_request",
                        candidate["reason"] if candidate else "未知的验证命令",
                        checkId=cid,
                    )
                self.grant(r, candidate["argv"], candidate["workspace"])
            for g in [] if "checkIds" in body else body.get("approvedCheckGrants", []):
                self.grant(r, g["argv"], g.get("workspace"))
        for i in r["userItems"]:
            if i["kind"] == "plan_confirm":
                i.update(resolved=True, resolvedAt=utc_now_iso(), answer="confirmed")
        r["state"] = "running"
        self.materialize(r)
        self.start_record(r)
        self.wake(r, "安排已确认", "planning" if answers else "routine")
        self.s.db.after_commit(self.h.q.kick)

    def grant(self, r, args, cwd):
        path, reason = checks.preflight(self, r, args, cwd)
        if reason:
            raise ApiError(400, "invalid_request", reason)
        if not args or not all(isinstance(a, str) and a and "\0" not in a for a in args):
            raise ApiError(400, "invalid_request", "argv 无效")
        if any(g["argv"] == args and g["workspace"] == path for g in r["approvedCheckGrants"]):
            return
        g = {"id": new_id("grant"), "argv": args, "workspace": path, "grantedAt": utc_now_iso()}
        self.sql.execute(
            "INSERT INTO orchestrator_check_grants VALUES(?,?,?,?,?)",
            (g["id"], r["id"], dump(args), path, g["grantedAt"]),
        )
        r["approvedCheckGrants"].append(g)
        r["checkCandidates"] = checks.candidates(self, r, r["plan"])

    def start_record(self, r):
        r["iterations"].append(
            {
                "iteration": r["iteration"],
                "startedAt": utc_now_iso(),
                "finishedAt": None,
                "testsPassed": 0,
                "testsFailed": 0,
                "testsTotal": 0,
                "reviewerId": None,
                "approved": None,
                "reviewSummary": None,
            }
        )

    def assign(self, r, tid, instruction=""):
        require(r["state"] == "running", "运行尚未就绪")
        t = task_for(r, tid)
        spec = spec_for(r, tid)
        require(t["state"] in ("planned", "waiting_member"), "任务未就绪")
        require(all(task_for(r, d)["state"] == "done" for d in spec["dependsOn"]), "前置任务未完成")
        require(
            all(
                not c["unreadByMember"].get(task_for(r, d)["ownerId"])
                for d in spec["dependsOn"]
                for c in r["channels"]
            ),
            "上游有未读交流",
        )
        room, rid, member = r["roomId"], r["id"], t["ownerId"]
        require(not spec["computerUse"] or tid in r.get("_desktopApproved", []), "桌面操作须确认")
        count = self.sql.execute(
            "SELECT count(*) FROM orchestrator_member_locks WHERE run_id=?", (rid,)
        ).fetchone()[0]
        busy = self.sql.execute(
            "SELECT 1 FROM host_work WHERE room=? AND member=? AND state IN ('queued','preparing','working')",
            (room, member),
        ).fetchone()
        active = self.sql.execute(
            "SELECT count(*) FROM host_work WHERE state IN ('queued','preparing','working')"
        ).fetchone()[0]
        if (
            busy
            or count >= r["budget"]["maxParallel"]
            or active >= self.h.settings.get()["maxParallel"]
            or self.sql.execute(
                "SELECT 1 FROM orchestrator_member_locks WHERE room=? AND member=?", (room, member)
            ).fetchone()
        ):
            t["state"] = "waiting_member"
            return {"waiting": True}
        if spec["computerUse"] and self.sql.execute("SELECT 1 FROM orchestrator_desktop_lock").fetchone():
            t["state"] = "waiting_member"
            return {"waiting": True}
        if r["turnsUsed"] >= r["budget"]["maxTurns"] or r["elapsedMinutes"] >= r["budget"]["maxMinutes"]:
            self.item(r, "budget_exhausted", "运行预算已耗尽")
            return {"waiting": True}
        root = self.trees.root(r)
        path = workspace(root, spec["workspace"])
        if spec["access"] == "write":
            require(self.h.f.writable(room, member), "成员工作区只读", "readonly_unsupported")
            other = self.sql.execute("""SELECT t.payload FROM orchestrator_member_locks l JOIN orchestrator_task_runs t USING
                (run_id,task_id,iteration,attempt)""").fetchall()
            overlaps = False
            shared_writer = False
            for row in other:
                active_task = json.loads(row[0])
                if active_task.get("_writePath"):
                    dst = Path(active_task["_writePath"])
                    overlap = path.is_relative_to(dst) or dst.is_relative_to(path)
                    overlaps |= overlap
                    shared_writer |= overlap and not active_task.get("_isolate")
            tasks = {p["id"]: p for p in r["plan"]["tasks"]}

            def ancestors(task):
                pending = list(task["dependsOn"])
                visited = set()
                while pending:
                    dependency = pending.pop()
                    if dependency not in visited:
                        visited.add(dependency)
                        pending.extend(tasks[dependency]["dependsOn"])
                return visited

            predecessors = ancestors(spec)
            planned_overlap = any(
                p["owner"] != member
                and p["id"] not in predecessors
                and tid not in ancestors(p)
                and p["access"] == "write"
                and (
                    path.is_relative_to(workspace(root, p["workspace"]))
                    or workspace(root, p["workspace"]).is_relative_to(path)
                )
                for p in r["plan"]["tasks"]
            )
            multi = (
                self.sql.execute(
                    "SELECT count(*) FROM orchestrator_runs WHERE room=? AND state NOT IN ('done','stopped','failed')",
                    (room,),
                ).fetchone()[0]
                > 1
            )
            mode = r["plan"]["worktreeMode"]
            isolated = (
                spec["worktree"] == "isolated"
                or spec["worktree"] != "shared"
                and (mode == "always" or mode == "auto" and (overlaps or planned_overlap or multi))
            )
            isgit = False
            if isolated and shutil.which("git"):
                code, top = git(root, "rev-parse", "--show-toplevel", check=False)
                isgit = (
                    not code
                    and Path(top).resolve() == root
                    and git(root, "rev-parse", "--verify", "HEAD", check=False)[0] == 0
                )
            if shared_writer or overlaps and not (isolated and isgit):
                t["state"] = "waiting_member"
                return {"waiting": True}
            if (
                isolated
                and isgit
                and git(root, "status", "--porcelain")
                and member not in self.trees.owned(r)
            ):
                item = self.item(
                    r, "worktree_conflict", "隔离基线有未提交文件，需先核对", metadata={"memberId": member}
                )
                branch = self.trees.location(r, member)[1]
                self.s.event(
                    "run.worktree.conflict",
                    room,
                    {
                        "roomId": room,
                        "runId": rid,
                        "revision": r["revision"] + 1,
                        "memberId": member,
                        "branch": branch,
                        "conflicts": [],
                        "userItem": item,
                    },
                )
                return {"waiting": True, "reason": "dirty_workspace"}
            t["_isolate"] = isolated and isgit
            t["_writePath"] = str(path)
        if spec["kind"] in ("test", "review") and self.trees.owned(r):
            require(
                not any(x["state"] == "working" and x.get("_writePath") for x in r["tasks"]), "等待写回合退出"
            )
            if r["integration"]["state"] not in ("clean", "published"):
                self.integrate(r, {"action": "merge"})
                if r["integration"]["state"] == "conflict":
                    return {"waiting": True, "reason": "git_conflict"}
        self.sql.execute(
            "INSERT INTO orchestrator_member_locks VALUES(?,?,?,?,?,?)",
            (room, member, rid, tid, t["iteration"], t["attempt"]),
        )
        if spec["computerUse"]:
            self.sql.execute("INSERT INTO orchestrator_desktop_lock VALUES(1,?,?,?)", (room, rid, tid))
        msg = self.s.post(
            room,
            "system",
            instruction or spec["instruction"],
            [member],
            round_source=r["rootMessageId"],
            kind="event",
            meta={"type": "orchestrator_dispatch", "runId": rid, "taskId": tid},
        )
        turn = self.s.enqueue(room, msg["id"], member)
        self.sql.execute(
            "INSERT INTO orchestrator_turn_links VALUES(?,?,?,?,?,?,?)",
            (room, turn, rid, tid, t["iteration"], t["attempt"], "member"),
        )
        t.update(state="working", startedAt=utc_now_iso(), lastActivityAt=utc_now_iso(), turnKey=turn)
        r["budget"]["turnsUsed"] += 1
        if not r["budget"]["warningIssued"] and r["budget"]["turnsUsed"] >= 0.8 * r["budget"]["maxTurns"]:
            r["budget"]["warningIssued"] = True
            self.log(r, "escalation", "回合预算已使用 80%")
            self.wake(r, "剩余回合预算不足 20%")
        if spec["access"] == "write":
            r["integration"]["state"] = "none"
        self.board(r, t)
        self.log(r, "dispatch", spec["title"], taskId=tid)
        self.s.db.after_commit(self.h.q.kick)
        return {"turnKey": turn}

    def linked(self, room, key):
        row = self.sql.execute(
            "SELECT * FROM orchestrator_turn_links WHERE room=? AND turn_key=? AND actor_role='member'",
            (room, key),
        ).fetchone()
        if not row:
            return None
        r = self.get(room, row["run_id"])
        t = next(t for t in [*r["tasks"], *r.get("_aux", [])] if t["turnKey"] == key)
        return r, t
