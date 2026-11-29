"""Opt-in release/browsers acceptance; all files, processes, accounts and repos in this test are disposable.
Requires the optional acceptance dependencies and an installed Windows Edge or Chrome.
"""

import asyncio
import functools
import http.server
import importlib.util
import io
import json
import os
import shutil
import subprocess
import tempfile
import threading
import wave
import zipfile
from pathlib import Path

import imageio_ffmpeg
from aiohttp import ClientSession
from docx import Document
from openpyxl import Workbook
from PIL import Image
from playwright.async_api import async_playwright
from pptx import Presentation
from pptx.util import Inches
from test_workspace_api import pdf_fixture

ROOT = Path(__file__).resolve().parents[2]
from room_server.version import HOST_VERSION as VERSION


class QuietFiles(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


async def start(exe, data, env):
    receipt = data.parent / "qa-pair"
    receipt.unlink(missing_ok=True)
    child = await asyncio.create_subprocess_exec(
        *[str(exe), "serve", "--no-tray", "--port", "0", "--data-dir", str(data), "--pair-file", str(receipt)],
        cwd=exe.parent,
        env=env,
        creationflags=subprocess.CREATE_NO_WINDOW,
    )
    try:
        for _ in range(250):
            if child.returncode is not None:
                raise RuntimeError(f"Host exited: {child.returncode}")
            if receipt.is_file() and len(receipt.read_text().split()) == 2:
                port, code = receipt.read_text().split()
                return child, f"http://127.0.0.1:{port}", code
            await asyncio.sleep(0.12)
        raise TimeoutError("Host readiness")
    except BaseException:
        if child.returncode is None:
            child.terminate()
            await asyncio.wait_for(child.wait(), 15)
        raise


def assets(dest):
    doc = Document()
    doc.add_paragraph("项目交付正文")
    t = doc.add_table(rows=1, cols=2)
    t.cell(0, 0).text = "字段"
    t.cell(0, 1).text = "值"
    doc.save(dest / "report.docx")
    wb = Workbook()
    wb.active.title = "概览"
    ws = wb.create_sheet("曲线")
    ws["B4"] = "时间"
    ws["C4"] = "=2+3"
    wb.save(dest / "values.xlsx")
    deck = Presentation()
    for line in ("开题", "验收"):
        slide = deck.slides.add_slide(deck.slide_layouts[6])
        slide.shapes.add_textbox(Inches(1), Inches(1), Inches(4), Inches(1)).text = line
    deck.save(dest / "talk.pptx")
    (dest / "page.pdf").write_bytes(pdf_fixture())
    Image.new("RGB", (96, 48), "navy").save(dest / "image.webp")
    with wave.open(str(dest / "sound.wav"), "wb") as wav:
        wav.setparams((1, 2, 8000, 0, "NONE", "uncompressed"))
        wav.writeframes(b"\0\0" * 4000)
    subprocess.run(
        [
            imageio_ffmpeg.get_ffmpeg_exe(),
            "-loglevel",
            "error",
            "-f",
            "lavfi",
            "-i",
            "color=c=blue:s=64x48:d=1:r=8",
            "-vcodec",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            str(dest / "video.mp4"),
        ],
        check=True,
    )
    (dest / "photo.bin").write_bytes(b"\x00\x80\xff")
    with zipfile.ZipFile(dest / "report.zip", "w", zipfile.ZIP_DEFLATED) as z:
        z.write(dest / "report.docx", "report.docx")


async def main():
    with tempfile.TemporaryDirectory(prefix="AgentsApiRelease-") as tmp:
        root = Path(tmp)
        for version, name, folder in (
            ("0.3.0", "agents-host-0.3.0-windows-x64.zip", "old"),
            (VERSION, f"agents-host-{VERSION}-windows-x64.zip", "new"),
        ):
            with zipfile.ZipFile(ROOT / "dist" / name) as z:
                assert z.testzip() is None
                z.extractall(root / folder)
        frontend = root / "www"
        frontend.mkdir()
        (frontend / "index.html").write_text("<!doctype html><title>API test</title>", encoding="utf8")
        shutil.copy2(root / "new/agents-client.mjs", frontend)
        handler = functools.partial(QuietFiles, directory=str(frontend))
        web = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        thread = threading.Thread(target=web.serve_forever, daemon=True)
        thread.start()
        origin = f"http://127.0.0.1:{web.server_port}"
        env = dict(
            os.environ,
            AGENTS_PROJECTS_DIR=str(root / "new-projects"),
            AGENTS_UI_ORIGINS=origin,
            PYTHONUTF8="1",
        )
        state = root / "state"
        proc = None
        try:
            project = root / "existing"
            project.mkdir()
            await asyncio.to_thread(subprocess.run, ["git", "init", "-q", str(project)], check=True)
            proc, base, code = await start(root / "old/AgentsHost/AgentsHost.exe", state, env)
            async with ClientSession() as client:
                token = None

                async def call(method, url, *, want=200, **args):
                    headers = dict(args.pop("headers", {}))
                    if token:
                        headers["Authorization"] = "Bearer " + token
                    async with client.request(
                        method, base + "/api/v1/" + url, headers=headers, **args
                    ) as res:
                        raw = await res.read()
                        if res.status != want:
                            raise AssertionError((method, url, res.status, raw[:350]))
                        return json.loads(raw) if raw and res.content_type == "application/json" else raw

                token = (await call("POST", "pair", json={"code": code, "deviceName": "existing-device"}))[
                    "deviceToken"
                ]
                oldp = await call("POST", "projects", json={"path": str(project)})
                oldroom = await call(
                    "POST",
                    f"projects/{oldp['id']}/rooms",
                    want=201,
                    json={"name": "old-room", "memberIds": ["sol"]},
                )
                oldr = "rooms/" + oldroom["id"]
                await call(
                    "POST",
                    oldr + "/messages",
                    want=202,
                    json={"clientMessageId": "old-message", "mode": "group", "body": "legacy", "recipients": []},
                )
                proc.terminate()
                await asyncio.wait_for(proc.wait(), 15)
                # Demonstrate a packaged backend without the system Git executable.
                env["PATH"] = str(Path(os.environ["SystemRoot"]) / "System32")
                proc, base, code = await start(root / "new/AgentsHost/AgentsHost.exe", state, env)
                caps = await call("GET", "capabilities")
                assert caps["git"]["cliAvailable"] is False, caps
                snap = await call("GET", oldr)
                assert snap["messages"][0]["body"] == "legacy"
                print(
                    "PASS 0.3 database, room, old message and original device token reopened under the current host",
                    flush=True,
                )
                path = root / "new/smoke.py"
                loader = importlib.util.spec_from_file_location("release_smoke", path)
                sample = importlib.util.module_from_spec(loader)
                loader.loader.exec_module(sample)
                await asyncio.to_thread(sample.exercise, base, code)
                print("PASS packaged stdlib handoff example and first commit with no git.exe", flush=True)
                spec = await call("GET", "openapi.json")
                assert spec == json.loads((root / "new/openapi.json").read_text(encoding="utf8"))
                current = await call("POST", "projects/init", want=201, json={"name": "Preview QA"})
                project_api = "projects/" + current["project"]["id"]
                files = project_api + "/files"
                local = root / "source"
                local.mkdir()
                await asyncio.to_thread(assets, local)
                results = {}
                for file in local.iterdir():
                    await call(
                        "PUT",
                        files + "/content",
                        want=201,
                        params={"path": file.name},
                        data=file.read_bytes(),
                        headers={"If-None-Match": "*"},
                    )
                    options = {"path": file.name}
                    if file.suffix in (".xlsx", ".pptx"):
                        options["page"] = "1"
                    results[file.suffix] = await call("GET", files + "/preview", params=options)
                assert results[".docx"]["blocks"][0]["text"] == "项目交付正文"
                assert results[".docx"]["blocks"][1]["cells"] == ["字段", "值"]
                assert results[".xlsx"]["sheets"] == ["概览", "曲线"] and results[".xlsx"]["rows"][0] == {
                    "number": 4,
                    "cells": ["", "时间", "=2+3"],
                }
                assert results[".pptx"]["paragraphs"] == ["验收"] and results[".pptx"]["pages"] == 2
                assert (
                    "Visible page text" in results[".pdf"]["text"]
                    and results[".zip"]["entries"][0]["name"] == "report.docx"
                )
                assert (
                    results[".bin"]["kind"] == "binary"
                    and results[".wav"]["kind"] == "audio"
                    and results[".mp4"]["kind"] == "video"
                )
                for name in ("image.webp", "page.pdf"):
                    png = await call("GET", files + "/render", params={"path": name, "edge": 96})
                    assert Image.open(io.BytesIO(png)).size == (96, 48)
                print(
                    "PASS real Word, Excel, PowerPoint, PDF text and PNG, WebP, WAV, MP4, ZIP and binary fallback",
                    flush=True,
                )
                async with async_playwright() as pw:
                    exe = next(
                        (
                            p
                            for p in [
                                Path(os.environ.get("ProgramFiles(x86)", ""))
                                / "Microsoft/Edge/Application/msedge.exe",
                                Path(os.environ.get("ProgramFiles", ""))
                                / "Google/Chrome/Application/chrome.exe",
                            ]
                            if p.is_file()
                        ),
                        None,
                    )
                    browser = await pw.chromium.launch(
                        executable_path=str(exe) if exe else None, headless=True
                    )
                    page = await browser.new_page()
                    await page.goto(origin)
                    result = await page.evaluate(
                        """async ({base,token,id,room})=>{
                        const {AgentsClient}=await import('/agents-client.mjs');
                        const c=new AgentsClient(base,token);
                        const boot=await c.json('GET','bootstrap');
                        const socket=await c.socket(boot.cursor);
                        const pending=new Promise((resolve,reject)=>{const timer=setTimeout(()=>reject(Error('where is event')),6000);
                            socket.onmessage=e=>{const m=JSON.parse(e.data);if(m.type==='project.files.changed'){clearTimeout(timer);resolve(m.data.operation)}};});
                        await new Promise((ok,no)=>{if(socket.readyState===WebSocket.OPEN)ok();else{socket.onopen=ok;socket.onerror=no}});
                        const item=await c.saveText(id,'浏览器.md','# 实际浏览器');
                        const px=await c.preview(id,'浏览器.md');
                        const ev=await pending;socket.close();
                        const media=await c.preview(id,'video.mp4');
                        const {url}=await c.viewUrl(media.links['view-link']);
                        const ranged=await fetch(url,{headers:{Range:'bytes=0-15'}});
                        const vid=document.createElement('video');vid.preload='metadata';vid.muted=true;
                        const played=new Promise((ok,no)=>{const t=setTimeout(()=>no(Error('media timeout')),10000);vid.onloadedmetadata=()=>{clearTimeout(t);ok([vid.videoWidth,vid.videoHeight,vid.duration])};vid.onerror=()=>no(Error('video load'))});vid.src=url;
                        const geometry=await played;vid.removeAttribute('src');vid.load();
                        return {version:item.etag===px.etag,ev,code:ranged.status,bytes:(await ranged.arrayBuffer()).byteLength,geometry};
                    }""",
                        {"base": base, "token": token, "id": current["project"]["id"], "room": oldroom["id"]},
                    )
                    assert (
                        result["version"]
                        and result["ev"] == "write"
                        and result["code"] == 206
                        and result["bytes"] == 16
                        and result["geometry"][:2] == [64, 48]
                    ), result
                    print(
                        "PASS browser fetch CORS, JS sample, WS ticket, Range and native video metadata:",
                        result["geometry"],
                        flush=True,
                    )
                    await browser.close()
                await call("DELETE", "device", want=204)
        finally:
            if proc and proc.returncode is None:
                proc.terminate()
                await asyncio.wait_for(proc.wait(), 15)
            web.shutdown()
            web.server_close()
            thread.join(2)


if __name__ == "__main__":
    asyncio.run(main())
