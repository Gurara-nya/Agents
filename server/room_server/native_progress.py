"""Normalize the documented, user-visible parts of native runtime events."""

from __future__ import annotations

from agy_acp.paths import acp_file_path

from .patches import MAX_FILES, PATCH_LIMIT, acp_patch, codex_patch
from .tool_activity import (
    OUTPUT_LIMIT,
    clean,
    input_fields,
    safe_text,
    tool_identity,
    tool_kind,
)


def progress(
    group, kind, source, title=None, status=None, text=None, append=False, attributes=None, parent=None
):
    return {
        "category": group,
        "kind": kind,
        "source": source,
        "title": title,
        "state": status,
        "text": text,
        "append": append,
        "attributes": attributes,
        "parent": parent,
    }


def public_plan(entries, label, state):
    return "\n".join(
        f"[{e.get(state, 'pending')}] {e.get(label, '')}"
        for e in entries[:100]
        if isinstance(e, dict) and isinstance(e.get(label), str)
    )


def codex_progress(method, p):
    item = p.get("item") or {}
    uid = p.get("itemId") or item.get("id")
    complete = method == "item/completed"
    status = "done" if complete else "running"
    if method in ("item/reasoning/summaryPartAdded", "item/reasoning/summaryTextDelta") and uid:
        return [
            progress(
                "progress",
                "summary",
                f"{uid}:{p.get('summaryIndex', 0)}",
                "模型公开摘要",
                text=p.get("delta"),
                append=True,
            )
        ]
    if method == "turn/plan/updated":
        parts = p.get("plan") or []
        return [
            progress(
                "plan",
                "plan",
                "turn-plan",
                "执行计划",
                "running",
                "\n".join(filter(None, [p.get("explanation"), public_plan(parts, "step", "status")])),
                attributes={"items": len(parts)},
            )
        ]
    if method == "item/plan/delta" and uid:
        return [progress("plan", "plan", uid, "计划草案", text=p.get("delta"), append=True)]
    if method in ("item/commandExecution/outputDelta", "item/fileChange/outputDelta") and uid:
        return [progress("tools", "tool", uid, None, text=p.get("delta"), append=True)]
    if method == "item/mcpToolCall/progress" and uid:
        return [
            progress(
                "progress",
                "toolProgress",
                uid,
                "工具进度",
                text=str(p.get("message", "")) + "\n",
                append=True,
                parent=("tool", uid),
            )
        ]
    if method == "thread/tokenUsage/updated":
        last = (p.get("tokenUsage") or {}).get("last") or {}
        attrs = {
            k: v
            for k, v in last.items()
            if k
            in ("inputTokens", "outputTokens", "cachedInputTokens", "reasoningOutputTokens", "totalTokens")
            and type(v) is int
        }
        window = (p.get("tokenUsage") or {}).get("modelContextWindow")
        if type(window) is int:
            attrs["modelContextWindow"] = window
        return [progress("usage", "tokens", "usage", "本轮用量", "done", attributes=attrs)] if attrs else []
    if method == "model/rerouted":
        return [
            progress(
                "run",
                "modelChange",
                "reroute",
                "运行时调整模型",
                "done",
                text=p.get("reason"),
                attributes={k: p.get(k) for k in ("fromModel", "toModel")},
            )
        ]
    if method == "item/fileChange/patchUpdated" and uid:
        changes = [c for c in p.get("changes", []) if isinstance(c, dict)]
        diff = codex_patch(changes)
        return [
            progress(
                "changes",
                "proposal",
                uid,
                "收到文件变更提案",
                "done",
                diff,
                attributes={
                    "files": len(changes),
                    "fileCount": len(changes),
                    "patchScope": "proposal",
                    "fileListTruncated": len(changes) > MAX_FILES,
                },
            )
        ]
    if method not in ("item/started", "item/completed") or not uid:
        return []
    typ = item.get("type")
    if typ == "reasoning":
        result = [
            progress(
                "progress",
                "activity",
                uid,
                "模型处理阶段",
                status,
                attributes={"source": "runtimeActivity"},
            )
        ]
        if complete:
            result.extend(
                progress("progress", "summary", f"{uid}:{n}", "模型公开摘要", "done", v)
                for n, v in enumerate(item.get("summary") or [])
                if isinstance(v, str) and v
            )
        return result
    if typ == "dynamicToolCall":
        tool = codex_tool(item, complete)
        return [
            progress(
                "tools",
                "tool",
                uid,
                tool["title"],
                tool["status"],
                tool["detail"] or None,
                attributes=tool["attributes"],
            )
        ]
    if typ in ("collabAgentToolCall", "imageGeneration", "subAgentActivity"):
        name = item.get("tool") or {"imageGeneration": "生成图片", "subAgentActivity": "子任务活动"}.get(
            typ, typ
        )
        fields = {
            k: item[k]
            for k in ("namespace", "tool", "durationMs", "model", "kind", "agentPath", "savedPath")
            if isinstance(item.get(k), (str, int))
        }
        state = (
            "failed"
            if complete and (item.get("success") is False or item.get("status") == "failed")
            else status
        )
        return [progress("tools", "tool", uid, name, state, attributes={"nativeType": typ, **fields})]
    if typ == "plan":
        return [progress("plan", "plan", uid, "计划草案", status, item.get("text") or None)]
    if typ == "agentMessage" and item.get("phase") in ("commentary", "partial_answer"):
        return [
            progress(
                "progress",
                "narration",
                uid,
                "公开进度" if item["phase"] == "commentary" else "阶段性回答",
                status,
                item.get("text") or None,
            )
        ]
    if typ == "webSearch":
        return [
            progress(
                "tools",
                "tool",
                uid,
                "搜索",
                status,
                text=item.get("query"),
                attributes={"toolKind": "search"},
            )
        ]
    if typ == "imageView":
        return [
            progress(
                "tools",
                "tool",
                uid,
                "查看图片",
                status,
                text=item.get("path"),
                attributes={"toolKind": "read", "path": item.get("path")},
            )
        ]
    if typ == "contextCompaction":
        return [progress("run", "compaction", uid, "整理会话上下文", status)]
    return []


