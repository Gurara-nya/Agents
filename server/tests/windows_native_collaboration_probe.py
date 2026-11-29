"""Check installed Codex RPCs using a private home, synthetic seat tokens and loopback Responses."""

import asyncio
import json
import os
import tempfile
from pathlib import Path

from aiohttp import web
from room_server.native import Codex


async def main():
    with tempfile.TemporaryDirectory(prefix="AgentsHost-native-fixture-") as tmp:
        root = Path(tmp)
        home = root / "native"
        home.mkdir()
        repo = root / "repo"
        repo.mkdir()
        os.environ["CODEX_HOME"] = str(home)
        os.environ["AGENTS_MEMBER_TOKEN"] = "fixture-seat-one"
        # The configured model has no external URL or account. Hold the initial response open to test steer.
        pending = asyncio.Event()
        started = asyncio.Event()
        calls = []
        seats = []

        async def model(req):
            await req.read()
            calls.append(1)
            started.set()
            await asyncio.wait_for(pending.wait(), 15)
            response = web.StreamResponse(headers={"Content-Type": "text/event-stream"})
            await response.prepare(req)
            item = {
                "type": "message",
                "id": "msg_fixture",
                "role": "assistant",
                "status": "completed",
                "content": [{"type": "output_text", "text": "fixture answer", "annotations": []}],
            }
            final = {
                "id": "resp_fixture",
                "object": "response",
                "status": "completed",
                "output": [item],
                "usage": {"input_tokens": 5, "output_tokens": 2, "total_tokens": 7},
            }
            for event in (
                {"type": "response.created", "response": {**final, "status": "in_progress", "output": []}},
                {
                    "type": "response.output_item.added",
                    "output_index": 0,
                    "item": {**item, "content": [], "status": "in_progress"},
                },
                {"type": "response.output_item.done", "output_index": 0, "item": item},
                {"type": "response.completed", "response": final},
            ):
                await response.write(
                    ("event: " + event["type"] + "\ndata: " + json.dumps(event) + "\n\n").encode()
                )
            await response.write_eof()
            return response

        async def mcp(req):
            frame = await req.json()
            seat = req.match_info["seat"]
            seats.append((seat, req.headers.get("Authorization") == "Bearer fixture-seat-" + seat))
            if "id" not in frame:
                return web.Response(status=202)
            value = (
                {
                    "protocolVersion": "2025-03-26",
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "fixture", "version": "1"},
                }
                if frame["method"] == "initialize"
                else {"tools": []}
                if frame["method"] == "tools/list"
                else {}
            )
            return web.json_response({"jsonrpc": "2.0", "id": frame["id"], "result": value})

        app = web.Application()
        app.router.add_post("/v1/responses", model)
        app.router.add_post("/mcp/{seat}", mcp)
        runner = web.AppRunner(app, access_log=None)
        await runner.setup()
        await web.TCPSite(runner, "127.0.0.1", 0).start()
        local = f"http://127.0.0.1:{runner.addresses[0][1]}"
        cfg = (
            'model_provider="fixture"\nmodel="gpt-6.2-sol"\n[analytics]\nenabled=false\n[model_providers.fixture]\nname="Loopback fixture"\nwire_api="responses"\nbase_url="'
            + local
            + '/v1"\nsupports_websockets=false\n'
        )
        (home / "config.toml").write_text(cfg, encoding="utf8")
        peer = Codex(str(repo))

        async def wait_for(method):
            while True:
                frame = await peer.events.get()
                if frame and frame.get("method") == method:
                    return frame["params"]

        try:
            await peer.start()
            ids = []
            for name in ("one", "two"):
                data = await peer.request(
                    "thread/start",
                    {
                        "cwd": str(repo),
                        "sandbox": "read-only",
                        "approvalPolicy": "never",
                        "config": {
                            "shell_environment_policy": {
                                "set": {"AGENTS_MEMBER_TOKEN": "fixture-seat-" + name}
                            },
                            "mcp_servers": {
                                "probe": {
                                    "url": local + "/mcp/" + name,
                                    "bearer_token_env_var": "AGENTS_MEMBER_TOKEN",
                                }
                            },
                        },
                    },
                )
                ids.append(data["thread"]["id"])
            await asyncio.sleep(0.5)
            assert any(a == "one" and ok for a, ok in seats) and any(a == "two" for a, _ in seats), seats
            print(
                "Shared process, per-thread second credential matched:",
                any(a == "two" and ok for a, ok in seats),
                flush=True,
            )
            peer.sid = ids[0]
            await peer.inject_public(
                [{"id": "only-fixture", "authorId": "user", "excerpt": "public fixture"}]
            )
            turns = await peer.request("thread/turns/list", {"threadId": peer.sid, "limit": 5})
            assert not turns.get("data")
            first = (
                await peer.request(
                    "turn/start",
                    {"threadId": peer.sid, "input": [{"type": "text", "text": "Reply using the fixture."}]},
                )
            )["turn"]["id"]
            await asyncio.wait_for(started.wait(), 20)
            await peer.request(
                "turn/steer",
                {
                    "threadId": peer.sid,
                    "expectedTurnId": first,
                    "input": [{"type": "text", "text": "Additional synthetic instruction"}],
                },
            )
            pending.set()
            done = await asyncio.wait_for(wait_for("turn/completed"), 30)
            assert done["turn"]["status"] == "completed", done["turn"].get("status")
            review = await peer.request(
                "review/start",
                {
                    "threadId": peer.sid,
                    "delivery": "inline",
                    "target": {"type": "custom", "instructions": "Review the fixture."},
                },
            )
            assert review["turn"]["id"] != first
            done = await asyncio.wait_for(wait_for("turn/completed"), 45)
            assert done["turn"]["status"] == "completed", done["turn"].get("status")
            fork = await peer.request(
                "thread/fork",
                {
                    "threadId": peer.sid,
                    "lastTurnId": first,
                    "cwd": str(repo),
                    "sandbox": "read-only",
                    "deferGoalContinuation": True,
                },
            )
            fork_id = fork["thread"]["id"]
            assert fork_id != peer.sid
            listed = (await peer.request("thread/read", {"threadId": fork_id, "includeTurns": True}))[
                "thread"
            ]["turns"]
            assert len(listed) == 1, (first, [(v["id"], v["status"]) for v in listed])
            print(
                "PASS idle injection (0 turns), live steer, native review and bounded fork. Loopback model requests:",
                len(calls),
                flush=True,
            )
        finally:
            pending.set()
            await peer.close()
            await runner.cleanup()


if __name__ == "__main__":
    asyncio.run(main())
