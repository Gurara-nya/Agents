"""Composer integration tests: real paired HTTP/WS and SQLite, local synthetic provider endpoints."""

import asyncio
import json
import os
import sys
import tempfile
import unittest
from collections import deque
from pathlib import Path
from unittest.mock import patch

from room_server.autocomplete_keys import HostKeys
from room_server.file_store import ApiError


@unittest.skipUnless(sys.platform == "linux", "Linux host key permissions")
class LinuxHostKeys(unittest.TestCase):
    def test_private_key_survives_restart_and_is_bound_to_provider(self):
        with tempfile.TemporaryDirectory() as tmp:
            keys = HostKeys(tmp)
            blob = keys.protect("fixture-secret", "alpha")
            self.assertEqual(keys.path.stat().st_mode & 0o777, 0o600)
            self.assertNotIn(b"fixture-secret", blob)
            reopened = HostKeys(tmp)
            self.assertEqual(reopened.unprotect(blob, "alpha"), "fixture-secret")
            with self.assertRaises(ApiError):
                reopened.unprotect(blob, "beta")
            keys.path.chmod(0o644)
            with self.assertRaises(ApiError):
                reopened.unprotect(blob, "alpha")

from aiohttp import ClientSession, web
from room_server.autocomplete_catalog import PROVIDERS, defaults
from room_server.autocomplete_context import scan_workspace
from room_server.autocomplete_fim import (
    _extract_anchor_window,
    anchored_completion,
    clean_insertion,
    redact,
)
from room_server.autocomplete_providers import build_request
from room_server.http_api import create_default_server
from room_server.models import BoardItemStatus


class SentenceAnchoring(unittest.TestCase):
    def test_bounded_exact_anchor_preserves_cursor(self):
        for prefix in (
            "short sentence ",
            "前一行\r\n请保留空格 ",
            "长" * 200 + "。现在检查",
            "word " * 100 + "🙂",
        ):
            before, anchor = _extract_anchor_window(prefix)
            self.assertEqual(before + anchor, prefix)
            self.assertLessEqual(len(anchor), 90)
        self.assertEqual(_extract_anchor_window("x" * 150 + "。现在检查")[1], "现在检查")
        self.assertEqual(_extract_anchor_window("hello\n")[1], "")
        prefix = "先检查配置"
        reply = json.dumps({"sentence": prefix + "配置 是 否 正 常及日志"}, ensure_ascii=False)
        self.assertEqual(anchored_completion(reply, prefix, prefix, "及日志"), "是否正常")
        fenced = (
            "\x60\x60\x60json\n" + json.dumps({"sentence": "please review this file"}) + "\n\x60\x60\x60"
        )
        self.assertEqual(anchored_completion(fenced, "please", "please", " file later"), " review this")
        self.assertEqual(clean_insertion("检查", "。", " 这 个 文件。"), "这个文件")

    def test_never_answers_or_accepts_unanchored_prose(self):
        prefix = "帮我检查"
        for reply in (
            "当然可以",
            "not JSON",
            json.dumps({"text": prefix + "这个函数"}),
            json.dumps([]),
            json.dumps({"sentence": "这里" + prefix + "这个函数"}),
            json.dumps({"sentence": " " + prefix + "文本"}),
            json.dumps({"sentence": prefix + " Sure, here is the answer"}),
            json.dumps({"sentence": prefix + "好的，我来解释"}),
            json.dumps({"sentence": prefix + "当然可以，以下是答案"}),
        ):
            self.assertEqual(anchored_completion(reply, prefix, prefix, ""), "")
        self.assertNotIn("secret-value", redact("Authorization: Bearer secret-value"))
        self.assertNotIn("ghp_abcdefghijklmn", redact("ghp_abcdefghijklmn"))

    def test_openai_family_options(self):
        cfg = defaults()
        for model in (
            "gpt-5.4-mini",
            "gpt-5.4-nano",
            "gpt-5.4",
            "gpt-5-mini",
            "gpt-4.1-mini",
            "gpt-4o-mini",
        ):
            cfg["providers"]["openai"]["model"] = model
            endpoint, body = build_request(cfg, "s", "u")
            self.assertTrue(endpoint.endswith("/v1/chat/completions"))
            if model.startswith("gpt-5"):
                self.assertIn("max_completion_tokens", body)
                self.assertEqual(body["reasoning_effort"], "minimal" if model == "gpt-5-mini" else "none")
            else:
                self.assertNotIn("reasoning_effort", body)
                self.assertEqual(body["max_tokens"], 96)
        cfg.update(reasoningEffort="medium", topP=0.8)
        cfg["providers"]["openai"]["model"] = "gpt-5.4-mini"
        body = build_request(cfg, "s", "u")[1]
        self.assertNotIn("temperature", body)
        self.assertNotIn("top_p", body)


