"""Bounded representations of public tool inputs, outputs and roundtable action semantics."""

import json
import math
import re
from itertools import islice

ARG_LIMIT = 4096
OUTPUT_LIMIT = 65536
ROUNDTABLE_ACTIONS = {
    "minutes_append": "writing_minutes",
    "board_upsert_item": "updating_board",
    "board_set_focus": "updating_board",
    "artifact_publish": "publishing_artifact",
    "send_message": "handing_off",
}
_KIND_PHASE = {
    "execute": "running_command",
    "edit": "editing_files",
    "delete": "editing_files",
    "move": "editing_files",
    "read": "reading_files",
    "fetch": "reading_files",
    "search": "searching",
}
_LABELS = {
    "received_task": "收到任务",
    "thinking": "思考中",
    "running_command": "执行命令中",
    "editing_files": "编辑文件中",
    "reading_files": "查阅文件中",
    "searching": "搜索中",
    "writing_minutes": "撰写纪要中",
    "updating_board": "更新跟踪面板中",
    "publishing_artifact": "发布产物中",
    "handing_off": "交付中",
    "awaiting_approval": "等待审批",
    "responding": "正在回复",
    "delivered": "已交付",
    "cancelled": "已取消",
    "failed": "失败",
    "uncertain": "待核对",
    "done": "已完成",
}
PHASE_CODES = tuple(_LABELS)
_SECRET_NAME = re.compile(
    r"(?:api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|token|"
    r"(?:client[_-]?)?secret|password|passwd|authorization|proxy[_-]?authorization|"
    r"(?:set[-_])?cookie|private[_-]?key|credential)",
    re.IGNORECASE,
)
_ASSIGNMENT = re.compile(
    r"(?i)(?<![\w-])((?:[\w.-]{1,64}[_-])?" + _SECRET_NAME.pattern + r"""["']?\s*[:=]\s*)"""
    r"""("(?:\\.|[^"\\])*(?:"|\\?$)|'(?:\\.|[^'\\])*(?:'|\\?$)|"""
    r"""(?:Bearer|Basic)\s+(?:\[redacted\]|[^\s'",;]+)|\[redacted\]|[^\s'",;&}\]]+)"""
)
_PRIVATE = {
    "reasoning",
    "rawreasoning",
    "encryptedcontent",
    "reasoningcontent",
    "thought",
    "thoughts",
    "thinking",
    "thoughtsignature",
    "systemprompt",
    "systeminstructions",
    "chainofthought",
    "private",
    "metadata",
    "rawframe",
    "image",
    "imageurl",
    "imagedata",
    "base64",
    "binary",
    "blob",
}
_ACP_KEYS = {
    "query",
    "pattern",
    "title",
    "status",
    "to",
    "targetmemberids",
    "path",
    "paths",
    "cwd",
    "command",
    "commandline",
    "workingdirectory",
    "targetfile",
    "absolutepath",
    "filepath",
    "directory",
    "directorypath",
    "searchpath",
    "id",
    "ownerid",
    "boarditemid",
    "focusitemid",
    "artifactid",
    "artifactids",
    "milestoneid",
    "replyto",
    "refmessageids",
    "goal",
    "summary",
    "body",
    "bullets",
    "kind",
    "priority",
    "toolcallid",
    "url",
    "options",
    "arguments",
    "args",
    "server",
    "tool",
    "name",
    "from",
    "destination",
    "oldpath",
    "newpath",
}


def clean(value):
    text = str(value)
    text = re.sub(
        r"(?im)^([ \t]*(?:(?:proxy-)?authorization|(?:set-)?cookie):[ \t]*)[^\r\n]+", r"\1[redacted]", text
    )

    def mask(match):
        quote = match[2][0] if match[2][0] in ("'", '"') else ""
        return match[1] + quote + "[redacted]" + quote

    text = _ASSIGNMENT.sub(mask, text)
    text = re.sub(r"(?i)(\b(?:Bearer|Basic)\s+)(?:\[redacted\]|[^\s'\",;]+)", r"\1[redacted]", text)
    return re.sub(
        r"\b(?:sk-[\w-]{8,}|AIza[\w-]{12,}|gh[pousr]_[\w-]{10,}|github_pat_[\w-]{10,})", "[redacted]", text
    )


def _name(key):
    return re.sub(r"[^a-z0-9]", "", str(key).lower())


def _private(key):
    k = _name(key)
    return str(key).startswith("_") or k in _PRIVATE or k.startswith(("private", "hidden"))


def _sensitive(key):
    name = _name(key)
    return name in ("auth", "authentication", "pass", "pwd") or name.endswith(
        (
            "apikey",
            "token",
            "secret",
            "secretkey",
            "password",
            "passwd",
            "authorization",
            "cookie",
            "privatekey",
            "signingkey",
            "credential",
            "credentials",
        )
    )


