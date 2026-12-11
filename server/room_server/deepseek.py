"""DeepSeek Harness' installed ACP profile, native settings, and scoped roundtable MCP."""

import json
import os
import re
import shutil
import tempfile
from contextlib import suppress
from pathlib import Path

from agy_acp import AcpError, AcpRpcError
from agy_acp.processes import external_environment

from . import native
from .agent_settings import ACCESS, highest_effort, model_option
from .file_store import ApiError
from .native import Agy, NativeFailure, OwnedJob, progress


def find_dsh():
    override = os.environ.get("AGENTS_DSH_EXE")
    if override:
        path = Path(override)
        if path.is_absolute() and path.is_file():
            return str(path)
        raise NativeFailure("AGENTS_DSH_EXE 指向的 DeepSeek Harness CLI 不存在")
    path = shutil.which("dsh")
    if not path and os.name == "nt":
        for base in (os.environ.get("LOCALAPPDATA"), os.environ.get("ProgramFiles")):
            if base:
                for parent in (Path(base) / "Programs", Path(base)):
                    candidate = (
                        parent / "DeepSeek Harness/resources/runtime/cli/bin/dsh.cmd"
                    )
                    if candidate.is_file():
                        return str(candidate)
    if not path:
        raise NativeFailure(
            "找不到 DeepSeek Harness，请安装桌面版或设置 AGENTS_DSH_EXE"
        )
    return path


def launch_args(executable, args):
    path = Path(executable)
    env = external_environment(native._desktop_environment)
    for name in ("DSH_HOME", "DEEPSEEK_BASE_URL", "DEEPSEEK_API_KEY"):
        if name in os.environ:
            env[name] = os.environ[name]
    # Use the same entry point as the official desktop shim, owning the actual process.
    if path.name.lower() == "deepseek harness.exe":
        root = path.parent
    elif path.name.lower() == "dsh.cmd" and len(path.parents) >= 5:
        root = path.parents[4]
    else:
        root = None
    if (
        root
        and (root / "DeepSeek Harness.exe").is_file()
        and (root / "resources/app.asar").is_file()
    ):
        env["ELECTRON_RUN_AS_NODE"] = "1"
        entry = (
            root
            / "resources/app.asar/dsh/node_modules/@deepseek-ai/dsh-desktop-host/lib/cli.js"
        )
        return [
            str(root / "DeepSeek Harness.exe"),
            "--expose-internals",
            str(entry),
            *args,
        ], env
    return [str(path), *args], env


def model_id(wire):
    """Keep third-party provider routes distinct; expose official models by their familiar names."""
    try:
        value = json.loads(wire)
    except (ValueError, TypeError):
        return wire
    if (
        isinstance(value, list)
        and len(value) == 2
        and value[0] == "deepseek-official"
        and isinstance(value[1], str)
    ):
        return value[1]
    return wire


def effort_option(options):
    return next(
        (
            o
            for o in options
            if o.id == "reasoning_effort" or o.category == "thought_level"
        ),
        None,
    )


