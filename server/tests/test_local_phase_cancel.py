import asyncio
import json
import os
import sqlite3
import subprocess
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from aiohttp import ClientSession
from aiohttp.test_utils import make_mocked_request
from room_server.file_api import is_local_client, launch_explorer
from room_server.http_api import create_default_server
from room_server.native_progress import acp_tool, codex_progress, codex_tool
from room_server.tool_activity import PHASE_CODES, clean, safe_text


class LocalityAndTools(unittest.TestCase):
    def test_loopback_requires_both_peer_and_authority_and_no_forwarding(self):
        def request(remote, host, extra=None):
            return make_mocked_request("GET", "/", headers={"Host": host, **(extra or {})}).clone(
                remote=remote
            )

        self.assertFalse(is_local_client(None))
        for peer, host in (
            ("127.0.0.1", "localhost:18820"),
            ("::1", "[::1]:18820"),
            ("127.0.0.1", "127.0.0.1"),
            ("::1", "LOCALHOST"),
        ):
            self.assertTrue(is_local_client(request(peer, host)), (peer, host))
        for peer, host in (
            ("192.0.2.5", "localhost"),
            ("::ffff:127.0.0.1", "127.0.0.1"),
            ("127.0.0.1", "bridge.example"),
            ("127.0.0.1", "user@localhost"),
            ("127.0.0.1", "localhost.example"),
            ("::1", "[::1]:invalid"),
        ):
            self.assertFalse(is_local_client(request(peer, host)), (peer, host))
        for header in (
            "x-forwarded-for",
            "X-Real-IP",
            "Forwarded",
            "CF-Connecting-IP",
            "Via",
            "X-Forwarded-Host",
        ):
            self.assertFalse(is_local_client(request("127.0.0.1", "localhost", {header: ""})), header)
        self.assertFalse(
            is_local_client(make_mocked_request("GET", "/", headers={}).clone(remote="127.0.0.1"))
        )

    def test_redaction_is_idempotent_and_hides_clipped_quoted_values(self):
        for text in (
            "Authorization: Bearer sensitive-value",
            "Cookie: session=sensitive-value; csrf=sensitive-value",
            'password="sensitive-value two parts"',
            '{"apiKey":"sensitive-value","ok":true}',
            "token=sensitive-value",
            "GITHUB_TOKEN=sensitive-value",
        ):
            masked = clean(text)
            self.assertNotIn("sensitive-value", masked)
            self.assertEqual(clean(masked), masked)
        self.assertNotIn("sensitive-value", safe_text('password="' + "sensitive-value " * 1000, 160))
        self.assertEqual(clean("inputTokens=120, outputTokens=90"), "inputTokens=120, outputTokens=90")

    @unittest.skipUnless(os.name == "nt", "Windows Explorer arguments")
    def test_launcher_uses_detached_argument_vector(self):
        with tempfile.TemporaryDirectory() as t, patch("room_server.file_api.subprocess.Popen") as popen:
            directory = Path(t)
            file = directory / "含 空格,1.txt"
            file.touch()
            launch_explorer(file)
            launch_explorer(directory)
            self.assertEqual(popen.call_args_list[0].args[0], ["explorer.exe", "/select," + str(file)])
            self.assertEqual(popen.call_args_list[1].args[0], ["explorer.exe", str(directory)])
            for call in popen.call_args_list:
                self.assertTrue(Path(call.kwargs["executable"]).is_absolute())
                self.assertTrue(call.kwargs["creationflags"] & subprocess.DETACHED_PROCESS)

    def test_native_arguments_results_redacted_bounded_and_only_public_blocks(self):
        args = {
            "query": "find public",
            "nested": {"apiKey": "secret with spaces", "cookie": "sensitive-cookie"},
            "authorization": "Basic hidden-auth",
            "privateFrame": "hidden-frame",
        }
        blocks = [
            {"type": "text", "text": json.dumps({"text": "public output", "password": "hidden report"})},
            {"type": "image", "data": "hidden-image"},
        ]
        for native in (
            {"type": "mcpToolCall", "server": "external", "tool": "lookup", "result": {"content": blocks}},
            {
                "type": "dynamicToolCall",
                "namespace": "roundtable",
                "tool": "board_set_focus",
                "success": True,
                "contentItems": [
                    {"type": "inputText", "text": blocks[0]["text"]},
                    {"type": "inputImage", "imageUrl": "hidden-image"},
                ],
            },
        ):
            with self.subTest(native=native["type"]):
                item = dict(id="tool", arguments=args, **native)
                tool = codex_tool(item, True)
                self.assertEqual(tool["attributes"]["toolKind"], "mcp")
                self.assertEqual(
                    json.loads(tool["attributes"]["arguments"])["nested"]["apiKey"], "[redacted]"
                )
                self.assertIn("find public", tool["attributes"]["inputSummary"])
                self.assertIn("public output", tool["detail"])
                for secret in (
                    "secret with spaces",
                    "sensitive-cookie",
                    "hidden-auth",
                    "hidden-frame",
                    "hidden report",
                    "hidden-image",
                ):
                    self.assertNotIn(secret, str(tool))
                if native["type"] == "dynamicToolCall":
                    observed = codex_progress("item/completed", {"item": item})[0]
                    self.assertEqual(
                        (observed["attributes"]["tool"], observed["state"]), ("board_set_focus", "done")
                    )
        big = codex_tool(
            {
                "type": "mcpToolCall",
                "id": "t",
                "server": "x",
                "tool": "test",
                "arguments": {"query": "q" * 9000},
                "result": {"content": [{"type": "text", "text": "x" * 100000}]},
            },
            True,
        )
        self.assertLessEqual(len(big["attributes"]["arguments"]), 4096)
        self.assertLessEqual(len(big["detail"]), 65536)
        known = {}
        a, _ = acp_tool(
            {
                "toolCallId": "ac",
                "name": "mcp__roundtable__minutes_append",
                "kind": "other",
                "rawInput": {
                    "query": "public",
                    "pattern": "*.md",
                    "title": "写纪要",
                    "status": "doing",
                    "to": ["carbon"],
                    "path": "src",
                    "command": "do work",
                    "password": "two words",
                    "unknownPayload": "hidden-frame",
                },
            },
            known,
        )
        self.assertEqual((a["kind"], a["attributes"]["targetMemberIds"]), ("mcp", ["carbon"]))
        a, _ = acp_tool(
            {
                "toolCallId": "ac",
                "status": "completed",
                "content": [{"type": "content", "content": {"type": "text", "text": "display"}}],
                "rawOutput": {
                    "text": "more",
                    "stdout": "stdout",
                    "stderr": "stderr",
                    "message": "token=hidden-value",
                    "output": "output",
                    "reasoning": "hidden-frame",
                },
            },
            known,
        )
        self.assertTrue(all(x in a["detail"] for x in ("display", "more", "stdout", "stderr", "output")))
        self.assertTrue(
            all(
                x in a["attributes"]["arguments"]
                for x in ("query", "pattern", "title", "status", "path", "command")
            )
        )
        self.assertFalse(any(x in str(a) for x in ("hidden-frame", "two words", "hidden-value")))
        a, _ = acp_tool({"toolCallId": "s", "rawOutput": "plain stdout"}, known)
        self.assertEqual(a["detail"], "plain stdout")
        self.assertEqual(
            codex_progress("item/reasoning/textDelta", {"itemId": "hidden", "delta": "private"}), []
        )


