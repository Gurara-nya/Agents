"""Opt-in native acceptance. Uses a new temporary repository, database and model sessions."""

import asyncio
import json
import secrets
import subprocess
import tempfile
import time
from pathlib import Path

from aiohttp import ClientSession
from room_server.http_api import create_default_server


async def main():
    with tempfile.TemporaryDirectory(prefix="AgentsLive-") as tmp:
        root = Path(tmp)
        repo = root / "repo"
        repo.mkdir()
        await asyncio.to_thread(subprocess.run, ["git", "init", "-q", str(repo)], check=True)
        (repo / "sample.txt").write_text("before\n", encoding="utf8")
        await asyncio.to_thread(subprocess.run, ["git", "-C", str(repo), "add", "sample.txt"], check=True)
        await asyncio.to_thread(subprocess.run,
            [
                "git",
                "-C",
                str(repo),
                "-c",
                "user.name=Agents QA",
                "-c",
                "user.email=qa@example.invalid",
                "commit",
                "-qm",
                "fixture",
            ],
            check=True,
        )
        db = root / "state" / "rooms.sqlite"
        server = create_default_server(db, mirror_dir=root / "exports", port=0)
        port = await server.start()
        async with ClientSession() as client:
            base = f"http://127.0.0.1:{port}/api/v1/"

            async def call(method, endpoint, **body):
                async with client.request(method, base + endpoint, json=body if body else None) as res:
                    raw = await res.text()
                    if res.status >= 400:
                        raise RuntimeError(f"{res.status} {endpoint}: {raw[:500]}")
                    return json.loads(raw) if raw else {}

            try:
                pair = await call("POST", "pair", code=server.pair_code, deviceName="Windows QA")
                client.headers["Authorization"] = "Bearer " + pair["deviceToken"]
                project = await call("POST", "projects", path=str(repo))
                r = await call(
                    "POST",
                    "projects/" + project["id"] + "/rooms",
                    name="Windows acceptance",
                    memberIds=["astra", "carbon", "sol"],
                )
                await scenario(call, r["id"], project["id"], repo)
            finally:
                await server.stop()
                server.db.close()


async def scenario(call, room, pid, repo):
    prefix = "rooms/" + room
    marker = "ORBIT-" + secrets.token_hex(3).upper()
    await call(
        "POST",
        prefix + "/messages",
        clientMessageId="live-chain",
        mode="relay",
        recipients=["astra", "carbon", "sol"],
        body="请在你自己的正式回复中原样给出编号 "
        + marker
        + "。这是一次三人传递验证，只回复编号，无需操作文件、工具或额外说明。",
        relay={"handoffLimit": 3, "doneWhen": "Sol 回传同一编号"},
    )
    deadline = time.monotonic() + 420
    last = None
    while time.monotonic() < deadline:
        snap = await call("GET", prefix)
        state = [(m["authorId"], m["state"]) for m in snap["messages"]]
        if state != last:
            print("Turns:", state, flush=True)
            last = state
        bad = [m for m in snap["messages"] if m["state"] in ("uncertain", "failed")]
        if bad:
            raise RuntimeError(str([(m["authorId"], m["body"][-700:]) for m in bad]))
        if all(
            any(
                m["authorId"] == name and m["state"] == "done" and marker in m["body"]
                for m in snap["messages"]
            )
            for name in ("astra", "carbon", "sol")
        ):
            if any(n["track"] == "scribe" for n in snap["minutes"]):
                print("PASS native relay, native bindings, aligned minutes", flush=True)
                return
            if snap["scribe"].get("error"):
                raise RuntimeError(snap["scribe"]["error"])
        await asyncio.sleep(1)
    raise TimeoutError("native relay timed out")


if __name__ == "__main__":
    asyncio.run(main())
