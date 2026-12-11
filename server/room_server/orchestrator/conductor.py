"""Per-run native sessions, bounded wakeups and scoped roundtable credentials."""

import asyncio
import hashlib
import json
import logging
import secrets
from pathlib import Path

from jsonschema import Draft202012Validator

from ..file_store import ApiError
from ..storage import new_id
from . import plan as plans
from .store import FINISHED, dump

ROOT = Path(__file__).parent
TOOLS = json.loads((ROOT / "tools.json").read_text(encoding="utf8"))
TOOLS["conductor"][0]["inputSchema"]["properties"]["plan"] = plans.SCHEMA
PROMPTS = {
    name: (ROOT / (name + ".md")).read_text(encoding="utf8")
    for name in ("compile", "conductor", "assignment", "digest")
}


def allowed(role):
    if role == "conductor":
        return TOOLS["conductor"]
    from ..mcp_tools import TOOLS_CATALOG

    return TOOLS["member"] + [
        t
        for t in TOOLS_CATALOG
        if t["name"] in ("get_message", "attachment_preview", "artifact_publish", "workspace_get")
    ]


def hashed(token):
    return hashlib.sha256(token.encode()).hexdigest()


class Conductor:
    def __init__(self, engine):
        self.e, self.h = engine, engine.h
        self.work = {}
        self.active = set()
        self.plan_bases = {}
        self.jobs = set()
        self.checks = {}
        self.closing = False

    def background(self, coro):
        job = asyncio.create_task(coro)
        self.jobs.add(job)

        def done(task):
            self.jobs.discard(task)
            if not task.cancelled() and task.exception():
                logging.getLogger(__name__).warning("Orchestrator operation: %s", task.exception())

        job.add_done_callback(done)
        return job

    def schedule(self, room, rid):
        if self.closing or rid in self.work:
            return
        self.work[rid] = self.background(self.loop(room, rid))

    def stop_after_commit(self, rid):
        for check in self.checks.get(rid, ()):
            self.e.s.db.after_commit(check.cancel)
        if task := self.work.get(rid):
            self.e.s.db.after_commit(task.cancel)

    async def close(self):
        self.closing = True
        for t in list(self.jobs):
            t.cancel()
        await asyncio.gather(*self.jobs, return_exceptions=True)

    async def loop(self, room, rid):
        try:
            while not self.closing:
                await asyncio.sleep(2)
                rows = self.e.sql.execute(
                    "SELECT * FROM orchestrator_wakes WHERE run_id=? ORDER BY seq", (rid,)
                ).fetchall()
                if not rows:
                    break
                r = self.e.get(room, rid)
                if r["state"] in FINISHED or r["state"] == "paused":
                    break
                tier = "planning" if any(row["tier"] == "planning" for row in rows) else "routine"
                if len(self.active) + len(self.h.q.running) >= self.h.settings.get()["maxParallel"]:
                    continue
                self.active.add(rid)
                try:
                    await self.turn(r, tier, [row["reason"] for row in rows])
                finally:
                    self.active.discard(rid)
                    self.h.q.kick()
                with self.e.s.transaction():
                    self.e.sql.execute(
                        "DELETE FROM orchestrator_wakes WHERE run_id=? AND seq<=?", (rid, rows[-1]["seq"])
                    )
        except asyncio.CancelledError:
            if not self.closing:
                with self.e.s.transaction():
                    r = self.e.get(room, rid)
                    if r["state"] == "compiling":
                        self.e.compile_interrupted(r, "编译已取消")
                        self.e.save(r)
            raise
        except Exception as exc:
            logging.getLogger(__name__).exception("Conductor wake failed for %s", rid)
            with self.e.s.transaction():
                r = self.e.get(room, rid)
                if r["state"] not in FINISHED:
                    if r["state"] in ("compiling", "draft"):
                        self.e.compile_interrupted(r, "编译未完成：" + str(exc)[:300])
                    else:
                        r["state"] = "paused"
                    self.e.log(r, "system", "指挥会话中断", detail=str(exc)[:500])
                    self.e.save(r)
        finally:
            self.work.pop(rid, None)

    def peer(self, vendor, cwd, token, settings, role):
        f = self.h.f
        if vendor.startswith("acp:"):
            peer = f.profiles.peer(vendor, cwd, f.url, token, settings)
        else:
            peer = f.factory(vendor, cwd, f.url, token)
        peer.settings = settings
        peer.roundtable_tools = allowed(role)
        return peer

    async def turn(self, r, tier, reasons):
        e = self.e
        room, rid = r["roomId"], r["id"]
        settings = e.settings(room)["effective"]
        vendor = settings["vendor"]
        model, effort = settings[tier + "Model"], settings[tier + "Effort"]
        ultra = self.h.settings.get()["ultraMode"]
        if ultra:
            from ..agent_settings import ultra_effort

            effort = ultra_effort(vendor, effort)
        token = secrets.token_urlsafe(32)
        cwd = e.trees.root(r)
        peer = self.peer(
            vendor,
            cwd,
            token,
            {
                "accessMode": "read-only",
                "approvalPolicy": "never",
                "approvalsReviewer": "user",
                "reasoningEffort": effort,
                **({"ultraMode": True} if ultra and vendor == "openai" else {}),
                "agyMode": "plan",
                "agyTurbo": False,
            },
            "conductor",
        )
        compile_turn = r["state"] in ("compiling", "draft")
        key = new_id("wake")
        prior = e.sql.execute("SELECT * FROM orchestrator_sessions WHERE run_id=?", (rid,)).fetchone()
        native = prior["native_thread"] if prior and prior["vendor"] == vendor else None
        roster = []
        for member in self.h.db.get_room(room).member_ids:
            profile = e.s.profiles.profile(member)
            binding = e.s.binding(room, member)
            entry = {**profile, "model": binding["model"] if binding else profile["model"]}
            if profile["vendor"] == "manual":
                entry["note"] = (
                    "人工席位：没有模型，由用户把任务转交给外部助手再粘贴回复。只能接 access=read-only 的任务"
                    "（方案、审阅、第二意见），不能改文件、跑命令或调用工具，回复较慢；用户可能要过一段时间才粘贴。"
                )
            roster.append(entry)
        root_message = e.s.message(room, r["rootMessageId"])
        habits = [
            v[0]
            for v in e.sql.execute(
                "SELECT markdown FROM orchestrator_habits WHERE scope_key IN ('host',?)", ("room:" + room,)
            )
        ]
        from .prompt import digest as run_digest

        template = PROMPTS["compile" if compile_turn else "conductor"]
        for name, value in {
            "source": root_message["body"],
            "roster": dump(roster),
            "habits": "\n".join(habits),
            "project": str(cwd),
        }.items():
            template = template.replace("{{" + name + "}}", value)
        context = {
            "events": reasons[-64:],
            "source": root_message["body"],
            "attachmentIds": root_message["attachmentIds"],
            "roster": roster,
            "habits": habits,
            "run": run_digest(r),
            "settings": settings,
            "template": r["_options"].get("skeleton"),
            "answers": r.get("_answers", {}),
        }
        text = template + "\n" + dump(context)
        if vendor == "deepseek":
            text += "\n指挥工具来自 roundtable MCP，在 DS 中以 mcp__roundtable__ 开头。"
        if vendor == "openai":
            peer.turn_overrides = {
                "model": model,
                "effort": effort,
                "approvalPolicy": "never",
                "sandboxPolicy": {"type": "readOnly", "networkAccess": False},
            }
            if compile_turn:
                peer.turn_overrides["outputSchema"] = plans.SCHEMA
        self.plan_bases[rid] = r["planVersion"]
        with e.s.transaction():
            e.sql.execute(
                "INSERT OR REPLACE INTO orchestrator_sessions VALUES(?,?,?,?,?,?,?,?,0)",
                (rid, room, vendor, native, tier, model, effort, hashed(token)),
            )
            e.sql.execute(
                "INSERT INTO orchestrator_turn_links VALUES(?,?,?,?,?,?,?)",
                (room, key, rid, None, r["iteration"], 1, "conductor"),
            )
            self.h.q.trace.begin(
                room,
                key,
                "orchestrator",
                "orchestrator",
                r["rootMessageId"],
                {"vendor": vendor, "model": model},
                {"configuredCwd": str(cwd)},
            )
            r["budget"]["conductorTurns"] += 1
            e.log(r, "wakeup", "指挥者唤醒", digest=text[-16000:], model=model)
            e.save(r)

        async def observe(kind, data):
            with e.s.transaction():
                self.h.q.trace_update(room, key, kind, data)

        async def approve(method, params, options):
            from ..approval_rules import room_tool

            permitted = method == "session/request_permission" and room_tool(
                params, {x["name"] for x in allowed("conductor")}
            )
            return next(
                (o["id"] for o in options if o["kind"] == ("allowOnce" if permitted else "rejectOnce")), None
            )

        success = False
        try:
            await peer.start()
            if vendor.startswith("acp:") and native:
                caps = peer.client.agent_capabilities
                if "resume" not in (caps.get("sessionCapabilities") or {}) and not caps.get("loadSession"):
                    native = None
                    with e.s.transaction():
                        e.log(r, "system", "ACP 未提供恢复能力，本轮从宿主摘要重建会话")
            try:
                sid = await peer.setup(native, model, False)
            except Exception:
                if vendor == "openai" or tier == "planning":
                    raise
                model, effort = settings["planningModel"], settings["planningEffort"]
                peer.settings["reasoningEffort"] = effort
                sid = await peer.setup(getattr(peer, "sid", None) or native, model, False)
                tier = "planning"
            if getattr(peer, "reported_cwd", None) and Path(peer.reported_cwd).resolve() != cwd:
                raise ApiError(409, "workspace_unavailable", "指挥者返回的工作目录与项目不符")
            if getattr(peer, "applied", {}).get("accessMode") != "read-only":
                raise ApiError(409, "readonly_unsupported", "原生运行时无法确认只读")
            with e.s.transaction():
                if e.sql.execute(
                    "SELECT 1 FROM host_bindings WHERE vendor=? AND native=?", (vendor, sid)
                ).fetchone():
                    raise ApiError(409, "session_already_bound", "会话属于普通席位")
                actual_effort = peer.applied.get("reasoningEffort") if vendor == "deepseek" or vendor.startswith("acp:") else effort
                e.sql.execute(
                    "UPDATE orchestrator_sessions SET native_thread=?,model=?,effort=?,active_tier=? WHERE run_id=?",
                    (sid, model, actual_effort, tier, rid),
                )
            if vendor == "openai" and native and r["budget"]["conductorTurns"] % 32 == 0:
                from ..native import RpcRejected

                try:
                    await peer.request("thread/compact/start", {"threadId": sid})
                    while True:
                        frame = await asyncio.wait_for(peer.events.get(), 90)
                        if not frame:
                            raise ConnectionError("压缩回合中断")
                        if (
                            frame.get("method") == "turn/completed"
                            and frame.get("params", {}).get("threadId") == sid
                        ):
                            break
                except RpcRejected as exc:
                    if exc.code != -32601:
                        raise
            result = await peer.run(text, observe, approve)
            with e.s.transaction():
                current = e.get(room, rid)
                if (
                    compile_turn
                    and current["planVersion"] == r["planVersion"]
                    and current["state"] in ("draft", "compiling")
                ):
                    e.adopt(current, json.loads(result), "conductor", "编译安排")
                    e.save(current)
                success = True
        finally:
            with e.s.transaction():
                e.sql.execute("UPDATE orchestrator_sessions SET token_hash=NULL WHERE run_id=?", (rid,))
                self.h.q.trace.finish(room, key, "done" if success else "uncertain", model=model)
                e.save(e.get(room, rid))
            self.plan_bases.pop(rid, None)
            await peer.close()

    async def steer(self, room, member, key, text):
        row = self.e.sql.execute(
            "SELECT native_turn FROM host_work WHERE room=? AND reply=? AND state='working'", (room, key)
        ).fetchone()
        entry = self.h.f.peers.get((room, member))
        if row and row[0] and entry and hasattr(entry[0], "request"):
            await entry[0].request(
                "turn/steer",
                {
                    "threadId": entry[0].sid,
                    "expectedTurnId": row[0],
                    "input": [{"type": "text", "text": text}],
                },
            )

    def identity(self, authorization):
        if not authorization or not authorization.lower().startswith("bearer "):
            return None
        token = hashed(authorization[7:].strip())
        e = self.e
        session = e.sql.execute(
            "SELECT room,run_id FROM orchestrator_sessions WHERE token_hash=?", (token,)
        ).fetchone()
        if session:
            return {
                "role": "conductor",
                "room": session[0],
                "run": session[1],
                "member": "orchestrator",
                "token": token,
            }
        row = e.sql.execute(
            """SELECT s.* FROM orchestrator_scopes s JOIN orchestrator_member_locks t
                ON t.run_id=s.run_id AND t.room=s.room AND t.member=s.member AND t.attempt=s.attempt
                WHERE s.token_hash=?""",
            (token,),
        ).fetchone()
        if row:
            return {
                "role": "member",
                "room": row["room"],
                "run": row["run_id"],
                "member": row["member"],
                "turn": row["turn_key"],
                "token": token,
            }

    async def call(self, scope, name, args, invoke):
        e = self.e
        tools = {t["name"]: t for t in allowed(scope["role"])}
        if name not in tools:
            raise ApiError(403, "outside_mandate", "此凭证没有该工具权限")
        error = next(Draft202012Validator(tools[name]["inputSchema"]).iter_errors(args), None)
        if error:
            raise ApiError(400, "invalid_request", error.message[:500])
        room, rid = scope["room"], scope["run"]
        with e.s.transaction():
            r = e.get(room, rid)
            if r["state"] in FINISHED or r["state"] == "paused" and scope["role"] == "conductor":
                raise ApiError(409, "invalid_run_state", "运行已停止或暂停")
            if scope["role"] == "member":
                work = e.sql.execute(
                    "SELECT state FROM host_work WHERE room=? AND reply=? AND member=?",
                    (room, scope["turn"], scope["member"]),
                ).fetchone()
                if not work or work["state"] != "working":
                    raise ApiError(403, "outside_mandate", "执行尝试已结束或尚未开始")
            if scope["role"] == "conductor":
                cur = e.sql.execute(
                    "UPDATE orchestrator_sessions SET calls=calls+1 WHERE token_hash=? AND calls<8",
                    (scope["token"],),
                )
                if not cur.rowcount:
                    raise ApiError(409, "tool_limit", "本次唤醒调用次数已达上限")
            e.log(r, "tool_call", name, actor=scope["member"], tool=name, toolArgs=args)
        if name == "run_check":
            job = self.background(e.check(room, rid, args))
            active = self.checks.setdefault(rid, set())
            active.add(job)
            try:
                return await job
            finally:
                active.discard(job)
                if not active:
                    self.checks.pop(rid, None)
        if scope["role"] == "member" and name not in {t["name"] for t in TOOLS["member"]}:
            return await invoke()
        with e.s.transaction():
            r = e.get(room, rid)
            if scope["role"] == "member":
                _, t = e.linked(room, scope["turn"])
                task = next(x for x in [*r["tasks"], *r.get("_aux", [])] if x["turnKey"] == t["turnKey"])
                result = e.member_tool(r, task, name, args)
            else:
                if (
                    name in ("propose_plan", "update_plan")
                    and self.plan_bases.get(rid, r["planVersion"]) != r["planVersion"]
                ):
                    raise ApiError(409, "invalid_run_state", "安排卡已被设备修改，请重新读取")
                result = e.tool(r, name, args)
                if name in ("propose_plan", "update_plan"):
                    self.plan_bases[rid] = r["planVersion"]
            e.save(r)
            from ..write_receipts import checkpoint

            checkpoint(e.s.db, name, result)
            return result
