"""Protocol and failover fixtures for B1–B10. No native inference is required."""

import asyncio
import json
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock
from aiohttp import ClientSession
from room_server.http_api import create_default_server
from room_server.message_events import LegacyMessages
from room_server.approval_rules import room_tool
from room_server.models import BoardItemStatus
from agy_acp.client import AgyAcpClient


class Reliability(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name)
        self.h = create_default_server(self.path / "db.sqlite3", port=0, native_projects=False)
        self.addCleanup(self.h.db.close)
        self.s = self.h.s
        self.db = self.h.db
        self.q = self.h.q
        self.r = "r"
        self.db.upsert_project(project_id="p", name="test", path=str(self.path))
        self.db.create_room(room_id=self.r, project_id="p", name="room", member_ids=["sol", "carbon"])
        self.addr = f"http://127.0.0.1:{await self.h.start()}/api/v1/"
        self.addAsyncCleanup(self.h.stop)
        await self.q.recovery
        self.q.recovering = True
        self.client = ClientSession()
        self.addAsyncCleanup(self.client.close)
        async with self.client.post(self.addr + "pair", json={"code": self.h.pair_code}) as response:
            self.client.headers["Authorization"] = "Bearer " + (await response.json())["deviceToken"]

    async def api(self, method, path, body=None, tag=None):
        async with self.client.request(
            method, self.addr + path, json=body, headers={"If-Match": tag} if tag else {}
        ) as res:
            return res.status, await res.json() if res.status != 204 else None

    def begin(self):
        with self.s.transaction():
            self.s.post("r", "user", "check", mid="root")
            self.s.enqueue("r", "root", "sol")
            row = self.s.sql.execute("SELECT * FROM host_work WHERE room='r' AND source='root'").fetchone()
            self.s.post("r", "sol", "", mid=row["reply"], reply_to="root", state="streaming")
            self.q.trace.begin(
                "r",
                row["reply"],
                "sol",
                "message",
                "root",
                self.q.member("r", "sol"),
                self.h.f.workspace("r", "sol"),
            )
        self.q.active["r", "sol"] = row
        self.addCleanup(self.q.active.pop, ("r", "sol"), None)
        return row

    async def test_B1_coalesced_unicode_and_crash_replay(self):
        row = self.begin()
        key = row["reply"]
        part = "🟢中文abcdef!"
        self.s.sql.execute("CREATE TEMP TABLE counted(n)")
        self.s.sql.execute(
            "CREATE TEMP TRIGGER count_body AFTER UPDATE OF payload ON host_messages WHEN NEW.id= '"
            + key
            + "' AND json_extract(NEW.payload,'$.body')!=json_extract(OLD.payload,'$.body') BEGIN INSERT INTO counted VALUES(1); END"
        )
        for _ in range(500):
            self.s.append_text("r", key, part)
        self.s.streams.flush("r", key)
        deltas = [e for e in self.db.list_events_since(0, 1000) if e["type"] == "message.delta"]
        self.assertLessEqual(len(deltas), 40)
        msg = {"body": ""}
        for e in deltas:
            self.assertEqual(e["data"]["offset"], len(msg["body"]))
            LegacyMessages.apply(msg, "message.delta", e["data"])
            LegacyMessages.apply(msg, "message.delta", e["data"])
        self.assertEqual(msg["body"], part * 500)
        from contextlib import closing
        import sqlite3

        copy = self.path / "copy.db"
        with closing(sqlite3.connect(copy)) as backup:
            self.db._conn.backup(backup)
        recovered = create_default_server(copy, native_projects=False)
        try:
            self.assertEqual(recovered.s.message("r", key)["body"], msg["body"])
        finally:
            recovered.q.trace.close()
            recovered.db.close()
        with self.s.transaction():
            self.s.change("r", key, body=msg["body"], state="done")
        self.assertLessEqual(self.s.sql.execute("SELECT count(*) FROM counted").fetchone()[0], 2)

    async def test_B2_savepoint_rollback_and_commit_notification(self):
        wakes = []
        self.db.event_listener = lambda: wakes.append(self.s.cursor())
        with self.assertRaises(RuntimeError):
            with self.s.transaction():
                self.db.upsert_board_item("r", item_id="i", title="X", status=BoardItemStatus.TODO)
                self.s.post("r", "user", "Y", mid="y")
                self.assertEqual(wakes, [])
                raise RuntimeError()
        self.assertEqual(self.db.get_board_snapshot("r").items, [])
        self.assertFalse(wakes)
        with self.s.transaction():
            self.s.post("r", "user", "outer", mid="ok")
            try:
                with self.s.transaction():
                    self.s.post("r", "user", "inner", mid="bad")
                    raise RuntimeError()
            except RuntimeError:
                pass
        self.assertEqual([m["id"] for m in self.s.messages("r")], ["ok"])
        self.assertEqual(len(wakes), 1)

    async def test_B3_pipe_close_and_diagnostics(self):
        c = object.__new__(AgyAcpClient)
        c.on_elicitation = AsyncMock(return_value={"action": "cancel"})
        c._send_json = AsyncMock(side_effect=ConnectionResetError())
        await c._dispatch_server_request({"id": 1, "method": "elicitation/create", "params": {}})
        self.assertEqual(c._send_json.await_count, 1)
        self.assertEqual((await self.api("GET", "host/diagnostics"))[0], 200)

    async def test_B4_bounded_snapshot_and_keyset(self):
        from room_server.models import MinuteTrack, MinuteKind

        with self.s.transaction():
            for i in range(205):
                self.s.save(
                    "artifact",
                    "r",
                    str(i),
                    {"id": str(i), "roomId": "r", "kind": "patch", "diff": "中" * 6000},
                )
            for i in range(500):
                self.s.save(
                    "approval",
                    "r",
                    str(i),
                    {"id": str(i), "resolvedOptionId": "ok" if i < 497 else None, "detail": "X" * 2000},
                )
            for i in range(60):
                self.db.append_minute_entry(
                    room_id="r",
                    milestone_id=str(i),
                    aligned_at="2026-11-28",
                    track=MinuteTrack.USER,
                    kind=MinuteKind.PROGRESS,
                    author_id="user",
                    title=str(i),
                    bullets=[],
                )
        started = time.perf_counter()
        status, snap = await self.api("GET", "rooms/r?shape=v2")
        self.assertEqual(status, 200)
        self.assertLess(time.perf_counter() - started, 0.15)
        self.assertLess(len(json.dumps(snap).encode()), 300000)
        self.assertEqual((len(snap["approvals"]), len(snap["minutes"])), (23, 50))
        self.assertNotIn("diff", snap["artifacts"][0])
        self.assertEqual(snap["artifacts"][0]["diffBytes"], 18000)
        older = (await self.api("GET", "rooms/r/minutes?limit=50&before=" + snap["minutesCursor"]))[1]
        self.assertEqual(len(older["entries"]), 10)
        self.assertEqual(len((await self.api("GET", "rooms/r/approvals?state=pending"))[1]["items"]), 3)

    async def test_B5_fast_search_while_backfilling(self):
        with self.s.transaction():
            self.s.sql.executemany(
                "INSERT INTO host_messages(id,room,payload) VALUES(?,?,?)",
                (
                    (
                        str(i),
                        "r",
                        json.dumps(dict(id=str(i), createdAt="now", authorId="sol", body="相同公开文本")),
                    )
                    for i in range(5000)
                ),
            )
        started = time.perf_counter()
        result = await self.h.search.query("r", {"q": "文本"})
        self.assertLess(time.perf_counter() - started, 0.2)
        self.assertGreater(result["indexing"]["pending"], 0)
        self.assertTrue(result["items"])
        await asyncio.to_thread(self.h.search.batch, 200)
        self.assertGreater(self.s.sql.execute("select count(*) from search_docs").fetchone()[0], 0)

    async def test_B7_B9_rule_is_scoped_audited_and_guard_wins(self):
        row = self.begin()
        url = "rooms/r/members/sol/approval-rules"
        tag = (await self.api("GET", url))[1]["etag"]
        rules = [
            {
                "id": "test",
                "match": "commandPrefix",
                "prefix": ["python", "-m", "pytest"],
                "decision": "allow",
            },
            {"id": "git", "match": "commandPrefix", "prefix": ["git"], "decision": "allow"},
        ]
        self.assertEqual((await self.api("PUT", url, {"rules": rules}, tag))[0], 200)
        self.assertEqual((await self.api("PUT", url, {"rules": []}, tag))[0], 412)
        options = [{"id": "yes", "kind": "allowOnce"}, {"id": "no", "kind": "rejectOnce"}]
        for _ in range(5):
            self.assertEqual(
                await self.q.approve(
                    row, "item/commandExecution/requestApproval", {"command": "python -m pytest -q"}, options
                ),
                "yes",
            )
        self.assertEqual(
            await self.q.approve(
                row, "item/commandExecution/requestApproval", {"command": "git push --force"}, options
            ),
            "no",
        )
        self.assertEqual(self.s.objects("approval", "r"), [])
        self.assertIsNone(room_tool({"title": "mcp__roundtable__send_message", "kind": "other"}))
        self.assertEqual(
            room_tool({"name": "mcp__roundtable__send_message", "kind": "other", "rawInput": {}}),
            "send_message",
        )
        self.assertIsNone(room_tool({"name": "mcp__roundtable__send_message", "kind": "execute"}))

    async def test_B6_explicit_signal_and_public_minutes(self):
        self.q.wake_scribe = lambda room: None
        self.q.send(
            "r",
            {"clientMessageId": "d", "mode": "discuss", "recipients": ["sol", "carbon"], "body": "discuss"},
        )
        row = self.s.sql.execute("SELECT * FROM host_work WHERE source='d'").fetchone()
        self.q.active["r", "sol"] = row
        key = row["reply"]
        with self.s.transaction():
            self.s.bind("r", "sol", "fixture", "gpt-6.2-sol")
            self.s.post("r", "sol", "", mid=key, reply_to="d", state="streaming")
            self.q.trace.begin(
                "r", key, "sol", "message", "d", self.q.member("r", "sol"), self.h.f.workspace("r", "sol")
            )
        signal = self.q.discussion_signal(
            "r", "sol", {"converged": False, "summary": "仍需检查", "disagreements": ["待表决"]}
        )
        await self.q.finish(row, "> 引用别人的 [CONVERGED]", 0, "gpt-6.2-sol")
        task = self.s.obj("task", "r", "current")
        self.assertEqual(task["chain"][-1]["signal"], signal)
        self.assertEqual(task["status"], "running")
        for _ in range(100):
            if self.h.minutes.list_entries("r"):
                break
            await asyncio.sleep(0.01)
        self.assertIn("仍需检查", self.h.minutes.list_entries("r")[0].bullets)
        self.q.active.clear()

    async def test_B8_replay_and_conflict(self):
        row = self.begin()
        self.q.wake_scribe = lambda room: None

        async def invoke(args):
            return await self.h.mcp.receipts.call(
                "r",
                "sol",
                row["reply"],
                "minutes_append",
                args,
                "call",
                lambda: self.h.mcp._execute_tool("minutes_append", args, "r", "sol"),
            )

        args = {"title": "节点", "bullets": ["结论"]}
        a, b = await asyncio.gather(invoke(args), invoke(args))
        self.assertEqual(a, b)
        self.assertEqual(len(self.h.minutes.list_entries("r")), 1)
        status, obj = await self.api(
            "POST", "rooms/r/board/items", {"id": "i", "title": "v1", "status": "todo", "expectedVersion": 0}
        )
        self.assertIn(status, (200, 201), obj)
        status, obj = await self.api(
            "POST",
            "rooms/r/board/items",
            {"id": "i", "title": "stale", "status": "todo", "expectedVersion": 0},
        )
        self.assertEqual(status, 409, obj)
        self.assertEqual(obj["details"]["current"]["version"], 1)

    async def test_B10_questions_roundtrip_timeout_and_redaction(self):
        row = self.begin()
        q = self.q.questions
        params = {"questions": [{"id": "x", "question": "choose", "isSecret": True}], "isBlocking": True}
        pending = asyncio.create_task(q.ask(row, "item/tool/requestUserInput", params))
        await asyncio.sleep(0)
        item = self.s.objects("question", "r")[0]
        status, out = await self.api(
            "POST", "questions/" + item["id"] + "/answer", {"answers": {"x": ["private fixture"]}}
        )
        self.assertEqual(status, 200)
        self.assertEqual(await pending, {"answers": {"x": {"answers": ["private fixture"]}}})
        self.assertEqual(out["answer"]["x"], "[redacted]")
        self.assertEqual(
            (await self.api("POST", "questions/" + item["id"] + "/answer", {"answers": {}}))[0], 409
        )
        self.assertEqual(
            await q.ask(row, "item/tool/requestUserInput", {**params, "autoResolutionMs": 1}), {"answers": {}}
        )
        self.assertTrue(any(i["state"] == "expired" for i in self.s.objects("question", "r")))