class DeepSeekHarness(Agy):
    def __init__(self, cwd, url=None, token=None):
        self.executable = find_dsh()
        super().__init__(cwd, url, token, command=[self.executable])
        self._policy_dir = None
        self._mode = self._approval_policy = None

    async def start(self):
        settings = getattr(self, "settings", {})
        mode = settings.get("accessMode", "read-only")
        if mode not in ("read-only", "workspace-write", "danger-full-access"):
            raise NativeFailure("DS 席位没有有效的工作目录权限")
        approval = (
            "never"
            if mode != "workspace-write"
            else settings.get("dshApprovalPolicy", "ask")
        )
        if approval not in ("ask", "never"):
            raise NativeFailure("DS 席位的审批策略无效")
        self._mode, self._approval_policy = mode, approval
        self._policy_dir = tempfile.TemporaryDirectory(prefix="agents-dsh-policy-")
        directory = Path(self._policy_dir.name)
        patch = directory / "seat.yml"
        patch.write_text(
            json.dumps(
                [
                    {
                        "id": "sandbox-policy",
                        "config": {"mode": mode, "additionalWritableRoots": []},
                    },
                    {"id": "approval", "config": {"policy": approval}},
                    {
                        "id": "permission",
                        "config": {
                            "defaultPreset": "agents-seat",
                            "presets": {
                                "agents-seat": {"sandbox": mode, "approval": approval}
                            },
                        },
                    },
                    {
                        "insert": [
                            {
                                "id": "agents-room-policy",
                                "name": str(
                                    Path(__file__)
                                    .with_name("dsh_seat_policy.cjs")
                                    .resolve()
                                ),
                            }
                        ]
                    },
                ]
            ),
            encoding="utf8",
        )
        cmd, env = launch_args(
            self.executable, ["--profile", "acp", "--patch", str(patch)]
        )
        self.client.command = cmd
        self.client.subprocess_env = dict(
            env, DSH_PERMISSION_MODE=mode, AGENTS_DSH_RECEIPTS=str(directory)
        )
        try:
            hello = await self.client.start(client_capabilities={}, timeout=45)
            self.job = OwnedJob(self.proc.pid)
            if hello.get("protocolVersion") != 1:
                raise NativeFailure("DeepSeek Harness 未协商 ACP v1")
            if self.token and not (
                self.client.agent_capabilities.get("mcpCapabilities") or {}
            ).get("http"):
                raise NativeFailure("DeepSeek Harness 未声明 HTTP MCP，无法接入圆桌")
        except BaseException:
            await self.close()
            raise

    async def open_native(self, sid):
        if sid:
            if "resume" not in (
                self.client.agent_capabilities.get("sessionCapabilities") or {}
            ):
                raise NativeFailure("此 DS Harness 未声明恢复既有会话的能力")
            setup = await self.client.resume_session(sid, mcp_servers=self.mcp())
        else:
            setup = await self.client.new_session(mcp_servers=self.mcp())
        self.sid = setup.session_id
        if not re.fullmatch(r"[a-zA-Z0-9_-]{1,180}", self.sid):
            raise NativeFailure("DeepSeek Harness 返回了无效会话编号")
        try:
            policy = json.loads(
                (Path(self._policy_dir.name) / (self.sid + ".json")).read_text("utf8")
            )
        except (OSError, ValueError) as exc:
            raise NativeFailure("DS 原生席位未确认权限，已停止本轮") from exc
        if (
            policy.get("id") != self.sid
            or policy.get("mode") != self._mode
            or policy.get("approval") != self._approval_policy
            or not policy.get("root")
            or (
                self._mode == "workspace-write"
                and policy.get("additionalWritableRoots") != []
            )
            or Path(policy["root"]).resolve() != Path(self.cwd).resolve()
        ):
            raise NativeFailure("DS 原生会话的工作目录或权限与席位不一致")
        self.reported_cwd = policy["root"]
        return setup.config_options

    async def select_options(self, options, model, effort=None):
        primary = model_option(options)
        if not primary:
            raise NativeFailure("DS 没有返回可选择的模型")
        choices = [v.value for v in primary.options if model == model_id(v.value)]
        if len(choices) != 1:
            raise ApiError(
                400, "unsupported_model", "模型不在 DS 原生目录中", model=model
            )
        if primary.current_value != choices[0]:
            options = await self.client.set_config_option(
                self.sid, primary.id, choices[0]
            )
        level = effort_option(options)
        if effort == "highest":
            effort = highest_effort(level)
        elif effort == "default":
            effort = None
        if effort is not None:
            if not level or effort not in [v.value for v in level.options]:
                raise ApiError(
                    400,
                    "unsupported_setting",
                    "DS 模型不支持所选思考强度",
                    field="reasoningEffort",
                )
            if level.current_value != effort:
                options = await self.client.set_config_option(
                    self.sid, level.id, effort
                )
        primary, level = model_option(options), effort_option(options)
        if (
            not primary
            or primary.current_value != choices[0]
            or (effort is not None and (not level or level.current_value != effort))
        ):
            raise NativeFailure("DS 未确认模型或思考强度")
        return options

    @staticmethod
    def catalog_data(options):
        primary = model_option(options)
        if not primary or not primary.options:
            raise NativeFailure("DS 原生模型目录为空，请检查 Harness 的提供方配置")
        models = [
            {"id": model_id(o.value), "name": o.name, "description": o.description}
            for o in primary.options
        ]
        level = effort_option(options)
        details = {
            "vendor": "deepseek",
            "model": model_id(primary.current_value),
            "modelName": next(
                (o.name for o in primary.options if o.value == primary.current_value),
                model_id(primary.current_value),
            ),
            "reasoningEfforts": [v.value for v in level.options] if level else [],
            "defaultReasoningEffort": level.current_value if level else None,
            "accessModes": ACCESS,
            "approvalPolicies": [],
            "approvalsReviewers": [],
            "agyModes": [],
            "defaultAgyMode": None,
            "agyModeDetails": [],
            "extraConfigOptions": [],
            "supportsTurbo": False,
            "supportsAgentName": False,
        }
        return models, details

    async def setup(self, sid, model, writable):
        options = await self.open_native(sid)
        options = await self.select_options(
            options, model, self.settings.get("reasoningEffort")
        )
        self.model_details, details = self.catalog_data(options)
        self.options = [m["id"] for m in self.model_details]
        self.model = details["model"]
        self.applied = {
            "model": self.model,
            "reasoningEffort": details["defaultReasoningEffort"],
            "accessMode": self._mode,
            "dshApprovalPolicy": self._approval_policy,
            "accessEvidence": "dshNativePolicy",
        }
        return self.sid

    async def _event(self, sid, update):
        if not isinstance(update, dict) or sid != self.sid:
            return
        kind = update.get("sessionUpdate")
        if kind == "agent_thought_chunk":
            if self.update and not self.activity_open:
                self.activity_open = True
                self.activity_no += 1
                await self.update(
                    "process",
                    progress(
                        "progress",
                        "summary",
                        self.activity_no,
                        "DS 正在思考",
                        "running",
                    ),
                )
            return
        if kind == "config_option_update":
            from agy_acp.models import ConfigOption

            options = ConfigOption.from_list(update.get("configOptions"))
            if self.applied is not None and model_option(options):
                _, details = self.catalog_data(options)
                self.model = details["model"]
                self.applied.update(
                    model=self.model, reasoningEffort=details["defaultReasoningEffort"]
                )
                if self.on_applied_change:
                    self.on_applied_change()
            return
        await super()._event(sid, update)

    async def _permission(self, req):
        if not self.sid or req.session_id != self.sid or self._approval_policy != "ask":
            return {"outcome": {"outcome": "cancelled"}}
        return await super()._permission(req)

    async def run(self, text, update, approve):
        self.update, self.approve = update, approve
        self.tools.clear()
        self.activity_open = False
        self.activity_no = 0
        try:
            await update("started", self.sid)
            try:
                result = await self.client.prompt(self.sid, text, timeout=None)
            except AcpRpcError as exc:
                reason = str(exc).casefold()
                if exc.is_cancelled:
                    raise InterruptedError("回合已取消") from None
                if exc.is_auth_required or any(
                    marker in reason
                    for marker in (
                        "authentication fails",
                        "invalid api key",
                        "invalid_api_key",
                        "unauthorized",
                        "missing api key",
                    )
                ):
                    raise NativeFailure(
                        "DeepSeek Harness 提供方认证失败，请在 Harness 中更新所选提供方的凭据后重试。"
                    ) from None
                if "rate limit" in reason or "too many requests" in reason:
                    raise NativeFailure(
                        "DeepSeek Harness 提供方限流，请稍后重试。"
                    ) from None
                raise NativeFailure(
                    f"DeepSeek Harness 回合失败（ACP {exc.code}），可在 Harness 中检查提供方状态。"
                ) from None
            if result.stop_reason == "cancelled":
                raise InterruptedError("回合已取消")
            if result.stop_reason != "end_turn":
                raise NativeFailure("DS 回合结束：" + str(result.stop_reason))
            if result.usage:
                usage = {
                    k: v
                    for k, v in result.usage.items()
                    if k
                    in (
                        "inputTokens",
                        "outputTokens",
                        "totalTokens",
                        "cachedReadTokens",
                        "cachedWriteTokens",
                    )
                    and type(v) is int
                }
                if usage:
                    await update(
                        "process",
                        progress(
                            "usage",
                            "tokens",
                            "usage",
                            "本轮用量",
                            "done",
                            attributes=usage,
                        ),
                    )
            return result.text.strip()
        finally:
            self.update = self.approve = None

    async def history(self, sid):
        raise ApiError(
            409,
            "history_unavailable",
            "DeepSeek Harness ACP 可恢复会话。既有发言可在圆桌时间线查看。",
        )

    async def close(self):
        try:
            if (
                self.sid
                and self.client.is_running
                and "close"
                in (self.client.agent_capabilities.get("sessionCapabilities") or {})
            ):
                # Releasing the owned transport also closes a disconnected native session.
                with suppress(AcpError, OSError):
                    await self.client.close_session(self.sid, timeout=5)
            self.sid = None
        finally:
            try:
                await super().close()
            finally:
                if self._policy_dir:
                    self._policy_dir.cleanup()
                    self._policy_dir = None
