"""Windows opt-in native project & settings acceptance, with isolated vendor project stores."""

import asyncio
import os
import tempfile
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import patch

from aiohttp import ClientSession
from room_server.google_desktop import GoogleDesktop
from room_server.http_api import create_default_server
from room_server.native import Codex
from room_server.native_projects import verify_codex


async def verify():
    with (
        tempfile.TemporaryDirectory(prefix="AgentsDeskAcceptance-", ignore_cleanup_errors=True) as tmp,
        ExitStack() as stack,
    ):
        root = Path(tmp)
        (root / "codex").mkdir()
        stack.enter_context(
            patch.dict(
                os.environ,
                {"CODEX_HOME": str(root / "codex"), "AGENTS_PROJECTS_DIR": str(root / "projects")},
            )
        )
        for module in ("room_server.native_projects", "room_server.fleet"):
            stack.enter_context(
                patch(module + ".GoogleDesktop", lambda: GoogleDesktop(profile=root / "google"))
            )
        host = create_default_server(root / "host/rooms.sqlite3", port=0)
        try:
            base = f"http://127.0.0.1:{await host.start()}/api/v1/"
            async with ClientSession() as client:

                async def api(method, path, body=None, headers=None):
                    async with client.request(method, base + path, json=body, headers=headers) as response:
                        data = await response.json()
                        assert response.status < 300, (path, response.status, data)
                        return data

                paired = await api("POST", "pair", {"code": host.pair_code})
                client.headers["Authorization"] = "Bearer " + paired["deviceToken"]
                p = (await api("POST", "projects/init", {"name": "Native QA"}))["project"]
                room = await api(
                    "POST",
                    f"projects/{p['id']}/rooms",
                    {"name": "Seat acceptance", "memberIds": ["sol", "carbon"]},
                )
                r = "rooms/" + room["id"]
                started = await api("POST", r + "/start", {"openCodex": False})
                assert started["status"] == "ready", started
                seats = {m["memberId"]: m for m in started["members"]}
                again = await api("POST", r + "/start", {"openCodex": False})
                assert {m["memberId"]: m["sessionId"] for m in again["members"]} == {
                    k: v["sessionId"] for k, v in seats.items()
                }
                async with GoogleDesktop(profile=root / "google") as desktop:
                    m = seats["carbon"]
                    assert await desktop.listed(m["nativeProjectId"], m["sessionId"])
                codex = Codex(p["path"])
                try:
                    await codex.start()
                    for k in ("sol", "scribe"):
                        m = seats[k]
                        assert (
                            await verify_codex(codex, m["sessionId"], m["nativeProjectId"])
                            == "afterFirstMessage"
                        )
                finally:
                    await codex.close()
                opts = await api("GET", "host/runtimes/openai/models/gpt-6.2-sol/options")
                assert "high" in opts["reasoningEfforts"]
                member = r + "/members/sol/settings"
                settings = await api("GET", member)
                assert settings["effective"]["accessMode"] == "workspace-write"
                batch = await api("POST", r + "/workspaces/verify", {})
                assert all(seat["matchesConfigured"] is True for seat in batch["items"]), batch
                changed = await api(
                    "PATCH",
                    member,
                    {
                        "reasoningEffort": "high",
                        "accessMode": "danger-full-access",
                        "approvalPolicy": "on-request",
                        "approvalsReviewer": "auto_review",
                    },
                    {"If-Match": settings["etag"]},
                )
                assert (
                    changed["applied"]["accessMode"] == "danger-full-access"
                    and not changed["restrictedByWriteLock"]
                )
                await api("POST", r + "/members/sol/start", {})
                applied = (await api("GET", member))["applied"]
                assert (
                    applied["reasoningEffort"],
                    applied["accessMode"],
                    applied["approvalsReviewer"],
                ) == ("high", "danger-full-access", "auto_review"), applied
                await api("POST", r + "/members/sol/stop", {})
                await api("POST", f"projects/{p['id']}/files/directories", {"path": "sub"})
                seat = r + "/members/sol"
                workspace = await api("GET", seat + "/workspace")
                await api(
                    "PUT",
                    seat + "/workspace",
                    {"relativePath": "sub", "newSession": True},
                    {"If-Match": workspace["etag"]},
                )
                moved = await api("POST", r + "/start", {"openCodex": False})
                assert moved["status"] == "ready", moved
                current = await api("GET", seat + "/workspace")
                original = seats["sol"]["sessionId"]
                assert current["nativeSessionId"] != original and current["relativePath"] == "sub"
                restored = await api(
                    "POST",
                    seat + "/past-sessions/" + original + "/restore",
                    {},
                    {"If-Match": current["etag"]},
                )
                assert restored["nativeSessionId"] == original and Path(restored["nativeCwd"]) == Path(
                    p["path"]
                )
                print(
                    "PASS new Git, both genuine native projects, three stable seat IDs, native restart visibility, model options, shared file access, provider policy readback, batch verification and restoration of the original native session."
                )
        finally:
            await host.stop()
            host.db.close()


if __name__ == "__main__":
    asyncio.run(verify())
