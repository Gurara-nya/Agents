"""Official stdio adapters. Each controlled role has a separate process and MCP identity."""

from __future__ import annotations

import asyncio
import contextlib
import json
import logging
import os
import re
import shutil
import subprocess
from collections import deque
from pathlib import Path

from agy_acp.paths import find_agy_binary, normalize_workspace_path
from agy_acp.processes import kill_owned_process, spawn_external

from agy_acp import AgyAcpClient

from .agent_settings import codex_max_effort, highest_effort, model_details
from .agy_events import PERMISSIONS, applied_update, content_text, session_progress
from .native_progress import (
    acp_plan_or_usage,
    acp_tool,
    codex_progress,
    codex_tool,
    progress,
)
from .process_trace import DETAIL_LIMIT
from .tool_activity import clean
from .version import HOST_VERSION
from .win_process import OwnedJob

_desktop_environment = None


def use_windows_logon_environment():
    """Use the interactive user's standard environment for official CLI children."""
    global _desktop_environment
    from .win_process import logon_environment

    _desktop_environment = logon_environment()
    for key in ("AGENTS_CODEX_EXE", "AGENTS_AGY_EXE", "AGENTS_DSH_EXE", "DSH_HOME"):
        if key in os.environ:
            _desktop_environment[key] = os.environ[key]


class NativeFailure(RuntimeError):
    pass


# agy 把服务端的临时故障写成一句以 ⚠ 开头的“回复”，stopReason 仍是 end_turn；不能当成成员的发言发布。
AGY_TRANSIENT = re.compile(
    r"network issue|try again|temporarily unavailable|connection (?:was )?(?:reset|closed|lost)|"
    r"overloaded|unavailable|deadline exceeded|internal error",
    re.IGNORECASE,
)
AGY_RETRY_DELAYS = (5, 20)
AGY_RESUME = "（上一次请求因网络问题中断。请从中断的地方继续完成本轮任务，并给出完整的最终回复。）"


def agy_transient_notice(text):
    t = (text or "").strip()
    return 0 < len(t) <= 400 and t.startswith("⚠") and bool(AGY_TRANSIENT.search(t))


class RpcRejected(NativeFailure):
    def __init__(self, error):
        self.code = error.get("code")
        super().__init__(str(error.get("message", "RPC failed")))


