"""Runs the Flutter Windows integration test against a private live host."""

import asyncio
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

from room_server.http_api import create_default_server
from room_server.win_process import logon_environment


async def main():
    repo_root = Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory(prefix="AgentsUITest-") as tmp:
        root = Path(tmp)
        repo = root / "repo"
        repo.mkdir()
        await asyncio.to_thread(subprocess.run, ["git", "init", "-q", str(repo)], check=True)
        ui = root / "client"
        shutil.copytree(
            repo_root / "client",
            ui,
            ignore=shutil.ignore_patterns(
                "build", ".dart_tool", ".idea", "ephemeral", ".plugin_symlinks", "linux"
            ),
        )
        env = dict(os.environ, CI="true", FLUTTER_SUPPRESS_ANALYTICS="true")
        if Path(r"G:\dev\pub-cache").is_dir():
            env.setdefault("PUB_CACHE", r"G:\dev\pub-cache")
        flutter = shutil.which("flutter.bat") or str(
            Path(env.get("FLUTTER_ROOT", r"G:\dev\flutter")) / "bin/flutter.bat"
        )
        await asyncio.to_thread(subprocess.run, [flutter, "pub", "get"], cwd=ui, env=env, check=True)
        host = create_default_server(root / "state" / "db.sqlite", port=0)
        host.board.register_project(project_id="ui", name="Windows UI", path=str(repo))
        host.board.create_topic_room(
            project_id="ui", name="Windows UI QA", member_ids=["astra", "carbon", "sol"]
        )
        external = None
        if "--release-host" in sys.argv:
            host.db.close()
            with zipfile.ZipFile(repo_root / "dist/agents-0.2.0-windows-x64.zip") as package:
                package.extractall(root / "release")
            # The release stores its database as rooms.sqlite3.
            (root / "state/db.sqlite").rename(root / "state/rooms.sqlite3")
            receipt = root / "pair"
            external = await asyncio.create_subprocess_exec(
                *[
                    str(root / "release/AgentsHost/AgentsHost.exe"),
                    "serve",
                    "--no-tray",
                    "--port",
                    "0",
                    "--data-dir",
                    str(root / "state"),
                    "--pair-file",
                    str(receipt),
                ],
                creationflags=subprocess.CREATE_NO_WINDOW,
                env=logon_environment(),
            )
            for _ in range(150):
                if receipt.is_file() and len(receipt.read_text().split()) == 2:
                    break
                if external.returncode is not None:
                    raise RuntimeError("Release host exited")
                await asyncio.sleep(0.2)
            if not receipt.is_file():
                external.terminate()
                await asyncio.wait_for(external.wait(), 10)
                raise RuntimeError("Release host unavailable")
            port, code = receipt.read_text().split()
        else:
            port = await host.start()
            code = host.pair_code
        try:
            proc = await asyncio.create_subprocess_exec(
                flutter,
                "test",
                "integration_test/windows_host_test.dart",
                "-d",
                "windows",
                "--no-pub",
                "--reporter",
                "expanded",
                f"--dart-define=AGENTS_QA_URL=http://127.0.0.1:{port}/",
                f"--dart-define=AGENTS_QA_CODE={code}",
                cwd=ui,
                env=env,
            )
            if await proc.wait():
                raise RuntimeError("Windows integration test failed")
        finally:
            if external:
                if external.returncode is None:
                    external.terminate()
                    await asyncio.wait_for(external.wait(), 10)
            else:
                await host.stop()
                host.db.close()
            # The Windows runner can outlive the flutter tool briefly after reporting its result.
            binary = ui / "build/windows/x64/runner/Debug/agents_client.exe"
            for _ in range(80):
                try:
                    binary.unlink(missing_ok=True)
                    break
                except PermissionError:
                    await asyncio.sleep(0.25)


if __name__ == "__main__":
    asyncio.run(main())
