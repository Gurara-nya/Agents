import asyncio
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

from aiohttp import ClientSession
from room_server.http_api import create_default_server


class TimelineApi(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.h = create_default_server(self.root / "data/rooms.db", port=0, native_projects=False)
        self.addCleanup(self.h.db.close)
        self.base = f"http://127.0.0.1:{await self.h.start()}/api/v1/"
        self.addAsyncCleanup(self.h.stop)
        await self.h.q.recovery
        self.h.q.recovering = True  # Control delivery order without invoking external providers.
        self.http = ClientSession()
        self.addAsyncCleanup(self.http.close)
        self.auth = await self.pair()
        self.p = (await self.api("POST", "projects/init", {"path": str(self.root / "repo")}))[1]["project"][
            "id"
        ]
        self.r = (
            await self.api(
                "POST",
                f"projects/{self.p}/rooms",
                {"name": "Timeline", "memberIds": ["sol", "astra", "carbon"]},
            )
        )[1]["id"]
        self.room = "rooms/" + self.r
        self.s = self.h.s
        self.trace = self.h.q.trace

    async def pair(self):
        async with self.http.post(self.base + "pair", json={"code": self.h.pair_code}) as response:
            return {"Authorization": "Bearer " + (await response.json())["deviceToken"]}

    async def api(self, method, path, body=None, query=None, headers=None):
        async with self.http.request(
            method, self.base + path, json=body, params=query, headers={**self.auth, **(headers or {})}
        ) as res:
            return res.status, await res.json() if res.status != 204 else None

    async def test_combined_entry_uses_device_view_and_same_round_page(self):
        await self.api("POST", self.room + "/messages", {"clientMessageId": "entry", "mode": "group", "body": "first"})
        status, view = await self.api("PATCH", self.room + "/view", {"showEvents": False})
        self.assertEqual(status, 200)
        status, page = await self.api("GET", self.room + "/rounds", query={"limit": 30})
        self.assertEqual(status, 200)
        status, combined = await self.api("GET", self.room, query={"shape": "v2", "include": "timeline"})
        self.assertEqual(status, 200)
        self.assertEqual(combined["timeline"], {"view": view, "rounds": page})
        self.assertNotIn("timeline", (await self.api("GET", self.room, query={"shape": "v2"}))[1])
        self.assertEqual((await self.api("GET", self.room, query={"include": "timeline"}))[0], 400)
        self.h.renew_pairing()
        other = await self.pair()
        _, second = await self.api("GET", self.room, query={"shape": "v2", "include": "timeline"}, headers=other)
        self.assertTrue(second["timeline"]["view"]["showEvents"])
        self.assertEqual(second["timeline"]["rounds"], page)

    async def test_project_list_has_bounded_query_count_and_per_device_unread(self):
        for i in range(14):
            self.h.db.create_room(room_id=f"bulk-{i}", project_id=self.p, name=str(i), member_ids=["sol"])
        with self.s.transaction():
            self.s.post("bulk-2", "user", "read", mid="bulk-first")
            self.s.post("bulk-2", "user", "🚀" * 160, mid="bulk-last")
            self.s.bind("bulk-2", "sol", "catalog-native-id")
            self.s.sql.execute("INSERT INTO host_read VALUES (?,?,(SELECT seq FROM host_messages WHERE id=?))",
                               ("device-a", "bulk-2", "bulk-first"))
        captured = []
        self.s.sql.set_trace_callback(captured.append)
        try:
            projects = self.h.projects("device-a")
        finally:
            self.s.sql.set_trace_callback(None)
        self.assertLessEqual(sum(q.lstrip().upper().startswith("SELECT") for q in captured), 4)
        rooms = {r["id"]: r for p in projects for r in p["rooms"]}
        self.assertEqual(rooms["bulk-2"], self.s.room("bulk-2", "device-a"))
        self.assertEqual(rooms["bulk-2"]["unread"], 1)
        self.assertEqual(self.s.room("bulk-2", "device-b")["unread"], 2)
        self.assertEqual(rooms["bulk-2"]["lastPreview"], "🚀" * 120)
        self.assertEqual(rooms["bulk-2"]["sessions"], {"sol": "catalog-native-id"})
        self.assertNotIn("lastPreview", rooms["bulk-3"])

    async def test_fanout_rounds_filter_anchor_and_incremental_events(self):
        status, _ = await self.api(
            "POST",
            self.room + "/messages",
            {
                "clientMessageId": "root",
                "body": "**请检查**\n\n```py\nx=1\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |",
                "mode": "fanout",
                "recipients": ["sol", "astra"],
            },
        )
        self.assertEqual(status, 202)
        root = self.s.message(self.r, "root")
        self.assertEqual(root["roundId"], "root")
        self.assertEqual(root["excerpt"], "请检查 〔代码〕 〔表格〕")
        reserved = dict(
            self.s.sql.execute(
                "SELECT member,reply FROM host_work WHERE room=? AND source='root'", (self.r,)
            )
        )
        self.assertEqual(
            root["deliveryRecords"],
            {m: {"state": "queued", "replyId": None, "turnKey": reserved[m]} for m in ("sol", "astra")},
        )
        with self.s.transaction():
            self.s.post(self.r, "user", "其他轮", mid="other", reply_to="root")
            job = self.s.sql.execute(
                "SELECT * FROM host_work WHERE source='root' AND member='sol'"
            ).fetchone()
            reply = job["reply"]
            self.s.post(self.r, "sol", "", mid=reply, reply_to="root", state="streaming", process_key=reply)
            self.s.delivery(self.r, "root", "sol", "working")
            self.s.append_text(self.r, reply, "partial")
            self.s.change(self.r, reply, body="完整结果", state="done")
            self.s.delivery(self.r, "root", "sol", "done")
            self.s.sql.execute("UPDATE host_work SET state='done' WHERE source='root'")
            self.h.q.active[self.r, "sol"] = job
            try:
                posted = self.h.q.tool_message(
                    self.r, "sol", {"to": ["user"], "body": "引用另一轮", "replyTo": "other"}
                )["id"]
            finally:
                self.h.q.active.pop((self.r, "sol"))
            m = self.s.message(self.r, posted)
            self.s.post(self.r, "system", "交接", mid="event", kind="event", round_source="root")
            self.s.post(self.r, "system", "建桌", mid="start", kind="event")
        self.assertEqual(m["roundId"], "root")
        self.assertIsNone(self.s.message(self.r, "start")["roundId"])
        self.assertEqual(
            self.s.message(self.r, "root")["deliveryRecords"]["sol"],
            {"state": "done", "replyId": reply, "turnKey": reply},
        )
        _, page = await self.api(
            "GET",
            self.room + "/messages",
            query={
                "authorId": "sol,carbon",
                "roundId": "root",
                "kind": "chat",
                "includeRoots": "true",
                "limit": 1,
            },
        )
        self.assertEqual([m["id"] for m in page["items"]], ["root", posted])
        self.assertEqual(page["nextBefore"], posted)
        _, around = await self.api("GET", self.room + "/messages", query={"around": reply, "limit": 3})
        self.assertEqual([v["id"] for v in around["items"]], ["other", reply, posted])
        later = (await self.api("GET", self.room + "/messages", query={"after": reply, "limit": 1}))[1]
        self.assertEqual(later["nextAfter"], posted)
        self.assertEqual(
            (await self.api("GET", self.room + "/messages", query={"around": "missing"}))[0], 404
        )
        self.assertEqual(
            (await self.api("GET", self.room + "/messages", query={"after": reply, "before": reply}))[0],
            400,
        )
        rounds = (await self.api("GET", self.room + "/rounds", query={"before": "other"}))[1]["items"]
        self.assertEqual(
            (rounds[0]["state"], rounds[0]["authors"], rounds[0]["messageCount"], rounds[0]["replyCount"]),
            ("done", ["sol"], 4, 2),
        )
        events = (await self.api("GET", "events", query={"limit": 500}))[1]["events"]
        self.assertEqual(
            sum(e["type"] == "message.created" and e["data"]["id"] == reply for e in events), 1
        )
        changes = [
            e["data"] for e in events if e["type"] == "message.updated" and e["data"]["messageId"] == "root"
        ]
        self.assertTrue(changes and all("body" not in e["patch"] for e in changes))
        self.assertEqual([e["revision"] for e in changes], sorted({e["revision"] for e in changes}))
        snap = [e for e in events if e["type"] == "round.updated" and e["data"]["id"] == "root"][-1]["data"]
        self.assertEqual(snap, rounds[0])
        old = (await self.api("GET", "events", query={"messageEvents": "legacy", "limit": 500}))[1][
            "events"
        ]
        full = [v["data"] for v in old if v["type"] == "message.created" and v["data"]["id"] == reply]
        self.assertEqual((full[-1]["body"], full[-1]["state"]), ("完整结果", "done"))

    async def test_websocket_compact_and_legacy_replay(self):
        cursor = self.s.cursor()
        async with (
            self.http.ws_connect(
                self.base + "stream",
                params={"cursor": str(cursor), "messageEvents": "patch"},
                headers=self.auth,
            ) as compact,
            self.http.ws_connect(
                self.base + "stream", params={"cursor": str(cursor)}, headers=self.auth
            ) as legacy,
        ):
            with self.s.transaction():
                self.s.post(self.r, "user", "original", mid="ws")
                self.s.change(self.r, "ws", body="changed")
            for ws, expected in ((compact, "message.updated"), (legacy, "message.created")):
                created = await ws.receive_json(timeout=4)
                changed = await ws.receive_json(timeout=4)
                self.assertEqual(created["data"]["body"], "original")
                self.assertEqual(changed["type"], expected)
                actual = changed["data"]["patch"] if ws is compact else changed["data"]
                self.assertEqual(actual["body"], "changed")

    async def test_process_summary_previews_changes_tail_and_private_search(self):
        room = self.r
        key = "reply"
        with self.s.transaction():
            self.s.post(room, "user", "定位 Alpha 中文消息", mid="root")
            self.s.post(room, "sol", "", mid=key, reply_to="root", state="streaming", process_key=key)
            self.trace.begin(
                room,
                key,
                "sol",
                "message",
                "root",
                self.h.q.member(room, "sol"),
                self.h.f.workspace(room, "sol"),
            )
            self.trace.started(room, key, "native")
            self.trace.step(room, key, "plan", "plan", "p", "计划", "done", text="计" * 750)
            self.trace.step(room, key, "progress", "narration", "n", "进度", "done", text="公开进度" * 180)
            self.trace.step(room, key, "tools", "tool", "t", "命令", "running", text="x" * 450 + "alpha ")
            self.trace.step(
                room,
                key,
                "tools",
                "tool",
                "t",
                None,
                text="中文日志 Bearer this-private-token",
                append=True,
            )
            self.trace.step(room, key, "approvals", "approval", "a", "审批", "waiting")
        card = self.s.message(room, key)["processRef"]["summary"]
        self.assertEqual(
            (card["counts"]["tools"], card["counts"]["approvalsPending"], card["current"]["group"]),
            (1, 1, "approvals"),
        )
        self.assertEqual(len(card["latestNarration"]["text"]), 160)
        base = self.room + "/turns/" + key + "/process/steps"
        _, page = await self.api("GET", base)
        steps = {r["group"]: r for r in page["items"]}
        self.assertEqual(len(steps["plan"]["preview"]), 750)
        self.assertEqual(len(steps["progress"]["preview"]), 600)
        tool = steps["tools"]
        self.assertTrue(tool["previewTail"])
        self.assertEqual(len(tool["preview"]), 400)
        self.assertNotIn("this-private-token", tool["preview"])
        tail = (await self.api("GET", base + "/" + tool["id"], query={"tail": 12}))[1]
        self.assertEqual(tail["text"], tool["preview"][-12:])
        self.assertEqual(tail["offset"], tail["total"] - 12)
        await asyncio.sleep(0.23)
        with self.s.transaction():
            for n in range(34):
                self.trace.step(room, key, "tools", "tool", str(n), "日志", "running")
            self.trace.last_event[room, key] = time.monotonic()
            for n in range(34):
                self.trace.step(room, key, "tools", "tool", str(n), None, text="x", append=True)
            self.trace._flush(room, key)
        updates = [
            e["data"] for e in self.h.db.list_events_since(0, 1000) if e["type"] == "turn.process.updated"
        ]
        self.assertTrue(updates[-1]["overflow"])
        self.assertNotIn("changed", updates[-1])
        self.assertTrue(any(c["stepId"] == tool["id"] for e in updates for c in e.get("changed", [])))
        _, result = await self.api("GET", self.room + "/search", query={"q": "ALPHA 中文"})
        self.assertEqual({r["scope"] for r in result["items"]}, {"messages", "process"})
        for r in result["items"]:
            a, b = r["highlights"][0]
            self.assertEqual(r["snippet"][a:b].lower(), "alpha 中文")
        self.assertEqual(
            (await self.api("GET", self.room + "/search", query={"q": "this-private-token"}))[1]["items"],
            [],
        )
        with self.s.transaction():
            self.trace.finish(room, key, "done")
        finished = self.s.message(room, key)["processRef"]["summary"]
        self.assertEqual(
            (finished["state"], finished["counts"]["approvalsPending"], finished["current"]),
            ("done", 0, None),
        )
        self.assertIsNotNone(finished["durationMs"])

    async def test_room_view_directory_filter_and_profile_summary(self):
        with self.s.transaction():
            self.s.post(self.r, "user", "根", mid="r1")
        changed = (
            await self.api(
                "PATCH",
                self.room + "/view",
                {"authorFilter": ["sol"], "showEvents": False, "rounds": {"r1": True}},
            )
        )[1]
        self.assertEqual(changed, (await self.api("GET", self.room + "/view"))[1])
        self.h.renew_pairing()
        other = await self.pair()
        self.assertEqual((await self.api("GET", self.room + "/view", headers=other))[1]["rounds"], {})
        self.assertEqual(
            (await self.api("PATCH", self.room + "/view", {"rounds": {"unknown": True}}))[0], 400
        )
        self.assertEqual(
            (await self.api("PATCH", self.room + "/view", {"rounds": {"r1": None}}))[1]["rounds"], {}
        )
        repo = self.root / "repo"
        (repo / "only-dir").mkdir()
        (repo / "text").write_text("x")
        dirs = (await self.api("GET", f"projects/{self.p}/files", query={"type": "directory", "limit": 1}))[
            1
        ]
        self.assertEqual(
            (dirs["total"], dirs["items"][0]["name"], dirs["nextOffset"]), (1, "only-dir", None)
        )
        _, profile = await self.api(
            "POST",
            "members",
            {
                "id": "proof",
                "name": "审阅",
                "vendor": "openai",
                "model": "m",
                "instructions": "secret-role",
            },
        )
        expected = next(r for r in (await self.api("GET", "members"))[1]["members"] if r["id"] == "proof")
        event = next(
            e["data"] for e in self.h.db.list_events_since(0, 100) if e["type"] == "member.profile.updated"
        )
        self.assertEqual(event["profile"], expected)
        self.assertNotIn("instructions", event["profile"])
        self.assertEqual(profile["instructions"], "secret-role")

    async def test_bulk_verify_and_restore_checks_before_rebinding(self):
        repo = self.root / "repo"
        sub = repo / "old"
        sub.mkdir()
        starts = []
        queries = []
        locations = {
            "current": str(repo),
            "old-session": str(sub),
            "google": str(repo),
            "scribe-session": str(repo),
        }

        class Peer:
            def __init__(self, vendor, *_):
                self.vendor = vendor

            async def start(self):
                starts.append(self.vendor)

            async def native_directories(self, ids):
                queries.append(list(ids))
                return {i: locations.get(i) for i in ids}

            async def close(self):
                pass

        self.h.f.factory = Peer
        self.h.f.refresh_catalog = AsyncMock(return_value={"models": ["gpt-6.2-sol", "other-model"]})
        with self.s.transaction():
            self.s.profiles.set_location(self.r, "sol", self.p, "old")
            self.s.bind(self.r, "sol", "old-session", "other-model")
            self.s.sql.execute("UPDATE host_bindings SET last_seen=7 WHERE native='old-session'")
            self.s.profiles.removed_binding(
                self.r, "sol", "old-session", "other-model", self.h.f.workspace(self.r, "sol")
            )
            self.s.profiles.set_location(self.r, "sol", self.p, "", reset=True)
            self.s.bind(self.r, "sol", "current", "gpt-6.2-sol")
            self.s.bind(self.r, "carbon", "google")
            self.s.bind(self.r, "scribe", "scribe-session")
        _, batch = await self.api("POST", self.room + "/workspaces/verify", {})
        self.assertEqual(sorted(starts), ["google", "openai"])
        self.assertEqual(len(queries), 2)
        self.assertEqual(len(batch["items"]), 4)
        path = self.room + "/members/sol"
        tag = (await self.api("GET", path + "/workspace"))[1]["etag"]
        endpoint = path + "/past-sessions/old-session/restore"
        self.assertEqual((await self.api("POST", endpoint, {}))[0], 428)
        locations["old-session"] = str(repo)
        self.assertEqual((await self.api("POST", endpoint, {}, headers={"If-Match": tag}))[0], 409)
        self.assertEqual(self.s.binding(self.r, "sol")["native"], "current")
        locations["old-session"] = str(sub)
        status, r = await self.api("POST", endpoint, {}, headers={"If-Match": tag})
        self.assertEqual(status, 200, r)
        self.assertEqual((r["nativeSessionId"], Path(r["configuredCwd"])), ("old-session", sub))
        self.assertEqual(self.s.binding(self.r, "sol")["last_seen"], 7)
        self.assertEqual(
            (await self.api("GET", path + "/past-sessions"))[1]["items"][0]["sessionId"], "current"
        )
