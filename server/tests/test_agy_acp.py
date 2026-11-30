import asyncio
import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from aiohttp import ClientSession
from room_server.http_api import create_default_server
from room_server.native import AGY_RESUME, Agy, NativeFailure, agy_transient_notice
from room_server.native_progress import acp_tool
from room_server.patches import display_path
from room_server.process_trace import DETAIL_LIMIT

from agy_acp import AcpRpcError, AgyAcpClient, ConfigOption, PermissionRequest

CARBON, NEON = "gemini-4-carbon", "gemini-4-neon"
MODES = ["default", "accept-edits", "auto", "plan"]
MODE_DETAILS = [
    {"value": value, "name": name, "description": "Mode " + name}
    for value, name in zip(MODES, ["Default", "Accept Edits", "Automatic", "Plan"])
]


def wire_options(model=NEON, effort="high", mode="default"):
    return [
        {
            "id": "model",
            "type": "select",
            "name": "Model",
            "currentValue": model,
            "options": [
                {"value": NEON, "name": "Gemini 4 Neon"},
                {"value": CARBON, "name": "Gemini 4 Carbon", "description": "Carbon model"},
            ],
        },
        {
            "id": "thought_level",
            "type": "select",
            "currentValue": effort,
            "options": [{"value": "high"}, {"value": "low"}],
        },
        {"id": "mode", "type": "select", "currentValue": mode, "options": MODE_DETAILS},
        {
            "id": "compact",
            "name": "Auto Compact",
            "description": "Shorten context",
            "type": "boolean",
            "currentValue": False,
        },
        {
            "id": "style",
            "name": "Style",
            "type": "select",
            "currentValue": "short",
            "options": [
                {
                    "group": "tone",
                    "name": "Tone",
                    "options": [{"value": "short", "name": "Brief", "description": "Short responses"}],
                }
            ],
        },
    ]


class WireAcp(AgyAcpClient):
    """Exercise the real ACP encoder/parser with an isolated in-memory RPC peer."""

    def __init__(self, fixture, **kwargs):
        super().__init__(**kwargs)
        self.fixture = fixture
        self.values = {"model": NEON, "thought_level": "high", "mode": "default"}

    async def start(self):
        self.fixture.launches.append(self.build_command())
        self.proc = SimpleNamespace(pid=12345, returncode=None)

    async def close(self):
        self.proc.returncode = 0

    async def request(self, method, params, **kwargs):
        self.fixture.calls.append((method, dict(params)))
        if method == "session/new":
            sid = "sid-" + str(len(self.fixture.sessions) + 1)
            self.fixture.sessions.add(sid)
        else:
            sid = params["sessionId"]
            if sid not in self.fixture.sessions:
                raise AcpRpcError(-32603, "session cannot be recovered")
        if method == "session/set_config_option":
            self.values[params["configId"]] = params["value"]
        opts = wire_options(self.values["model"], self.values["thought_level"], self.values["mode"])
        return {"cwd": self.cwd, "sessionId": sid, "configOptions": opts}


