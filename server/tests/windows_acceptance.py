"""Exercise the shipping Windows host through its public API. All model activity uses a fresh Git fixture."""

import asyncio
import json
import secrets
import subprocess
import tempfile
import time
import zipfile
from pathlib import Path

from aiohttp import ClientSession
from live_windows import scenario
from room_server.native import Agy, Codex
from room_server.win_process import logon_environment


async def wait_for(call, room, predicate, timeout=220):
    start = time.monotonic()
    while time.monotonic() - start < timeout:
        snap = await call("GET", "rooms/" + room)
        if predicate(snap):
            return snap
        failures = [m for m in snap["messages"] if m["state"] in ("failed", "uncertain")]
        if failures:
            raise AssertionError(failures[-1]["body"][-500:])
        await asyncio.sleep(0.35)
    raise TimeoutError("Timed out awaiting native result")


async def main():
    release = Path(__file__).resolve().parents[2] / "dist" / "agents-0.2.0-windows-x64.zip"
    with tempfile.TemporaryDirectory(prefix="AgentsPackageQA-") as tmp:
        root = Path(tmp)
        repo = root / "repo"
        repo.mkdir()
        await asyncio.to_thread(subprocess.run, ["git", "init", "-q", str(repo)], check=True)
        (repo / "sample.txt").write_text("before\n", encoding="utf8")
        for args in (
            ["add", "sample.txt"],
            ["-c", "user.name=Agents QA", "-c", "user.email=qa@example.invalid", "commit", "-qm", "fixture"],
        ):
            await asyncio.to_thread(subprocess.run, ["git", "-C", str(repo), *args], check=True)
        with zipfile.ZipFile(release) as z:
            z.extractall(root / "app")
        exe = root / "app" / "AgentsHost" / "AgentsHost.exe"
        receipt = root / "pairing.txt"

        async def start_host():
            receipt.unlink(missing_ok=True)
            p = await asyncio.create_subprocess_exec(
                *[
                    str(exe),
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
            for _ in range(200):
                if receipt.exists() and len(receipt.read_text().split()) == 2:
                    port, code = receipt.read_text().split()
                    return p, f"http://127.0.0.1:{port}/api/v1/", code
                if p.returncode is not None:
                    raise RuntimeError(f"Packaged host stopped ({p.returncode})")
                await asyncio.sleep(0.1)
            p.terminate()
            await asyncio.wait_for(p.wait(), 10)
            raise TimeoutError("Packaged host did not start")

        host, base, code = await start_host()
        try:
            async with ClientSession() as client:

                async def call(method, endpoint, **body):
                    async with client.request(method, base + endpoint, json=body if body else None) as res:
                        raw = await res.text()
                        if res.status >= 400:
                            raise RuntimeError(f"{res.status} {endpoint}: {raw[:600]}")
                        return json.loads(raw) if raw else {}

                pair = await call("POST", "pair", code=code, deviceName="Release QA")
                client.headers["Authorization"] = "Bearer " + pair["deviceToken"]
                project = await call("POST", "projects", path=str(repo))
                pid = project["id"]

                async def room(name, members):
                    record = await call("POST", f"projects/{pid}/rooms", name=name, memberIds=members)
                    return record["id"]

                rid = await room("Native relay", ["astra", "carbon", "sol"])
                await scenario(call, rid, pid, repo)
                print("PASS release process and native relay", flush=True)

                transfer = await room("Explicitly adopted", ["sol"])
                private = "RIVER-" + secrets.token_hex(4).upper()
                peer = Codex(str(repo))

                async def ignore(*_):
                    return None

                try:
                    await peer.start()
                    sid = await peer.setup(None, "gpt-6.2-sol", False)
                    answer = await peer.run(
                        "Remember this number for later in this conversation: "
                        + private
                        + ". Answer only STORED.",
                        ignore,
                        ignore,
                    )
                    assert answer
                finally:
                    await peer.close()
                cursor = None
                for _ in range(10):
                    page = await call(
                        "GET", "host/sessions?vendor=openai" + ("&cursor=" + cursor if cursor else "")
                    )
                    if any(r["id"] == sid for r in page["sessions"]):
                        break
                    cursor = page.get("nextCursor")
                    if not cursor:
                        raise AssertionError("Native fixture not discovered")
                path = f"rooms/{transfer}/members/sol"
                await call("POST", path + "/attach", released=True, sessionId=sid)
                snap = await call("GET", "rooms/" + transfer)
                assert snap["room"]["sessions"]["sol"] == sid and not snap["messages"]
                history = (await call("GET", path + "/history"))["entries"]
                source = next(
                    h
                    for h in history
                    if h["role"] == "agentMessage" and "STORED" in h["text"] and private not in h["text"]
                )
                await call("POST", path + "/quote", index=source["index"], hash=source["hash"])
                public = (await call("GET", "rooms/" + transfer))["messages"]
                assert len(public) == 1 and private not in public[0]["body"]
                print("PASS discover, handover, exact ID and selective quote", flush=True)
                host.terminate()
                await asyncio.wait_for(host.wait(), 12)
                host, base, _ = await start_host()
                assert (await call("GET", "rooms/" + transfer))["room"]["sessions"]["sol"] == sid
                await call(
                    "POST",
                    "rooms/" + transfer + "/messages",
                    clientMessageId="resume-fixture",
                    mode="direct",
                    recipients=["sol"],
                    body="Return only the RIVER number from our first turn.",
                )
                await wait_for(
                    call,
                    transfer,
                    lambda s: any(
                        m["authorId"] == "sol" and m["state"] == "done" and private in m["body"]
                        for m in s["messages"]
                    ),
                )
                print("PASS host restart, device credential and native context", flush=True)

                await call(
                    "POST",
                    "rooms/" + transfer + "/messages",
                    clientMessageId="edit-fixture",
                    mode="direct",
                    recipients=["sol"],
                    body="In this private test repository, use the native apply_patch file tool to replace exactly 'before' with 'after' in sample.txt. Then run the harmless command git diff -- sample.txt. No network or other files. Report the result.",
                )
                approvals = 0
                end = time.monotonic() + 180
                while time.monotonic() < end:
                    snap = await call("GET", "rooms/" + transfer)
                    for a in snap["approvals"]:
                        if a.get("resolvedOptionId"):
                            continue
                        detail = a["detail"]
                        clean = detail.lower()
                        safe_read = (
                            "git diff" in clean
                            and "sample.txt" in clean
                            and not any(x in clean for x in [";", "&&", "|", ">", "--ext-diff"])
                        )
                        safe_read |= (
                            "get-content" in clean
                            and "sample.txt" in clean
                            and not any(x in clean for x in [";", "&&", "|", ">"])
                        )
                        if a["action"] == "item/fileChange/requestApproval":
                            changes = a.get("changes", [])
                            safe_read = (
                                bool(changes)
                                and not a.get("grantRoot")
                                and all(
                                    Path(c["path"]).resolve() == repo / "sample.txt" and "+after" in c["diff"]
                                    for c in changes
                                )
                            )
                        choice = next(
                            (
                                o
                                for o in a["options"]
                                if o["kind"] == ("allowOnce" if safe_read else "rejectOnce")
                            ),
                            None,
                        )
                        if choice:
                            await call("POST", "approvals/" + a["id"] + "/resolve", optionId=choice["id"])
                            approvals += 1
                    result = next(
                        (
                            m
                            for m in snap["messages"]
                            if m["replyToId"] == "edit-fixture" and m["state"] != "streaming"
                        ),
                        None,
                    )
                    if result:
                        assert result["state"] == "done", result["body"]
                        break
                    await asyncio.sleep(0.4)
                assert (repo / "sample.txt").read_text(encoding="utf8").strip() == "after", result
                assert approvals > 0, "no native permission request observed"
                assert any("sample.txt" in a.get("diff", "") for a in snap["artifacts"]), snap["artifacts"]
                print(
                    "PASS project write isolation, native file change, patch artifact; approvals observed:",
                    approvals,
                    flush=True,
                )
                await call(
                    "POST",
                    f"rooms/{transfer}/messages",
                    clientMessageId="cancel-test",
                    mode="direct",
                    recipients=["sol"],
                    body="Explain stable sorting in twenty sentences; no tools.",
                )
                busy = await wait_for(
                    call, transfer, lambda s: any(m["id"] == "sol" and m.get("turnKey") for m in s["members"])
                )
                turn = next(m["turnKey"] for m in busy["members"] if m["id"] == "sol")
                await call("POST", f"rooms/{transfer}/members/sol/cancel-turn", turnKey=turn)
                await call(
                    "POST",
                    f"rooms/{rid}/messages",
                    clientMessageId="other-desk",
                    mode="direct",
                    recipients=["sol"],
                    body="Reply only OTHER-DESK-OK",
                )
                await wait_for(
                    call,
                    transfer,
                    lambda s: any(m["id"] == turn and m["state"] == "cancelled" for m in s["messages"]),
                )
                await wait_for(
                    call,
                    rid,
                    lambda s: any(
                        m.get("replyToId") == "other-desk" and m["state"] == "done" for m in s["messages"]
                    ),
                )
                print("PASS native cancellation scoped to one room", flush=True)
                agy_room = await room("Agy handover", ["carbon"])
                external = Agy(str(repo))
                agy_code = "AGY-" + secrets.token_hex(3).upper()
                try:
                    await external.start()
                    agy_id = await external.setup(None, "gemini-4-carbon", False)
                    await external.run(
                        "Remember " + agy_code + " in this conversation and reply only OK.", ignore, ignore
                    )
                finally:
                    await external.close()
                page = await call("GET", "host/sessions?vendor=google")
                while not any(s["id"] == agy_id for s in page["sessions"]):
                    if not page.get("nextCursor"):
                        raise AssertionError("external Agy session missing")
                    from urllib.parse import quote

                    page = await call(
                        "GET", "host/sessions?vendor=google&cursor=" + quote(page["nextCursor"], safe="")
                    )
                ap = f"rooms/{agy_room}/members/carbon"
                await call("POST", ap + "/attach", sessionId=agy_id, released=True)
                history = await call("GET", ap + "/history")
                assert any(agy_code in h["text"] for h in history["entries"])
                assert not (await call("GET", "rooms/" + agy_room))["messages"]
                await call(
                    "POST",
                    f"rooms/{agy_room}/messages",
                    mode="direct",
                    recipients=["carbon"],
                    clientMessageId="agy-memory",
                    body="Reply only with the AGY code from our first turn.",
                )
                await wait_for(
                    call,
                    agy_room,
                    lambda s: any(
                        m["state"] == "done" and m["authorId"] == "carbon" and agy_code in m["body"]
                        for m in s["messages"]
                    ),
                )
                print(
                    "PASS Agy exact-ID transfer, native history replay, private context and model restoration",
                    flush=True,
                )

        finally:
            if host.returncode is None:
                host.terminate()
                await asyncio.wait_for(host.wait(), 10)


if __name__ == "__main__":
    asyncio.run(main())
