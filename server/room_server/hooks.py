"""Lifecycle Hook Bus and pluggable lightweight Scribe runner for parallel time-aligned minutes."""

from __future__ import annotations

import asyncio
import logging
from collections import defaultdict
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field
from enum import StrEnum
from typing import Any, Protocol

from .models import MinuteKind, utc_now_iso


class HookEvent(StrEnum):
    BOARD_UPDATED = "board.updated"
    GIT_UPDATED = "project.git_updated"
    HANDOFF_COMPLETED = "handoff.completed"
    DISCUSSION_CONVERGED = "discussion.converged"
    ARTIFACT_PINNED = "artifact.pinned"
    DECISION_MADE = "decision.made"
    MINUTES_APPENDED = "minutes.appended"


@dataclass(slots=True)
class HookContext:
    """Payload delivered to lifecycle hooks. Carries milestone_id & aligned_at for dual-track sync."""

    event: HookEvent
    room_id: str | None = None
    project_id: str | None = None
    milestone_id: str | None = None
    aligned_at: str = field(default_factory=utc_now_iso)
    actor_id: str = "system"
    kind: MinuteKind = MinuteKind.PROGRESS
    title: str = ""
    bullets: list[str] = field(default_factory=list)
    ref_message_ids: list[str] = field(default_factory=list)
    board_item_id: str | None = None
    git_ref: str | None = None
    payload: dict[str, Any] = field(default_factory=dict)


HookHandler = Callable[[HookContext], Awaitable[None]]


class HookBus:
    """Async lifecycle hook dispatcher connecting board mutations, handoffs, and the lightweight Scribe."""

    def __init__(self) -> None:
        self.failures = 0
        self.active_failures = {}
        self._handlers: dict[HookEvent, list[HookHandler]] = defaultdict(list)

    def on(self, event: HookEvent, handler: HookHandler) -> Callable[[], None]:
        self._handlers[event].append(handler)

        def unsubscribe() -> None:
            handlers = self._handlers.get(event, [])
            if handler in handlers:
                handlers.remove(handler)
                if handler not in handlers:
                    self.active_failures.pop((event, id(handler)), None)

        return unsubscribe

    async def emit(self, ctx: HookContext) -> None:
        handlers = list(self._handlers.get(ctx.event, []))
        if not handlers:
            return
        async def invoke(handler):
            key = ctx.event, id(handler)
            try:
                await handler(ctx)
            except Exception as exc:  # noqa: BLE001 - isolate independent lifecycle handlers
                self.failures += 1
                if handler in self._handlers[ctx.event]:
                    count, _ = self.active_failures.get(key, (0, ""))
                    self.active_failures[key] = count + 1, type(exc).__name__
                logging.getLogger(__name__).warning("Hook %s failed (%s)", ctx.event, type(exc).__name__)
            else:
                self.active_failures.pop(key, None)

        await asyncio.gather(*(invoke(handler) for handler in handlers), return_exceptions=True)


@dataclass(slots=True)
class ScribeDraft:
    title: str
    bullets: list[str]
    kind: MinuteKind
    board_item_id: str | None = None
    git_ref: str | None = None


class ScribeRunner(Protocol):
    """Interface for the independent lightweight Scribe backend.

    Replace [PlaceholderScribeRunner] with a real lightweight model call
    (e.g., Gemini Flash / Codex mini) once LLM dispatch is wired up.
    """

    scribe_id: str
    model_name: str

    async def summarize(self, ctx: HookContext, board_snapshot: dict[str, Any]) -> ScribeDraft:
        ...


class PlaceholderScribeRunner:
    """Deterministic placeholder Scribe that runs in parallel and stays time-aligned with handoffs."""

    def __init__(self, scribe_id: str = "scribe", model_name: str = "lightweight-scribe (placeholder)") -> None:
        self.scribe_id = scribe_id
        self.model_name = model_name

    async def summarize(self, ctx: HookContext, board_snapshot: dict[str, Any]) -> ScribeDraft:
        items = board_snapshot.get("items") or []
        doing = [i["title"] for i in items if i.get("status") == "doing"]
        review = [i["title"] for i in items if i.get("status") == "review"]
        blocked = [i["title"] for i in items if i.get("status") == "blocked"]
        git = board_snapshot.get("git") or {}
        branch = git.get("branch", "main")
        dirty = git.get("dirtyCount", 0)

        bullets: list[str] = []
        if ctx.event == HookEvent.HANDOFF_COMPLETED:
            target = ctx.payload.get("to") or "下一位成员"
            bullets.append(f"节点追踪：{ctx.actor_id} → {target} 完成交接，已与参会简报时间对齐。")
        elif ctx.event == HookEvent.DISCUSSION_CONVERGED:
            bullets.append(f"圆桌收敛：由 {ctx.actor_id} 触发收敛节点，共识已记录。")
        elif ctx.event == HookEvent.ARTIFACT_PINNED:
            bullets.append(f"产物上桌：{ctx.title or '新产物'} 已挂载到跟踪面板。")
        else:
            bullets.append(f"决策记录：{ctx.title or '节点更新'}（发起者：{ctx.actor_id}）。")

        if ctx.bullets:
            bullets.append(f"核心要点核对：{ctx.bullets[0]}")
        status_parts: list[str] = []
        if doing:
            status_parts.append(f"进行中 {len(doing)} 项")
        if review:
            status_parts.append(f"待审阅 {len(review)} 项")
        if blocked:
            status_parts.append(f"阻塞 {len(blocked)} 项")
        board_line = "、".join(status_parts) if status_parts else f"共 {len(items)} 项卡片"
        bullets.append(f"桌面与 Git 实况：{board_line}；分支 {branch}（未提交改动 {dirty}）。")

        title = f"[书记员对齐] {ctx.title or ctx.event.value}"
        return ScribeDraft(
            title=title,
            bullets=bullets,
            kind=ctx.kind,
            board_item_id=ctx.board_item_id,
            git_ref=ctx.git_ref or git.get("lastCommit") or None,
        )
