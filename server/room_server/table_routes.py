"""Existing board and minutes REST operations, behind device authentication."""

from .errors import NotFound

from typing import Any
from .models import MinuteTrack


class TableRoutes:
    async def table_route(self, method, parts, query, body):
        # /api/v1/rooms/{roomId}/board | /board/items | /minutes | /minutes/export | /hooks/handoff
        if len(parts) >= 5 and parts[:3] == ["api", "v1", "rooms"]:
            rid = parts[3]
            sub = parts[4:]
            if not self.db.get_room(rid):
                raise NotFound("未知圆桌")
            if sub == ["board"] and method == "GET":
                return 200, self.board.get_board(rid).to_json(), "application/json"
            if sub == ["board"] and method == "PATCH":
                kwargs: dict[str, Any] = {
                    "actor_id": str(body.get("actorId", "user")),
                    "expected_version": body.get("expectedVersion"),
                }
                if "goal" in body:
                    kwargs["goal"] = str(body["goal"])
                if "focusItemId" in body:
                    kwargs["focus_item_id"] = body["focusItemId"]
                snap = await self.board.set_focus(rid, **kwargs)
                return 200, snap.to_json(), "application/json"
            if sub == ["board", "items"] and method == "POST":
                item, snap = await self.board.upsert_item(
                    rid,
                    item_id=body.get("id"),
                    title=str(body["title"]),
                    status=str(body.get("status", "todo")),
                    owner_id=body.get("ownerId"),
                    summary=str(body.get("summary", "")),
                    priority=int(body.get("priority", 0)),
                    artifact_ids=body.get("artifactIds"),
                    updated_by=str(body.get("updatedBy", "user")),
                    expected_version=body.get("expectedVersion"),
                )
                return 200, {"item": item.to_json(), "board": snap.to_json()}, "application/json"
            if len(sub) == 3 and sub[:2] == ["board", "items"] and method == "DELETE":
                snap = await self.board.delete_item(rid, sub[2], actor_id="user")
                return 200, snap.to_json(), "application/json"

            if sub == ["minutes"] and method == "GET":
                track_param = (query.get("track") or [None])[0]
                track = MinuteTrack(track_param) if track_param else None
                return (
                    200,
                    {
                        "roomId": rid,
                        "entries": [e.to_json() for e in self.minutes.list_entries(rid, track=track)],
                        "milestones": [m.to_json() for m in self.minutes.list_aligned_milestones(rid)],
                    },
                    "application/json",
                )
            if sub == ["minutes"] and method == "POST":
                track = MinuteTrack(str(body.get("track", "user")))
                bullets = [str(b) for b in body.get("bullets", []) if str(b).strip()]
                if not bullets:
                    raise ValueError("bullets is required")
                if track != MinuteTrack.USER:
                    raise ValueError("设备端仅可发布用户纪要")
                entry = await self.minutes.append_user_note(
                    room_id=rid,
                    title=str(body["title"]),
                    bullets=bullets,
                    kind=str(body.get("kind", "decision")),
                    milestone_id=body.get("milestoneId"),
                    aligned_at=body.get("alignedAt"),
                    ref_message_ids=[str(x) for x in body.get("refMessageIds", [])],
                    board_item_id=body.get("boardItemId"),
                    trigger_scribe=bool(body.get("triggerScribe", False)),
                )
                return 201, {"entry": entry.to_json()}, "application/json"

            if sub == ["minutes", "export"] and method == "GET":
                return 200, self.minutes.export_markdown(rid), "text/markdown; charset=utf-8"

        return 404, {"error": "未知接口"}, "application/json"