def command_actions(items):
    if not isinstance(items, list):
        return []
    out = []
    for item in items[:32]:
        if not isinstance(item, dict) or item.get("type") not in ("read", "listFiles", "search", "unknown"):
            continue
        out.append(
            {
                k: clean(item[k])[:1024]
                for k in ("type", "path", "query", "name", "command")
                if isinstance(item.get(k), str)
            }
        )
    return out


def text_blocks(content, types):
    if isinstance(content, list):
        for block in content:
            if (
                isinstance(block, dict)
                and block.get("type") in types
                and isinstance(block.get("text"), str)
            ):
                yield block["text"]


def public_outputs(values):
    blocks = []
    remaining = OUTPUT_LIMIT
    for value in values:
        if not isinstance(value, str) or not value:
            continue
        text = safe_text(value, remaining)
        if text and text not in blocks:
            blocks.append(text)
            remaining -= len(text) + 1
        if remaining <= 0 or len(blocks) >= 32:
            break
    return "\n".join(blocks)


def codex_tool(item, complete):
    typ = item["type"]
    state = item.get("status")
    status = (
        "running"
        if not complete
        else (
            "cancelled"
            if state in ("cancelled", "canceled")
            else "rejected"
            if state == "declined"
            else "failed"
            if state == "failed" or item.get("error") or item.get("exitCode") not in (None, 0)
            else "done"
        )
    )
    attrs = {"nativeType": typ}
    for key in ("cwd", "exitCode", "durationMs", "server", "tool"):
        if isinstance(item.get(key), (str, int)):
            attrs[key] = item[key]
    namespace = item.get("namespace")
    explicit = item.get("server")
    if (
        typ == "dynamicToolCall"
        and isinstance(namespace, str)
        and (namespace == "roundtable" or namespace.startswith(("mcp__", "mcp_")))
    ):
        explicit = explicit or namespace
    server, name = tool_identity(explicit, item.get("tool"))
    kind = tool_kind(typ, name, item.get("kind") if typ == "dynamicToolCall" else None)
    if server and typ == "dynamicToolCall":
        kind = "mcp"
    elif typ == "dynamicToolCall" and kind == "other" and isinstance(item.get("arguments"), dict):
        args = item["arguments"]
        if isinstance(args.get("command"), str):
            kind = "execute"
        elif isinstance(args.get("query") or args.get("pattern"), str):
            kind = "search"
    attrs["toolKind"] = kind
    if server:
        attrs["server"] = server
    if name:
        attrs["tool"] = name
    if typ in ("mcpToolCall", "dynamicToolCall"):
        attrs.update(input_fields(item.get("arguments")))
        if isinstance(item.get("namespace"), str):
            attrs["namespace"] = clean(item["namespace"])[:160]
    title = item.get("command") or item.get("tool") or ("修改文件" if typ == "fileChange" else typ)
    output = item.get("aggregatedOutput") or ""
    if typ == "commandExecution":
        if isinstance(item.get("command"), str):
            attrs["command"] = clean(item["command"])[:4096]
        actions = command_actions(item.get("commandActions"))
        if actions:
            attrs["commandActions"] = actions
        paths = [a["path"] for a in actions if a.get("path")]
        if paths:
            attrs["paths"] = list(dict.fromkeys(paths))
    if typ == "fileChange":
        changes = [c for c in item.get("changes") or [] if isinstance(c, dict)]
        attrs["paths"] = [c["path"] for c in changes[:MAX_FILES] if isinstance(c.get("path"), str)]
        attrs["fileCount"] = len(changes)
        output = codex_patch(changes)
    if typ == "dynamicToolCall":
        if complete and item.get("success") is False:
            status = "failed"
        output = public_outputs(text_blocks(item.get("contentItems"), ("inputText", "text")))
    if typ == "mcpToolCall" and isinstance(item.get("result"), str):
        output = public_outputs([item["result"]])
    if typ == "mcpToolCall" and isinstance(item.get("result"), dict):
        result = item["result"]
        content = result.get("content") or []
        attrs["contentBlocks"] = len(content)
        if result.get("isError") is True:
            status = "failed"
        output = public_outputs(text_blocks(content, ("text",)))
        if not output:
            output = public_outputs(
                result.get(k)
                for k in ("text", "stdout", "stderr", "message")
                if isinstance(result.get(k), str)
            )
        if not output and isinstance(result.get("structuredContent"), dict):
            output = safe_text(result["structuredContent"], OUTPUT_LIMIT)
    if typ == "mcpToolCall" and isinstance(item.get("error"), dict):
        output = safe_text(item["error"].get("message", ""), OUTPUT_LIMIT)
    if output and typ in ("mcpToolCall", "dynamicToolCall"):
        output = clean(output)[:OUTPUT_LIMIT]
        attrs["resultSummary"] = output[:160]
    return {
        "id": item["id"],
        "kind": kind,
        "title": clean(title),
        "status": status,
        "detail": clean(output) if output else "",
        "attributes": attrs,
    }


