"""Compose the seat scheduler from its domain services."""

from __future__ import annotations

import asyncio

from .approval_broker import ApprovalBroker
from .approval_rules import ApprovalRules
from .artifact_actions import ArtifactActions
from .debate import DebateMachine
from .delivery_queue import DeliveryQueue
from .discussion_machine import DiscussionMachine
from .member_calls import MemberCalls
from .process_trace import ProcessTrace
from .prompt_builder import PromptBuilder
from .questions import Questions
from .recovery import Recovery
from .scribe_worker import ScribeWorker
from .turn_runner import TurnRunner


class Scheduler(
    DeliveryQueue,
    TurnRunner,
    DiscussionMachine,
    MemberCalls,
    DebateMachine,
    ApprovalBroker,
    Recovery,
    ArtifactActions,
    PromptBuilder,
    ScribeWorker,
):
    def __init__(self, store, fleet, board, minutes):
        self.s, self.f, self.board, self.minutes = store, fleet, board, minutes
        self.trace = ProcessTrace(store)
        self.running = {}
        self.background = set()
        self.answers = {}
        self.rules = ApprovalRules(store)
        self.questions = Questions(self)
        self.active = {}
        self.stopping = False
        self.recovering = True
        self.recovery = None
        self.scribes = {}

    def participant(self, room, member, include_scribe=False):
        rec = self.s.db.get_room(room)
        if not rec or (member not in rec.member_ids and not (include_scribe and member == "scribe")):
            raise ValueError("角色不属于此圆桌")

    def member(self, room, member):
        profile = self.s.profiles.profile(member)
        data = self.s.profiles.summary(profile)
        if not room:
            return data
        bind = self.s.binding(room, member)
        if bind:
            data.update(model=bind["model"], modelVerified=bool(bind["verified"]))
        data["queued"] = self.s.sql.execute(
            "SELECT count(*) FROM host_work WHERE room=? AND member=? AND state='queued'", (room, member)
        ).fetchone()[0]
        state = self.s.obj("member", room, member, {})
        return {
            **data,
            **state,
            "roomId": room,
            "workspace": self.f.workspace(room, member),
            "agentSettings": self.f.settings.view(room, member),
            "nativeProject": self.f.native.seat(room, member),
            "turnKey": self.active[room, member]["reply"]
            if (room, member) in self.active and state.get("status") not in ("idle", "error")
            else None,
        }

    def status(self, room, member, state, detail=None):
        before = (self.s.obj("member", room, member) or {}).get("status")
        payload = {"status": state, "activity": detail, "unavailableReason": detail if state == "error" else None}
        self.s.save("member", room, member, payload)
        self.s.event("member.updated", room, self.member(room, member))
        if before != state and "awaitingReply" in (before, state):
            # 人工席位开始或结束等你转交：刷新“待你处理”。
            self.s.event("attention.updated", room, {"roomId": room, "source": "member.updated", "memberId": member})

    async def close(self):
        self.stopping = True
        tasks = [*self.running.values(), *self.scribes.values(), *self.background]
        if self.recovery:
            tasks.append(self.recovery)
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        self.trace.close()
        await self.f.close()
