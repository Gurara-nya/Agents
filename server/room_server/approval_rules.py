"""Paired-device seat policies. Approval text is display-only; decisions use structured evidence."""

import fnmatch
import ntpath
import re
import shlex
from pathlib import Path

from .file_store import ApiError
from .storage import new_id

READ_TOOLS = {
    "send_message",
    "get_message",
    "board_get",
    "board_upsert_item",
    "board_set_focus",
    "minutes_append",
    "minutes_list",
    "artifact_publish",
    "attachment_preview",
    "workspace_get",
    "discussion_signal",
    "debate_position",
    "debate_challenge",
    "debate_answer",
    "debate_verdict",
    "plan_submit",
    "review_comment",
    "task_create",
    "task_claim",
    "task_update",
    "handoff",
}
SHELL_META = re.compile(r"[;&|<>\x00-\x1f\`$%!*?{}\[\]]")


def room_tool(p, allowed=READ_TOOLS):
    if p.get("kind") in ("execute", "edit", "delete", "move"):
        return None
    name = p.get("name")
    if not isinstance(name, str):
        return None
    for prefix in ("mcp__roundtable__", "mcp_roundtable_", "roundtable.", "roundtable/", "roundtable:"):
        if name.startswith(prefix):
            tool = name[len(prefix) :]
            return tool if tool in allowed else None
    server = p.get("server") or p.get("serverName")
    tool = name
    return tool if server == "roundtable" and isinstance(tool, str) and tool in allowed else None


def roundtable_request(p):
    """原生运行时（agy 等 ACP）为调用圆桌自带 MCP 工具发来的授权请求：返回工具名，否则 None。

    只看运行时给出的工具名（`name`，形如 mcp_roundtable_get_message），不看可由模型影响的命令行；
    没有工具名时才退回标题（形如 “Run mcp_roundtable_get_message”），且排除命令 / 改文件类请求。
    """
    from .tool_activity import tool_identity

    name = p.get("name")
    if isinstance(name, str) and name:
        server, tool = tool_identity(p.get("server") or p.get("serverName"), name)
    elif p.get("kind") not in ("execute", "edit", "delete", "move") and isinstance(p.get("title"), str):
        server, tool = tool_identity(None, p["title"])
    else:
        return None
    return tool if server == "roundtable" and tool in READ_TOOLS else None


def argv(command):
    if isinstance(command, list):
        return command if command and all(isinstance(s, str) and s for s in command) else []
    if not isinstance(command, str) or not command.strip():
        return []
    try:
        return [v.strip('"').strip("'") for v in shlex.split(command, posix=False)]
    except ValueError:
        return []


def inside(root, value, cwd):
    """Return the project-relative normalized path, including for a proposed new file."""
    if not isinstance(value, str) or not value or "\0" in value:
        return None
    # OS-native resolution accounts for symlinks/junctions in existing parents.
    try:
        return (Path(cwd) / value).resolve().relative_to(Path(root).resolve()).as_posix()
    except (OSError, ValueError):
        return None


def proposed_prefix(p):
    v = p.get("proposedExecpolicyAmendment")
    return (
        v
        if isinstance(v, list)
        and v
        and len(v) <= 32
        and all(isinstance(a, str) and 0 < len(a) <= 256 and not SHELL_META.search(a) for a in v)
        else None
    )


