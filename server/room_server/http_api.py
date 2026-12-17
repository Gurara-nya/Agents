"""Loopback HTTP/WebSocket host. Device and native MCP credentials have distinct scopes."""

from __future__ import annotations

import asyncio
import hmac
import json
import logging
import os
import re
import secrets
import socket
import time
import uuid
from collections import defaultdict
from pathlib import Path
from urllib.parse import urlsplit

from aiohttp import web

from . import host_dirs
from .autocomplete_api import AutocompleteApi
from .board_service import BoardService
from .collaboration_api import CollaborationAPI
from .collaboration_service import Collaboration
from .desktop_api import DesktopApi
from .effects import Effects
from .errors import NotFound
from .file_api import FileApi, local_only, reveal_route
from .file_store import ApiError, disk_error, number
from .fleet import Conflict, Fleet
from .hooks import HookBus
from .host_settings import HostSettings
from .http_cache import (
    CONTENT_HASH,
    CURSOR,
    IF_CONTENT_HASH,
    finish,
    json_result,
    slim_message,
    slim_messages,
)
from .ledger import Ledger, digest
from .mcp_tools import McpRouter
from .member_api import MemberApi
from .message_events import LegacyMessages, event_mode
from .minutes_service import MinutesService
from .models import utc_now_iso
from .projects import discover, project_path_key
from .relay_link import FORWARDED_HOST, RelayLink
from .room_pages import approval_page, bounded_extras, minutes_page
from .scheduler import Scheduler
from .settings_page import SettingsPage
from .storage import RoomDatabase
from .table_routes import TableRoutes
from .timeline_search import TimelineSearch
from .version import HOST_VERSION
from .work_items import WorkItems

REQUEST_ID = web.RequestKey("request_id", str) if hasattr(web, "RequestKey") else "request_id"
LOOPBACK_NAMES = frozenset({"127.0.0.1", "localhost", "::1"})
CORS_ORIGIN = web.RequestKey("cors", str) if hasattr(web, "RequestKey") else "cors"


