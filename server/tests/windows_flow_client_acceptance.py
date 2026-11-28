"""Run the current Flutter RemoteBackend against a disposable Windows host and simulated provider."""

import asyncio
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from aiohttp import ClientSession, web
from room_server.http_api import create_default_server
from room_server.native_progress import codex_tool
from room_server.patches import codex_patch

ROOT = Path(__file__).resolve().parents[2]


async def run():
    with tempfile.TemporaryDirectory(prefix="AgentsDartContract-") as t:
        root = Path(t).resolve()
        assert root.parent == Path(tempfile.gettempdir()).resolve()
        client = root / "client"
        shutil.copytree(
            ROOT / "client",
            client,
            ignore=shutil.ignore_patterns(".dart_tool", "build", "ephemeral", ".plugin_symlinks", ".idea"),
        )
        fixture = client / "test/host_contract_test.dart"
        shutil.copyfile(Path(__file__).with_name("fixtures") / "flow_client_http_test.dart", fixture)
        provider = web.Application()
        calls = {"models": 0, "complete": 0}

        async def models(_):
            calls["models"] += 1
            return web.json_response({"data": [{"id": "synthetic-mini"}]})

        async def completion(req):
            calls["complete"] += 1
            body = await req.json()
            assert body["model"] == "synthetic-mini"
            anchor = json.loads(body["messages"][-1]["content"])["anchor"]
            return web.json_response(
                {
                    "choices": [
                        {
                            "message": {
                                "content": json.dumps({"sentence": anchor + "验收结果"}, ensure_ascii=False)
                            }
                        }
                    ]
                }
            )

        provider.router.add_get("/v1/models", models)
        provider.router.add_post("/v1/chat/completions", completion)
        runner = web.AppRunner(provider, access_log=None)
        await runner.setup()
        site = web.TCPSite(runner, "127.0.0.1", 0)
        await site.start()
        host = create_default_server(root / "state/rooms.sqlite3", port=0, native_projects=False)
        try:
            port = await host.start()
            await host.q.recovery
            host.q.recovering = True
            url = f"http://127.0.0.1:{port}"
            async with ClientSession() as sess:

                async def api(path, body):
                    async with sess.post(url + "/api/v1/" + path, json=body) as resp:
                        d = await resp.json()
                        assert resp.status in (200, 201, 202), (path, resp.status, d)
                        return d

                token = (await api("pair", {"code": host.pair_code}))["deviceToken"]
                sess.headers["Authorization"] = "Bearer " + token
                p = (await api("projects/init", {"path": str(root / "repo")}))["project"]
                rid = (
                    await api(
                        "projects/" + p["id"] + "/rooms",
                        {"name": "flow QA", "memberIds": ["sol", "carbon"]},
                    )
                )["id"]
                await api(
                    "rooms/" + rid + "/messages",
                    {
                        "clientMessageId": "root",
                        "mode": "fanout",
                        "recipients": ["sol", "carbon"],
                        "body": "检查公开测试材料",
                    },
                )
            s = host.s
            row = s.sql.execute("SELECT * FROM host_work WHERE room=? AND member='sol'", (rid,)).fetchone()
            turn = row["reply"]
            with s.transaction():
                s.post(rid, "sol", "公开回执", mid=turn, reply_to="root", process_key=turn)
                host.q.trace.begin(
                    rid,
                    turn,
                    "sol",
                    "message",
                    "root",
                    host.q.member(rid, "sol"),
                    host.f.workspace(rid, "sol"),
                )
                host.q.trace.step(
                    rid,
                    turn,
                    "usage",
                    "tokens",
                    "usage",
                    "用量",
                    "done",
                    attributes={"inputTokens": 12, "outputTokens": 8},
                )
            await host.q.update(
                row,
                "tool",
                codex_tool(
                    {
                        "type": "commandExecution",
                        "id": "cmd",
                        "command": "read notes",
                        "status": "completed",
                        "commandActions": [{"type": "read", "path": "readme.md"}],
                    },
                    True,
                ),
            )
            await host.q.update(
                row,
                "filePatch",
                {
                    "id": "edit",
                    "text": codex_patch(
                        [{"path": "work/中文.py", "kind": {"type": "add"}, "diff": "one\ntwo"}]
                    ),
                },
            )
            (client / "test/host_fixture.json").write_text(
                json.dumps(
                    {
                        "url": url,
                        "room": rid,
                        "turn": turn,
                        "token": token,
                        "provider": f"http://127.0.0.1:{runner.addresses[0][1]}/v1",
                    }
                ),
                encoding="utf8",
            )
            sdk = Path(os.environ.get("FLUTTER_ROOT", r"G:\dev\flutter")) / "bin/flutter.bat"
            env = {
                **os.environ,
                "PUB_CACHE": os.environ.get("PUB_CACHE", r"G:\dev\pub-cache"),
                "CI": "true",
                "FLUTTER_SUPPRESS_ANALYTICS": "true",
            }
            for args in (
                ["pub", "get", "--offline"],
                ["test", "--no-pub", "--reporter", "expanded", "test/host_contract_test.dart"],
            ):
                result = await asyncio.to_thread(
                    subprocess.run,
                    [str(sdk), *args],
                    cwd=client,
                    env=env,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
                )
                if result.returncode:
                    raise RuntimeError(result.stdout.decode("utf8", errors="replace")[-4000:])
            receipt = json.loads((client / "test/host_contract_receipt.json").read_text(encoding="utf8"))
            assert receipt == {"rootMode": "fanout", "files": 1, "completionMode": "ai"} and calls == {
                "models": 1,
                "complete": 2,
            }, (receipt, calls)
            print(
                "PASS current Dart client, authenticated HTTP, flow graph, file patch and all nine autocomplete operations"
            )
        finally:
            await host.stop()
            host.db.close()
            await runner.cleanup()


if __name__ == "__main__":
    asyncio.run(run())
