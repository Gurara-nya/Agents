"""Paired-device API for desktop projects, seat settings and message presentation."""

import asyncio
import subprocess

from agy_acp.processes import external_environment
from aiohttp import web

from .file_store import ApiError
from .message_parts import parse_message
from .native import executable


class DesktopApi:
    def __init__(self, host):
        self.h = host
        self.f = host.f
        self.projects = host.f.native

    async def open_codex(self, project, *, once=False):
        async with self.projects.locks[project.id, "desktopOpen"]:
            prior = self.h.s.obj("desktopOpen", project.id, "openai")
            if once and prior:
                return prior
            result = await asyncio.to_thread(
                subprocess.run,
                [executable("openai"), "app", project.path],
                env=external_environment(),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=20,
                check=False,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            if result.returncode:
                raise ApiError(502, "desktop_open_failed", "Codex 未能打开桌面目录")
            receipt = {"projectId": project.id, "path": project.path, "status": "launched"}
            with self.h.s.transaction():
                self.h.s.save("desktopOpen", project.id, "openai", receipt)
            return receipt

    async def dispatch(self, req, parts, body):
        method = req.method
        if (
            len(parts) >= 6
            and parts[:2] == ["host", "runtimes"]
            and parts[3] == "models"
            and parts[-1] == "options"
            and method == "GET"
        ):
            return web.json_response(
                await self.f.settings.options(parts[2], "/".join(parts[4:-1]), req.query.get("refresh") == "true")
            )
        if len(parts) >= 3 and parts[0] == "projects" and parts[2] == "native-projects":
            project = self.h.db.get_project(parts[1])
            if not project:
                raise ApiError(404, "project_not_found", "项目不存在")
            if parts[3:] == ["open"] and method == "POST":
                if not self.projects.enabled:
                    raise ApiError(503, "native_desktop_unavailable", "此宿主没有启用原生桌面连接")
                await self.projects.ensure(project, "openai")
                return web.json_response(await self.open_codex(project))
            if parts[3:] == ["sync"] and method == "POST":
                if not self.projects.enabled:
                    raise ApiError(503, "native_desktop_unavailable", "此宿主没有启用原生桌面连接")
                vendors = [body["vendor"]] if body.get("vendor") else ["openai", "google"]
                if any(v not in ("openai", "google") for v in vendors):
                    raise ApiError(400, "unknown_vendor", "未知运行时")
                await asyncio.gather(
                    *(self.projects.ensure(project, v, True) for v in vendors), return_exceptions=True
                )
            elif parts[3:] or method != "GET":
                return None
            return web.json_response(
                {
                    "projectId": project.id,
                    "items": [self.projects.mapping(project.id, v) for v in ("openai", "google")],
                }
            )
        if len(parts) < 3 or parts[0] != "rooms":
            return None
        room, sub = parts[1], parts[2:]
        if not self.h.db.get_room(room):
            raise ApiError(404, "room_not_found", "圆桌不存在")
        if sub == ["start"] and method == "POST":
            task = self.projects.schedule(room)
            if task is None:
                raise ApiError(503, "native_desktop_unavailable", "此宿主没有启用原生桌面连接")
            result = dict(await asyncio.shield(task))
            if body.get("openCodex", True) and any(
                p.get("desktopStatus") == "awaitingDesktopRegistration" for p in result["projects"]
            ):
                try:
                    result["desktopAction"] = await self.open_codex(self.f.project(room), once=True)
                except (ApiError, OSError, subprocess.TimeoutExpired) as exc:
                    result["desktopAction"] = {"status": "error", "error": str(exc)[:360]}
            return web.json_response(result)
        if len(sub) == 3 and sub[0] == "members" and sub[2] in ("settings", "native"):
            member = sub[1]
            self.h.q.participant(room, member, True)
            if sub[2] == "native" and method == "GET":
                return web.json_response(self.projects.seat(room, member))
            if sub[2] == "settings" and method in ("GET", "PATCH"):
                data = (
                    await self.f.settings.change(room, member, body, req.headers.get("If-Match"))
                    if method == "PATCH"
                    else self.f.settings.view(room, member)
                )
                return web.json_response(data, headers={"ETag": data["etag"]})
        if len(sub) == 3 and sub[0] == "messages" and sub[2] == "parts" and method == "GET":
            msg = self.h.s.message(room, sub[1])
            ids = set(self.h.db.get_room(room).member_ids) | {"user", "scribe"}
            data = parse_message(msg, ids, req.query)
            if req.headers.get("If-None-Match") == data["etag"]:
                return web.Response(status=304, headers={"ETag": data["etag"]})
            return web.json_response(data, headers={"ETag": data["etag"]})
        return None
