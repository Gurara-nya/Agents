from __future__ import annotations

import asyncio
import json
from pathlib import Path

from .fleet import Conflict
from .ledger import digest
from .models import utc_now_iso
from .process_trace import clean
from .storage import new_id
from .tool_activity import ROUNDTABLE_ACTIONS, input_fields, member_ids, safe_text


class ArtifactActions:
    async def roundtable_call(self, room, member, name, args, invoke):
        if name not in ROUNDTABLE_ACTIONS:
            return await invoke()
        active = self.active.get((room, member))
        run = self.trace._row(room, active["reply"]) if active is not None else None
        if not run or run["ended"]:
            return await invoke()
        turn = run["id"]
        source = new_id("mcp")
        fields = {
            "server": "roundtable",
            "tool": name,
            "toolKind": "mcp",
            "evidence": "hostMcp",
            **input_fields(args),
        }
        if name == "board_upsert_item" and isinstance(args.get("id"), str):
            fields["boardItemId"] = clean(args["id"])[:160]
        if name == "board_set_focus" and isinstance(args.get("focusItemId"), str):
            fields["boardItemId"] = clean(args["focusItemId"])[:160]
        native = self.s.sql.execute(
            """SELECT id,attributes FROM process_steps WHERE room=? AND run=? AND category='tools'
            AND state IN ('pending','running','waiting') AND json_extract(attributes,'$.server')='roundtable'
            AND json_extract(attributes,'$.tool')=?""",
            (room, turn, name),
        ).fetchall()
        parents = [
            r["id"] for r in native if json.loads(r["attributes"]).get("arguments") == fields.get("arguments")
        ]
        parent = parents[0] if len(parents) == 1 else None

        def record(status, extra):
            current = self.trace._row(room, turn)
            if current and current["attempt"] == run["attempt"]:
                with self.s.transaction():
                    self.trace.step(
                        room,
                        turn,
                        "progress",
                        "roundtableAction",
                        source,
                        name,
                        status,
                        parent=parent,
                        attributes={**fields, **extra},
                    )

        record("running", {})
        try:
            result = await invoke()
        except asyncio.CancelledError:
            record("cancelled", {"resultSummary": "操作已取消"})
            raise
        except Exception as exc:
            record("failed", {"resultSummary": safe_text(str(exc), 160)})
            raise
        receipt = {}
        if name == "board_upsert_item":
            receipt = {"boardItemId": result["item"]["id"], "boardVersion": result["boardVersion"]}
        elif name == "board_set_focus":
            receipt = {"boardItemId": result.get("focusItemId"), "boardVersion": result.get("version")}
        elif name == "minutes_append":
            receipt = {"minuteId": result["participantEntry"]["id"], "milestoneId": result["milestoneId"]}
        elif name == "artifact_publish":
            receipt = {"artifactId": result["id"]}
        elif name == "send_message":
            receipt = {"messageId": result["id"], "targetMemberIds": member_ids(result.get("to"))}
            if result.get("intent"):
                receipt.update(callIntent=result["intent"], expectReply=result["expectReply"])
        record("done", {**receipt, "resultSummary": safe_text(receipt, 160)})
        return result

    async def record_worktree_diff(self, row):
        room, key, member = row["room"], row["reply"], row["member"]
        work = self.f.workspace(room, member)
        if work["isolation"] != "worktree" or not self.f.writable(room, member):
            return
        from .worktrees import bounded_diff

        patch, size = await asyncio.to_thread(bounded_diff, work["worktreeRoot"], work["baseCommit"])
        if not patch:
            return
        aid = "worktree_" + key
        with self.s.transaction():
            self.s.save(
                "artifact",
                room,
                aid,
                {
                    "id": aid,
                    "roomId": room,
                    "kind": "patch",
                    "patchScope": "worktreeBaseline",
                    "diff": patch,
                    "diffBytes": size,
                    "truncated": len(patch.encode("utf8")) < size,
                    "title": "隔离工作树相对基线的差异",
                    "baseCommit": work["baseCommit"],
                    "authorId": member,
                    "projectId": work["projectId"],
                    "worktreeRoot": work["worktreeRoot"],
                    "workspaceCwd": work["configuredCwd"],
                    "createdAt": utc_now_iso(),
                },
                "artifact.created",
            )
            ids = self.s.message(room, key).get("artifactIds", [])
            if aid not in ids:
                self.s.change(room, key, artifactIds=[*ids, aid])

    async def publish_artifact(self, room, member, args):
        row = self.active.get((room, member))
        if not row:
            raise Conflict("当前没有可提交产物的回合")
        title = str(args.get("title", "")).strip()
        kind = args.get("kind")
        if not title or kind not in ("file", "tests"):
            raise ValueError("请指定产物名称与类别")
        mid = row["reply"]
        message = self.s.message(room, mid)
        board = self.board.get_board(room)
        card_id = args.get("boardItemId")
        card = next((c for c in board.items if c.id == card_id), None)
        if card_id and not card:
            raise ValueError("关联工作项不属于本桌")
        if card and card.mandate and card.claimed_by != member:
            raise Conflict("只有认领人可为此工作项关联产物")
        data = {
            "roomId": room,
            "kind": kind,
            "title": title,
            "authorId": member,
            "createdAt": utc_now_iso(),
            "projectId": self.f.workspace_project(room, member).id,
            "workspaceCwd": self.f.workspace(room, member)["configuredCwd"],
        }
        if kind == "file":
            from .file_store import UPLOAD_LIMIT, relative

            work = self.f.workspace(room, member)
            project_root = (
                Path(work["worktreeRoot"])
                if work["isolation"] == "worktree"
                else self.files.project(work["projectId"])
            )
            if work["isolation"] == "worktree":
                data.update(worktreeRoot=str(project_root), baseCommit=work["baseCommit"])
            root = Path(work["configuredCwd"])
            data["projectId"] = work["projectId"]
            name = str(args.get("path", ""))
            raw = Path(name)
            if raw.is_absolute():
                try:
                    name = raw.relative_to(root).as_posix()
                except ValueError:
                    raise ValueError("请选择项目内现有文件")
            ref = relative(root, name.replace("\\", "/"))
            if not ref.is_file():
                raise ValueError("请选择项目内现有文件")
            if ref.stat().st_size <= UPLOAD_LIMIT:
                attachment, _ = await self.files.attachments.snapshot(room, ref)
                sha = attachment["sha256"]
                data["attachmentId"] = attachment["id"]
            else:
                sha = (await asyncio.to_thread(self.files.fs.revision, ref))[8:-1]
            data.update(path=ref.relative_to(project_root).as_posix(), summary=f"SHA-256 {sha}", sha256=sha)
        else:
            call = next(
                (
                    t
                    for t in message.get("toolCalls", [])
                    if t["id"] == args.get("toolCallId")
                    and t["kind"] == "execute"
                    and t["status"] in ("done", "failed")
                ),
                None,
            )
            if not call:
                raise ValueError("请引用本回合已结束的终端工具记录")
            data.update(
                status=call["status"], summary=call["title"] + "\n" + str(call.get("detail", ""))[:3000]
            )
        aid = (
            "artifact_"
            + digest(
                json.dumps(
                    [mid, kind, title, data.get("path"), args.get("toolCallId"), data["summary"]],
                    ensure_ascii=False,
                )
            )[:24]
        )
        data["id"] = aid
        with self.s.transaction():
            if not self.s.obj("artifact", room, aid):
                self.s.save("artifact", room, aid, data, "artifact.created")
                ids = self.s.message(room, mid).get("artifactIds", [])
                self.s.change(room, mid, artifactIds=[*ids, aid])
        if card and card.mandate and aid not in card.artifact_ids:
            with self.s.transaction():
                current = self.work_items.get(room, card.id)
                self.s.sql.execute(
                    "UPDATE board_items SET artifact_ids_json=?,version=version+1 WHERE room_id=? AND id=?",
                    (json.dumps(list(dict.fromkeys([*current["artifactIds"], aid]))), room, card.id),
                )
                self.s.sql.execute("UPDATE board_meta SET version=version+1 WHERE room_id=?", (room,))
                self.s.db._commit_board(room)
        elif card and aid not in card.artifact_ids:
            await self.board.upsert_item(
                room,
                item_id=card.id,
                title=card.title,
                status=card.status,
                owner_id=card.owner_id,
                summary=card.summary,
                priority=card.priority,
                artifact_ids=[*card.artifact_ids, aid],
                updated_by=member,
            )
        milestone = "ms_" + aid
        if not self.minutes.get_aligned_milestone(room, milestone):
            await self.minutes.append_participant_brief(
                room_id=room,
                author_id=member,
                title=title,
                bullets=[data["summary"]],
                kind="artifact",
                milestone_id=milestone,
                ref_message_ids=[mid],
                board_item_id=card_id,
            )
        return data
