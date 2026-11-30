from __future__ import annotations

import logging

from .work_state import transition


class Recovery:
    async def recover(self):
        for room in self.s.db.list_rooms():
            self.questions.recover(room.id)
            for item in self.s.objects("approval", room.id):
                if not item.get("resolvedOptionId"):
                    self._resolve_record(room.id, item, "expired")
        for row in self.s.sql.execute(
            "SELECT * FROM host_work WHERE state IN ('working','preparing') ORDER BY id"
        ).fetchall():
            if row["state"] == "preparing":
                with self.s.transaction():
                    transition(self.s, row["id"], "queued")
                    self.s.delivery(row["room"], row["source"], row["member"], "queued")
                continue
            if getattr(self, "orchestrator", None) and self.orchestrator.linked(row["room"], row["reply"]):
                if await self.orchestrator.reconcile_turn(row):
                    continue
                self._failed(row, "uncertain", "指挥任务中断，等待核对执行证据")
                continue
            if self.s.profiles.profile(row["member"])["vendor"] == "manual":
                # 人工席位没有原生回合可核对：重新排队，再次等你粘贴回复（输入按当前圆桌重新整理）。
                with self.s.transaction():
                    transition(self.s, row["id"], "queued")
                    self.s.delivery(row["room"], row["source"], row["member"], "queued")
                continue
            try:
                existing = self.s.binding(row["room"], row["member"])
                if existing and existing["vendor"] == "openai" and existing["native"] and row["native_turn"]:
                    reader = self.f.factory("openai", self.f.root)
                    try:
                        if hasattr(reader, "recorded_status"):
                            await reader.start()
                            state = await reader.recorded_status(existing["native"], row["native_turn"])
                            if state in ("interrupted", "failed"):
                                self._failed(
                                    row,
                                    "cancelled" if state == "interrupted" else "failed",
                                    "Codex 已记录回合中断"
                                    if state == "interrupted"
                                    else "Codex 已记录回合失败",
                                )
                                continue
                    finally:
                        await reader.close()
                peer = await self.f.ensure(row["room"], row["member"])
                marker = f"[Agents delivery {row['id']} / {row['reply']}]"
                if hasattr(peer, "completed_answer"):
                    answer = await peer.completed_answer(peer.sid, row["native_turn"], marker)
                    if answer:
                        await self.finish(row, answer, 0, peer.model)
                        continue
                else:
                    # ACP has replay but no durable per-turn completion receipt.
                    await peer.history(peer.sid)
                    await peer.setup(peer.sid, peer.model, self.f.writable(row["room"], row["member"]))
                raise ValueError("无法确认原生回合终态")
            except Exception:
                logging.getLogger(__name__).debug("Could not verify the native turn during recovery", exc_info=True)
                self._failed(row, "uncertain", "原生回合结果待核对，未自动重发")
        if getattr(self, "effects", None):
            self.effects.wake.set()
        with self.s.transaction():
            for room in self.s.db.list_rooms():
                self.work_items.resume_room(room.id)
        if orch := getattr(self, "orchestrator", None):
            orch.recover()
        self.recovering = False
        self.kick()
        for room in self.s.db.list_rooms():
            self.wake_scribe(room.id)
