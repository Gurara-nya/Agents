"""End-to-end tests for shared-Git multi-room boards, dual-track time-aligned minutes, hooks, and local HTTP MCP."""

from __future__ import annotations

import asyncio
import json
import tempfile
import unittest
import urllib.error
import urllib.request
from pathlib import Path

from room_server import (
    BoardItemStatus,
    BoardService,
    HookBus,
    McpRouter,
    MinuteKind,
    MinuteTrack,
    MinutesService,
    RoomDatabase,
)
from room_server.http_api import RoomHttpServer


class TestBoardMinutesHooksAndMcp(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.db = RoomDatabase(root / "roundtable.db")
        self.hooks = HookBus()
        self.mirror = root / "mirror"
        self.board = BoardService(self.db, self.hooks, mirror_dir=self.mirror)
        self.minutes = MinutesService(self.db, self.hooks, self.board, mirror_dir=self.mirror)
        self.mcp = McpRouter(self.db, self.board, self.minutes)

        self.board.register_project(project_id="p-sync", name="file-sync", path=str(root))
        self.room_retry = self.board.create_topic_room(
            project_id="p-sync",
            room_id="r-retry",
            name="重试机制设计",
            member_ids=["astra", "carbon", "sol"],
            goal="给文件同步工具设计幂等重试机制",
        )
        self.room_resume = self.board.create_topic_room(
            project_id="p-sync",
            room_id="r-resume",
            name="断点续传评审",
            member_ids=["astra", "carbon"],
            goal="评审分块校验与自适应分块大小",
        )
        self.db.register_member_token(token="tok-astra-retry", room_id="r-retry", member_id="astra")
        self.db.register_member_token(token="tok-carbon-retry", room_id="r-retry", member_id="carbon")

    async def asyncTearDown(self) -> None:
        self.db.close()
        self._tmp.cleanup()

    async def test_multiple_topic_rooms_share_git_status(self):
        self.db.update_project_git("p-sync",branch="shared",dirty_count=2)
        for room in ("r-retry","r-resume"):
            git=self.board.get_board(room).git.to_json()
            self.assertEqual((git["branch"],git["dirtyCount"]),("shared",2))
            self.assertIsNone(git["writeLockMemberId"])
            self.assertIsNone(git["writeLockRoomId"])

    async def test_upgrade_clears_legacy_holder_and_resyncs_clients_once(self) -> None:
        from contextlib import closing

        path = Path(self._tmp.name) / "legacy.sqlite3"
        with closing(RoomDatabase(path)) as old:
            old.upsert_project(project_id="p", name="project",path=self._tmp.name)
            old.create_room(room_id="r", project_id="p", name="room", member_ids=["sol"],sessions={"sol":"existing"})
            with old._conn:
                old._conn.execute("UPDATE projects SET write_lock_member_id='sol',write_lock_room_id='r'")
                old._conn.execute("PRAGMA user_version=2")
        for _ in range(2):
            with closing(RoomDatabase(path)) as reopened:
                self.assertEqual(tuple(reopened._conn.execute(
                    "SELECT write_lock_member_id,write_lock_room_id FROM projects"
                ).fetchone()), (None,None))
                self.assertIsNone(reopened.get_board_snapshot("r").git.to_json()["writeLockMemberId"])
                self.assertEqual(reopened.get_room("r").sessions["sol"],"existing")
                self.assertEqual(sum(e["type"]=="resync" for e in reopened.list_events_since()),1)

    async def test_board_atomic_upsert_and_json_mirror(self) -> None:
        item, snap1 = await self.board.upsert_item(
            "r-retry",
            title="实现 WriteLedger 幂等台账",
            status=BoardItemStatus.DOING,
            owner_id="astra",
            summary="写入前登记 request_id",
            updated_by="astra",
        )
        self.assertEqual(item.version, 1)
        self.assertEqual(len(snap1.items), 1)

        updated, snap2 = await self.board.upsert_item(
            "r-retry",
            item_id=item.id,
            title=item.title,
            status=BoardItemStatus.REVIEW,
            owner_id="carbon",
            summary="已提交初版，待断网模拟复核",
            updated_by="astra",
        )
        self.assertEqual(updated.version, 2)
        self.assertGreater(snap2.version, snap1.version)

        mirror_file = self.mirror / "board-r-retry.json"
        self.assertTrue(mirror_file.exists())
        mirrored = json.loads(mirror_file.read_text(encoding="utf-8"))
        self.assertEqual(mirrored["items"][0]["status"], "review")
        self.assertEqual(mirrored["items"][0]["version"], 2)

    async def test_dual_track_minutes_parallel_and_time_aligned(self) -> None:
        await self.board.upsert_item(
            "r-retry",
            title="验证回执丢失场景",
            status=BoardItemStatus.REVIEW,
            owner_id="carbon",
            updated_by="astra",
        )
        anchor = "2026-11-27T09:15:00.000Z"
        p_entry, s_entry = await self.minutes.append_participant_brief(
            room_id="r-retry",
            author_id="astra",
            to_member_id="carbon",
            title="拟定重试方案并移交断网复核",
            bullets=["引入 request_id 与指数退避", "请 Carbon 重点验证写入后丢回执"],
            kind=MinuteKind.HANDOFF,
            milestone_id="ms-handoff-1",
            aligned_at=anchor,
            ref_message_ids=["m2"],
        )

        self.assertIsNotNone(s_entry)
        assert s_entry is not None
        self.assertEqual(p_entry.track, MinuteTrack.PARTICIPANT)
        self.assertEqual(s_entry.track, MinuteTrack.SCRIBE)
        self.assertEqual(p_entry.milestone_id, s_entry.milestone_id)
        self.assertEqual(p_entry.aligned_at, anchor)
        self.assertEqual(s_entry.aligned_at, anchor)

        aligned = self.minutes.list_aligned_milestones("r-retry")
        self.assertEqual(len(aligned), 1)
        self.assertEqual(len(aligned[0].participant_entries), 1)
        self.assertEqual(len(aligned[0].scribe_entries), 1)

        md = self.minutes.export_markdown("r-retry")
        self.assertIn("[参会交接 · astra]", md)
        self.assertIn("[轻量书记员 · 时间对齐]", md)
        self.assertTrue((self.mirror / "MINUTES-r-retry.md").exists())

    async def test_http_mcp_and_rest_endpoints(self) -> None:
        server = RoomHttpServer(
            db=self.db,
            hooks=self.hooks,
            board=self.board,
            minutes=self.minutes,
            mcp=self.mcp,
            port=0,
        )
        port = await server.start()
        base = f"http://127.0.0.1:{port}"
        try:
            def req(method: str, path: str, body: dict | None = None, headers: dict[str, str] | None = None):
                data = json.dumps(body).encode("utf-8") if body is not None else None
                r = urllib.request.Request(f"{base}{path}", data=data, method=method)
                r.add_header("Content-Type", "application/json")
                for k, v in (headers or {}).items():
                    r.add_header(k, v)
                try:
                    with urllib.request.urlopen(r, timeout=5) as resp:
                        return resp.status, resp.read().decode("utf-8")
                except urllib.error.HTTPError as e:
                    return e.code, e.read().decode("utf-8")

            code, raw = await asyncio.to_thread(req, "POST", "/api/v1/pair", {"code": server.pair_code})
            self.assertEqual(code, 200)
            device_auth = {"Authorization": "Bearer " + json.loads(raw)["deviceToken"]}

            # 1. MCP auth required
            code, _ = await asyncio.to_thread(req, "POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
            self.assertEqual(code, 401)

            auth = {"Authorization": "Bearer tok-astra-retry"}

            # 2. agy acp v1.5.18 server/discover compatibility
            code, raw = await asyncio.to_thread(
                req, "POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "server/discover"}, auth
            )
            self.assertEqual(code, 200)
            self.assertEqual(json.loads(raw)["error"]["code"], -32601)

            # 3. MCP notification -> 202
            code, _ = await asyncio.to_thread(
                req, "POST", "/mcp", {"jsonrpc": "2.0", "method": "notifications/initialized"}, auth
            )
            self.assertEqual(code, 202)

            # 4. MCP board_upsert_item + minutes_append
            code, raw = await asyncio.to_thread(
                req,
                "POST",
                "/mcp",
                {
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {
                        "name": "board_upsert_item",
                        "arguments": {"title": "补齐断网单测", "status": "doing", "summary": "覆盖写入前断网"},
                    },
                },
                auth,
            )
            self.assertEqual(code, 200)
            res = json.loads(raw)["result"]
            self.assertFalse(res["isError"])
            self.assertEqual(res["structuredContent"]["item"]["updatedBy"], "astra")

            code, raw = await asyncio.to_thread(
                req,
                "POST",
                "/mcp",
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {
                        "name": "minutes_append",
                        "arguments": {
                            "title": "Astra 交接给 Carbon",
                            "bullets": ["已改写 send_with_retry", "请 Carbon 复核丢回执"],
                            "to": "carbon",
                            "refMessageIds": ["m4"],
                        },
                    },
                },
                auth,
            )
            self.assertEqual(code, 200)
            sc = json.loads(raw)["result"]["structuredContent"]
            self.assertEqual(sc["participantEntry"]["authorId"], "astra")
            self.assertIsNotNone(sc["scribeEntry"])
            self.assertEqual(sc["participantEntry"]["alignedAt"], sc["scribeEntry"]["alignedAt"])

            # 5. REST GET minutes & board
            code, raw = await asyncio.to_thread(req, "GET", "/api/v1/rooms/r-retry/minutes", None, device_auth)
            self.assertEqual(code, 200)
            milestones = json.loads(raw)["milestones"]
            self.assertEqual(len(milestones), 1)
            self.assertEqual(len(milestones[0]["participantEntries"]), 1)
            self.assertEqual(len(milestones[0]["scribeEntries"]), 1)

            code, raw = await asyncio.to_thread(req, "POST", "/api/v1/rooms/r-retry/messages",
                {"clientMessageId":"once","mode":"group","recipients":[],"body":"hello"},device_auth)
            self.assertEqual(code, 202)
            self.assertEqual(json.loads(raw)["id"], "once")
        finally:
            await server.stop()


if __name__ == "__main__":
    unittest.main()
