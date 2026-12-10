"""Deadlock-free async Python client for official `agy acp` (ACP v1 over stdio)."""

from __future__ import annotations

import asyncio
import logging
import json
import os
import subprocess
from collections import deque
from collections.abc import Awaitable, Callable
from typing import Any

from .models import (
    AcpError,
    AcpRpcError,
    AcpTransportError,
    ConfigOption,
    McpHttpServer,
    McpStdioServer,
    PermissionRequest,
    PromptTurnResult,
    SessionInfo,
    SessionSetupResult,
)
from .paths import find_agy_binary, normalize_workspace_path, same_workspace
from .processes import kill_owned_process, spawn_external

NotificationHandler = Callable[[str, dict[str, Any]], Awaitable[None] | None]
PermissionHandler = Callable[[PermissionRequest], Awaitable[dict[str, Any]]]
ElicitationHandler = Callable[[dict[str, Any]], Awaitable[dict[str, Any]]]


def build_default_client_capabilities(
    *,
    terminal_auth: bool = True,
    elicitation_form: bool = True,
    elicitation_url: bool = True,
    plan: bool = True,
    boolean_config_options: bool = True,
    compaction: bool = True,
    notices: bool = True,
    subagents: bool = True,
) -> dict[str, Any]:
    """Build standard ACP v1 clientCapabilities for a local UI / workbench.

    Intentionally omits `fs` and `terminal` by default so `agy acp` uses its own
    built-in file and terminal execution tools (with native permission checks).
    """
    caps: dict[str, Any] = {
        "auth": {"terminal": terminal_auth},
    }
    elic: dict[str, Any] = {}
    if elicitation_form:
        elic["form"] = {}
    if elicitation_url:
        elic["url"] = {}
    if elic:
        caps["elicitation"] = elic
    if plan:
        caps["plan"] = {}

    session_caps: dict[str, Any] = {}
    if boolean_config_options:
        session_caps["configOptions"] = {"boolean": {}}
    if compaction:
        session_caps["compaction"] = {}
    if notices:
        session_caps["notices"] = {}
    if session_caps:
        caps["session"] = session_caps
    if subagents:
        caps["subagents"] = {}
    return caps


