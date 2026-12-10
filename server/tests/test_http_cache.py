import gzip
import json
import tempfile
import unittest
from pathlib import Path

from aiohttp import ClientSession
from room_server.http_api import create_default_server
from room_server.http_cache import CONTENT_HASH, CURSOR, IF_CONTENT_HASH


class HttpCache(unittest.IsolatedAsyncioTestCase):
    """Remote clients: gzip, 304 for unchanged bodies, slim chat payloads, one-trip bootstrap."""

    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.h = create_default_server(self.root / "data/rooms.db", port=0, native_projects=False)
        self.addCleanup(self.h.db.close)
        self.base = f"http://127.0.0.1:{await self.h.start()}/api/v1/"
        self.addAsyncCleanup(self.h.stop)
        await self.h.q.recovery
        self.h.q.recovering = True
        self.http = ClientSession(auto_decompress=False)
        self.addAsyncCleanup(self.http.close)
        async with self.http.post(self.base + "pair", json={"code": self.h.pair_code}) as res:
            self.auth = {"Authorization": "Bearer " + json.loads(await res.read())["deviceToken"]}
        status, project = await self.call("POST", "projects/init", {"path": str(self.root / "repo")})
        self.p = project["project"]["id"]
        self.r = (await self.call("POST", f"projects/{self.p}/rooms", {"name": "Cache", "memberIds": ["sol"]}))[1]["id"]
        self.other = (await self.call("POST", f"projects/{self.p}/rooms", {"name": "Other", "memberIds": ["sol"]}))[1][
            "id"
        ]

    async def raw(self, method, path, body=None, headers=None):
        async with self.http.request(
            method, self.base + path, json=body, headers={**self.auth, "Accept-Encoding": "gzip", **(headers or {})}
        ) as res:
            return res, await res.read()

    async def call(self, method, path, body=None, headers=None):
        res, data = await self.raw(method, path, body, headers)
        if res.headers.get("Content-Encoding") == "gzip":
            data = gzip.decompress(data)
        return res.status, json.loads(data) if data else None

    def fill(self, room, n=12):
        for i in range(n):
            self.h.s.post(room, "sol", f"第 {i} 条回复：" + "内容" * 60)

    async def test_large_json_is_gzipped_and_small_or_unwanted_is_not(self):
        self.fill(self.r)
        res, data = await self.raw("GET", f"rooms/{self.r}?limit=80")
        self.assertEqual(res.status, 200)
        self.assertEqual(res.headers.get("Content-Encoding"), "gzip")
        snapshot = json.loads(gzip.decompress(data))
        self.assertEqual(len(snapshot["messages"]), 12)
        self.assertLess(len(data), len(gzip.decompress(data)) / 3)

        res, data = await self.raw("GET", f"rooms/{self.r}?limit=80", headers={"Accept-Encoding": "identity"})
        self.assertNotIn("Content-Encoding", res.headers)
        self.assertEqual(json.loads(data)["messages"], snapshot["messages"])

        res, _ = await self.raw("GET", "device")
        self.assertNotIn("Content-Encoding", res.headers)

    async def test_unchanged_room_answers_304_even_when_other_rooms_move_the_cursor(self):
        self.fill(self.r, 3)
        res, data = await self.raw("GET", f"rooms/{self.r}?limit=80")
        digest, cursor = res.headers[CONTENT_HASH], int(res.headers[CURSOR])
        self.assertEqual(json.loads(gzip.decompress(data))["cursor"], cursor)

        self.fill(self.other, 2)  # events elsewhere: the global cursor moves, this room does not change
        res, data = await self.raw("GET", f"rooms/{self.r}?limit=80", headers={IF_CONTENT_HASH: digest})
        self.assertEqual(res.status, 304)
        self.assertEqual(data, b"")
        self.assertEqual(res.headers[CONTENT_HASH], digest)
        self.assertGreater(int(res.headers[CURSOR]), cursor)

        self.h.s.post(self.r, "sol", "新的一条")
        res, data = await self.raw("GET", f"rooms/{self.r}?limit=80", headers={IF_CONTENT_HASH: digest})
        self.assertEqual(res.status, 200)
        self.assertNotEqual(res.headers[CONTENT_HASH], digest)
        self.assertEqual(json.loads(gzip.decompress(data))["messages"][-1]["body"], "新的一条")

    async def test_plain_get_bodies_revalidate_too(self):
        status, _ = await self.call("GET", "members")
        res, _ = await self.raw("GET", "members")
        digest = res.headers[CONTENT_HASH]
        res, data = await self.raw("GET", "members", headers={IF_CONTENT_HASH: digest})
        self.assertEqual((res.status, data), (304, b""))
        res, _ = await self.raw("GET", "members", headers={IF_CONTENT_HASH: "stale"})
        self.assertEqual(res.status, 200)

    async def test_chat_payloads_leave_out_tool_calls_of_messages_with_a_process(self):
        with_process = self.h.s.post(self.r, "sol", "做完了", process_key="reply_slim")
        legacy = self.h.s.post(self.r, "sol", "旧消息")
        tools = [{"id": "t1", "kind": "other", "title": "workspace_get", "status": "done", "detail": "x" * 4000}]
        for mid in (with_process["id"], legacy["id"]):
            self.h.s.sql.execute(
                "UPDATE host_messages SET payload=json_set(payload,'$.toolCalls',json(?)) WHERE id=?",
                (json.dumps(tools), mid),
            )
        _, snap = await self.call("GET", f"rooms/{self.r}?limit=80")
        by_id = {m["id"]: m for m in snap["messages"]}
        self.assertNotIn("toolCalls", by_id[with_process["id"]])
        self.assertIn("processRef", by_id[with_process["id"]])
        self.assertEqual(by_id[legacy["id"]]["toolCalls"], tools)
        _, page = await self.call("GET", f"rooms/{self.r}/messages?limit=10")
        self.assertNotIn("toolCalls", {m["id"]: m for m in page["items"]}[with_process["id"]])
        _, one = await self.call("GET", f"rooms/{self.r}/messages/{with_process['id']}")
        self.assertNotIn("toolCalls", one)
        _, one = await self.call("GET", f"rooms/{self.r}/messages/{legacy['id']}")
        self.assertEqual(one["toolCalls"], tools)

    async def test_bootstrap_carries_host_and_capabilities(self):
        status, boot = await self.call("GET", "bootstrap")
        self.assertEqual(status, 200)
        self.assertEqual(boot["host"]["protocol"], 1)
        self.assertIn("http.contentHash", boot["capabilities"]["features"])
        self.assertIn("bootstrap.capabilities", boot["capabilities"]["features"])
        self.assertTrue(any(r["id"] == self.r for p in boot["projects"] for r in p["rooms"]))
        self.assertNotIn("updates", boot)
        # 连着转发服务器时，客户端去那里检查更新（同一张证书）。
        fp = ":".join(["AB"] * 32)
        self.h.relay.cfg = {**self.h.relay.cfg, "enabled": True, "server": "203.0.113.8", "port": 18900, "fingerprint": fp}
        _, boot = await self.call("GET", "bootstrap")
        self.assertEqual(boot["updates"], {"server": "203.0.113.8", "port": 18900, "fingerprint": fp})


if __name__ == "__main__":
    unittest.main()


class HttpCacheHelpers(unittest.TestCase):
    def test_cursor_only_and_plain_results(self):
        from aiohttp.test_utils import make_mocked_request
        from room_server.http_cache import json_result, slim_message

        get = make_mocked_request("GET", "/api/v1/bootstrap")
        only = json_result(get, {"cursor": 7})
        self.assertEqual(json.loads(only.body), {"cursor": 7})
        self.assertEqual(only.headers[CURSOR], "7")
        full = json_result(get, {"cursor": 8, "items": [1, 2]})
        self.assertEqual(json.loads(full.body), {"cursor": 8, "items": [1, 2]})
        self.assertEqual(full.headers[CONTENT_HASH], json_result(get, {"cursor": 99, "items": [1, 2]}).headers[CONTENT_HASH])
        post = json_result(make_mocked_request("POST", "/api/v1/bootstrap"), {"cursor": 8})
        self.assertNotIn(CURSOR, post.headers)
        self.assertNotIn(CONTENT_HASH, json_result(get, {"cursor": True}).headers)
        self.assertEqual(slim_message("x"), "x")
        self.assertEqual(slim_message({"toolCalls": [1]}), {"toolCalls": [1]})
