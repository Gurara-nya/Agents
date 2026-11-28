"""Build public, room-scoped composer context without reading workspace file contents."""

import asyncio
import os
import stat
import threading
import time
from collections import OrderedDict, deque
from pathlib import Path

from .autocomplete_fim import redact
from .file_store import ApiError

SKIP = {
    ".git",
    ".svn",
    ".hg",
    "node_modules",
    "build",
    "dist",
    "out",
    "target",
    "vendor",
    "packages",
    ".dart_tool",
    "__pycache__",
    ".venv",
    "venv",
    "env",
    ".idea",
    ".vscode",
    ".codex",
    ".gemini",
    "plugin_data",
    "coverage",
}
CODE = {
    ".py",
    ".js",
    ".ts",
    ".tsx",
    ".go",
    ".rs",
    ".cs",
    ".cpp",
    ".h",
    ".dart",
    ".java",
    ".c",
    ".md",
    ".toml",
    ".yaml",
    ".yml",
    ".json",
}
INTENT = {
    "group": "向圆桌公开发言",
    "direct": "对指定成员说话",
    "fanout": "请多名成员分别作答",
    "discuss": "请参与成员互相讨论",
    "relay": "将任务按顺序交接给成员",
}


def scan_workspace(folder, stop=None):
    base = Path(folder)
    if not folder or not base.is_absolute():
        return []

    def private(path):
        return any(p.casefold() in {".git", ".gemini", ".codex", "plugin_data"} for p in path.parts)

    if private(base):
        return []
    try:
        info = base.lstat()
        if (
            stat.S_ISLNK(info.st_mode)
            or getattr(info, "st_file_attributes", 0) & 0x400
            or private(base.resolve())
        ):
            return []
    except OSError:
        return []
    pending = deque([(base, 0)])
    names = []
    inspected = 0
    while pending and inspected < 4096:
        path, depth = pending.popleft()
        dirs = []
        try:
            with os.scandir(path) as entries:
                for i, e in enumerate(entries):
                    if stop is not None and stop.is_set():
                        return []
                    if i >= 1024:
                        break
                    inspected += 1
                    if inspected > 4096:
                        break
                    name = e.name.casefold()
                    if (
                        name.startswith(".")
                        or name in SKIP
                        or name.endswith((".key", ".pem", ".p12", ".pfx", ".pyc"))
                        or name in ("credentials.json", "auth.json", "id_rsa", "id_ed25519")
                    ):
                        continue
                    try:
                        info = e.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
                        continue
                    if stat.S_ISDIR(info.st_mode) and depth < 5:
                        dirs.append(Path(e.path))
                    elif stat.S_ISREG(info.st_mode):
                        rel = Path(e.path).relative_to(base).as_posix()
                        rank = (
                            0
                            if name.startswith(
                                ("readme", "pyproject", "package.json", "pubspec", "cargo.toml")
                            )
                            else 1
                            if Path(name).suffix in CODE
                            else 2
                        )
                        names.append((rank, depth, rel))
        except OSError:
            continue
        pending.extend(
            (p, depth + 1)
            for p in sorted(
                dirs,
                key=lambda p: (
                    p.name.lower() not in ("src", "lib", "server", "docs", "tests"),
                    p.name.casefold(),
                ),
            )
        )
    names.sort(key=lambda row: (row[0], row[1], row[2].casefold()))
    return [p for _, _, p in names[:60]]