def executable(vendor):
    if vendor == "deepseek":
        from .deepseek import find_dsh

        return find_dsh()
    override = os.environ.get("AGENTS_CODEX_EXE" if vendor == "openai" else "AGENTS_AGY_EXE")
    if override:
        candidate = Path(override)
        if candidate.is_absolute() and candidate.is_file():
            return str(candidate)
        raise NativeFailure("配置的官方 CLI 路径不存在")
    if vendor == "google":
        return find_agy_binary()
    path = shutil.which("codex.exe") if os.name == "nt" else None
    path = path or shutil.which("codex")
    if not path and os.name == "nt":
        query = "(Get-AppxPackage OpenAI.Codex | Select-Object -First 1).InstallLocation"
        result = subprocess.run(
            ["powershell", "-NoProfile", "-Command", query],
            check=False,
            capture_output=True,
            text=True,
            timeout=12,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        candidate = Path(result.stdout.strip()) / "app" / "resources" / "codex.exe"
        if candidate.is_file():
            path = str(candidate)
    if not path:
        raise NativeFailure("找不到官方 Codex CLI")
    return path


async def codex_model_rows(peer):
    cursor = None
    seen = set()
    while True:
        page = await peer.request("model/list", {"limit": 100, "cursor": cursor})
        for row in page["data"]:
            yield row
        cursor = page.get("nextCursor")
        if not cursor or cursor in seen:
            break
        seen.add(cursor)


class Codex:
    def __init__(self, cwd, url=None, token=None):
        self.cwd, self.url, self.token = cwd, url, token
        self.proc = None
        self.pending = {}
        self.approval_tasks = set()
        self.events = asyncio.Queue()
        self.file_items = {}
        self.sequence = 0
        self.sid = self.turn_id = None
        self.approve = None
        self.model = None
        self.ultra_effort = None
        self.job = None
        self.stderr_lines = deque(maxlen=200)
        self.stderr_task = None

    async def start(self):
        args = [executable("openai"), "app-server", "--listen", "stdio://"]
        env = (_desktop_environment or os.environ).copy()
        if self.token:
            env["AGENTS_MEMBER_TOKEN"] = self.token
            args.extend(
                [
                    "-c",
                    "mcp_servers.roundtable.url=" + json.dumps(self.url),
                    "-c",
                    'mcp_servers.roundtable.bearer_token_env_var="AGENTS_MEMBER_TOKEN"',
                ]
            )
            # Only this role's authenticated roundtable operations are pre-authorized.
            from .mcp_tools import TOOLS_CATALOG

            for tool in getattr(self, "roundtable_tools", TOOLS_CATALOG):
                args.extend(["-c", f'mcp_servers.roundtable.tools.{tool["name"]}.approval_mode="approve"'])
        self.proc = await spawn_external(
            *args,
            cwd=self.cwd,
            env=env,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            limit=32 * 1024 * 1024,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        self.stderr_task = asyncio.create_task(self._read_stderr())
        self.reader = asyncio.create_task(self._read())
        self.job = OwnedJob(self.proc.pid)
        await self.request(
            "initialize",
            {
                "clientInfo": {"name": "agents_workbench", "title": "Agents", "version": HOST_VERSION},
                "capabilities": {"experimentalApi": True},
            },
        )
        await self.send({"method": "initialized"})

    async def inject_public(self, messages):
        text = "圆桌公开消息摘要，按需使用 get_message 阅读原文。\n" + json.dumps(
            messages, ensure_ascii=False
        )
        await self.request(
            "thread/inject_items",
            {
                "threadId": self.sid,
                "items": [
                    {"type": "message", "role": "user", "content": [{"type": "input_text", "text": text}]}
                ],
            },
        )

    async def _read_stderr(self):
        while line := await self.proc.stderr.readline():
            text = clean(line.decode("utf8", errors="replace").strip())
            if self.token:
                text = text.replace(self.token, "[redacted]")
            self.stderr_lines.append(text[-1000:])

    def failure(self):
        return (
            "Codex 进程已断开 (exit="
            + str(self.proc.returncode)
            + ") "
            + (" / ".join(list(self.stderr_lines)[-4:]))[-1500:]
        )

    def _reverse_done(self, task):
        self.approval_tasks.discard(task)
        if not task.cancelled() and task.exception():
            logging.getLogger(__name__).warning(
                "Codex reverse RPC ended: %s", type(task.exception()).__name__
            )

    async def send(self, obj):
        self.proc.stdin.write((json.dumps(obj, ensure_ascii=False) + "\n").encode())
        await self.proc.stdin.drain()

    async def request(self, method, params, timeout=40):
        self.sequence += 1
        key = self.sequence
        future = asyncio.get_running_loop().create_future()
        self.pending[key] = future
        try:
            await self.send({"id": key, "method": method, "params": params})
            return await asyncio.wait_for(future, timeout)
        finally:
            self.pending.pop(key, None)

    async def _read(self):
        try:
            while raw := await self.proc.stdout.readline():
                frame = json.loads(raw)
                if "method" in frame and "id" in frame:
                    task = asyncio.create_task(self._reverse(frame))
                    self.approval_tasks.add(task)
                    task.add_done_callback(self._reverse_done)
                elif "id" in frame:
                    f = self.pending.get(frame["id"])
                    if f and not f.done():
                        if "error" in frame:
                            f.set_exception(RpcRejected(frame["error"]))
                        else:
                            f.set_result(frame.get("result", {}))
                else:
                    if frame.get("method") in ("item/started", "item/completed"):
                        item = frame.get("params", {}).get("item", {})
                        if item.get("type") == "fileChange":
                            self.file_items[item["id"]] = item.get("changes", [])
                    if frame.get("method") == "account/rateLimits/updated" and getattr(
                        self, "on_limits", None
                    ):
                        self.on_limits(frame.get("params", {}))
                    else:
                        self.events.put_nowait(frame)
        finally:
            for task in tuple(self.approval_tasks):
                task.cancel()
            for future in tuple(self.pending.values()):
                if not future.done():
                    future.set_exception(ConnectionError(self.failure()))
            self.events.put_nowait(None)

    async def _reverse(self, frame):
        method, p = frame["method"], frame.get("params", {})
        result = None
        scoped = (not p.get("threadId") or p["threadId"] == self.sid) and (
            not p.get("turnId") or p["turnId"] == self.turn_id
        )
        allow = self.approve if scoped else None
        question = getattr(self, "question", None) if scoped else None
        if method == "item/fileChange/requestApproval":
            p = {**p, "changes": self.file_items.get(p.get("itemId"), [])}
        if method in ("item/commandExecution/requestApproval", "item/fileChange/requestApproval"):
            from .approval_rules import proposed_prefix

            offered = p.get("availableDecisions")
            values = (
                offered if isinstance(offered, list) else ["accept", "acceptForSession", "decline", "cancel"]
            )
            labels = {
                "accept": ("允许一次", "allowOnce"),
                "acceptForSession": ("本会话允许", "allowSession"),
                "decline": ("拒绝", "rejectOnce"),
                "cancel": ("取消", "rejectOnce"),
            }
            options = [
                {"id": v, "label": labels[v][0], "kind": labels[v][1]}
                for v in values
                if isinstance(v, str) and v in labels
            ]
            prefix = proposed_prefix(p)
            if (
                prefix
                and method == "item/commandExecution/requestApproval"
                and (
                    offered is None
                    or any(isinstance(v, dict) and "acceptWithExecpolicyAmendment" in v for v in values)
                )
            ):
                options.append(
                    {"id": "allowPrefix", "kind": "allowPrefix", "label": "按命令前缀允许", "prefix": prefix}
                )
            decision = await allow(method, p, options) if allow and options else None
            result = {"decision": decision or "decline"}
        elif method == "item/permissions/requestApproval":
            options = [
                {"id": "allow", "label": "仅本轮允许", "kind": "allowOnce"},
                {"id": "deny", "label": "拒绝", "kind": "rejectOnce"},
            ]
            decision = await allow(method, p, options) if allow else None
            result = {
                "permissions": p.get("permissions", {}) if decision == "allow" else {},
                "scope": "turn",
            }
        elif method == "mcpServer/elicitation/request":
            result = await question(method, p) if question else {"action": "cancel", "content": None}
            result = {**result, "_meta": None}
        elif method == "item/tool/requestUserInput":
            result = await question(method, p) if question else {"answers": {}}
        response = {"id": frame["id"]}
        if result is None:
            response["error"] = {"code": -32601, "message": "Unsupported client method"}
        else:
            response["result"] = result
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            await self.send(response)

    async def setup(self, sid, model, writable):
        settings = getattr(self, "settings", {})
        effort = settings.get("reasoningEffort")
        self.ultra_effort = None
        if settings.get("ultraMode") and effort == "max":
            async for entry in codex_model_rows(self):
                if entry["model"] == model:
                    effort = codex_max_effort(entry.get("supportedReasoningEfforts", []))
                    break
            self.ultra_effort = effort
        params = {
            "model": model,
            "cwd": str(self.cwd),
            "approvalPolicy": settings.get("approvalPolicy", "untrusted" if writable else "never"),
            "approvalsReviewer": settings.get("approvalsReviewer", "user"),
            "sandbox": settings.get("accessMode", "workspace-write" if writable else "read-only"),
        }
        if sid:
            params.update(threadId=sid, excludeTurns=True)
        elif getattr(self, "project_id", None):
            params["projectId"] = self.project_id
        if effort:
            params["config"] = {"model_reasoning_effort": effort}
        if os.name == "nt" and params["sandbox"] == "workspace-write":
            config = (await self.request("config/read", {"cwd": str(self.cwd), "includeLayers": False}))[
                "config"
            ]
            if (config.get("windows") or {}).get("sandbox") is None:
                params.setdefault("config", {})["windows"] = {"sandbox": "unelevated"}
        data = await self.request("thread/resume" if sid else "thread/start", params)
        self.sid = data["thread"]["id"]
        self.reported_cwd = data.get("cwd") or data["thread"].get("cwd")
        self.model = data.get("model")
        if self.model != model:
            raise NativeFailure(f"请求模型 {model}，实际返回 {self.model}")
        actual_access = {
            "readOnly": "read-only",
            "workspaceWrite": "workspace-write",
            "dangerFullAccess": "danger-full-access",
        }.get((data.get("sandbox") or {}).get("type"))
        self.applied = {
            "model": self.model,
            "reasoningEffort": data.get("reasoningEffort"),
            "accessMode": actual_access,
            "approvalPolicy": data.get("approvalPolicy"),
            "approvalsReviewer": data.get("approvalsReviewer"),
        }
        if (actual_access, data.get("approvalPolicy"), data.get("approvalsReviewer")) != (
            params["sandbox"],
            params["approvalPolicy"],
            params["approvalsReviewer"],
        ):
            raise NativeFailure("Codex 未确认请求的沙箱或审批设置")
        if effort and self.applied["reasoningEffort"] != effort:
            await self.request("thread/settings/update", {"threadId": self.sid, "effort": effort})
            observed = (await self.request("thread/read", {"threadId": self.sid, "includeTurns": False}))[
                "thread"
            ]
            self.applied["reasoningEffort"] = observed.get("reasoningEffort")
            if self.applied["reasoningEffort"] != effort:
                raise NativeFailure("Codex 未确认请求的思考等级")
        return self.sid

    async def run(self, text, update, approve):
        if mark_started := getattr(self, "before_first_turn", None):
            mark_started()
            self.before_first_turn = None
        self.approve = approve
        params = {"threadId": self.sid, "input": [{"type": "text", "text": text}]}
        effort = getattr(self, "settings", {}).get("reasoningEffort")
        if effort:
            params["effort"] = effort
        params["summary"] = "detailed"
        if self.model:
            params["model"]=self.model
        params.update(getattr(self, "turn_overrides", {}))
        if self.ultra_effort is not None:
            params["effort"] = self.ultra_effort
        try:
            if getattr(self, "review_context", None):
                try:
                    result = await self.request(
                        "review/start",
                        {
                            "threadId": self.sid,
                            "delivery": "inline",
                            "target": {"type": "custom", "instructions": text},
                        },
                    )
                except RpcRejected as exc:
                    if exc.code != -32601:
                        raise
                    result = await self.request("turn/start", params)
            else:
                result = await self.request("turn/start", params)
        except RpcRejected as exc:
            if exc.code not in (-32602, -32600):
                raise
            if "outputschema" in str(exc).lower() and "outputSchema" in params:
                params.pop("outputSchema")
            elif "summar" in str(exc).lower():
                params.pop("summary", None)
            else:
                raise
            result = await self.request("turn/start", params)
        self.turn_id = result["turn"]["id"]
        await update("started", self.turn_id)
        final, chunks, phases = {}, [], {}
        try:
            while True:
                # 不限回合时长：长任务、等你审批都可能很久没有事件；进程退出时队列里会收到 None。
                frame = await self.events.get()
                if frame is None:
                    raise ConnectionError(self.failure())
                p = frame.get("params", {})
                if p.get("threadId") != self.sid or p.get("turnId", self.turn_id) != self.turn_id:
                    continue
                m = frame.get("method")
                for observation in codex_progress(m, p):
                    await update("process", observation)
                if m == "item/agentMessage/delta":
                    value = p.get("delta", "")
                    if phases.get(p.get("itemId")) in ("commentary", "partial_answer"):
                        await update(
                            "process",
                            progress(
                                "progress",
                                "narration",
                                p.get("itemId"),
                                "公开进度",
                                text=value,
                                append=True,
                            ),
                        )
                    else:
                        chunks.append(value)
                        await update("text", value)
                elif m in ("item/started", "item/completed"):
                    item = p.get("item", {})
                    if item.get("type") == "agentMessage":
                        if item.get("phase"):
                            phases[item["id"]] = item["phase"]
                        if m == "item/completed":
                            final[item["id"]] = item.get("text", "")
                    elif item.get("type") == "exitedReviewMode" and m == "item/completed":
                        final[item["id"]] = item.get("review", "")
                    elif item.get("type") in ("fileChange", "commandExecution", "mcpToolCall"):
                        tool = codex_tool(item, m == "item/completed")
                        status = tool["status"]
                        await update("tool", tool)
                        if item["type"] == "fileChange" and status == "done" and tool.get("detail"):
                            await update(
                                "filePatch",
                                {
                                    "id": item["id"],
                                    "text": tool["detail"],
                                    "fileCount": tool["attributes"].get("fileCount"),
                                },
                            )
                elif m == "turn/diff/updated":
                    await update("diff", p.get("diff", ""))
                elif m == "model/rerouted":
                    self.model = p.get("toModel") or self.model
                elif m == "turn/completed" and p["turn"]["id"] == self.turn_id:
                    turn = p["turn"]
                    if turn["status"] == "interrupted":
                        raise InterruptedError("回合已取消")
                    if turn["status"] != "completed":
                        raise NativeFailure((turn.get("error") or {}).get("message", turn["status"]))
                    terminal = [t for k, t in final.items() if phases.get(k) == "final_answer"]
                    ordinary = [t for k, t in final.items() if phases.get(k) != "commentary"]
                    return (
                        "\n".join(terminal or ordinary or list(final.values())).strip()
                        or "".join(chunks).strip()
                    )
        finally:
            self.turn_id = None
            self.approve = None
            self.file_items.clear()

    async def cancel(self):
        if self.turn_id:
            await self.request("turn/interrupt", {"threadId": self.sid, "turnId": self.turn_id})

    async def completed_answer(self, sid, turn_id, marker):
        data = await self.request("thread/read", {"threadId": sid, "includeTurns": True})
        for turn in data["thread"].get("turns", []):
            if turn.get("status") != "completed" or turn["id"] != turn_id:
                continue
            items = turn.get("items", [])
            if any(marker in str(i.get("content", "")) for i in items if i.get("type") == "userMessage"):
                replies = [i for i in items if i.get("type") == "agentMessage"]
                visible = (
                    [i for i in replies if i.get("phase") == "final_answer"]
                    or [i for i in replies if i.get("phase") != "commentary"]
                    or replies
                )
                return "\n".join(i.get("text", "") for i in visible).strip()
        return None

    async def recorded_status(self, sid, turn_id):
        if not turn_id:
            return None
        data = await self.request("thread/read", {"threadId": sid, "includeTurns": True})
        return next(
            (t.get("status") for t in data["thread"].get("turns", []) if t.get("id") == turn_id), None
        )

    async def native_directory(self, sid):
        data = await self.request("thread/read", {"threadId": sid, "includeTurns": False}, timeout=15)
        return data["thread"].get("cwd")

    async def history(self, sid):
        data = await self.request("thread/read", {"threadId": sid, "includeTurns": True})
        return [
            (
                t["id"],
                i["type"],
                i.get("text")
                or "\n".join(b.get("text", "") for b in i.get("content", []) if isinstance(b, dict)),
            )
            for t in data["thread"].get("turns", [])
            for i in t.get("items", [])
            if i["type"] in ("userMessage", "agentMessage")
        ]

    async def close(self):
        if not self.proc:
            return
        for t in tuple(self.approval_tasks):
            t.cancel()
        self.proc.stdin.close()
        try:
            await asyncio.wait_for(self.proc.wait(), 4)
        except TimeoutError:
            pass
        if self.job:
            self.job.close()
        kill_owned_process(self.proc)
        await self.proc.wait()
        await asyncio.gather(self.reader, *tuple(self.approval_tasks), return_exceptions=True)
        if self.stderr_task:
            await asyncio.gather(self.stderr_task, return_exceptions=True)


async def agy_supports_turbo():
    """Inspect the installed ACP launcher without creating a session or using model quota."""
    try:
        proc = await spawn_external(
            executable("google"),
            "acp",
            "--help",
            stdin=subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            env=_desktop_environment,
        )
    except (OSError, NativeFailure):
        return False
    try:
        output, _ = await asyncio.wait_for(proc.communicate(), 10)
        return proc.returncode == 0 and b"--dangerously-skip-permissions" in output
    except TimeoutError:
        return False
    finally:
        kill_owned_process(proc)
        await proc.communicate()


class Agy:
    def __init__(self, cwd, url=None, token=None, *, command=None):
        self.cwd, self.url, self.token = cwd, url, token
        self.client = AgyAcpClient(
            cwd=cwd,
            process_per_session=True,
            sandbox=True,
            client_name="agents-workbench",
            client_title="Agents",
            client_version=HOST_VERSION,
            agy_path=None if command else executable("google"),
            command=command,
            subprocess_env=_desktop_environment,
            on_session_update=self._event,
            on_permission_request=self._permission,
            on_elicitation=self._elicit,
            collect_thoughts=False,
        )
        self.sid = self.model = self.update = self.approve = None
        self.replay = None
        self.tools = {}
        self.options = []
        self.model_details = []
        self.applied = None
        self.on_applied_change = None
        self.pending_status = deque(maxlen=16)
        self.status_sequence = 0
        self.activity_no = 0
        self.activity_open = False
        self.job = None

    @property
    def proc(self):
        return self.client.proc

    async def start(self):
        settings = getattr(self, "settings", {})
        self.client.sandbox = settings.get("accessMode") != "danger-full-access"
        self.client.dangerously_skip_permissions = (
            settings.get("agyTurbo") is True and settings.get("accessMode") != "read-only"
        )
        self.client.agent_name = settings.get("agentName")
        if getattr(self, "desktop_store", False):
            self.client.extra_args.extend(["--app-data-dir", "antigravity"])
        await self.client.start()
        self.job = OwnedJob(self.proc.pid)

    def mcp(self):
        return (
            [
                {
                    "type": "http",
                    "name": "roundtable",
                    "url": self.url,
                    "headers": [{"name": "Authorization", "value": "Bearer " + self.token}],
                }
            ]
            if self.token
            else []
        )

    async def setup(self, sid, model, writable):
        result = await (
            self.client.resume_session(sid, mcp_servers=self.mcp())
            if sid
            else self.client.new_session(mcp_servers=self.mcp())
        )
        self.sid = result.session_id
        self.reported_cwd = normalize_workspace_path(result.raw["cwd"]) if result.raw.get("cwd") else None
        settings = getattr(self, "settings", {})
        mode = settings.get("agyMode", "default" if writable else "plan")
        effort = settings.get("reasoningEffort")
        opts = await self.client.select_model(
            self.sid, model, thought_level=None if effort == "highest" else effort, mode=mode
        )
        if effort == "highest":
            level = next((o for o in opts if o.id == "thought_level"), None)
            effort = highest_effort(level)
            if effort is not None and level.current_value != effort:
                opts = await self.client.set_config_option(self.sid, level.id, effort)
        if not any((o.id == "model" or o.category == "model") and o.current_value == model for o in opts):
            raise NativeFailure("Antigravity 未确认最终模型")
        if not any(o.id == "mode" and o.current_value == mode for o in opts):
            raise NativeFailure("Agy 未确认工作区权限模式")
        self.model_details = model_details(opts)
        self.options = [m["id"] for m in self.model_details]
        self.model = model
        actual = next((o.current_value for o in opts if o.id == "thought_level"), None)
        if effort and actual != effort:
            raise NativeFailure("Antigravity 未确认请求的思考等级")
        self.applied = {
            "model": model,
            "reasoningEffort": actual,
            "agyMode": mode,
            "agyTurbo": self.client.dangerously_skip_permissions,
            "skipPermissionsFlag": self.client.dangerously_skip_permissions,
            "sandboxFlag": self.client.sandbox,
            "accessMode": settings.get("accessMode", "workspace-write" if writable else "read-only"),
            "accessEvidence": "launchFlagAndNativeMode",
            "agentName": self.client.agent_name,
        }
        return self.sid

    async def _event(self, sid, u):
        if not isinstance(u, dict):
            return
        typ = u.get("sessionUpdate")
        text = content_text(u.get("content"))
        if self.replay is not None:
            if typ in ("user_message_chunk", "agent_message_chunk") and text:
                self.replay.append(("", typ, text))
            return
        if self.sid is not None and sid != self.sid:
            return
        if typ in ("config_option_update", "current_mode_update"):
            values = applied_update(u)
            if self.applied is not None and any(self.applied.get(k) != v for k, v in values.items()):
                if "model" in values and values["model"] != self.model:
                    values.setdefault("reasoningEffort", None)
                self.applied.update(values)
                self.model = self.applied["model"]
                if self.on_applied_change:
                    self.on_applied_change()
                if self.update:
                    self.status_sequence += 1
                    await self.update(
                        "process",
                        progress(
                            "run",
                            "modelChange",
                            self.status_sequence,
                            "原生运行设置已更新",
                            "done",
                            attributes=values,
                        ),
                    )
            return
        if typ in (
            "session_info_update",
            "available_commands_update",
            "notice",
            "compaction",
            "compaction_update",
            "compaction_summary_chunk",
        ):
            self.status_sequence += 1
            event = session_progress(u, self.status_sequence)
            if event and self.update:
                await self.update("process", event)
            elif event:
                # session/new and resume can send these before the first prompt or its session ID reply.
                self.pending_status.append((sid, event))
            return
        if not self.update or sid != self.sid:
            return
        if typ == "agent_thought_chunk":
            if not text:
                return
            if not self.activity_open:
                self.activity_no += 1
                self.activity_open = True
                self.thought_source = self.thought_public = ""
            remaining = DETAIL_LIMIT + 1 - len(self.thought_source)
            if remaining > 0:
                # Sanitize the joined text so a credential split across two frames stays masked.
                self.thought_source += text[:remaining]
                visible = clean(self.thought_source)
                append = visible.startswith(self.thought_public)
                delta = visible[len(self.thought_public) :] if append else visible
                if delta or not append:
                    await self.update(
                        "process",
                        progress(
                            "progress",
                            "summary",
                            self.activity_no,
                            "模型公开摘要",
                            "running",
                            delta,
                            append=append,
                        ),
                    )
                self.thought_public = visible
            return
        if self.activity_open and typ in (
            "tool_call",
            "tool_call_update",
            "plan",
            "agent_message_chunk",
        ):
            self.activity_open = False
            self.thought_source = self.thought_public = ""
            await self.update(
                "process", progress("progress", "summary", self.activity_no, "模型公开摘要", "done")
            )
        if typ == "agent_message_chunk" and text:
            await self.update("text", text)
        event = acp_plan_or_usage(u)
        if event:
            await self.update("process", event)
        if typ in ("tool_call", "tool_call_update"):
            tool, patch = acp_tool(u, self.tools)
            if tool:
                await self.update("tool", tool)
            if patch:
                await self.update(
                    "filePatch",
                    {
                        "id": u.get("toolCallId"),
                        "text": patch,
                        "fileCount": tool["attributes"].get("fileCount"),
                    },
                )

    async def _elicit(self, p):
        if getattr(self, "question", None) and (not p.get("sessionId") or p["sessionId"] == self.sid):
            return await self.question("elicitation/create", p)
        return {"action": "cancel", "content": None}

    async def _permission(self, req):
        options = [
            {
                "id": o.option_id,
                "label": o.name,
                "kind": PERMISSIONS[o.kind],
            }
            for o in req.options
            if o.kind in PERMISSIONS
        ]
        decision = (
            await self.approve("session/request_permission", req.tool_call, options)
            if self.approve and options
            else None
        )
        return {
            "outcome": {"outcome": "selected", "optionId": decision} if decision else {"outcome": "cancelled"}
        }

    async def run(self, text, update, approve):
        self.update, self.approve = update, approve
        self.tools.clear()
        self.activity_open = False
        self.activity_no = 0
        try:
            await update("started", self.sid)
            while self.pending_status:
                sid, event = self.pending_status.popleft()
                if self.sid == sid:
                    await update("process", event)
            prompt = text
            for attempt in range(len(AGY_RETRY_DELAYS) + 1):
                # 不限回合时长：成员可以长时间检索、等你审批，需要时由你手动停止。
                result = await self.client.prompt(self.sid, prompt, timeout=None)
                usage = {
                    k: v
                    for k, v in (result.usage or {}).items()
                    if k
                    in ("inputTokens", "outputTokens", "totalTokens", "cachedReadTokens", "cachedWriteTokens")
                    and type(v) is int
                }
                if type((result.usage or {}).get("thoughtTokens")) is int:
                    usage["reasoningOutputTokens"] = result.usage["thoughtTokens"]
                if usage:
                    await update(
                        "process", progress("usage", "tokens", "usage", "本轮用量", "done", attributes=usage)
                    )
                if result.stop_reason == "cancelled":
                    raise InterruptedError("回合已取消")
                if result.stop_reason != "end_turn":
                    raise NativeFailure(result.stop_reason)
                answer = result.text.strip()
                if not agy_transient_notice(answer):
                    return answer
                if attempt == len(AGY_RETRY_DELAYS):
                    raise NativeFailure(f"Antigravity 连接服务失败，已自动重试 {attempt} 次：{answer}")
                delay = AGY_RETRY_DELAYS[attempt]
                await update(
                    "process",
                    progress(
                        "progress",
                        "narration",
                        f"agy-retry-{attempt + 1}",
                        "自动重试",
                        "done",
                        f"Antigravity 报告网络中断（{answer}），{delay} 秒后自动重试第 {attempt + 1} 次。",
                    ),
                )
                await asyncio.sleep(delay)
                prompt = AGY_RESUME
        finally:
            self.update = self.approve = None
            self.thought_source = self.thought_public = ""
            self.tools.clear()

    async def cancel(self):
        if self.sid:
            await self.client.cancel_turn(self.sid)

    async def native_directory(self, sid):
        return (await self.native_directories([sid])).get(sid)

    async def native_directories(self, sessions):
        remaining = set(sessions)
        found = {}
        cursor = None
        seen = set()
        while remaining:
            rows, cursor = await self.client.list_sessions(cursor=cursor, filter_locally=False, timeout=12)
            for entry in rows:
                if entry.session_id in remaining:
                    found[entry.session_id] = entry.normalized_cwd or None
                    remaining.remove(entry.session_id)
            if not cursor or cursor in seen:
                break
            seen.add(cursor)
        return found

    async def history(self, sid):
        self.replay = []
        try:
            await self.client.load_session(sid, mcp_servers=self.mcp())
            return self.replay
        finally:
            self.replay = None

    async def close(self):
        try:
            await self.client.close()
        finally:
            if self.job:
                self.job.close()


def adapter(vendor, cwd, url=None, token=None):
    if vendor == "deepseek":
        from .deepseek import DeepSeekHarness

        return DeepSeekHarness(cwd, url, token)
    if vendor == "manual":
        from .manual_seat import ManualSeat

        return ManualSeat(cwd, url, token)
    if vendor not in ("openai", "google"):
        raise NativeFailure(f"未知原生运行时：{vendor}")
    return (Codex if vendor == "openai" else Agy)(cwd, url, token)
