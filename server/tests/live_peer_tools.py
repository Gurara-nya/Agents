"""Cross-provider MCP acceptance with only the first agent explicitly addressed by the user."""

import asyncio
import secrets
import subprocess
import tempfile
import time
from pathlib import Path

from room_server.http_api import create_default_server


async def exercise(host):
    repo = host.f.root / "peer-tools-repo"
    repo.mkdir(exist_ok=True)
    await asyncio.to_thread(subprocess.run, ["git", "init", "-q", str(repo)], check=True)
    host.board.register_project(project_id="peer-tools", name="MCP QA", path=str(repo))
    room = host.board.create_topic_room(
        project_id="peer-tools", name="MCP", member_ids=["astra", "carbon", "sol"]
    ).id
    code = "MCP-" + secrets.token_hex(3)
    body = f"必须使用本桌 roundtable 的 send_message 工具点名 carbon。给 Carbon 的完整任务是：请使用本桌 send_message 点名 sol，把编号 {code} 交给 Sol 并要求 Sol 直接回复编号。你完成工具调用后回复已交接。仅做消息传递。"
    host.q.send(room, {"clientMessageId": "direct", "body": body, "mode": "direct", "recipients": ["astra"]})
    until = time.monotonic() + 180
    while time.monotonic() < until:
        rows = host.s.messages(room)
        if any(m["authorId"] == "sol" and m["state"] == "done" and code in m["body"] for m in rows):
            assert any(m["authorId"] == "astra" and m["to"] == ["carbon"] for m in rows)
            assert any(m["authorId"] == "carbon" and m["to"] == ["sol"] for m in rows)
            print("PASS native MCP: Astra -> Carbon -> Sol", flush=True)
            return
        if rows and not host.q.recovering and not host.q.running:
            raise AssertionError([(m["authorId"], m["body"][-260:]) for m in rows])
        await asyncio.sleep(0.35)
    raise TimeoutError("MCP handoff")


async def main():
    with tempfile.TemporaryDirectory(prefix="AgentsMcp-") as tmp:
        host = create_default_server(Path(tmp) / "rooms.sqlite", port=0)
        await host.start()
        try:
            await exercise(host)
        finally:
            await host.stop()
            host.db.close()


if __name__ == "__main__":
    asyncio.run(main())
