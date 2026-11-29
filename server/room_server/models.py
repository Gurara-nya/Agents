"""Data models for projects (shared Git), topic roundtables, tracking board, and dual-track minutes."""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime, timezone
from enum import StrEnum
from typing import Any


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


class BoardItemStatus(StrEnum):
    TODO = "todo"
    DOING = "doing"
    REVIEW = "review"
    BLOCKED = "blocked"
    DONE = "done"


class MinuteTrack(StrEnum):
    PARTICIPANT = "participant"  # 参会 AI 交接简报轨
    SCRIBE = "scribe"            # 轻量书记员客观纪要轨
    USER = "user"                # 用户人工拍板 / 记一笔


class MinuteKind(StrEnum):
    DECISION = "decision"
    HANDOFF = "handoff"
    PROGRESS = "progress"
    RISK = "risk"
    ARTIFACT = "artifact"


@dataclass(slots=True)
class GitState:
    branch: str = "main"
    dirty_count: int = 0
    last_commit: str = ""
    updated_at: str = field(default_factory=utc_now_iso)

    def to_json(self) -> dict[str, Any]:
        return {
            "branch": self.branch,
            "dirtyCount": self.dirty_count,
            "lastCommit": self.last_commit,
            "writeLockMemberId": None,
            "writeLockRoomId": None,
            "updatedAt": self.updated_at,
        }


@dataclass(slots=True)
class ProjectRecord:
    id: str
    name: str
    path: str
    git: GitState = field(default_factory=GitState)

    def to_json(self, rooms: list[RoomRecord] | None = None) -> dict[str, Any]:
        return {
            "id": self.id,
            "name": self.name,
            "path": self.path,
            "git": self.git.to_json(),
            "rooms": [r.to_json() for r in (rooms or [])],
        }


@dataclass(slots=True)
class RoomRecord:
    id: str
    project_id: str
    name: str
    member_ids: list[str] = field(default_factory=list)
    sessions: dict[str, str] = field(default_factory=dict)
    created_at: str = field(default_factory=utc_now_iso)

    def to_json(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "projectId": self.project_id,
            "name": self.name,
            "memberIds": list(self.member_ids),
            "sessions": dict(self.sessions),
            "createdAt": self.created_at,
        }


@dataclass(slots=True)
class BoardItem:
    id: str
    room_id: str
    title: str
    status: BoardItemStatus = BoardItemStatus.TODO
    owner_id: str | None = None
    summary: str = ""
    priority: int = 0
    artifact_ids: list[str] = field(default_factory=list)
    updated_by: str = "system"
    updated_at: str = field(default_factory=utc_now_iso)
    version: int = 1

    depends_on:list[str]=field(default_factory=list)
    claimed_by:str|None=None
    claimed_at:str|None=None
    acceptance:Any=None
    paths:list[str]=field(default_factory=list)
    mandate:dict|None=None
    run_id: str | None = None
    orchestrator_task_id: str | None = None
    iteration: int | None = None

    def to_json(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "roomId": self.room_id,
            **(
                {
                    "runId": self.run_id,
                    "orchestratorTaskId": self.orchestrator_task_id,
                    "iteration": self.iteration,
                }
                if self.run_id
                else {}
            ),
            "dependsOn": self.depends_on,
            "claimedBy": self.claimed_by,
            "claimedAt": self.claimed_at,
            "acceptance": self.acceptance,
            "paths": self.paths,
            "mandate": self.mandate,
            "title": self.title,
            "status": self.status.value,
            "ownerId": self.owner_id,
            "summary": self.summary,
            "priority": self.priority,
            "artifactIds": list(self.artifact_ids),
            "updatedBy": self.updated_by,
            "updatedAt": self.updated_at,
            "version": self.version,
        }


@dataclass(slots=True)
class BoardSnapshot:
    room_id: str
    project_id: str
    goal: str = ""
    focus_item_id: str | None = None
    git: GitState = field(default_factory=GitState)
    items: list[BoardItem] = field(default_factory=list)
    updated_at: str = field(default_factory=utc_now_iso)
    version: int = 1

    def to_json(self) -> dict[str, Any]:
        return {
            "roomId": self.room_id,
            "projectId": self.project_id,
            "goal": self.goal,
            "focusItemId": self.focus_item_id,
            "git": self.git.to_json(),
            "items": [i.to_json() for i in self.items],
            "updatedAt": self.updated_at,
            "version": self.version,
        }


@dataclass(slots=True)
class MinuteEntry:
    id: str
    room_id: str
    seq: int
    milestone_id: str
    aligned_at: str
    track: MinuteTrack
    kind: MinuteKind
    author_id: str
    title: str
    bullets: list[str] = field(default_factory=list)
    ref_message_ids: list[str] = field(default_factory=list)
    board_item_id: str | None = None
    git_ref: str | None = None
    git_project_id: str | None = None
    created_at: str = field(default_factory=utc_now_iso)

    def to_json(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "roomId": self.room_id,
            "seq": self.seq,
            "milestoneId": self.milestone_id,
            "alignedAt": self.aligned_at,
            "track": self.track.value,
            "kind": self.kind.value,
            "authorId": self.author_id,
            "title": self.title,
            "bullets": list(self.bullets),
            "refMessageIds": list(self.ref_message_ids),
            "boardItemId": self.board_item_id,
            "gitRef": self.git_ref,
            "gitProjectId": self.git_project_id,
            "createdAt": self.created_at,
        }


@dataclass(slots=True)
class AlignedMilestone:
    milestone_id: str
    aligned_at: str
    kind: MinuteKind
    participant_entries: list[MinuteEntry] = field(default_factory=list)
    scribe_entries: list[MinuteEntry] = field(default_factory=list)
    user_entries: list[MinuteEntry] = field(default_factory=list)

    def to_json(self) -> dict[str, Any]:
        return {
            "milestoneId": self.milestone_id,
            "alignedAt": self.aligned_at,
            "kind": self.kind.value,
            "participantEntries": [e.to_json() for e in self.participant_entries],
            "scribeEntries": [e.to_json() for e in self.scribe_entries],
            "userEntries": [e.to_json() for e in self.user_entries],
        }
