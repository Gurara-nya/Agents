"""Translate public ACP session notifications into bounded turn updates."""

from .native_progress import progress
from .tool_activity import OUTPUT_LIMIT, clean


CONFIG_FIELDS = {"model": "model", "thought_level": "reasoningEffort", "mode": "agyMode"}
PERMISSIONS = {
    "allow_once": "allowOnce",
    "allow_always": "allowAlways",
    "reject_once": "rejectOnce",
    "reject_always": "rejectAlways",
}


def public_string(value, limit=1024):
    return clean(value[: limit + 256])[:limit] if isinstance(value, str) else ""


def content_text(content):
    if isinstance(content, dict) and content.get("type") == "text" and isinstance(content.get("text"), str):
        return content["text"]
    return ""


def applied_update(u):
    if u.get("sessionUpdate") == "current_mode_update":
        mode = public_string(u.get("currentModeId"))
        return {"agyMode": mode} if mode else {}
    options = u.get("configOptions")
    result = {}
    for entry in options if isinstance(options, list) else []:
        if not isinstance(entry, dict):
            continue
        key = entry.get("id")
        field = CONFIG_FIELDS.get(key) if isinstance(key, str) else None
        value = entry.get("currentValue")
        if field and isinstance(value, str) and value:
            result[field] = public_string(value)
        elif field == "reasoningEffort" and "currentValue" in entry and value is None:
            result[field] = None
    return result


def session_progress(u, sequence):
    typ = u.get("sessionUpdate")
    if typ == "session_info_update":
        attrs = {
            k: public_string(u[k])
            for k in ("title", "updatedAt")
            if k in u and (u[k] is None or isinstance(u[k], str))
        }
        if attrs:
            return progress("progress", "sessionInfo", "session-info", "会话信息", "done", attributes=attrs)
    elif typ == "available_commands_update":
        commands = u.get("availableCommands")
        if isinstance(commands, list):
            lines = []
            for item in commands[:128]:
                if isinstance(item, dict) and (name := public_string(item.get("name"), 120)):
                    description = public_string(item.get("description"), 300)
                    lines.append("/" + name.lstrip("/") + ("  " + description if description else ""))
            return progress(
                "progress",
                "availableCommands",
                "commands",
                "可用命令",
                "done",
                "\n".join(lines),
                attributes={"commandCount": len(commands)},
            )
    elif typ == "notice":
        title = public_string(u.get("title"), 240) or "运行时通知"
        severity = public_string(u.get("severity"), 32) or "info"
        return progress(
            "progress",
            "notice",
            sequence,
            title,
            "done",
            public_string(u.get("description") or u.get("message"), OUTPUT_LIMIT),
            attributes={"severity": severity},
        )
    elif typ in ("compaction", "compaction_update", "compaction_summary_chunk"):
        uid = public_string(u.get("compactionId") or u.get("id"), 180) or "compaction"
        status = public_string(u.get("status") or u.get("phase"), 64)
        state = {
            "started": "running",
            "in_progress": "running",
            "running": "running",
            "failed": "failed",
            "cancelled": "cancelled",
        }.get(status, "done")
        chunk = typ == "compaction_summary_chunk"
        body = content_text(u.get("content")) or content_text(u.get("summary")) or u.get("summary")
        return progress(
            "run",
            "compaction",
            uid,
            "整理会话上下文",
            "running" if chunk else state,
            public_string(body, OUTPUT_LIMIT + 1) or None,
            append=chunk,
            attributes={"compactionId": uid, "status": status} if status else {"compactionId": uid},
        )
    return None