class AgyAcpClient:
    """Async ACP v1 client managing an official unmodified `agy acp` subprocess.

    Key properties:
      - Concurrent reader/writer loop so server-initiated `session/request_permission`
        and `elicitation/create` never deadlock an active `session/prompt` turn.
      - Continuous `stderr` draining into a bounded ring buffer to prevent Windows
        anonymous pipe backpressure stalls.
      - Automatic `session/request_permission` cancellation handling on `cancel_turn()`.
      - Strict UTF-8 NDJSON framing.
    """

    def __init__(
        self,
        *,
        cwd: str | os.PathLike[str],
        client_name: str = "local-agents-workbench",
        client_title: str = "Local Agents Workbench",
        client_version: str = "0.1.0",
        agy_path: str | os.PathLike[str] | None = None,
        command: list[str] | None = None,
        process_per_session: bool = False,
        sandbox: bool = False,
        dangerously_skip_permissions: bool = False,
        add_dirs: list[str] | None = None,
        agent_name: str | None = None,
        log_file: str | None = None,
        disable_telemetry: bool = False,
        extra_args: list[str] | None = None,
        on_session_update: NotificationHandler | None = None,
        on_permission_request: PermissionHandler | None = None,
        on_elicitation: ElicitationHandler | None = None,
        stderr_max_lines: int = 500,
        collect_thoughts: bool = True,
        subprocess_env: dict[str, str] | None = None,
    ) -> None:
        self.cwd = os.path.abspath(os.fspath(cwd))
        self.subprocess_env = subprocess_env
        self.collect_thoughts = collect_thoughts
        self.client_info = {
            "name": client_name,
            "title": client_title,
            "version": client_version,
        }
        self.command=list(command) if command else None
        self.agy_path = self.command[0] if self.command else find_agy_binary(agy_path)
        self.process_per_session = process_per_session
        self.sandbox = sandbox
        self.dangerously_skip_permissions = dangerously_skip_permissions
        self.add_dirs = list(add_dirs or [])
        self.agent_name = agent_name
        self.log_file = log_file
        self.disable_telemetry = disable_telemetry
        self.extra_args = list(extra_args or [])

        self.on_session_update = on_session_update
        self.on_permission_request = on_permission_request
        self.on_elicitation = on_elicitation

        self.proc: asyncio.subprocess.Process | None = None
        self._next_id = 1
        self._write_lock = asyncio.Lock()
        self._pending_requests: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self._reverse_tasks=set()
        self._active_perm_tasks: dict[str, set[tuple[int | str, asyncio.Task[None]]]] = {}
        self._stdout_task: asyncio.Task[None] | None = None
        self._stderr_task: asyncio.Task[None] | None = None
        self._stderr_ring: deque[str] = deque(maxlen=stderr_max_lines)

        self.init_result: dict[str, Any] = {}
        self.agent_capabilities: dict[str, Any] = {}
        self.auth_methods: list[dict[str, Any]] = []

        # Per-session active prompt turn accumulators (for convenience in `prompt()`)
        self._turn_accumulators: dict[str, dict[str, Any]] = {}

    @property
    def stderr_lines(self) -> list[str]:
        return list(self._stderr_ring)

    @property
    def is_running(self) -> bool:
        return self.proc is not None and self.proc.returncode is None

    def build_command(self) -> list[str]:
        if self.command:return list(self.command)
        cmd = [self.agy_path, "acp"]
        if self.process_per_session:
            cmd.append("--process-per-session")
        if self.sandbox:
            cmd.append("--sandbox")
        if self.dangerously_skip_permissions:
            cmd.append("--dangerously-skip-permissions")
        if self.agent_name:
            cmd.extend(["--agent", self.agent_name])
        if self.log_file:
            cmd.extend(["--log-file", self.log_file])
        if self.disable_telemetry:
            cmd.append("--disable-telemetry")
        for d in self.add_dirs:
            cmd.extend(["--add-dir", os.path.abspath(d)])
        cmd.extend(self.extra_args)
        return cmd

    async def start(self, *, client_capabilities: dict[str, Any] | None = None, timeout: float = 30.0) -> dict[str, Any]:
        """Spawn `agy acp` and perform the ACP v1 `initialize` handshake."""
        if self.is_running:
            raise AcpError("AgyAcpClient is already running.")

        cmd = self.build_command()
        self.proc = await spawn_external(
            *cmd,
            cwd=self.cwd,
            env=self.subprocess_env,
            creationflags=getattr(subprocess,"CREATE_NO_WINDOW",0),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            limit=32 * 1024 * 1024,
        )
        self._stdout_task = asyncio.create_task(self._read_stdout_loop(), name="agy-acp-stdout")
        self._stderr_task = asyncio.create_task(self._read_stderr_loop(), name="agy-acp-stderr")

        caps = client_capabilities if client_capabilities is not None else build_default_client_capabilities()
        try:
            result = await self.request(
                "initialize",
                {
                    "protocolVersion": 1,
                    "clientCapabilities": caps,
                    "clientInfo": self.client_info,
                },
                timeout=timeout,
            )
        except BaseException:
            await self.close()
            raise
        self.init_result = result
        self.agent_capabilities = dict(result.get("agentCapabilities") or {})
        self.auth_methods = list(result.get("authMethods") or [])
        return result

    async def close(self) -> None:
        """Gracefully close stdin and terminate the `agy acp` subprocess."""
        for task in list(self._reverse_tasks):task.cancel()
        await asyncio.gather(*tuple(self._reverse_tasks),return_exceptions=True)
        if self.proc and self.proc.stdin:
            try:
                self.proc.stdin.close()
                await asyncio.wait_for(self.proc.stdin.wait_closed(), timeout=2.5)
            except Exception:
                pass

        if self.proc and self.proc.returncode is None:
            try:
                await asyncio.wait_for(self.proc.wait(), timeout=2.5)
            except asyncio.TimeoutError:
                try:
                    self.proc.terminate()
                    await asyncio.wait_for(self.proc.wait(), timeout=2.5)
                except (TimeoutError, ProcessLookupError):
                    pass

        if self.proc:
            kill_owned_process(self.proc)
            if os.name == "posix":
                await self.proc.wait()

        for task in (self._stdout_task, self._stderr_task):
            if task and not task.done():
                task.cancel()
                try:
                    await task
                except asyncio.CancelledError:
                    pass

        for fut in self._pending_requests.values():
            if not fut.done():
                fut.set_exception(AcpTransportError("ACP client closed before response arrived."))
        self._pending_requests.clear()

    async def __aenter__(self) -> "AgyAcpClient":
        await self.start()
        return self

    async def __aexit__(self, exc_type, exc, tb) -> None:
        await self.close()

    # ------------------------------------------------------------------
    # Low-level JSON-RPC 2.0 transport
    # ------------------------------------------------------------------

    async def _send_json(self, payload: dict[str, Any]) -> None:
        if not self.proc or not self.proc.stdin:
            raise AcpTransportError("ACP subprocess is not running.")
        data = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
        async with self._write_lock:
            self.proc.stdin.write(data)
            await self.proc.stdin.drain()

    async def request(
        self, method: str, params: dict[str, Any], *, timeout: float | None = 60.0
    ) -> dict[str, Any]:
        """Send a JSON-RPC request; `timeout=None` waits until the reply or the process exits."""
        req_id = self._next_id
        self._next_id += 1
        fut: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
        self._pending_requests[req_id] = fut
        try:
            await self._send_json({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
            msg = await asyncio.wait_for(fut, timeout=timeout)
        finally:
            self._pending_requests.pop(req_id, None)

        if "error" in msg and msg["error"] is not None:
            err = msg["error"]
            raise AcpRpcError(int(err.get("code", -32603)), str(err.get("message", "Unknown error")), err.get("data"))
        return dict(msg.get("result") or {})

    async def notify(self, method: str, params: dict[str, Any]) -> None:
        await self._send_json({"jsonrpc": "2.0", "method": method, "params": params})

    async def _read_stderr_loop(self) -> None:
        assert self.proc and self.proc.stderr
        while True:
            raw = await self.proc.stderr.readline()
            if not raw:
                break
            self._stderr_ring.append(raw.decode("utf-8", errors="replace").rstrip("\r\n"))

    async def _read_stdout_loop(self) -> None:
        assert self.proc and self.proc.stdout
        while True:
            raw = await self.proc.stdout.readline()
            if not raw:
                for task in list(self._reverse_tasks):task.cancel()
                for fut in self._pending_requests.values():
                    if not fut.done():
                        fut.set_exception(AcpTransportError("`agy acp` stdout closed unexpectedly."))
                break

            line = raw.decode("utf-8", errors="replace").strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                self._stderr_ring.append(f"[non-json stdout] {line}")
                continue

            # 1. Response to client request
            if "id" in msg and "method" not in msg:
                fut = self._pending_requests.get(msg["id"])
                if fut and not fut.done():
                    fut.set_result(msg)
                continue

            # 2. Server-initiated request (must reply without blocking stdout reader)
            if "id" in msg and "method" in msg:
                task = asyncio.create_task(self._dispatch_server_request(msg))
                self._reverse_tasks.add(task)
                task.add_done_callback(self._reverse_done)
                if msg["method"] == "session/request_permission":
                    sid = str((msg.get("params") or {}).get("sessionId", ""))
                    entry = (msg["id"], task)
                    self._active_perm_tasks.setdefault(sid, set()).add(entry)
                    task.add_done_callback(lambda _t, s=sid, e=entry: self._active_perm_tasks.get(s, set()).discard(e))
                continue

            # 3. Server-initiated notification (session/update, elicitation/complete, etc.)
            await self._dispatch_notification(msg)

    async def _dispatch_notification(self, msg: dict[str, Any]) -> None:
        method = msg.get("method")
        params = msg.get("params")
        if (
            method == "session/update"
            and isinstance(params, dict)
            and isinstance(params.get("update"), dict)
        ):
            sid = str(params.get("sessionId", ""))
            update = params["update"]
            self._accumulate_turn_update(sid, update)
            if self.on_session_update:
                res = self.on_session_update(sid, update)
                if asyncio.iscoroutine(res):
                    await res

    def _accumulate_turn_update(self, session_id: str, update: dict[str, Any]) -> None:
        acc = self._turn_accumulators.get(session_id)
        if not acc:
            return
        kind = update.get("sessionUpdate")
        if kind == "agent_message_chunk":
            content = update.get("content") or {}
            if (
                isinstance(content, dict)
                and content.get("type") == "text"
                and isinstance(content.get("text"), str)
            ):
                acc["text"].append(content["text"])
        elif kind == "agent_thought_chunk" and self.collect_thoughts:
            content = update.get("content") or {}
            if (
                isinstance(content, dict)
                and content.get("type") == "text"
                and isinstance(content.get("text"), str)
            ):
                acc["thoughts"].append(content["text"])
        elif kind == "tool_call":
            tc_id = str(update.get("toolCallId", ""))
            acc["tool_calls"][tc_id] = dict(update)
        elif kind == "tool_call_update":
            tc_id = str(update.get("toolCallId", ""))
            existing = acc["tool_calls"].setdefault(tc_id, {"toolCallId": tc_id})
            for k, v in update.items():
                if v is not None:
                    existing[k] = v

    def _reverse_done(self,task):
        self._reverse_tasks.discard(task)
        if not task.cancelled() and task.exception():
            logging.getLogger(__name__).warning("Unexpected ACP reverse RPC failure (%s)",type(task.exception()).__name__)

    async def _reply(self,payload):
        try:await self._send_json(payload)
        except (OSError,ConnectionError,AcpTransportError):
            # No recipient remains. Retrying a reverse RPC on another connection would be incorrect.
            return

    async def _dispatch_server_request(self, msg: dict[str, Any]) -> None:
        req_id = msg["id"]
        method = msg["method"]
        params = dict(msg.get("params") or {})

        try:
            if method == "session/request_permission":
                req = PermissionRequest.from_rpc(req_id, params)
                if self.on_permission_request:
                    result = await self.on_permission_request(req)
                else:
                    result = {"outcome": {"outcome": "cancelled"}}
                await self._reply({"jsonrpc": "2.0", "id": req_id, "result": result})
                return

            if method == "elicitation/create":
                if self.on_elicitation:
                    result = await self.on_elicitation(params)
                else:
                    result = {"action": "cancel"}
                await self._reply({"jsonrpc": "2.0", "id": req_id, "result": result})
                return

            await self._reply(
                {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Method not found: {method}"}}
            )
        except asyncio.CancelledError:
            if method == "session/request_permission":
                await self._reply({"jsonrpc": "2.0", "id": req_id, "result": {"outcome": {"outcome": "cancelled"}}})
            raise
        except Exception as exc:
            await self._reply(
                {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32603, "message": str(exc)}}
            )

    # ------------------------------------------------------------------
    # High-level ACP v1 methods
    # ------------------------------------------------------------------

    def _session_caps(self) -> dict[str, Any]:
        return dict(self.agent_capabilities.get("sessionCapabilities") or {})

    @staticmethod
    def _serialize_mcp_servers(
        mcp_servers: list[McpStdioServer | McpHttpServer | dict[str, Any]] | None,
    ) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        for item in mcp_servers or []:
            if isinstance(item, (McpStdioServer, McpHttpServer)):
                out.append(item.to_acp())
            else:
                out.append(dict(item))
        return out

    @staticmethod
    def _parse_session_setup(session_id: str, result: dict[str, Any]) -> SessionSetupResult:
        opts = ConfigOption.from_list(result.get("configOptions"))
        tier_name = (
            ((result.get("_meta") or {}).get("antigravity") or {}).get("tier") or {}
        ).get("name")
        return SessionSetupResult(
            session_id=session_id,
            config_options=opts,
            tier_name=tier_name,
            raw=result,
        )

    async def authenticate(self, method_id: str = "oauth-personal", *, timeout: float = 120.0) -> dict[str, Any]:
        return await self.request("authenticate", {"methodId": method_id}, timeout=timeout)

    async def logout(self) -> dict[str, Any]:
        return await self.request("logout", {})

    async def new_session(
        self,
        *,
        cwd: str | os.PathLike[str] | None = None,
        mcp_servers: list[McpStdioServer | McpHttpServer | dict[str, Any]] | None = None,
        additional_directories: list[str] | None = None,
        timeout: float = 30.0,
    ) -> SessionSetupResult:
        params: dict[str, Any] = {
            "cwd": os.path.abspath(os.fspath(cwd)) if cwd else self.cwd,
            "mcpServers": self._serialize_mcp_servers(mcp_servers),
        }
        if additional_directories and "additionalDirectories" in self._session_caps():
            params["additionalDirectories"] = [os.path.abspath(p) for p in additional_directories]
        result = await self.request("session/new", params, timeout=timeout)
        return self._parse_session_setup(str(result["sessionId"]), result)

    async def list_sessions(
        self,
        *,
        cwd: str | os.PathLike[str] | None = None,
        filter_locally: bool = True,
        cursor: str | None = None,
        timeout: float = 20.0,
    ) -> tuple[list[SessionInfo], str | None]:
        """List known sessions.

        Note: `agy acp v1.5.18` may return sessions from other workspaces even when `cwd`
        is passed, and mixes native Windows paths with URI-encoded `/c%3A/...` paths.
        When `cwd` is given and `filter_locally=True`, results are filtered using
        `same_workspace()` after path normalization.
        """
        params: dict[str, Any] = {}
        abs_cwd = os.path.abspath(os.fspath(cwd)) if cwd else None
        if abs_cwd:
            params["cwd"] = abs_cwd
        if cursor:
            params["cursor"] = cursor

        result = await self.request("session/list", params, timeout=timeout)
        sessions: list[SessionInfo] = []
        for s in result.get("sessions") or []:
            raw_cwd = str(s.get("cwd", ""))
            norm_cwd = normalize_workspace_path(raw_cwd)
            if abs_cwd and filter_locally and not same_workspace(raw_cwd, abs_cwd):
                continue
            sessions.append(
                SessionInfo(
                    session_id=str(s["sessionId"]),
                    cwd=raw_cwd,
                    normalized_cwd=norm_cwd,
                    title=s.get("title"),
                    updated_at=s.get("updatedAt"),
                    additional_directories=list(s.get("additionalDirectories") or []),
                    meta=dict(s.get("_meta") or {}),
                )
            )
        return sessions, result.get("nextCursor")

    async def load_session(
        self,
        session_id: str,
        *,
        cwd: str | os.PathLike[str] | None = None,
        mcp_servers: list[McpStdioServer | McpHttpServer | dict[str, Any]] | None = None,
        additional_directories: list[str] | None = None,
        timeout: float = 45.0,
    ) -> SessionSetupResult:
        """Restore an existing session AND replay its history via `on_session_update`."""
        params: dict[str, Any] = {
            "sessionId": session_id,
            "cwd": os.path.abspath(os.fspath(cwd)) if cwd else self.cwd,
            "mcpServers": self._serialize_mcp_servers(mcp_servers),
        }
        if additional_directories and "additionalDirectories" in self._session_caps():
            params["additionalDirectories"] = [os.path.abspath(p) for p in additional_directories]
        result = await self.request("session/load", params, timeout=timeout)
        return self._parse_session_setup(session_id, result)

    async def resume_session(
        self,
        session_id: str,
        *,
        cwd: str | os.PathLike[str] | None = None,
        mcp_servers: list[McpStdioServer | McpHttpServer | dict[str, Any]] | None = None,
        additional_directories: list[str] | None = None,
        timeout: float = 30.0,
    ) -> SessionSetupResult:
        """Restore an existing session WITHOUT replaying historical updates."""
        params: dict[str, Any] = {
            "sessionId": session_id,
            "cwd": os.path.abspath(os.fspath(cwd)) if cwd else self.cwd,
            "mcpServers": self._serialize_mcp_servers(mcp_servers),
        }
        if additional_directories and "additionalDirectories" in self._session_caps():
            params["additionalDirectories"] = [os.path.abspath(p) for p in additional_directories]
        result = await self.request("session/resume", params, timeout=timeout)
        return self._parse_session_setup(session_id, result)

    async def close_session(self, session_id: str, *, timeout: float = 15.0) -> None:
        """Idempotently close an active session (`-32002` treated as already closed)."""
        try:
            await self.request("session/close", {"sessionId": session_id}, timeout=timeout)
        except AcpRpcError as exc:
            if not exc.is_not_found:
                raise

    async def set_config_option(
        self,
        session_id: str,
        config_id: str,
        value: str | bool,
        *,
        timeout: float = 20.0,
    ) -> list[ConfigOption]:
        """Set a session config option (`model`, `thought_level`, `mode`, etc.).

        Returns the complete updated `configOptions` list from the server.
        """
        params: dict[str, Any] = {
            "sessionId": session_id,
            "configId": config_id,
            "value": value,
        }
        if isinstance(value, bool):
            params["type"] = "boolean"
        result = await self.request("session/set_config_option", params, timeout=timeout)
        return ConfigOption.from_list(result.get("configOptions"))

    async def select_model(
        self,
        session_id: str,
        model_value: str,
        *,
        thought_level: str | None = None,
        mode: str | None = None,
    ) -> list[ConfigOption]:
        """Explicitly set model (and optionally thought_level/mode) and verify server confirmation.

        IMPORTANT: Live testing on `agy acp v1.5.18` confirmed that `session/load` and
        `session/resume` after a restart reset `model`, `thought_level`, and `mode` back
        to CLI defaults (e.g. `gemini-4-neon` / `high` / `default`). Always call this
        method after `new_session()`, `load_session()`, AND `resume_session()`.
        """
        opts = await self.set_config_option(session_id, "model", model_value)
        model_opt = next((o for o in opts if o.id == "model" or o.category == "model"), None)
        if not model_opt or model_opt.current_value != model_value:
            actual = model_opt.current_value if model_opt else None
            raise AcpError(f"Requested model `{model_value}`, but server confirmed `{actual}`.")
        if thought_level is not None:
            opts = await self.set_config_option(session_id, "thought_level", thought_level)
        if mode is not None:
            opts = await self.set_config_option(session_id, "mode", mode)
        return opts

    async def prompt(
        self,
        session_id: str,
        content: str | list[dict[str, Any]],
        *,
        timeout: float | None = 300.0,
    ) -> PromptTurnResult:
        """Send a prompt turn and wait until the agent returns its `stopReason`."""
        blocks = [{"type": "text", "text": content}] if isinstance(content, str) else list(content)
        self._turn_accumulators[session_id] = {"text": [], "thoughts": [], "tool_calls": {}}
        try:
            result = await self.request(
                "session/prompt",
                {"sessionId": session_id, "prompt": blocks},
                timeout=timeout,
            )
            acc = self._turn_accumulators.get(session_id) or {"text": [], "thoughts": [], "tool_calls": {}}
            return PromptTurnResult(
                session_id=session_id,
                stop_reason=str(result.get("stopReason", "")),
                text="".join(acc["text"]),
                thoughts="".join(acc["thoughts"]),
                tool_calls=list(acc["tool_calls"].values()),
                usage=dict(result.get("usage") or {}),
                raw=result,
            )
        finally:
            self._turn_accumulators.pop(session_id, None)

    async def cancel_turn(self, session_id: str) -> None:
        """Cancel an active turn and resolve all pending permission requests as cancelled."""
        for _req_id, task in list(self._active_perm_tasks.get(session_id, set())):
            if not task.done():
                task.cancel()
        await self.notify("session/cancel", {"sessionId": session_id})
