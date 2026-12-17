"""The host's own settings page: relay (remote access), pairing codes and paired devices.

Served at ``http://127.0.0.1:<port>/host-settings`` to clients on this computer only (never
through the relay server). Its JSON calls also need the per-run key
the host writes to ``settings-page.json`` in its data directory; the tray menu and
``AgentsHost.exe settings`` open the page with that key in the URL fragment, so the key never
reaches server logs or Referer headers.
"""

from __future__ import annotations

import asyncio
import hmac
import json
import os
import re
import secrets
import socket
import tempfile
import time
from importlib.resources import files

from aiohttp import web

from .file_api import is_local_client
from .file_store import ApiError
from .host_updates import check_host_updates, download_host_update
from .version import HOST_VERSION

PREFIX = "/host-settings"
PAGE_FILE = "settings-page.json"
KEY_HEADER = "X-Agents-Settings-Key"
ASSETS = {
    "": ("index.html", "text/html"),
    "/": ("index.html", "text/html"),
    "/app.js": ("app.js", "text/javascript"),
    "/app.css": ("app.css", "text/css"),
}
SECURITY = {
    "Content-Security-Policy": (
        "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; "
        "connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    ),
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Cross-Origin-Resource-Policy": "same-origin",
}


def read_page_file(root):
    """``(port, key)`` written by a running host, or None."""
    try:
        data = json.loads((root / PAGE_FILE).read_text(encoding="utf8"))
        port, key = data["port"], data["key"]
        if type(port) is int and 0 < port <= 65535 and isinstance(key, str) and re.fullmatch(r"[A-Za-z0-9_-]+", key):
            return port, key
        return None
    except (OSError, ValueError, KeyError, TypeError):
        return None


def write_private_text(path, text):
    """Atomically publish per-run credentials with owner-only permissions on POSIX."""
    fd, staged = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf8") as stream:
            stream.write(text)
        os.replace(staged, path)
    finally:
        if os.path.exists(staged):
            os.unlink(staged)


class SettingsPage:
    def __init__(self, host):
        self.h = host
        self.key = secrets.token_urlsafe(24)
        self._downloading = asyncio.Lock()

    # ---- discovery ------------------------------------------------------
    @property
    def file(self):
        return self.h.data_dir / PAGE_FILE if self.h.data_dir else None

    def url(self, *, check_updates=False):
        query = "?check=updates" if check_updates else ""
        return f"http://127.0.0.1:{self.h.port}{PREFIX}{query}#key={self.key}"

    def publish(self):
        if not self.file:
            return
        self.file.parent.mkdir(parents=True, exist_ok=True)
        write_private_text(self.file, json.dumps({"port": self.h.port, "key": self.key, "pid": os.getpid()}))

    def withdraw(self):
        if self.file and read_page_file(self.h.data_dir) == (self.h.port, self.key):
            self.file.unlink(missing_ok=True)

    # ---- requests -------------------------------------------------------
    @staticmethod
    def handles(path):
        return path == PREFIX or path.startswith(PREFIX + "/")

    async def handle(self, req):
        if not is_local_client(req):
            raise ApiError(403, "local_only", "主机设置只能在运行主机的这台电脑上打开")
        sub = req.path[len(PREFIX) :]
        if sub in ASSETS:
            if req.method not in ("GET", "HEAD"):
                raise web.HTTPMethodNotAllowed(req.method, ["GET", "HEAD"])
            name, kind = ASSETS[sub]
            body = files("room_server").joinpath("settings_ui").joinpath(name).read_bytes()
            return web.Response(body=body, content_type=kind, charset="utf-8", headers=SECURITY)
        if sub == "/logo.png" and req.method in ("GET", "HEAD"):
            body = files("room_server").joinpath("agents.png").read_bytes()
            return web.Response(body=body, content_type="image/png", headers=SECURITY)
        if not sub.startswith("/api/"):
            raise web.HTTPNotFound()
        if not hmac.compare_digest(req.headers.get(KEY_HEADER, "").encode(), self.key.encode()):
            raise ApiError(401, "settings_key_required", "请重新打开本机的主机设置。Ubuntu 上运行 agents-host settings，Windows 上使用托盘菜单。")
        parts = sub[len("/api/") :].strip("/").split("/")
        body = await self._json(req) if req.method in ("POST", "PUT") else {}
        result = await self.route(req.method, parts, body)
        if isinstance(result, web.StreamResponse):
            return result
        return web.json_response(result, headers=SECURITY)

    @staticmethod
    async def _json(req):
        raw = await req.content.read(65537)
        if len(raw) > 65536:
            raise ApiError(413, "request_too_large", "请求太大")
        try:
            data = json.loads(raw.decode("utf-8")) if raw else {}
        except (ValueError, UnicodeError) as e:
            raise ApiError(400, "invalid_json", "请求体必须是 JSON 对象") from e
        if not isinstance(data, dict):
            raise ApiError(400, "invalid_json", "请求体必须是 JSON 对象")
        return data

    @property
    def relay(self):
        if self.h.relay is None:
            raise ApiError(409, "no_data_dir", "这个主机实例没有数据目录，不能保存转发设置")
        return self.h.relay

    async def route(self, method, parts, body):
        if parts == ["state"] and method == "GET":
            return await self.state()
        if parts == ["updates", "check"] and method == "POST":
            if body:
                raise ApiError(400, "invalid_update_request", "检查主机更新无需填写参数。")
            return await check_host_updates(self.h.relay.cfg if self.h.relay is not None else None)
        if parts == ["updates", "download"] and method == "POST":
            if set(body) != {"packageName"} or not isinstance(body["packageName"], str):
                raise ApiError(400, "invalid_update_request", "请先检查主机更新。")
            async with self._downloading:
                cfg = dict(self.relay.cfg)
                info = await check_host_updates(cfg)
                if info["status"] != "available" or info["packageName"] != body["packageName"]:
                    raise ApiError(409, "update_changed", "可用版本已变更，请重新检查更新。")
                package = await download_host_update(info, cfg, self.h.data_dir / "updates")
                return web.FileResponse(package, headers={
                    **SECURITY,
                    "Content-Type": "application/octet-stream",
                    "Content-Disposition": f'attachment; filename="{package.name}"',
                })
        if parts == ["relay"] and method == "PUT":
            await self.relay.update(body)
            return await self.state()
        if parts == ["relay", "check"] and method == "POST":
            return await self.relay.check()
        if parts == ["relay", "forget-fingerprint"] and method == "POST":
            await self.relay.forget_fingerprint()
            return await self.state()
        if parts == ["relay", "prompt"] and method == "GET":
            return await asyncio.to_thread(self.relay.prompt)
        if parts == ["pair"] and method == "POST":
            code = self.h.renew_pairing()
            return {
                "code": code,
                "expiresIn": max(0, round(self.h.expires - time.monotonic())),
                "addresses": self.addresses(),
            }
        if len(parts) == 2 and parts[0] == "devices" and method == "DELETE":
            return self.forget_device(parts[1])
        raise web.HTTPNotFound()

    def addresses(self):
        out = [{"label": "这台电脑", "url": f"http://127.0.0.1:{self.h.port}"}]
        relay = self.h.relay
        if relay is not None and relay.cfg["enabled"] and relay.cfg["server"]:
            out.append(
                {
                    "label": "经转发服务器",
                    "url": f"{relay.cfg['server']}:{relay.cfg['port']}",
                    "note": f"客户端选「经转发服务器」，在主机列表里选「{relay.display_name}」",
                }
            )
        return out

    async def state(self):
        devices = [
            {"id": row[0][:12], "name": row[1], "pairedAt": row[2]}
            for row in self.h.s.sql.execute("SELECT hash,name,created FROM host_devices ORDER BY created DESC")
        ]
        return {
            "host": {
                "name": socket.gethostname(),
                "version": HOST_VERSION,
                "port": self.h.port,
                "dataDir": str(self.h.data_dir) if self.h.data_dir else None,
                "addresses": self.addresses(),
            },
            "relay": self.h.relay.snapshot() if self.h.relay is not None else None,
            "devices": devices,
        }

    def forget_device(self, device_id):
        rows = self.h.s.sql.execute(
            "SELECT hash FROM host_devices WHERE substr(hash,1,12)=?", (device_id,)
        ).fetchall()
        if len(rows) != 1:
            raise ApiError(404, "device_not_found", "找不到这台设备")
        device = rows[0][0]
        with self.h.s.transaction():
            self.h.s.sql.execute("DELETE FROM host_devices WHERE hash=?", (device,))
            self.h.s.sql.execute("DELETE FROM process_views WHERE device=?", (device,))
        self.h.wake_streams()
        return {"removed": device_id}
