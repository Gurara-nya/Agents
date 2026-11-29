"""Dual-track, time-aligned minutes service (Participant handoff track || Lightweight Scribe track)."""

from __future__ import annotations

from collections import OrderedDict
from pathlib import Path

from .board_service import BoardService
from .hooks import (
    HookBus,
    HookContext,
    HookEvent,
    PlaceholderScribeRunner,
    ScribeRunner,
)
from .models import (
    AlignedMilestone,
    MinuteEntry,
    MinuteKind,
    MinuteTrack,
    utc_now_iso,
)
from .storage import RoomDatabase, new_id, write_mirror


class MinutesService:
    """Maintains parallel participant-handoff minutes and independent lightweight-scribe minutes aligned by time."""

    def __init__(
        self,
        db: RoomDatabase,
        hooks: HookBus,
        board_service: BoardService,
        *,
        scribe: ScribeRunner | None = None,
        mirror_dir: str | Path | None = None,
    ) -> None:
        self.db = db
        self.hooks = hooks
        self.board_service = board_service
        self.defer_scribe = None
        self.workspace_project_for_member = None
        self.scribe_model_for_room = lambda _room: self.scribe.model_name
        self.scribe: ScribeRunner = scribe or PlaceholderScribeRunner()
        self.mirror_dir = Path(mirror_dir) if mirror_dir else None

        # Wire automatic lightweight Scribe hook onto key roundtable milestones.
        for evt in (
            HookEvent.HANDOFF_COMPLETED,
            HookEvent.DISCUSSION_CONVERGED,
            HookEvent.ARTIFACT_PINNED,
            HookEvent.DECISION_MADE,
        ):
            self.hooks.on(evt, self._on_milestone_for_scribe)

    # ------------------------------------------------------------------
    # Track 1: Participant AI brief (invoked via MCP minutes_append on handoff)
    # ------------------------------------------------------------------

    async def append_participant_brief(
        self,
        *,
        room_id: str,
        author_id: str,
        title: str,
        bullets: list[str],
        kind: MinuteKind | str = MinuteKind.HANDOFF,
        milestone_id: str | None = None,
        aligned_at: str | None = None,
        to_member_id: str | None = None,
        ref_message_ids: list[str] | None = None,
        board_item_id: str | None = None,
        git_ref: str | None = None,
        trigger_scribe: bool = True,
    ) -> tuple[MinuteEntry, MinuteEntry | None]:
        """Record a participant's handoff/node brief and trigger the parallel lightweight Scribe on the same timestamp."""
        k = kind if isinstance(kind, MinuteKind) else MinuteKind(kind)
        mid = milestone_id or new_id("ms")
        anchor_time = aligned_at or utc_now_iso()
        snap = self.board_service.get_board(room_id)
        working = (
            self.workspace_project_for_member(room_id, author_id)
            if self.workspace_project_for_member
            else self.db.get_project(snap.project_id)
        )
        effective_git_ref = git_ref or working.git.last_commit or None

        entry = self.db.append_minute_entry(
            room_id=room_id,
            milestone_id=mid,
            aligned_at=anchor_time,
            track=MinuteTrack.PARTICIPANT,
            queue_scribe=trigger_scribe and self.defer_scribe is not None,
            kind=k,
            author_id=author_id,
            title=title,
            bullets=bullets,
            ref_message_ids=ref_message_ids,
            board_item_id=board_item_id,
            git_ref=effective_git_ref,
            git_project_id=working.id,
        )
        await self._broadcast_entry(entry)

        scribe_entry: MinuteEntry | None = None
        if trigger_scribe:
            event = HookEvent.HANDOFF_COMPLETED if k == MinuteKind.HANDOFF else HookEvent.DISCUSSION_CONVERGED
            await self.hooks.emit(
                HookContext(
                    event=event,
                    room_id=room_id,
                    project_id=snap.project_id,
                    milestone_id=mid,
                    aligned_at=anchor_time,
                    actor_id=author_id,
                    kind=k,
                    title=title,
                    bullets=list(bullets),
                    ref_message_ids=list(ref_message_ids or []),
                    board_item_id=board_item_id,
                    git_ref=effective_git_ref,
                    payload={"to": to_member_id, "participantMinuteId": entry.id},
                )
            )
            aligned = self.get_aligned_milestone(room_id, mid)
            if aligned and aligned.scribe_entries:
                scribe_entry = aligned.scribe_entries[-1]
        return entry, scribe_entry

    # ------------------------------------------------------------------
    # Track 2: Independent lightweight Scribe brief
    # ------------------------------------------------------------------

    async def append_scribe_brief(
        self,
        *,
        room_id: str,
        milestone_id: str,
        aligned_at: str,
        title: str,
        bullets: list[str],
        kind: MinuteKind | str = MinuteKind.PROGRESS,
        ref_message_ids: list[str] | None = None,
        board_item_id: str | None = None,
        git_ref: str | None = None,
    ) -> MinuteEntry:
        k = kind if isinstance(kind, MinuteKind) else MinuteKind(kind)
        anchor = self.get_aligned_milestone(room_id, milestone_id)
        source = (
            next(
                (e for e in [*anchor.participant_entries, *anchor.user_entries] if e.git_ref == git_ref), None
            )
            if anchor
            else None
        )
        entry = self.db.append_minute_entry(
            room_id=room_id,
            milestone_id=milestone_id,
            aligned_at=aligned_at,
            track=MinuteTrack.SCRIBE,
            kind=k,
            author_id=self.scribe.scribe_id,
            title=title,
            bullets=bullets,
            ref_message_ids=ref_message_ids,
            board_item_id=board_item_id,
            git_ref=git_ref,
            git_project_id=source.git_project_id if source else None,
        )
        await self._broadcast_entry(entry)
        return entry

    # ------------------------------------------------------------------
    # User manual note ("记一笔")
    # ------------------------------------------------------------------

    async def append_user_note(
        self,
        *,
        room_id: str,
        title: str,
        bullets: list[str],
        kind: MinuteKind | str = MinuteKind.DECISION,
        milestone_id: str | None = None,
        aligned_at: str | None = None,
        ref_message_ids: list[str] | None = None,
        board_item_id: str | None = None,
        trigger_scribe: bool = False,
    ) -> MinuteEntry:
        k = kind if isinstance(kind, MinuteKind) else MinuteKind(kind)
        mid = milestone_id or new_id("ms")
        anchor_time = aligned_at or utc_now_iso()
        snap = self.board_service.get_board(room_id)
        entry = self.db.append_minute_entry(
            room_id=room_id,
            milestone_id=mid,
            aligned_at=anchor_time,
            track=MinuteTrack.USER,
            queue_scribe=trigger_scribe and self.defer_scribe is not None,
            kind=k,
            author_id="user",
            title=title,
            bullets=bullets,
            ref_message_ids=ref_message_ids,
            board_item_id=board_item_id,
            git_ref=snap.git.last_commit or None,
            git_project_id=snap.project_id,
        )
        await self._broadcast_entry(entry)
        if trigger_scribe:
            await self.hooks.emit(
                HookContext(
                    event=HookEvent.DECISION_MADE,
                    room_id=room_id,
                    project_id=snap.project_id,
                    milestone_id=mid,
                    aligned_at=anchor_time,
                    actor_id="user",
                    kind=k,
                    title=title,
                    bullets=list(bullets),
                    ref_message_ids=list(ref_message_ids or []),
                    board_item_id=board_item_id,
                    git_ref=snap.git.last_commit or None,
                )
            )
        return entry

    # ------------------------------------------------------------------
    # Querying & time alignment
    # ------------------------------------------------------------------

    def list_entries(self, room_id: str, track: MinuteTrack | None = None) -> list[MinuteEntry]:
        return self.db.list_minutes(room_id, track=track)

    def list_aligned_milestones(self, room_id: str) -> list[AlignedMilestone]:
        entries = self.db.list_minutes(room_id)
        buckets: OrderedDict[str, AlignedMilestone] = OrderedDict()
        for e in entries:
            ms = buckets.get(e.milestone_id)
            if ms is None:
                ms = AlignedMilestone(
                    milestone_id=e.milestone_id,
                    aligned_at=e.aligned_at,
                    kind=e.kind,
                )
                buckets[e.milestone_id] = ms
            if e.track == MinuteTrack.PARTICIPANT:
                ms.participant_entries.append(e)
            elif e.track == MinuteTrack.SCRIBE:
                ms.scribe_entries.append(e)
            else:
                ms.user_entries.append(e)
        return list(buckets.values())

    def get_aligned_milestone(self, room_id: str, milestone_id: str) -> AlignedMilestone | None:
        for ms in self.list_aligned_milestones(room_id):
            if ms.milestone_id == milestone_id:
                return ms
        return None

    def export_markdown(self, room_id: str) -> str:
        room = self.db.get_room(room_id)
        board = self.board_service.get_board(room_id)
        milestones = self.list_aligned_milestones(room_id)
        lines: list[str] = [
            f"# 会议纪要 · {room.name if room else room_id}",
            "",
            f"- 项目目标：{board.goal or '（未设置）'}",
            f"- 共享 Git 分支：`{board.git.branch}`（未提交改动 {board.git.dirty_count}"
            + (f"，最近提交 `{board.git.last_commit}`" if board.git.last_commit else "")
            + "）",
            f"- 轻量书记员：`{self.scribe_model_for_room(room_id)}`",
            "",
            "---",
            "",
        ]
        if not milestones:
            lines.append("_尚无纪要节点。_")
            return "\n".join(lines) + "\n"

        for idx, ms in enumerate(milestones, start=1):
            lines.append(f"## #{idx} · {ms.aligned_at} · `{ms.kind.value}` (`{ms.milestone_id}`)")
            lines.append("")
            for e in ms.user_entries:
                lines.append(f"### [用户拍板] {e.title}")
                for b in e.bullets:
                    lines.append(f"- {b}")
                lines.append("")
            for e in ms.participant_entries:
                refs = f"（关联消息：{', '.join(e.ref_message_ids)}）" if e.ref_message_ids else ""
                lines.append(f"### [参会交接 · {e.author_id}] {e.title}{refs}")
                for b in e.bullets:
                    lines.append(f"- {b}")
                lines.append("")
            for e in ms.scribe_entries:
                lines.append(f"### [轻量书记员 · 时间对齐] {e.title}")
                for b in e.bullets:
                    lines.append(f"- {b}")
                lines.append("")
        return "\n".join(lines)

    # ------------------------------------------------------------------
    # Hook handler & mirroring
    # ------------------------------------------------------------------

    async def _on_milestone_for_scribe(self, ctx: HookContext) -> None:
        if not ctx.room_id:
            return
        if self.defer_scribe is not None:
            self.defer_scribe(ctx)
            return
        mid = ctx.milestone_id or new_id("ms")
        snap = self.board_service.get_board(ctx.room_id)
        draft = await self.scribe.summarize(ctx, snap.to_json())
        await self.append_scribe_brief(
            room_id=ctx.room_id,
            milestone_id=mid,
            aligned_at=ctx.aligned_at,
            title=draft.title,
            bullets=draft.bullets,
            kind=draft.kind,
            ref_message_ids=ctx.ref_message_ids,
            board_item_id=draft.board_item_id,
            git_ref=draft.git_ref,
        )

    async def _broadcast_entry(self, entry: MinuteEntry) -> None:
        self._write_markdown_mirror(entry.room_id)
        await self.hooks.emit(
            HookContext(
                event=HookEvent.MINUTES_APPENDED,
                room_id=entry.room_id,
                milestone_id=entry.milestone_id,
                aligned_at=entry.aligned_at,
                actor_id=entry.author_id,
                kind=entry.kind,
                title=entry.title,
                bullets=list(entry.bullets),
                ref_message_ids=list(entry.ref_message_ids),
                board_item_id=entry.board_item_id,
                git_ref=entry.git_ref,
                payload=entry.to_json(),
            )
        )

    def _write_markdown_mirror(self, room_id: str, *, direct=False) -> None:
        if self.db.effects and not direct:
            return
        if self.mirror_dir is None:
            return
        target = self.mirror_dir / f"MINUTES-{room_id}.md"
        write_mirror(target, self.export_markdown(room_id), strict=direct)
