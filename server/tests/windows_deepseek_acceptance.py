"""Drive the installed, unmodified DSH ACP runtime through a disposable AgentsHost.

Default: isolated DSH home and a loopback Messages endpoint. --live uses the
user's Harness provider for one short handoff; no provider secret is read here.
"""

import argparse
import asyncio
import json
import os
import tempfile
from pathlib import Path
from unittest.mock import AsyncMock, patch
from urllib.parse import quote

from aiohttp import ClientSession, web
from room_server.http_api import create_default_server


async def check(live):
    with tempfile.TemporaryDirectory(prefix="AgentsDeepSeek-") as directory:
        root = Path(directory)
        requests = []
        waiting = asyncio.Event()
        release = asyncio.Event()
        provider = web.Application()

        async def messages(req):
            body = await req.json()
            tools = [t.get("name") for t in body.get("tools", [])]
            tool = "mcp__roundtable__send_message"
            assert tool in tools, (
                "Roundtable MCP was not mounted in the native tool catalog"
            )
            step = len(requests)
            requests.append(step)
            if step == 2:
                waiting.set()
                await release.wait()
                return web.json_response(
                    {
                        "error": {
                            "type": "api_error",
                            "message": "cancelled test request",
                        }
                    },
                    status=400,
                )
            if step > 1:
                return web.json_response(
                    {
                        "error": {
                            "type": "invalid_request_error",
                            "message": "unexpected extra turn",
                        }
                    },
                    status=400,
                )
            if step:
                assert any(
                    b.get("type") == "tool_result"
                    for m in body["messages"]
                    for b in (m["content"] if isinstance(m["content"], list) else [])
                )
            block = (
                {"type": "text", "text": "我是 Luna。"}
                if step
                else {
                    "type": "tool_use",
                    "id": "call_check",
                    "name": tool,
                    "input": {
                        "to": ["复核员"],
                        "body": "DS-ROUNDTRIP",
                        "intent": "talk",
                    },
                }
            )
            reason = "end_turn" if step else "tool_use"
            result = {
                "id": f"msg_{step}",
                "type": "message",
                "role": "assistant",
                "model": body["model"],
                "content": [block],
                "stop_reason": reason,
                "stop_sequence": None,
                "usage": {"input_tokens": 20, "output_tokens": 10},
            }
            if not body.get("stream"):
                return web.json_response(result)
            initial = {**block, "text": ""} if step else {**block, "input": {}}
            delta = (
                {"type": "text_delta", "text": block["text"]}
                if step
                else {
                    "type": "input_json_delta",
                    "partial_json": json.dumps(block["input"], ensure_ascii=False),
                }
            )
            events = [
                {
                    "type": "message_start",
                    "message": {**result, "content": [], "stop_reason": None},
                },
                {"type": "content_block_start", "index": 0, "content_block": initial},
                {"type": "content_block_delta", "index": 0, "delta": delta},
                {"type": "content_block_stop", "index": 0},
                {
                    "type": "message_delta",
                    "delta": {"stop_reason": reason, "stop_sequence": None},
                    "usage": {"output_tokens": 10},
                },
                {"type": "message_stop"},
            ]
            return web.Response(
                content_type="text/event-stream",
                text="".join(
                    f"event: {event['type']}\ndata: {json.dumps(event)}\n\n"
                    for event in events
                ),
            )

        provider.router.add_post("/v1/messages", messages)
        runner = web.AppRunner(provider, access_log=None)
        await runner.setup()
        await web.TCPSite(runner, "127.0.0.1", 0).start()
        os.environ["AGENTS_NATIVE_PROJECTS"] = "0"
        if not live:
            os.environ.update(
                DSH_HOME=str(root / "dsh"),
                DEEPSEEK_API_KEY="synthetic-local-test",
                DEEPSEEK_BASE_URL=f"http://127.0.0.1:{runner.addresses[0][1]}",
            )
        host = create_default_server(
            root / "state/rooms.sqlite3", port=0, native_projects=False
        )
        try:
            port = await host.start()
            await host.q.recovery
            async with ClientSession() as client:

                async def api(method, path, body=None, headers=None):
                    async with client.request(
                        method,
                        f"http://127.0.0.1:{port}/api/v1/{path}",
                        json=body,
                        headers=headers,
                    ) as response:
                        data = await response.json()
                        assert response.status < 300, (
                            response.status,
                            data.get("error"),
                        )
                        return data

                client.headers["Authorization"] = (
                    "Bearer "
                    + (await api("POST", "pair", {"code": host.pair_code}))[
                        "deviceToken"
                    ]
                )
                catalog = await api("GET", "host/runtimes/deepseek/models")
                model = (
                    "deepseek-v4-flash"
                    if "deepseek-v4-flash" in catalog["models"]
                    else catalog["models"][0]
                )
                await api(
                    "POST",
                    "members",
                    {
                        "id": "ds-native",
                        "name": "Luna",
                        "vendor": "deepseek",
                        "model": model,
                    },
                )
                await api(
                    "POST",
                    "members",
                    {
                        "id": "verify-seat",
                        "name": "复核员",
                        "vendor": "manual",
                        "model": "manual",
                    },
                )
                project = (
                    await api("POST", "projects/init", {"path": str(root / "project")})
                )["project"]
                room = (
                    await api(
                        "POST",
                        f"projects/{project['id']}/rooms",
                        {"name": "QA", "memberIds": ["ds-native", "verify-seat"]},
                    )
                )["id"]
                path = "rooms/" + room
                settings = path + "/members/ds-native/settings"
                seat = await api("GET", settings)
                opts = await api(
                    "GET",
                    f"host/runtimes/deepseek/models/{quote(model, safe='')}/options",
                )
                changes = {"permissionPreset": "readOnly"}
                if "off" in opts["reasoningEfforts"]:
                    changes["reasoningEffort"] = "off"
                saved = await api(
                    "PATCH", settings, changes, {"If-Match": seat["etag"]}
                )
                assert saved["applied"]["accessMode"] == "read-only"
                sid = host.s.binding(room, "ds-native")["native"]
                await host.f.retire(room, "ds-native")
                # Exercise the desktop start endpoint without opening unrelated vendor desktops.
                with (
                    patch.object(host.f.native, "enabled", True),
                    patch.object(
                        host.f.native,
                        "ensure",
                        AsyncMock(side_effect=OSError("desktop fixture offline")),
                    ),
                ):
                    started = await api("POST", path + "/start", {"openCodex": False})
                native_seat = next(
                    m for m in started["members"] if m["memberId"] == "ds-native"
                )
                assert (
                    native_seat["status"],
                    native_seat["nativeVisibility"],
                    native_seat["sessionId"],
                ) == ("ready", "runtimeManaged", sid)
                sent = await api(
                    "POST",
                    path + "/messages",
                    {
                        "clientMessageId": "dsh-qa",
                        "mode": "direct",
                        "recipients": ["ds-native"],
                        "body": "请用圆桌 MCP 给复核员发 DS-ROUNDTRIP（交流）。成功后只用你的席位名自我介绍一句。",
                    },
                )
                key = sent["message"]["deliveryRecords"]["ds-native"]["turnKey"]
                async with asyncio.timeout(100):
                    while True:
                        snap = await api("GET", path + "?shape=v2")
                        answer = next(
                            (m for m in snap["messages"] if m["id"] == key), None
                        )
                        if answer and answer["state"] != "streaming":
                            assert answer["state"] == "done", answer["body"]
                            assert "Luna" in answer["body"]
                            assert any(
                                m["authorId"] == "ds-native"
                                and "DS-ROUNDTRIP" in m["body"]
                                and "verify-seat" in m["to"]
                                for m in snap["messages"]
                            )
                            break
                        await asyncio.sleep(0.2)
                assert host.s.binding(room, "ds-native")["native"] == sid
                if not live:
                    assert len(requests) == 2
                    sent = await api(
                        "POST",
                        path + "/messages",
                        {
                            "clientMessageId": "cancel-qa",
                            "mode": "direct",
                            "recipients": ["ds-native"],
                            "body": "等待取消",
                        },
                    )
                    key = sent["message"]["deliveryRecords"]["ds-native"]["turnKey"]
                    async with asyncio.timeout(40):
                        await waiting.wait()
                        receipt = await api(
                            "POST",
                            path + "/members/ds-native/cancel-turn",
                            {"turnKey": key},
                        )
                        assert receipt["cancelled"] and receipt["turnKey"] == key
                        while True:
                            snapshot = await api("GET", path + "?shape=v2")
                            answer = next(
                                m for m in snapshot["messages"] if m["id"] == key
                            )
                            if answer["state"] != "streaming":
                                assert answer["state"] == "cancelled"
                                break
                            await asyncio.sleep(0.1)
                    release.set()
                    assert len(requests) == 3
                print(
                    f"PASS installed DSH ACP, {len(catalog['models'])} catalog options, native policy, resume, "
                    f"MCP handoff by seat name and final reply ({'live' if live else 'loopback model, active turn cancelled'})"
                )
        finally:
            release.set()
            await host.stop()
            host.db.close()
            await runner.cleanup()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--live", action="store_true")
    asyncio.run(check(parser.parse_args().live))
