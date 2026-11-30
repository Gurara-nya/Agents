"""Paired-device routes for collaborative work and host-managed platform services."""

import json

from aiohttp import web

from .automations import Automations
from .file_store import ApiError
from .host_insights import Insights
from .models import utc_now_iso
from .room_history import RoomHistory


def response(value):
    return web.json_response(
        value, headers={"ETag": value["etag"]} if isinstance(value, dict) and value.get("etag") else None
    )


class CollaborationAPI:
    def __init__(self, h):
        self.h = h
        self.s = h.s
        self.collab = h.collab
        self.insights = Insights(h)
        self.history = RoomHistory(h)
        self.automations = Automations(h)

    async def dispatch(self, req, p, body):
        verb = req.method
        tag = req.headers.get("If-Match")
        room = p[1] if len(p) > 1 and p[0] == "rooms" else None
        sub = p[2:] if room else []
        if p == ["attention"] and verb == "GET":
            return response(self.insights.attention(req.query.get("roomId")))
        if p == ["usage"] and verb == "GET":
            return response(await self.insights.usage(req.query))
        if p[:1] == ["automations"]:
            if len(p) == 1:
                if verb == "GET":
                    return response(
                        {
                            "items": [
                                json.loads(r[0])
                                for r in self.s.sql.execute("SELECT payload FROM automations ORDER BY id")
                            ]
                        }
                    )
                if verb == "POST":
                    return response(self.automations.save(body))
            elif len(p) == 2:
                if verb == "GET":
                    return response(self.automations.get(p[1]))
                if verb == "PATCH":
                    return response(self.automations.save(body, p[1], tag))
                if verb == "DELETE":
                    return response(self.automations.remove(p[1], tag))
        if p[:2] == ["host", "acp-profiles"]:
            profiles = self.h.f.profiles
            if len(p) == 2:
                if verb == "GET":
                    return response({"items": self.s.objects("acpProfile", "")})
                if verb == "POST":
                    return response(profiles.put(body.get("id"), body, None, True))
            if len(p) == 3:
                if verb == "GET":
                    return response(profiles.get(p[2]))
                if verb in ("PATCH", "PUT"):
                    return response(profiles.put(p[2], body, tag))
                if verb == "DELETE":
                    return response(profiles.remove(p[2], tag))
        if len(p) == 3 and p[0] == "plans" and p[2] == "resolve" and verb == "POST":
            return response(self.collab.resolve_plan(p[1], body))
        if not room or not sub:
            return None
        if not self.h.db.get_room(room):
            raise ApiError(404, "room_not_found", "圆桌不存在")
        if sub[0] == "members" and len(sub) == 3:
            member = sub[1]
            if sub[2] == "manual-reply" and verb == "POST":
                self.h.q.participant(room, member)
                return response(await self.collab.manual_reply(room, member, body))
            if sub[2] in ("steer", "merge"):
                self.h.q.participant(room, member)
                if sub[2] == "steer" and verb == "POST":
                    return response(await self.collab.steer(room, member, body))
                if sub[2] == "merge" and verb in ("POST", "GET"):
                    if self.h.f.locks[room, member].locked():
                        raise ApiError(409, "member_busy", "席位仍在执行回合")
                    action = body.get("action", "merge") if verb == "POST" else "preview"
                    if (
                        action in ("abandon", "remove")
                        and self.h.f.settings.view(room, member)["requested"]["isolation"] == "worktree"
                    ):
                        raise ApiError(409, "worktree_in_use", "请先将席位切换为共享目录")
                    async with (
                        self.h.git_lock[self.h.f.workspace_project(room, member).id],
                        self.h.f.locks[room, member],
                    ):
                        return response(self.h.f.worktrees.merge(room, member, action))
        if sub == ["fork"] and verb == "POST":
            return response(self.history.fork(room, body))
        if sub == ["memory"]:
            if verb == "GET":
                return response(self.history.memory(room))
            if verb == "PUT":
                return response(self.history.save_memory(room, body, tag))
        if sub == ["memory", "proposals"] and verb == "GET":
            return response({"items": self.s.objects("memoryProposal", room)})
        if len(sub) == 4 and sub[:2] == ["memory", "proposals"] and sub[3] == "resolve" and verb == "POST":
            return response(self.history.resolve(room, sub[2], body.get("decision")))
        if sub == ["proactive"]:
            if verb == "GET":
                return response(self.automations.settings(room))
            if verb == "PUT":
                return response(self.automations.configure(room, body.get("mode"), tag))
        if sub == ["suggestions"] and verb == "GET":
            return response({"items": self.s.objects("suggestion", room)})
        if len(sub) == 3 and sub[0] == "suggestions" and sub[2] == "review" and verb == "POST":
            return response(self.automations.reviewed(room, sub[1]))
        if len(sub) == 3 and sub[0] == "attention" and sub[2] == "ack" and verb == "POST":
            if any(i["id"] == sub[1] and i.get("blocking") for i in self.insights.attention(room)["items"]):
                raise ApiError(409, "blocking_attention_item", "请先裁决此运行待办")
            if any(
                i["id"] == sub[1]
                and (i["kind"] in ("approval", "question") or i.get("source") in ("plan", "memoryProposal"))
                for i in self.insights.attention(room)["items"]
            ):
                raise ApiError(409, "decision_required", "请先处理该事项")
            with self.s.transaction():
                self.s.save("attentionSeen", room, sub[1], {"at": utc_now_iso()}, "attention.resolved")
            return response({"acknowledged": True})
        if sub == ["plans"] and verb == "GET":
            return response({"items": self.s.objects("plan", room)})
        if len(sub) == 3 and sub[0] == "plans" and sub[2] == "resolve" and verb == "POST":
            return response(self.collab.resolve_plan(sub[1], body, room))
        if sub == ["reviews"]:
            if verb == "GET":
                return response(
                    {
                        "items": [
                            json.loads(r[0])
                            for r in self.s.sql.execute(
                                "SELECT payload FROM reviews WHERE room=? ORDER BY rowid DESC", (room,)
                            )
                        ]
                    }
                )
            if verb == "POST":
                return response(self.collab.start_review(room, body))
        if len(sub) == 2 and sub[0] == "reviews" and verb == "GET":
            return response(self.collab.review(room, sub[1]))
        if len(sub) == 3 and sub[0] == "reviews" and sub[2] == "forward" and verb == "POST":
            return response(self.collab.forward(room, sub[1], body))
        if len(sub) == 3 and sub[0] == "artifacts" and sub[2] == "comments":
            if verb == "POST":
                return response(self.collab.comment(room, body.get("reviewId"), sub[1], "user", body))
            if verb == "GET":
                return response(
                    {
                        "items": [
                            json.loads(r[0])
                            for r in self.s.sql.execute(
                                "SELECT payload FROM review_comments WHERE room=? AND artifact=? ORDER BY rowid",
                                (room, sub[1]),
                            )
                        ]
                    }
                )
        if sub == ["tasks"] and verb == "GET":
            return response({"items": self.s.objects("discussionTask", room)})
        if sub == ["board", "focus"] and verb == "PATCH":
            args = {"actor_id": "user", "expected_version": body.get("expectedVersion")}
            if "focusItemId" in body:
                args["focus_item_id"] = body["focusItemId"]
            if "goal" in body:
                args["goal"] = body["goal"]
            return response((await self.h.board.set_focus(room, **args)).to_json())
        if sub == ["board", "items"] and verb in ("POST", "PUT"):
            iid = body.get("id")
            existing = self.s.sql.execute(
                "SELECT mandate FROM board_items WHERE room_id=? AND id=?", (room, iid)
            ).fetchone()
            if existing and existing[0]:
                item = self.h.work_items.update(
                    room, iid, "user", body["status"], body.get("summary", ""), body.get("expectedVersion")
                )
            elif set(body) & {"dependsOn", "acceptance", "paths"}:
                roster = self.h.db.get_room(room).member_ids
                mandate = {
                    "initiator": "user",
                    "mode": "manual",
                    "participantIds": roster,
                    "taskId": None,
                    "handoffLimit": 0,
                    "permissions": {m: self.h.f.settings.view(room, m)["effective"] for m in roster},
                    "policyVersions": {m: self.h.q.rules.get(room, m)["revision"] for m in roster},
                    "createdAt": utc_now_iso(),
                }
                item = self.h.work_items.create(room, body, mandate, True)
            elif verb == "PUT":
                _, snap = await self.h.board.upsert_item(
                    room,
                    item_id=iid,
                    title=body["title"],
                    status=body.get("status", "todo"),
                    owner_id=body.get("ownerId"),
                    summary=body.get("summary", ""),
                    priority=body.get("priority", 0),
                    artifact_ids=body.get("artifactIds"),
                    updated_by="user",
                    expected_version=body.get("expectedVersion"),
                )
                return response({"item": _.to_json(), "board": snap.to_json()})
            else:
                return None
            return response({"item": item, "board": self.h.board.get_board(room).to_json()})
        return None
