"""Replay compact journal entries as full snapshots for older WebSocket clients."""

import json
from collections import OrderedDict

from .file_store import ApiError


def event_mode(value):
    if value not in ("patch", "legacy", "live"):
        raise ApiError(400, "invalid_parameter", "messageEvents 应为 patch、live 或 legacy")
    return value


class LegacyMessages:
    def __init__(self, store):
        self.s = store
        self.cache = OrderedDict()

    def remember(self, mid, msg):
        self.cache[mid] = msg
        self.cache.move_to_end(mid)
        if len(self.cache) > 128:
            self.cache.popitem(last=False)

    def previous(self, room, mid, seq):
        original = self.s.sql.execute(
            """SELECT seq,data_json FROM events WHERE room_id=? AND type='message.created'
              AND json_extract(data_json,'$.id')=? AND seq<? ORDER BY seq DESC LIMIT 1""",
            (room, mid, seq),
        ).fetchone()
        if not original:
            return None
        msg = json.loads(original["data_json"])
        for kind, payload in self.s.sql.execute(
            """SELECT type,data_json FROM events WHERE room_id=? AND type IN ('message.delta','message.updated')
            AND seq>? AND seq<? AND json_extract(data_json,'$.messageId')=? ORDER BY seq""",
            (room, original["seq"], seq, mid),
        ):
            self.apply(msg, kind, json.loads(payload))
        return msg

    @staticmethod
    def apply(msg, kind, data):
        if kind == "message.delta":
            offset = data.get("offset", len(msg["body"]))
            if 0 <= offset <= len(msg["body"]):
                msg["body"] += data["text"][len(msg["body"]) - offset :]
        else:
            patch = dict(data["patch"])
            if tool := patch.pop("toolCall", None):
                tools = {v["id"]: v for v in msg.get("toolCalls", [])}
                tools[tool["id"]] = tool
                msg["toolCalls"] = list(tools.values())
            msg.update(patch)
        if "updatedAt" in data:
            msg["updatedAt"] = data["updatedAt"]
        if "revision" in data:
            msg["revision"] = data["revision"]

    def frame(self, event):
        kind = event["type"]
        data = event.get("data", {})
        if kind == "message.created":
            self.remember(data["id"], dict(data))
        elif kind in ("message.updated", "message.delta"):
            mid = data["messageId"]
            msg = self.cache.get(mid)
            if msg is None and kind == "message.updated":
                msg = self.previous(data["roomId"], mid, event["seq"])
                if msg is None:
                    return {"seq": event["seq"], "type": "resync"}
            if msg is not None:
                self.apply(msg, kind, data)
                self.remember(mid, msg)
                if kind == "message.updated":
                    return {**event, "type": "message.created", "data": dict(msg)}
        return event
