"""SQLite persistence layer (WAL mode) for projects, shared Git state, boards, dual-track minutes, and events."""

from __future__ import annotations
from .errors import NotFound

import hashlib
import json
import logging
import sqlite3
import threading
import uuid
from contextlib import contextmanager
from pathlib import Path
from typing import Any

from .schema import MIGRATIONS, backup, migrate
from .write_receipts import checkpoint
from .file_store import ApiError
from .models import (
    BoardItem,
    BoardItemStatus,
    BoardSnapshot,
    GitState,
    MinuteEntry,
    MinuteKind,
    MinuteTrack,
    ProjectRecord,
    RoomRecord,
    utc_now_iso,
)

SCHEMA_SQL = """
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS projects (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    path TEXT NOT NULL,
    git_branch TEXT NOT NULL DEFAULT 'main',
    git_dirty_count INTEGER NOT NULL DEFAULT 0,
    git_last_commit TEXT NOT NULL DEFAULT '',
    write_lock_member_id TEXT,
    git_updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS rooms (
    id TEXT PRIMARY KEY,
    project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    member_ids_json TEXT NOT NULL DEFAULT '[]',
    sessions_json TEXT NOT NULL DEFAULT '{}',
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS board_meta (
    room_id TEXT PRIMARY KEY REFERENCES rooms(id) ON DELETE CASCADE,
    goal TEXT NOT NULL DEFAULT '',
    focus_item_id TEXT,
    version INTEGER NOT NULL DEFAULT 1,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS board_items (
    id TEXT PRIMARY KEY,
    room_id TEXT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'todo',
    owner_id TEXT,
    summary TEXT NOT NULL DEFAULT '',
    priority INTEGER NOT NULL DEFAULT 0,
    artifact_ids_json TEXT NOT NULL DEFAULT '[]',
    updated_by TEXT NOT NULL DEFAULT 'system',
    updated_at TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1
);

CREATE INDEX IF NOT EXISTS idx_board_items_room ON board_items(room_id, priority DESC, updated_at DESC);

CREATE TABLE IF NOT EXISTS minutes_entries (
    id TEXT PRIMARY KEY,
    room_id TEXT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
    seq INTEGER NOT NULL,
    milestone_id TEXT NOT NULL,
    aligned_at TEXT NOT NULL,
    track TEXT NOT NULL,
    kind TEXT NOT NULL,
    author_id TEXT NOT NULL,
    title TEXT NOT NULL,
    bullets_json TEXT NOT NULL DEFAULT '[]',
    ref_message_ids_json TEXT NOT NULL DEFAULT '[]',
    board_item_id TEXT,
    git_ref TEXT,
    git_project_id TEXT,
    created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_minutes_room_align ON minutes_entries(room_id, aligned_at ASC, seq ASC);
CREATE INDEX IF NOT EXISTS idx_minutes_milestone ON minutes_entries(room_id, milestone_id, track);

CREATE TABLE IF NOT EXISTS events (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    room_id TEXT,
    type TEXT NOT NULL,
    data_json TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS member_tokens (
    token TEXT PRIMARY KEY,
    room_id TEXT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
    member_id TEXT NOT NULL,
    created_at TEXT NOT NULL
);
"""


def new_id(prefix: str) -> str:
    return f"{prefix}_{uuid.uuid4().hex[:10]}"


def write_mirror(path: Path, content: str, *, strict=False) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        stage = path.with_suffix(path.suffix + ".tmp")
        stage.write_text(content, encoding="utf8")
        stage.replace(path)
    except OSError:
        if strict:
            raise
        logging.exception("Unable to refresh derived mirror %s", path.name)


