"""Weekly local-time triggers and explicit room-level observe/auto suggestions."""

import json
import re
from datetime import datetime, timezone
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from .collaboration_fields import words
from .file_store import ApiError
from .ledger import digest
from .models import utc_now_iso
from .storage import new_id


class Automations:
    def __init__(self, h):
        self.h = h
        self.s = h.s

    def get(self, aid):
        r = self.s.sql.execute("SELECT payload FROM automations WHERE id=?", (aid,)).fetchone()
        if not r:
            raise ApiError(404, "automation_not_found", "定时任务不存在")
        return json.loads(r[0])

    def save(self, body, aid=None, tag=None):
        old = self.get(aid) if aid else {}
        if old:
            self.s.profiles.check_tag(tag, old["etag"])
        if set(body) - {
            "name",
            "roomId",
            "timezone",
            "weekdays",
            "time",
            "prompt",
            "recipients",
            "mode",
            "enabled",
        }:
            raise ApiError(400, "invalid_automation", "定时任务字段无效")
        v = {"enabled": True, "mode": "direct", **old, **body}
        room = v.get("roomId")
        if not self.s.db.get_room(room):
            raise ApiError(404, "room_not_found", "圆桌不存在")
        words(v.get("prompt"), "prompt", 16000)
        try:
            ZoneInfo(v.get("timezone", ""))
        except (ValueError, TypeError, ZoneInfoNotFoundError):
            raise ApiError(400, "invalid_automation", "无效的 IANA 时区")
        days = v.get("weekdays")
        tm = v.get("time")
        people = v.get("recipients")
        mode = v["mode"]
        if (
            not isinstance(days, list)
            or not days
            or any(type(d) != int or not 1 <= d <= 7 for d in days)
            or not isinstance(tm, str)
            or not re.fullmatch(r"(?:[01]\d|2[0-3]):[0-5]\d", tm)
        ):
            raise ApiError(400, "invalid_automation", "星期为 ISO 1–7，时间为 HH:MM")
        if (
            not isinstance(people, list)
            or not all(isinstance(m, str) for m in people)
            or len(people) != len(set(people))
            or type(v["enabled"]) != bool
            or mode not in ("group", "direct", "fanout", "relay", "discuss", "orchestrate_observe")
            or not {
                "orchestrate_observe": len(people) == 0,
                "group": len(people) == 0,
                "direct": len(people) == 1,
            }.get(mode, 2 <= len(people) <= 32)
        ):
            raise ApiError(400, "invalid_automation", "收件人与发言方式不匹配")
        for m in people:
            self.h.q.participant(room, m)
        aid = aid or new_id("auto")
        rev = old.get("revision", 0) + 1
        v.update(id=aid, revision=rev, etag=f'"automation-{rev}"', updatedAt=utc_now_iso())
        with self.s.transaction():
            self.s.sql.execute(
                "INSERT INTO automations VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET room=excluded.room,enabled=excluded.enabled,payload=excluded.payload",
                (aid, room, int(v["enabled"]), json.dumps(v, ensure_ascii=False)),
            )
            self.s.event("automation.updated", room, v)
        return v

    def remove(self, aid, tag):
        v = self.get(aid)
        self.s.profiles.check_tag(tag, v["etag"])
        with self.s.transaction():
            self.s.sql.execute("DELETE FROM automations WHERE id=?", (aid,))
            self.s.event("automation.updated", v["roomId"], {"id": aid, "deleted": True})
        return {"id": aid, "deleted": True}

    def tick(self, now=None):
        now = now or datetime.now(timezone.utc)
        for (raw,) in self.s.sql.execute("SELECT payload FROM automations WHERE enabled=1").fetchall():
            a = json.loads(raw)
            local = now.astimezone(ZoneInfo(a["timezone"]))
            slot = local.date().isoformat() + "/" + a["time"]
            if local.isoweekday() not in a["weekdays"] or local.strftime("%H:%M") != a["time"]:
                continue
            try:
                with self.s.transaction():
                    mid = "scheduled_" + digest(a["id"] + slot)[:32]
                    room = a["roomId"]
                    if not self.s.sql.execute(
                        "INSERT OR IGNORE INTO automation_receipts VALUES(?,?,?)", (a["id"], slot, mid)
                    ).rowcount:
                        continue
                    self.s.save("scheduledRound", room, mid, {"automationId": a["id"], "slot": slot})
                    observe = a["mode"] == "orchestrate_observe"
                    send = self.h.orchestrator.e.send if observe else self.h.q.send
                    send(
                        room,
                        {
                            "clientMessageId": mid,
                            "body": a["prompt"],
                            "mode": "orchestrate" if observe else a["mode"],
                            **({"orchestrate": {"observeOnly": True, "autoStart": True}} if observe else {}),
                            "recipients": a["recipients"],
                        },
                    )
                    self.s.event("automation.fired", room, {"id": a["id"], "messageId": mid, "slot": slot})
            except (ValueError, KeyError) as exc:
                with self.s.transaction():
                    self.s.save(
                        "automationError",
                        a["roomId"],
                        a["id"],
                        {"id": a["id"], "reason": str(exc)[:400], "at": utc_now_iso()},
                        "automation.failed",
                    )

    def settings(self, room):
        return self.s.obj(
            "proactive",
            room,
            "settings",
            {"roomId": room, "mode": "observe", "revision": 0, "etag": '"proactive-0"'},
        )

    def configure(self, room, mode, tag):
        old = self.settings(room)
        self.s.profiles.check_tag(tag, old["etag"])
        if mode not in ("off", "observe", "auto"):
            raise ApiError(400, "invalid_automation", "建议模式无效")
        if mode == "auto" and not any(a.get("reviewed") for a in self.s.objects("suggestion", room)):
            raise ApiError(409, "observe_first", "请先复核一条观察建议")
        rev = old["revision"] + 1
        data = {"roomId": room, "mode": mode, "revision": rev, "etag": f'"proactive-{rev}"'}
        with self.s.transaction():
            self.s.save("proactive", room, "settings", data, "proactive.updated")
        return data

    def suggest(self, room, kind, key, reason, member=None):
        mode = self.settings(room)["mode"]
        sid = "suggest_" + digest(kind + key)[:32]
        if mode == "off" or self.s.obj("suggestion", room, sid):
            return
        now = utc_now_iso()
        data = {
            "id": sid,
            "roomId": room,
            "memberId": member,
            "kind": kind,
            "reason": reason[:500],
            "createdAt": now,
            "state": "observed",
            "reviewed": False,
        }
        self.s.save("suggestion", room, sid, data, "suggestion.updated")
        # Dispatch at most once per room and hour.
        if (
            mode == "auto"
            and member
            and member in self.s.db.get_room(room).member_ids
            and self.s.sql.execute(
                "INSERT OR IGNORE INTO automation_receipts VALUES(?,?,?)",
                ("proactive_" + room, now[:13], sid),
            ).rowcount
        ):
            mid = "auto_" + sid
            self.s.save("scheduledRound", room, mid, {"suggestionId": sid})
            self.h.q.send(
                room,
                {
                    "mode": "direct",
                    "recipients": [member],
                    "clientMessageId": mid,
                    "body": "请检查：" + data["reason"],
                },
            )
            data.update(state="dispatched", messageId=mid)
            self.s.save("suggestion", room, sid, data, "suggestion.updated")

    def reviewed(self, room, sid):
        data = self.s.obj("suggestion", room, sid)
        if not data:
            raise ApiError(404, "suggestion_not_found", "找不到该建议")
        with self.s.transaction():
            data.update(reviewed=True, state="reviewed")
            self.s.save("suggestion", room, sid, data, "suggestion.updated")
        return data
