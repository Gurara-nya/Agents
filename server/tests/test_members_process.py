import asyncio
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from agy_acp.models import ConfigOption
from aiohttp import ClientSession
from room_server.http_api import create_default_server
from room_server.native import Agy, Codex
from room_server.native_progress import acp_tool, codex_progress, progress
from room_server.process_trace import DETAIL_LIMIT


class MembersProcess(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="RoleProcess-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.h = create_default_server(self.root / "db" / "rooms.sqlite3", port=0, native_projects=False)
        outer = self
        self.n = 0
        self.prompts = []
        self.gate = asyncio.Event()

        class Peer:
            def __init__(self, vendor, cwd, *_):
                self.vendor = vendor
                self.cwd = str(cwd)
                self.proc = SimpleNamespace(pid=12, returncode=None)
                self.sid = self.model = None
                self.options = []

            async def start(self):
                pass

            async def setup(self, sid, model, writable):
                outer.n += 1
                self.sid = sid or "sid-" + str(outer.n)
                self.model = model
                self.reported_cwd = self.cwd
                self.writable = writable
                return self.sid

            async def run(self, prompt, update, approve):
                outer.prompts.append((self.model, self.cwd, prompt))
                await update("started", "native-" + self.sid)
                if self.model == "gpt-6-luna":
                    return "仅此节点"
                await update(
                    "process", progress("plan", "plan", "p", "计划", "running", "读取目录，然后汇总")
                )
                await update(
                    "process", progress("progress", "summary", "s", "公开摘要", "done", "已确认输入材料")
                )
                await update("tool", {"id": "tool-1", "title": "读取文件", "kind": "read", "status": "running"})
                await update("process", progress("tools", "tool", "tool-1", text="line\n", append=True))
                if "WAIT_FOR_TEST" in prompt:
                    await outer.gate.wait()
                if self.writable and "REQUEST_APPROVAL_FOR_TEST" in prompt:
                    await approve(
                        "item/commandExecution/requestApproval",
                        {"itemId": "tool-1", "command": "git diff"},
                        [
                            {"id": "ok", "kind": "allowOnce", "label": "允许"},
                            {"id": "no", "kind": "rejectOnce", "label": "拒绝"},
                        ],
                    )
                await update(
                    "tool",
                    {
                        "id": "tool-1",
                        "title": "读取文件",
                        "kind": "read",
                        "status": "done",
                        "detail": "public result",
                        "attributes": {"exitCode": 0, "cwd": self.cwd},
                    },
                )
                await update(
                    "process",
                    progress(
                        "usage",
                        "tokens",
                        "usage",
                        "用量",
                        "done",
                        attributes={"inputTokens": 25, "outputTokens": 4},
                    ),
                )
                return "done [CONVERGED]"

            async def close(self):
                self.proc.returncode = 0

            async def cancel(self):
                outer.gate.set()

        self.h.f.factory = Peer
        self.h.settings.patch({"scribeBatchSeconds":0},self.h.settings.get()["etag"])
        self.base = f"http://127.0.0.1:{await self.h.start()}/api/v1/"
        self.client = ClientSession()
        self.addAsyncCleanup(self.client.close)
        self.addCleanup(self.h.db.close)
        self.addAsyncCleanup(self.h.stop)
        self.token = (await self.call("POST", "pair", {"code": self.h.pair_code}))[1]["deviceToken"]
        self.pp = []
        for folder in ("first", "second"):
            _, v = await self.call("POST", "projects/init", {"path": str(self.root / folder)})
            self.pp.append(v["project"]["id"])
            (self.root / folder / "sub").mkdir()
        _, v = await self.call(
            "POST", "projects/" + self.pp[0] + "/rooms", {"name": "test", "memberIds": []}
        )
        self.room = "rooms/" + v["id"]
        self.rid = v["id"]

    async def call(self, method, path, body=None, tag=None):
        headers = {"Authorization": "Bearer " + getattr(self, "token", "")}
        if tag:
            headers["If-Match"] = tag
        async with self.client.request(method, self.base + path, headers=headers, json=body) as r:
            raw = await r.read()
            return r.status, json.loads(raw) if raw else None

    async def invite(self, mid="reader", pid=None):
        return await self.call(
            "POST",
            self.room + "/members",
            {
                "profile": {
                    "id": mid,
                    "name": "审阅员",
                    "vendor": "openai",
                    "model": "test-model",
                    "description": "接口复核",
                    "instructions": "USE_ROLE_SENTINEL",
                },
                "workspace": {"projectId": pid or self.pp[1], "relativePath": "sub"},
            },
        )

    async def done(self, room=None):
        endpoint = room or self.room
        for _ in range(200):
            snap = (await self.call("GET", endpoint))[1]
            if any(
                m["authorId"] not in ("user", "system") and m["state"] == "done" for m in snap["messages"]
            ):
                return snap
            await asyncio.sleep(0.02)
        self.fail("turn did not finish")

    async def test_recall_is_scoped_to_queued_deliveries_and_cannot_interrupt(self):
        await self.invite()
        path = self.room + "/messages"

        def request(mid):
            return {"clientMessageId": mid, "mode": "direct", "recipients": ["reader"], "body": mid}

        try:
            await self.call("POST", path, request("WAIT_FOR_TEST"))
            for _ in range(100):
                if self.prompts:
                    break
                await asyncio.sleep(.01)
            self.assertTrue(self.prompts)
            await self.call("POST", path, request("queued-secret"))
            status, _ = await self.call("POST", path + "/WAIT_FOR_TEST/recall", {})
            self.assertEqual(status, 409)
            self.assertFalse(self.gate.is_set())
            self.assertEqual((await self.call("DELETE", path + "/queued-secret"))[0], 409)
            for _ in range(2):
                status, receipt = await self.call("POST", path + "/queued-secret/recall", {})
                self.assertEqual(status, 200, receipt)
                self.assertEqual(receipt["removedIds"], ["queued-secret"])
                self.assertEqual(receipt["cancelled"], ["reader"])
            self.assertEqual(self.h.s.message(self.rid, "queued-secret")["body"], "")
            self.assertEqual((await self.call("GET", path + "/queued-secret"))[0], 404)
            await self.call("POST", path, request("queued-secret"))
            self.assertEqual(self.h.s.sql.execute(
                "SELECT state FROM host_work WHERE source='queued-secret'"
            ).fetchone()[0], "cancelled")
        finally:
            self.gate.set()
        snap = await self.done()
        self.assertNotIn("queued-secret", [m["id"] for m in snap["messages"]])
        self.assertEqual(sum(model == "test-model" for model, _, _ in self.prompts), 1)

    async def test_recall_only_cancels_the_unstarted_recipient(self):
        await self.invite()
        await self.invite("second")
        self.h.settings.patch({"maxParallel": 1}, self.h.settings.get()["etag"])
        try:
            status, result = await self.call("POST", self.room + "/messages", {
                "clientMessageId": "both", "body": "WAIT_FOR_TEST", "mode": "fanout",
                "recipients": ["reader", "second"],
            })
            self.assertEqual(status, 202, result)
            for _ in range(100):
                if self.prompts:
                    break
                await asyncio.sleep(.01)
            self.assertTrue(self.prompts)
            prior = self.h.s.message(self.rid, "both")["deliveries"]
            self.assertCountEqual(prior.values(), ["working", "queued"])
            queued = next(member for member, state in prior.items() if state == "queued")
            status, receipt = await self.call("POST", self.room + "/messages/both/recall", {})
            self.assertEqual(status, 200, receipt)
            self.assertEqual(receipt, {"removedIds": [], "cancelled": [queued]})
            self.assertEqual((await self.call("POST", self.room + "/messages/both/recall", {}))[1], receipt)
            msg = self.h.s.message(self.rid, "both")
            self.assertEqual(msg["body"], "WAIT_FOR_TEST")
            self.assertEqual(msg["deliveries"], {**prior, queued: "cancelled"})
            self.assertFalse(self.gate.is_set())
        finally:
            self.gate.set()
        await self.done()

    async def test_delete_single_message_preserves_replies_and_removes_from_history(self):
        await self.invite()
        path = self.room + "/messages"
        await self.call("POST", path, {
            "clientMessageId": "root", "mode": "direct", "recipients": ["reader"], "body": "obsolete",
        })
        snap = await self.done()
        reply = next(m for m in snap["messages"] if m["authorId"] == "reader")
        status, response = await self.call("DELETE", path + "/root")
        self.assertEqual(status, 200, response)
        self.assertEqual(response["removedIds"], ["root"])
        page = (await self.call("GET", path + "?includeRoots=true"))[1]["items"]
        self.assertNotIn("root", [m["id"] for m in page])
        self.assertIn(reply["id"], [m["id"] for m in page])
        self.assertEqual((await self.call("GET", self.room + "/search?q=obsolete"))[1]["items"], [])
        self.assertEqual((await self.call("GET", self.room + "/rounds/root/flow"))[1]["edges"], [])
        self.assertEqual((await self.call("GET", path + "/root"))[0], 404)
        self.assertEqual((await self.call("GET", path + "/" + reply["id"]))[1]["body"], reply["body"])
        for _ in range(2):
            self.assertEqual((await self.call("DELETE", path + "/" + reply["id"]))[0], 200)
        self.assertEqual((await self.call("GET", self.room + "/rounds"))[1]["items"], [])
        self.assertEqual((await self.call("GET", self.room))[1]["messages"], [])

    async def test_ultra_is_a_host_override_applied_to_new_turns(self):
        await self.invite()
        with self.h.s.transaction():
            self.h.s.save("catalog", "", "openai", {
                "models": ["test-model"],
                "details": {"test-model": {"reasoningEfforts": ["low", "max", "ultra"]}},
            })
        settings_path = self.room + "/members/reader/settings"
        _, seat = await self.call("GET", settings_path)
        status, updated = await self.call("PATCH", settings_path, {"accessMode": "read-only", "planGate": "always"}, seat["etag"])
        self.assertEqual(status, 200, updated)
        _, host = await self.call("GET", "host/settings")
        self.assertFalse(host["ultraMode"])
        status, enabled = await self.call("PATCH", "host/settings", {"ultraMode": True}, host["etag"])
        self.assertEqual(status, 200, enabled)
        self.assertTrue(enabled["ultraMode"])
        _, seat = await self.call("GET", settings_path)
        self.assertEqual(seat["requested"]["accessMode"], "read-only")
        self.assertEqual(seat["requested"]["planGate"], "always")
        self.assertEqual(seat["permission"]["preset"], "fullAccess")
        self.assertEqual(seat["effective"]["accessMode"], "danger-full-access")
        self.assertEqual(seat["effective"]["approvalPolicy"], "never")
        self.assertEqual(seat["effective"]["reasoningEffort"], "max")

        await self.call("POST", self.room + "/messages", {
            "clientMessageId": "ultra-turn", "mode": "direct", "recipients": ["reader"],
            "body": "检查设置 REQUEST_APPROVAL_FOR_TEST",
        })
        await self.done()
        native = self.h.f.peers[self.rid, "reader"][0]
        self.assertEqual(native.settings["reasoningEffort"], "max")
        self.assertTrue(native.writable)

        self.h.f.turn_policy[self.rid, "reader"] = "read-only"
        self.assertEqual(self.h.f.settings.view(self.rid, "reader")["effective"]["accessMode"], "read-only")
        self.h.f.turn_policy.clear()
        status, disabled = await self.call("PATCH", "host/settings", {"ultraMode": False}, enabled["etag"])
        self.assertEqual(status, 200, disabled)
        self.assertFalse(disabled["ultraMode"])
        _, seat = await self.call("GET", settings_path)
        self.assertEqual(seat["effective"]["accessMode"], "read-only")
        self.assertIsNone(seat["effective"]["reasoningEffort"])

    async def test_ultra_applies_to_google_and_deepseek_with_saved_overrides(self):
        await self.invite()
        with self.h.s.transaction():
            self.h.s.save("agentSettings", self.rid, "reader", {
                "permissionPreset": "readOnly", "overrides": {"accessMode": "read-only", "planGate": "always"},
            })
        self.h.settings.patch({"ultraMode": True}, self.h.settings.get()["etag"])
        original = self.h.s.profiles.profile("reader")
        for vendor in ("google", "deepseek"):
            with self.subTest(vendor=vendor), patch.object(
                self.h.s.profiles, "profile", return_value={**original, "vendor": vendor}
            ):
                seat = self.h.f.settings.view(self.rid, "reader")
                self.assertEqual(seat["permission"]["preset"], "fullAccess")
                effective = seat["effective"]
                self.assertEqual(effective["planGate"], "off")
                self.assertEqual(effective["accessMode"], "danger-full-access")
                self.assertEqual(effective["reasoningEffort"], "highest")
                if vendor == "google":
                    self.assertTrue(effective["agyTurbo"])
                else:
                    self.assertEqual(effective["dshApprovalPolicy"], "never")
        self.assertEqual(self.h.f.settings.view(self.rid, "scribe")["effective"]["accessMode"], "read-only")

    async def test_codex_ultra_uses_max_or_the_highest_available_lower_level(self):
        for offered, expected in (
            (["high", "max", "ultra"], "max"),
            (["xhigh", "high", "ultra"], "xhigh"),
        ):
            with self.subTest(offered=offered):
                peer = Codex(self.root)
                peer.settings = {
                    "ultraMode": True, "reasoningEffort": "max",
                    "accessMode": "danger-full-access", "approvalPolicy": "never",
                }
                peer.request = AsyncMock(side_effect=[
                    {"data": [{
                        "model": "gpt-test", "supportedReasoningEfforts": [
                            {"reasoningEffort": option} for option in offered
                        ],
                    }]},
                    {
                        "thread": {"id": "codex-thread"}, "model": "gpt-test", "reasoningEffort": expected,
                        "sandbox": {"type": "dangerFullAccess"}, "approvalPolicy": "never",
                        "approvalsReviewer": "user",
                    },
                ])
                await peer.setup(None, "gpt-test", True)
                start = peer.request.await_args_list[1].args
                self.assertEqual(start[1]["config"]["model_reasoning_effort"], expected)
                self.assertEqual(peer.applied["reasoningEffort"], expected)

    async def test_agy_ultra_uses_the_highest_option_after_model_selection(self):
        with patch("room_server.native.executable", return_value=sys.executable):
            peer = Agy(self.root)
        peer.settings = {"reasoningEffort": "highest", "accessMode": "danger-full-access", "agyMode": "default"}

        def options(effort):
            return ConfigOption.from_list([
                {"id": "model", "currentValue": "selected", "options": [{"value": "selected"}]},
                {"id": "mode", "currentValue": "default", "options": [{"value": "default"}]},
                {"id": "thought_level", "currentValue": effort, "options": [
                    {"value": "xhigh"}, {"value": "low"}, {"value": "high"},
                ]},
            ])

        peer.client.new_session = AsyncMock(return_value=SimpleNamespace(session_id="agy-session", raw={}))
        peer.client.select_model = AsyncMock(return_value=options("low"))
        peer.client.set_config_option = AsyncMock(return_value=options("xhigh"))
        await peer.setup(None, "selected", True)
        peer.client.select_model.assert_awaited_once_with(
            "agy-session", "selected", thought_level=None, mode="default"
        )
        peer.client.set_config_option.assert_awaited_once_with("agy-session", "thought_level", "xhigh")
        self.assertEqual(peer.applied["reasoningEffort"], "xhigh")

    async def test_projects_report_activity_for_rooms_that_are_not_open(self):
        await self.invite()
        await self.call("POST", self.room + "/messages", {
            "clientMessageId": "pending-turn", "mode": "direct", "recipients": ["reader"], "body": "WAIT_FOR_TEST",
        })
        _, projects = await self.call("GET", "projects")
        self.assertTrue(next(p for p in projects["projects"] if p["id"] == self.pp[0])["rooms"][0]["active"])
        self.gate.set()
        await self.done()
        _, projects = await self.call("GET", "projects")
        self.assertFalse(next(p for p in projects["projects"] if p["id"] == self.pp[0])["rooms"][0]["active"])

    async def test_agent_settings_and_public_message_parts(self):
        await self.invite()
        with self.h.s.transaction():
            self.h.s.save(
                "catalog",
                "",
                "openai",
                {
                    "models": ["test-model"],
                    "details": {
                        "test-model": {"reasoningEfforts": ["low", "high"], "defaultReasoningEffort": "low"}
                    },
                },
            )
            m = self.h.s.post(self.rid, "user", "# 计划\n\n- [x] @reader")
        base = self.room + "/members/reader/settings"
        status, initial = await self.call("GET", base)
        self.assertEqual(status, 200)
        options = (await self.call("GET", "host/runtimes/openai/models/test-model/options"))[1]
        self.assertEqual(options["reasoningEfforts"], ["low", "high"])
        self.assertEqual((await self.call("PATCH", base, {"reasoningEffort": "high"}))[0], 428)
        self.assertEqual(
            (await self.call("PATCH", base, {"reasoningEffort": "max"}, initial["etag"]))[0], 400
        )
        status, changed = await self.call(
            "PATCH",
            base,
            {
                "reasoningEffort": "high",
                "accessMode": "danger-full-access",
                "approvalPolicy": "on-request",
                "approvalsReviewer": "auto_review",
            },
            initial["etag"],
        )
        self.assertEqual(status, 200)
        self.assertFalse(changed["restrictedByWriteLock"])
        self.assertEqual(changed["effective"]["accessMode"], "danger-full-access")
        self.assertEqual(
            (await self.call("PATCH", base, {"reasoningEffort": "low"}, initial["etag"]))[0], 412
        )
        applied = (await self.call("GET", base))[1]["effective"]
        self.assertEqual(
            (applied["accessMode"], applied["approvalsReviewer"]), ("danger-full-access", "auto_review")
        )
        status, parsed = await self.call("GET", self.room + "/messages/" + m["id"] + "/parts?limit=1")
        self.assertEqual((status, parsed["items"][0]["kind"], parsed["nextOffset"]), (200, "heading", 1))
        status, read_only = await self.call("PATCH", base, {"accessMode": "read-only"}, changed["etag"])
        self.assertEqual(status, 200)
        self.assertEqual(read_only["effective"]["accessMode"], "read-only")
        self.assertFalse((await self.call("GET", self.room + "/members/reader/workspace"))[1]["writable"])
        self.assertFalse(self.h.f.peers[self.rid, "reader"][0].writable)
        await self.call(
            "POST", f"projects/{self.pp[1]}/git/lock", {"roomId": self.rid, "memberId": "reader"}
        )
        self.assertFalse(self.h.f.writable(self.rid, "reader"))

    async def test_device_can_save_and_commit_while_two_seats_work(self):
        pid = self.pp[0]
        project = "projects/" + pid
        path = "sub/shared.txt"
        (self.root / "first" / path).write_text("before", encoding="utf8")
        for mid in ("writer-one", "writer-two"):
            status, seat = await self.invite(mid, pid)
            self.assertEqual(status, 201)
            self.assertTrue(seat["workspace"]["writable"])
            await self.call(
                "POST",
                self.room + "/messages",
                {
                    "clientMessageId": mid,
                    "mode": "direct",
                    "recipients": [mid],
                    "body": "WAIT_FOR_TEST",
                },
            )
        try:
            for _ in range(100):
                if len(self.prompts) == 2:
                    break
                await asyncio.sleep(0.02)
            self.assertEqual(len(self.prompts), 2)
            for mid in ("writer-one", "writer-two"):
                self.assertTrue(self.h.f.peers[self.rid, mid][0].writable)
            status, git = await self.call(
                "POST", project + "/git/lock", {"roomId": self.rid, "memberId": "writer-one"}
            )
            self.assertEqual(status, 200)
            self.assertIsNone(git["writeLockMemberId"])
            tag = (await self.call("GET", project + "/files/entry?path=" + path))[1]["etag"]
            file_url = project + "/files/text?path=" + path
            self.assertEqual((await self.call("PUT", file_url, {"text": "updated"}, tag))[0], 200)
            self.assertEqual((await self.call("PUT", file_url, {"text": "stale"}, tag))[0], 412)
            state = (await self.call("GET", project + "/git/changes"))[1]
            status, staged = await self.call(
                "POST",
                project + "/git/stage",
                {
                    "expectedHead": state["head"],
                    "indexVersion": state["indexVersion"],
                    "paths": [path],
                },
            )
            self.assertEqual(status, 200)
            status, result = await self.call(
                "POST",
                project + "/git/commits",
                {
                    "expectedHead": staged["head"],
                    "indexVersion": staged["indexVersion"],
                    "message": "device edit",
                    "author": {"name": "Test", "email": "test@example.invalid"},
                },
            )
            self.assertIn(status, (200, 201), result)
            self.assertTrue(result["sha"])
        finally:
            self.gate.set()

    async def test_custom_roster_defaults_and_archive(self):
        self.assertEqual((await self.call("GET", self.room + "/members"))[1]["members"], [])
        code, _bad = await self.call(
            "POST",
            self.room + "/members",
            {
                "profile": {"id": "ghost", "name": "Ghost", "vendor": "google", "model": "x"},
                "workspace": {"relativePath": "absent"},
            },
        )
        self.assertEqual(code, 404)
        self.assertEqual((await self.call("GET", "members/ghost"))[0], 404)
        code, m = await self.invite()
        self.assertEqual(code, 201, m)
        self.assertEqual(m["workspace"]["nativeCwd"], None)
        self.assertEqual((await self.call("POST", self.room + "/members", {"memberId": "reader"}))[0], 200)
        self.assertEqual(
            (
                await self.call(
                    "POST", "members", {"id": "user", "vendor": "openai", "model": "x", "name": "同名"}
                )
            )[0],
            400,
        )
        p = (await self.call("GET", "members/reader"))[1]
        self.assertEqual((await self.call("DELETE", "members/reader", tag=p["etag"]))[0], 409)
        self.assertEqual((await self.call("PATCH", "members/reader", {"name": "new"}))[0], 428)
        code, p2 = await self.call(
            "PATCH", "members/reader", {"name": "新审阅员", "color": "#f07c36"}, p["etag"]
        )
        self.assertEqual(code, 200)
        self.assertEqual((await self.call("PATCH", "members/reader", {"name": "old"}, p["etag"]))[0], 412)
        self.assertEqual(
            (await self.call("GET", "members?roomId=" + self.rid))[1]["members"][0]["name"], "新审阅员"
        )
        self.assertEqual(
            (await self.call("DELETE", self.room + "/members/reader", tag=m["workspace"]["etag"]))[0], 204
        )
        _, arch = await self.call("DELETE", "members/reader", tag=p2["etag"])
        self.assertTrue(arch["archived"])
        self.assertEqual((await self.call("POST", self.room + "/members", {"memberId": "reader"}))[0], 409)
        self.assertEqual(
            (await self.call("PATCH", "members/reader", {"archived": False}, arch["etag"]))[0], 200
        )

    async def test_real_paths_cross_project_artifacts_and_rebinding(self):
        _, m = await self.invite()
        path = self.room + "/members/reader"
        absolute = await self.call(
            "PUT", path + "/workspace", {"cwd": str(self.root / "second/sub")}, m["workspace"]["etag"]
        )
        self.assertEqual(absolute[0], 200, absolute)
        self.assertEqual(
            (await self.call("PUT", path + "/workspace", {"cwd": str(self.root)}, m["workspace"]["etag"]))[
                0
            ],
            409,
        )
        self.assertTrue(m["workspace"]["writable"])
        await self.call(
            "POST",
            self.room + "/messages",
            {
                "clientMessageId": "wait",
                "body": "WAIT_FOR_TEST REQUEST_APPROVAL_FOR_TEST",
                "mode": "direct",
                "recipients": ["reader"],
            },
        )
        for _ in range(80):
            if self.prompts:
                break
            await asyncio.sleep(0.02)
        self.assertEqual(Path(self.prompts[-1][1]), self.root / "second/sub")
        self.assertIn("USE_ROLE_SENTINEL", self.prompts[-1][2])
        self.assertEqual(
            (
                await self.call(
                    "PUT",
                    path + "/workspace",
                    {"relativePath": "", "newSession": True},
                    m["workspace"]["etag"],
                )
            )[0],
            409,
        )
        self.assertEqual((await self.call("DELETE", path, tag=m["workspace"]["etag"]))[0], 409)
        (self.root / "second/sub" / "proof.txt").write_text("real", encoding="utf8")
        a = await self.h.q.publish_artifact(
            self.rid, "reader", {"kind": "file", "title": "证据", "path": "proof.txt"}
        )
        self.assertEqual((a["path"], a["projectId"]), ("sub/proof.txt", self.pp[1]))
        self.gate.set()
        for _ in range(150):
            snap = (await self.call("GET", self.room))[1]
            if snap["approvals"]:
                break
            await asyncio.sleep(0.02)
        approval = snap["approvals"][0]
        self.assertEqual(Path(approval["cwd"]), self.root / "second/sub")
        await self.call("POST", "approvals/" + approval["id"] + "/resolve", {"optionId": "ok"})
        snap = await self.done()
        w = (await self.call("GET", path + "/workspace"))[1]
        sid = w["nativeSessionId"]
        self.assertTrue(w["matchesConfigured"])
        self.assertEqual(
            (await self.call("PUT", path + "/workspace", {"projectId": self.pp[0]}, w["etag"]))[0], 409
        )
        code, moved = await self.call(
            "PUT", path + "/workspace", {"projectId": self.pp[0], "newSession": True}, w["etag"]
        )
        self.assertEqual(code, 200, moved)
        self.assertIsNone(moved["nativeSessionId"])
        self.assertEqual((await self.call("GET", path + "/past-sessions"))[1]["items"][0]["sessionId"], sid)
        old = next(m for m in snap["messages"] if m["authorId"] == "reader")
        panel = (await self.call("GET", self.room + "/turns/" + old["id"] + "/process"))[1]
        self.assertEqual(Path(panel["workspace"]["configuredCwd"]), self.root / "second/sub")
        approvals = (
            await self.call("GET", self.room + "/turns/" + old["id"] + "/process/steps?group=approvals")
        )[1]["items"]
        self.assertEqual(approvals[0]["status"], "done")
        self.assertTrue(approvals[0]["parentId"])
        self.assertEqual(
            (await self.call("PUT", path + "/workspace", {"relativePath": "../outside"}, moved["etag"]))[0],
            400,
        )

    async def test_process_lazy_paging_device_fold_privacy_and_legacy(self):
        await self.invite()
        await self.call(
            "POST",
            self.room + "/messages",
            {"clientMessageId": "go", "body": "go", "mode": "direct", "recipients": ["reader"]},
        )
        snap = await self.done()
        reply = next(m for m in snap["messages"] if m["authorId"] == "reader")
        p = self.room + "/turns/" + reply["id"] + "/process"
        header = (await self.call("GET", p))[1]
        self.assertTrue(header["view"]["collapsed"])
        self.assertNotIn("public result", json.dumps(header))
        self.assertEqual(header["state"], "done")
        self.assertIn("progress", [g["id"] for g in header["groups"]])
        data = (await self.call("GET", p + "/steps?group=tools"))[1]
        self.assertEqual(data["total"], 1)
        step = data["items"][0]
        self.assertNotIn("text", step)
        self.assertEqual(
            (await self.call("GET", p + "/steps/" + step["id"] + "?offset=2&limit=4"))[1]["text"], "blic"
        )
        await self.call(
            "PATCH",
            p + "/view",
            {"collapsed": False, "groups": {"tools": False}, "steps": {step["id"]: False}},
        )
        self.assertFalse(
            (await self.call("GET", p))[1]["groups"][
                next(i for i, g in enumerate(header["groups"]) if g["id"] == "tools")
            ]["collapsed"]
        )
        first = self.token
        self.token = (await self.call("POST", "pair", {"code": self.h.renew_pairing()}))[1]["deviceToken"]
        self.assertTrue((await self.call("GET", p))[1]["view"]["collapsed"])
        self.token = first
        self.assertEqual((await self.call("PATCH", p + "/view", {"steps": {"wrong": False}}))[0], 400)
        self.assertTrue((await self.call("PATCH", p + "/view", {"reset": True}))[1]["collapsed"])
        with self.h.s.transaction():
            old = self.h.s.post(self.rid, "astra", "old")
            self.h.s.change(
                self.rid,
                old["id"],
                toolCalls=[{"id": "t", "title": "旧工具", "kind": "read", "status": "done", "detail": "old evidence"}],
            )
        legacy = (await self.call("GET", self.room + "/turns/" + old["id"] + "/process"))[1]
        self.assertEqual(legacy["availability"], "legacy")
        self.assertIsNone(legacy["startedAt"])
        self.assertEqual(
            (await self.call("GET", self.room + "/turns/go/process"))[1]["availability"], "none"
        )
        # Trace bodies remain bounded even for large terminal output.
        with self.h.s.transaction():
            self.h.q.trace.step(
                self.rid,
                reply["id"],
                "tools",
                "tool",
                "large",
                "大输出",
                "done",
                text="a" * (DETAIL_LIMIT + 1000),
            )
        output = (await self.call("GET", p + "/steps?group=tools"))[1]["items"][-1]
        self.assertTrue(output["truncated"])
        self.assertEqual(output["detailLength"], DETAIL_LIMIT)
        events = (await self.call("GET", "events?limit=500"))[1]["events"]
        self.assertTrue(any(e["type"] == "turn.process.updated" for e in events))
        self.assertNotIn(
            "public result", json.dumps([e for e in events if e["type"] == "turn.process.updated"])
        )

    async def test_native_event_adapters_allow_only_public_fields(self):
        self.assertEqual(
            codex_progress("item/reasoning/textDelta", {"itemId": "r", "delta": "hidden-fixture"}), []
        )
        data = codex_progress(
            "item/completed",
            {
                "item": {
                    "type": "reasoning",
                    "id": "r",
                    "summary": ["public abstract"],
                    "content": ["hidden-fixture"],
                }
            },
        )
        self.assertIn("public abstract", [v["text"] for v in data])
        self.assertNotIn("hidden-fixture", str(data))
        known = {}
        tool, patch_text = acp_tool(
            {
                "toolCallId": "t",
                "title": "edit",
                "kind": "edit",
                "status": "in_progress",
                "content": [{"type": "diff", "path": "a", "oldText": "one\n", "newText": "two\n"}],
            },
            known,
        )
        self.assertIsNone(patch_text)
        tool, patch_text = acp_tool({"toolCallId": "t", "status": "completed"}, known)
        self.assertIn("-one", patch_text)
        self.assertIn("+two", patch_text)
        self.assertEqual(tool["title"], "edit")
        with patch("room_server.native.executable", return_value=sys.executable):
            a = Agy(self.root)
        a.sid = "s"
        a.tools = {}
        seen = []

        async def sink(k, v):
            seen.append((k, v))

        a.update = sink
        await a._event(
            "s",
            {
                "sessionUpdate": "agent_thought_chunk",
                "content": {
                    "type": "text",
                    "text": "public ACP summary",
                    "thoughtSignature": "hidden-fixture",
                },
            },
        )
        await a._event(
            "s", {"sessionUpdate": "plan", "entries": [{"content": "read", "status": "pending"}]}
        )
        self.assertNotIn("hidden-fixture", str(seen))
        self.assertIn("public ACP summary", str(seen))
        self.assertIn("read", str(seen))
        c = Codex(str(self.root))
        c.sid = "s"
        calls = []

        async def request(method, args):
            calls.append(args)
            return {"turn": {"id": "t"}}

        c.request = request

        def frame(method, **p):
            return {"method": method, "params": dict(threadId="s", turnId="t", **p)}

        for f in [
            frame("item/started", item={"type": "agentMessage", "id": "a", "phase": "commentary"}),
            frame("item/agentMessage/delta", itemId="a", delta="checking"),
            frame(
                "item/completed",
                item={"type": "agentMessage", "id": "a", "phase": "commentary", "text": "checking"},
            ),
            frame("item/reasoning/textDelta", itemId="r", delta="hidden-fixture"),
            frame("item/reasoning/summaryTextDelta", itemId="r", delta="public", summaryIndex=0),
            frame(
                "item/completed", item={"type": "agentMessage", "id": "b", "phase": "final_answer", "text": "final"}
            ),
            frame("turn/completed", turn={"id": "t", "status": "completed"}),
        ]:
            c.events.put_nowait(f)
        self.assertEqual(await c.run("prompt", sink, None), "final")
        self.assertNotIn("hidden-fixture", str(seen))
        self.assertIn("checking", str(seen))
        self.assertEqual(calls[0]["summary"], "detailed")

    async def test_mismatch_blocks_launch_and_old_binding_rejoins(self):
        await self.invite()
        await self.call(
            "POST",
            self.room + "/messages",
            {"clientMessageId": "one", "body": "go", "mode": "direct", "recipients": ["reader"]},
        )
        snap = await self.done()
        original = snap["room"]["sessions"]["reader"]
        path = self.room + "/members/reader"
        w = (await self.call("GET", path + "/workspace"))[1]
        self.assertEqual((await self.call("DELETE", path, tag=w["etag"]))[0], 204)
        self.assertNotIn("reader", (await self.call("GET", self.room))[1]["room"]["sessions"])
        _, member = await self.call("POST", self.room + "/members", {"memberId": "reader"})
        self.assertEqual(member["workspace"]["nativeSessionId"], original)
        factory = self.h.f.factory

        class Wrong(factory):
            async def setup(self, *args):
                sid = await super().setup(*args)
                self.reported_cwd = str(self_root / "first")
                return sid

        self_root = self.root
        self.h.f.factory = Wrong
        self.assertEqual((await self.call("POST", path + "/start"))[0], 409)
        w = (await self.call("GET", path + "/workspace"))[1]
        self.assertIs(w["matchesConfigured"], False)
        self.assertIsNone(w["processCwd"])
        self.assertEqual(len(self.prompts), 1)

    async def test_trace_attempts_and_scribe_are_separate(self):
        await self.invite()
        await self.call(
            "POST", self.room + "/minutes", {"title": "节点", "bullets": ["一个事实"], "triggerScribe": True}
        )
        for _ in range(120):
            rows = (await self.call("GET", self.room + "/turns?memberId=scribe"))[1]["items"]
            if rows and rows[0]["state"] == "done":
                break
            await asyncio.sleep(0.02)
        s = rows[0]
        self.assertEqual(s["origin"], "milestone")
        self.assertEqual(s["workspace"]["sourceMode"], "projectReadOnly")
        self.assertFalse(s["workspace"]["writable"])
        q = self.h.q
        room = self.rid
        mid = "test-retry"
        prof = q.member(room, "reader")
        with self.h.s.transaction():
            for attempt in (1, 2):
                q.trace.begin(room, mid, "reader", "message", "fixture", prof, prof["workspace"])
                q.trace.started(room, mid, "native-turn")
                q.trace.step(
                    room, mid, "tools", "tool", "same-native-id", "读取", "done", text=f"attempt {attempt}"
                )
            q.trace.finish(room, mid, "cancelled")
        key = f"{self.room}/turns/{mid}/process"
        steps = (await self.call("GET", key + "/steps?group=tools"))[1]["items"]
        self.assertEqual(len(steps), 2)
        self.assertEqual((await self.call("GET", key + "/steps/" + steps[0]["id"]))[1]["text"], "attempt 1")
        self.assertEqual((await self.call("GET", key))[1]["attempt"], 2)

    async def test_path_views_and_model_catalog_do_not_start_a_role(self):
        await self.invite()
        host = (await self.call("GET", "host/workspaces?memberId=reader"))[1]
        self.assertEqual(host["total"], 1)
        self.assertEqual(host["items"][0]["roomName"], "test")
        self.assertEqual(host["items"][0]["displaySource"], "configuration")
        self.assertEqual(
            (await self.call("GET", "host/runtimes/openai/models"))[1]["source"], "configuredProfiles"
        )
        self.assertEqual(self.n, 0)
        folder = self.root / "second/sub"
        folder.rename(self.root / "second/moved")
        w = (await self.call("GET", self.room + "/members/reader/workspace"))[1]
        self.assertFalse(w["available"])
        code, data = await self.call("POST", self.room + "/members/reader/start")
        self.assertEqual((code, data["code"]), (409, "workspace_unavailable"))
        self.assertEqual(self.n, 0)

    async def test_custom_role_relay_and_per_project_minutes(self):
        await self.invite(mid="one", pid=self.pp[0])
        await self.invite(mid="two", pid=self.pp[1])
        await self.call(
            "POST",
            self.room + "/messages",
            {
                "clientMessageId": "relay-custom",
                "mode": "relay",
                "recipients": ["one", "two"],
                "body": "share",
                "relay": {"handoffLimit": 2, "doneWhen": "汇总"},
            },
        )
        for _ in range(150):
            snap = (await self.call("GET", self.room))[1]
            if snap["task"]["status"] == "awaitingUser" and len(snap["minutes"]) == 4:
                break
            await asyncio.sleep(0.02)
        self.assertEqual([h["from"] for h in snap["task"]["chain"]], ["one", "two"])
        participants = {n["authorId"]: n for n in snap["minutes"] if n["track"] == "participant"}
        self.assertEqual(participants["one"]["gitProjectId"], self.pp[0])
        self.assertEqual(participants["two"]["gitProjectId"], self.pp[1])
        self.assertTrue(
            all(
                m["processRef"]["turnKey"] == m["id"]
                for m in snap["messages"]
                if m["authorId"] in participants
            )
        )
        self.assertEqual(
            (await self.call("GET", "host/workspaces?projectId=" + self.pp[1]))[1]["items"][0]["memberId"],
            "two",
        )
