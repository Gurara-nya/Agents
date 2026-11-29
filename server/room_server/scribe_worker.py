"""Batch independent, time-aligned scribe milestones, checkpointing answers before publication."""

import json

from .ledger import digest


class ScribeWorker:
    def wake_scribe(self, room):
        if getattr(self, "effects", None):
            self.effects.wake.set()

    async def run_scribe_batch(self, room, rows):
        jobs = [json.loads(r["payload"]) for r in rows]
        async with self.f.locks[room, "scribe"]:
            outstanding = [
                j
                for j in jobs
                if not self.s.sql.execute(
                    "SELECT 1 FROM minutes_entries WHERE room_id=? AND milestone_id=? AND track='scribe'",
                    (room, j["mid"]),
                ).fetchone()
            ]
            need = [j for j in outstanding if not j.get("draft")]

            def key(j):
                return "scribe_" + digest(room + "\0" + j["mid"])[:24]

            try:
                if need:
                    for j in need:
                        with self.s.transaction():
                            prof = self.member(room, "scribe")
                            self.trace.begin(
                                room, key(j), "scribe", "milestone", j["mid"], prof, prof["workspace"]
                            )
                    peer = await self.f.ensure(room, "scribe")
                    contexts = []
                    for j in need:
                        with self.s.transaction():
                            self.trace.ready(
                                room,
                                key(j),
                                self.f.workspace(room, "scribe"),
                                peer.model,
                                getattr(peer, "applied", None),
                            )
                        sources = []
                        for mid in j.get("refs", [])[:12]:
                            try:
                                m = self.s.message(room, mid)
                            except KeyError:
                                continue
                            sources.append(
                                {
                                    "id": mid,
                                    "author": m["authorId"],
                                    "body": m["body"][:1800],
                                    "artifacts": m.get("artifactIds", [])[:8],
                                }
                            )
                        contexts.append(
                            {"id": j["mid"], "title": j["title"], "bullets": j["bullets"], "sources": sources}
                        )

                    async def observe(kind, data):
                        with self.s.transaction():
                            self.trace_update(room, key(need[0]), kind, data)

                    async def deny(*_):
                        return None

                    reply = await peer.run(
                        "你是只读的独立书记员。分别总结每个公开节点，返回 JSON 数组，每项含 id 和一至三条 bullets。可返回对象 {summaries: 数组, memoryProposal:{markdown,reason}} 提议长期记忆。仅归纳公开信息。\n"
                        + json.dumps(contexts, ensure_ascii=False),
                        observe,
                        deny,
                    )
                    try:
                        parsed = json.loads(reply.strip().strip(chr(96)).removeprefix("json").strip())
                    except (ValueError, TypeError):
                        parsed = None
                    if isinstance(parsed, dict):
                        proposal = parsed.get("memoryProposal")
                        if isinstance(proposal, dict):
                            with self.s.transaction():
                                self.collab.h.collaboration_api.history.propose(
                                    room, need[0]["mid"], proposal
                                )
                        parsed = parsed.get("summaries")
                    drafts = (
                        {
                            x.get("id"): x["bullets"]
                            for x in parsed
                            if isinstance(x, dict) and isinstance(x.get("bullets"), list)
                        }
                        if isinstance(parsed, list)
                        else {}
                    )
                    if (
                        len(need) == 1
                        and need[0]["mid"] not in drafts
                        and isinstance(reply, str)
                        and reply.strip()
                    ):
                        drafts[need[0]["mid"]] = [l.strip() for l in reply.splitlines() if l.strip()][:5]
                    if any(
                        not drafts.get(j["mid"])
                        or any(not isinstance(v, str) or not v.strip() for v in drafts[j["mid"]])
                        for j in need
                    ):
                        raise ValueError("书记员未逐节点返回有效摘要")
                    with self.s.transaction():
                        for j in need:
                            j["draft"] = [v[:3000] for v in drafts[j["mid"]][:5]]
                            self.s.sql.execute(
                                "UPDATE effects SET payload=? WHERE kind='scribe' AND room=? AND key=?",
                                (json.dumps(j, ensure_ascii=False), room, j["mid"]),
                            )
                for j in outstanding:
                    await self.minutes.append_scribe_brief(
                        room_id=room,
                        milestone_id=j["mid"],
                        aligned_at=j["at"],
                        title=j["title"],
                        bullets=j["draft"],
                        kind=j["kind"],
                        ref_message_ids=j["refs"],
                        board_item_id=j["item"],
                        git_ref=j["git"],
                    )
                    with self.s.transaction():
                        self.trace.step(
                            room,
                            key(j),
                            "usage",
                            "response",
                            "minute",
                            "书记员简报",
                            "done",
                            attributes={"milestoneId": j["mid"], "batchSize": len(need)},
                        )
                        if not (self.trace._row(room, key(j)) or {"ended": None})["ended"]:
                            self.trace.finish(room, key(j), "done")
            except Exception as exc:
                for j in need:
                    with self.s.transaction():
                        self.trace.finish(room, key(j), "failed", error=str(exc))
                await self.f.retire(room, "scribe")
                raise

    def queue_scribe(self, ctx):
        key = ctx.milestone_id
        record = {
            "room": ctx.room_id,
            "mid": key,
            "at": ctx.aligned_at,
            "kind": ctx.kind.value,
            "title": ctx.title,
            "bullets": ctx.bullets,
            "refs": ctx.ref_message_ids,
            "item": ctx.board_item_id,
            "git": ctx.git_ref,
            "state": "queued",
        }
        with self.s.transaction():
            if not self.s.obj("scribeJob", ctx.room_id, key):
                self.effects.enqueue(
                    "scribe", ctx.room_id, key, record, self.settings.get()["scribeBatchSeconds"]
                )
        self.wake_scribe(ctx.room_id)

    def scribe_info(self, room):
        jobs = self.s.objects("scribeJob", room)
        pending = [j for j in jobs if j["state"] != "done"]
        failed = [j for j in pending if j["state"] == "failed"]
        binding = self.s.binding(room, "scribe")
        last = self.s.sql.execute(
            "SELECT id FROM process_runs WHERE room=? AND origin='milestone' ORDER BY started DESC,rowid DESC LIMIT 1",
            (room,),
        ).fetchone()
        return {
            "latestTurnKey": last[0] if last else None,
            "workspace": self.f.workspace(room, "scribe"),
            "id": "scribe",
            "roomId": room,
            "model": binding["model"] if binding else self.s.profiles.profile("scribe")["model"],
            "status": "summarizing" if any(j["state"] in ("queued", "running") for j in pending) else "idle",
            "pending": len(pending),
            "error": failed[-1].get("error") if failed else None,
            "lastAlignedAt": next((j["at"] for j in reversed(jobs) if j["state"] == "done"), None),
        }

    async def flush_brief(self, room, mid):
        job = self.s.obj("briefJob", room, mid)
        if not job:
            return
        aligned = self.minutes.get_aligned_milestone(room, job["milestone_id"])
        if not aligned or not aligned.participant_entries:
            await self.minutes.append_participant_brief(
                **{k: v for k, v in job.items() if k not in ("state", "error")}
            )
        with self.s.transaction():
            self.s.sql.execute(
                "UPDATE effects SET state='done' WHERE kind='brief' AND room=? AND key=?", (room, mid)
            )
