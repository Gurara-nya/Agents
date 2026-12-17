from __future__ import annotations

import asyncio
import logging

from .fleet import Conflict
from .models import utc_now_iso
from .process_trace import clean
from .work_state import Delivery, transition


class DeliveryQueue:
    def busy(self):
        """Workers holding a parallel slot. A manual seat waiting for the user's paste holds none."""
        waiting = 0
        for key in self.running:
            entry = self.f.peers.get(key)
            if entry and getattr(entry[0], "waiting", False):
                waiting += 1
        return len(self.running) - waiting

    def kick(self):
        if self.stopping or self.recovering:
            return
        for row in self.s.sql.execute("SELECT DISTINCT room,member FROM host_work WHERE state='queued'"):
            key = tuple(row)
            conductors = len(self.orchestrator.conductor.active) if getattr(self, "orchestrator", None) else 0
            if self.busy() + conductors >= self.settings.get()["maxParallel"]:
                break
            if key not in self.running:
                task = self.s.obj("task", key[0], "current", {})
                pending = self._next(key, task)
                if pending:
                    self.running[key] = asyncio.create_task(self._worker(key))

    def _next(self, key, task):
        rows = self.s.sql.execute(
            "SELECT * FROM host_work WHERE room=? AND member=? AND state='queued' ORDER BY id", key
        )
        for row in rows:
            if getattr(self, "orchestrator", None):
                lock = self.s.sql.execute(
                    "SELECT run_id FROM orchestrator_member_locks WHERE room=? AND member=?", key
                ).fetchone()
                link = self.orchestrator.linked(row["room"], row["reply"])
                if lock and (not link or lock[0] != link[0]["id"]):
                    continue
                if link and link[0]["state"] != "running":
                    continue
            if row["task"] is None or self.s.task(key[0], row["task"]).get("status") == "running":
                return Delivery(**dict(row))
        return None

    async def _worker(self, key):
        try:
            while not self.stopping:
                async with self.f.locks[key]:
                    row = self._next(key, self.s.obj("task", key[0], "current", {}))
                    if not row:
                        break
                    self.active[key] = row
                    try:
                        await self._turn(row)
                    except asyncio.CancelledError:
                        raise
                    except Exception as exc:
                        recorded = self.s.sql.execute(
                            "SELECT state FROM host_work WHERE id=?", (row["id"],)
                        ).fetchone()
                        if recorded and recorded["state"] == "done":
                            logging.getLogger(__name__).exception(
                                "Native reply committed; post-processing needs reconciliation for work %s",
                                row["id"],
                            )
                            continue
                        state = (
                            "cancelled"
                            if isinstance(exc, InterruptedError)
                            or self.s.obj("cancel", row["room"], str(row["id"]), False)
                            else "uncertain"
                            if isinstance(exc, (TimeoutError, ConnectionError, BrokenPipeError))
                            else "failed"
                        )
                        self.expire(key)
                        msg = str(exc) or type(exc).__name__
                        peer = self.f.peers.get(key)
                        if peer and getattr(peer[0], "proc", None) and peer[0].proc.returncode is not None:
                            tail = getattr(getattr(peer[0], "client", None), "stderr_lines", []) or getattr(
                                peer[0], "stderr_lines", []
                            )
                            msg = clean(
                                msg
                                + " · exit="
                                + str(peer[0].proc.returncode)
                                + " "
                                + (" / ".join(list(tail)[-4:]))[-1500:]
                            )
                            if peer[2]:
                                msg = msg.replace(peer[2], "[redacted]")
                            with self.s.transaction():
                                self.s.save(
                                    "runtimeFailure",
                                    row["room"],
                                    row["member"],
                                    {"reason": msg, "at": utc_now_iso(), "memberId": row["member"]},
                                )
                        self._failed(row, state, msg)
                        await self.f.retire(*key)
                    finally:
                        if key in self.f.run_workspaces:
                            self.f.run_workspaces.pop(key, None)
                            await self.f.retire(*key)
                        self.expire(key)
                        self.active.pop(key, None)
                        self.f.turn_policy.pop(key, None)
                        settings = self.f.settings.view(*key)
                        if settings["effective"].get("planGate", settings["requested"]["planGate"]) != "off":
                            await self.f.retire(*key)
                        if not self.stopping:
                            with self.s.transaction():
                                self.work_items.resume_room(key[0])
        finally:
            self.running.pop(key, None)
            self.kick()

    def _cancel_queued(self, row):
        room, member, turn = row["room"], row["member"], row["reply"]
        changed = transition(self.s, row["id"], "cancelled", expected="queued")
        if not changed.rowcount:
            raise Conflict("目标回合已切换状态")
        if self.s.sql.execute("SELECT 1 FROM host_messages WHERE room=? AND id=?", (room, turn)).fetchone():
            self.s.change(room, turn, state="cancelled")
        self.s.delivery(room, row["source"], member, "cancelled")
        self.trace.cancel_queued(room, turn)
        if orch := getattr(self, "orchestrator", None):
            orch.completed(room, turn, "cancelled")
        task = self.s.task(room, row["task"])
        if row["task"] and task.get("id") == row["task"] and task.get("protocol") == "debate":
            self.debate_settled(row, "cancelled")
        elif row["task"] and task.get("id") == row["task"] and task.get("status") in ("running", "paused"):
            remaining = self.s.sql.execute(
                "SELECT 1 FROM host_work WHERE room=? AND task=? AND state IN ('queued','preparing','working') LIMIT 1",
                (room, row["task"]),
            ).fetchone()
            if remaining is None:
                task.update(status="awaitingUser", holderId="user")
                self.s.save_task(room, task)
        self.s.event("member.updated", room, self.member(room, member))
        self.s.event("room.updated", room, self.s.room(room))

    def remove_message(self, room, mid, *, recall):
        """Claim queued deliveries and redact the timeline in one transaction.

        A racing worker can win the claim, but recall must never interrupt it.
        Keep ids, sequence numbers and request hashes for references and retries.
        """
        reason = "recalled" if recall else "deleted"
        with self.s.transaction():
            msg = self.s.message(room, mid)
            meta = msg.get("meta", {})
            if meta.get("removed"):
                if meta["removed"] != reason:
                    raise Conflict("这条消息已被移除")
                return meta["receipt"]
            if recall and meta.get("recallReceipt"):
                return meta["recallReceipt"]
            if msg.get("kind", "chat") != "chat" or msg["authorId"] == "system":
                raise Conflict("不能移除系统事件")
            rows = self.s.sql.execute(
                "SELECT * FROM host_work WHERE room=? AND source=? ORDER BY id", (room, mid)
            ).fetchall()
            queued = [row for row in rows if row["state"] == "queued"]
            remove = True
            if recall:
                if msg["authorId"] != "user" or msg.get("mode", meta.get("mode")) not in ("direct", "fanout"):
                    raise Conflict("只能撤回排队中的对话消息")
                if not queued:
                    raise Conflict("消息已开始处理或已离开队列，未中断任何任务")
                remove = len(queued) == len(rows)
                for row in queued:
                    self._cancel_queued(row)
            elif msg["state"] == "streaming" or any(
                r["state"] in ("queued", "preparing", "working") for r in rows
            ):
                raise Conflict("消息仍在排队或处理中，请先撤回或停止相关任务")

            ids = [mid] if remove else []
            # One reply card may contain additional posts made by the same turn.
            turn = (msg.get("processRef") or {}).get("turnKey")
            if turn:
                ids.extend(r[0] for r in self.s.sql.execute(
                    """SELECT id FROM host_messages WHERE room=? AND round_id=? AND removed=0 AND id!=?
                       AND json_extract(payload,'$.authorId')=? AND json_extract(payload,'$.meta.producerTurnKey')=?""",
                    (room, msg["roundId"], mid, msg["authorId"], turn),
                ))
            receipt = {"removedIds": ids, "cancelled": [r["member"] for r in queued]}
            if not remove:
                self.s.change(room, mid, meta={**meta, "recallReceipt": receipt})
            if remove and meta.get("type") == "userSteer":
                self.trace.remove_steer(room, meta.get("turnKey"), mid)
            for target in ids:
                if target != mid and self.s.sql.execute(
                    "SELECT 1 FROM host_work WHERE room=? AND source=? AND state IN ('queued','preparing','working')",
                    (room, target),
                ).fetchone():
                    raise Conflict("这条答复仍有成员在处理")
                self.s.sql.execute("UPDATE host_messages SET removed=1 WHERE room=? AND id=?", (room, target))
                self.s.change(
                    room, target, body="", attachmentIds=[], artifactIds=[], toolCalls=[],
                    processRef=None, purpose="normal", meta={
                        "removed": reason, "receipt": receipt,
                        **({"allowMemberCalls": False} if meta.get("allowMemberCalls") is False else {}),
                    },
                )
            self.s.event("room.updated", room, self.s.room(room))
        if recall:
            self.kick()
        return receipt

    async def stop_all(self, room):
        """Freeze every delivery and producer in this room before awaiting native interrupts."""
        interrupts = []
        active = queued = 0
        with self.s.transaction():
            tasks = {task["id"]: task for task in self.s.objects("discussionTask", room)}
            current = self.s.task(room)
            if current:
                tasks.setdefault(current["id"], current)
            for task in tasks.values():
                if task["status"] in ("running", "paused", "awaitingUser"):
                    task.update(status="stopped", holderId=None)
                    self.s.save_task(room, task)
                    if task["mode"] in ("relay", "discuss"):
                        self.task_card(room, task, "blocked", "user")
            rows = self.s.sql.execute(
                "SELECT * FROM host_work WHERE room=? AND state IN ('queued','preparing','working') ORDER BY id",
                (room,),
            ).fetchall()
            if orch := getattr(self, "orchestrator", None):
                for (rid,) in self.s.sql.execute(
                    "SELECT id FROM orchestrator_runs WHERE room=? AND state NOT IN ('done','failed','stopped')",
                    (room,),
                ).fetchall():
                    run = orch.get(room, rid)
                    orch.lifecycle(run, "stop", {"cancelActiveTurns": False, "reason": "用户停止本桌全部任务"})
                    orch.save(run)
            for row in rows:
                if row["state"] == "queued":
                    self._cancel_queued(row)
                    queued += 1
                    continue
                if self.s.obj("cancel", room, str(row["id"]), False):
                    continue
                self.s.save("cancel", room, str(row["id"]), True)
                key = (room, row["member"])
                self.expire(key)
                active += 1
                if row["state"] == "working" and (entry := self.f.peers.get(key)):
                    interrupts.append(self._interrupt_turn(key, row["id"], entry))
        await asyncio.gather(*interrupts)
        self.kick()
        return {"queued": queued, "active": active}

    async def _interrupt_turn(self, key, work_id, entry):
        try:
            await asyncio.wait_for(entry[0].cancel(), timeout=5)
        except (OSError, RuntimeError, TimeoutError):
            row = self.active.get(key)
            if row and row["id"] == work_id and self.f.peers.get(key) is entry:
                await self.f.retire(*key)

    async def cancel(self, room, member, expected=None):
        key = (room, member)
        active = self.active.get(key)
        turn = expected if expected is not None else (active["reply"] if active is not None else None)
        if not turn:
            raise Conflict("目标回合已结束或不存在")
        with self.s.transaction():
            row = self.s.sql.execute(
                "SELECT * FROM host_work WHERE room=? AND member=? AND reply=?", (room, member, turn)
            ).fetchone()
            if row is None:
                raise Conflict("目标回合已结束或不存在")
            queued = row["state"] == "queued"
            if queued:
                self._cancel_queued(row)
            else:
                if row["state"] not in ("preparing", "working") or active is None or active["reply"] != turn:
                    raise Conflict("目标回合已结束或已切换")
                already = self.s.obj("cancel", room, str(row["id"]), False)
                self.s.save("cancel", room, str(row["id"]), True)
        if queued:
            self.kick()
            return {"cancelled": True, "turnKey": turn, "scope": "queued"}
        self.expire(key)
        if not already and row["state"] == "working" and key in self.f.peers:
            await self.f.peers[key][0].cancel()
        return {"cancelled": True, "turnKey": turn, "scope": "active"}