class RoomDatabase:
    """Thread-safe SQLite store serving as the single source of truth for roundtable boards & minutes."""

    def __init__(self, db_path: str | Path = ":memory:") -> None:
        self._path = str(db_path)
        if self._path != ":memory:":
            Path(self._path).parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.RLock()
        self.event_listener = None
        self.effects = None
        self._units = []
        self._conn = sqlite3.connect(self._path, check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        old_version = self._conn.execute("PRAGMA user_version").fetchone()[0]
        if old_version > MIGRATIONS[-1][0]:
            raise ValueError("数据库来自更新的宿主版本")
        original = backup(self._conn, self._path, old_version) if old_version < MIGRATIONS[-1][0] else None
        try:
            with self._lock:
                self._conn.executescript(SCHEMA_SQL)
                if "git_project_id" not in {
                    r[1] for r in self._conn.execute("PRAGMA table_info(minutes_entries)")
                }:
                    self._conn.execute("ALTER TABLE minutes_entries ADD COLUMN git_project_id TEXT")
                if "write_lock_room_id" not in {
                    r[1] for r in self._conn.execute("PRAGMA table_info(projects)")
                }:
                    self._conn.execute("ALTER TABLE projects ADD COLUMN write_lock_room_id TEXT")
                if self._conn.execute("PRAGMA user_version").fetchone()[0] < 2:
                    for (token,) in self._conn.execute("SELECT token FROM member_tokens").fetchall():
                        self._conn.execute(
                            "UPDATE member_tokens SET token=? WHERE token=?",
                            (hashlib.sha256(token.encode()).hexdigest(), token),
                        )
                    self._conn.execute("PRAGMA user_version=2")
                if self._conn.execute("PRAGMA user_version").fetchone()[0] < 3:
                    self._conn.execute(
                        "UPDATE projects SET write_lock_member_id=NULL, write_lock_room_id=NULL "
                        "WHERE write_lock_member_id IS NOT NULL OR write_lock_room_id IS NOT NULL"
                    )
                    if self._conn.execute("SELECT 1 FROM projects LIMIT 1").fetchone():
                        self.insert_event("resync", None, {})
                    self._conn.execute("PRAGMA user_version=3")
                self._conn.commit()
                migrate(self._conn, self._path, original)
        except BaseException:
            self._conn.rollback()
            if original:
                from contextlib import closing

                with closing(sqlite3.connect(original.as_uri() + "?mode=ro", uri=True)) as saved:
                    saved.backup(self._conn)
            self._conn.close()
            raise

    @contextmanager
    def transaction(self):
        """Own the outer commit; inner service calls share the connection under a savepoint."""
        with self._lock:
            nested = bool(self._units)
            savepoint = f"unit_{len(self._units)}"
            if nested:
                self._conn.execute(f"SAVEPOINT {savepoint}")
            elif not self._conn.in_transaction:
                self._conn.execute("BEGIN IMMEDIATE")
            unit = {"event": False, "rollback": [], "commit": []}
            self._units.append(unit)
            try:
                yield
                if nested:
                    self._conn.execute(f"RELEASE SAVEPOINT {savepoint}")
                else:
                    self._conn.commit()
            except BaseException:
                if nested:
                    self._conn.execute(f"ROLLBACK TO SAVEPOINT {savepoint}")
                    self._conn.execute(f"RELEASE SAVEPOINT {savepoint}")
                else:
                    self._conn.rollback()
                for undo in reversed(unit["rollback"]):
                    undo()
                raise
            finally:
                self._units.pop()
            if nested:
                parent = self._units[-1]
                parent["event"] |= unit["event"]
                parent["rollback"].extend(unit["rollback"])
                parent["commit"].extend(unit["commit"])
            else:
                if unit["event"] and self.event_listener:
                    self.event_listener()
                for callback in unit["commit"]:
                    callback()

    def on_rollback(self, callback):
        if self._units:
            self._units[-1]["rollback"].append(callback)

    def after_commit(self, callback):
        if self._units:
            self._units[-1]["commit"].append(callback)
        else:
            callback()

    def close(self) -> None:
        with self._lock:
            self._conn.close()

    # ------------------------------------------------------------------
    # Projects & shared Git state
    # ------------------------------------------------------------------

    def upsert_project(
        self,
        *,
        project_id: str,
        name: str,
        path: str,
        git: GitState | None = None,
    ) -> ProjectRecord:
        g = git or GitState()
        with self.transaction():
            self._conn.execute(
                """
                INSERT INTO projects (
                    id, name, path, git_branch, git_dirty_count,
                    git_last_commit, git_updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    path = excluded.path
                """,
                (
                    project_id,
                    name,
                    path,
                    g.branch,
                    g.dirty_count,
                    g.last_commit,
                    g.updated_at,
                ),
            )
            return self.get_project(project_id)  # type: ignore[return-value]

    def get_project(self, project_id: str) -> ProjectRecord | None:
        with self._lock:
            row = self._conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
            return self._row_to_project(row) if row else None

    def list_projects(self) -> list[ProjectRecord]:
        with self._lock:
            rows = self._conn.execute("SELECT * FROM projects ORDER BY id ASC").fetchall()
            return [self._row_to_project(r) for r in rows]

    def update_project_git(
        self,
        project_id: str,
        *,
        branch: str | None = None,
        dirty_count: int | None = None,
        last_commit: str | None = None,
    ) -> GitState:
        with self.transaction():
            proj = self.get_project(project_id)
            if proj is None:
                raise NotFound(f"Unknown project: {project_id}")
            now = utc_now_iso()
            next_branch = proj.git.branch if branch is None else branch
            next_dirty = proj.git.dirty_count if dirty_count is None else dirty_count
            next_commit = proj.git.last_commit if last_commit is None else last_commit
            self._conn.execute(
                """
                UPDATE projects
                SET git_branch = ?, git_dirty_count = ?, git_last_commit = ?, git_updated_at = ?
                WHERE id = ?
                """,
                (next_branch, next_dirty, next_commit, now, project_id),
            )
            result = GitState(
                branch=next_branch,
                dirty_count=next_dirty,
                last_commit=next_commit,
                updated_at=now,
            )
            self.insert_event("project.git_updated", None, {"projectId": project_id, "git": result.to_json()})
            return result

    # ------------------------------------------------------------------
    # Rooms (multiple topic roundtables per project)
    # ------------------------------------------------------------------

    def create_room(
        self,
        *,
        room_id: str | None,
        project_id: str,
        name: str,
        member_ids: list[str],
        sessions: dict[str, str] | None = None,
        goal: str = "",
    ) -> RoomRecord:
        rid = room_id or new_id("room")
        now = utc_now_iso()
        with self.transaction():
            self._conn.execute(
                """
                INSERT INTO rooms (id, project_id, name, member_ids_json, sessions_json, created_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                (rid, project_id, name, json.dumps(member_ids), json.dumps(sessions or {}), now),
            )
            self._conn.execute(
                """
                INSERT OR IGNORE INTO board_meta (room_id, goal, focus_item_id, version, updated_at)
                VALUES (?, ?, NULL, 1, ?)
                """,
                (rid, goal, now),
            )
            if self.effects and self.effects.h.f.native.enabled:
                self.effects.enqueue("native_schedule", rid, "roster", {"members": member_ids})
            return self.get_room(rid)  # type: ignore[return-value]

    def get_room(self, room_id: str) -> RoomRecord | None:
        with self._lock:
            row = self._conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
            return self._row_to_room(row) if row else None

    def list_rooms(self, project_id: str | None = None) -> list[RoomRecord]:
        with self._lock:
            if project_id is None:
                rows = self._conn.execute("SELECT * FROM rooms ORDER BY created_at ASC").fetchall()
            else:
                rows = self._conn.execute(
                    "SELECT * FROM rooms WHERE project_id = ? ORDER BY created_at ASC", (project_id,)
                ).fetchall()
            return [self._row_to_room(r) for r in rows]

    # ------------------------------------------------------------------
    # Member tokens for local HTTP MCP auth
    # ------------------------------------------------------------------

    def register_member_token(self, *, token: str, room_id: str, member_id: str) -> None:
        with self.transaction():
            self._conn.execute(
                """
                INSERT OR REPLACE INTO member_tokens (token, room_id, member_id, created_at)
                VALUES (?, ?, ?, ?)
                """,
                (hashlib.sha256(token.encode()).hexdigest(), room_id, member_id, utc_now_iso()),
            )

    def revoke_member_token(self, token: str) -> None:
        with self.transaction():
            self._conn.execute(
                "DELETE FROM member_tokens WHERE token=?", (hashlib.sha256(token.encode()).hexdigest(),)
            )

    def resolve_member_token(self, token: str) -> tuple[str, str] | None:
        with self._lock:
            row = self._conn.execute(
                "SELECT room_id, member_id FROM member_tokens WHERE token = ?",
                (hashlib.sha256(token.encode()).hexdigest(),),
            ).fetchone()
            return (str(row["room_id"]), str(row["member_id"])) if row else None

    # ------------------------------------------------------------------
    # Tracking Board (atomic per-item mutations)
    # ------------------------------------------------------------------

    def get_board_snapshot(self, room_id: str) -> BoardSnapshot:
        with self._lock:
            room = self.get_room(room_id)
            if room is None:
                raise NotFound(f"Unknown room: {room_id}")
            proj = self.get_project(room.project_id)
            if proj is None:
                raise NotFound(f"Unknown project: {room.project_id}")
            meta = self._conn.execute("SELECT * FROM board_meta WHERE room_id = ?", (room_id,)).fetchone()
            if meta is None:
                now = utc_now_iso()
                with self.transaction():
                    self._conn.execute(
                        "INSERT INTO board_meta (room_id, goal, focus_item_id, version, updated_at) VALUES (?, '', NULL, 1, ?)",
                        (room_id, now),
                    )
                goal, focus_item_id, version, updated_at = "", None, 1, now
            else:
                goal = str(meta["goal"])
                focus_item_id = meta["focus_item_id"]
                version = int(meta["version"])
                updated_at = str(meta["updated_at"])

            rows = self._conn.execute(
                "SELECT * FROM board_items WHERE room_id = ? ORDER BY priority DESC, updated_at DESC",
                (room_id,),
            ).fetchall()
            items = [self._row_to_board_item(r) for r in rows]
            return BoardSnapshot(
                room_id=room_id,
                project_id=room.project_id,
                goal=goal,
                focus_item_id=focus_item_id,
                git=proj.git,
                items=items,
                updated_at=updated_at,
                version=version,
            )

    def set_board_meta(
        self,
        room_id: str,
        *,
        goal: str | None = None,
        focus_item_id: Any = ...,
        expected_version: int | None = None,
    ) -> BoardSnapshot:
        with self.transaction():
            snap = self.get_board_snapshot(room_id)
            now = utc_now_iso()
            if expected_version is not None and snap.version != expected_version:
                raise ApiError(
                    409,
                    "board_version_conflict",
                    "看板已变化",
                    currentVersion=snap.version,
                    item=None,
                    current=snap.to_json(),
                )
            next_goal = snap.goal if goal is None else goal
            if focus_item_id not in (..., None) and not any(item.id == focus_item_id for item in snap.items):
                raise ValueError("焦点必须属于当前圆桌")
            next_focus = snap.focus_item_id if focus_item_id is ... else focus_item_id
            next_ver = snap.version + 1
            self._conn.execute(
                """
                UPDATE board_meta
                SET goal = ?, focus_item_id = ?, version = ?, updated_at = ?
                WHERE room_id = ?
                """,
                (next_goal, next_focus, next_ver, now, room_id),
            )
            result = self._commit_board(room_id)
            checkpoint(self, "board_set_focus", result.to_json())
            return result

    def upsert_board_item(
        self,
        room_id: str,
        *,
        item_id: str | None,
        title: str,
        status: BoardItemStatus,
        owner_id: str | None = None,
        summary: str = "",
        priority: int = 0,
        artifact_ids: list[str] | None = None,
        updated_by: str = "system",
        expected_version: int | None = None,
        assignment: tuple | None = None,
    ) -> tuple[BoardItem, BoardSnapshot]:
        with self.transaction():
            snap = self.get_board_snapshot(room_id)
            now = utc_now_iso()
            iid = item_id or new_id("item")
            existing = self._conn.execute(
                "SELECT * FROM board_items WHERE id = ? AND room_id = ?", (iid, room_id)
            ).fetchone()
            version = existing["version"] if existing else 0
            if existing and existing["mandate"]:
                raise ApiError(409, "managed_item", "使用工作项认领或更新接口")
            if expected_version is not None and expected_version != version:
                raise ApiError(
                    409,
                    "board_version_conflict",
                    "工作项已变化",
                    currentVersion=version,
                    item=self._row_to_board_item(existing).to_json() if existing else None,
                    current=self._row_to_board_item(existing).to_json() if existing else None,
                )
            if existing is None:
                item_ver = 1
                art_list = artifact_ids or []
                self._conn.execute(
                    """
                    INSERT INTO board_items (
                        id, room_id, title, status, owner_id, summary, priority,
                        artifact_ids_json, updated_by, updated_at, version
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        iid,
                        room_id,
                        title,
                        status.value,
                        owner_id,
                        summary,
                        priority,
                        json.dumps(art_list),
                        updated_by,
                        now,
                        item_ver,
                    ),
                )
            else:
                item_ver = int(existing["version"]) + 1
                art_list = (
                    artifact_ids
                    if artifact_ids is not None
                    else json.loads(str(existing["artifact_ids_json"]))
                )
                self._conn.execute(
                    """
                    UPDATE board_items
                    SET title = ?, status = ?, owner_id = ?, summary = ?, priority = ?,
                        artifact_ids_json = ?, updated_by = ?, updated_at = ?, version = ?
                    WHERE id = ? AND room_id = ?
                    """,
                    (
                        title,
                        status.value,
                        owner_id,
                        summary,
                        priority,
                        json.dumps(art_list),
                        updated_by,
                        now,
                        item_ver,
                        iid,
                        room_id,
                    ),
                )
            self._conn.execute(
                "UPDATE board_meta SET version = ?, updated_at = ? WHERE room_id = ?",
                (snap.version + 1, now, room_id),
            )
            row = self._conn.execute("SELECT * FROM board_items WHERE id = ?", (iid,)).fetchone()
            if assignment:
                self._conn.execute(
                    "UPDATE board_items SET depends_on=?,paths=?,acceptance=?,mandate=? WHERE room_id=? AND id=?",
                    (*[json.dumps(v, ensure_ascii=False) for v in assignment], room_id, iid),
                )
                row = self._conn.execute(
                    "SELECT * FROM board_items WHERE room_id=? AND id=?", (room_id, iid)
                ).fetchone()
            item = self._row_to_board_item(row)
            board = self._commit_board(room_id)
            checkpoint(self, "board_upsert_item", {"item": item.to_json(), "boardVersion": board.version})
            return item, board

    def delete_board_item(self, room_id: str, item_id: str) -> BoardSnapshot:
        with self.transaction():
            if self._conn.execute(
                "SELECT 1 FROM board_items WHERE room_id=? AND ((id=? AND claimed_by IS NOT NULL) OR EXISTS(SELECT 1 FROM json_each(depends_on) WHERE value=?))",
                (room_id, item_id, item_id),
            ).fetchone():
                raise ApiError(409, "item_in_use", "条目已被认领或有其他条目依赖")
            snap = self.get_board_snapshot(room_id)
            now = utc_now_iso()
            self._conn.execute("DELETE FROM board_items WHERE id = ? AND room_id = ?", (item_id, room_id))
            next_focus = None if snap.focus_item_id == item_id else snap.focus_item_id
            self._conn.execute(
                "UPDATE board_meta SET focus_item_id = ?, version = ?, updated_at = ? WHERE room_id = ?",
                (next_focus, snap.version + 1, now, room_id),
            )
            return self._commit_board(room_id)

    # ------------------------------------------------------------------
    # Dual-track, time-aligned Minutes (append-only)
    # ------------------------------------------------------------------

    def append_minute_entry(
        self,
        *,
        room_id: str,
        milestone_id: str,
        aligned_at: str,
        track: MinuteTrack,
        kind: MinuteKind,
        author_id: str,
        title: str,
        bullets: list[str],
        ref_message_ids: list[str] | None = None,
        board_item_id: str | None = None,
        git_ref: str | None = None,
        queue_scribe: bool = False,
        git_project_id: str | None = None,
    ) -> MinuteEntry:
        with self.transaction():
            if self.get_room(room_id) is None:
                raise NotFound(f"Unknown room: {room_id}")
            row = self._conn.execute(
                "SELECT COALESCE(MAX(seq), 0) AS max_seq FROM minutes_entries WHERE room_id = ?",
                (room_id,),
            ).fetchone()
            next_seq = int(row["max_seq"]) + 1
            eid = new_id("min")
            now = utc_now_iso()
            refs = list(ref_message_ids or [])
            self._conn.execute(
                """
                INSERT INTO minutes_entries (
                    id, room_id, seq, milestone_id, aligned_at, track, kind, author_id,
                    title, bullets_json, ref_message_ids_json, board_item_id, git_ref, git_project_id, created_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    eid,
                    room_id,
                    next_seq,
                    milestone_id,
                    aligned_at,
                    track.value,
                    kind.value,
                    author_id,
                    title,
                    json.dumps(bullets, ensure_ascii=False),
                    json.dumps(refs),
                    board_item_id,
                    git_ref,
                    git_project_id,
                    now,
                ),
            )
            saved = self._conn.execute("SELECT * FROM minutes_entries WHERE id = ?", (eid,)).fetchone()
            entry = self._row_to_minute(saved)
            self.insert_event("minutes.appended", room_id, entry.to_json())
            if queue_scribe:
                job = dict(
                    room=room_id,
                    mid=milestone_id,
                    at=aligned_at,
                    kind=kind.value,
                    title=title,
                    bullets=bullets,
                    refs=refs,
                    item=board_item_id,
                    git=git_ref,
                    state="queued",
                )
                if self.effects:
                    self.effects.enqueue(
                        "scribe",
                        room_id,
                        milestone_id,
                        job,
                        self.effects.h.settings.get()["scribeBatchSeconds"],
                    )
                else:
                    self._conn.execute(
                        "INSERT OR IGNORE INTO effects(kind,room,key,payload) VALUES('scribe',?,?,?)",
                        (room_id, milestone_id, json.dumps(job, ensure_ascii=False)),
                    )
            if track == MinuteTrack.PARTICIPANT:
                checkpoint(
                    self,
                    "minutes_append",
                    {
                        "participantEntry": entry.to_json(),
                        "scribeEntry": None,
                        "alignedAt": entry.aligned_at,
                        "milestoneId": entry.milestone_id,
                    },
                )
            if self.effects and self.effects.h.minutes.mirror_dir:
                self.effects.enqueue("mirror", room_id, "minutes", {"last": entry.id})
            return entry

    def list_minutes(self, room_id: str, track: MinuteTrack | None = None) -> list[MinuteEntry]:
        with self._lock:
            if track is None:
                rows = self._conn.execute(
                    "SELECT * FROM minutes_entries WHERE room_id = ? ORDER BY aligned_at ASC, seq ASC",
                    (room_id,),
                ).fetchall()
            else:
                rows = self._conn.execute(
                    """
                    SELECT * FROM minutes_entries
                    WHERE room_id = ? AND track = ?
                    ORDER BY aligned_at ASC, seq ASC
                    """,
                    (room_id, track.value),
                ).fetchall()
            return [self._row_to_minute(r) for r in rows]

    # ------------------------------------------------------------------
    # Event log (for WebSocket / cursor catchup)
    # ------------------------------------------------------------------

    def insert_event(self, event_type, room_id, data, created_at=None):
        cur = self._conn.execute(
            "INSERT INTO events(room_id,type,data_json,created_at) VALUES(?,?,?,?)",
            (room_id, event_type, json.dumps(data, ensure_ascii=False), created_at or utc_now_iso()),
        )
        if self._units:
            self._units[-1]["event"] = True
        elif self.event_listener and not self._conn.in_transaction:
            self.event_listener()
        return cur

    def _commit_board(self, room_id):
        snapshot = self.get_board_snapshot(room_id)
        self.insert_event("board.updated", room_id, snapshot.to_json())
        if self.effects and self.effects.h.board.mirror_dir:
            self.effects.enqueue(
                "mirror", room_id, "board", {"version": snapshot.version, "git": snapshot.git.updated_at}
            )
        return snapshot

    def record_event(
        self, *, event_type: str, data: dict[str, Any], room_id: str | None = None
    ) -> dict[str, Any]:
        with self.transaction():
            now = utc_now_iso()
            cur = self.insert_event(event_type, room_id, data, now)
            return {"seq": cur.lastrowid, "type": event_type, "data": data, "createdAt": now}

    def list_events_since(self, cursor: int = 0, limit: int = 200) -> list[dict[str, Any]]:
        with self._lock:
            rows = self._conn.execute(
                "SELECT seq, type, data_json, created_at FROM events WHERE seq > ? ORDER BY seq ASC LIMIT ?",
                (cursor, limit),
            ).fetchall()
            events = [
                {
                    "seq": int(r["seq"]),
                    "type": str(r["type"]),
                    "data": json.loads(str(r["data_json"])),
                    "createdAt": str(r["created_at"]),
                }
                for r in rows
            ]
            return self.live.replay(events, cursor, limit) if getattr(self, "live", None) else events

    # ------------------------------------------------------------------
    # Row mappers
    # ------------------------------------------------------------------

    @staticmethod
    def _row_to_project(r: sqlite3.Row) -> ProjectRecord:
        return ProjectRecord(
            id=str(r["id"]),
            name=str(r["name"]),
            path=str(r["path"]),
            git=GitState(
                branch=str(r["git_branch"]),
                dirty_count=int(r["git_dirty_count"]),
                last_commit=str(r["git_last_commit"]),
                updated_at=str(r["git_updated_at"]),
            ),
        )

    @staticmethod
    def _row_to_room(r: sqlite3.Row) -> RoomRecord:
        return RoomRecord(
            id=str(r["id"]),
            project_id=str(r["project_id"]),
            name=str(r["name"]),
            member_ids=json.loads(str(r["member_ids_json"])),
            sessions=json.loads(str(r["sessions_json"])),
            created_at=str(r["created_at"]),
        )

    @staticmethod
    def _row_to_board_item(r: sqlite3.Row) -> BoardItem:
        return BoardItem(
            id=str(r["id"]),
            room_id=str(r["room_id"]),
            depends_on=json.loads(r["depends_on"]),
            claimed_by=r["claimed_by"],
            claimed_at=r["claimed_at"],
            acceptance=json.loads(r["acceptance"]) if r["acceptance"] else None,
            paths=json.loads(r["paths"]),
            mandate=json.loads(r["mandate"]) if r["mandate"] else None,
            title=str(r["title"]),
            status=BoardItemStatus(str(r["status"])),
            owner_id=r["owner_id"],
            summary=str(r["summary"]),
            priority=int(r["priority"]),
            artifact_ids=json.loads(str(r["artifact_ids_json"])),
            updated_by=str(r["updated_by"]),
            updated_at=str(r["updated_at"]),
            version=int(r["version"]),
        )

    @staticmethod
    def _row_to_minute(r: sqlite3.Row) -> MinuteEntry:
        return MinuteEntry(
            id=str(r["id"]),
            room_id=str(r["room_id"]),
            seq=int(r["seq"]),
            milestone_id=str(r["milestone_id"]),
            aligned_at=str(r["aligned_at"]),
            track=MinuteTrack(str(r["track"])),
            kind=MinuteKind(str(r["kind"])),
            author_id=str(r["author_id"]),
            title=str(r["title"]),
            bullets=json.loads(str(r["bullets_json"])),
            ref_message_ids=json.loads(str(r["ref_message_ids_json"])),
            board_item_id=r["board_item_id"],
            git_ref=r["git_ref"],
            git_project_id=r["git_project_id"],
            created_at=str(r["created_at"]),
        )