class ComposerContext:
    def __init__(self, ledger, clock=time.monotonic):
        self.s = ledger
        self.clock = clock
        self.files = OrderedDict()

    async def workspace_files(self, root):
        record = self.files.get(root)
        if record and self.clock() - record[0] < 30:
            self.files.move_to_end(root)
            return record[1]
        stop = threading.Event()
        try:
            names = await asyncio.to_thread(scan_workspace, root, stop)
        except asyncio.CancelledError:
            stop.set()
            raise
        self.files[root] = (self.clock(), names)
        self.files.move_to_end(root)
        if len(self.files) > 32:
            self.files.popitem(last=False)
        return names

    async def build(self, room, reply, mode, recipients, settings, secrets):
        def safe(value, limit):
            return redact(value or "", secrets)[:limit]

        result = {
            "intent": {
                "mode": mode,
                "description": INTENT[mode],
                "recipients": [safe(x, 100) for x in recipients],
            },
            "history": [],
            "reply": None,
            "board": {"goal": "", "focus": ""},
            "artifacts": [],
            "files": [],
        }
        if not room:
            if reply:
                raise ApiError(400, "autocomplete_reply_requires_room", "引用消息需要 roomId")
            return result
        record = self.s.db.get_room(room)
        if not record:
            raise ApiError(404, "room_not_found", "圆桌不存在")
        names = {"user": "用户", "system": "系统"}

        def speaker(mid):
            if mid not in names:
                row = self.s.sql.execute("SELECT name FROM member_profiles WHERE id=?", (mid,)).fetchone()
                names[mid] = safe(row[0] if row else mid, 96)
            return names[mid]

        result["intent"]["recipients"] = [
            {
                "id": safe(mid, 100),
                "name": speaker(mid) if mid in (*record.member_ids, "user", "scribe") else safe(mid, 100),
            }
            for mid in recipients
        ]
        if reply:
            row = self.s.sql.execute(
                """SELECT json_extract(payload,'$.authorId'),coalesce(nullif(json_extract(payload,'$.excerpt'),''),
                substr(json_extract(payload,'$.body'),1,600)) FROM host_messages WHERE room=? AND id=?""",
                (room, reply),
            ).fetchone()
            if not row:
                raise ApiError(404, "message_not_found", "此圆桌没有该引用消息")
            result["reply"] = {"speaker": speaker(row[0]), "text": safe(row[1], 220)}
        meta = self.s.sql.execute(
            """SELECT b.goal,i.title FROM board_meta b LEFT JOIN board_items i
            ON i.room_id=b.room_id AND i.id=b.focus_item_id WHERE b.room_id=?""",
            (room,),
        ).fetchone()
        if meta:
            result["board"] = {"goal": safe(meta[0], 400), "focus": safe(meta[1], 180)}
        if settings["contextTurns"]:
            result["history"] = self.history(room, settings["contextTurns"], speaker, safe)
        paths = self.s.sql.execute(
            """SELECT json_extract(payload,'$.path') AS p FROM artifacts WHERE room=?
            AND json_type(payload,'$.path')='text' ORDER BY rowid DESC LIMIT 60""",
            (room,),
        )
        result["artifacts"] = list(dict.fromkeys(safe(p, 240) for (p,) in paths if p))
        if settings["includeWorkspaceFiles"]:
            project = self.s.db.get_project(record.project_id)
            if project:
                result["files"] = [safe(p, 240) for p in await self.workspace_files(project.path)]
        return result

    def history(self, room, count, speaker, safe):
        roots = [
            r[0]
            for r in self.s.sql.execute(
                "SELECT id FROM host_rounds WHERE room=? ORDER BY seq DESC LIMIT ?", (room, count)
            )
        ]
        if not roots:
            return []
        markers = ",".join("?" for _ in roots)
        selection = """SELECT id,round_id,json_extract(payload,'$.authorId') AS author,
            substr(json_extract(payload,'$.body'),1,1024) AS body FROM host_messages WHERE room=?
            AND json_extract(payload,'$.kind')='chat' AND json_extract(payload,'$.body')!='' """
        groups = {rid: [] for rid in roots}
        instructions = {}
        budget = 16000
        for row in self.s.sql.execute(selection + "AND id IN (" + markers + ")", (room, *roots)):
            text = safe(row["body"], 240)
            instructions[row["id"]] = {"speaker": speaker(row["author"]), "text": text}
            budget -= len(text)
        for row in self.s.sql.execute(
            selection + "AND id!=round_id AND round_id IN (" + markers + ") ORDER BY seq DESC LIMIT 128",
            (room, *roots),
        ):
            if budget <= 0:
                break
            text = safe(row["body"], min(240, budget))
            groups[row["round_id"]].append({"speaker": speaker(row["author"]), "text": text})
            budget -= len(text)
        return [
            ([instructions[rid]] if rid in instructions else []) + list(reversed(groups[rid]))
            for rid in reversed(roots)
        ]
