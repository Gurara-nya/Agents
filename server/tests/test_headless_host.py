"""Command-line contracts for an isolated headless host, without provider calls."""

import asyncio
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from aiohttp import ClientSession
from room_server.host_launcher import diagnostics
from room_server.http_api import create_default_server
from room_server.settings_page import PAGE_FILE, read_page_file

SCRIPT = Path(__file__).resolve().parents[1] / "agents_host.py"


def cli(*args, env=None):
    return subprocess.run(
        [sys.executable, str(SCRIPT), *map(str, args)],
        capture_output=True, text=True, encoding="utf8", timeout=15, check=False,
        env={**os.environ, **(env or {}), "PYTHONIOENCODING": "utf8"},
    )


class PairCommand(unittest.IsolatedAsyncioTestCase):
    async def test_diagnose_rejects_stale_settings_for_port_now_owned_by_another_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stale = root / "old"
            stale.mkdir()
            host = create_default_server(root / "test.sqlite", port=0, native_projects=False)
            try:
                await host.start()
                (stale / PAGE_FILE).write_text(json.dumps({"port": host.port, "key": "expired-key"}))
                with (
                    patch("room_server.host_launcher.os", SimpleNamespace(name="posix", path=os.path)),
                    patch("room_server.host_launcher.executable", return_value=sys.executable),
                ):
                    report = await asyncio.to_thread(diagnostics, stale, host.port)
                self.assertIn("没有运行", report)
                self.assertNotIn("expired-key", report)
            finally:
                await host.stop()
                host.db.close()

    async def test_pair_renews_after_use_on_running_host_in_selected_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            host = create_default_server(root / "test.sqlite", port=0, native_projects=False)
            try:
                await host.start()
                async with ClientSession() as client:
                    for attempt in range(2):
                        result = await asyncio.to_thread(cli, "pair", "--data-dir", root)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        code = result.stdout.strip()
                        self.assertRegex(code, r"^\d{6}$")
                        url = f"http://127.0.0.1:{host.port}/api/v1/pair"
                        async with client.post(url, json={"code": code, "deviceName": f"test-{attempt}"}) as response:
                            self.assertEqual(response.status, 200)
                        async with client.post(url, json={"code": code}) as response:
                            self.assertEqual(response.status, 401)
            finally:
                await host.stop()
                host.db.close()


@unittest.skipIf(os.name == "nt", "POSIX file modes, advisory lock and SIGTERM")
class HeadlessLifecycle(unittest.TestCase):
    def test_private_xdg_host_settings_singleton_and_clean_sigterm_restart(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = {**os.environ, "XDG_DATA_HOME": tmp, "AGENTS_NATIVE_PROJECTS": "0"}
            root = Path(tmp) / "agents-host"
            for _ in range(2):
                process = subprocess.Popen(
                    [sys.executable, str(SCRIPT), "serve", "--port", "0"],
                    env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                try:
                    deadline = time.monotonic() + 12
                    while not read_page_file(root) and process.poll() is None and time.monotonic() < deadline:
                        time.sleep(0.05)
                    found = read_page_file(root)
                    self.assertIsNotNone(found)
                    port, key = found
                    self.assertEqual(root.stat().st_mode & 0o077, 0)
                    self.assertEqual((root / PAGE_FILE).stat().st_mode & 0o077, 0)
                    duplicate = cli("serve", "--port", "0", "--no-tray", env=env)
                    self.assertNotEqual(duplicate.returncode, 0)
                    result = cli("settings", env=env)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip(), f"http://127.0.0.1:{port}/host-settings#key={key}")
                    diagnostic = cli("diagnose", env=env)
                    self.assertEqual(diagnostic.returncode, 0, diagnostic.stderr)
                    self.assertIn(f"http://127.0.0.1:{port}", diagnostic.stdout)
                    self.assertNotIn(key, diagnostic.stdout)
                    process.send_signal(signal.SIGTERM)
                    stdout, stderr = process.communicate(timeout=15)
                    self.assertEqual(process.returncode, 0, stderr)
                    self.assertNotIn(key.encode(), stdout + stderr)
                    self.assertNotIn("配对码".encode(), stdout + stderr)
                    self.assertFalse((root / PAGE_FILE).exists())
                finally:
                    if process.poll() is None:
                        process.kill()
                    process.communicate()
            self.assertNotEqual(cli("settings", env=env).returncode, 0)
