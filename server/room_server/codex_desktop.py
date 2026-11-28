"""Read the Windows desktop's exact project alias; all mutations go through native APIs."""

import json
import os
import sqlite3
import time
from contextlib import closing
from functools import lru_cache
from pathlib import Path


@lru_cache(maxsize=4)
def registry(home, epoch):
    source = home / ".codex-global-state.sqlite"
    if not source.is_file():
        return {}, {}, {}
    try:
        with closing(sqlite3.connect(source.as_uri() + "?mode=ro", uri=True, timeout=0.5)) as db:
            records = dict(
                db.execute(
                    "SELECT key,value FROM settings WHERE scope='global' AND key IN ('local-projects','app-server-project-id-by-legacy-project-id-by-host','thread-project-assignments')"
                )
            )
        projects = json.loads(records.get("local-projects", "{}"))
        byhost = json.loads(records.get("app-server-project-id-by-legacy-project-id-by-host", "{}"))
        aliases = next(
            (v for k, v in byhost.items() if k.casefold() == ("local:" + str(home)).casefold()), {}
        )
        return projects, aliases, json.loads(records.get("thread-project-assignments", "{}"))
    except (sqlite3.Error, OSError, ValueError, TypeError, KeyError, AttributeError):
        return {}, {}, {}


def current_registry():
    home = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex").resolve()
    return registry(home, int(time.monotonic() // 2))


def sidebar_assignment(sid):
    item = current_registry()[2].get(sid)
    return item.get("projectId") if isinstance(item, dict) and item.get("projectKind") == "local" else None


def desktop_project(root):
    try:
        projects, aliases, _ = current_registry()
        root = Path(root).resolve()
        matches = [
            p
            for p in projects.values()
            if len(p.get("rootPaths", [])) == 1
            and Path(p["rootPaths"][0]).resolve() == root
            and p["id"] in aliases
        ]
        if len(matches) == 1:
            p = matches[0]
            return {"desktopProjectId": p["id"], "nativeProjectId": aliases[p["id"]]}
    except (sqlite3.Error, OSError, ValueError, TypeError, KeyError, AttributeError):
        return None
    return None
