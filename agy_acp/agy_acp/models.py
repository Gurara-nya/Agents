"""Typed data models and exceptions for Google Antigravity ACP v1."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any


class AcpError(Exception):
    """Base exception for ACP client errors."""


class AcpTransportError(AcpError, ConnectionError):
    """The native connection closed before a response was received."""


class AcpRpcError(AcpError):
    """JSON-RPC 2.0 error returned by `Antigravity ACP Server`."""

    def __init__(self, code: int, message: str, data: Any = None):
        self.code = code
        self.message = message
        self.data = data
        super().__init__(f"ACP JSON-RPC error {code}: {message}")

    @property
    def is_auth_required(self) -> bool:
        return self.code == -32000

    @property
    def is_not_found(self) -> bool:
        return self.code == -32002

    @property
    def is_cancelled(self) -> bool:
        return self.code == -32800


@dataclass(slots=True)
class ConfigSelectOption:
    value: str
    name: str
    description: str | None = None
    group: str | None = None


@dataclass(slots=True)
class ConfigOption:
    id: str
    name: str
    type: str
    current_value: str | bool | None
    category: str | None = None
    description: str | None = None
    options: list[ConfigSelectOption] = field(default_factory=list)
    raw: dict[str, Any] = field(default_factory=dict)

    @classmethod
    def from_list(cls, entries: Any) -> list["ConfigOption"]:
        if not isinstance(entries, list):
            return []
        return [cls.from_dict(o) for o in entries if isinstance(o, dict) and isinstance(o.get("id"), str)]

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "ConfigOption":
        parsed_opts: list[ConfigSelectOption] = []
        for entry in data.get("options") or []:
            if not isinstance(entry, dict):
                continue
            grouped = isinstance(entry.get("options"), list)
            group = (entry.get("name") or entry.get("group")) if grouped else None
            items = entry["options"] if grouped else [entry]
            for item in items:
                if not isinstance(item, dict) or "value" not in item:
                    continue
                parsed_opts.append(
                    ConfigSelectOption(
                        value=str(item["value"]),
                        name=str(item.get("name") or item["value"]),
                        description=item.get("description"),
                        group=group,
                    )
                )
        return cls(
            id=str(data["id"]),
            name=str(data.get("name") or data["id"]),
            type=str(data.get("type", "select")),
            current_value=data.get("currentValue", ""),
            category=data.get("category"),
            description=data.get("description"),
            options=parsed_opts,
            raw=data,
        )


@dataclass(slots=True)
class SessionInfo:
    session_id: str
    cwd: str
    normalized_cwd: str
    title: str | None = None
    updated_at: str | None = None
    additional_directories: list[str] = field(default_factory=list)
    meta: dict[str, Any] = field(default_factory=dict)


@dataclass(slots=True)
class PermissionOption:
    option_id: str
    name: str
    kind: str  # allow_once | allow_always | reject_once | reject_always


@dataclass(slots=True)
class PermissionRequest:
    request_id: int | str
    session_id: str
    tool_call: dict[str, Any]
    options: list[PermissionOption]
    raw_params: dict[str, Any] = field(default_factory=dict)

    @classmethod
    def from_rpc(cls, req_id: int | str, params: dict[str, Any]) -> "PermissionRequest":
        opts = [
            PermissionOption(
                option_id=str(o["optionId"]),
                name=str(o.get("name", o["optionId"])),
                kind=str(o.get("kind", "")),
            )
            for o in (params.get("options") or [])
        ]
        return cls(
            request_id=req_id,
            session_id=str(params.get("sessionId", "")),
            tool_call=dict(params.get("toolCall") or {}),
            options=opts,
            raw_params=params,
        )


@dataclass(slots=True)
class SessionSetupResult:
    session_id: str
    config_options: list[ConfigOption]
    tier_name: str | None = None
    raw: dict[str, Any] = field(default_factory=dict)

    def get_config(self, config_id_or_category: str) -> ConfigOption | None:
        for opt in self.config_options:
            if opt.id == config_id_or_category or opt.category == config_id_or_category:
                return opt
        return None


@dataclass(slots=True)
class PromptTurnResult:
    session_id: str
    stop_reason: str
    text: str
    thoughts: str
    tool_calls: list[dict[str, Any]]
    usage: dict[str, int] = field(default_factory=dict)
    raw: dict[str, Any] = field(default_factory=dict)


@dataclass(slots=True)
class McpStdioServer:
    name: str
    command: str
    args: list[str] = field(default_factory=list)
    env: dict[str, str] = field(default_factory=dict)

    def to_acp(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "command": self.command,
            "args": list(self.args),
            "env": [{"name": k, "value": v} for k, v in self.env.items()],
        }


@dataclass(slots=True)
class McpHttpServer:
    """HTTP MCP server definition.

    Note: Per Google Antigravity ACP docs, when passing HTTP MCP servers to `agy acp`,
    launch `agy acp` with `--process-per-session` (`process_per_session=True`).
    """

    name: str
    url: str
    headers: dict[str, str] = field(default_factory=dict)

    def to_acp(self) -> dict[str, Any]:
        return {
            "type": "http",
            "name": self.name,
            "url": self.url,
            "headers": [{"name": k, "value": v} for k, v in self.headers.items()],
        }