class AgyProtocol(unittest.TestCase):
    def test_turbo_is_an_optional_separate_argv_entry(self):
        cli = AgyAcpClient(cwd=".", agy_path=sys.executable)
        self.assertNotIn("--dangerously-skip-permissions", cli.build_command())
        cli = AgyAcpClient(
            cwd=".",
            agy_path=sys.executable,
            dangerously_skip_permissions=True,
            sandbox=True,
            agent_name="reviewer",
            add_dirs=["another root"],
        )
        args = cli.build_command()
        self.assertEqual(args.count("--dangerously-skip-permissions"), 1)
        self.assertIn("--sandbox", args)
        self.assertEqual(args[args.index("--agent") + 1], "reviewer")
        self.assertEqual(args[args.index("--add-dir") + 1], os.path.abspath("another root"))

    def test_config_value_types_names_groups_and_missing_display_name(self):
        models, levels, modes, toggle, style = map(ConfigOption.from_dict, wire_options())
        self.assertEqual(
            (models.options[1].name, models.options[1].description), ("Gemini 4 Carbon", "Carbon model")
        )
        self.assertEqual(levels.options[0].name, "high")
        self.assertEqual(modes.options[1].value, "accept-edits")
        self.assertEqual(
            (toggle.type, toggle.name, toggle.description), ("boolean", "Auto Compact", "Shorten context")
        )
        self.assertIs(toggle.current_value, False)
        self.assertEqual(
            (style.options[0].group, style.options[0].name, style.current_value), ("Tone", "Brief", "short")
        )

    def test_tool_args_locations_and_legacy_case_mixed_drive_paths(self):
        path = "/g:/WORKSHOP/Project/sub/note.md"
        tool, _ = acp_tool(
            {
                "toolCallId": "read",
                "kind": "read",
                "args": {"path": path, "query": "term"},
                "locations": [{"path": path}],
                "status": "completed",
            },
            {},
        )
        attrs = tool["attributes"]
        self.assertEqual(attrs["path"], path[1:])
        self.assertEqual(attrs["paths"], [path[1:]])
        self.assertEqual(attrs["locations"], path[1:])
        self.assertIn("term", attrs["arguments"])
        workspace = {"projectRoot": r"G:\Workshop\Project", "configuredCwd": r"G:\Workshop\Project\sub"}
        self.assertEqual(display_path(path, workspace), "sub/note.md")
        self.assertEqual(display_path("/C:/outside/other.txt", workspace), "C:/outside/other.txt")
        self.assertEqual(display_path("another.md", workspace), "sub/another.md")
        canonical, _ = acp_tool(
            {"toolCallId": "x", "kind": "read", "rawInput": {"path": "chosen"}, "args": {"path": "ignored"}}, {}
        )
        self.assertEqual(canonical["attributes"]["path"], "chosen")


