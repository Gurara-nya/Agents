import asyncio
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

from aiohttp import ClientSession
from room_server import BoardService, HookBus, McpRouter, MinutesService, RoomDatabase
from room_server.http_api import RoomHttpServer


class TestHost(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.db = RoomDatabase(Path(self.tmp.name) / "state.sqlite")
        self.addCleanup(self.db.close)
        hooks = HookBus()
        board = BoardService(self.db, hooks)
        board.register_project(project_id="p", name="fixture", path=self.tmp.name)
        for room in ("a", "b"):
            board.create_topic_room(
                project_id="p", room_id=room, name=room, member_ids=["astra", "sol", "carbon"]
            )
        minutes = MinutesService(self.db, hooks, board)
        self.calls = []
        self.gate = asyncio.Event()
        outer = self

        class Peer:
            def __init__(self, *args):
                self.proc = SimpleNamespace(pid=123, returncode=None)
                self.cancelled = False

            async def start(self):
                pass

            async def setup(self, sid, model, writable):
                self.model = model
                self.sid = sid or "test-" + str(id(self))
                self.writable = writable
                return self.sid

            async def run(self, text, update, approve):
                await update("started", "native-turn")
                outer.calls.append((self.model, text))
                if "WAIT-HERE" in text:
                    await outer.gate.wait()
                if self.cancelled:
                    raise InterruptedError("cancelled")
                if self.writable and "APPROVE-ME" in text:
                    pick = await approve(
                        "item/commandExecution/requestApproval",
                        {"command": "git status"},
                        [
                            {"id": "accept", "label": "Allow", "kind": "allowOnce"},
                            {"id": "decline", "label": "Deny", "kind": "rejectOnce"},
                        ],
                    )
                    if pick != "accept":
                        raise ValueError("declined")
                await update("text", "answer")
                return "answer [CONVERGED]"

            async def cancel(self):
                self.cancelled = True
                outer.gate.set()

            async def close(self):
                self.proc.returncode = 0

        self.host = RoomHttpServer(
            db=self.db,
            hooks=hooks,
            board=board,
            minutes=minutes,
            mcp=McpRouter(self.db, board, minutes),
            port=0,
            data_dir=self.tmp.name,
            factory=Peer,
            live_scribe=True,
        )
        self.host.settings.patch({"scribeBatchSeconds":0},self.host.settings.get()["etag"])
        self.base = f"http://127.0.0.1:{await self.host.start()}/api/v1/"
        self.client = ClientSession()
        self.addAsyncCleanup(self.client.close)
        self.addAsyncCleanup(self.host.stop)
        self.code = self.host.pair_code
        _, p = await self.call("POST", "pair", code=self.code)
        self.client.headers["Authorization"] = "Bearer " + p["deviceToken"]

    async def call(self, method, path, **body):
        async with self.client.request(method, self.base + path, json=body if body else None) as r:
            text = await r.text()
            try:
                data = json.loads(text)
            except ValueError:
                data = text
            return r.status, data

    async def eventually(self, room, test):
        for _ in range(200):
            _, s = await self.call("GET", "rooms/" + room)
            if test(s):
                return s
            await asyncio.sleep(0.02)
        self.fail("no matching room state")

    async def post(self, room, key, mode, targets, text="hello"):
        return await self.call(
            "POST", f"rooms/{room}/messages", clientMessageId=key, mode=mode, recipients=targets, body=text
        )

    async def test_delivery_replay_idempotency_and_workspace(self):
        _, bootstrap = await self.call("GET", "bootstrap")
        ws = await self.client.ws_connect(self.base + "stream?cursor=" + str(bootstrap["cursor"]))
        try:
            for _ in range(2):
                code, receipt = await self.post("a", "parallel", "fanout", ["astra", "carbon"])
                self.assertEqual(code, 202)
                self.assertEqual(receipt["id"], "parallel")
                self.assertEqual(receipt["message"]["id"], receipt["id"])
                self.assertEqual(receipt["message"]["roomId"], "a")
                self.assertEqual(receipt["message"]["to"], ["astra", "carbon"])
            s = await self.eventually(
                "a", lambda s: len([m for m in s["messages"] if m["state"] == "done"]) == 3
            )
            self.assertEqual(len(self.calls), 2)
            self.assertEqual(len(set(s["room"]["sessions"].values())), 2)
            event = await ws.receive_json(timeout=3)
            self.assertGreater(event["seq"], bootstrap["cursor"])
            self.assertEqual(event["type"], "message.created")
            code, _ = await self.post("b", "parallel", "group", [])
            self.assertEqual(code, 409)
            code, _ = await self.call("POST", "pair", code=self.code)
            self.assertEqual(code, 401)
            code, _ = await self.call(
                "POST",
                "rooms/b/messages",
                body="x",
                mode="group",
                recipients=[],
                clientMessageId="x",
                replyToId="parallel",
            )
            self.assertEqual(code, 404)
        finally:
            await ws.close()

    async def test_distinct_room_approvals_and_writer(self):
        await self.post("a", "approval", "direct", ["sol"], "APPROVE-ME")
        snap = await self.eventually("a", lambda s: bool(s["approvals"]))
        await self.post("b", "other", "direct", ["sol"])
        others = await self.eventually(
            "b", lambda s: len(s["messages"]) == 2 and s["messages"][-1]["state"] == "done"
        )
        self.assertFalse(others["approvals"])
        self.assertEqual(
            (
                await self.call(
                    "POST", "approvals/" + snap["approvals"][0]["id"] + "/resolve", optionId="accept"
                )
            )[0],
            204,
        )
        await self.eventually("a", lambda s: s["messages"][-1]["state"] == "done")
        self.assertEqual(
            (
                await self.call(
                    "POST", "approvals/" + snap["approvals"][0]["id"] + "/resolve", optionId="accept"
                )
            )[0],
            409,
        )

    async def test_discussion_scribe_and_pause(self):
        await self.post("a", "discussion", "discuss", ["astra", "sol"], "WAIT-HERE")
        await self.eventually(
            "a",
            lambda s: any(m["authorId"] == "astra" and m["state"] == "streaming" for m in s["messages"]),
        )
        self.assertEqual((await self.call("POST", "rooms/a/relay", command="pause"))[0], 204)
        self.gate.set()
        s = await self.eventually("a", lambda s: s["task"]["handoffs"] == 1)
        self.assertEqual(s["task"]["status"], "paused")
        self.assertEqual((await self.call("POST", "rooms/a/relay", command="resume"))[0], 204)
        s = await self.eventually(
            "a", lambda s: s["task"]["status"] == "awaitingUser" and len(s["minutes"]) == 4
        )
        anchors = {(n["milestoneId"], n["alignedAt"]) for n in s["minutes"]}
        self.assertEqual(len(anchors), 2)
        events = [m for m in s["messages"] if m["kind"] == "event"]
        self.assertGreaterEqual(len(events), 4)
        self.assertTrue(all(m["roundId"] == "discussion" for m in events))

    async def test_cancellation_and_busy_queue(self):
        await self.post("a", "one", "direct", ["sol"], "WAIT-HERE")
        await self.post("a", "two", "direct", ["sol"])
        await self.eventually("a", lambda s: bool(s["room"]["sessions"]))
        await self.call("POST", "rooms/a/members/sol/cancel-turn")
        s = await self.eventually(
            "a", lambda s: len(s["messages"]) == 4 and s["messages"][-1]["state"] == "done"
        )
        self.assertEqual([m["state"] for m in s["messages"] if m.get("replyToId") == "one"], ["cancelled"])

    async def test_artifacts_are_scoped_to_room_and_real_tool_output(self):
        await self.post("a", "evidence", "direct", ["sol"], "WAIT-HERE")
        await self.eventually("a", lambda s: bool(s["room"]["sessions"]))
        q = self.host.q
        row = q.active["a", "sol"]
        (Path(self.tmp.name) / "report.txt").write_text("verified", encoding="utf8")
        with self.assertRaises(ValueError):
            await q.publish_artifact("a", "sol", {"kind": "file", "title": "outside", "path": "../missing.txt"})
        with self.assertRaises(ValueError):
            await q.publish_artifact(
                "a", "sol", {"kind": "tests", "title": "unverified", "toolCallId": "absent"}
            )
        file = await q.publish_artifact("a", "sol", {"kind": "file", "title": "file", "path": "report.txt"})
        await q.update(
            row, "tool", {"id": "cmd", "title": "fixture check", "kind": "execute", "status": "done", "detail": "ok"}
        )
        tests = await q.publish_artifact("a", "sol", {"kind": "tests", "title": "tests", "toolCallId": "cmd"})
        self.assertIn("SHA-256", file["summary"])
        self.assertIn("ok", tests["summary"])
        self.assertEqual(self.host.s.message("a", row["reply"])["artifactIds"], [file["id"], tests["id"]])
        self.gate.set()

    async def test_restart_marks_unconfirmed_dispatch_and_expired_approval(self):
        await self.host.q.recovery
        ledger = self.host.s
        with ledger.transaction():
            source = ledger.post("a", "user", "already sent", ["sol"])
            ledger.enqueue("a", source["id"], "sol")
            row = ledger.sql.execute("SELECT * FROM host_work WHERE source=?", (source["id"],)).fetchone()
            ledger.post("a", "sol", "partial", mid=row["reply"], reply_to=source["id"], state="streaming")
            ledger.sql.execute(
                "UPDATE host_work SET state='working',native_turn='missing-receipt' WHERE id=?",
                (row["id"],),
            )
            ledger.save("approval", "a", "old", {"id": "old", "roomId": "a", "memberId": "sol", "options": []})
        await self.host.q.recover()
        self.assertEqual(ledger.message("a", row["reply"])["state"], "uncertain")
        self.assertEqual(ledger.obj("approval", "a", "old")["resolvedOptionId"], "expired")
        self.assertEqual(self.calls, [])

    async def test_legacy_lock_requests_do_not_wait_or_change_seat_permissions(self):
        await self.host.q.recovery
        async with self.host.f.locks["a", "sol"]:
            for room, member in (("a", "sol"), ("b", "astra"), ("b", None)):
                status, git = await asyncio.wait_for(
                    self.call("POST", "projects/p/git/lock", roomId=room, memberId=member), 2
                )
                self.assertEqual(status, 200)
                self.assertIsNone(git["writeLockMemberId"])
                self.assertIsNone(git["writeLockRoomId"])
        for room in ("a", "b"):
            self.assertTrue(self.host.f.workspace(room, "sol")["writable"])
        self.assertFalse(self.host.f.workspace("a", "scribe")["writable"])