class BackendIncrements(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.launch = Mock()
        self.h = create_default_server(
            self.base / "state" / "rooms.sqlite3",
            port=0,
            native_projects=False,
            reveal_launcher=self.launch,
        )
        self.addCleanup(self.h.db.close)
        self.s = self.h.s
        self.q = self.h.q
        self.tr = self.q.trace
        self.url = f"http://127.0.0.1:{await self.h.start()}"
        self.addAsyncCleanup(self.h.stop)
        await self.q.recovery
        self.q.recovering = True
        self.q.wake_scribe = lambda _: None
        self.http = ClientSession()
        self.addAsyncCleanup(self.http.close)
        async with self.http.post(self.url + "/api/v1/pair", json={"code": self.h.pair_code}) as resp:
            self.token = (await resp.json())["deviceToken"]
        self.http.headers["Authorization"] = "Bearer " + self.token
        self.p = (await self.api("POST", "projects/init", {"path": str(self.base / "repo")}))[1]["project"][
            "id"
        ]
        self.r = (
            await self.api(
                "POST",
                f"projects/{self.p}/rooms",
                {"name": "测试", "memberIds": ["sol", "astra", "carbon"]},
            )
        )[1]["id"]
        self.room = "rooms/" + self.r
        self.q.f.native.enabled = False

    async def api(self, verb, path, body=None, headers=None):
        async with self.http.request(
            verb, self.url + "/api/v1/" + path, json=body, headers=headers
        ) as resp:
            return resp.status, await resp.json() if resp.status != 204 else None

    async def test_reveal_and_capabilities_from_device_routes(self):
        root = self.base / "repo"
        directory = root / "资料"
        directory.mkdir()
        file = directory / "one, 2.md"
        file.write_text("text")
        rel = file.relative_to(root).as_posix()
        endpoint = f"projects/{self.p}/files/reveal"
        self.assertFalse(self.h.files.capabilities()["localClient"])
        _, caps = await self.api("GET", "capabilities")
        self.assertTrue(caps["localClient"])
        self.assertTrue({"files.revealLocal", "turns.phase", "turns.cancelQueued"} <= set(caps["features"]))
        for target, absolute in ((rel, file), ("资料", directory)):
            status, result = await self.api("POST", endpoint, {"path": target})
            self.assertEqual(
                (status, result), (200, {"revealed": True, "path": target, "absolutePath": str(absolute)})
            )
            self.launch.assert_called_with(absolute)
        for name, kind, path in (
            ("f", "file", rel),
            ("p", "patch", rel),
            ("t", "tests", rel),
            ("text", "patch", None),
            ("gone", "file", "missing"),
            ("dir", "tests", "资料"),
            ("unsafe", "patch", "../escape"),
        ):
            with self.s.transaction():
                self.s.save(
                    "artifact",
                    self.r,
                    name,
                    {
                        "id": name,
                        "kind": kind,
                        "projectId": self.p,
                        "path": path,
                        **({"attachmentId": "immutable-snapshot"} if name == "f" else {}),
                    },
                )
            ep = self.room + "/artifacts/" + name + "/reveal"
            status, result = await self.api("POST", ep, {})
            if name in ("f", "p", "t"):
                self.assertEqual((status, result["path"], result["absolutePath"]), (200, rel, str(file)))
                self.launch.assert_called_with(file)
            else:
                self.assertEqual(
                    (status, result["code"], result["error"]),
                    (409, "no_local_file", "此产物没有对应的本地项目文件"),
                )
        count = self.launch.call_count
        status, e = await self.api("POST", endpoint, {"path": "missing"})
        self.assertEqual((status, e["code"]), (404, "file_not_found"))
        for invalid in ("../escape", ".git/config", str(file)):
            self.assertIn((await self.api("POST", endpoint, {"path": invalid}))[0], (400, 403))
        targets = ((endpoint, {"path": rel}), (self.room + "/artifacts/f/reveal", {}))
        self.h.allowed_hosts.add("bridge.example")
        for headers in (
            {"Host": "bridge.example"},
            {"Via": "internal"},
            {"CF-Connecting-IP": "127.0.0.1"},
            {"X-Real-IP": "::1"},
            {"Forwarded": "for=127.0.0.1"},
            {"X-Forwarded-For": ""},
        ):
            self.assertFalse((await self.api("GET", "capabilities", headers=headers))[1]["localClient"])
            for ep, payload in targets:
                status, e = await self.api("POST", ep, payload, headers)
                self.assertEqual(
                    (status, e["code"], e["error"]), (403, "local_only", "仅本机连接支持打开文件所在位置")
                )
        for ep, _ in targets:
            req = make_mocked_request(
                "POST",
                "/api/v1/" + ep,
                headers={"Host": "localhost", "Authorization": "Bearer " + self.token},
            ).clone(remote="192.0.2.5")
            resp = await self.h.handle(req)
            self.assertEqual((resp.status, json.loads(resp.body)["code"]), (403, "local_only"))
        self.assertEqual(self.launch.call_count, count)

    async def test_reveal_never_returns_success_for_a_failed_launcher_or_unknown_artifact(self):
        ref = self.base / "repo" / "result.md"
        ref.touch()
        self.launch.side_effect = OSError("unavailable explorer")
        status, error = await self.api("POST", f"projects/{self.p}/files/reveal", {"path": "result.md"})
        self.assertEqual((status, error["code"]), (502, "reveal_failed"))
        self.launch.assert_called_once_with(ref)
        endpoint = self.room + "/artifacts/unknown/reveal"
        self.assertEqual((await self.api("POST", endpoint, {}))[0], 404)
        self.assertEqual((await self.api("POST", endpoint, {}, {"Via": "relay"}))[1]["code"], "local_only")
        self.assertEqual(self.launch.call_count, 1)

    def turn(self, root="origin", source="incoming", reply="reply", to=()):
        with self.s.transaction():
            self.s.post(self.r, "user", "公开根", mid=root)
            self.s.post(self.r, "astra", "安排工作", mid=source, reply_to=root)
            self.s.enqueue(self.r, source, "sol")
            self.s.sql.execute(
                "UPDATE host_work SET reply=?,state='working' WHERE room=? AND source=?",
                (reply, self.r, source),
            )
            row = self.s.sql.execute(
                "SELECT * FROM host_work WHERE room=? AND reply=?", (self.r, reply)
            ).fetchone()
            self.s.post(
                self.r, "sol", "", to, mid=reply, reply_to=source, process_key=reply, state="streaming"
            )
            self.tr.begin(
                self.r,
                reply,
                "sol",
                "message",
                source,
                self.q.member(self.r, "sol"),
                self.h.f.workspace(self.r, "sol"),
            )
        return row

    async def test_preview_mapping_uses_historical_assigned_project_and_checks_disk_on_each_read(self):
        directory = self.base / "other"
        project = (await self.api("POST", "projects/init", {"path": str(directory)}))[1]["project"]["id"]
        sub = directory / "module"
        sub.mkdir()
        with self.s.transaction():
            self.s.profiles.set_location(self.r, "sol", project, "module")
        self.turn()
        f = sub / "报告.md"
        f.write_text("hi", encoding="utf8")
        with self.s.transaction():
            self.tr.step(
                self.r,
                "reply",
                "tools",
                "tool",
                "read",
                "read",
                "done",
                attributes={
                    "toolKind": "read",
                    "paths": ["报告.md", str(f), str(self.base / "outside.txt"), ".git/config"],
                },
            )
        path = self.room + "/turns/reply/process/files"
        _, page = await self.api("GET", path)
        files = {i["path"]: i for i in page["items"]}
        item = files["module/报告.md"]
        self.assertEqual(
            (item["projectId"], item["projectPath"], item["exists"]), (project, "module/报告.md", True)
        )
        self.assertEqual(
            (await self.api("POST", f"projects/{project}/files/reveal", {"path": item["projectPath"]}))[0],
            200,
        )
        self.launch.assert_called_once_with(f)
        outside = next(v for k, v in files.items() if k.endswith("outside.txt"))
        self.assertIsNone(outside["projectPath"])
        self.assertFalse(outside["exists"])
        self.assertIsNone(files["module/.git/config"]["projectPath"])
        f.unlink()
        direct = self.tr.files.catalog(self.r, "reply")
        self.assertFalse(next(v["exists"] for v in direct["items"] if v["id"] == item["id"]))
        _, detail = await self.api("GET", path + "/" + item["id"])
        self.assertFalse(detail["file"]["exists"])
        self.assertEqual(detail["file"]["projectPath"], "module/报告.md")
        f.touch()
        self.assertTrue((await self.api("GET", path + "/" + item["id"]))[1]["file"]["exists"])

    async def test_every_phase_priority_and_coherent_event_snapshot(self):
        row = self.turn()
        seen = set()

        def check(code, key="reply"):
            card = self.s.message(self.r, key)["processRef"]["summary"]
            self.assertEqual(card["phase"]["code"], code, card)
            self.assertEqual(card["sourceAuthorId"], "astra")
            self.assertEqual(card["phase"]["fromMemberId"], "astra")
            self.assertEqual(card["targetMemberIds"], card["phase"]["toMemberIds"])
            self.assertLessEqual(len(card["phase"]["detail"]), 160)
            seen.add(code)
            return card

        check("received_task")

        def step(group, kind, key, status, attrs=None, text=None):
            with self.s.transaction():
                self.tr.step(self.r, "reply", group, kind, key, key, status, attributes=attrs, text=text)

        step("progress", "activity", "activity", "running")
        check("thinking")
        await self.q.update(row, "text", "回复起点")
        check("responding")
        for k, code in (
            ("read", "reading_files"),
            ("search", "searching"),
            ("edit", "editing_files"),
            ("delete", "editing_files"),
            ("move", "editing_files"),
            ("execute", "running_command"),
        ):
            step(
                "tools",
                "tool",
                k,
                "running",
                {"toolKind": k, "command": "password=private-secret " + "x" * 300},
            )
            c = check(code)
            self.assertNotIn("private-secret", c["current"]["detail"])
            self.assertLessEqual(len(c["current"]["detail"]), 160)
            step("tools", "tool", k, "done")
        for k, code in (
            ("minutes_append", "writing_minutes"),
            ("board_upsert_item", "updating_board"),
            ("board_set_focus", "updating_board"),
            ("artifact_publish", "publishing_artifact"),
            ("send_message", "handing_off"),
        ):
            step(
                "tools",
                "tool",
                k,
                "running",
                {
                    "server": "roundtable",
                    "tool": k,
                    "toolKind": "mcp",
                    "targetMemberIds": ["carbon"],
                    "inputSummary": "收件人 carbon",
                },
            )
            step("tools", "tool", "foreground", "running", {"toolKind": "execute"})
            c = check(code)
            self.assertEqual((c["current"]["tool"], c["phase"]["target"]), (k, k))
            if k in ("send_message", "minutes_append"):
                self.assertEqual(c["targetMemberIds"], ["carbon"])
            step("approvals", "approval", "approve-" + k, "waiting")
            check("awaiting_approval")
            step("approvals", "approval", "approve-" + k, "done")
            check(code)
            step("tools", "tool", k, "done")
            step("tools", "tool", "foreground", "done")
        with self.s.transaction():
            self.s.change(self.r, "reply", to=["carbon", "user"], body="完成", state="done")
            self.tr.finish(self.r, "reply", "done")
        delivered = check("delivered")
        self.assertEqual(delivered["targetMemberIds"], ["carbon", "user"])
        self.assertEqual(
            (await self.api("GET", self.room + "/turns/reply/process"))[1]["summary"], delivered
        )
        events = [
            e["data"]
            for e in self.h.db.list_events_since(0, 2000)
            if e["type"] == "turn.process.updated" and e["data"]["turnKey"] == "reply"
        ]
        self.assertEqual(events[-1]["summary"], delivered)
        for recent in delivered["recentSteps"]:
            for field in ("kind", "toolKind", "server", "tool", "detail"):
                self.assertIn(field, recent)
            self.assertLessEqual(len(recent["detail"]), 160)
        for state in ("cancelled", "failed", "uncertain", "done"):
            key = "r-" + state
            self.turn("u-" + state, "s-" + state, key)
            with self.s.transaction():
                self.tr.step(self.r, key, "approvals", "approval", "waiting", "审批", "waiting")
                self.tr.finish(self.r, key, state)
            self.assertIsNone(check(state, key)["current"])
        self.assertEqual(seen, set(PHASE_CODES))

    async def test_authenticated_mcp_actions_capture_start_end_ids_and_target(self):
        row = self.turn()
        self.q.active[self.r, "sol"] = row
        self.h.db.register_member_token(token="member-ticket", room_id=self.r, member_id="sol")

        async def call(name, args, failed=False):
            cursor = self.s.cursor()
            async with self.http.post(
                self.url + "/mcp",
                headers={"Authorization": "Bearer member-ticket"},
                json={
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "tools/call",
                    "params": {"name": name, "arguments": args},
                },
            ) as res:
                self.assertEqual(res.status, 200)
                result = (await res.json())["result"]
            self.assertEqual(result["isError"], failed, result)
            events = [
                x["data"]["summary"]
                for x in self.h.db.list_events_since(cursor, 1000)
                if x["type"] == "turn.process.updated"
            ]
            steps = self.tr.steps(self.r, row["reply"], {"group": "progress"})["items"]
            trace = next(
                s
                for s in reversed(steps)
                if s["kind"] == "roundtableAction" and s["attributes"]["tool"] == name
            )
            attrs = trace["attributes"]
            self.assertEqual(
                (attrs["server"], attrs["toolKind"], trace["status"]),
                ("roundtable", "mcp", "failed" if failed else "done"),
            )
            self.assertTrue(attrs["resultSummary"])
            self.assertLessEqual(len(attrs["arguments"]), 4096)
            running = next(c for c in events if c["current"] and c["current"]["tool"] == name)
            self.assertLessEqual(len(running["current"]["detail"]), 160)
            self.assertNotIn("private-credential!", str((events, trace)))
            return result.get("structuredContent", {}), attrs, running

        item, attrs, c = await call(
            "board_upsert_item", {"title": "待办", "status": "doing", "password": "private-credential!"}
        )
        self.assertEqual(c["phase"]["code"], "updating_board")
        board_id = item["item"]["id"]
        self.assertEqual(attrs["boardItemId"], board_id)
        _, attrs, c = await call("board_set_focus", {"focusItemId": board_id})
        self.assertEqual(attrs["boardItemId"], board_id)
        out, attrs, c = await call(
            "minutes_append",
            {"title": "简报", "bullets": ["公开结果"], "to": "carbon", "boardItemId": board_id},
        )
        self.assertEqual(
            (attrs["milestoneId"], attrs["minuteId"]), (out["milestoneId"], out["participantEntry"]["id"])
        )
        self.assertEqual((c["phase"]["code"], c["targetMemberIds"]), ("writing_minutes", ["carbon"]))
        (self.base / "repo" / "result.txt").write_text("ok")
        out, attrs, c = await call(
            "artifact_publish",
            {"kind": "file", "title": "证据", "path": "result.txt", "boardItemId": board_id},
        )
        self.assertEqual((attrs["artifactId"], c["phase"]["code"]), (out["id"], "publishing_artifact"))
        out, attrs, c = await call("send_message", {"body": "请接手", "to": ["carbon"]})
        self.assertEqual(
            (attrs["messageId"], c["phase"]["code"], c["phase"]["toMemberIds"]),
            (out["id"], "handing_off", ["carbon"]),
        )
        await call(
            "board_upsert_item",
            {"title": "无效", "status": "invalid", "password": "private-credential!"},
            failed=True,
        )
        self.q.active.clear()

    async def test_relay_final_phase_uses_next_seat_then_user(self):
        self.s.bind(self.r, "sol", "fixture-sol", "gpt-6.2-sol")
        self.s.bind(self.r, "carbon", "fixture-carbon", "gemini-4-carbon")
        self.s.sql.commit()
        await self.api(
            "POST",
            self.room + "/messages",
            {"clientMessageId": "relay", "mode": "relay", "recipients": ["sol", "carbon"], "body": "交接"},
        )
        source = "relay"
        for who, to, model in (("sol", "carbon", "gpt-6.2-sol"), ("carbon", "user", "gemini-4-carbon")):
            row = self.s.sql.execute(
                "SELECT * FROM host_work WHERE room=? AND source=? AND member=?", (self.r, source, who)
            ).fetchone()
            turn = row["reply"]
            with self.s.transaction():
                self.s.post(self.r, who, "", mid=turn, reply_to=source, process_key=turn, state="streaming")
                self.tr.begin(
                    self.r,
                    turn,
                    who,
                    "message",
                    source,
                    self.q.member(self.r, who),
                    self.h.f.workspace(self.r, who),
                )
            self.assertEqual(self.s.message(self.r, turn)["processRef"]["summary"]["targetMemberIds"], [to])
            await self.q.finish(row, "已完成", 0, model)
            card = self.s.message(self.r, turn)["processRef"]["summary"]
            self.assertEqual((card["phase"]["code"], card["targetMemberIds"]), ("delivered", [to]))
            self.assertEqual(
                (await self.api("GET", self.room + "/turns/" + turn + "/process"))[1]["summary"], card
            )
            source = turn

    async def test_live_mcp_phase_visible_before_the_tool_returns_and_scoped_to_its_server(self):
        row = self.turn()
        self.q.active[self.r, "sol"] = row
        self.h.db.register_member_token(token="semantic-live", room_id=self.r, member_id="sol")
        entered = asyncio.Event()
        release = asyncio.Event()
        original = self.h.board.set_focus

        async def wait_for_release(*args, **kwargs):
            entered.set()
            await release.wait()
            return await original(*args, **kwargs)

        async def invoke():
            return await self.h.mcp.handle_jsonrpc(
                {
                    "jsonrpc": "2.0",
                    "method": "tools/call",
                    "id": 9,
                    "params": {"name": "board_set_focus", "arguments": {"goal": "公开目标"}},
                },
                authorization="Bearer semantic-live",
            )

        with self.s.transaction():
            self.tr.step(
                self.r,
                "reply",
                "tools",
                "tool",
                "external",
                "minutes_append",
                "running",
                attributes={"server": "external", "tool": "minutes_append", "toolKind": "mcp"},
            )
        self.assertNotEqual(
            self.s.message(self.r, "reply")["processRef"]["summary"]["phase"]["code"], "writing_minutes"
        )
        try:
            with patch.object(self.h.board, "set_focus", side_effect=wait_for_release):
                task = asyncio.create_task(invoke())
                try:
                    await asyncio.wait_for(entered.wait(), 3)
                    panel = (await self.api("GET", self.room + "/turns/reply/process"))[1]
                    self.assertEqual(
                        (panel["summary"]["phase"]["code"], panel["summary"]["current"]["tool"]),
                        ("updating_board", "board_set_focus"),
                    )
                    self.assertTrue(
                        any(
                            e["type"] == "turn.process.updated"
                            and e["data"]["summary"]["phase"]["code"] == "updating_board"
                            for e in self.h.db.list_events_since(0, 500)
                        )
                    )
                finally:
                    release.set()
                _, response = await asyncio.wait_for(task, 3)
                self.assertFalse(response["result"]["isError"])
        finally:
            self.q.active.clear()

    async def test_cancel_queued_preserves_an_active_approval_and_missing_turn_key_never_selects_queue(
        self,
    ):
        row = self.turn()
        with self.s.transaction():
            self.s.post(self.r, "user", "稍后执行", mid="separate")
            self.s.enqueue(self.r, "separate", "sol")
        queued = self.s.message(self.r, "separate")["deliveryRecords"]["sol"]["turnKey"]
        endpoint = self.room + "/members/sol/cancel-turn"
        self.assertEqual((await self.api("POST", endpoint, {}))[0], 409)
        self.q.active[self.r, "sol"] = row
        future = asyncio.get_running_loop().create_future()
        self.q.answers["original-approval"] = (self.r, "sol", future)
        with self.s.transaction():
            self.s.save(
                "approval",
                self.r,
                "original-approval",
                {
                    "id": "original-approval",
                    "roomId": self.r,
                    "memberId": "sol",
                    "turnKey": row["reply"],
                    "options": [],
                },
            )
        try:
            _, receipt = await self.api("POST", endpoint, {"turnKey": queued})
            self.assertEqual(receipt["scope"], "queued")
            self.assertFalse(future.done())
            self.assertFalse(self.s.obj("cancel", self.r, str(row["id"]), False))
            _, active = await self.api("POST", endpoint, {})
            self.assertEqual((active["turnKey"], active["scope"]), (row["reply"], "active"))
            self.assertIsNone(future.result())
            self.assertEqual(
                self.s.obj("approval", self.r, "original-approval")["resolvedOptionId"], "expired"
            )
        finally:
            if not future.done():
                future.cancel()
            self.q.answers.clear()
            self.q.active.clear()

    async def test_scribe_phase_and_old_cards_are_hydrated_on_reopen(self):
        row = self.turn()
        await self.h.minutes.append_participant_brief(
            room_id=self.r,
            author_id="astra",
            title="节点",
            bullets=["结果"],
            milestone_id="milestone-1",
            trigger_scribe=False,
        )
        with self.s.transaction():
            self.tr.begin(
                self.r,
                "scribe-1",
                "scribe",
                "milestone",
                "milestone-1",
                self.q.member(self.r, "scribe"),
                self.h.f.workspace(self.r, "scribe"),
            )
            self.tr.started(self.r, "scribe-1", "native")
            self.s.change(self.r, row["reply"], state="done", to=["carbon"])
            self.tr.finish(self.r, row["reply"], "done")
        summary = (await self.api("GET", self.room + "/turns/scribe-1/process"))[1]["summary"]
        self.assertEqual(
            (summary["phase"]["code"], summary["sourceAuthorId"]), ("writing_minutes", "astra")
        )
        copy = self.base / "old.db"
        with closing(sqlite3.connect(copy)) as c:
            self.s.sql.backup(c)
            c.execute(
                """UPDATE host_messages SET payload=json_remove(payload,'$.processRef.summary.phase','$.processRef.summary.sourceAuthorId',
                      '$.processRef.summary.targetMemberIds') WHERE id=?""",
                (row["reply"],),
            )
            c.execute("DELETE FROM host_objects WHERE kind='migration' AND id='turn-controls-v1'")
            c.commit()
        for _ in range(2):
            reopened = create_default_server(copy, native_projects=False, reveal_launcher=self.launch)
            try:
                card = reopened.s.message(self.r, row["reply"])["processRef"]["summary"]
                self.assertEqual(
                    (card["phase"]["code"], card["sourceAuthorId"], card["targetMemberIds"]),
                    ("delivered", "astra", ["carbon"]),
                )
                self.assertEqual(card, reopened.q.trace.get(self.r, row["reply"], "device")["summary"])
            finally:
                reopened.q.trace.close()
                reopened.db.close()

    async def test_cancel_queued_does_not_interrupt_active_or_other_queued_card(self):
        entered = asyncio.Event()
        gate = asyncio.Event()
        cancel_calls = []
        runs = []

        class Peer:
            def __init__(self, vendor, cwd, *args):
                self.cwd = str(cwd)
                self.model = self.sid = None
                self.options = []
                self.proc = SimpleNamespace(pid=1000, returncode=None)

            async def start(self):
                pass

            async def setup(self, sid, model, writable):
                self.sid = sid or "native-fixture"
                self.model = model
                self.reported_cwd = self.cwd
                return self.sid

            async def run(self, text, update, approve):
                runs.append(text.splitlines()[0])
                await update("started", "native-turn")
                if len(runs) == 1:
                    entered.set()
                    await gate.wait()
                return "完成"

            async def cancel(self):
                cancel_calls.append(self.sid)
                gate.set()

            async def close(self):
                self.proc.returncode = 0

        self.h.f.factory = Peer
        turns = []
        for name in ("first", "second", "third"):
            status, _ = await self.api(
                "POST",
                self.room + "/messages",
                {"clientMessageId": name, "mode": "direct", "recipients": ["sol"], "body": name},
            )
            self.assertEqual(status, 202)
            record = self.s.message(self.r, name)["deliveryRecords"]["sol"]
            self.assertIsNone(record["replyId"])
            turns.append(record["turnKey"])
        self.q.recovering = False
        self.q.kick()
        endpoint = self.room + "/members/sol/cancel-turn"
        try:
            await asyncio.wait_for(entered.wait(), 5)
            for wrong in ("no-such-turn", "second"):
                self.assertEqual((await self.api("POST", endpoint, {"turnKey": wrong}))[0], 409)
            self.assertEqual(
                (await self.api("POST", self.room + "/members/astra/cancel-turn", {"turnKey": turns[1]}))[
                    0
                ],
                409,
            )
            at = self.s.cursor()
            status, receipt = await self.api("POST", endpoint, {"turnKey": turns[1]})
            self.assertEqual(
                (status, receipt), (200, {"cancelled": True, "turnKey": turns[1], "scope": "queued"})
            )
            self.assertFalse(cancel_calls)
            self.assertEqual(self.q.active[self.r, "sol"]["reply"], turns[0])
            self.assertEqual(self.s.message(self.r, "third")["deliveries"]["sol"], "queued")
            rec = self.s.message(self.r, "second")["deliveryRecords"]["sol"]
            self.assertEqual(rec, {"state": "cancelled", "replyId": None, "turnKey": turns[1]})
            self.assertFalse(
                self.s.sql.execute("SELECT 1 FROM host_messages WHERE id=?", (turns[1],)).fetchone()
            )
            projected = (await self.api("GET", self.room + "/turns/" + turns[1] + "/process"))[1]["summary"]
            phase_event = next(
                e["data"]["summary"]
                for e in self.h.db.list_events_since(at, 100)
                if e["type"] == "turn.process.updated" and e["data"]["turnKey"] == turns[1]
            )
            self.assertEqual(phase_event, projected)
            self.assertEqual(projected["phase"]["code"], "cancelled")
            self.assertEqual((await self.api("POST", endpoint, {"turnKey": turns[1]}))[0], 409)
            status, receipt = await self.api("POST", endpoint, {"turnKey": turns[0]})
            self.assertEqual(
                (status, receipt), (200, {"cancelled": True, "turnKey": turns[0], "scope": "active"})
            )
            for _ in range(150):
                if self.s.message(self.r, "third")["deliveries"].get("sol") == "done":
                    break
                await asyncio.sleep(0.02)
            states = [
                r[0]
                for r in self.s.sql.execute(
                    "SELECT state FROM host_work WHERE room=? ORDER BY id", (self.r,)
                )
            ]
            self.assertEqual(states, ["cancelled", "cancelled", "done"])
            self.assertEqual(len(runs), 2)
            self.assertEqual(len(cancel_calls), 1)
            self.assertEqual((await self.api("POST", endpoint, {"turnKey": turns[0]}))[0], 409)
            self.assertEqual((await self.api("POST", endpoint, {"turnKey": turns[2]}))[0], 409)
        finally:
            gate.set()

    async def test_queued_recovery_with_existing_message_and_trace_and_terminal_cleanup(self):
        row = self.turn()
        with self.s.transaction():
            self.s.sql.execute("UPDATE host_work SET state='queued' WHERE id=?", (row["id"],))
        endpoint = self.room + "/members/sol/cancel-turn"
        status, data = await self.api("POST", endpoint, {"turnKey": row["reply"]})
        self.assertEqual((status, data["scope"]), (200, "queued"))
        m = self.s.message(self.r, row["reply"])
        self.assertEqual(
            (m["state"], m["processRef"]["summary"]["phase"]["code"]), ("cancelled", "cancelled")
        )
        self.assertEqual(self.tr.get(self.r, row["reply"], "test")["state"], "cancelled")
        self.q.active[self.r, "sol"] = (
            row  # Native output has finished, but the worker has not released the seat.
        )
        self.assertEqual((await self.api("POST", endpoint, {"turnKey": row["reply"]}))[0], 409)
        self.q.active.clear()
