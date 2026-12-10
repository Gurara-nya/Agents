"""Fuzzy search over a project's working tree for path completion and quick open.

The scan skips Git internals, nested repositories, links and Windows reparse points the same way
the directory listing does, prunes the usual dependency and build folders, and honours the
project's ``.gitignore`` when the rules can be read. One scan is cached for a few seconds so that
every keystroke of a completion does not walk the disk again.
"""

from __future__ import annotations

import os
import stat
import threading
import time
from collections import deque
from dataclasses import dataclass
from pathlib import Path

from .file_store import CROSS_VOLUME_AREA, PRIVATE, ApiError, iso_time

SCAN_LIMIT = 40000
SCAN_SECONDS = 2.5
CACHE_SECONDS = 8.0
MAX_DEPTH = 24

# Folders that hold dependencies, caches or build output. Searching them only buries real files.
SKIP_DIRS = frozenset(
    name.casefold()
    for name in (
        PRIVATE,
        CROSS_VOLUME_AREA,
        "node_modules",
        "__pycache__",
        ".venv",
        "venv",
        ".tox",
        ".mypy_cache",
        ".pytest_cache",
        ".ruff_cache",
        ".dart_tool",
        ".gradle",
        ".idea",
        ".next",
        ".nuxt",
        ".svelte-kit",
        ".turbo",
        ".parcel-cache",
        ".cache",
        "bower_components",
        "site-packages",
    )
)
# Hidden folders that people do open on purpose.
HIDDEN_OK = frozenset({".github", ".vscode", ".devcontainer", ".claude", ".agents"})
SEPARATORS = "/\\_-. "


@dataclass(frozen=True, slots=True)
class Row:
    path: str
    name: str
    directory: bool
    size: int
    mtime: float


def _ignore_matcher(root: Path):
    """Return ``is_ignored(rel, directory)`` built from the repository's ignore rules, or None."""
    try:
        from dulwich.ignore import IgnoreFilterManager
        from dulwich.repo import Repo

        repo = Repo(str(root))
    except Exception:  # noqa: BLE001 - a project without readable Git metadata still searches
        return None
    try:
        manager = IgnoreFilterManager.from_repo(repo)
    except Exception:  # noqa: BLE001
        repo.close()
        return None

    def ignored(rel: str, directory: bool) -> bool:
        try:
            return bool(manager.is_ignored(rel + "/" if directory else rel))
        except Exception:  # noqa: BLE001 - unreadable patterns never hide files
            return False

    ignored.close = repo.close  # type: ignore[attr-defined]
    return ignored


def scan(root: Path, *, limit: int = SCAN_LIMIT, seconds: float = SCAN_SECONDS) -> tuple[list[Row], bool]:
    """Walk ``root`` breadth first. Returns the rows and whether the walk stopped early."""
    started = time.monotonic()
    rows: list[Row] = []
    truncated = False
    ignored = _ignore_matcher(root)
    queue: deque[tuple[Path, str, int]] = deque([(root, "", 0)])
    try:
        while queue:
            folder, prefix, depth = queue.popleft()
            try:
                with os.scandir(folder) as entries:
                    items = sorted(entries, key=lambda e: e.name.casefold())
            except (FileNotFoundError, PermissionError, NotADirectoryError, OSError):
                continue
            for item in items:
                if len(rows) >= limit or time.monotonic() - started > seconds:
                    return rows, True
                name = item.name
                folded = name.casefold()
                try:
                    st = item.stat(follow_symlinks=False)
                except (FileNotFoundError, PermissionError, OSError):
                    continue
                if stat.S_ISLNK(st.st_mode) or getattr(st, "st_file_attributes", 0) & 0x400:
                    continue
                directory = stat.S_ISDIR(st.st_mode)
                rel = prefix + name
                if directory:
                    if folded in SKIP_DIRS or (folded.startswith(".") and folded not in HIDDEN_OK):
                        continue
                    if (Path(item.path) / PRIVATE).exists():
                        continue  # nested repositories are registered on their own
                if ignored is not None and ignored(rel, directory):
                    continue
                rows.append(Row(rel, name, directory, 0 if directory else st.st_size, st.st_mtime))
                if directory and depth + 1 < MAX_DEPTH:
                    queue.append((Path(item.path), rel + "/", depth + 1))
                elif directory:
                    truncated = True
    finally:
        close = getattr(ignored, "close", None)
        if close is not None:
            close()
    return rows, truncated


