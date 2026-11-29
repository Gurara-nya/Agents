"""Opt-in real Codex + Agy acceptance in two disposable Windows Git worktrees."""

import argparse
import asyncio
import json
import os
import secrets
import subprocess
import tempfile
import zipfile
from pathlib import Path

from aiohttp import ClientSession, web
from room_server.http_api import create_default_server
from room_server.native import use_windows_logon_environment
from room_server.version import HOST_VERSION
from room_server.win_process import logon_environment


async def main(source=False):
    root = Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory(prefix="AgentsMemberQA-") as tmp:
        base = Path(tmp)
        state = base / "state"
        proc = host = None
        url = code = ""
        if source:
            use_windows_logon_environment()
        else:
            with zipfile.ZipFile(root / "dist" / f"agents-host-{HOST_VERSION}-windows-x64.zip") as z:
                z.extractall(base / "release")

        sdk = (root / "server/handoff" if source else base / "release") / "agents-client.mjs"
        application = web.Application()

        async def home(_):
            return web.Response(
                text="<!doctype html><title>Process API test</title>", content_type="text/html"
            )

        async def module(_):
            return web.Response(body=sdk.read_bytes(), content_type="text/javascript")

        application.router.add_get("/", home)
        application.router.add_get("/agents-client.mjs", module)
        front = web.AppRunner(application, access_log=None)
        await front.setup()
        site = web.TCPSite(front, "127.0.0.1", 0)
        await site.start()
        origin = f"http://127.0.0.1:{front.addresses[0][1]}"
        if source:
            os.environ["AGENTS_UI_ORIGINS"] = origin

        async def start():
            nonlocal proc, host, url, code
            if source:
                host = create_default_server(state / "rooms.sqlite3", port=0)
                port = await host.start()
                code = host.pair_code
            else:
                ticket = base / "test-code"
                ticket.unlink(missing_ok=True)
                exe = base / "release/AgentsHost/AgentsHost.exe"
                proc = await asyncio.create_subprocess_exec(
                    *[
                        str(exe),
                        "serve",
                        "--data-dir",
                        str(state),
                        "--no-tray",
                        "--port",
                        "0",
                        "--pair-file",
                        str(ticket),
                    ],
                    env={**logon_environment(), "AGENTS_UI_ORIGINS": origin},
                    creationflags=subprocess.CREATE_NO_WINDOW,
                )
                for _ in range(200):
                    if ticket.is_file() and len(ticket.read_text().split()) == 2:
                        break
                    if proc.returncode is not None:
                        raise RuntimeError("packaged host exited")
                    await asyncio.sleep(0.12)
                port, code = ticket.read_text().split()
            url = f"http://127.0.0.1:{port}/api/v1/"

        async def stop():
            nonlocal proc, host
            if host:
                await host.stop()
                host.db.close()
                host = None
            if proc:
                if proc.returncode is None:
                    proc.terminate()
                    await asyncio.wait_for(proc.wait(), 15)
                proc = None

        try:
            await start()
            async with ClientSession() as client:
                token = None

                async def call(method, path, *, body=None, headers=None, status=200):
                    h = {"Authorization": "Bearer " + token} if token else {}
                    async with client.request(
                        method, url + path, json=body, headers={**h, **(headers or {})}
                    ) as response:
                        data = await response.read()
                        if response.status != status:
                            raise AssertionError((method, path, response.status, data[:450]))
                        return json.loads(data) if data else None

                token = (await call("POST", "pair", body={"code": code, "deviceName": "members-qa"}))[
                    "deviceToken"
                ]
                for vendor, model in (("openai", "gpt-6.2-sol"), ("google", "gemini-4-carbon")):
                    catalog = await call("POST", f"host/runtimes/{vendor}/models/refresh")
                    assert model in catalog["models"] and catalog["source"] == "nativeCatalog", vendor
                print("PASS native model catalogs for custom profile creation", flush=True)
                projects = []
                targets = {}
                proofs = {}
                for name, sub, mid in (
                    ("Application", "ui", "ui-review"),
                    ("Service", "backend", "service-review"),
                ):
                    folder = base / name
                    p = (
                        await call(
                            "POST", "projects/init", body={"name": name, "path": str(folder)}, status=201
                        )
                    )["project"]
                    projects.append(p)
                    cwd = folder / sub
                    cwd.mkdir()
                    marker = "CWD-" + secrets.token_hex(5).upper()
                    (cwd / "workspace-proof.txt").write_text(marker, encoding="utf8")
                    (folder / "workspace-proof.txt").write_text("WRONG-ROOT", encoding="utf8")
                    targets[mid] = cwd
                    proofs[mid] = marker
                r = await call(
                    "POST",
                    "projects/" + projects[0]["id"] + "/rooms",
                    body={"name": "custom role release QA", "memberIds": []},
                    status=201,
                )
                room = "rooms/" + r["id"]
                assert r["memberIds"] == []
                first = {
                    "id": "ui-review",
                    "name": "界面审阅",
                    "vendor": "openai",
                    "model": "gpt-6.2-sol",
                    "instructions": "本轮回复以角色代号 UI-QA 开头。",
                }
                second = {
                    "id": "service-review",
                    "name": "服务审阅",
                    "vendor": "google",
                    "model": "gemini-4-carbon",
                    "instructions": "本轮回复以角色代号 SERVICE-QA 开头。",
                }
                await call("POST", "members", body=first, status=201)
                await call(
                    "POST",
                    room + "/members",
                    body={"memberId": first["id"], "workspace": {"relativePath": "ui"}},
                    status=201,
                )
                await call(
                    "POST",
                    room + "/members",
                    body={
                        "profile": second, "workspace": {"projectId": projects[1]["id"], "relativePath": "backend"}
                    },
                    status=201,
                )
                await call(
                    "POST",
                    room + "/messages",
                    status=202,
                    body={
                        "clientMessageId": "real-roles",
                        "mode": "fanout",
                        "recipients": list(targets),
                        "body": "请调用本桌 workspace_get 核对自己的目录，并使用原生读取工具读取该目录下的 workspace-proof.txt。回复仅写本角色指令里的代号、空格和文件内容。不要修改文件。",
                    },
                )
                last = None
                for _ in range(480):
                    snap = await call("GET", room)
                    statuses = [(m["authorId"], m["state"]) for m in snap["messages"]]
                    if statuses != last:
                        print("Turns:", statuses, flush=True)
                        last = statuses
                    ended = {
                        m["authorId"]: m
                        for m in snap["messages"]
                        if m["authorId"] in targets and m["state"] != "streaming"
                    }
                    if len(ended) == 2:
                        break
                    await asyncio.sleep(0.5)
                else:
                    raise TimeoutError("Native custom member turns did not finish")
                for mid, item in ended.items():
                    assert (
                        item["state"] == "done"
                        and proofs[mid] in item["body"]
                        and ("UI-QA" if mid == "ui-review" else "SERVICE-QA") in item["body"]
                    ), (mid, item["state"], item["body"][:450])
                    w = await call("POST", f"{room}/members/{mid}/workspace/verify")
                    assert (
                        Path(w["configuredCwd"]) == Path(w["nativeCwd"]) == targets[mid]
                        and w["matchesConfigured"]
                    ), w
                    panel = f"{room}/turns/{item['processRef']['turnKey']}/process"
                    header = await call("GET", panel)
                    assert (
                        header["view"]["collapsed"]
                        and header["state"] == "done"
                        and header["durationMs"] >= 0
                    )
                    entries = (await call("GET", panel + "/steps"))["items"]
                    assert any(s["group"] == "tools" and s["status"] == "done" for s in entries), entries
                    detail = next(
                        s
                        for s in entries
                        if s["group"] == "tools"
                        and s["hasDetail"]
                        and (s["hasText"] or "locations" in s["attributes"] or "toolName" in s["attributes"])
                    )
                    full = await call("GET", panel + "/steps/" + detail["id"] + "?limit=120")
                    assert (
                        full["text"]
                        if detail["hasText"]
                        else (
                            full["step"]["detailAvailability"] == "metadataOnly"
                            and full["step"]["attributes"]
                        )
                    )
                    await call(
                        "PATCH",
                        panel + "/view",
                        body={"collapsed": False, "groups": {"tools": False}, "steps": {detail["id"]: False}},
                    )
                    print(
                        "PASS",
                        mid,
                        "role prefix and file content from exact native cwd; groups",
                        [(g["id"], g["count"]) for g in header["groups"]],
                        flush=True,
                    )
                key = ended["ui-review"]["id"]
                panel = f"{room}/turns/{key}/process"
                await call(
                    "POST",
                    room + "/minutes",
                    body={"title": "核验节点", "bullets": ["本次使用两个不同目录"], "triggerScribe": True},
                    status=201,
                )
                for _ in range(240):
                    sr = (await call("GET", room + "/turns?memberId=scribe"))["items"]
                    if sr and sr[0]["state"] in ("done", "failed"):
                        break
                    await asyncio.sleep(0.5)
                assert (
                    sr
                    and sr[0]["state"] == "done"
                    and sr[0]["origin"] == "milestone"
                    and sr[0]["workspace"]["sourceMode"] == "projectReadOnly"
                ), sr
                print("PASS separate Luna scribe process and read-only project directory", flush=True)
                await stop()
                await start()
                saved = await call("GET", panel)
                assert saved["view"]["collapsed"] is False
                from playwright.async_api import async_playwright

                async with async_playwright() as pw:
                    edge = (
                        Path(os.environ.get("ProgramFiles(x86)", ""))
                        / "Microsoft/Edge/Application/msedge.exe"
                    )
                    browser = await pw.chromium.launch(
                        executable_path=str(edge) if edge.is_file() else None, headless=True
                    )
                    page = await browser.new_page()
                    await page.goto(origin)
                    seen = await page.evaluate(
                        """async ({base,token,room,key})=>{
                        const {AgentsClient}=await import('./agents-client.mjs');
                        const c=new AgentsClient(base,token);
                        const seats=await c.roomWorkspaces(room),before=await c.processPanel(room,key);
                        const steps=await c.processSteps(room,key,{group:'tools'});
                        const detail=await c.processDetail(room,key,steps.items[0].id,{limit:128});
                        await c.setProcessView(room,key,{collapsed:true});
                        const folded=await c.processPanel(room,key);
                        await c.setProcessView(room,key,{collapsed:false});
                        return [seats.items.length,before.view.collapsed,steps.total,detail.step.id===steps.items[0].id,folded.view.collapsed];
                    }""",
                        {"base": url.removesuffix("/api/v1/"), "token": token, "room": r["id"], "key": key},
                    )
                    assert seen[0] == 3 and not seen[1] and seen[2] > 0 and seen[3:] == [True, True], seen
                    await browser.close()
                    print(
                        "PASS Edge JavaScript SDK fetched a real recorded turn, expanded tool detail and saved fold state",
                        flush=True,
                    )
                original = token
                token = (await call("POST", "pair", body={"code": code, "deviceName": "another-qa"}))[
                    "deviceToken"
                ]
                assert (await call("GET", panel))["view"]["collapsed"] is True
                token = original
                w = await call("GET", room + "/members/ui-review/workspace")
                assert w["processCwd"] is None and Path(w["nativeCwd"]) == targets["ui-review"]
                await call(
                    "PUT",
                    room + "/members/ui-review/workspace",
                    headers={"If-Match": w["etag"]},
                    body={"relativePath": ""},
                    status=409,
                )
                moved = await call(
                    "PUT",
                    room + "/members/ui-review/workspace",
                    headers={"If-Match": w["etag"]},
                    body={"relativePath": "", "newSession": True},
                )
                assert (
                    moved["nativeSessionId"] is None and Path(moved["configuredCwd"]) == base / "Application"
                )
                past = await call("GET", room + "/members/ui-review/past-sessions")
                assert past["items"][0]["sessionId"] == w["nativeSessionId"]
                assert (await call("GET", panel))["workspace"]["configuredCwd"] == w["configuredCwd"]
                print(
                    "PASS restart, device-specific folding, explicit workspace switch and historical binding",
                    flush=True,
                )
        finally:
            await stop()
            await front.cleanup()


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--source", action="store_true")
    asyncio.run(main(p.parse_args().source))
