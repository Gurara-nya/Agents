"""Authenticated Windows-host contracts with private SQLite, Git and native protocol fixtures."""

import asyncio
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

from aiohttp import ClientSession
from room_server.file_store import ApiError
from room_server.http_api import create_default_server
from room_server.work_state import native_started, transition
from room_server.worktrees import git


class Platform(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        d = Path(self.tmp.name)
        self.repo = d / "project"
        self.repo.mkdir()
        self.host = create_default_server(d / "state" / "db.sqlite3", port=0, native_projects=False)

        def unexpected_provider(*args):
            raise AssertionError("This isolated fixture must not start a production model provider")

        self.host.f.factory = unexpected_provider
        self.s = self.host.s
        self.q = self.host.q
        self.addCleanup(self.host.db.close)
        self.host.db.upsert_project(project_id="p", name="fixture", path=str(self.repo))
        self.host.db.create_room(
            room_id="r", project_id="p", name="room", member_ids=["sol", "astra", "carbon"]
        )
        self.client = ClientSession()
        self.addAsyncCleanup(self.client.close)
        self.base = f"http://127.0.0.1:{await self.host.start()}/api/v1/"
        self.addAsyncCleanup(self.host.stop)
        await self.q.recovery
        self.q.recovering = True
        async with self.client.post(self.base + "pair", json={"code": self.host.pair_code}) as r:
            self.client.headers["Authorization"] = "Bearer " + (await r.json())["deviceToken"]
        self.api = self.host.collaboration_api

    async def call(self, verb, path, body=None, tag=None, code=200):
        async with self.client.request(
            verb, self.base + path, json=body, headers={"If-Match": tag} if tag else {}
        ) as r:
            data = await r.json() if r.status != 204 else None
            self.assertEqual(r.status, code, (path, data))
            return data

    def turn(self, member="sol", mid="root", task=None):
        with self.s.transaction():
            self.s.post("r", "user", "fixture", mid=mid, mode="direct")
            key = self.s.enqueue("r", mid, member, task)
            r = self.s.sql.execute("SELECT * FROM host_work WHERE reply=?", (key,)).fetchone()
            self.s.post("r", member, "", mid=key, reply_to=mid, state="streaming")
            transition(self.s, r["id"], "preparing")
            transition(self.s, r["id"], "working")
            native_started(self.s, r["id"], "native-" + mid)
            self.q.trace.begin(
                "r",
                key,
                member,
                "message",
                mid,
                self.q.member("r", member),
                self.host.f.workspace("r", member),
            )
        self.q.active["r", member] = r
        return r

    async def test_gap_contract_and_single_tool_live_reconnect(self):
        caps = await self.call("GET", "capabilities")
        expected = ["snapshot.v2", "approvals.rules", "questions", "messagePatch.toolCall", "messageEvents.live", "host.diagnostics", "host.health", "discussion.signal", "discussion.debate", "board.expectedVersion", "turn.context", "turns.steer", "attention", "board.collaboration", "plans.gate", "reviews", "rooms.fork", "workspaces.worktree", "board.acceptanceGate", "rooms.memory", "host.usage", "runtimes.acpProfiles", "host.automations"]
        self.assertTrue(set(expected) <= set(caps["features"]))
        self.assertEqual(caps["features"], sorted(set(caps["features"])))
        row = self.turn()
        mid = row["reply"]
        start = self.s.cursor()
        async with self.client.ws_connect(
            self.base + "stream", params={"cursor": start, "messageEvents": "live"}
        ) as ws:
            self.s.append_text("r", mid, "本地🟢")
            e = await asyncio.wait_for(ws.receive_json(), 2)
            self.assertEqual(e["type"], "message.delta")
            self.assertEqual(e["data"]["offset"], 0)
            self.assertEqual(
                self.s.sql.execute("SELECT count(*) FROM events WHERE type='message.delta'").fetchone()[0], 0
            )
        async with self.client.ws_connect(
            self.base + "stream", params={"cursor": e["seq"], "messageEvents": "live"}
        ) as ws:
            e = await asyncio.wait_for(ws.receive_json(), 2)
            self.assertEqual(e["data"]["patch"]["body"], "本地🟢")
            await self.q.update(
                row,
                "tool",
                {"id": "t", "title": "fixture", "kind": "read", "status": "done", "detail": "z" * 900},
            )
            while (e := await asyncio.wait_for(ws.receive_json(), 2)).get("data", {}).get("patch", {}).get(
                "toolCall"
            ) is None:
                pass
            self.assertEqual(len(e["data"]["patch"]["toolCall"]["detail"]), 400)
            self.assertNotIn("toolCalls", e["data"]["patch"])
        spec = await self.call("GET", "openapi.json")
        self.assertIn("indexing", spec["components"]["schemas"]["SearchResult"]["properties"])
        self.assertIn("updatedAt", spec["x-websocket-events"]["message.delta"]["properties"])
        for url, body, code, key in (
            ("approvals/missing/resolve", {"optionId": "accept"}, 404, "approval_not_found"),
            ("questions/missing/answer", {"cancel": True}, 404, "question_not_found"),
        ):
            self.assertEqual((await self.call("POST", url, body, code=code))["code"], key)
        diag = await self.call("GET", "host/diagnostics")
        self.assertIn("dbBytes", diag["storage"])
        self.assertIn("degraded", await self.call("GET", "host/health"))

    async def test_board_dependencies_and_cas(self):
        tickets = [
            {"id": f"i{i}", "title": str(i), "dependsOn": [] if i < 3 else [f"i{i - 3}"]} for i in range(6)
        ]
        tickets[0]["ownerId"] = "carbon"
        await self.call(
            "POST",
            "rooms/r/messages",
            {
                "clientMessageId": "board",
                "body": "complete",
                "mode": "board",
                "recipients": ["sol", "astra", "carbon"],
                "board": {"items": tickets, "budget": 6},
            },
            code=202,
        )
        w = self.host.work_items
        self.assertEqual(w.get("r", "i0")["claimedBy"], "carbon")
        for i in range(6):
            item = w.get("r", f"i{i}")
            self.assertEqual(item["status"], "doing", item)
            if i < 3:
                self.assertEqual(w.get("r", f"i{i + 3}")["status"], "todo")
            row = self.s.sql.execute(
                "SELECT * FROM host_work WHERE room='r' AND member=? AND state='queued' ORDER BY id LIMIT 1",
                (item["claimedBy"],),
            ).fetchone()
            with self.assertRaises(ApiError):
                w.claim("r", item["id"], item["claimedBy"], item["version"])
            with self.s.transaction():
                transition(self.s, row["id"], "preparing")
                transition(self.s, row["id"], "done")
                w.update("r", item["id"], item["claimedBy"], "done", "ok", item["version"])
        self.assertEqual(
            len([e for e in self.host.db.list_events_since(0, 2500) if e["type"] == "board.item.claimed"]), 6
        )
        self.assertEqual(self.s.task("r")["status"], "awaitingUser")
        board = self.host.board.get_board("r")
        conflict = await self.call(
            "PATCH", "rooms/r/board/focus", {"expectedVersion": board.version - 1, "goal": "old"}, code=409
        )
        self.assertEqual(conflict["details"]["currentVersion"], board.version)

    async def test_plan_policy_and_revision_and_turn_isolation(self):
        with self.s.transaction():
            self.s.save(
                "agentSettings",
                "r",
                "sol",
                {"revision": 2, "overrides": {"planGate": "onWrite", "accessMode": "workspace-write"}},
            )
        row = self.turn()
        self.host.collab.prepare_turn(row)
        self.assertFalse(self.host.f.writable("r", "sol"))
        plan = self.host.collab.tool(
            "plan_submit", "r", "sol", {"steps": ["edit fixture"], "files": ["sample.py"], "risks": []}
        )
        self.assertTrue(
            any(
                i.get("sourceId") == plan["id"]
                for i in (await self.call("GET", "attention?roomId=r"))["items"]
            )
        )
        out = await self.call(
            "POST", "plans/" + plan["id"] + "/resolve", {"decision": "approve", "expectedVersion": 1}
        )
        nxt = self.s.sql.execute(
            "SELECT * FROM host_work WHERE reply=?", (out["followupTurnKey"],)
        ).fetchone()
        self.host.collab.prepare_turn(nxt)
        self.assertTrue(self.host.f.writable("r", "sol"))
        self.assertEqual(self.s.obj("approvedPlan", "r", nxt["reply"])["steps"], ["edit fixture"])
        self.host.collab.prepare_turn(row)
        self.assertFalse(self.host.f.writable("r", "sol"))
        self.assertEqual(
            (await self.call("POST", "plans/" + plan["id"] + "/resolve", {"decision": "approve"}))[
                "followupTurnKey"
            ],
            nxt["reply"],
        )

    async def test_review_comments_forward_steer_and_usage(self):
        with self.s.transaction():
            self.s.save(
                "artifact",
                "r",
                "patch",
                {
                    "id": "patch",
                    "roomId": "r",
                    "title": "fix",
                    "kind": "patch",
                    "diff": "+ok",
                    "projectId": "p",
                    "authorId": "astra",
                },
            )
        review = await self.call(
            "POST", "rooms/r/reviews", {"target": "patch", "reviewerId": "sol", "focus": ["edge cases"]}
        )
        data = {
            "path": "tests/example.py",
            "line": 3,
            "side": "right",
            "body": "check inputs",
            "severity": "warning",
        }
        comment = await self.call(
            "POST", "rooms/r/artifacts/patch/comments", {**data, "reviewId": review["id"]}
        )
        feedback = await self.call(
            "POST", "rooms/r/reviews/" + review["id"] + "/forward", {"commentIds": [comment["id"]]}
        )
        self.assertEqual(feedback["authorId"], "astra")
        row = self.turn()
        self.q.trace.step(
            "r",
            row["reply"],
            "usage",
            "tokens",
            "usage",
            "tokens",
            "done",
            attributes={"totalTokens": 8, "inputTokens": 6, "outputTokens": 2},
        )
        usage = await self.call("GET", "usage?roomId=r")
        self.assertEqual(usage["groups"][0]["totalTokens"], 8)

        class Peer:
            sid = "thread"
            proc = SimpleNamespace(returncode=None)
            request = AsyncMock(return_value={"turnId": "native-root"})

            async def close(self):
                pass

        peer = Peer()
        self.host.f.peers["r", "sol"] = (peer, True, None)
        msg = {"turnKey": row["reply"], "text": "change scope", "clientMessageId": "once"}
        self.assertTrue((await self.call("POST", "rooms/r/members/sol/steer", msg))["delivered"])
        await self.call("POST", "rooms/r/members/sol/steer", msg)
        peer.request.assert_awaited_once()
        self.assertEqual(peer.request.call_args.args[1]["expectedTurnId"], "native-root")
        self.host.f.peers.pop(("r", "sol"))
        row = self.turn("carbon", "next")
        queued = await self.call(
            "POST", "rooms/r/members/carbon/steer", {"turnKey": row["reply"], "text": "follow up"}
        )
        self.assertEqual(queued["mode"], "queued_next_turn")
        removed = await self.call("POST", "rooms/r/messages/" + queued["messageId"] + "/recall", {})
        self.assertEqual(removed["cancelled"], ["carbon"])
        steps = self.q.trace.steps("r", row["reply"], {})["items"]
        self.assertNotIn("follow up", [step["preview"] for step in steps])

    async def test_memory_conflict_fork_and_timezone_receipts(self):
        old = await self.call("GET", "rooms/r/memory")
        await self.call("PUT", "rooms/r/memory", {"markdown": "remember"}, old["etag"])
        self.assertEqual(
            (await self.call("PUT", "rooms/r/memory", {"markdown": "old"}, old["etag"], 412))["code"],
            "revision_conflict",
        )
        proposal = self.api.history.propose("r", "milestone", {"markdown": "changed", "reason": "fixture"})
        await self.call(
            "POST", "rooms/r/memory/proposals/" + proposal["id"] + "/resolve", {"decision": "approve"}
        )
        self.assertEqual(self.api.history.memory("r")["markdown"], "changed")
        with self.s.transaction():
            self.s.post("r", "user", "cut", mid="cut")
            self.s.post("r", "user", "later", mid="later")
        fork = await self.call("POST", "rooms/r/fork", {"fromMessageId": "cut", "name": "branch"})
        self.assertEqual([m["body"] for m in self.s.messages(fork["roomId"])], ["cut"])
        self.assertEqual(
            fork, (await self.call("POST", "rooms/r/fork", {"fromMessageId": "cut", "name": "branch"}))
        )
        native_row = self.turn(mid="cut-native")
        key = native_row["reply"]
        with self.s.transaction():
            self.s.bind("r", "sol", "source-thread", "fixture")
            self.q.trace.ready("r", key, self.host.f.workspace("r", "sol"), "fixture")
            self.q.trace.started("r", key, "selected-native-turn")
            self.s.change("r", key, body="approved public result", state="done")
            self.q.trace.finish("r", key, "done")
            self.s.sql.execute(
                "UPDATE process_runs SET ended='2099-01-01T00:00:00Z' WHERE room='r' AND id=?", (key,)
            )
        branch = await self.call("POST", "rooms/r/fork", {"fromMessageId": key, "name": "native branch"})
        self.assertEqual(
            self.s.obj("forkNative", branch["roomId"], "sol")["lastTurnId"], "selected-native-turn"
        )
        a = await self.call(
            "POST",
            "automations",
            {
                "roomId": "r",
                "mode": "direct",
                "prompt": "weekly",
                "recipients": ["sol"],
                "timezone": "America/New_York",
                "weekdays": [7],
                "time": "01:30",
            },
        )
        # Same local clock reading twice at DST fallback, only one outgoing round.
        for hour in (5, 6):
            self.api.automations.tick(datetime(2026, 11, 1, hour, 30, tzinfo=timezone.utc))
        self.assertEqual(
            self.s.sql.execute(
                "SELECT count(*) FROM automation_receipts WHERE automation=?", (a["id"],)
            ).fetchone()[0],
            1,
        )
        self.assertEqual(
            (await self.call("DELETE", "automations/" + a["id"], tag=a["etag"]))["deleted"], True
        )
        with self.s.transaction():
            self.api.automations.suggest("r", "tests", "one", "test failed", "sol")
        cfg = await self.call("GET", "rooms/r/proactive")
        await self.call("PUT", "rooms/r/proactive", {"mode": "auto"}, cfg["etag"], 409)
        sid = (await self.call("GET", "rooms/r/suggestions"))["items"][0]["id"]
        await self.call("POST", "rooms/r/suggestions/" + sid + "/review", {})
        await self.call("PUT", "rooms/r/proactive", {"mode": "auto"}, cfg["etag"])
        with self.s.transaction():
            self.api.automations.suggest("r", "tests", "two", "verify again", "sol")
            self.api.automations.suggest("r", "tests", "two", "verify again", "sol")
        self.assertEqual(
            self.s.sql.execute(
                "SELECT count(*) FROM automation_receipts WHERE automation='proactive_r'"
            ).fetchone()[0],
            1,
        )

    async def test_worktree_preview_merge_dirty_and_gate(self):
        git(self.repo, "init", "-b", "main")
        git(self.repo, "config", "user.name", "Fixture")
        git(self.repo, "config", "user.email", "fixture@invalid")
        (self.repo / "f").write_text("base")
        git(self.repo, "add", "f")
        git(self.repo, "commit", "-m", "base")
        wt = self.host.f.worktrees
        owned = wt.ensure("r", "sol")
        root = Path(owned["worktreeRoot"])
        (root / "f").write_text("branch")
        self.assertTrue((await self.call("GET", "rooms/r/members/sol/merge"))["dirty"])
        await self.call("POST", "rooms/r/members/sol/merge", {"action": "remove"}, code=409)
        git(root, "commit", "-am", "change")
        self.assertTrue((await self.call("POST", "rooms/r/members/sol/merge", {"action": "merge"}))["merged"])
        self.assertEqual((self.repo / "f").read_text(), "branch")
        wt.merge("r", "sol", "remove")
        done = await self.call(
            "POST",
            "rooms/r/board/items",
            {"title": "test", "acceptance": {"argv": ["git", "status", "--short"]}},
        )
        item = done["item"]
        await self.call(
            "PUT",
            "rooms/r/board/items",
            {"id": item["id"], "title": "test", "status": "done", "expectedVersion": item["version"]},
        )
        for _ in range(100):
            if self.s.obj("gateResult", "r", item["id"]):
                break
            await asyncio.sleep(0.03)
        self.assertEqual(self.s.obj("gateResult", "r", item["id"])["exitCode"], 0)
        self.assertEqual(self.host.work_items.get("r", item["id"])["status"], "done")

    async def test_device_gate_respects_seat_denial_and_preserves_workspace(self):
        path = "rooms/r/members/sol/approval-rules"
        policy = await self.call("GET", path)
        await self.call(
            "PUT",
            path,
            {
                "rules": [
                    {
                        "id": "deny-check",
                        "match": "commandPrefix",
                        "prefix": ["git", "status"],
                        "decision": "deny",
                    }
                ]
            },
            tag=policy["etag"],
        )
        ticket = (
            await self.call(
                "POST",
                "rooms/r/board/items",
                {"title": "blocked gate", "ownerId": "sol", "acceptance": {"argv": ["git", "status"]}},
            )
        )["item"]
        await self.call(
            "PUT",
            "rooms/r/board/items",
            {
                "id": ticket["id"],
                "title": "blocked gate",
                "status": "done",
                "expectedVersion": ticket["version"],
            },
        )
        for _ in range(100):
            if result := self.s.obj("gateResult", "r", ticket["id"]):
                break
            await asyncio.sleep(0.02)
        self.assertEqual((result["exitCode"], result["ruleId"], result["memberId"]), (1, "deny-check", "sol"))
        self.assertEqual(self.host.work_items.get("r", ticket["id"])["status"], "doing")

    async def test_room_scoped_context_actual_workspace_file_publication(self):
        git(self.repo, "init", "-b", "main")
        git(self.repo, "config", "user.name", "Fixture")
        git(self.repo, "config", "user.email", "fixture@invalid")
        (self.repo / "example").write_text("baseline")
        git(self.repo, "add", "example")
        git(self.repo, "commit", "-m", "base")
        owned = self.host.f.worktrees.ensure("r", "sol")
        with self.s.transaction():
            self.s.save("agentSettings", "r", "sol", {"revision": 2, "overrides": {"isolation": "worktree"}})
        row = self.turn()
        work = Path(owned["worktreeRoot"])
        (work / "example").write_text("only in the worktree")
        artifact = await self.q.publish_artifact(
            "r", "sol", {"kind": "file", "title": "worktree sample", "path": "example"}
        )
        self.assertEqual(self.host.files.artifact_root(self.host.db.get_room("r"), artifact), work)
        self.assertEqual(
            self.host.files.attachments.blob(artifact["sha256"]).read_text(), "only in the worktree"
        )
        await self.q.record_worktree_diff(row)
        evidence = self.s.obj("artifact", "r", "worktree_" + row["reply"])
        self.assertEqual(evidence["baseCommit"], owned["baseCommit"])
        self.assertIn("+only in the worktree", evidence["diff"])
        self.assertEqual((self.repo / "example").read_text(), "baseline")
