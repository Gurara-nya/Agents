import tempfile
import unittest
from pathlib import Path

from aiohttp import ClientSession
from room_server.http_api import create_default_server
from room_server.native_progress import acp_tool, codex_progress, codex_tool
from room_server.patches import codex_patch, parse_patch


class PatchFormats(unittest.TestCase):
    def test_native_types_raw_content_rename_and_git_quoted_paths(self):
        data = [
            {"path": "a/中文 源.txt", "kind": {"type": "add"}, "diff": "+++ value\n@@ input\n"},
            {"path": "old.txt", "kind": {"type": "delete"}, "diff": "--- old\n"},
            {
                "path": "move x",
                "kind": {"type": "update", "move_path": "move y"},
                "diff": "@@ -1 +1 @@\n-old\n+new",
            },
        ]
        text = codex_patch(data)
        rows = parse_patch(text)
        self.assertEqual(
            [(r["path"], r["kind"], r["additions"], r["deletions"]) for r in rows],
            [("a/中文 源.txt", "add", 2, 0), ("old.txt", "delete", 0, 1), ("move y", "rename", 1, 1)],
        )
        self.assertEqual(rows[-1]["oldPath"], "move x")
        self.assertIn("+++ value", text[rows[0]["offset"] : rows[0]["offset"] + rows[0]["length"]])
        quoted = (
            r'diff --git "a/\344\270\255.txt" "b/\344\270\255.txt"'
            + "\nBinary files a/old and b/new differ\n"
        )
        binary = parse_patch(quoted)[0]
        self.assertEqual(binary["path"], "中.txt")
        self.assertTrue(binary["binary"])
        self.assertIsNone(binary["additions"])
        self.assertFalse(parse_patch("--- a/x\n+++ b/x\n@@ -2,5 +2,5 @@\n-one\n+two")[0]["statsComplete"])
        tricky = "--- a/f\n+++ b/f\n@@ -1 +1 @@\n--- removed content\n+++ added content\n"
        self.assertEqual([(r["additions"], r["deletions"]) for r in parse_patch(tricky)], [(1, 1)])

    def test_public_native_action_allowlist_and_gemini_delete(self):
        item = {
            "id": "cmd",
            "type": "commandExecution",
            "command": "read file.txt",
            "status": "completed",
            "exitCode": 0,
            "commandActions": [
                {"type": "read", "path": "file.txt", "name": "file", "privateFrame": "never expose"}
            ],
        }
        tool = codex_tool(item, True)
        self.assertEqual(tool["attributes"]["paths"], ["file.txt"])
        self.assertEqual(tool["attributes"]["command"], "read file.txt")
        self.assertNotIn("privateFrame", str(tool))
        event = codex_progress(
            "thread/tokenUsage/updated",
            {
                "tokenUsage": {
                    "modelContextWindow": 3000,
                    "last": {"outputTokens": 9, "reasoningOutputTokens": 4},
                }
            },
        )
        self.assertEqual(event[0]["attributes"]["modelContextWindow"], 3000)
        known = {}
        _, before = acp_tool(
            {
                "toolCallId": "d",
                "kind": "delete",
                "status": "pending",
                "locations": [{"path": "foo"}],
                "content": [{"type": "diff", "path": "foo", "oldText": "abc\n", "newText": ""}],
            },
            known,
        )
        self.assertIsNone(before)
        tool, patch = acp_tool({"toolCallId": "d", "status": "completed"}, known)
        self.assertEqual(tool["attributes"]["paths"], ["foo"])
        self.assertEqual(parse_patch(patch)[0]["kind"], "delete")


