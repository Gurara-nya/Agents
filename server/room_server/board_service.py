"""Tracking board service with project-shared Git status and optional read-only JSON mirror."""

from __future__ import annotations

import asyncio
import json
import shutil
import subprocess
from pathlib import Path
from typing import Any

from agy_acp.processes import external_environment

from .errors import NotFound
from .hooks import HookBus, HookContext, HookEvent
from .models import (
    BoardItem,
    BoardItemStatus,
    BoardSnapshot,
    GitState,
    ProjectRecord,
    RoomRecord,
)
from .storage import RoomDatabase, write_mirror


class BoardService:
    """Manages project-shared Git metadata, multiple topic rooms per project, and per-room tracking boards."""

    def __init__(
        self,
        db: RoomDatabase,
        hooks: HookBus,
        *,
        mirror_dir: str | Path | None = None,
    ) -> None:
        self.db = db
        self.hooks = hooks
        self.mirror_dir = Path(mirror_dir) if mirror_dir else None

    # ------------------------------------------------------------------
    # Projects & topic rooms (multiple roundtables sharing one Git repo)
    # ------------------------------------------------------------------

    def register_project(self, *, project_id: str, name: str, path: str) -> ProjectRecord:
        git = self._probe_git(path)
        return self.db.upsert_project(project_id=project_id, name=name, path=path, git=git)

    def create_topic_room(
        self,
        *,
        project_id: str,
        name: str,
        member_ids: list[str],
        room_id: str | None = None,
        sessions: dict[str, str] | None = None,
        goal: str = "",
    ) -> RoomRecord:
        if self.db.get_project(project_id) is None:
            raise NotFound(f"Unknown project: {project_id}")
        room = self.db.create_room(
            room_id=room_id,
            project_id=project_id,
            name=name,
            member_ids=member_ids,
            sessions=sessions,
            goal=goal,
        )
        self._write_board_mirror(self.db.get_board_snapshot(room.id))
        return room

    # ------------------------------------------------------------------
    # Project-shared Git status
    # ------------------------------------------------------------------

    async def refresh_git_status(self, project_id: str) -> GitState:
        proj = self.db.get_project(project_id)
        if proj is None:
            raise NotFound(f"Unknown project: {project_id}")
        probed = await asyncio.to_thread(self._probe_git, proj.path)
        updated = self.db.update_project_git(
            project_id,
            branch=probed.branch,
            dirty_count=probed.dirty_count,
            last_commit=probed.last_commit,
        )
        if (
            self.db.effects
            and (probed.dirty_count, probed.last_commit) != (proj.git.dirty_count, proj.git.last_commit)
            and probed.dirty_count
        ):
            host = self.db.effects.h
            with host.s.transaction():
                for room in self.db.list_rooms(project_id):
                    host.collaboration_api.automations.suggest(
                        room.id,
                        "git",
                        f"{project_id}/{probed.last_commit}/{probed.dirty_count}",
                        "工作树出现新的未提交修改",
                        room.member_ids[0] if room.member_ids else None,
                    )
        await self._emit_git_updated(project_id, updated)
        return updated

    # ------------------------------------------------------------------
    # Per-room tracking board
    # ------------------------------------------------------------------

    def get_board(self, room_id: str) -> BoardSnapshot:
        return self.db.get_board_snapshot(room_id)

    async def set_focus(
        self,
        room_id: str,
        *,
        goal: str | None = None,
        focus_item_id: Any = ...,
        expected_version: int | None = None,
        actor_id: str = "system",
    ) -> BoardSnapshot:
        snap = self.db.set_board_meta(
            room_id, goal=goal, focus_item_id=focus_item_id, expected_version=expected_version
        )
        await self._after_board_mutation(snap, actor_id=actor_id)
        return snap

    async def upsert_item(
        self,
        room_id: str,
        *,
        title: str,
        status: BoardItemStatus | str = BoardItemStatus.TODO,
        item_id: str | None = None,
        owner_id: str | None = None,
        summary: str = "",
        priority: int = 0,
        artifact_ids: list[str] | None = None,
        updated_by: str = "system",
        expected_version: int | None = None,
    ) -> tuple[BoardItem, BoardSnapshot]:
        st = status if isinstance(status, BoardItemStatus) else BoardItemStatus(status)
        item, snap = self.db.upsert_board_item(
            room_id,
            item_id=item_id,
            title=title,
            status=st,
            owner_id=owner_id,
            summary=summary,
            priority=priority,
            artifact_ids=artifact_ids,
            updated_by=updated_by,
            expected_version=expected_version,
        )
        await self._after_board_mutation(snap, actor_id=updated_by, board_item_id=item.id)
        return item, snap

    async def delete_item(self, room_id: str, item_id: str, *, actor_id: str = "system") -> BoardSnapshot:
        snap = self.db.delete_board_item(room_id, item_id)
        await self._after_board_mutation(snap, actor_id=actor_id)
        return snap

    # ------------------------------------------------------------------
    # Internals
    # ------------------------------------------------------------------

    async def _after_board_mutation(
        self,
        snap: BoardSnapshot,
        *,
        actor_id: str,
        board_item_id: str | None = None,
    ) -> None:
        self._write_board_mirror(snap)
        await self.hooks.emit(
            HookContext(
                event=HookEvent.BOARD_UPDATED,
                room_id=snap.room_id,
                project_id=snap.project_id,
                actor_id=actor_id,
                board_item_id=board_item_id,
                payload=snap.to_json(),
            )
        )

    async def _emit_git_updated(self, project_id: str, git: GitState, *, actor_id: str = "system") -> None:
        data = {"projectId": project_id, "git": git.to_json()}
        for room in self.db.list_rooms(project_id):
            self._write_board_mirror(self.db.get_board_snapshot(room.id))
        await self.hooks.emit(
            HookContext(
                event=HookEvent.GIT_UPDATED,
                project_id=project_id,
                actor_id=actor_id,
                payload=data,
            )
        )

    def _write_board_mirror(self, snap: BoardSnapshot, *, direct=False) -> None:
        if self.db.effects and not direct and self.mirror_dir:
            with self.db.transaction():
                self.db.effects.enqueue(
                    "mirror", snap.room_id, "board", {"version": snap.version, "git": snap.git.updated_at}
                )
            return
        if self.mirror_dir is None:
            return
        target = self.mirror_dir / f"board-{snap.room_id}.json"
        write_mirror(target, json.dumps(snap.to_json(), ensure_ascii=False, indent=2) + "\n", strict=direct)

    @staticmethod
    def _probe_git(path: str) -> GitState:
        if not shutil.which("git"):
            from .projects import embedded_status

            return embedded_status(path)
        p = Path(path)

        def git(*args: str) -> str:
            result = subprocess.run(
                ["git", "-C", str(p), *args],
                capture_output=True,
                env=external_environment(),
                check=False,
                encoding="utf8",
                errors="replace",
                timeout=5,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            return result.stdout.rstrip() if result.returncode == 0 else ""

        try:
            branch = git("symbolic-ref", "--short", "HEAD")
            commit = git("rev-parse", "--short", "HEAD")
            status = git("status", "--porcelain=v1")
            return GitState(
                branch=branch or ("HEAD" if commit else "—"),
                dirty_count=len(status.splitlines()),
                last_commit=commit,
            )
        except (OSError, subprocess.TimeoutExpired):
            return GitState(branch="—")
