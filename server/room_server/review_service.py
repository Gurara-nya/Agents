"""Read-only scoped reviews and publishable inline comments."""

import json
import re

from .collaboration_fields import relative, strings, words
from .file_store import ApiError
from .ledger import digest
from .models import utc_now_iso
from .storage import new_id


class ReviewService:
    def review(self, room, rid):
        row = self.s.sql.execute("SELECT payload FROM reviews WHERE room=? AND id=?", (room, rid)).fetchone()
        if not row:
            raise ApiError(404, "review_not_found", "本桌无此审阅")
        data = json.loads(row[0])
        data["comments"] = [
            json.loads(r[0])
            for r in self.s.sql.execute(
                "SELECT payload FROM review_comments WHERE room=? AND review=? ORDER BY rowid", (room, rid)
            )
        ]
        return data

    def start_review(self, room, body):
        reviewer = body.get("reviewerId")
        self.q.participant(room, reviewer)
        target = body.get("target")
        target = (
            next((target[k] for k in ("artifactId", "turnKey", "range") if k in target), "")
            if isinstance(target, dict)
            else target
        )
        target = words(target, "target", 300)
        artifact = self.s.obj("artifact", room, target)
        turn = self.q.trace._row(room, target)
        focus = strings(body.get("focus", []), "focus")
        aid = None
        if artifact:
            aid = target
            author = artifact.get("authorId")
            ref = {k: artifact.get(k) for k in ("title", "diff", "path", "projectId", "workspaceCwd")}
            if ref.get("projectId") and ref["projectId"] != self.h.f.workspace_project(room, reviewer).id:
                raise ApiError(409, "workspace_project_mismatch", "审阅人与产物不在同一项目")
        elif turn:
            author = turn["member"]
            ref = {"turnKey": target, "excerpt": self.s.message(room, target)["excerpt"]}
        elif re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_/-]{0,90}\.\.[A-Za-z0-9][A-Za-z0-9_/-]{0,90}", target):
            from .worktrees import revision_diff

            author = body.get("authorId")
            ref = {
                "range": target,
                "diff": revision_diff(self.h.f.workspace(room, reviewer)["configuredCwd"], target),
            }
        else:
            raise ApiError(404, "review_target_not_found", "审阅目标不在本桌")
        if author and author != "user":
            self.q.participant(room, author)
        with self.s.transaction():
            rid = new_id("review")
            msg = self.s.post(
                room,
                "user",
                "审阅 " + target + " " + " ".join(focus),
                [reviewer],
                mode="direct",
                meta={"reviewId": rid},
            )
            key = self.s.enqueue(room, msg["id"], reviewer)
            data = {
                "id": rid,
                "roomId": room,
                "reviewerId": reviewer,
                "authorId": author,
                "target": target,
                "artifactId": aid,
                "focus": focus,
                "turnKey": key,
                "state": "queued",
                "createdAt": utc_now_iso(),
            }
            self.s.sql.execute(
                "INSERT INTO reviews VALUES(?,?,?,?,?,?,?)",
                (room, rid, reviewer, author, target, "queued", json.dumps(data, ensure_ascii=False)),
            )
            self.s.save("reviewContext", room, key, {**data, "evidence": ref})
            self.s.event("review.updated", room, data)
        self.q.kick()
        return data

    def comment(self, room, rid, aid, actor, body):
        if aid and not self.s.obj("artifact", room, aid):
            raise ApiError(404, "artifact_not_found", "本桌无此产物")
        if rid and self.review(room, rid)["artifactId"] != aid:
            raise ApiError(409, "review_target_mismatch", "批注与审阅目标不符")
        path = relative(body.get("path"))
        line = body.get("line")
        side = body.get("side", "right")
        sev = body.get("severity", "comment")
        if (
            type(line) != int
            or line < 1
            or side not in ("left", "right")
            or sev not in ("comment", "info", "warning", "error", "blocker", "suggestion")
        ):
            raise ApiError(400, "invalid_comment", "行号、对比侧或级别无效")
        data = {
            "id": new_id("comment"),
            "roomId": room,
            "artifactId": aid,
            "reviewId": rid,
            "authorId": actor,
            "path": path,
            "line": line,
            "side": side,
            "severity": sev,
            "body": words(body.get("body"), "body"),
            "suggestion": words(body["suggestion"], "suggestion") if body.get("suggestion") else None,
            "createdAt": utc_now_iso(),
        }
        with self.s.transaction():
            self.s.sql.execute(
                "INSERT INTO review_comments VALUES(?,?,?,?,?,?,?,?,?)",
                (room, data["id"], rid, aid, path, line, side, sev, json.dumps(data, ensure_ascii=False)),
            )
            self.s.event("review.updated", room, {"id": rid, "artifactId": aid, "comment": data})
        return data

    def forward(self, room, rid, body):
        review = self.review(room, rid)
        author = review["authorId"]
        self.q.participant(room, author)
        ids = strings(body.get("commentIds"), "commentIds", required=True)
        comments = [
            json.loads(r[0])
            for r in self.s.sql.execute(
                "SELECT payload FROM review_comments WHERE room=? AND (review=? OR artifact=?)",
                (room, rid, review["artifactId"]),
            )
            if json.loads(r[0])["id"] in ids
        ]
        if len(comments) != len(set(ids)):
            raise ApiError(400, "invalid_comment", "有批注不属于此目标")
        mid = "feedback_" + digest(json.dumps([rid, sorted(set(ids))]))[:32]
        self.q.send(
            room,
            {
                "clientMessageId": mid,
                "mode": "direct",
                "recipients": [author],
                "body": "请按所选审阅意见修改。\n"
                + "\n".join(f"{c['path']}:{c['line']} {c['body']} {c['suggestion'] or ''}" for c in comments),
            },
        )
        return {"messageId": mid, "authorId": author}