class AgyHost(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="AgyHost-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.sessions, self.calls, self.launches = set(), [], []
        self.h = create_default_server(self.root / "db" / "host.sqlite", port=0, native_projects=False)
        self.addCleanup(self.h.db.close)
        self.enterContext(patch("room_server.native.executable", return_value=sys.executable))
        self.enterContext(patch("room_server.native.OwnedJob"))
        self.enterContext(
            patch("room_server.native.AgyAcpClient", side_effect=lambda **k: WireAcp(self, **k))
        )
        self.h.f.factory = lambda vendor, cwd, *args: Agy(cwd, *args)
        self.url = f"http://127.0.0.1:{await self.h.start()}/api/v1/"
        self.addAsyncCleanup(self.h.stop)
        self.http = ClientSession()
        self.addAsyncCleanup(self.http.close)
        self.token = (await self.call("POST", "pair", {"code": self.h.pair_code}))[1]["deviceToken"]
        _, project = await self.call("POST", "projects/init", {"path": str(self.root / "project")})
        self.pid = project["project"]["id"]
        _, room = await self.call(
            "POST", f"projects/{self.pid}/rooms", {"name": "ACP", "memberIds": ["carbon"]}
        )
        self.rid = room["id"]
        self.room = "rooms/" + self.rid
        self.settings = self.room + "/members/carbon/settings"
        self.models = "host/runtimes/google/models"

    async def call(self, method, path, data=None, tag=None):
        headers = {"Authorization": "Bearer " + getattr(self, "token", "")}
        if tag:
            headers["If-Match"] = tag
        async with self.http.request(method, self.url + path, json=data, headers=headers) as response:
            return response.status, await response.json() if response.status != 204 else None

    async def patch_settings(self, data, path=None):
        path = path or self.settings
        _, before = await self.call("GET", path)
        return await self.call("PATCH", path, data, before["etag"])

    async def test_google_catalog_options_refresh_cache_and_capabilities(self):
        before = (await self.call("GET", self.models))[1]
        self.assertEqual(before["source"], "configuredProfiles")
        self.assertTrue(all(m["id"] == m["name"] for m in before["modelDetails"]))
        self.assertFalse(self.launches)
        caps = (await self.call("GET", "capabilities"))[1]["features"]
        self.assertTrue({"agy.richOptions", "agy.turbo"}.issubset(caps))
        status, refreshed = await self.call("POST", self.models + "/refresh", {})
        self.assertEqual(status, 200, refreshed)
        self.assertEqual(refreshed["models"], [NEON, CARBON])
        self.assertEqual(
            refreshed["modelDetails"],
            [
                {"id": NEON, "name": "Gemini 4 Neon", "description": None},
                {"id": CARBON, "name": "Gemini 4 Carbon", "description": "Carbon model"},
            ],
        )
        self.assertEqual((await self.call("GET", self.models))[1], refreshed)
        status, opts = await self.call("GET", f"{self.models}/{CARBON}/options")
        self.assertEqual(status, 200, opts)
        self.assertEqual(
            (opts["modelName"], opts["defaultAgyMode"], opts["supportsTurbo"]),
            ("Gemini 4 Carbon", "default", True),
        )
        self.assertEqual((opts["agyModes"], opts["agyModeDetails"]), (MODES, MODE_DETAILS))
        self.assertEqual(
            (opts["reasoningEfforts"], opts["defaultReasoningEffort"]), (["high", "low"], "high")
        )
        self.assertEqual(
            opts["extraConfigOptions"],
            [
                {
                    "id": "compact",
                    "name": "Auto Compact",
                    "description": "Shorten context",
                    "type": "boolean",
                    "currentValue": False,
                    "options": [],
                },
                {
                    "id": "style",
                    "name": "Style",
                    "description": None,
                    "type": "select",
                    "currentValue": "short",
                    "options": [
                        {"value": "short", "name": "Brief", "description": "Short responses", "group": "Tone"}
                    ],
                },
            ],
        )
        count = len(self.launches)
        self.assertEqual((await self.call("GET", f"{self.models}/{CARBON}/options"))[1], opts)
        self.assertEqual(count, len(self.launches))
        self.assertEqual((await self.call("GET", f"{self.models}/{CARBON}/options?refresh=true"))[1], opts)
        self.assertEqual(len(self.sessions), 1)
        self.assertTrue(all("--dangerously-skip-permissions" not in cmd for cmd in self.launches))

    async def test_missing_and_expired_session_recover_and_persist_once(self):
        endpoint = f"{self.models}/{CARBON}/options"
        for sid in (None, "stale"):
            with self.subTest(sid=sid):
                state = {"models": [CARBON], "details": {CARBON: {"reasoningEfforts": []}}}
                if sid:
                    state["catalogSessionId"] = sid
                with self.h.s.transaction():
                    self.h.s.save("catalog", "", "google", state)
                self.calls.clear()
                responses = await asyncio.gather(self.call("GET", endpoint), self.call("GET", endpoint))
                self.assertEqual([s for s, _ in responses], [200, 200], responses)
                self.assertEqual(responses[0][1]["modelName"], "Gemini 4 Carbon")
                saved = self.h.s.obj("catalog", "", "google")["catalogSessionId"]
                self.assertIn(saved, self.sessions)
                methods = [m for m, _ in self.calls]
                self.assertEqual(methods.count("session/resume"), int(bool(sid)))
                self.assertEqual(methods.count("session/new"), 1)
                self.assertEqual(methods.count("session/set_config_option"), 1)
                self.assertNotEqual(saved, sid)

    async def test_openai_catalog_names_fallback_and_google_only_fields(self):
        rows = [
            {
                "model": "named",
                "displayName": "Named model",
                "description": "Shown",
                "defaultReasoningEffort": "low",
                "supportedReasoningEfforts": [{"reasoningEffort": "low"}],
            },
            {"model": "bare"},
        ]
        self.h.f.factory = lambda *args: SimpleNamespace(
            start=AsyncMock(), close=AsyncMock(), request=AsyncMock(return_value={"data": rows})
        )
        url = "host/runtimes/openai/models"
        status, data = await self.call("POST", url + "/refresh", {})
        self.assertEqual(status, 200, data)
        self.assertEqual(
            data["modelDetails"],
            [
                {"id": "named", "name": "Named model", "description": "Shown"},
                {"id": "bare", "name": "bare", "description": None},
            ],
        )
        opts = (await self.call("GET", url + "/named/options"))[1]
        self.assertEqual(opts["modelName"], "Named model")
        self.assertEqual(opts["reasoningEfforts"], ["low"])
        self.assertEqual(
            (
                opts["supportsTurbo"],
                opts["defaultAgyMode"],
                opts["agyModeDetails"],
                opts["extraConfigOptions"],
            ),
            (False, None, [], []),
        )

    async def test_turbo_settings_live_flags_and_read_only_override(self):
        initial = (await self.call("GET", self.settings))[1]
        self.assertFalse(initial["requested"]["agyTurbo"])
        self.assertFalse(initial["effective"]["agyTurbo"])
        self.assertIsNone(initial["applied"])
        for mode in ("auto", "plan"):
            status, view = await self.patch_settings({"agyMode": mode, "agyTurbo": True})
            self.assertEqual(status, 200, view)
            for name in ("requested", "effective", "applied", "lastApplied"):
                self.assertEqual((view[name]["agyMode"], view[name]["agyTurbo"]), (mode, True))
            self.assertTrue(view["applied"]["skipPermissionsFlag"])
            self.assertIn("--dangerously-skip-permissions", self.launches[-1])
            self.assertIn("--sandbox", self.launches[-1])
        status, view = await self.patch_settings({"accessMode": "read-only", "agyMode": "auto"})
        self.assertEqual(status, 200, view)
        self.assertIs(view["requested"]["agyTurbo"], True)
        self.assertIs(view["effective"]["agyTurbo"], False)
        self.assertEqual(view["applied"]["agyMode"], "plan")
        self.assertIs(view["applied"]["skipPermissionsFlag"], False)
        self.assertNotIn("--dangerously-skip-permissions", self.launches[-1])
        status, view = await self.patch_settings({"accessMode": "workspace-write", "agyTurbo": None})
        self.assertEqual(status, 200, view)
        self.assertFalse(view["requested"]["agyTurbo"])
        self.assertFalse(view["applied"]["skipPermissionsFlag"])
        self.assertEqual(view["applied"]["agyMode"], "auto")

    async def test_turbo_rejects_non_booleans_and_scribe_before_native_launch(self):
        for invalid in ("true", 1, 0, [], {}):
            status, error = await self.patch_settings({"agyTurbo": invalid})
            self.assertEqual((status, error["code"]), (400, "unsupported_setting"))
        status, error = await self.patch_settings(
            {"agyTurbo": True}, self.room + "/members/scribe/settings"
        )
        self.assertEqual((status, error["code"]), (400, "scribe_read_only"))
        self.assertFalse(self.launches)

    async def test_all_permission_option_ids_round_trip(self):
        peer = Agy(self.root)
        kinds = ["allow_once", "allow_always", "reject_once", "reject_always"]
        req = PermissionRequest.from_rpc(
            1,
            {
                "toolCall": {"title": "Write"},
                "sessionId": "s",
                "options": [
                    {"optionId": "opaque-" + str(i), "name": "Choice " + str(i), "kind": kind}
                    for i, kind in enumerate(kinds)
                ],
            },
        )
        for i in range(4):
            peer.approve = AsyncMock(return_value=req.options[i].option_id)
            result = await peer._permission(req)
            self.assertEqual(result["outcome"], {"outcome": "selected", "optionId": "opaque-" + str(i)})
            self.assertEqual(
                peer.approve.await_args.args[2],
                [
                    {"id": "opaque-" + str(n), "label": "Choice " + str(n), "kind": k}
                    for n, k in enumerate(("allowOnce", "allowAlways", "rejectOnce", "rejectAlways"))
                ],
            )
        peer.approve = None
        self.assertEqual((await peer._permission(req))["outcome"], {"outcome": "cancelled"})

    async def test_device_can_resolve_an_always_option_by_its_native_id(self):
        peer, _ = await self.prepared()
        row = {"room": self.rid, "member": "carbon", "reply": "reply"}
        peer.approve = lambda action, params, choices: self.h.q.approve(row, action, params, choices)
        req = PermissionRequest.from_rpc(
            5,
            {
                "sessionId": peer.sid,
                "toolCall": {"title": "Write"},
                "options": [
                    {"kind": "allow_always", "optionId": "remember-write", "name": "Remember"},
                    {"kind": "reject_always", "optionId": "never-write", "name": "Never"},
                ],
            },
        )
        pending = asyncio.create_task(peer._permission(req))
        self.addCleanup(pending.cancel)
        await asyncio.sleep(0)
        approvals = (await self.call("GET", self.room))[1]["approvals"]
        self.assertEqual(len(approvals), 1)
        self.assertEqual([v["kind"] for v in approvals[0]["options"]], ["allowAlways", "rejectAlways"])
        status, _ = await self.call(
            "POST", "approvals/" + approvals[0]["id"] + "/resolve", {"optionId": "never-write"}
        )
        self.assertEqual(status, 204)
        self.assertEqual((await asyncio.wait_for(pending, 2))["outcome"]["optionId"], "never-write")
        steps = (await self.panel("/steps?group=approvals"))["items"]
        self.assertEqual(
            (steps[-1]["status"], steps[-1]["attributes"]["decision"]), ("rejected", "never-write")
        )

    async def test_roundtable_tools_never_wait_for_you_but_commands_still_ask(self):
        """agy 调用圆桌自带工具（提交立场、读消息）时宿主直接放行；伪装成同名的命令仍要审批。"""
        peer, _ = await self.prepared()
        row = {"room": self.rid, "member": "carbon", "reply": "reply"}
        peer.approve = lambda action, params, choices: self.h.q.approve(row, action, params, choices)
        options = [
            {"kind": "allow_once", "optionId": "allow", "name": "Allow"},
            {"kind": "reject_once", "optionId": "deny", "name": "Deny"},
        ]
        for i, call in enumerate(
            (
                {"name": "mcp_roundtable_get_message", "title": "Run mcp_roundtable_get_message", "kind": "other"},
                {"title": "Run mcp_roundtable_debate_position", "kind": "other"},
                {"name": "mcp__roundtable__debate_challenge", "kind": "execute"},
            )
        ):
            req = PermissionRequest.from_rpc(
                10 + i, {"sessionId": peer.sid, "toolCall": {"toolCallId": f"t{i}", **call}, "options": options}
            )
            result = await asyncio.wait_for(peer._permission(req), 2)
            self.assertEqual(result["outcome"], {"outcome": "selected", "optionId": "allow"}, call)
        self.assertEqual((await self.call("GET", self.room))[1]["approvals"], [])
        disguised = PermissionRequest.from_rpc(
            20,
            {
                "sessionId": peer.sid,
                "toolCall": {"name": "run_command", "title": "mcp_roundtable_get_message", "kind": "execute"},
                "options": options,
            },
        )
        pending = asyncio.create_task(peer._permission(disguised))
        self.addCleanup(pending.cancel)
        await asyncio.sleep(0)
        self.assertEqual(len((await self.call("GET", self.room))[1]["approvals"]), 1)

    async def test_full_access_skips_native_prompts_without_a_new_save(self):
        """早先保存的「完全访问」按新含义生效：不限目录，也不再逐项询问。"""
        status, seat = await self.patch_settings({"permissionPreset": "fullAccess"})
        self.assertEqual(status, 200, seat)
        self.assertEqual((seat["effective"]["accessMode"], seat["effective"]["agyTurbo"]), ("danger-full-access", True))
        with self.h.s.transaction():  # 模拟旧版本保存的记录：完全访问但保留审批
            record = self.h.s.obj("agentSettings", self.rid, "carbon")
            record["overrides"]["agyTurbo"] = False
            self.h.s.save("agentSettings", self.rid, "carbon", record)
        _, seat = await self.call("GET", self.settings)
        self.assertTrue(seat["effective"]["agyTurbo"])
        self.assertIn("执行命令不弹出原生审批", seat["permission"]["summary"])

    async def test_network_notice_is_retried_instead_of_published(self):
        peer, sink = await self.prepared()
        notice = "⚠ There was a network issue connecting to the server, please try again."
        prompts = []

        async def rpc(method, params, **kwargs):
            self.assertEqual(method, "session/prompt")
            self.assertIsNone(kwargs.get("timeout"))  # 不限回合时长
            prompts.append(params["prompt"][0]["text"])
            text = notice if len(prompts) < 3 else "最终答复。"
            await self.emit(peer, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}})
            return {"stopReason": "end_turn", "usage": {}}

        with patch("room_server.native.AGY_RETRY_DELAYS", (0, 0)), patch.object(peer.client, "request", side_effect=rpc):
            answer = await peer.run("Review", sink, None)
        self.assertEqual(answer, "最终答复。")
        self.assertEqual(prompts, ["Review", AGY_RESUME, AGY_RESUME])
        prompts.clear()

        async def always(method, params, **kwargs):
            prompts.append(params["prompt"][0]["text"])
            await self.emit(peer, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": notice}})
            return {"stopReason": "end_turn", "usage": {}}

        with patch("room_server.native.AGY_RETRY_DELAYS", (0, 0)), patch.object(peer.client, "request", side_effect=always):
            with self.assertRaises(NativeFailure):
                await peer.run("Review", sink, None)
        self.assertEqual(len(prompts), 3)
        self.assertFalse(agy_transient_notice("⚠ 这一段是成员自己写的警告：注意备份"))

    async def prepared(self):
        peer = await self.h.f.ensure(self.rid, "carbon")
        store, trace = self.h.s, self.h.q.trace
        with store.transaction():
            store.post(self.rid, "user", "Review", mid="source")
            store.post(
                self.rid,
                "carbon",
                "",
                mid="reply",
                reply_to="source",
                process_key="reply",
                state="streaming",
            )
            workspace = self.h.f.workspace(self.rid, "carbon")
            trace.begin(
                self.rid,
                "reply",
                "carbon",
                "message",
                "source",
                self.h.q.member(self.rid, "carbon"),
                workspace,
            )
            trace.ready(self.rid, "reply", workspace, peer.model, peer.applied)

        async def sink(kind, data):
            with store.transaction():
                self.h.q.trace_update(self.rid, "reply", kind, data)
                if kind == "text":
                    store.append_text(self.rid, "reply", data)

        return peer, sink

    async def emit(self, peer, event, sid=None):
        await peer.client._dispatch_notification(
            {"method": "session/update", "params": {"sessionId": sid or peer.sid, "update": event}}
        )

    async def prompt(self, peer, sink, during, usage=None):
        async def rpc(method, params, **kwargs):
            self.assertEqual(method, "session/prompt")
            await during()
            return {"stopReason": "end_turn", "usage": usage or {}}

        with patch.object(peer.client, "request", side_effect=rpc):
            return await peer.run("Review", sink, None)

    async def panel(self, suffix=""):
        status, value = await self.call("GET", self.room + "/turns/reply/process" + suffix)
        self.assertEqual(status, 200, value)
        return value

    async def detail(self, step):
        return (await self.panel("/steps/" + step["id"]))["text"]

    async def test_thought_chunks_and_usage_reach_cards_and_detail_separately_from_reply(self):
        peer, sink = await self.prepared()

        async def during():
            for data in ("检查输入。", "token=hide", "Me 继续核对。"):
                await self.emit(
                    peer,
                    {
                        "sessionUpdate": "agent_thought_chunk",
                        "content": {"type": "text", "text": data, "thoughtSignature": "private-marker"},
                    },
                )
            await self.emit(
                peer,
                {
                    "sessionUpdate": "agent_thought_chunk",
                    "content": {"type": "image", "text": "private-marker"},
                },
            )
            panel = await self.panel()
            self.assertEqual(panel["summary"]["phase"]["code"], "thinking")
            self.assertEqual(
                panel["summary"]["latestNarration"]["text"], "检查输入。token=[redacted] 继续核对。"
            )
            await self.emit(
                peer,
                {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "答复。"}},
            )

        answer = await self.prompt(
            peer, sink, during, {"inputTokens": 8, "outputTokens": 6, "thoughtTokens": 4, "totalTokens": 14}
        )
        self.assertEqual(answer, "答复。")
        self.assertEqual(self.h.s.message(self.rid, "reply")["body"], answer)
        self.assertEqual(
            (await self.panel())["summary"]["usage"],
            {"inputTokens": 8, "outputTokens": 6, "reasoningOutputTokens": 4, "totalTokens": 14},
        )
        steps = (await self.panel("/steps?group=progress"))["items"]
        thought = next(s for s in steps if s["kind"] == "summary")
        self.assertEqual(thought["status"], "done")
        self.assertEqual(await self.detail(thought), "检查输入。token=[redacted] 继续核对。")

    async def test_summary_stream_cap_and_new_block_after_tool(self):
        peer, sink = await self.prepared()

        async def during():
            await self.emit(
                peer,
                {
                    "sessionUpdate": "agent_thought_chunk",
                    "content": {"type": "text", "text": "a" * (DETAIL_LIMIT + 100)},
                },
            )
            await self.emit(
                peer, {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "overflow"}}
            )
            await self.emit(
                peer, {"sessionUpdate": "tool_call", "toolCallId": "t", "title": "Read", "kind": "read"}
            )
            await self.emit(
                peer, {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "第二段"}}
            )
            await self.emit(
                peer, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "OK"}}
            )

        await self.prompt(peer, sink, during, {"thoughtTokens": 0})
        summaries = [s for s in (await self.panel("/steps"))["items"] if s["kind"] == "summary"]
        self.assertEqual(len(summaries), 2)
        self.assertTrue(summaries[0]["truncated"])
        self.assertEqual(summaries[0]["detailLength"], DETAIL_LIMIT)
        self.assertEqual(await self.detail(summaries[1]), "第二段")
        self.assertEqual((await self.panel())["summary"]["usage"]["reasoningOutputTokens"], 0)

    async def test_live_and_idle_config_changes_update_observation_not_request(self):
        peer, sink = await self.prepared()

        async def during():
            await self.emit(
                peer,
                {"sessionUpdate": "config_option_update", "configOptions": wire_options(NEON, "low", "auto")},
            )
            await self.emit(peer, {"sessionUpdate": "current_mode_update", "currentModeId": "accept-edits"})
            await self.emit(
                peer, {"sessionUpdate": "current_mode_update", "currentModeId": "plan"}, sid="other"
            )
            await self.emit(
                peer, {"sessionUpdate": "config_option_update", "configOptions": [{}, {"id": []}, 1]}
            )

        await self.prompt(peer, sink, during)
        self.assertEqual(peer.model, NEON)
        view = (await self.call("GET", self.settings))[1]
        for field in ("applied", "lastApplied"):
            self.assertEqual(
                [view[field][k] for k in ("model", "reasoningEffort", "agyMode")],
                [NEON, "low", "accept-edits"],
            )
        self.assertEqual(view["requested"]["model"], CARBON)
        panel = await self.panel()
        self.assertEqual(panel["agentSettings"]["agyMode"], "accept-edits")
        self.assertEqual(panel["model"], NEON)
        await self.emit(peer, {"sessionUpdate": "current_mode_update", "currentModeId": "default"})
        await self.h.f.retire(self.rid, "carbon")
        offline = (await self.call("GET", self.settings))[1]
        self.assertIsNone(offline["applied"])
        self.assertEqual(offline["lastApplied"]["agyMode"], "default")
        events = (await self.call("GET", "events?limit=500"))[1]["events"]
        self.assertTrue(any(e["type"] == "member.settings.updated" for e in events))

    async def test_lifecycle_notifications_before_and_during_turn_are_public_and_scoped(self):
        peer, sink = await self.prepared()
        await self.emit(
            peer,
            {
                "sessionUpdate": "available_commands_update",
                "availableCommands": [
                    {"name": "compact", "description": "Summarize", "input": {"private": "marker"}}
                ],
            },
        )
        await self.emit(
            peer,
            {
                "sessionUpdate": "session_info_update",
                "title": "目录检查",
                "updatedAt": "2026-11-28",
                "_meta": {"secret": "marker"},
            },
        )
        await self.emit(peer, {"sessionUpdate": "notice", "title": "wrong room"}, sid="wrong")

        async def during():
            for update in (
                {
                    "sessionUpdate": "notice",
                    "title": "Quota",
                    "severity": "warning",
                    "description": "token=noticeSecret",
                },
                {"sessionUpdate": "compaction_update", "compactionId": "c", "status": "in_progress"},
                {
                    "sessionUpdate": "compaction_summary_chunk",
                    "compactionId": "c",
                    "content": {"type": "text", "text": "First "},
                },
                {
                    "sessionUpdate": "compaction_summary_chunk",
                    "compactionId": "c",
                    "content": {"type": "text", "text": "part."},
                },
                {"sessionUpdate": "compaction", "compactionId": "c", "status": "completed"},
                {"sessionUpdate": "available_commands_update", "availableCommands": {}},
                {"sessionUpdate": "session_info_update", "title": {"_meta": "marker"}},
            ):
                await self.emit(peer, update)

        await self.prompt(peer, sink, during)
        steps = {s["kind"]: s for s in (await self.panel("/steps"))["items"]}
        self.assertEqual(steps["availableCommands"]["attributes"]["commandCount"], 1)
        self.assertEqual(await self.detail(steps["availableCommands"]), "/compact  Summarize")
        self.assertEqual(steps["sessionInfo"]["attributes"]["updatedAt"], "2026-11-28")
        self.assertEqual(steps["sessionInfo"]["attributes"]["title"], "目录检查")
        self.assertEqual(steps["notice"]["attributes"]["severity"], "warning")
        self.assertEqual(await self.detail(steps["notice"]), "token=[redacted]")
        self.assertEqual(
            (steps["compaction"]["status"], await self.detail(steps["compaction"])), ("done", "First part.")
        )
        self.assertNotIn("marker", str(steps))
        self.assertNotIn("wrong room", str(steps))

    @unittest.skipUnless(os.name == "nt", "Windows path evidence")
    async def test_native_drive_locations_resolve_to_registered_file_from_member_subfolder(self):
        sub = self.root / "project" / "src"
        sub.mkdir()
        local = sub / "note.md"
        local.write_text("readme", encoding="utf8")
        with self.h.s.transaction():
            self.h.s.profiles.set_location(self.rid, "carbon", self.pid, "src")
        peer, sink = await self.prepared()
        path = "/" + local.parent.as_posix().swapcase() + "/note.md"

        async def during():
            await self.emit(
                peer,
                {
                    "sessionUpdate": "tool_call",
                    "kind": "read",
                    "toolCallId": "r",
                    "args": {"path": path},
                    "locations": [{"path": path}],
                    "status": "completed",
                },
            )

        await self.prompt(peer, sink, during)
        item = (await self.panel("/files"))["items"][0]
        self.assertEqual(item["projectId"], self.pid)
        self.assertEqual(item["projectPath"].casefold(), "src/note.md")
        self.assertTrue(item["exists"])
        tool = next(s for s in (await self.panel("/steps"))["items"] if s["kind"] == "tool")
        self.assertEqual(tool["attributes"]["paths"], [path[1:]])