@unittest.skipUnless(os.name == "nt" or sys.platform == "linux", "Requires a supported host key store")
class ComposerApi(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="AgentsComposerQA-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.db_path = self.root / "host/rooms.sqlite3"
        self.client = ClientSession(trust_env=False)
        self.addAsyncCleanup(self.client.close)
        self.queue = deque()
        self.requests = []
        mock = web.Application()
        mock.router.add_route("*", "/{path:.*}", self.upstream)
        self.mock = web.AppRunner(mock, handler_cancellation=True, access_log=None)
        await self.mock.setup()
        await web.TCPSite(self.mock, "127.0.0.1", 0).start()
        self.mock_url = "http://127.0.0.1:" + str(self.mock.addresses[0][1])
        self.addAsyncCleanup(self.mock.cleanup)
        self.host = None
        self.addAsyncCleanup(self.stop_host)
        await self.start_host()
        self.fake_key = "ac-synthetic-qa-secret-553721"

    async def start_host(self):
        self.host = create_default_server(self.db_path, port=0, native_projects=False)
        self.url = f"http://127.0.0.1:{await self.host.start()}/api/v1/"
        await self.host.q.recovery
        if not hasattr(self, "headers"):
            async with self.client.post(
                self.url + "pair", json={"code": self.host.pair_code, "deviceName": "composer QA"}
            ) as response:
                self.headers = {"Authorization": "Bearer " + (await response.json())["deviceToken"]}

    async def stop_host(self):
        if self.host:
            await self.host.stop()
            self.host.db.close()
            self.host = None

    async def api(self, method, path, body=None, extra=None):
        async with self.client.request(
            method, self.url + "autocomplete/" + path, json=body, headers={**self.headers, **(extra or {})}
        ) as res:
            return res.status, await res.json(), res.headers.get("ETag")

    async def ok(self, method, path, body=None, extra=None):
        status, result, _ = await self.api(method, path, body, extra)
        self.assertEqual(status, 200, result)
        return result

    async def upstream(self, req):
        body = await req.json() if req.method == "POST" else None
        self.requests.append((req.method, req.path, dict(req.query), dict(req.headers), body))
        if self.queue:
            handler = self.queue.popleft()
            if callable(handler):
                return await handler(req, body)
            status, payload = handler
            return web.json_response(payload, status=status)
        if req.method != "POST":
            return web.json_response({"unexpected": True}, status=400)
        gemini = "generationConfig" in body
        prompt = body["contents"][0]["parts"][0]["text"] if gemini else body["messages"][-1]["content"]
        anchor = json.loads(prompt)["anchor"]
        text = json.dumps({"sentence": anchor + "边界条件"}, ensure_ascii=False)
        if gemini:
            return web.json_response(
                {
                    "candidates": [
                        {"content": {"parts": [{"thought": True, "text": "private"}, {"text": text}]}}
                    ]
                }
            )
        if req.path.endswith("/api/chat"):
            return web.json_response({"message": {"content": text}})
        return web.json_response({"choices": [{"message": {"content": text}}]})

    async def configure(self, provider="openai", **more):
        base = self.mock_url + ({"gemini": "/v1beta", "ollama": ""}.get(provider, "/v1"))
        profile = {"baseUrl": base}
        if provider != "ollama":
            profile["apiKey"] = self.fake_key
        return await self.ok(
            "PATCH", "settings", {"provider": provider, "providers": {provider: profile}, **more}
        )

    async def test_catalog_auth_schema_and_initial_shape(self):
        for method, path in (
            ("GET", "catalog"),
            ("GET", "settings"),
            ("PATCH", "settings"),
            ("POST", "models"),
            ("POST", "test"),
            ("POST", "predict"),
            ("GET", "stats"),
            ("POST", "events"),
            ("POST", "stats/reset"),
        ):
            async with self.client.request(method, self.url + "autocomplete/" + path) as res:
                self.assertEqual(res.status, 401)
        c = await self.ok("GET", "catalog")
        self.assertEqual(list(c["providers"]), list(PROVIDERS))
        self.assertEqual(
            set(c["providers"]["openai_compat"]["presets"]),
            {"deepseek", "siliconflow", "aliyun", "openrouter", "groq", "custom"},
        )
        self.assertEqual(c["styles"], ["concise", "balanced", "prompt_enhance"])
        self.assertEqual(len(c["reasoningEfforts"]), 5)
        status, cfg, etag = await self.api("GET", "settings")
        self.assertEqual((status, etag, cfg["revision"]), (200, '"ac-1"', 1))
        for k, v in defaults().items():
            if k != "providers":
                self.assertEqual(cfg[k], v)
        self.assertTrue(cfg["providers"]["ollama"]["hasApiKey"])
        for p in cfg["providers"].values():
            self.assertNotIn("apiKey", p)
            self.assertEqual(p["apiKeyMasked"], "")
        async with self.client.get(self.url + "capabilities", headers=self.headers) as r:
            self.assertIn("autocomplete", (await r.json())["features"])
        async with self.client.get(self.url + "openapi.json", headers=self.headers) as r:
            spec = await r.json()
        self.assertEqual(
            sum(len(verbs) for path, verbs in spec["paths"].items() if "/autocomplete/" in path), 9
        )
        self.assertIn("autocomplete.settings.updated", spec["x-websocket-events"])

    async def test_secure_patch_cas_event_clear_and_restart(self):
        key = self.fake_key
        cursor = self.host.s.cursor()
        async with self.client.ws_connect(
            self.url + "stream", params={"cursor": str(cursor)}, headers=self.headers
        ) as ws:
            low = await self.ok(
                "PATCH",
                "settings",
                {
                    "debounceMs": 0,
                    "minChars": 0,
                    "maxTokens": 999,
                    "temperature": -2,
                    "topP": 4,
                    "timeoutSec": 100,
                    "contextTurns": -1,
                    "providers": {"openai": {"apiKey": key, "baseUrl": self.mock_url + "/v1/"}},
                },
                {"If-Match": '"ac-1"'},
            )
            frame = await ws.receive_json(timeout=3)
            self.assertEqual((frame["type"], frame["data"]), ("autocomplete.settings.updated", low))
            self.assertNotIn(key, json.dumps(frame))
        self.assertEqual(
            [
                low[k]
                for k in (
                    "debounceMs",
                    "minChars",
                    "maxTokens",
                    "temperature",
                    "topP",
                    "timeoutSec",
                    "contextTurns",
                )
            ],
            [100, 1, 240, 0, 1, 20, 0],
        )
        self.assertEqual(low["providers"]["openai"]["apiKeyMasked"][-4:], key[-4:])
        self.assertEqual(
            (await self.api("PATCH", "settings", {"enabled": False}, {"If-Match": '"ac-1"'}))[0], 412
        )
        high = await self.ok(
            "PATCH",
            "settings",
            {
                "debounceMs": 9000,
                "minChars": 20,
                "maxTokens": 1,
                "temperature": 4,
                "topP": 0,
                "timeoutSec": 1,
                "contextTurns": 99,
                "providers": {"openai": {"apiKey": ""}},
            },
        )
        self.assertEqual(
            [
                high[k]
                for k in (
                    "debounceMs",
                    "minChars",
                    "maxTokens",
                    "temperature",
                    "topP",
                    "timeoutSec",
                    "contextTurns",
                )
            ],
            [1200, 10, 24, 1.2, 0.1, 3, 16],
        )
        for p in self.db_path.parent.iterdir():
            if p.is_file():
                self.assertNotIn(key.encode(), p.read_bytes(), p.name)
        await self.stop_host()
        await self.start_host()
        self.assertEqual(await self.ok("GET", "settings"), high)
        self.assertTrue((await self.ok("POST", "test", {}))["ok"])
        self.assertEqual(self.requests[-1][3]["Authorization"], "Bearer " + key)
        for override in ({"baseUrl": "http://127.0.0.1:9/v1"}, {"proxyUrl": "http://127.0.0.1:9"}):
            result = await self.ok("POST", "test", {"override": override})
            self.assertFalse(result["ok"])
            self.assertNotIn(key, result["error"])
        self.assertEqual(len(self.requests), 1)
        cleared = await self.ok(
            "PATCH", "settings", {"providers": {"openai": {"apiKey": "", "clearApiKey": True}}}
        )
        self.assertFalse(cleared["providers"]["openai"]["hasApiKey"])
        self.assertEqual(cleared["providers"]["openai"]["apiKeyMasked"], "")
        self.assertFalse((await self.ok("POST", "test", {}))["ok"])
        self.assertEqual(
            (
                await self.api(
                    "PATCH", "settings", {"providers": {"openai": {"baseUrl": "https://user:pass@host/v1"}}}
                )
            )[0],
            400,
        )

    async def test_openai_two_downgrades_cap_and_safe_errors(self):
        await self.configure()
        self.queue.extend(
            [
                (400, {"error": {"message": "unsupported reasoning_effort"}}),
                (400, {"error": {"param": "response_format"}}),
            ]
        )
        r = await self.ok("POST", "predict", {"prefix": "检查"})
        self.assertEqual((r["mode"], r["completion"]), ("ai", "边界条件"))
        bodies = [x[4] for x in self.requests]
        self.assertEqual(len(bodies), 3)
        self.assertEqual(bodies[0]["reasoning_effort"], "none")
        self.assertNotIn("reasoning_effort", bodies[1])
        self.assertNotIn("response_format", bodies[2])
        self.assertTrue(all(x[1] == "/v1/chat/completions" for x in self.requests))
        self.queue.extend(
            (400, {"error": {"message": m}})
            for m in ("temperature", "response_format", "reasoning_effort " + self.fake_key)
        )
        bad = await self.ok("POST", "predict", {"prefix": "检查", "forceFresh": True})
        self.assertEqual((bad["mode"], len(self.requests)), ("error", 6))
        self.assertNotIn(self.fake_key, json.dumps(bad))
        self.queue.append((401, {"error": {"message": self.fake_key}}))
        fail = await self.ok("POST", "test")
        self.assertFalse(fail["ok"])
        self.assertNotIn(self.fake_key, json.dumps(fail))
        self.assertEqual(len(self.requests), 7)

    async def test_gemini_budget_retry_and_paginated_model_filter(self):
        await self.configure("gemini", reasoningEffort="low")
        self.queue.extend(
            [
                (400, {"error": {"message": "unknown thinkingConfig"}}),
                (400, {"error": {"message": "invalid responseMimeType"}}),
            ]
        )
        r = await self.ok("POST", "test")
        self.assertTrue(r["ok"])
        self.assertEqual(r["sample"], "边界条件")
        _m, path, q, h, first = self.requests[0]
        self.assertEqual(
            (path, q, h["x-goog-api-key"]),
            ("/v1beta/models/gemini-2.5-flash-lite:generateContent", {}, self.fake_key),
        )
        self.assertEqual(first["generationConfig"]["thinkingConfig"]["thinkingBudget"], 1024)
        prompt = json.loads(first["contents"][0]["parts"][0]["text"])
        self.assertEqual(prompt["anchor"], "帮我检查一下这个函数的")
        self.assertNotIn("thinkingConfig", self.requests[1][4]["generationConfig"])
        self.assertNotIn("responseMimeType", self.requests[2][4]["generationConfig"])
        self.queue.extend(
            [
                (
                    200,
                    {
                        "models": [
                            {"name": "models/embedding-001"},
                            {"name": "models/imagen-x"},
                            {"name": "models/no-chat", "supportedGenerationMethods": ["embedContent"]},
                        ],
                        "nextPageToken": "page2",
                    },
                ),
                (
                    200,
                    {
                        "models": [
                            {"name": "models/gemini-pro", "displayName": "Pro"},
                            {
                                "name": "models/gemini-2.5-flash-lite",
                                "supportedGenerationMethods": ["generateContent"],
                            },
                        ]
                    },
                ),
            ]
        )
        ls = await self.ok("POST", "models")
        self.assertEqual(
            (ls["ok"], ls["count"], ls["endpoint"]), (True, 2, self.mock_url + "/v1beta/models")
        )
        self.assertEqual([x["id"] for x in ls["models"]], ["gemini-2.5-flash-lite", "gemini-pro"])
        self.assertEqual(self.requests[-1][2]["pageToken"], "page2")

    async def test_compatible_presets_overrides_and_auth(self):
        saved = await self.ok(
            "PATCH",
            "settings",
            {"provider": "openai_compat", "providers": {"openai_compat": {"preset": "groq"}}},
        )
        self.assertEqual(saved["providers"]["openai_compat"]["model"], "llama-3.1-8b-instant")
        override = {
            "providers": {
                "openai_compat": {
                    "preset": "custom",
                    "baseUrl": self.mock_url + "/v1",
                    "model": "fast",
                    "apiKey": self.fake_key,
                }
            }
        }
        self.queue.extend(
            [
                (400, {"error": {"message": "max_tokens unsupported; use max_completion_tokens"}}),
                (400, {"error": {"message": "unsupported temperature"}}),
            ]
        )
        result = await self.ok("POST", "test", {"override": override})
        self.assertTrue(result["ok"])
        self.assertEqual(result["model"], "fast")
        self.assertEqual(self.requests[-1][3]["Authorization"], "Bearer " + self.fake_key)
        self.assertIn("max_tokens", self.requests[0][4])
        self.assertIn("max_completion_tokens", self.requests[1][4])
        self.assertNotIn("temperature", self.requests[-1][4])
        self.queue.append(
            (
                200,
                {
                    "data": [
                        {"id": "general"},
                        {"id": "gpt-5.4-mini"},
                        {"id": "tts-1"},
                        {"id": "whisper-1"},
                        {"id": "dall-e-3"},
                        {"id": "embed-small"},
                    ]
                },
            )
        )
        ls = await self.ok(
            "POST",
            "models",
            {"override": {"provider": "openai", "baseUrl": self.mock_url + "/v1", "apiKey": self.fake_key}},
        )
        self.assertEqual([x["id"] for x in ls["models"]], ["gpt-5.4-mini", "general"])
        self.assertEqual(await self.ok("GET", "settings"), saved)
        self.assertEqual((await self.ok("GET", "stats"))["predictions"], 0)

    async def test_ollama_chat_tags_and_downgrade(self):
        await self.configure("ollama", temperature=0.4, topP=0.7, maxTokens=72)
        self.queue.append((400, {"error": "unsupported format"}))
        r = await self.ok("POST", "predict", {"prefix": "请补全", "style": "concise"})
        self.assertEqual((r["mode"], r["style"]), ("ai", "concise"))
        _, path, _, headers, body = self.requests[0]
        self.assertEqual(path, "/api/chat")
        self.assertNotIn("Authorization", headers)
        self.assertEqual(body["options"], {"num_predict": 72, "temperature": 0.4, "top_p": 0.7})
        self.assertFalse(body["stream"])
        self.assertEqual(body["format"], "json")
        self.assertNotIn("format", self.requests[1][4])
        self.queue.append(
            (
                200,
                {
                    "models": [
                        {"name": "nomic-embed-text"},
                        {"name": "large:70b"},
                        {"model": "qwen2.5:1.5b"},
                    ]
                },
            )
        )
        ls = await self.ok("POST", "models")
        self.assertEqual(ls["endpoint"], self.mock_url + "/api/tags")
        self.assertEqual([x["id"] for x in ls["models"]], ["qwen2.5:1.5b", "large:70b"])

    def make_room(self):
        repo = self.root / "repo"
        repo.mkdir()
        (repo / "sync_tool.py").write_text("file-content-must-never-be-read", encoding="utf8")
        for name in (".git", "node_modules", "build", "plugin_data", ".gemini"):
            d = repo / name
            d.mkdir()
            (d / "hidden.py").write_text("x")
        self.host.db.upsert_project(project_id="p", name="Project", path=str(repo))
        self.host.db.create_room(
            room_id="r",
            project_id="p",
            name="Roundtable",
            member_ids=["sol", "carbon"],
            goal="检查重试目标",
        )
        self.host.db.create_room(room_id="other", project_id="p", name="Other", member_ids=[])
        self.host.db.upsert_board_item(
            "r", item_id="focus", title="当前聚焦项", status=BoardItemStatus.DOING
        )
        self.host.db.set_board_meta("r", focus_item_id="focus")
        with self.host.s.transaction():
            self.host.s.post("r", "user", "被引用的早期需求", mid="old")
            self.host.s.post("r", "user", "第二轮 sk-abcdefghijklmnopqrstuv", mid="middle")
            self.host.s.post("r", "sol", "请使用 parseWidgetIdentifier", mid="member", reply_to="middle")
            self.host.s.post("r", "user", "第三轮：重试之前确认边界", mid="last")
            self.host.s.post(
                "r", "carbon", "Authorization: Bearer hidden-value", mid="answer", reply_to="last"
            )
            self.host.s.post("other", "user", "private-other-room", mid="foreign")
            self.host.s.save(
                "artifact",
                "r",
                "a",
                {"id": "a", "path": "reports/result.md", "diff": "private-artifact-body"},
            )
        return repo

    async def test_context_composition_isolation_and_context_sensitive_cache(self):
        self.make_room()
        await self.configure(contextTurns=2, customPromptHint="优先给出验收目标")
        request = {
            "roomId": "r",
            "prefix": "建议检查",
            "suffix": "，谢谢",
            "replyToId": "old",
            "mode": "direct",
            "recipients": ["carbon"],
            "style": "prompt_enhance",
        }
        first = await self.ok("POST", "predict", request)
        self.assertEqual(
            (first["contextTurns"], first["style"], first["fromCache"]), (2, "prompt_enhance", False)
        )
        msgs = self.requests[-1][4]["messages"]
        draft = json.loads(msgs[1]["content"])
        ctx = draft["context"]
        seen = json.dumps(draft, ensure_ascii=False)
        for expected in (
            "用户",
            "Carbon",
            "Sol",
            "第二轮",
            "第三轮",
            "当前聚焦项",
            "检查重试目标",
            "reports/result.md",
            "sync_tool.py",
            "被引用的早期需求",
            "优先给出验收目标",
            "[redacted]",
        ):
            self.assertIn(expected, seen)
        for absent in (
            "hidden-value",
            "sk-abcdefghijklmnopqrstuv",
            "private-other-room",
            "private-artifact-body",
            "file-content-must-never-be-read",
            "hidden.py",
        ):
            self.assertNotIn(absent, seen)
        self.assertNotIn("被引用", str(ctx["history"]))
        self.assertEqual(
            (ctx["intent"]["mode"], ctx["intent"]["recipients"][0]["id"]), ("direct", "carbon")
        )
        self.assertTrue((await self.ok("POST", "predict", request))["fromCache"])
        with self.host.s.transaction():
            self.host.s.change("r", "last", body="同一轮的最新决定")
        self.assertFalse((await self.ok("POST", "predict", request))["fromCache"])
        self.assertIn("同一轮的最新决定", self.requests[-1][4]["messages"][1]["content"])
        self.assertFalse(
            (await self.ok("POST", "predict", {**request, "mode": "relay", "recipients": ["sol"]}))[
                "fromCache"
            ]
        )
        self.assertEqual((await self.api("POST", "predict", {**request, "replyToId": "foreign"}))[0], 404)
        self.assertEqual((await self.api("POST", "predict", {**request, "roomId": "missing"}))[0], 404)
        await self.ok("PATCH", "settings", {"contextTurns": 0, "includeWorkspaceFiles": False})
        with patch(
            "room_server.autocomplete_context.scan_workspace", side_effect=AssertionError("workspace scan")
        ):
            r = await self.ok("POST", "predict", request)
            self.assertEqual(r["contextTurns"], 0)
            data = json.loads(self.requests[-1][4]["messages"][1]["content"])["context"]
            self.assertEqual((data["history"], data["files"]), ([], []))
            self.assertEqual(data["reply"]["text"], "被引用的早期需求")
        self.assertEqual((await self.ok("POST", "predict", {"prefix": "无房间"}))["contextTurns"], 0)

    async def test_local_heuristics_scan_cache_and_strict_lru(self):
        repo = self.make_room()
        engine = self.host.autocomplete.engine
        tick = [10.0]
        engine.clock = engine.context.clock = lambda: tick[0]

        async def prediction(prefix, **fields):
            return await engine.predict({"roomId": "r", "prefix": prefix, **fields})

        with patch("room_server.autocomplete_context.scan_workspace", wraps=scan_workspace) as scan:
            r = await prediction("检查 sync_t", suffix=".py")
            self.assertEqual(
                (r["mode"], r["model"], r["completion"]), ("local_fallback", "local-heuristic", "ool")
            )
            self.assertTrue((await prediction("检查 sync_t", suffix=".py"))["fromCache"])
            self.assertEqual((await prediction("使用 parseWid"))["completion"], "getIdentifier")
            self.assertIn("边界", (await prediction("重试之前确认"))["completion"])
            self.assertTrue((await prediction("please"))["completion"])
            (repo / "new_module.py").write_text("not sent")
            self.assertEqual((await prediction("查看 new_m"))["completion"], "")
            tick[0] += 31
            self.assertEqual((await prediction("查看 new_m"))["completion"], "odule.py")
            self.assertEqual(scan.call_count, 2)
        await self.ok("PATCH", "settings", {"contextTurns": 0, "includeWorkspaceFiles": False})
        for i in range(96):
            await engine.predict({"prefix": f"draft{i} 帮我"})
        self.assertEqual(len(engine.cache), 96)
        self.assertTrue((await engine.predict({"prefix": "draft0 帮我"}))["fromCache"])
        await engine.predict({"prefix": "draft96 帮我"})
        self.assertTrue((await engine.predict({"prefix": "draft0 帮我"}))["fromCache"])
        self.assertFalse((await engine.predict({"prefix": "draft1 帮我"}))["fromCache"])
        self.assertFalse((await engine.predict({"prefix": "draft1 帮我", "forceFresh": True}))["fromCache"])
        tick[0] += 45
        self.assertFalse((await engine.predict({"prefix": "draft1 帮我"}))["fromCache"])
        await self.ok("PATCH", "settings", {"style": "concise"})
        self.assertEqual(len(engine.cache), 0)
        self.assertEqual(self.requests, [])

    async def test_stats_reset_and_gate_behavior(self):
        zero = await self.ok("GET", "stats")
        self.assertEqual(
            set(zero),
            {
                "predictions",
                "aiPredictions",
                "cacheHits",
                "accepts",
                "partialAccepts",
                "dismisses",
                "totalAccepts",
                "charsAccepted",
                "messagesSent",
                "avgLatencyMs",
                "acceptRate",
                "cacheHitRate",
                "byProvider",
                "since",
            },
        )
        await self.ok("PATCH", "settings", {"enabled": False})
        self.assertEqual((await self.ok("POST", "predict", {"prefix": "帮我"}))["mode"], "disabled")
        await self.ok("PATCH", "settings", {"enabled": True})
        self.assertEqual((await self.ok("POST", "predict", {"prefix": "帮"}))["mode"], "idle")
        self.assertEqual((await self.ok("POST", "predict", {"prefix": "帮我"}))["mode"], "local_fallback")
        await self.configure()
        await self.ok("POST", "predict", {"prefix": "帮我"})
        await self.ok("POST", "predict", {"prefix": "帮我"})
        await asyncio.gather(
            *(
                self.ok("POST", "events", ev)
                for ev in (
                    {"event": "accept", "chars": 7},
                    {"event": "partial_accept", "chars": 2},
                    {"event": "dismiss"},
                    {"event": "send", "roomId": "r"},
                )
            )
        )
        stats = await self.ok("GET", "stats")
        self.assertEqual(
            [
                stats[k]
                for k in (
                    "predictions",
                    "aiPredictions",
                    "cacheHits",
                    "accepts",
                    "partialAccepts",
                    "dismisses",
                    "totalAccepts",
                    "charsAccepted",
                    "messagesSent",
                )
            ],
            [3, 1, 1, 1, 1, 1, 2, 9, 1],
        )
        self.assertEqual(
            (stats["acceptRate"], stats["cacheHitRate"], stats["byProvider"]), (66.7, 33.3, {"openai": 1})
        )
        await self.stop_host()
        await self.start_host()
        self.assertEqual(await self.ok("GET", "stats"), stats)
        reset = await self.ok("POST", "stats/reset")
        self.assertEqual(
            {k: v for k, v in reset.items() if k != "since"},
            {k: v for k, v in zero.items() if k != "since"},
        )
        self.assertTrue((await self.ok("GET", "settings"))["providers"]["openai"]["hasApiKey"])

    async def test_disconnect_cancels_upstream_and_does_not_record_a_prediction(self):
        await self.configure()
        arrived = asyncio.Event()
        cancelled = asyncio.Event()
        release = asyncio.Event()

        async def hold(req, body):
            arrived.set()
            try:
                await release.wait()
            except asyncio.CancelledError:
                cancelled.set()
                raise
            return web.json_response({})

        self.queue.append(hold)
        pending = asyncio.create_task(
            self.client.post(
                self.url + "autocomplete/predict", headers=self.headers, json={"prefix": "请检查"}
            )
        )
        try:
            await asyncio.wait_for(arrived.wait(), 3)
            self.assertEqual((await self.ok("GET", "stats"))["predictions"], 0)
            pending.cancel()
            await asyncio.gather(pending, return_exceptions=True)
            await asyncio.wait_for(cancelled.wait(), 3)
            self.assertFalse(self.host.autocomplete.engine.cache)
            self.assertEqual((await self.ok("GET", "stats"))["predictions"], 0)
        finally:
            release.set()

    async def test_http_proxy_timeout_and_invalid_anchor(self):
        # The synthetic proxy answers directly; the named host is never contacted.
        captured = []

        async def proxy(reader, writer):
            try:
                data = await reader.readuntil(b"\r\n\r\n")
                captured.append(data.splitlines()[0])
                raw = json.dumps({"data": [{"id": "fast-mini"}]}).encode()
                writer.write(
                    b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: "
                    + str(len(raw)).encode()
                    + b"\r\n\r\n"
                    + raw
                )
                await writer.drain()
            finally:
                writer.close()
                await writer.wait_closed()

        server = await asyncio.start_server(proxy, "127.0.0.1", 0)
        async with server:
            result = await self.ok(
                "POST",
                "models",
                {
                    "override": {
                        "provider": "openai_compat",
                        "baseUrl": "http://composer.invalid/v1",
                        "apiKey": self.fake_key,
                        "proxyUrl": "http://127.0.0.1:" + str(server.sockets[0].getsockname()[1]),
                    }
                },
            )
            self.assertTrue(result["ok"], result)
            self.assertIn(b"GET http://composer.invalid/v1/models", captured[0])
        await self.configure(timeoutSec=3)
        self.queue.append((200, {"choices": [{"message": {"content": "当然可以，我来回答"}}]}))
        self.assertEqual((await self.ok("POST", "predict", {"prefix": "计算一下"}))["completion"], "")
        release = asyncio.Event()

        async def slow(req, body):
            await release.wait()
            return web.json_response({})

        self.queue.append(slow)
        try:
            r = await asyncio.wait_for(self.ok("POST", "test"), 5)
            self.assertFalse(r["ok"])
            self.assertIn("超时", r["error"])
        finally:
            release.set()

    async def test_edit_during_prediction_cannot_repopulate_cache(self):
        saved = await self.configure()
        arrived = asyncio.Event()
        release = asyncio.Event()

        async def finish(req, body):
            arrived.set()
            await release.wait()
            return web.json_response(
                {"choices": [{"message": {"content": json.dumps({"sentence": "检查边界"})}}]}
            )

        self.queue.append(finish)
        pending = asyncio.create_task(self.ok("POST", "predict", {"prefix": "检查"}))
        try:
            await asyncio.wait_for(arrived.wait(), 3)
            writes = await asyncio.gather(
                *(
                    self.api("PATCH", "settings", {"enabled": False}, {"If-Match": saved["etag"]})
                    for _ in range(2)
                )
            )
            self.assertEqual(sorted(r[0] for r in writes), [200, 412])
        finally:
            release.set()
        result = await pending
        self.assertEqual((result["mode"], result["completion"]), ("disabled", ""))
        self.assertEqual(len(self.host.autocomplete.engine.cache), 0)
        self.assertEqual((await self.ok("GET", "stats"))["predictions"], 0)

    async def test_workspace_limit_and_secret_free_form_roundtrip(self):
        repo = self.make_room()
        src = repo / "src"
        src.mkdir()
        for n in range(80):
            (src / f"module{n}.py").touch()
        files = await asyncio.to_thread(scan_workspace, str(repo))
        self.assertEqual(len(files), 60)
        self.assertTrue(all(not Path(p).is_absolute() for p in files))
        with patch(
            "room_server.autocomplete_context.os.scandir",
            side_effect=AssertionError("private directory accessed"),
        ):
            self.assertEqual(scan_workspace(str(repo / ".gemini" / "private")), [])
        saved = await self.configure()
        masked = saved["providers"]["openai"]["apiKeyMasked"]
        form = {**saved, "customPromptHint": "简短一些"}
        form["providers"]["openai"]["apiKey"] = ""
        again = await self.ok("PATCH", "settings", form)
        self.assertEqual(again["providers"]["openai"]["apiKeyMasked"], masked)
        self.assertTrue((await self.ok("POST", "test", {"override": again}))["ok"])
        self.assertEqual(self.requests[-1][3]["Authorization"], "Bearer " + self.fake_key)

    async def test_unavailable_old_host_key_does_not_break_an_unconfigured_provider(self):
        await self.configure()
        with self.host.s.transaction():
            self.host.s.sql.execute(
                "UPDATE autocomplete_keys SET protected=? WHERE provider='openai'", (b"invalid-qa-blob",)
            )
        await self.ok("PATCH", "settings", {"provider": "gemini"})
        r = await self.ok("POST", "predict", {"prefix": "帮我"})
        self.assertEqual(r["mode"], "local_fallback")
        await self.ok("PATCH", "settings", {"provider": "openai"})
        self.assertEqual((await self.ok("POST", "predict", {"prefix": "帮我"}))["mode"], "error")
        self.assertFalse((await self.ok("POST", "test"))["ok"])
        self.assertFalse((await self.ok("POST", "models"))["ok"])
        self.assertFalse(self.requests)