def acp_plan_or_usage(u):
    typ = u.get("sessionUpdate")
    if typ == "plan":
        entries = u.get("entries") or []
        return progress(
            "plan",
            "plan",
            "session-plan",
            "执行计划",
            "running",
            public_plan(entries, "content", "status"),
            attributes={"items": len(entries)},
        )
    if typ == "usage_update":
        attrs = {k: u[k] for k in ("used", "size") if type(u.get(k)) is int}
        return (
            progress("usage", "context", "context", "上下文用量", "done", attributes=attrs)
            if attrs
            else None
        )
    return None


def acp_tool(u, known):
    uid = u.get("toolCallId")
    if not uid:
        return None, None
    uid = str(uid)
    rec = known.setdefault(
        uid, {"id": uid, "kind": "other", "title": "Agy 工具", "status": "pending", "attributes": {}}
    )
    for k in ("title", "kind"):
        if u.get(k):
            rec[k] = clean(u[k])
    if u.get("status"):
        rec["status"] = {
            "pending": "pending",
            "in_progress": "running",
            "completed": "done",
            "failed": "failed",
            "cancelled": "cancelled",
        }.get(u["status"], "running")
    inputs = u.get("rawInput")
    if inputs is None:
        inputs = u.get("args")
    if isinstance(inputs, dict):
        path_keys = {
            "path",
            "cwd",
            "workingdirectory",
            "working_directory",
            "targetfile",
            "absolutepath",
            "filepath",
            "file_path",
            "oldpath",
            "newpath",
        }
        inputs = {
            k: acp_file_path(v)
            if isinstance(k, str) and k.lower() in path_keys and isinstance(v, str)
            else v
            for k, v in inputs.items()
        }
    if inputs is not None:
        rec["attributes"].update(input_fields(inputs, acp=True))
    output = u.get("rawOutput")
    if u.get("name"):
        rec["attributes"]["toolName"] = clean(u["name"])[:180]
    server, name = tool_identity(
        u.get("server") or rec["attributes"].get("server"),
        u.get("tool") or rec["attributes"].get("toolName") or rec["attributes"].get("tool") or rec["title"],
    )
    if server and name:
        rec["attributes"].update(server=server, tool=name)
        rec["kind"] = "mcp"
    else:
        rec["kind"] = tool_kind("acp", name, rec["kind"])
    rec["attributes"]["toolKind"] = rec["kind"]
    elapsed = u.get("durationMs")
    if type(elapsed) is int and elapsed >= 0:
        rec["attributes"]["durationMs"] = elapsed
    if isinstance(inputs, dict):
        inputs = {str(k).lower(): v for k, v in inputs.items()}
        if rec["kind"] == "other":
            if isinstance(inputs.get("command") or inputs.get("commandline"), str):
                rec["kind"] = "execute"
            elif isinstance(inputs.get("query") or inputs.get("pattern"), str):
                rec["kind"] = "search"
            rec["attributes"]["toolKind"] = rec["kind"]
        for k in ("path", "cwd", "command"):
            if isinstance(inputs.get(k), str):
                rec["attributes"][k] = clean(inputs[k])[: 4096 if k == "command" else 1024]
        for dest, keys in (
            ("command", ("commandline",)),
            ("cwd", ("workingdirectory", "working_directory")),
            ("path", ("targetfile", "absolutepath", "filepath", "file_path")),
        ):
            for key in keys:
                if isinstance(inputs.get(key), str) and dest not in rec["attributes"]:
                    rec["attributes"][dest] = clean(inputs[key])[: 4096 if dest == "command" else 1024]
                    break
    if isinstance(output, dict):
        code = output.get("exit_code", output.get("exitCode"))
        if type(code) is int:
            rec["attributes"]["exitCode"] = code
            if code and rec["status"] == "done":
                rec["status"] = "failed"
    locations = u.get("locations")
    if isinstance(locations, list) and locations:
        paths = [
            clean(acp_file_path(x["path"]))[:1024]
            for x in locations[:32]
            if isinstance(x, dict) and isinstance(x.get("path"), str) and x["path"]
        ]
        rec["attributes"].update(paths=paths, locations="\n".join(paths[:16])[:1024])
    texts = []
    patches = []
    patch_chars = 0
    diff_count = 0
    for part in u.get("content") or []:
        if not isinstance(part, dict):
            continue
        c = part.get("content") or {}
        if not isinstance(c, dict):
            c = {}
        if (
            part.get("type") == "content"
            and isinstance(c, dict)
            and c.get("type") == "text"
            and isinstance(c.get("text"), str)
        ):
            texts.append(c["text"])
        elif part.get("type") == "diff":
            diff_count += 1
            if patch_chars < PATCH_LIMIT and len(patches) < MAX_FILES:
                patch = acp_patch(part, rec["kind"])
                if patch:
                    remaining = PATCH_LIMIT + 1 - patch_chars
                    patches.append(patch[:remaining])
                    patch_chars += len(patches[-1]) + 1
    if isinstance(output, str):
        texts.append(output)
    elif isinstance(output, list):
        texts.extend(text_blocks(output, ("text", "outputText")))
    elif isinstance(output, dict):
        texts.extend(
            output[k]
            for k in ("text", "stdout", "stderr", "message", "output", "content")
            if isinstance(output.get(k), str)
        )
        texts.extend(text_blocks(output.get("content"), ("text",)))
        if isinstance(output.get("message"), dict):
            texts.extend(
                v for k, v in output["message"].items() if k in ("text", "content") and isinstance(v, str)
            )
    if texts:
        rec["detail"] = public_outputs(texts)
        rec["attributes"]["resultSummary"] = rec["detail"][:160]
    if patches:
        rec["_patch"] = "\n".join(patches)
        rec["attributes"]["fileCount"] = diff_count
    if rec["status"] in ("cancelled", "failed", "rejected"):
        rec.pop("_patch", None)
    patch = rec.pop("_patch", None) if rec["status"] == "done" else None
    return {k: v for k, v in rec.items() if not k.startswith("_")}, patch