class RoomHttpServer(TableRoutes):
    def __init__(
        self,
        *,
        db,
        hooks,
        board,
        minutes,
        mcp,
        host="127.0.0.1",
        port=18820,
        data_dir=None,
        factory=None,
        live_scribe=False,
        reveal_launcher=None,
    ):
        if host != "127.0.0.1":
            raise ValueError("宿主仅监听回环接口")
        self.db, self.hooks, self.board, self.minutes, self.mcp = db, hooks, board, minutes, mcp
        self.host, self.port = host, port
        self.data_dir = Path(data_dir).resolve() if data_dir is not None else None
        self.s = Ledger(db)
        self.f = Fleet(self.s, data_dir or Path.cwd(), **({"factory": factory} if factory else {}))
        self.production = live_scribe
        self.f.native.enabled = (
            self.f.native.enabled and live_scribe and os.environ.get("AGENTS_NATIVE_PROJECTS", "1") != "0"
        )
        self.q = Scheduler(self.s, self.f, board, minutes)
        self.settings = HostSettings(self.s)
        self.q.settings = self.settings
        self.search = TimelineSearch(self.s, self.q.trace)
        self.effects = Effects(self)
        self.db.effects = self.effects
        self.q.effects = self.effects
        self.mcp.scheduler = self.q
        if live_scribe:
            minutes.defer_scribe = self.q.queue_scribe
            minutes.scribe_model_for_room = lambda room: self.q.scribe_info(room)["model"]
        self.runner = None
        self.streams = set()
        self.stream_signal = None
        self.maintenance = None
        self.git_lock = defaultdict(asyncio.Lock)
        self.files = FileApi(self, reveal_launcher=reveal_launcher)
        self.q.files = self.files
        self.work_items = self.q.work_items = WorkItems(self)
        self.collab = self.q.collab = Collaboration(self)
        self.steer_locks = defaultdict(asyncio.Lock)
        self.collaboration_api = CollaborationAPI(self)
        from .orchestrator.api import OrchestratorAPI

        self.orchestrator = OrchestratorAPI(self)
        self.q.orchestrator = self.orchestrator.e
        self.member_api = MemberApi(self)
        self.desktop_api = DesktopApi(self)
        self.autocomplete = AutocompleteApi(self.s)
        self.minutes.workspace_project_for_member = self.f.workspace_project
        self.allowed_origins = {
            s.strip().rstrip("/") for s in os.environ.get("AGENTS_UI_ORIGINS", "").split(",") if s.strip()
        }
        self.trusted_hosts = {"127.0.0.1", "localhost", "::1"} | {
            v.strip().lower() for v in os.environ.get("AGENTS_HOST_NAMES", "").split(",") if v.strip()
        }
        # Requests from the user's relay server arrive with Host: relay.invalid and X-Forwarded-For, so they
        # pass the host check but are never treated as local (settings page, /mcp, reveal stay local-only).
        self.allowed_hosts = self.trusted_hosts | {FORWARDED_HOST}
        self.relay = RelayLink(self.data_dir) if self.data_dir else None
        self.renew_pairing()
        self.settings_page = SettingsPage(self)

    def renew_pairing(self):
        self.pair_code = f"{secrets.randbelow(1000000):06d}"
        self.expires = time.monotonic() + 300
        self.attempts = 0
        if self.relay:
            self.relay.set_pairing(self.pair_code, self.expires)
        return self.pair_code

    async def start(self):
        app = web.Application(client_max_size=1024 * 1024)
        app.on_response_prepare.append(self.response_headers)
        app.router.add_route("*", "/{tail:.*}", self.handle)
        self.runner = web.AppRunner(app, access_log=None)
        await self.runner.setup()
        site = web.TCPSite(self.runner, self.host, self.port)
        await site.start()
        self.autocomplete.closing = False
        loop = asyncio.get_running_loop()
        self.stream_signal = loop.create_future()
        self.db.event_listener = lambda: loop.call_soon_threadsafe(self.wake_streams)
        self.port = self.runner.addresses[0][1]
        self.files.recover_pending()
        if self.production:
            with self.s.transaction():
                self.s.sql.execute("DELETE FROM member_tokens")
        self.f.url = f"http://127.0.0.1:{self.port}/mcp"
        self.settings_page.publish()
        if self.relay:
            await self.relay.start(self.port)
        self.q.recovery = asyncio.create_task(self.q.recover())

        def prepare_existing(task):
            if not task.cancelled() and not task.exception() and self.runner:
                for room in self.db.list_rooms():
                    with self.s.transaction():
                        self.effects.native_pending(room.id, startup=True)

        self.q.recovery.add_done_callback(prepare_existing)
        self.maintenance = asyncio.create_task(self._maintain())
        self.search.start()
        self.effects.start()
        return self.port

    def wake_streams(self):
        if self.stream_signal is not None and not self.stream_signal.done():
            previous = self.stream_signal
            self.stream_signal = asyncio.get_running_loop().create_future()
            previous.set_result(None)

    async def _maintain(self):
        while True:
            await asyncio.sleep(30)
            await self.f.reap_idle(self.settings.get()["idleMinutes"] * 60)
            self.collaboration_api.automations.tick()
            self.orchestrator.e.tick()
            self.settings.prune(self.q.trace)
            self.s.sql.execute("PRAGMA wal_checkpoint(PASSIVE)")
            self.f.native.refresh_desktop_registrations()
            self.files.attachments.collect()
            with self.s.transaction():
                self.s.sql.execute(
                    "DELETE FROM events WHERE seq < ? AND seq <= coalesce((SELECT min(seq) FROM stream_heads),9223372036854775807) AND julianday(created_at) < julianday('now','-1 day')",
                    (self.s.cursor() - 10000,),
                )

    async def stop(self):
        self.db.event_listener = None
        self.wake_streams()
        if self.relay:
            await self.relay.close()
        self.settings_page.withdraw()
        await self.orchestrator.e.conductor.close()
        await self.autocomplete.close()
        await self.search.close()
        await self.f.native.close()
        if self.maintenance:
            self.maintenance.cancel()
            await asyncio.gather(self.maintenance, return_exceptions=True)
        for ws in list(self.streams):
            await ws.close()
        await self.effects.close()
        await self.q.close()
        self.s.streams.close()
        if self.runner:
            await self.runner.cleanup()
            self.runner = None

    async def response_headers(self, req, response):
        response.headers["X-Request-Id"] = req.get(REQUEST_ID, "")
        response.headers.setdefault("X-Content-Type-Options", "nosniff")
        response.headers.setdefault("Cache-Control", "no-store")
        if req.get(CORS_ORIGIN):
            response.headers["Access-Control-Allow-Origin"] = req[CORS_ORIGIN]
            response.headers["Vary"] = "Origin"
            response.headers["Access-Control-Expose-Headers"] = (
                "ETag, X-Source-ETag, Content-Length, Content-Range, Accept-Ranges, Content-Disposition, X-Request-Id, "
                f"{CONTENT_HASH}, {CURSOR}"
            )

    @staticmethod
    async def json_body(req):
        from .contract import validate_input

        limit = 12 * 1024**2 if req.path.endswith("/files/text") else 1024**2
        if req.content_length is not None and req.content_length > limit:
            raise ApiError(413, "request_too_large", "JSON 请求超过上限", maxBytes=limit)
        payload = bytearray()
        if req.can_read_body:
            async for chunk in req.content.iter_chunked(65536):
                if len(payload) + len(chunk) > limit:
                    raise ApiError(413, "request_too_large", "JSON 请求超过上限", maxBytes=limit)
                payload.extend(chunk)
        try:
            body = json.loads(payload.decode("utf-8")) if payload else {}
        except (ValueError, UnicodeError, RecursionError) as e:
            raise ApiError(400, "invalid_json", "请求体必须是合法的 UTF-8 JSON") from e
        if not isinstance(body, dict):
            raise ApiError(400, "invalid_json", "JSON 请求体必须是对象")
        validate_input(req.method, req.path, body)
        return body

    def error(self, req, status, code, message, details=None):
        headers = {}
        if status == 416 and details and "size" in details:
            headers["Content-Range"] = f"bytes */{details['size']}"
        return web.json_response(
            {"error": message, "code": code, "requestId": req[REQUEST_ID], "details": details or {}},
            status=status,
            headers=headers,
        )

    async def handle(self, req):
        return await finish(req, await self._handle(req))

    def health(self):
        return {
            "protocol": 1,
            "appId": "agents-host",
            "name": socket.gethostname(),
            "version": HOST_VERSION,
            "runtimes": ["Codex App Server", "Agy ACP", "DeepSeek Harness ACP"],
        }

    async def _handle(self, req):
        incoming = req.headers.get("X-Request-Id", "")
        req[REQUEST_ID] = incoming if re.fullmatch("[A-Za-z0-9._-]{1,80}", incoming) else uuid.uuid4().hex
        try:
            hostname = urlsplit("//" + req.host).hostname
            if (hostname or "").lower() not in self.allowed_hosts:
                if (
                    req.method == "POST"
                    and req.path.startswith("/api/v1/")
                    and reveal_route(req.path[len("/api/v1/") :].strip("/").split("/"))
                ):
                    raise local_only()
                raise ApiError(403, "host_forbidden", "请求主机不在允许列表")
            origin = req.headers.get("Origin")
            if origin and origin not in self.allowed_origins and origin != f"{req.scheme}://{req.host}":
                raise ApiError(403, "origin_forbidden", "浏览器来源未配置")
            if origin:
                req[CORS_ORIGIN] = origin
            if req.method == "OPTIONS" and req.path.startswith("/api/v1/"):
                return web.Response(
                    status=204,
                    headers={
                        "Access-Control-Allow-Methods": "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS",
                        "Access-Control-Allow-Headers": "Authorization, Content-Type, If-Match, If-None-Match, If-Range, Range, X-Request-Id, "
                        + IF_CONTENT_HASH,
                        "Access-Control-Max-Age": "300",
                    },
                )
            if req.path == "/mcp" and req.method == "POST":
                if (hostname or "").lower() not in LOOPBACK_NAMES:
                    # Native runtimes reach MCP at 127.0.0.1; never through a published domain.
                    raise ApiError(403, "local_only", "成员工具接口只接受本机连接")
                status, data = await self.mcp.handle_jsonrpc(
                    await req.json(), authorization=req.headers.get("Authorization")
                )
                return (
                    web.json_response(data, status=status)
                    if data is not None
                    else web.Response(status=status)
                )
            if self.settings_page.handles(req.path):
                return await self.settings_page.handle(req)
            if not req.path.startswith("/api/v1/"):
                raise web.HTTPNotFound()
            parts = req.path[len("/api/v1/") :].strip("/").split("/")
            if parts == ["health"] and req.method == "GET":
                return web.json_response(self.health())
            if len(parts) == 2 and parts[0] == "views":
                return await self.files.view(req, parts[1])
            if parts == ["pair"] and req.method == "POST":
                body = await self.json_body(req)
                if self.attempts >= 8 or time.monotonic() > self.expires or not self.pair_code:
                    raise web.HTTPUnauthorized(text="配对码已失效：请右键任务栏右下角的 AgentsHost 图标，选「获取配对码」，用新的 6 位码再试一次")
                self.attempts += 1
                if not hmac.compare_digest(str(body.get("code", "")).encode(), self.pair_code.encode()):
                    if self.attempts >= 8 and self.relay:
                        self.relay.set_pairing()
                    raise web.HTTPUnauthorized(text="配对码无效")
                secret = secrets.token_urlsafe(36)
                device = digest(secret)
                with self.s.transaction():
                    self.s.sql.execute(
                        "INSERT INTO host_devices VALUES(?,?,?)",
                        (device, str(body.get("deviceName", "Windows")), utc_now_iso()),
                    )
                self.pair_code = None
                if self.relay:
                    self.relay.set_pairing()
                return web.json_response({"deviceId": device[:12], "deviceToken": secret})
            auth = req.headers.get("Authorization", "")
            device = digest(auth[7:]) if auth.startswith("Bearer ") else ""
            if parts == ["stream"] and req.method == "GET" and req.query.get("ticket"):
                device = self.files.stream_device(req.query["ticket"])
            if not self.s.sql.execute("SELECT 1 FROM host_devices WHERE hash=?", (device,)).fetchone():
                raise web.HTTPUnauthorized(text="设备需要配对")
            if parts == ["stream"] and req.method == "GET":
                return await self.websocket(req, device)
            if self.files.handles(parts):
                return await self.files.dispatch(req, parts, device)
            body = await self.json_body(req) if req.method in ("POST", "PATCH", "PUT") else {}
            if parts[0] == "autocomplete":
                return await self.autocomplete.dispatch(req, parts[1:], body, device)
            desktop = await self.desktop_api.dispatch(req, parts, body)
            if desktop is not None:
                return desktop
            if parts == ["host", "settings"] and req.method == "PATCH":
                result = self.settings.patch(body, req.headers.get("If-Match"))
                return web.json_response(result, headers={"ETag": result["etag"]})
            if (
                len(parts) == 5
                and parts[0] == "rooms"
                and parts[2] == "members"
                and parts[4] == "approval-rules"
                and req.method == "PUT"
            ):
                self.approval_seat(parts[1], parts[3])
                out = self.q.rules.put(parts[1], parts[3], body.get("rules"), req.headers.get("If-Match"))
                return web.json_response(out, headers={"ETag": out["etag"]})
            orchestrated = self.orchestrator.dispatch(req, parts, body)
            if orchestrated is not None:
                return orchestrated
            extra = await self.collaboration_api.dispatch(req, parts, body)
            if extra is not None:
                return extra
            extended = await self.member_api.dispatch(req, parts, body)
            if extended is not None:
                return extended
            result = await self.route(req.method, parts, dict(req.query), body, device)
            if isinstance(result, web.StreamResponse):
                return result
            if parts == ["bootstrap"] and isinstance(result, dict):
                # One round trip instead of three when connecting from far away (relay, phone).
                result = {**result, "host": self.health(), "capabilities": self.files.capabilities(req)}
                # 客户端「检查更新」去这台主机所连的转发服务器（主机 1.12 起）。
                updates = self.relay.update_source() if self.relay else None
                if updates:
                    result["updates"] = updates
            return json_result(req, result)
        except ApiError as e:
            return self.error(req, e.status, e.code, str(e), e.details)
        except Conflict as e:
            return self.error(req, 409, "conflict", str(e))
        except NotFound as e:
            return self.error(req, 404, "not_found", str(e))
        except KeyError:
            logging.getLogger(__name__).exception("Unexpected host lookup failure, requestId=%s", req[REQUEST_ID])
            return self.error(req, 500, "internal_error", "宿主内部错误，请使用 requestId 核对日志")
        except (TypeError, ValueError, UnicodeError) as e:
            return self.error(req, 400, "invalid_request", str(e))
        except web.HTTPException as e:
            return self.error(
                req,
                e.status,
                {
                    401: "unauthorized",
                    404: "route_not_found",
                    413: "request_too_large",
                    405: "method_not_allowed",
                }.get(e.status, "http_error"),
                e.text or e.reason,
            )
        except OSError as e:
            if not req.path.startswith("/api/v1/views/") and not self.files.handles(
                req.path.removeprefix("/api/v1/").strip("/").split("/")
            ):
                return self.error(req, 502, "runtime_error", str(e))
            error = disk_error(e)
            return self.error(req, error.status, error.code, str(error), error.details)
        except Exception as e:
            logging.getLogger(__name__).exception("Host request failed: %s", req.method)
            return self.error(req, 502, "runtime_error", str(e) or type(e).__name__)

    def projects(self, device):
        projects = {p.id: {**p.to_json(), "rooms": []} for p in self.db.list_projects()}
        for room in self.s.room_summaries(self.db.list_rooms(), device):
            projects[room["projectId"]]["rooms"].append(room)
        return list(projects.values())

    def members(self, room=None, include_archived=False):
        if room is not None:
            rec = self.db.get_room(room)
            if not rec:
                raise ApiError(404, "room_not_found", "未知圆桌")
            ids = rec.member_ids
        else:
            ids = self.s.profiles.ids(include_archived)
        return [self.q.member(room, m) for m in ids]

    def approval_seat(self, room, member):
        if not self.db.get_room(room):
            raise ApiError(404, "not_found", "圆桌不存在")
        if member in ("orchestrator", "@orchestrator") and self.s.profiles.profile(member)["builtin"]:
            return
        self.q.participant(room, member, True)

    def snapshot(self, room, device, query):
        shape = query.get("shape", "v1")
        if shape not in ("v1", "v2"):
            raise ApiError(400, "invalid_parameter", "快照格式无效")
        include = query.get("include")
        if include is not None and (include != "timeline" or shape != "v2"):
            raise ApiError(400, "invalid_parameter", "时间线附加内容需要 shape=v2 和 include=timeline")
        extras = (
            bounded_extras(self.s, room)
            if shape == "v2"
            else {
                "minutes": [e.to_json() for e in self.minutes.list_entries(room)],
                "artifacts": self.s.objects("artifact", room),
                "approvals": self.s.objects("approval", room),
            }
        )
        if shape == "v2":
            page = self.orchestrator.e.page(room, "active", 10)
            extras.update(activeRuns=page["runs"], runsNextBefore=page["nextBefore"])
            if include == "timeline":
                extras["timeline"] = {
                    "view": self.s.timeline.view(room, device),
                    "rounds": self.s.timeline.rounds(room, {"limit": 30}),
                }
        return dict(
            room=self.s.room(room, device),
            cursor=self.s.cursor(),
            messages=slim_messages(
                self.s.messages(room, min(500, max(1, int(query.get("limit", 80)))), query.get("before"))
            ),
            members=self.members(room),
            scribe=self.q.scribe_info(room),
            board=self.board.get_board(room).to_json(),
            task=self.s.obj("task", room, "current"),
            questions=[json.loads(row[0]) for row in self.s.sql.execute(
                """SELECT payload FROM host_objects WHERE kind='question' AND room=?
                   AND json_extract(payload,'$.state')='pending' ORDER BY rowid""", (room,)
            )],
            **extras,
        )

    async def route(self, method, path, query, body, device):
        if path == ["bootstrap"] and method == "GET":
            return {
                "cursor": self.s.cursor(),
                "projects": self.projects(device),
                "members": self.members(),
                "approvals": [
                    json.loads(row[0]) for row in self.s.sql.execute(
                        """SELECT a.payload FROM approvals a JOIN rooms r ON r.id=a.room
                           WHERE a.resolved IS NULL OR a.resolved=''
                           ORDER BY r.created_at, r.rowid, a.rowid"""
                    )
                ],
            }
        if path == ["members"] and method == "GET":
            return {"members": self.members(query.get("roomId"), query.get("includeArchived") == "true")}
        if path == ["projects"] and method == "GET":
            return {"projects": self.projects(device)}
        if path == ["projects"] and method == "POST":
            return await self.register_project(body)
        if path == ["host", "health"] and method == "GET":
            return self.effects.status()
        if path == ["host", "storage"] and method == "GET":
            return self.settings.storage()
        if path == ["host", "directories"] and method == "GET":
            # 远程设备（手机、另一台电脑）选择项目 / 工作目录：只列文件夹，不列文件。
            return await asyncio.to_thread(
                host_dirs.browse,
                query.get("path"),
                hidden=query.get("hidden") == "true",
                projects_home=self.files.home,
                projects=self.db.list_projects(),
            )
        if path == ["host", "settings"] and method == "GET":
            result = self.settings.get()
            return web.json_response(result, headers={"ETag": result["etag"]})
        if path == ["host", "diagnostics"] and method == "GET":
            return await self.collaboration_api.insights.diagnostics()
        if path == ["host", "runtimes"] and method == "GET":
            return {"runtimes": await self.f.runtimes()}
        if path == ["host", "sessions"] and method == "GET":
            return await self.f.inventory(
                query.get("vendor", "openai"),
                query.get("cursor"),
                query.get("archived") == "true",
                query.get("q", ""),
            )
        if path == ["events"] and method == "GET":
            legacy = (
                LegacyMessages(self.s)
                if event_mode(query.get("messageEvents", "patch")) == "legacy"
                else None
            )
            cursor = number(query.get("cursor"), 0, 0, 2**63 - 1, "cursor")
            limit = number(query.get("limit"), 200, 1, 500, "limit")
            floor = self.s.sql.execute("SELECT min(seq) FROM events").fetchone()[0] or 0
            head = self.s.cursor()
            if cursor > head or cursor < self.s.replay_epoch or floor and cursor < floor - 1:
                return {"events": [{"type": "resync", "seq": head}], "nextCursor": head, "hasMore": False}
            data = self.db.list_events_since(cursor, limit + 1)
            events = data[:limit]
            if legacy:
                events = [legacy.frame(e) for e in events]
            return {
                "events": events, "nextCursor": events[-1]["seq"] if events else cursor, "hasMore": len(data) > limit
            }
        if path == ["device"] and method == "GET":
            return {"deviceId": device[:12]}
        if path == ["device"] and method == "DELETE":
            with self.s.transaction():
                self.s.sql.execute("DELETE FROM host_devices WHERE hash=?", (device,))
                self.s.sql.execute("DELETE FROM process_views WHERE device=?", (device,))
            self.wake_streams()
            return web.Response(status=204)
        if method == "GET" and (
            (len(path) == 2 and path[0] == "projects")
            or (len(path) == 3 and path[0] == "projects" and path[2] == "rooms")
        ):
            p = self.db.get_project(path[1])
            if not p:
                raise ApiError(404, "project_not_found", "项目不存在")
            rooms = [self.s.room(r.id, device) for r in self.db.list_rooms(p.id)]
            return {"rooms": rooms} if len(path) == 3 else {**p.to_json(), "rooms": rooms}
        if len(path) >= 3 and path[0] == "projects":
            pid = path[1]
            project = self.db.get_project(pid)
            if not project:
                raise NotFound("项目不存在")
            if path[2:] == ["rooms"] and method == "POST":
                people = body.get("memberIds", self.settings.get()["defaultMembers"])
                name = str(body.get("name", "")).strip()
                if not name or not isinstance(people, list) or any(not isinstance(m, str) for m in people):
                    raise ValueError("请指定圆桌名称和有效成员")
                for m in people:
                    self.s.profiles.eligible(m)
                r = self.board.create_topic_room(
                    project_id=pid,
                    name=name,
                    goal=str(body.get("goal", "")),
                    member_ids=list(dict.fromkeys(people)),
                )
                self.db.record_event(event_type="room.updated", room_id=r.id, data=r.to_json())
                return web.json_response(r.to_json(), status=201)
            if path[2:] == ["git"] and method == "POST":
                return (await self.board.refresh_git_status(pid)).to_json()
            if path[2:] == ["git", "lock"] and method == "POST":
                # API v1 clients can still send acquire/release requests.
                return project.git.to_json()
        if len(path) == 3 and path[0] == "members" and path[2] == "cancel-turn" and method == "POST":
            active = [room for room, member in self.q.active if member == path[1]]
            if len(active) != 1:
                raise Conflict("请选择具体圆桌中的活动回合")
            await self.q.cancel(active[0], path[1])
            return web.Response(status=204)
        if len(path) == 3 and path[0] == "questions" and path[2] == "answer" and method == "POST":
            return self.q.questions.answer(path[1], body)
        if len(path) == 3 and path[0] == "approvals" and path[2] == "resolve" and method == "POST":
            self.q.resolve(path[1], body.get("optionId"), body.get("prefix"))
            return web.Response(status=204)
        if len(path) >= 2 and path[0] == "rooms":
            room = path[1]
            if not self.db.get_room(room):
                raise NotFound("未知圆桌")
            sub = path[2:]
            if sub == ["stop-all"] and method == "POST":
                return await self.q.stop_all(room)
            if sub == ["token-usage"] and method == "GET":
                return await self.collaboration_api.insights.usage({"roomId": room}, tokens_only=True)
            if sub == ["warm"] and method == "POST":
                members = body.get("memberIds", self.db.get_room(room).member_ids)
                if not isinstance(members, list) or len(members) > 32:
                    raise ValueError("预热席位列表无效")
                for mid in members:
                    self.q.participant(room, mid, True)
                return await self.f.warm(room, list(dict.fromkeys(members)))
            if len(sub) == 3 and sub[0] == "turns" and sub[2] == "context" and method == "GET":
                record = self.s.obj("turnContext", room, sub[1])
                if not record:
                    raise ApiError(404, "context_not_recorded", "此回合没有留存上下文记录")
                return {k: v for k, v in record.items() if k != "signature"}
            if sub == ["minutes"] and method == "GET" and ("before" in query or "limit" in query):
                return minutes_page(self.db, room, query)
            if sub == ["approvals"] and method == "GET":
                return approval_page(self.s, room, query)
            if len(sub) == 2 and sub[0] == "approvals" and method == "GET":
                item = self.s.obj("approval", room, sub[1])
                if not item:
                    raise ApiError(404, "approval_not_found", "此桌没有该审批")
                return item
            if sub == ["questions"] and method == "GET":
                return {
                    "items": [
                        i
                        for i in self.s.objects("question", room)
                        if query.get("state", i["state"]) == i["state"]
                    ]
                }
            if len(sub) == 3 and sub[0] == "members" and sub[2] == "approval-rules" and method == "GET":
                self.approval_seat(room, sub[1])
                out = self.q.rules.get(room, sub[1])
                return web.json_response(out, headers={"ETag": out["etag"]})
            if sub == ["turns"] and method == "GET":
                return self.q.trace.list(room, query)
            if len(sub) >= 3 and sub[0] == "turns" and sub[2] == "process":
                key = sub[1]
                tail = sub[3:]
                if method == "GET" and not tail:
                    return self.q.trace.get(room, key, device)
                if method == "GET" and tail == ["files"]:
                    return self.q.trace.files.page(room, key, query)
                if method == "GET" and len(tail) == 2 and tail[0] == "files":
                    return self.q.trace.files.detail(room, key, tail[1], query)
                if method == "GET" and tail == ["steps"]:
                    return self.q.trace.steps(room, key, query)
                if method == "GET" and len(tail) == 2 and tail[0] == "steps":
                    return self.q.trace.detail(room, key, tail[1], query)
                if method == "PATCH" and tail == ["view"]:
                    return self.q.trace.set_view(room, key, device, body)
            if not sub and method == "GET":
                return self.snapshot(room, device, query)
            if len(sub) == 2 and sub[0] == "messages" and method == "GET":
                message = self.s.message(room, sub[1])
                if message.get("meta", {}).get("removed"):
                    raise NotFound("消息已移除")
                return slim_message(message)
            if len(sub) == 2 and sub[0] == "messages" and method == "DELETE":
                return self.q.remove_message(room, sub[1], recall=False)
            if len(sub) == 3 and sub[0] == "messages" and sub[2] == "recall" and method == "POST":
                return self.q.remove_message(room, sub[1], recall=True)
            if sub == ["messages"] and method == "GET":
                page = self.s.timeline.page(room, query)
                return {**page, "items": slim_messages(page["items"])}
            if sub == ["rounds"] and method == "GET":
                return self.s.timeline.rounds(room, query)
            if len(sub) == 3 and sub[0] == "rounds" and sub[2] == "flow" and method == "GET":
                return self.s.flow.get(room, sub[1], query)
            if sub == ["view"] and method in ("GET", "PATCH"):
                return self.s.timeline.view(room, device, body if method == "PATCH" else None)
            if sub == ["search"] and method == "GET":
                return await self.search.query(room, query)
            if sub == ["messages"] and method == "POST":
                mid = self.q.send(room, body)
                return web.json_response({"id": mid, "message": self.s.message(room, mid)}, status=202)
            if sub == ["relay"] and method == "POST":
                self.q.control(room, body.get("command"), body.get("taskId"))
                return web.Response(status=204)
            if sub == ["read"] and method == "POST":
                with self.s.transaction():
                    self.s.sql.execute(
                        """INSERT INTO host_read VALUES(?,?,(SELECT coalesce(max(seq),0) FROM host_messages WHERE room=?))
                        ON CONFLICT(device,room) DO UPDATE SET seq=excluded.seq""",
                        (device, room, room),
                    )
                return web.Response(status=204)
            if sub == ["scribe", "retry"] and method == "POST":
                with self.s.transaction():
                    self.s.sql.execute(
                        "UPDATE effects SET attempts=0,due_at=0,state='queued',last_error=NULL WHERE kind='scribe' AND room=? AND state='failed'",
                        (room,),
                    )
                self.q.wake_scribe(room)
                return self.q.scribe_info(room)
            if len(sub) == 3 and sub[0] == "members":
                member, op = sub[1:]
                if method == "POST" and op == "cancel-turn":
                    return await self.q.cancel(room, member, body.get("turnKey"))
                self.q.participant(room, member, True)
                if method == "GET" and op == "models":
                    return {"models": await self.f.models(room, member)}
                if method == "GET" and op == "history":
                    return {"entries": await self.f.history(room, member)}
                if method == "POST" and op == "attach" and member != "scribe":
                    return await self.f.adopt(
                        room, member, str(body["sessionId"]), body.get("released") is True
                    )
                if method == "POST" and op == "quote":
                    entries = await self.f.history(room, member)
                    src = next(
                        (
                            r
                            for r in entries
                            if r["index"] == body.get("index") and digest(r["text"]) == body.get("hash")
                        ),
                        None,
                    )
                    if not src:
                        raise Conflict("原文已变化，请刷新后重试")
                    key = (
                        "quote_"
                        + digest(
                            str(self.s.binding(room, member)["native"]) + str(src["index"]) + src["text"]
                        )[:24]
                    )
                    with self.s.transaction():
                        exists = self.s.sql.execute(
                            "SELECT 1 FROM host_messages WHERE id=?", (key,)
                        ).fetchone()
                        return (
                            self.s.message(room, key)
                            if exists
                            else self.s.post(
                                room,
                                "user",
                                f"引用 {member} 原会话 · {src['role']}\n" + src["text"],
                                mid=key,
                            )
                        )
                if method == "POST" and op in ("model", "start", "stop", "restart"):
                    key = room, member
                    if op == "model" and (self.f.native.enabled or self.s.obj("agentSettings", room, member)):
                        current = self.f.settings.view(room, member)
                        await self.f.settings.change(
                            room, member, {"model": body.get("model")}, current["etag"]
                        )
                        return self.q.member(room, member)
                    if self.f.locks[key].locked():
                        raise Conflict("该角色正在工作，请等待或先取消当前回合")
                    if op == "model" and body.get("model") not in await self.f.models(room, member):
                        raise ValueError("模型不在原生运行时目录内")
                    async with self.f.locks[key]:
                        self.q.participant(room, member, True)
                        if op != "start":
                            await self.f.retire(*key)
                        if op == "model":
                            model = body["model"]
                            old = self.s.binding(*key)
                            with self.s.transaction():
                                self.s.bind(room, member, old["native"] if old else None, model, source="seat")
                                self.s.sql.execute(
                                    "UPDATE host_bindings SET verified=0 WHERE room=? AND member=?", key
                                )
                                self.q.status(room, member, "idle")
                        if op != "stop":
                            await self.f.ensure(*key)
                    return self.q.member(room, member)
            if sub == ["minutes"] and method == "POST" and body.get("track", "user") != "user":
                raise ValueError("设备端仅可写入自己的纪要，成员通过 MCP 发布")
            if sub in (["hooks", "handoff"],) and method == "POST":
                raise ValueError("交接由本机调度器记录")
            body = {**body, "updatedBy": "user", "actorId": "user"}
            status, data, typ = await self.table_route(
                method, ["api", "v1", *path], {k: [v] for k, v in query.items()}, body
            )
            if status >= 400:
                raise ApiError(
                    status,
                    "route_not_found" if status == 404 else "invalid_request",
                    data.get("error", "请求失败"),
                )
            if typ.startswith("text/"):
                return web.Response(text=data, content_type="text/markdown", charset="utf-8")
            return web.json_response(data, status=status)
        raise web.HTTPNotFound()

    async def register_project(self, body):
        folder = Path(str(body.get("path", "")))
        if not folder.is_absolute() or not folder.is_dir():
            raise ValueError("请输入宿主上现有 Git 项目的绝对路径")

        root = await asyncio.to_thread(discover, folder)
        if root is None:
            raise ApiError(
                400,
                "not_git_repository",
                "当前目录没有 Git 仓库。可使用新建项目接口",
                initEndpoint="/api/v1/projects/init",
            )
        return await self.register_root(root, body.get("name"))

    async def register_root(self, root, name):
        git = await asyncio.to_thread(self.board._probe_git, str(root))
        pid = "project_" + digest(project_path_key(root))[:18]
        for old in self.db.list_projects():
            if Path(old.path) == root:
                pid = old.id
                break
        project = self.db.upsert_project(project_id=pid, name=str(name or root.name), path=str(root), git=git)
        data = project.to_json(self.db.list_rooms(pid))
        self.db.record_event(event_type="project.updated", room_id=None, data=data)
        return data

    async def websocket(self, req, device):
        cursor = int(req.query.get("cursor", 0))
        legacy = (
            LegacyMessages(self.s)
            if event_mode(req.query.get("messageEvents", "legacy")) == "legacy"
            else None
        )
        ws = web.WebSocketResponse(heartbeat=25, autoping=True)
        await ws.prepare(req)
        self.streams.add(ws)
        live = req.query.get("messageEvents") == "live"
        self.s.live.clients[ws] = live
        if live:
            self.s.live.snapshots()

        async def drain():
            async for _ in ws:
                pass

        watcher = asyncio.create_task(drain())
        try:
            while not ws.closed and not watcher.done():
                signal = self.stream_signal
                if not self.s.sql.execute("SELECT 1 FROM host_devices WHERE hash=?", (device,)).fetchone():
                    await ws.close(code=1008, message=b"Device revoked")
                    break
                floor = self.db._conn.execute("SELECT min(seq) FROM events").fetchone()[0] or 0
                if cursor > self.s.cursor() or cursor < self.s.replay_epoch or (floor and cursor < floor - 1):
                    await ws.send_json({"type": "resync", "seq": self.s.cursor()})
                    break
                events = self.db.list_events_since(cursor, 200)
                for event in events:
                    if event["type"] == "room.updated":
                        event["data"] = self.s.room(event["data"]["id"], device)
                    await ws.send_json(legacy.frame(event) if legacy else event)
                    cursor = event["seq"]
                if len(events) < 200:
                    await asyncio.wait((signal, watcher), return_when=asyncio.FIRST_COMPLETED)
        except (OSError, ConnectionError):
            pass
        finally:
            watcher.cancel()
            await asyncio.gather(watcher, return_exceptions=True)
            self.streams.discard(ws)
            self.s.live.clients.pop(ws, None)
            await ws.close()
        return ws


def create_default_server(
    db_path, *, mirror_dir=None, port=18820, native_projects=True, reveal_launcher=None
):
    db = RoomDatabase(db_path)
    hooks = HookBus()
    board = BoardService(db, hooks, mirror_dir=mirror_dir)
    minutes = MinutesService(db, hooks, board, mirror_dir=mirror_dir)
    host = RoomHttpServer(
        db=db,
        hooks=hooks,
        board=board,
        minutes=minutes,
        mcp=McpRouter(db, board, minutes),
        port=port,
        data_dir=Path(db_path).resolve().parent,
        live_scribe=True,
        reveal_launcher=reveal_launcher,
    )
    host.f.native.enabled = host.f.native.enabled and native_projects
    return host
