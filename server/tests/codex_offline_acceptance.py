"""Opt-in integration of the real installed Codex CLI with an isolated loopback Responses endpoint."""

import argparse
import asyncio
import json
import os
import secrets
import shutil
import subprocess
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from aiohttp import web
from room_server.file_store import ApiError
from room_server.native import Codex
from room_server.native_projects import codex_project, verify_codex


def isolated_env(root, binary):
    # Allowlist operating system and executable lookup only. No existing Codex home or credentials.
    keys = ("PATH", "SystemRoot", "WINDIR", "COMSPEC", "PATHEXT", "LANG", "LC_ALL")
    env = {k: os.environ[k] for k in keys if k in os.environ}
    for name in ("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "XDG_CONFIG_HOME",
                 "XDG_DATA_HOME", "XDG_CACHE_HOME", "CODEX_HOME", "TMP", "TEMP", "TMPDIR"):
        directory = root / name.lower()
        directory.mkdir(exist_ok=True)
        env[name] = str(directory)
    env.update(
        AGENTS_CODEX_EXE=str(binary), NO_PROXY="127.0.0.1,localhost",
        HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1",
        ALL_PROXY="http://127.0.0.1:1", OTEL_SDK_DISABLED="true",
    )
    return env


def fixture_response(answer):
    item = {"type": "message", "id": "msg_qa", "role": "assistant", "status": "completed",
            "content": [{"type": "output_text", "text": answer, "annotations": []}]}
    final = {"id": "resp_qa", "object": "response", "status": "completed", "output": [item],
             "usage": {"input_tokens": 5, "output_tokens": 4, "total_tokens": 9}}
    events = [
        {"type": "response.created", "response": {**final, "status": "in_progress", "output": []}},
        {"type": "response.output_item.added", "output_index": 0, "item": {**item, "status": "in_progress", "content": []}},
        {"type": "response.output_item.done", "output_index": 0, "item": item},
        {"type": "response.completed", "response": final},
    ]
    wire = "".join(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n" for event in events)
    return web.Response(text=wire, content_type="text/event-stream")


async def acceptance(root, binary):
    answer = "offline-response-" + secrets.token_hex(8)
    requests = []

    async def respond(req):
        await req.read()
        requests.append(req.path)
        return fixture_response(answer)

    app = web.Application()
    app.router.add_post("/v1/responses", respond)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    try:
        await web.TCPSite(runner, "127.0.0.1", 0).start()
        base = f"http://127.0.0.1:{runner.addresses[0][1]}/v1"
        env = isolated_env(root, binary)
        model = "gpt-6.2-sol"
        (Path(env["CODEX_HOME"]) / "config.toml").write_text(
            f'model_provider="fixture"\nmodel="{model}"\n[analytics]\nenabled=false\n'
            f'[model_providers.fixture]\nname="Local QA"\nbase_url="{base}"\n'
            'wire_api="responses"\nsupports_websockets=false\n', encoding="utf8",
        )
        workspace = root / "QA workspace"
        workspace.mkdir()
        version = await asyncio.to_thread(
            subprocess.check_output, [binary, "--version"], env=env, cwd=workspace, text=True, timeout=10
        )
        print(version.strip(), flush=True)
        with patch.dict(os.environ, env, clear=True):
            peer = Codex(str(workspace))
            try:
                await peer.start()
                project = await codex_project(peer, SimpleNamespace(name="QA", path=str(workspace)), None)
                peer.project_id = project["id"]
                sid = await peer.setup(None, model, False)
                assert Path(await peer.native_directory(sid)).resolve() == workspace
                # AgentsHost names a fresh seat before checking the persisted native membership.
                await peer.request("thread/name/set", {"threadId": sid, "name": "Offline QA"})
                visibility_before = await verify_codex(peer, sid, project["id"])

                async def update(*_):
                    pass

                async def reject(*_):
                    return "decline"

                text = await asyncio.wait_for(peer.run("Reply with the local QA answer.", update, reject), 35)
                assert text == answer and requests, "The installed app-server did not return the local fixture response"
                print(f"Native project and session created. Loopback Responses turn completed ({len(requests)} request(s)).", flush=True)
            finally:
                await peer.close()

            resumed = Codex(str(workspace))
            try:
                await resumed.start()
                assert await resumed.setup(sid, model, False) == sid
                assert any(kind == "agentMessage" and text == answer for _, kind, text in await resumed.history(sid))
                try:
                    visibility = await verify_codex(resumed, sid, project["id"])
                except ApiError as exc:
                    # Fresh fixture home has no signed-in account. Verify project linkage separately.
                    if exc.code != "native_thread_not_listed":
                        raise
                    visibility = "not listed for unsigned account"
                print(f"Session resumed with persisted answer. Account-filtered project visibility: {visibility_before} -> {visibility}.")
            finally:
                await resumed.close()
    finally:
        await runner.cleanup()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--codex", required=True, help="Path to the real installed Codex CLI or its command name")
    args = parser.parse_args()
    path = shutil.which(args.codex)
    if not path:
        parser.error("Codex executable not found")
    with tempfile.TemporaryDirectory(prefix="agents-codex-offline-") as tmp:
        asyncio.run(acceptance(Path(tmp).resolve(), Path(path).absolute()))
