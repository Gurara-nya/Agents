"""Import one bound CLI conversation into a newly staged desktop conversation on Windows."""

import os
import shutil
import sqlite3
import tempfile
from contextlib import closing
from pathlib import Path
from uuid import UUID

from .file_store import ApiError

# These tables carry the opaque conversation history in the supported local Agy schema.
HISTORY = ("steps", "gen_metadata", "executor_metadata", "parent_references", "battle_mode_infos")
TABLES = set(HISTORY) | {"trajectory_meta", "trajectory_metadata_blob"}


def session_file(profile, store, sid):
    key = str(UUID(sid))
    if key != sid:
        raise ValueError("无效的 Antigravity 会话 ID")
    return Path(profile) / store / "conversations" / (key + ".db")


def copy_history(source, staged, sid):
    """Keep the native target project/workspace metadata and carry over all historical records."""
    with closing(sqlite3.connect(staged.as_uri() + "?mode=rw", uri=True)) as db:
        db.execute("ATTACH DATABASE ? AS legacy", (source.as_uri() + "?mode=ro",))
        with db:
            db.execute("BEGIN")
            for schema in ("main", "legacy"):
                tables = {
                    r[0]
                    for r in db.execute(
                        f"SELECT name FROM {schema}.sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"
                    )
                }
                identity = db.execute(f"SELECT cascade_id FROM {schema}.trajectory_meta").fetchall()
                if tables != TABLES or identity != [(sid,)]:
                    raise ApiError(409, "unsupported_history_format", "Antigravity 会话结构或身份不匹配")
            for table in HISTORY:
                columns = [
                    db.execute(f"PRAGMA {s}.table_info({table})").fetchall() for s in ("main", "legacy")
                ]
                if columns[0] != columns[1] or db.execute(f"SELECT 1 FROM main.{table} LIMIT 1").fetchone():
                    raise ApiError(409, "unsupported_history_format", "历史表结构不匹配或迁移目标已有历史")
                db.execute(f"INSERT INTO main.{table} SELECT * FROM legacy.{table}")
            db.execute(
                "UPDATE main.trajectory_meta SET trajectory_id=(SELECT trajectory_id FROM legacy.trajectory_meta)"
            )
            count = db.execute("SELECT count(*) FROM main.steps").fetchone()[0]
        db.execute("DETACH DATABASE legacy")
        if db.execute("PRAGMA quick_check").fetchone() != ("ok",):
            raise ApiError(409, "history_integrity", "暂存的会话完整性校验失败")
        db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        return count


def publish(staged, target):
    """Make a complete, closed database visible atomically, without replacing an existing session."""
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=target.parent, suffix=".pending", delete=False) as handle:
        tmp = Path(handle.name)
    try:
        shutil.copyfile(staged, tmp)
        if os.name == "nt":
            os.rename(tmp, target)  # Windows fails if the destination exists.
        else:
            os.link(tmp, target)
    finally:
        tmp.unlink(missing_ok=True)