class FlowIntegration(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.root = Path(t.name)
        self.h = create_default_server(self.root / "state/db", port=0, native_projects=False)
        self.addCleanup(self.h.db.close)
        self.base = f"http://127.0.0.1:{await self.h.start()}/api/v1/"
        self.addAsyncCleanup(self.h.stop)
        await self.h.q.recovery
        self.h.q.recovering = True
        self.http = ClientSession()
        self.addAsyncCleanup(self.http.close)
        async with self.http.post(self.base + "pair", json={"code": self.h.pair_code}) as r:
            self.http.headers["Authorization"] = "Bearer " + (await r.json())["deviceToken"]
        _, project = await self.api("POST", "projects/init", {"path": str(self.root / "repo")})
        _, room = await self.api(
            "POST",
            f"projects/{project['project']['id']}/rooms",
            {"name": "flow", "memberIds": ["astra", "sol"]},
        )
        self.room = room["id"]
        self.addr = "rooms/" + self.room
        self.s = self.h.s
        self.trace = self.h.q.trace

    async def api(self, method, path, body=None, params=None):
        async with self.http.request(method, self.base + path, json=body, params=params) as r:
            return r.status, await r.json() if r.status != 204 else None

    async def test_file_rollup_respects_recorded_workspace_path_flavor(self):
        for root, count in [("/home/projects/Book", 3), (r"C:\projects\Book", 1)]:
            key = f"case{count}"
            with self.s.transaction():
                self.s.post(self.room, "sol", "", mid=key, process_key=key, state="streaming")
                workspace = {"projectRoot": root, "configuredCwd": root}
                self.trace.begin(self.room, key, "sol", "message", key, self.h.q.member(self.room, "sol"), workspace)
            row = {"id": 19, "room": self.room, "reply": key, "member": "sol"}
            paths = ["Readme.md", "README.md", root.lower() + "/README.md"]
            for i, path in enumerate(paths):
                patch = codex_patch([{"path": path, "kind": "add", "diff": f"body-{i}\n"}])
                await self.h.q.update(row, "filePatch", {"id": str(i), "text": patch, "fileCount": 1})
            result = self.trace.files.evidence(self.room, key)
            self.assertEqual(result["changedCount"], count)
            self.assertEqual(len({item["id"] for item in result["items"]}), count)
            if count == 3:
                self.assertEqual({item["path"] for item in result["items"]}, set(paths))

    async def test_file_rollup_recent_usage_replacement_and_source(self):
        rid = self.room
        key = "response"
        addr = self.addr + "/turns/" + key + "/process"
        with self.s.transaction():
            self.s.post(rid, "user", "请检查这三个文件", mid="root")
            self.s.post(rid, "sol", "", mid=key, reply_to="root", process_key=key, state="streaming")
            self.s.change(rid, key, artifactIds=["previous"])
            self.trace.begin(
                rid,
                key,
                "sol",
                "message",
                "root",
                self.h.q.member(rid, "sol"),
                self.h.f.workspace(rid, "sol"),
            )
        row = {"id": 19, "room": rid, "reply": key, "member": "sol"}
        tool = codex_tool(
            {
                "type": "commandExecution",
                "id": "read",
                "status": "completed",
                "command": "display notes",
                "commandActions": [{"type": "read", "path": "README.md"}],
            },
            True,
        )
        await self.h.q.update(row, "tool", tool)
        x = codex_patch([{"path": "src/中.py", "kind": {"type": "add"}, "diff": "one\n"}])
        y = codex_patch([{"path": "two.txt", "kind": {"type": "add"}, "diff": "hello\nworld\n"}])
        proposed = codex_progress(
            "item/fileChange/patchUpdated",
            {
                "itemId": "proposal",
                "changes": [{"path": "never.txt", "kind": {"type": "add"}, "diff": "pending"}],
            },
        )[0]
        await self.h.q.update(row, "process", proposed)
        for native, patch in (("a", x), ("a", x), ("b", y)):
            await self.h.q.update(row, "filePatch", {"id": native, "text": patch, "fileCount": 1})
        page = (await self.api("GET", addr + "/files"))[1]
        self.assertEqual((page["changedCount"], page["readCount"], page["proposedCount"]), (2, 1, 1))
        files = {f["path"]: f for f in page["items"]}
        self.assertEqual(files["src/中.py"]["additions"], 1)
        self.assertFalse(files["never.txt"]["changed"])
        fid = files["two.txt"]["id"]
        detail = (await self.api("GET", addr + "/files/" + fid, params={"offset": 0, "limit": 3}))[1]
        self.assertEqual(detail["nextOffset"], 3)
        last = (await self.api("GET", addr + "/files/" + fid, params={"offset": 3}))[1]
        self.assertEqual(detail["text"] + last["text"], y)
        self.assertEqual(self.s.message(rid, key)["artifactIds"], ["previous", "patch_" + key])
        await self.h.q.update(row, "diff", x)
        self.assertEqual((await self.api("GET", addr + "/files"))[1]["changedCount"], 1)
        await self.h.q.update(row, "filePatch", {"id": "c", "text": y, "fileCount": 1})
        self.assertEqual((await self.api("GET", addr + "/files"))[1]["changedCount"], 2)
        await self.h.q.update(row, "diff", "")
        self.assertEqual((await self.api("GET", addr + "/files"))[1]["changedCount"], 0)
        await self.h.q.update(
            row,
            "process",
            codex_progress(
                "thread/tokenUsage/updated",
                {
                    "tokenUsage": {
                        "last": {"outputTokens": 7, "reasoningOutputTokens": 3},
                        "modelContextWindow": 1000,
                    }
                },
            )[0],
        )
        with self.s.transaction():
            for s in ("hello🚀", "自"):
                self.trace.step(rid, key, "tools", "tool", "log", "输出", "running", text=s, append=True)
            self.trace._flush(rid, key)
        panel = (await self.api("GET", addr))[1]
        card = self.s.message(rid, key)["processRef"]["summary"]
        self.assertEqual(panel["summary"], card)
        self.assertEqual(panel["sourceMessage"]["id"], "root")
        self.assertEqual((card["usage"]["outputTokens"], card["usage"]["modelContextWindow"]), (7, 1000))
        self.assertLessEqual(len(card["recentSteps"]), 4)
        steps = (await self.api("GET", addr + "/steps", params={"fileFormat": "structured"}))[1]["items"]
        self.assertTrue(any(isinstance(t["attributes"].get("files"), list) for t in steps))
        k = self.trace.step_id(rid, key, "tool", "log")
        path = addr + "/steps/" + k
        first = (await self.api("GET", path, params={"limit": 6}))[1]
        self.assertEqual(first["text"], "hello🚀")
        self.assertEqual(
            (
                await self.api(
                    "GET",
                    path,
                    params={"offset": first["endOffset"], "generation": first["textGeneration"]},
                )
            )[1]["text"],
            "自",
        )
        with self.s.transaction():
            self.trace.step(rid, key, "tools", "tool", "log", "输出", "done", text="changed")
        self.assertEqual(
            (await self.api("GET", path, params={"generation": first["textGeneration"]}))[0], 409
        )

    async def test_repeated_hops_use_real_delivery_ids_and_page_stably(self):
        root = "start"
        await self.api(
            "POST",
            self.addr + "/messages",
            {
                "clientMessageId": root,
                "body": "开始",
                "mode": "discuss",
                "recipients": ["astra", "sol"],
                "relay": {"handoffLimit": 4},
            },
        )
        task = self.s.obj("task", self.room, "current")
        addr = self.addr + "/rounds/" + root + "/flow"
        original = (await self.api("GET", addr))[1]
        self.assertTrue(any(n["kind"] == "delivery" for n in original["nodes"]))
        self.assertEqual(self.s.message(self.room, root)["meta"]["mode"], "discuss")
        source = root
        with self.s.transaction():
            for n, member in enumerate(("astra", "sol", "astra", "sol"), 1):
                row = self.s.sql.execute(
                    "SELECT * FROM host_work WHERE room=? AND source=? AND member=?",
                    (self.room, source, member),
                ).fetchone()
                key = row["reply"]
                self.s.post(self.room, member, "result", mid=key, reply_to=source, process_key=key)
                target = "user" if n == 4 else ("sol" if member == "astra" else "astra")
                task["chain"].append(
                    {"at": "test", "from": member, "to": target, "messageId": key, "fromTurnKey": key}
                )
                if target != "user":
                    self.s.enqueue(self.room, key, target, task["id"])
                source = key
            task["status"] = "awaitingUser"
            self.s.save("task", self.room, "current", task, "task.updated")
        graph = (await self.api("GET", addr))[1]
        hops = [e for e in graph["edges"] if e["handoff"]]
        self.assertEqual([e["handoff"]["n"] for e in hops], [1, 2, 3, 4])
        self.assertNotEqual(hops[0]["target"], hops[2]["target"])
        self.assertEqual(hops[-1]["kind"], "return")
        for e in hops[:-1]:
            self.assertEqual(e["target"], "msg:" + e["handoff"]["toMessageId"])
        paged = {}
        after = None
        while True:
            params = {"limit": 2}
            if after:
                params["after"] = after
            block = (await self.api("GET", addr, params=params))[1]
            paged.update((e["id"], e) for e in block["edges"])
            after = block["nextAfter"]
            if not after:
                break
        self.assertEqual(paged, {e["id"]: e for e in graph["edges"]})
