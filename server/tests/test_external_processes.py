"""Linux provider discovery, frozen loader environment and process ownership."""

import asyncio
import os
import signal
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from agy_acp import AgyAcpClient
from room_server.deepseek import launch_args
from room_server.native import executable


class FrozenProviderEnvironment(unittest.TestCase):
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
                    args, env = launch_args("/bin/dsh", ["--version"])
                    self.assertEqual(env.get("LD_LIBRARY_PATH"), original)
                    self.assertEqual(os.environ["LD_LIBRARY_PATH"], "/tmp/_MEI/bundled")
                    self.assertEqual(env["DSH_HOME"], "/operator/settings")


@unittest.skipUnless(sys.platform == "linux", "Linux executable names and process groups")
class LinuxProviders(unittest.IsolatedAsyncioTestCase):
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
            try:
                async with asyncio.timeout(5):
                    while client.proc.returncode is None:
                        await asyncio.sleep(0.03)
                    await client.close()
                    # The pipe reaches EOF only when all descendants that inherited it exit.
                    self.assertEqual(await client.proc.stdout.read(), b"")
            finally:
                try:
                    os.kill(descendant, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                await client.close()
