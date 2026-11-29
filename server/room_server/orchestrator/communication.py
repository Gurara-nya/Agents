"""Bounded auxiliary member turns for discussions, follow-ups and peer delivery."""

from ..models import utc_now_iso
from ..storage import new_id


class Communication:
    def notify_member(self, r, member, text, *, wake, discussion=None, source=None):
        room = r["roomId"]
        if source is None:
            source = self.s.post(
                room,
                "system",
                text,
                [member],
                round_source=r["rootMessageId"],
                kind="event",
                meta={"type": "orchestrator.message", "runId": r["id"], "discussionId": discussion},
            )["id"]
        if not wake:
            return
        pending = r.setdefault("_mail", [])
        pending.append({"member": member, "message": source, "text": text, "discussion": discussion})
        self.drain_mail(r)

    def drain_mail(self, r):
        if r["state"] != "running":
            return
        room, rid = r["roomId"], r["id"]
        for mail in list(r.get("_mail", [])):
            member = mail["member"]
            busy = self.sql.execute(
                "SELECT 1 FROM host_work WHERE room=? AND member=? AND state IN ('queued','working','preparing')",
                (room, member),
            ).fetchone()
            locked = self.sql.execute(
                "SELECT 1 FROM orchestrator_member_locks WHERE room=? AND member=?", (room, member)
            ).fetchone()
            if busy or locked:
                continue
            if mail["discussion"] and not any(
                d["id"] == mail["discussion"] and d["state"] == "active" for d in r["discussions"]
            ):
                r["_mail"].remove(mail)
                continue
            if r["budget"]["turnsUsed"] >= r["budget"]["maxTurns"]:
                self.item(r, "budget_exhausted", "运行预算已耗尽")
                break
            if (
                self.sql.execute(
                    "SELECT count(*) FROM orchestrator_member_locks WHERE run_id=?", (rid,)
                ).fetchone()[0]
                >= r["budget"]["maxParallel"]
            ):
                break
            if (
                self.sql.execute(
                    "SELECT count(*) FROM host_work WHERE state IN ('queued','working','preparing')"
                ).fetchone()[0]
                >= self.h.settings.get()["maxParallel"]
            ):
                break
            tid = new_id("follow")
            self.sql.execute(
                "INSERT INTO orchestrator_member_locks VALUES(?,?,?,?,?,?)",
                (room, member, rid, tid, r["iteration"], 1),
            )
            key = self.s.enqueue(room, mail["message"], member)
            self.sql.execute(
                "INSERT INTO orchestrator_turn_links VALUES(?,?,?,?,?,?,?)",
                (room, key, rid, None, r["iteration"], 1, "member"),
            )
            r.setdefault("_aux", []).append(
                {
                    "taskId": tid,
                    "ownerId": member,
                    "turnKey": key,
                    "state": "working",
                    "iteration": r["iteration"],
                    "attempt": 1,
                    "report": None,
                    "lastActivityAt": utc_now_iso(),
                    "discussion": mail["discussion"],
                }
            )
            r["budget"]["turnsUsed"] += 1
            r["_mail"].remove(mail)
            self.s.db.after_commit(self.h.q.kick)

    def finish_aux(self, r, t, key, state):
        t["state"] = state
        if state != "uncertain":
            self.release(r, t)
        else:
            self.item(r, "task_escalated", "辅助回合结果待核对", metadata={"turnKey": key})
        if t["discussion"] and state == "done":
            d = next(x for x in r["discussions"] if x["id"] == t["discussion"])
            answer = self.s.message(r["roomId"], key)["body"]
            d["summary"] = answer[:4000]
            count = d.get("usedMessages", 0) + 1
            d["usedMessages"] = count
            d["usedRounds"] = (count + len(d["members"]) - 1) // len(d["members"])
            if count >= len(d["members"]) * d["roundsLimit"]:
                d["state"] = "done"
            else:
                self.notify_member(
                    r,
                    d["members"][count % len(d["members"])],
                    d["topic"] + "\n" + answer,
                    wake=True,
                    discussion=d["id"],
                )
        self.drain_mail(r)
        self.wake(r, "成员后续回合：" + state)
        self.save(r)
