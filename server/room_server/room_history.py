"""Versioned room memory and point-in-time public forks."""

import difflib
import json

from .collaboration_fields import words
from .file_store import ApiError
from .ledger import digest
from .message_events import LegacyMessages
from .models import utc_now_iso
from .storage import new_id, write_mirror


class RoomHistory:
    def __init__(self, h):
        self.h = h
        self.s = h.s

    def memory(self, room):
        return self.s.obj(
            "memory", room, "current", {"roomId": room, "markdown": "", "revision": 0, "etag": '"memory-0"'}
        )

    def save_memory(self, room, body, tag):
        value = body.get("markdown")
        if not isinstance(value, str) or len(value) > 65536:
            raise ApiError(400, "invalid_memory", "记忆最多 65536 个字符")
        with self.s.transaction():
            old = self.memory(room)
            self.s.profiles.check_tag(tag, old["etag"])
            rev = old["revision"] + 1
            data = {
                "roomId": room,
                "markdown": value,
                "revision": rev,
                "etag": f'"memory-{rev}"',
                "updatedAt": utc_now_iso(),
            }
            self.s.save("memory", room, "current", data, "memory.updated")
            self.h.effects.enqueue("mirror", room, "memory", {"revision": rev})
        return data

    def mirror_memory(self, room):
        write_mirror(
            self.h.f.root / "exports" / room / "MEMORY.md", self.memory(room)["markdown"], strict=True
        )

    def propose(self, room, mid, value):
        current = self.memory(room)
        text = value.get("markdown")
        reason = words(value.get("reason"), "reason")
        if not isinstance(text, str) or len(text) > 65536:
            raise ApiError(400, "invalid_memory", "记忆提案无效")
        pid = "memory_" + digest(mid + text)[:24]
        if old := self.s.obj("memoryProposal", room, pid):
            return old
        p = {
            "id": pid,
            "roomId": room,
            "markdown": text,
            "reason": reason,
            "baseEtag": current["etag"],
            "state": "pending",
            "createdAt": utc_now_iso(),
            "diff": "\n".join(
                difflib.unified_diff(
                    current["markdown"].splitlines(),
                    text.splitlines(),
                    fromfile="current",
                    tofile="proposed",
                    lineterm="",
                )
            ),
        }
        self.s.save("memoryProposal", room, pid, p, "memory.proposed")
        return p

    def resolve(self, room, pid, decision):
        with self.s.transaction():
            p = self.s.obj("memoryProposal", room, pid)
            if not p:
                raise ApiError(404, "proposal_not_found", "记忆提案不存在")
            if decision not in ("approve", "reject"):
                raise ApiError(400, "invalid_decision", "提案处理方式无效")
            if p["state"] == decision:
                return p
            if p["state"] != "pending":
                raise ApiError(409, "proposal_closed", "提案已处理")
            if decision == "approve":
                self.save_memory(room, p, p["baseEtag"])
            p.update(state=decision, resolvedAt=utc_now_iso())
            self.s.save("memoryProposal", room, pid, p, "memory.resolved")
            if link := self.s.obj("orchestratorMemory", room, pid):
                run = self.h.orchestrator.e.get(room, link["runId"])
                run["memorySyncState"] = "synced" if decision == "approve" else "none"
                self.h.orchestrator.e.save(run)
        return p

    def at_cut(self, room, key, moment):
        msg = self.s.message(room, key)
        if msg["updatedAt"] <= moment:
            return msg
        original = self.s.sql.execute(
            "SELECT data_json FROM events WHERE room_id=? AND type='message.created' AND json_extract(data_json,'$.id')=? ORDER BY seq LIMIT 1",
            (room, key),
        ).fetchone()
        if not original:
            if msg.get("authorId") in ("user", "system") or not msg.get("processRef"):
                return msg
            run = self.h.q.trace._row(room, key)
            retired = (
                self.s.sql.execute(
                    "SELECT json_extract(summary,'$.finishedAt') FROM retired_runs WHERE room=? AND id=?",
                    (room, key),
                ).fetchone()
                if not run
                else None
            )
            end = run["ended"] if run else retired[0] if retired else None
            if end and end <= moment:
                return msg
            return {**msg, "body": "", "attachmentIds": [], "forkIncomplete": True}
        old = json.loads(original[0])
        for kind, payload in self.s.sql.execute(
            "SELECT type,data_json FROM events WHERE type IN ('message.updated','message.delta') AND room_id=? AND json_extract(data_json,'$.messageId')=? AND created_at<=? ORDER BY seq",
            (room, key, moment),
        ):
            LegacyMessages.apply(old, kind, json.loads(payload))
        return old

    def fork(self, room, body):
        cut = words(body.get("fromMessageId"), "fromMessageId", 180)
        name = words(body.get("name"), "name", 160)
        source = self.s.db.get_room(room)
        signature = digest(json.dumps([room, name, cut]))
        key = body.get("clientRequestId", signature)
        if not isinstance(key, str) or not 1 <= len(key) <= 180:
            raise ApiError(400, "invalid_request", "分叉请求标识无效")
        with self.s.transaction():
            if old := self.s.obj("forkReceipt", room, key):
                if old["signature"] != signature:
                    raise ApiError(409, "fork_conflict", "请求编号已用于其他分叉")
                return old
            cutoff = self.s.sql.execute(
                "SELECT seq,payload FROM host_messages WHERE room=? AND removed=0 AND id=?", (room, cut)
            ).fetchone()
            if not cutoff:
                raise ApiError(404, "message_not_found", "分叉位置不在本桌")
            anchor = json.loads(cutoff[1])
            moment = anchor["createdAt"] if anchor["authorId"] in ("user", "system") else anchor["updatedAt"]
            mapping = {}
            partial = []
            attachments = {}
            brief = []
            target = self.s.db.create_room(
                room_id=None, project_id=source.project_id, name=name, member_ids=source.member_ids
            ).id
            native = {}
            for row in self.s.sql.execute(
                "SELECT id,payload FROM host_messages WHERE room=? AND removed=0 AND seq<=? ORDER BY seq", (room, cutoff[0])
            ):
                old = self.at_cut(room, row[0], moment)
                if old.get("forkIncomplete"):
                    partial.append(old["id"])
                aid_list = []
                for a in old.get("attachmentIds", []):
                    if a not in attachments:
                        self.h.files.attachments.get(room, a)
                        nid = new_id("att")
                        self.s.sql.execute(
                            "INSERT INTO file_attachments SELECT ?,?,name,sha,size,created FROM file_attachments WHERE id=? AND room=?",
                            (nid, target, a, room),
                        )
                        attachments[a] = nid
                    aid_list.append(attachments[a])
                mid = new_id("msg")
                mapping[old["id"]] = mid
                self.s.post(
                    target,
                    old["authorId"],
                    old["body"],
                    old["to"],
                    mid=mid,
                    reply_to=mapping.get(old.get("replyToId")),
                    round_source=mapping.get(old.get("roundId")) if old.get("roundId") != old["id"] else None,
                    kind=old.get("kind", "chat"),
                    mode=old.get("mode"),
                    attachment_ids=aid_list,
                    meta={"sourceRoomId": room, "sourceMessageId": old["id"]},
                )
                brief.append({"id": mid, "text": old["body"][:300]})
                if len(brief) > 10:
                    brief.pop(0)
                r = self.h.q.trace._row(room, old["id"])
                if (
                    r
                    and r["state"] == "done"
                    and r["ended"]
                    and (old["id"] == cut or r["ended"] <= moment)
                    and r["native_turn"]
                    and r["vendor"] == "openai"
                ):
                    sid = json.loads(r["workspace"]).get("nativeSessionId")
                    if sid:
                        native[r["member"]] = {
                            "threadId": sid,
                            "lastTurnId": r["native_turn"],
                            "model": r["model"],
                        }
            milestones = {}
            for row in self.s.sql.execute(
                "SELECT * FROM minutes_entries WHERE room_id=? AND created_at<=? ORDER BY seq", (room, moment)
            ):
                m = self.s.db._row_to_minute(row)
                if any(k not in mapping for k in m.ref_message_ids):
                    continue
                self.s.db.append_minute_entry(
                    room_id=target,
                    milestone_id=milestones.setdefault(m.milestone_id, new_id("milestone")),
                    aligned_at=m.aligned_at,
                    title=m.title,
                    bullets=m.bullets,
                    kind=m.kind,
                    track=m.track,
                    author_id=m.author_id,
                    ref_message_ids=[mapping[i] for i in m.ref_message_ids],
                    git_ref=m.git_ref,
                )
            for member in source.member_ids:
                st = self.s.profiles.workspace_row(room, member)
                if st and st["project"]:
                    self.s.profiles.set_location(target, member, st["project"], st["subdir"])
                bind = self.s.binding(room, member)
                self.s.bind(target, member, None, bind["model"] if bind else None, source=bind["model_source"] if bind else "profile")
                self.s.save(
                    "forkSummary",
                    target,
                    member,
                    {"text": "\n".join(v["text"] for v in brief), "messageIds": [v["id"] for v in brief]},
                )
                if member in native:
                    self.s.save("forkNative", target, member, native[member])
            result = {
                "roomId": target,
                "sourceRoomId": room,
                "fromMessageId": cut,
                "messageId": mapping[cut],
                "copiedMessages": len(mapping),
                "partialMessageIds": partial,
                "signature": signature,
            }
            self.s.save("forkReceipt", room, key, result)
            self.s.event("room.updated", target, self.s.room(target))
            return result
