"""A saved composer credential is tied to its provider destination, including the proxy."""

import json
import asyncio
from aiohttp import ClientSession
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from room_server.http_api import create_default_server


class ComposerDestination(unittest.TestCase):
    def test_persisted_endpoint_or_proxy_change_cannot_reuse_a_saved_key(self):
        with tempfile.TemporaryDirectory() as temp:
            host = create_default_server(Path(temp) / "rooms.sqlite3", native_projects=False)
            store = host.autocomplete.engine.store
            try:
                # Deterministic test vault: only verify selection and non-disclosure here.
                with (
                    patch.object(store.keys, "protect", return_value=b"fixture-ciphertext"),
                    patch.object(store.keys, "unprotect", return_value="fixture-secret-12345"),
                ):
                    original = store.public()
                    saved = store.patch(
                        {
                            "provider": "openai_compat",
                            "providers": {
                                "openai_compat": {
                                    "baseUrl": "http://127.0.0.1:5010/v1",
                                    "model": "fixture",
                                    "apiKey": "fixture-secret-12345",
                                }
                            },
                        },
                        original["etag"],
                    )
                    self.assertNotIn("fixture-secret-12345", json.dumps(saved))
                    self.assertTrue(saved["providers"]["openai_compat"]["hasApiKey"])
                    temporary = store.connection({"baseUrl": "http://127.0.0.1:5011/v1"})
                    self.assertFalse(temporary[2])
                    moved = store.patch(
                        {"providers": {"openai_compat": {"baseUrl": "http://127.0.0.1:5011/v1"}}},
                        saved["etag"],
                    )
                    self.assertFalse(moved["providers"]["openai_compat"]["hasApiKey"])
                    self.assertFalse(store.connection()[2])
                    restored = store.patch(
                        {"providers": {"openai_compat": {"baseUrl": "http://127.0.0.1:5010/v1"}}},
                        moved["etag"],
                    )
                    self.assertTrue(restored["providers"]["openai_compat"]["hasApiKey"])
                    via_proxy = store.patch({"proxyUrl": "http://127.0.0.1:5012"}, restored["etag"])
                    self.assertFalse(store.connection()[2])
                    self.assertFalse(via_proxy["providers"]["openai_compat"]["hasApiKey"])
            finally:
                host.q.trace.close()
                host.db.close()


class ComposerConcurrency(unittest.IsolatedAsyncioTestCase):
    async def test_new_draft_supersedes_only_its_editor_and_identical_call_is_shared(self):
        with tempfile.TemporaryDirectory() as folder:
            host = create_default_server(Path(folder) / "qa.db", port=0, native_projects=False)
            addr = f"http://127.0.0.1:{await host.start()}/api/v1/"
            started = asyncio.Event()
            release = asyncio.Event()
            second = asyncio.Event()
            other_device = asyncio.Event()
            cancelled = []
            calls = []

            async def fixture(body):
                name = body["prefix"]
                calls.append(name)
                if name in ("旧草稿", "独立窗口", "另一台设备"):
                    {"旧草稿": started, "独立窗口": second, "另一台设备": other_device}[name].set()
                    try:
                        await release.wait()
                    except asyncio.CancelledError:
                        cancelled.append(name)
                        raise
                return {
                    **host.autocomplete.engine.superseded(),
                    "mode": "local_fallback",
                    "completion": name,
                }

            async with ClientSession() as c:

                async def pair(code):
                    async with c.post(addr + "pair", json={"code": code}) as r:
                        return (await r.json())["deviceToken"]

                one = await pair(host.pair_code)
                two = await pair(host.renew_pairing())

                async def send(name, token=one, editor="main"):
                    async with c.post(
                        addr + "autocomplete/predict",
                        headers={"Authorization": "Bearer " + token},
                        json={"prefix": name, "editorId": editor},
                    ) as r:
                        out = await r.json()
                        self.assertEqual(r.status, 200, out)
                        return out

                try:
                    with patch.object(host.autocomplete.engine, "predict", side_effect=fixture):
                        old = asyncio.create_task(send("旧草稿"))
                        await asyncio.wait_for(started.wait(), 3)
                        dup = asyncio.create_task(send("旧草稿"))
                        another = asyncio.create_task(send("独立窗口", editor="other"))
                        device = asyncio.create_task(send("另一台设备", token=two))
                        await asyncio.wait_for(asyncio.gather(second.wait(), other_device.wait()), 3)
                        self.assertEqual((await send("新草稿"))["completion"], "新草稿")
                        self.assertEqual([(await old)["mode"], (await dup)["mode"]], ["idle", "idle"])
                        self.assertEqual(cancelled, ["旧草稿"])
                        self.assertEqual(calls.count("旧草稿"), 1)
                        self.assertFalse(another.done())
                        self.assertFalse(device.done())
                        release.set()
                        await asyncio.gather(another, device)
                finally:
                    release.set()
                    await host.stop()
                    host.db.close()
