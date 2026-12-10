"""Read public native patch formats without consulting the user's working tree."""

import difflib
import hashlib
import ntpath
import posixpath
import re

from agy_acp.paths import acp_file_path

HUNK = re.compile(r"^@@ -\d{1,12}(?:,(\d{1,12}))? \+\d{1,12}(?:,(\d{1,12}))? @@")
GIT_NAMES = re.compile(r'^("(?:\\.|[^"\\])*"|a/.*?) ("(?:\\.|[^"\\])*"|b/.*)$')
MAX_FILES = 128
PATCH_LIMIT = 65536


def git_name(value, strip_prefix=True):
    value = value.split("\t", 1)[0]
    if len(value) > 4096:
        return ""
    if len(value) >= 2 and value.startswith('"') and value.endswith('"'):
        parts = re.split(r"(\\[0-7]{1,3}|\\.)", value[1:-1])
        out = bytearray()
        escapes = {"\\\\": "\\", '\\"': '"', "\\t": "\t", "\\r": "\r", "\\n": "\n"}
        for part in parts:
            if re.fullmatch(r"\\[0-7]{1,3}", part):
                out.append(int(part[1:], 8) & 255)
            else:
                out.extend(escapes.get(part, part).encode("utf8", errors="replace"))
        value = out.decode("utf8", errors="replace")
    if strip_prefix and value.startswith(("a/", "b/")):
        value = value[2:]
    if any(ord(c) < 32 for c in value):
        return ""
    return value


def codex_patch(changes):
    blocks = []
    used = 0
    if not isinstance(changes, list):
        return ""
    for change in changes[:MAX_FILES]:
        if not isinstance(change, dict):
            continue
        path = change.get("path")
        patch = change.get("diff")
        if not isinstance(path, str) or not path or not isinstance(patch, str) or "\n" in path:
            continue
        raw_kind = change.get("kind")
        kind = raw_kind.get("type") if isinstance(raw_kind, dict) else raw_kind
        moved = (
            (raw_kind.get("move_path") or raw_kind.get("movePath")) if isinstance(raw_kind, dict) else None
        )
        target = moved if isinstance(moved, str) and moved and "\n" not in moved else path
        old = "/dev/null" if kind == "add" else path
        new = "/dev/null" if kind == "delete" else target
        # Prefix native names explicitly, including genuine project folders named a or b.
        old = old if old == "/dev/null" else "a/" + old.replace("\\", "/")
        new = new if new == "/dev/null" else "b/" + new.replace("\\", "/")
        text = patch[: PATCH_LIMIT + 1].replace("\r\n", "\n")
        if kind in ("add", "delete"):
            lines = text.splitlines()
            body = [f"@@ -0,0 +1,{len(lines)} @@" if kind == "add" else f"@@ -1,{len(lines)} +0,0 @@"]
            body.extend(("+" if kind == "add" else "-") + line for line in lines)
            text = f"--- {old}\n+++ {new}\n" + "\n".join(body)
        elif moved and text.startswith(("diff --git ", "--- ")):
            # The native move_path describes the destination even when the text uses the old name twice.
            lines = text.splitlines(keepends=True)
            at = next(
                (
                    i
                    for i, line in enumerate(lines)
                    if line.startswith(("@@ ", "GIT binary patch", "Binary files "))
                ),
                len(lines),
            )
            text = f"--- {old}\n+++ {new}\n" + "".join(lines[at:])
        elif not text.startswith(("diff --git ", "--- ")):
            text = f"--- {old}\n+++ {new}\n" + text
        blocks.append(text)
        used += len(text)
        if used > PATCH_LIMIT:
            break
    return "\n".join(blocks)


def acp_patch(part, kind):
    path = part.get("path")
    old = part.get("oldText")
    new = part.get("newText")
    if not isinstance(path, str) or not path or "\n" in path:
        return ""
    if (old is not None and not isinstance(old, str)) or (new is not None and not isinstance(new, str)):
        return ""
    if old is None and new is None:
        return ""
    path = acp_file_path(path)
    old_name = "/dev/null" if old is None else "a/" + path.replace("\\", "/")
    new_name = (
        "/dev/null" if new is None or (kind == "delete" and new == "") else "b/" + path.replace("\\", "/")
    )
    if len(old or "") + len(new or "") > 1024 * 1024:
        return f"--- {old_name}\n+++ {new_name}\n[原生文件对比输入超过 1 Mi 字符，未生成行统计]"
    lines = difflib.unified_diff(
        (old or "").splitlines(), (new or "").splitlines(), fromfile=old_name, tofile=new_name, lineterm=""
    )
    patch = "\n".join(lines)
    if not patch and (old_name == "/dev/null" or new_name == "/dev/null"):
        patch = f"--- {old_name}\n+++ {new_name}"
    return patch


