"""Browse folders on the host so remote clients (phones, another PC) can pick a project or working directory.

Only folder names come back, never file names or contents. Like every API it needs a paired device.
Hidden / system folders are left out unless asked for; network shares are not browsed (they can stall
or prompt for credentials on the host).
"""

from __future__ import annotations

import os
import re
import stat
from pathlib import Path

from .file_store import ApiError

LIMIT = 1000
# 一个目录里最多看这么多项（含文件）：超大的目录（几十万个文件）不至于让请求卡住。
SCAN_LIMIT = 20000
_HIDDEN = getattr(stat, "FILE_ATTRIBUTE_HIDDEN", 0x2)
_SYSTEM = getattr(stat, "FILE_ATTRIBUTE_SYSTEM", 0x4)
_DIGITS = re.compile(r"(\d+)")


def _natural(name: str):
    return [int(part) if part.isdigit() else part.casefold() for part in _DIGITS.split(name)]


def _hidden(entry: os.DirEntry) -> bool:
    if entry.name.startswith((".", "$")):
        return True
    try:
        attrs = entry.stat(follow_symlinks=False).st_file_attributes
    except (AttributeError, OSError):
        return False
    return bool(attrs & (_HIDDEN | _SYSTEM))


def _is_repo(path: Path) -> bool:
    try:
        return (path / ".git").exists()
    except OSError:
        return False


def _drives() -> list[str]:
    if os.name != "nt":
        return ["/"]
    try:
        return list(os.listdrives())
    except (AttributeError, OSError):
        return [f"{letter}:\\" for letter in "CDEFGHIJKLMNOPQRSTUVWXYZ" if os.path.exists(f"{letter}:\\")]


def _key(path) -> str:
    return os.path.normcase(os.path.normpath(str(path)))


def shortcuts(projects_home: Path, projects=()) -> list[dict]:
    """Starting points: home, desktop, documents, downloads, the default projects folder,
    already opened projects and the drives."""
    out: list[dict] = []
    seen: set[str] = set()

    def add(label, path, kind, *, check=True):
        try:
            p = Path(path)
            if check and not p.is_dir():
                return
        except OSError:
            return
        key = _key(p)
        if key in seen:
            return
        seen.add(key)
        out.append({"label": label, "path": str(p), "kind": kind})

    home = Path.home()
    add("主目录", home, "home")
    for label, name in (("桌面", "Desktop"), ("文档", "Documents"), ("下载", "Downloads")):
        add(label, home / name, "folder")
    add("Agents 项目目录", projects_home, "projectsHome")
    for project in projects:
        add(project.name, project.path, "project")
    for drive in _drives():
        # 不探测盘符是否就绪：空的光驱 / 读卡器在这里探测会卡住，点进去时再报“设备未就绪”。
        add(drive.rstrip("\\/") or drive, drive, "drive", check=False)
    return out


def browse(raw, *, hidden: bool = False, projects_home: Path, projects=()) -> dict:
    registered = {_key(p.path): p.id for p in projects}
    if raw in (None, ""):
        return {
            "path": "",
            "parent": None,
            "separator": os.sep,
            "git": False,
            "projectId": None,
            "items": [],
            "truncated": False,
            "shortcuts": shortcuts(projects_home, projects),
        }
    if not isinstance(raw, str) or len(raw) > 4096 or "\x00" in raw:
        raise ApiError(400, "invalid_path", "目录路径无效")
    if raw.startswith(("\\\\", "//")):
        raise ApiError(400, "invalid_path", "不浏览网络共享路径，请选择主机本地磁盘上的目录")
    path = Path(raw)
    if not path.is_absolute():
        raise ApiError(400, "invalid_path", "请使用主机上的绝对路径")
    path = Path(os.path.normpath(path))
    try:
        if not path.is_dir():
            raise ApiError(404, "directory_not_found", "目录不存在，或主机无法访问")
        with os.scandir(path) as scan:
            entries = []
            for entry in scan:
                entries.append(entry)
                if len(entries) >= SCAN_LIMIT:
                    break
    except PermissionError as exc:
        raise ApiError(403, "directory_forbidden", "主机没有读取这个目录的权限") from exc
    except ApiError:
        raise
    except OSError as exc:
        raise ApiError(404, "directory_not_found", f"无法读取目录：{exc.strerror or exc}") from exc

    items = []
    for entry in entries:
        try:
            if not entry.is_dir():
                continue
        except OSError:
            continue
        if not hidden and _hidden(entry):
            continue
        full = Path(entry.path)
        items.append(
            {
                "name": entry.name,
                "path": str(full),
                "git": _is_repo(full),
                "projectId": registered.get(_key(full)),
            }
        )
    items.sort(key=lambda item: _natural(item["name"]))
    parent = path.parent
    return {
        "path": str(path),
        # 盘符根目录的上一级是“磁盘列表”（空路径）。
        "parent": "" if parent == path else str(parent),
        "separator": os.sep,
        "git": _is_repo(path),
        "projectId": registered.get(_key(path)),
        "items": items[:LIMIT],
        "truncated": len(items) > LIMIT or len(entries) >= SCAN_LIMIT,
        "shortcuts": [],
    }