def _bounded_value(value, budget, depth=0):
    budget[0] -= 1
    if depth >= 6 or budget[0] <= 0:
        return "…"
    if isinstance(value, dict):
        result = {}
        for k, v in islice(value.items(), 64):
            if _private(k):
                continue
            key = clean(k)[:100]
            result[key] = "[redacted]" if _sensitive(k) else _bounded_value(v, budget, depth + 1)
            if budget[0] <= 0:
                break
        return result
    if isinstance(value, (list, tuple)):
        result = []
        for v in value[:32]:
            if budget[0] <= 0:
                break
            result.append(_bounded_value(v, budget, depth + 1))
        return result
    if value is None or type(value) in (bool, int):
        return value
    if isinstance(value, float):
        return value if math.isfinite(value) else None
    return clean(str(value)[:OUTPUT_LIMIT])[:ARG_LIMIT]


def safe_text(value, limit):
    """Handle JSON returned inside a text block as well as plain public console text."""
    if isinstance(value, str):
        if len(value) > OUTPUT_LIMIT and re.match(r'^\s*(?:\{\s*"|\[\s*\{)', value[:512]):
            return "[结构化工具内容超过保留上限]"[:limit]
        if len(value) <= OUTPUT_LIMIT and value.lstrip().startswith(("{", "[")):
            try:
                value = json.loads(value)
            except (ValueError, RecursionError):
                pass
        if isinstance(value, str):
            return clean(value[: limit + 512])[:limit]
    return json.dumps(_bounded_value(value, [120]), ensure_ascii=False, separators=(",", ":"))[:limit]


def member_ids(value):
    if isinstance(value, str):
        value = [value]
    if not isinstance(value, (tuple, list)):
        return []
    return list(
        dict.fromkeys(
            x
            for x in value[:64]
            if isinstance(x, str) and re.fullmatch(r"[\w.-]{1,80}", x) and clean(x) == x
        )
    )


def input_fields(arguments, *, acp=False):
    if arguments is None:
        return {}
    if isinstance(arguments, str) and len(arguments) <= OUTPUT_LIMIT:
        try:
            arguments = json.loads(arguments)
        except (ValueError, RecursionError):
            pass
    fields = {}
    if isinstance(arguments, dict):
        if acp:
            arguments = {
                k: v for k, v in islice(arguments.items(), 128) if _name(k) in _ACP_KEYS or _sensitive(k)
            }
        inner = arguments.get("arguments", arguments.get("args"))
        params = {**inner, **arguments} if isinstance(inner, dict) else arguments
        targets = member_ids(params.get("to", params.get("targetMemberIds")))
        if targets:
            fields["targetMemberIds"] = targets
        # send_message 点名成员的方式（交流 / 质疑 / 求助），界面据此写“质疑 Sol”而不是“交付给 Sol”。
        if params.get("intent") in ("talk", "challenge", "ask"):
            fields["callIntent"] = params["intent"]
        for key in ("boardItemId", "focusItemId", "artifactId", "milestoneId", "toolCallId", "ownerId"):
            if isinstance(params.get(key), str):
                fields[key] = clean(params[key])[:160]
    text = safe_text(arguments, ARG_LIMIT)
    return {**fields, "arguments": text, "inputSummary": text[:160]}


def tool_identity(server, tool):
    server = clean(server)[:128] if isinstance(server, str) else ""
    tool = clean(tool)[:160] if isinstance(tool, str) else ""
    if server.startswith("mcp__"):
        server = server[5:]
    elif server == "mcp_roundtable":
        server = "roundtable"
    qualified = re.fullmatch(r"(?:run |call )?mcp__([\w.-]+)__([\w.-]+)", tool, re.IGNORECASE)
    if qualified:
        return server or qualified[1], qualified[2]
    match = re.fullmatch(r"(?:run |call )?(?:mcp_roundtable_|roundtable[./:])([\w.-]+)", tool, re.IGNORECASE)
    if match:
        return server or "roundtable", match[1]
    return server, tool


def tool_kind(native, name="", explicit=None):
    if native == "mcpToolCall":
        return "mcp"
    if explicit in (*_KIND_PHASE, "mcp", "think", "other") and explicit != "other":
        return explicit
    if native == "commandExecution":
        return "execute"
    if native == "fileChange":
        return "edit"
    return {
        "exec_command": "execute",
        "run_command": "execute",
        "apply_patch": "edit",
        "edit_file": "edit",
        "read_file": "read",
        "view_file": "read",
        "list_files": "read",
        "search": "search",
        "grep": "search",
    }.get(name, "other")


def tool_phase(step):
    if step["group"] == "approvals":
        return "awaiting_approval"
    if step.get("server") == "roundtable" and step.get("tool") in ROUNDTABLE_ACTIONS:
        return ROUNDTABLE_ACTIONS[step["tool"]]
    return _KIND_PHASE.get(step.get("toolKind"))


def phase(code, source, targets, target=None, detail=""):
    label = _LABELS[code]
    if code == "received_task" and source:
        label = f"收到 {source} 的任务"
    if targets and code in ("delivered", "handing_off"):
        names = "、".join(targets[:3]) + (f" 等 {len(targets)} 人" if len(targets) > 3 else "")
        label = f"已完成 · 已交付 {names}" if code == "delivered" else f"交付给 {names} 中"
    return {
        "code": code,
        "label": label,
        "fromMemberId": source,
        "toMemberIds": targets,
        "target": clean(target)[:160] if target else None,
        "detail": clean(detail or "")[:160],
    }
