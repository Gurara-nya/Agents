"""Linux provider discovery, frozen loader environment and process ownership."""

import asyncio
import os
import shutil
import signal
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from room_server.deepseek import launch_args
from room_server.google_desktop import desktop_binary
from room_server.native import executable
from room_server.worktrees import git

from agy_acp import AgyAcpClient


class FrozenProviderEnvironment(unittest.TestCase):
    @unittest.skipUnless(shutil.which("git"), "External git executable")
    def test_worktree_git_keeps_noninteractive_flags_and_uses_original_system_libraries(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.dict(os.environ, LD_LIBRARY_PATH="/bundled", LD_LIBRARY_PATH_ORIG="/provider"),
            patch.object(sys, "frozen", True, create=True),
            patch.object(sys, "platform", "linux"),
        ):
            args = ["-c", 'alias.show-env=!echo "$LD_LIBRARY_PATH,$GIT_TERMINAL_PROMPT,$GIT_OPTIONAL_LOCKS"', "show-env"]
            self.assertEqual(git(tmp, *args), "/provider,0,0")

    def test_dsh_inherits_pre_bundle_library_path_without_modifying_host(self):
        for original in (None, "/site/provider-libs"):
            with self.subTest(original=original):
                source = {"LD_LIBRARY_PATH": "/tmp/_MEI/bundled", "DSH_HOME": "/operator/settings"}
                if original:
                    source["LD_LIBRARY_PATH_ORIG"] = original
                with (
                    patch.dict(os.environ, source, clear=True),
                    patch.object(sys, "frozen", True, create=True),
                    patch.object(sys, "platform", "linux"),
                ):
                    _, env = launch_args("/bin/dsh", ["--version"])
                    self.assertEqual(env.get("LD_LIBRARY_PATH"), original)
                    self.assertEqual(os.environ["LD_LIBRARY_PATH"], "/tmp/_MEI/bundled")
                    self.assertEqual(env["DSH_HOME"], "/operator/settings")


@unittest.skipUnless(sys.platform == "linux", "Linux executable names and process groups")
class LinuxProviders(unittest.IsolatedAsyncioTestCase):
    def test_desktop_extension_binary_discovered_under_linux_package_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            candidate = root / "usr/share/antigravity/resources/app/extensions/antigravity/bin/language_server_linux_x64"
            candidate.parent.mkdir(parents=True)
            candidate.touch(mode=0o700)
            with (
                patch.dict(os.environ, {}, clear=True),
                patch("room_server.google_desktop.Path", side_effect=lambda p: root / p.lstrip("/")),
            ):
                self.assertEqual(desktop_binary(), candidate)

    def test_native_cli_precedes_windows_shims(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("codex", "codex.exe", "dsh", "agy"):
                path = root / name
                path.touch(mode=0o700)
            with patch.dict(os.environ, {"PATH": tmp}, clear=True):
                for vendor, name in (("openai", "codex"), ("google", "agy"), ("deepseek", "dsh")):
                    self.assertEqual(Path(executable(vendor)), root / name)

    async def test_acp_closes_descendant_pipe_after_leader_has_exited(self):
        program = """
import json, subprocess, sys
from pathlib import Path
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])
Path('child').write_text(str(child.pid))
request = json.loads(sys.stdin.readline())
print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': {'protocolVersion': 1}}), flush=True)
"""
        with tempfile.TemporaryDirectory() as tmp:
            client = AgyAcpClient(cwd=tmp, command=[sys.executable, "-c", program])
            await client.start(timeout=5)
            descendant = int((Path(tmp) / "child").read_text())
            child_fd = os.pidfd_open(descendant)
            try:
                async with asyncio.timeout(5):
                    while client.proc.returncode is None:
                        await asyncio.sleep(0.03)
                    await client.close()
                    # The pipe reaches EOF only when all descendants that inherited it exit.
                    self.assertEqual(await client.proc.stdout.read(), b"")
            finally:
                try:
                    signal.pidfd_send_signal(child_fd, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                os.close(child_fd)
                await client.close()