def inspect_request(action, p, workspace):
    root = (
        workspace.get("worktreeRoot")
        if workspace.get("isolation") == "worktree"
        else workspace.get("projectRoot")
    ) or workspace["configuredCwd"]
    cwd = p.get("cwd") or workspace["configuredCwd"]
    raw = p.get("rawInput") if isinstance(p.get("rawInput"), dict) else {}
    if raw.get("cwd") or raw.get("WorkingDirectory"):
        cwd = raw.get("cwd") or raw.get("WorkingDirectory")
    command = p.get("command") or raw.get("command") or raw.get("CommandLine")
    tokens = argv(command)
    changes = p.get("changes") or []
    paths = []
    for change in changes:
        if not isinstance(change, dict):
            continue
        paths.append(change.get("path"))
        kind = change.get("kind")
        if isinstance(kind, dict):
            moved = kind.get("move_path") or kind.get("movePath")
            if moved:
                paths.append(moved)
    if p.get("grantRoot"):
        paths.append(p["grantRoot"])
    if p.get("kind") in ("edit", "delete", "move") or action == "item/fileChange/requestApproval":
        paths.extend(row.get("path") for row in p.get("locations", []) if isinstance(row, dict))
        for key in ("path", "TargetFile", "AbsolutePath", "oldPath", "newPath"):
            if raw.get(key):
                paths.append(raw[key])
    perms = p.get("permissions") or {}
    if isinstance(perms, dict):
        fs = perms.get("fileSystem") or perms.get("file_system") or {}
        if isinstance(fs, dict):
            paths.extend(fs.get("write") or fs.get("writePaths") or [])
    exe = ntpath.basename(tokens[0]).lower().removesuffix(".exe") if tokens else ""
    if exe in (
        "rm",
        "rmdir",
        "rd",
        "del",
        "erase",
        "remove-item",
        "mkdir",
        "md",
        "new-item",
        "set-content",
        "add-content",
        "out-file",
        "touch",
    ):
        paths.extend(
            x for x in tokens[1:] if not x.startswith("-") and x.lower() not in ("/s", "/q", "/f", "/p")
        )
    elif exe in ("mv", "move", "move-item", "cp", "copy", "copy-item") and len(tokens) > 2:
        paths.extend(tokens[1:] if exe in ("mv", "move", "move-item") else [tokens[-1]])
    relatives = [inside(root, path, cwd) for path in paths]
    display = " ".join(tokens)
    folded = display.lower().replace("\\", "/")
    blocked = None
    if inside(root, cwd, workspace["configuredCwd"]) is None:
        blocked = "protected_write"
    if any(v is None or ".git" in v.lower().split("/") for v in relatives):
        blocked = "protected_write"
    if re.search(r"(?i)\bgit(?:\.exe)?\s+(?:[^;&|]*?\s+)?push\b", folded) and re.search(
        r"(?i)(?:^|\s)(?:--force(?:-with-lease|-if-includes)?(?:=|\s|$)|-[a-z]*f[a-z]*(?:\s|$)|\+\S+)", folded
    ):
        blocked = "force_push"
    if re.search(r"(?i)\b(?:rm|rmdir|del|erase|remove-item|rd)\b", folded) and re.search(
        r"(?:^|[/\s'\"])\.git(?:$|[/\s'\"])", folded
    ):
        blocked = "protected_git"
    for i, tok in enumerate(tokens):
        if tok in (">", ">>") and i + 1 < len(tokens) and inside(root, tokens[i + 1], cwd) is None:
            blocked = "protected_write"
    simple = bool(tokens) and not SHELL_META.search(display) and inside(root, cwd, cwd) is not None
    # Opaque interpreters and external paths may be reviewed by the device, never matched automatically.
    if simple:
        for tok in tokens:
            if (ntpath.isabs(tok) or tok.startswith("..")) and inside(root, tok, cwd) is None:
                simple = False
        exe = ntpath.basename(tokens[0]).lower().removesuffix(".exe")
        if exe in ("cmd", "powershell", "pwsh", "bash", "sh", "eval", "wscript", "cscript") or any(
            x in tokens for x in ("-c", "-Command", "-EncodedCommand")
        ):
            simple = False
    risks = (
        ["blocked", blocked]
        if blocked
        else ["command"]
        if command
        else ["fileWrite"]
        if paths
        else ["permission"]
    )
    return {
        "argv": tokens,
        "simple": simple,
        "paths": relatives,
        "risk": risks,
        "blocked": blocked,
        "prefix": proposed_prefix(p),
    }


GUARDS={
    "protected_write":"拒绝工作目录越界、向项目外写入及修改 .git 内部文件。",
    "force_push":"拒绝强制 Git 推送（包括强制更新 refspec）。",
    "protected_git":"拒绝通过删除命令移除 .git 元数据。",
}


class ApprovalRules:
    def __init__(self, store):
        self.s = store

    def get(self, room, member):
        obj = self.s.obj("approvalRules", room, member, {"revision": 1, "rules": []})
        return {**obj,"guards":[{"id":k,"text":v} for k,v in GUARDS.items()], "roomId": room, "memberId": member, "etag": f'"rules-{obj["revision"]}"'}

    def put(self, room, member, rules, tag):
        if not isinstance(rules, list) or len(rules) > 128:
            raise ApiError(400, "invalid_rules", "规则最多 128 项")
        out = []
        ids = set()
        for r in rules:
            if (
                not isinstance(r, dict)
                or r.keys() - {"id", "match", "prefix", "glob", "decision"}
                or r.get("decision") not in ("allow", "deny", "ask")
            ):
                raise ApiError(400, "invalid_rules", "规则或决定无效")
            kind = r.get("match")
            if (
                kind == "commandPrefix"
                and proposed_prefix({"proposedExecpolicyAmendment": r.get("prefix")})
                and "glob" not in r
            ) or (
                kind == "pathGlob"
                and isinstance(r.get("glob"), str)
                and 0 < len(r["glob"]) <= 250
                and not ntpath.isabs(r["glob"])
                and ".." not in r["glob"].replace("\\", "/").split("/")
                and ":" not in r["glob"]
                and "prefix" not in r
            ):
                pass
            else:
                raise ApiError(400, "invalid_rules", "请指定命令参数前缀或项目相对路径模式")
            rid = r.get("id") or new_id("rule")
            if not isinstance(rid, str) or len(rid) > 120 or rid in ids:
                raise ApiError(400, "invalid_rules", "规则 ID 无效或重复")
            ids.add(rid)
            out.append({**r, "id": rid})
        with self.s.transaction():
            old = self.get(room, member)
            self.s.profiles.check_tag(tag, old["etag"])
            self.s.save("approvalRules", room, member, {"rules": out, "revision": old["revision"] + 1})
            result = self.get(room, member)
            self.s.event("approval.rules.updated", room, result)
        return result

    def decide(self, room, member, info):
        if info["blocked"]:
            return "deny", "guard/" + info["blocked"]
        matches = []
        for r in self.get(room, member)["rules"]:
            if r["match"] == "commandPrefix":
                prefix = r["prefix"]
                matched = info["argv"][: len(prefix)] == prefix and (
                    r["decision"] != "allow" or info["simple"]
                )
            else:
                paths = info["paths"]
                checks = [
                    p is not None and fnmatch.fnmatchcase(p.lower(), r["glob"].replace("\\", "/").lower())
                    for p in paths
                ]
                matched = (
                    bool(checks)
                    and (any(checks) if r["decision"] == "deny" else all(checks))
                    and not info["argv"]
                )
            if matched:
                matches.append(r)
        for decision in ("deny", "ask", "allow"):
            for r in matches:
                if r["decision"] == decision:
                    return decision, r["id"]
        return "ask", None