def _fuzzy(text: str, query: str) -> int | None:
    """Subsequence match with bonuses for segment starts and runs. None when not a subsequence."""
    score = 0
    run = 0
    at = 0
    previous = -2
    for ch in query:
        found = text.find(ch, at)
        if found < 0:
            return None
        if found == previous + 1:
            run += 1
            score += 6 + run * 2
        else:
            run = 0
            score -= min(found - at, 12)
        if found == 0 or text[found - 1] in SEPARATORS:
            score += 10
        previous = found
        at = found + 1
    return score


def score(row: Row, token: str) -> int | None:
    """Rank one row against one casefolded query token. Larger is better; None means no match."""
    name = row.name.casefold()
    path = row.path.casefold()
    if "/" in token:
        token = token.strip("/")
        if not token:
            return None
        if path == token:
            return 9000
        if path.startswith(token):
            return 7600 - len(path)
        idx = path.find(token)
        if idx >= 0:
            return 5200 - idx - len(path) // 4
        fuzzy = _fuzzy(path, token)
        return None if fuzzy is None else 1500 + fuzzy - len(path) // 3
    if name == token:
        return 10000 - len(path) // 4
    stem = name.rsplit(".", 1)[0] if "." in name[1:] else name
    if stem == token:
        return 9500 - len(path) // 4
    if name.startswith(token):
        return 8000 - len(name) - len(path) // 6
    idx = name.find(token)
    if idx >= 0:
        bonus = 300 if name[idx - 1] in SEPARATORS else 0
        return 6000 + bonus - idx * 8 - len(path) // 6
    idx = path.find(token)
    if idx >= 0:
        return 3800 - idx // 2 - len(path) // 4
    fuzzy = _fuzzy(name, token)
    if fuzzy is not None:
        return 2400 + fuzzy * 4 - len(path) // 4
    fuzzy = _fuzzy(path, token)
    return None if fuzzy is None else 900 + fuzzy - len(path) // 3


class ProjectSearch:
    """Cached scans keyed by project root. Thread safe; scans run in the file worker pool."""

    def __init__(self):
        self._cache: dict[str, tuple[float, list[Row], bool]] = {}
        self._lock = threading.Lock()

    def rows(self, root: Path) -> tuple[list[Row], bool]:
        key = str(root)
        now = time.monotonic()
        with self._lock:
            hit = self._cache.get(key)
            if hit and now - hit[0] < CACHE_SECONDS:
                return hit[1], hit[2]
        rows, truncated = scan(root)
        with self._lock:
            self._cache[key] = (time.monotonic(), rows, truncated)
            while len(self._cache) > 16:
                self._cache.pop(next(iter(self._cache)))
        return rows, truncated

    def invalidate(self, root: Path | None = None) -> None:
        with self._lock:
            if root is None:
                self._cache.clear()
            else:
                self._cache.pop(str(root), None)

    def search(
        self, root: Path, query: str, *, limit: int = 50, entry_type: str | None = None, base: str = ""
    ):
        from .previews import classify

        if entry_type not in (None, "file", "directory"):
            raise ApiError(400, "invalid_filter", "type 应为 file 或 directory")
        rows, truncated = self.rows(root)
        base = base.strip("/")
        if base:
            path_key = str.casefold if os.name == "nt" else str
            prefix = path_key(base) + "/"
            rows = [r for r in rows if path_key(r.path).startswith(prefix)]
        if entry_type:
            rows = [r for r in rows if r.directory == (entry_type == "directory")]
        tokens = [t for t in query.replace("\\", "/").casefold().split() if t]
        if not tokens:
            picked = sorted((r for r in rows if not r.directory), key=lambda r: (-r.mtime, r.path))
            ranked = picked[:limit]
            mode = "recent"
            total = len(picked)
        else:
            scored = []
            for row in rows:
                total_score = 0
                for token in tokens:
                    s = score(row, token)
                    if s is None:
                        break
                    total_score += s
                else:
                    scored.append((-total_score, row.directory, len(row.path), row.path, row))
            scored.sort()
            ranked = [item[-1] for item in scored[:limit]]
            mode = "match"
            total = len(scored)
        items = []
        for row in ranked:
            items.append(
                {
                    "path": row.path,
                    "name": row.name,
                    "type": "directory" if row.directory else "file",
                    "size": None if row.directory else row.size,
                    "modifiedAt": iso_time(row.mtime),
                    "etag": None,
                    "previewKind": "directory" if row.directory else classify(row.name)[0],
                }
            )
        return {
            "query": query,
            "path": base,
            "mode": mode,
            "items": items,
            "total": total,
            "scanned": len(rows),
            "truncated": truncated,
        }
