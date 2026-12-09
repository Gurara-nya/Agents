"""Immutable mandates, dependency-aware claims, assignment receipts and completion gates."""

import asyncio
import fnmatch
import json
import os
import subprocess
from pathlib import Path

from .approval_rules import inspect_request
from .file_store import ApiError
from .models import BoardItemStatus, utc_now_iso
from .storage import new_id
from .tool_activity import clean
from .win_process import OwnedJob
from .write_receipts import checkpoint


class WorkItems:
    def __init__(self, host):
        self.h = host
        self.s = host.s
        self.db = host.db
        self.q = host.q

    def get(self, room, iid):
        row = self.s.sql.execute("SELECT * FROM board_items WHERE room_id=? AND id=?", (room, iid)).fetchone()
        if not row:
            raise ApiError(404, "item_not_found", "本桌无该工作项")
        return self.db._row_to_board_item(row).to_json()

    def validate(self, room, iid, body, device):
        deps = body.get("dependsOn", [])
        paths = body.get("paths", [])
        accept = body.get("acceptance")
        if (
            not isinstance(deps, list)
            or len(deps) > 64
            or any(not isinstance(v, str) for v in deps)
            or iid in deps
        ):
            raise ApiError(400, "invalid_dependencies", "依赖列表无效")
        graph = {
            r[0]: json.loads(r[1])
            for r in self.s.sql.execute("SELECT id,depends_on FROM board_items WHERE room_id=?", (room,))
        }
        graph[iid] = deps
        visited = set()

        def walk(k, seen):
            if k in visited:
                return
            if k not in graph or k in seen:
                raise ApiError(409, "dependency_conflict", "依赖不存在或形成环")
            for dep in graph[k]:
                walk(dep, seen | {k})
            visited.add(k)

        walk(iid, set())
        if (
            not isinstance(paths, list)
            or len(paths) > 64
            or any(
                not isinstance(v, str)
                or not v
                or len(v) > 300
                or Path(v).is_absolute()
                or ":" in v
                or ".." in v.replace("\\", "/").split("/")
                for v in paths
            )
        ):
            raise ApiError(400, "invalid_paths", "文件归属必须是项目相对路径")
        if isinstance(accept, dict):
            cmd = accept.get("argv")
            if (
                not device
                or not isinstance(cmd, list)
                or not 1 <= len(cmd) <= 64
                or any(not isinstance(v, str) or not v or "\0" in v or len(v) > 1024 for v in cmd)
            ):
                raise ApiError(403, "gate_not_authorized", "验收命令须由配对设备以参数数组提供")
            accept = {"argv": cmd}
        elif accept is not None and not isinstance(accept, str):
            raise ApiError(400, "invalid_acceptance", "验收条件无效")
        return list(dict.fromkeys(deps)), paths, accept

    def create(self, room, body, mandate, device):
        iid = body.get("id") or new_id("ticket")
        if not isinstance(iid, str) or len(iid) > 180 or not str(body.get("title", "")).strip():
            raise ValueError("工作项必须有标题和有效 ID")
        deps, paths, accept = self.validate(room, iid, body, device)
        owner = body.get("ownerId")
        if owner is not None and owner not in mandate["participantIds"]:
            raise ApiError(400, "invalid_recipient", "负责人不在授权参与者内")
        with self.s.transaction():
            self.db.upsert_board_item(
                room,
                item_id=iid,
                title=body["title"],
                status=BoardItemStatus.TODO,
                expected_version=0,
                owner_id=owner,
                summary=str(body.get("summary", "")),
                updated_by=mandate["initiator"],
                assignment=(deps, paths, accept, mandate),
            )
            item = self.get(room, iid)
            if item.get("runId"):
                raise ApiError(409, "managed_item", "请通过指挥台操作运行任务")
            self.s.event("task.created", room, item)
            checkpoint(self.db, "task_create", item)
        return item

    def claim(self, room, iid, member, version):
        with self.s.transaction():
            item = self.get(room, iid)
            if item.get("runId"):
                raise ApiError(409, "managed_item", "请通过指挥台操作运行任务")
            if not item["mandate"] or member not in item["mandate"]["participantIds"]:
                raise ApiError(403, "outside_mandate", "不在工作项授权名单中")
            if item["version"] != version:
                raise ApiError(
                    409,
                    "board_version_conflict",
                    "工作项版本冲突",
                    currentVersion=item["version"],
                    item=item,
                    current=item,
                )
            if (
                item["claimedBy"]
                or item["status"] != "todo"
                or any(self.get(room, d)["status"] != "done" for d in item["dependsOn"])
            ):
                raise ApiError(409, "item_not_claimable", "已被认领或依赖尚未完成")
            now = utc_now_iso()
            self.s.sql.execute(
                "UPDATE board_items SET claimed_by=?,claimed_at=?,status='doing',owner_id=?,version=version+1,updated_at=? WHERE room_id=? AND id=?",
                (member, now, member, now, room, iid),
            )
            self.s.sql.execute(
                "UPDATE board_meta SET version=version+1,updated_at=? WHERE room_id=?", (now, room)
            )
            self.db._commit_board(room)
            result = self.get(room, iid)
            self.s.event("board.item.claimed", room, result)
            checkpoint(self.db, "task_claim", result)
        return result

    def start(self, room, body, root):
        ids = body["recipients"]
        opts = body.get("board") or {}
        if not isinstance(opts, dict):
            raise TypeError("看板配置无效")
        budget = opts.get("budget", max(12, len(ids)))
        if type(budget) is not int or not 1 <= budget <= 100:
            raise ValueError("工作项预算范围为 1–100")
        task = {
            "id": new_id("boardtask"),
            "roomId": room,
            "roundId": root,
            "mode": "board",
            "goal": body["body"],
            "participantIds": ids,
            "status": "running",
            "ownerId": "user",
            "holderId": None,
            "handoffs": 0,
            "handoffLimit": budget,
            "chain": [],
            "criteria": [],
        }
        mandate = {
            "initiator": "user",
            "mode": "board",
            "roundId": root,
            "taskId": task["id"],
            "participantIds": ids,
            "handoffLimit": budget,
            "policyVersions": {m: self.q.rules.get(room, m)["revision"] for m in ids},
            "permissions": {m: self.h.f.settings.view(room, m)["effective"] for m in ids},
            "createdAt": utc_now_iso(),
        }
        items = opts.get("items") or [{"title": body["body"][:180]}]
        if (
            not isinstance(items, list)
            or len(items) > 64
            or any(
                not isinstance(i, dict)
                or not isinstance(i.get("dependsOn", []), list)
                or any(not isinstance(d, str) for d in i.get("dependsOn", []))
                for i in items
            )
        ):
            raise ValueError("工作项最多64项")
        # Validate and insert in topological order, including dependencies named later in the request.
        pending = [dict(i, id=i.get("id") or new_id("ticket")) for i in items]
        if len({i["id"] for i in pending}) != len(pending):
            raise ValueError("工作项 ID 重复")
        self.s.save_task(room, task, select=True)
        while pending:
            blocked = {i["id"] for i in pending}
            ready = [i for i in pending if not (set(i.get("dependsOn", [])) & blocked)]
            if not ready:
                raise ApiError(409, "dependency_conflict", "工作项依赖形成环")
            for i in ready:
                self.create(room, i, mandate, True)
                pending.remove(i)
        self.schedule(room, task["id"])
        return task

    def resume_room(self, room):
        rows = self.s.sql.execute(
            "SELECT id FROM host_objects WHERE kind='discussionTask' AND room=? AND json_extract(payload,'$.mode')='board' AND json_extract(payload,'$.status')='running' ORDER BY rowid",
            (room,),
        ).fetchall()
        for (tid,) in rows:
            self.schedule(room, tid)

    def schedule(self, room, tid):
        task = self.s.task(room, tid)
        if not task or task["status"] != "running":
            return
        rows = self.s.sql.execute(
            "SELECT id FROM board_items WHERE room_id=? AND json_extract(mandate,'$.taskId')=? ORDER BY priority DESC,rowid",
            (room, tid),
        ).fetchall()
        items = [self.get(room, r[0]) for r in rows]
        if all(i["status"] == "done" for i in items) or task["handoffs"] >= task["handoffLimit"]:
            if any(i["status"] in ("doing", "review") for i in items):
                return
            task.update(status="awaitingUser", holderId="user")
            self.s.save_task(room, task)
            return
        busy = {
            m[0]
            for m in self.s.sql.execute(
                "SELECT member FROM host_work WHERE room=? AND state IN ('queued','preparing','working')",
                (room,),
            )
        }
        busy.update(i["claimedBy"] for i in items if i["status"] in ("doing", "review"))
        free = [m for m in task["participantIds"] if m not in busy]
        initial_handoffs = task["handoffs"]
        for i in items:
            if not free or task["handoffs"] >= task["handoffLimit"]:
                break
            if i["status"] != "todo" or any(self.get(room, d)["status"] != "done" for d in i["dependsOn"]):
                continue
            owner = i.get("ownerId")
            if owner and owner not in free:
                continue
            member = owner or free[0]
            free.remove(member)
            claimed = self.claim(room, i["id"], member, i["version"])
            self.assign(room, task, claimed, member, "工作项：" + i["title"])
        if task["handoffs"] != initial_handoffs:
            self.s.save_task(room, task)

    def assign(self, room, task, item, member, text):
        msg = self.s.post(
            room,
            "system",
            text,
            [member],
            kind="event",
            round_source=task["roundId"],
            meta={"type": "board.assignment", "itemId": item["id"], "taskId": task["id"]},
        )
        key = self.s.enqueue(room, msg["id"], member, task["id"])
        self.s.save("assignment", room, key, {"itemId": item["id"], "taskId": task["id"]})
        task["handoffs"] += 1
        return key

    def update(self, room, iid, member, status, summary, version, *, gated=False):
        with self.s.transaction():
            item = self.get(room, iid)
            if item.get("runId"):
                raise ApiError(409, "managed_item", "请通过指挥台操作运行任务")
            if type(version) is not int or version != item["version"]:
                raise ApiError(
                    409,
                    "board_version_conflict",
                    "工作项版本冲突",
                    currentVersion=item["version"],
                    item=item,
                    current=item,
                )
            if member != "user" and member != item["claimedBy"]:
                raise ApiError(403, "item_not_owned", "仅认领人可更新")
            state = BoardItemStatus(status).value
            if state == "done" and any(self.get(room, d)["status"] != "done" for d in item["dependsOn"]):
                raise ApiError(409, "dependency_conflict", "依赖尚未完成")
            gate = state == "done" and isinstance(item["acceptance"], dict) and not gated
            if gate:
                state = "review"
            self.s.sql.execute(
                "UPDATE board_items SET status=?,summary=?,updated_by=?,updated_at=?,version=version+1 WHERE room_id=? AND id=?",
                (state, str(summary)[:6000], member, utc_now_iso(), room, iid),
            )
            if state == "todo":
                self.s.sql.execute(
                    "UPDATE board_items SET claimed_by=NULL,claimed_at=NULL WHERE room_id=? AND id=?",
                    (room, iid),
                )
            self.s.sql.execute(
                "UPDATE board_meta SET version=version+1,updated_at=? WHERE room_id=?", (utc_now_iso(), room)
            )
            self.db._commit_board(room)
            result = self.get(room, iid)
            self.s.event("task.item.updated", room, result)
            if gate:
                self.h.effects.enqueue("gate", room, iid, {"itemId": iid, "version": result["version"]})
            checkpoint(self.db, "task_update", result)
            tid = (item.get("mandate") or {}).get("taskId")
            if tid:
                self.schedule(room, tid)
        self.q.kick()
        return result

    async def gate(self, room, iid, body):
        item = self.get(room, iid)
        if item["version"] != body["version"] or item["status"] != "review":
            return
        member = item["claimedBy"]
        roster = self.h.db.get_room(room).member_ids
        executor = member or item.get("ownerId") or next(iter(roster), None)
        root = self.h.f.project(room).path
        ws = self.h.f.workspace(room, executor) if executor else {"configuredCwd": root, "projectRoot": root}
        args = item["acceptance"]["argv"]
        info = inspect_request("gate", {"command": args, "cwd": ws["configuredCwd"]}, ws)
        decision, rule = self.q.rules.decide(room, executor or "user", info)
        if decision == "deny" or not info["simple"] or (decision == "ask" and rule is not None):
            code, tail = 1, "审批策略阻止此完成检查"
        else:
            try:
                code, tail = await self.run_gate(args, ws["configuredCwd"])
            except OSError as exc:
                code, tail = 127, clean(str(exc))[-1200:]
        with self.s.transaction():
            if self.get(room, iid)["version"] != body["version"]:
                return
            if code:
                self.h.collaboration_api.automations.suggest(
                    room, "gate", iid + str(body["version"]), tail, member
                )
            self.s.save(
                "gateResult",
                room,
                iid,
                {
                    "argv": args,
                    "memberId": executor,
                    "itemId": iid,
                    "exitCode": code,
                    "output": tail,
                    "ruleId": rule,
                    "at": utc_now_iso(),
                },
                "gate.result",
            )
            updated = self.update(
                room,
                iid,
                member or "user",
                "done" if code == 0 else "doing",
                item["summary"],
                body["version"],
                gated=True,
            )
            task = self.s.task(room, item["mandate"]["taskId"]) if item["mandate"]["taskId"] else {}
            if code and task and task["handoffs"] < task["handoffLimit"]:
                self.assign(room, task, updated, member, "完成检查失败，请修正。" + tail)
                self.s.save_task(room, task)
            elif code and task:
                task.update(status="awaitingUser", holderId="user")
                self.s.save_task(room, task)
        self.q.kick()

    async def run_gate(self, args, cwd):
        env = {
            k: v
            for k, v in os.environ.items()
            if not any(t in k.upper() for t in ("TOKEN", "SECRET", "API_KEY", "PASSWORD"))
        }
        proc = await asyncio.create_subprocess_exec(
            *args,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        try:
            job = OwnedJob(proc.pid)
        except OSError:
            if proc.returncode is None:
                try:
                    proc.kill()
                except ProcessLookupError:
                    pass
            await proc.wait()
            raise
        buf = bytearray()
        try:
            async with asyncio.timeout(90):
                while data := await proc.stdout.read(4096):
                    buf.extend(data)
                    del buf[:-8192]
                code = await proc.wait()
            tail = clean(buf.decode("utf8", errors="replace"))[-2000:]
        except TimeoutError:
            code, tail = 124, "完成检查超时"
        finally:
            job.close()
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
        return code, tail

    def conflicts(self, room, turn, member):
        if not self.s.sql.execute(
            "SELECT 1 FROM board_items WHERE room_id=? AND claimed_by IS NOT NULL AND paths!='[]' LIMIT 1",
            (room,),
        ).fetchone():
            return
        evidence = self.q.trace.files.evidence(room, turn)
        touched = {f["path"] for f in evidence["items"] if f["changed"]}
        for t in self.db.get_board_snapshot(room).items:
            if not t.claimed_by or t.claimed_by == member:
                continue
            overlap = sorted(
                p for p in touched if any(fnmatch.fnmatchcase(p.casefold(), g.casefold()) for g in t.paths)
            )
            if overlap:
                self.s.save(
                    "ownershipConflict",
                    room,
                    turn + "/" + t.id,
                    {
                        "turnKey": turn,
                        "itemId": t.id,
                        "memberId": member,
                        "ownerId": t.claimed_by,
                        "paths": overlap,
                        "at": utc_now_iso(),
                    },
                    "ownership.conflict",
                )