def parse_patch(text):
    """Yield spans in the retained Unicode text. Only headers or Git metadata establish a path."""
    rows = []
    current = None
    remaining = [0, 0]
    lines = text.splitlines(keepends=True)
    pos = 0
    i = 0

    def finish(end):
        if not current or not current["path"]:
            return
        current["length"] = end - current["offset"]
        if any(remaining) or current["binary"]:
            current["statsComplete"] = False
        if current["binary"] or not current["statsComplete"]:
            current["additions"] = current["deletions"] = None
        rows.append(current)

    def begin(start, old="", new=""):
        return {
            "path": new or old,
            "oldPath": old if new and old != new else None,
            "kind": "rename" if old and new and old != new else "modify",
            "additions": 0,
            "deletions": 0,
            "binary": False,
            "statsComplete": True,
            "offset": start,
            "length": 0,
        }

    while i < len(lines):
        raw = lines[i]
        line = raw.rstrip("\r\n")
        if line.startswith("diff --git "):
            finish(pos)
            if len(rows) >= MAX_FILES:
                break
            remaining = [0, 0]
            names = GIT_NAMES.match(line[11:])
            current = begin(pos, git_name(names[1]), git_name(names[2])) if names else begin(pos)
            current["headerSeen"] = False
        elif (
            line.startswith("--- ")
            and i + 1 < len(lines)
            and lines[i + 1].startswith("+++ ")
            and not any(remaining)
        ):
            if current and current.get("headerSeen"):
                finish(pos)
                current = None
                if len(rows) >= MAX_FILES:
                    break
            old = git_name(line[4:], False)
            new = git_name(lines[i + 1][4:].rstrip("\r\n"), False)
            if (old == "/dev/null" or old.startswith("a/")) and (new == "/dev/null" or new.startswith("b/")):
                old = old.removeprefix("a/")
                new = new.removeprefix("b/")
            if current is None:
                current = begin(pos)
            current["headerSeen"] = True
            current["path"] = old if new == "/dev/null" else new
            current["kind"] = (
                "add"
                if old == "/dev/null"
                else "delete"
                if new == "/dev/null"
                else "rename"
                if old != new
                else current["kind"]
            )
            if current["kind"] == "rename":
                current["oldPath"] = old
            pos += len(raw)
            i += 1
            raw = lines[i]
        elif current is not None:
            if h := HUNK.match(line):
                if any(remaining):
                    current["statsComplete"] = False
                remaining = [int(h[1] or 1), int(h[2] or 1)]
            elif any(remaining):
                if line.startswith("+"):
                    current["additions"] += 1
                    remaining[1] -= 1
                elif line.startswith("-"):
                    current["deletions"] += 1
                    remaining[0] -= 1
                elif line.startswith(" "):
                    remaining = [n - 1 for n in remaining]
                elif not line.startswith("\\"):
                    current["statsComplete"] = False
                if min(remaining) < 0:
                    current["statsComplete"] = False
                remaining = [max(0, n) for n in remaining]
            elif line.startswith(("Binary files ", "GIT binary patch")):
                current["binary"] = True
            elif line.startswith("new file mode "):
                current["kind"] = "add"
            elif line.startswith("deleted file mode "):
                current["kind"] = "delete"
            elif line.startswith("rename from "):
                current["oldPath"] = git_name(line[12:], False)
                current["kind"] = "rename"
            elif line.startswith("rename to "):
                current["path"] = git_name(line[10:], False)
                current["kind"] = "rename"
            elif line.startswith(("index ", "similarity index ", "old mode ", "new mode ", "\\ No newline")):
                pass
            elif line.strip() and not current["binary"]:
                current["statsComplete"] = False
        pos += len(raw)
        i += 1
    else:
        finish(pos)
    for r in rows:
        r.pop("headerSeen", None)
    return rows


def workspace_root(workspace):
    base_root = (
        workspace.get("worktreeRoot")
        if workspace.get("isolation") == "worktree"
        else workspace.get("projectRoot")
    )
    return base_root or workspace.get("configuredCwd") or ""


def posix_workspace(workspace):
    root = acp_file_path(workspace_root(workspace))
    return root.startswith("/") and not root.startswith("//")


def display_path(path, workspace, *, from_root=False):
    if not isinstance(path, str) or not path or len(path) > 4096 or "\x00" in path:
        return None
    root = workspace_root(workspace)
    base = root if from_root else workspace.get("configuredCwd") or root
    flavor = posixpath if posix_workspace(workspace) else ntpath
    if flavor is ntpath:
        root, base, path = map(acp_file_path, (root, base, path))
    resolved = flavor.normpath(flavor.join(base, path))
    if root:
        try:
            if flavor.normcase(flavor.commonpath([root, resolved])) == flavor.normcase(flavor.normpath(root)):
                resolved = flavor.relpath(resolved, root)
        except ValueError:
            pass
    return resolved.replace("\\", "/") if flavor is ntpath else resolved


def file_id(path_key):
    return "file_" + hashlib.sha256(path_key.encode()).hexdigest()[:24]
