"""Serve the Flutter web client and forward its paired browser session to AgentsHost."""

import argparse
import asyncio
import hmac
import json
import re
import secrets
import ssl
import time
from pathlib import Path
from urllib.parse import urlsplit

from aiohttp import ClientError, ClientSession, ClientTimeout, Fingerprint, WSMsgType, web
from yarl import URL

PREFIX = "/agent-host"
SESSION_COOKIE = "agents_web_device"
RELAY_COOKIE = "agents_web_relay"
LAST_COOKIE = "agents_web_last"
COOKIE_AGE = 30 * 24 * 60 * 60
HOST_ID = re.compile(r"[a-z0-9]{6,32}")
REQUEST_HEADERS = ("Accept", "Content-Type", "If-Match", "If-None-Match", "If-Range", "Range",
                   "X-If-Content-Hash", "X-Request-Id")
RESPONSE_HEADERS = ("Content-Type", "Content-Disposition", "Content-Range", "Accept-Ranges",
                    "ETag", "X-Content-Hash", "X-Cursor", "X-Request-Id")
MAX_BODY = 26 * 1024 * 1024
TOKEN = re.compile(r"[A-Za-z0-9_-]{24,128}")


def error(status, code, message):
    return web.json_response({"error": message, "code": code}, status=status)


async def set_response_headers(request, response):
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Referrer-Policy"] = "no-referrer"
    api = request.path.startswith(PREFIX + "/")
    response.headers["Content-Security-Policy"] = (
        "default-src 'none'; sandbox; frame-ancestors 'none'" if api
        else "frame-ancestors 'none'; object-src 'none'; base-uri 'self'"
    )
    response.headers["Cache-Control"] = "no-store" if api else "no-cache"


class Gateway:
    def __init__(self, config):
        self.origin = config["origin"].rstrip("/")
        self.upstream = config["upstream"].rstrip("/")
        upstream = urlsplit(self.upstream)
        self.relay = upstream._replace(path="", query="", fragment="").geturl()
        self.multi_host = config.get("multiHost", not upstream.path)
        self.legacy_host = upstream.path.removeprefix("/h/") if upstream.path.startswith("/h/") else ""
        self.relay_key = config["relayKey"]
        self.secure_cookie = urlsplit(self.origin).scheme == "https"
        if not self.relay_key:
            raise ValueError("relayKey must be configured")
        fingerprint = config.get("relayFingerprint")
        self.ssl = Fingerprint(bytes.fromhex(fingerprint.replace(":", ""))) if fingerprint else True
        self.client = None

    async def session(self, app):
        timeout = ClientTimeout(total=None, connect=10, sock_read=90)
        async with ClientSession(timeout=timeout) as client:
            self.client = client
            yield

    def cookie(self, response, name, value):
        response.set_cookie(name, value, path=PREFIX + "/", secure=self.secure_cookie,
                            httponly=True, samesite="Strict", max_age=COOKIE_AGE if value else 0)

    def sign_access(self, ticket):
        payload = f"agents-web-v1:{self.origin}:{ticket}".encode()
        return hmac.new(self.relay_key.encode(), payload, "sha256").hexdigest()

    def has_access(self, request, supplied=None):
        if supplied:
            return isinstance(supplied, str) and hmac.compare_digest(supplied.encode(), self.relay_key.encode())
        value = request.cookies.get(RELAY_COOKIE, "")
        match = re.fullmatch(r"(([0-9]{10})\.[a-f0-9]{32})\.([a-f0-9]{64})", value)
        return bool(match and int(match[2]) > time.time()
                    and hmac.compare_digest(self.sign_access(match[1]), match[3]))

    def remember_access(self, response):
        ticket = f"{int(time.time()) + COOKIE_AGE}.{secrets.token_hex(16)}"
        self.cookie(response, RELAY_COOKIE, ticket + "." + self.sign_access(ticket))

    def device_cookie(self, host_id):
        # Old paired browsers keep the original cookie for the original target only.
        if not self.multi_host or host_id == self.legacy_host:
            return SESSION_COOKIE
        return SESSION_COOKIE + "_" + host_id

    async def relay_query(self, code=None):
        headers = {"X-Relay-Key": self.relay_key}
        if code is not None:
            headers["X-Relay-Pair-Code"] = code
        route = "/relay/v1/resolve" if code is not None else "/relay/v1/hosts"
        async with self.client.request(
            "POST" if code is not None else "GET", self.relay + route,
            headers=headers, ssl=self.ssl, allow_redirects=False,
        ) as response:
            if response.status not in (200, 404, 409, 429):
                raise ClientError("Relay unavailable")
            return response.status, await response.json()

    @staticmethod
    async def credentials(request):
        raw = bytearray()
        async for block in request.content.iter_chunked(4096):
            raw.extend(block)
            if len(raw) > 4096:
                raise ValueError("too large")
        data = json.loads(raw)
        if not isinstance(data, dict):
            raise ValueError("invalid body")
        return data

    async def session_info(self, request, last):
        if request.method == "GET":
            token = request.cookies.get(self.device_cookie(last), "")
            return web.json_response({
                "trusted": self.has_access(request), "multiHost": self.multi_host,
                "lastHost": last if TOKEN.fullmatch(token) else None,
            })
        if request.method != "POST":
            return error(405, "wrong_method", "请求方法无效")
        credentials = await self.credentials(request)
        if not self.has_access(request, credentials.get("relayKey")):
            return error(403, "relay_key", "请核对转发密钥")
        hosts = []
        if self.multi_host:
            status, data = await self.relay_query()
            if status != 200:
                return error(502, "relay_unavailable", "暂时无法读取主机列表")
            for host in data["hosts"]:
                name = self.device_cookie(host["id"])
                hosts.append({**host, "paired": bool(TOKEN.fullmatch(request.cookies.get(name, "")))})
        response = web.json_response({"hosts": hosts})
        self.remember_access(response)
        return response

    async def forward(self, request):
        websocket = request.headers.get("Upgrade", "").lower() == "websocket"
        origin = request.headers.get("Origin")
        if origin and origin != self.origin:
            return error(403, "origin_forbidden", "网页来源无效")
        if (websocket or request.method not in ("GET", "HEAD")) and origin != self.origin:
            return error(403, "origin_required", "请从 Agents 网页入口打开")
        fetch_site = request.headers.get("Sec-Fetch-Site")
        if fetch_site and fetch_site != "same-origin":
            return error(403, "wrong_site", "请从 Agents 网页入口打开")

        tail = request.match_info["tail"]
        if any(part in (".", "..") for part in tail.split("/")) or "\\" in tail:
            return error(400, "invalid_path", "接口地址无效")
        last = request.cookies.get(LAST_COOKIE, self.legacy_host)
        if not self.multi_host or not HOST_ID.fullmatch(last):
            last = self.legacy_host
        scoped = "host_id" in request.match_info
        host_id = request.match_info.get("host_id", last)
        if scoped and (not self.multi_host or not HOST_ID.fullmatch(host_id)):
            return error(404, "invalid_host", "主机地址无效")
        pairing = tail == "pair" and request.method == "POST"
        forget = tail == "device" and request.method == "DELETE"
        headers = {name: request.headers[name] for name in REQUEST_HEADERS if name in request.headers}
        headers["X-Relay-Key"] = self.relay_key
        body = None
        try:
            if tail == "web/session" and not scoped:
                return await self.session_info(request, last)
            if pairing:
                credentials = await self.credentials(request)
                if not self.has_access(request, credentials.pop("relayKey", None)):
                    return error(403, "relay_key", "请核对转发密钥")
                code = credentials.get("code")
                if not isinstance(code, str) or not re.fullmatch(r"[0-9]{6}", code):
                    return error(400, "invalid_code", "请输入 6 位数字配对码")
                if self.multi_host and not scoped:
                    status, item = await self.relay_query(code)
                    if status != 200:
                        result = error(status, item.get("code", "pair_not_found"), item["error"])
                        self.remember_access(result)
                        return result
                    host_id = item["id"]
                    if not HOST_ID.fullmatch(host_id):
                        raise ValueError("invalid host")
                body = json.dumps(credentials, ensure_ascii=False).encode()
        except (ValueError, KeyError, TypeError, RecursionError):
            return error(400, "invalid_pairing", "配对信息无效")
        except (ClientError, asyncio.TimeoutError, OSError):
            return error(502, "relay_unavailable", "暂时连不上转发服务器")

        device_cookie = self.device_cookie(host_id)
        token = request.cookies.get(device_cookie, "")
        if not pairing and TOKEN.fullmatch(token) and (host_id or not self.multi_host):
            headers["Authorization"] = "Bearer " + token
            body = await request.read() if request.can_read_body else None
        elif forget:
            response = web.Response(status=204)
            self.cookie(response, device_cookie, "")
            return response
        elif not pairing:
            return error(401, "device_not_paired", "浏览器需要和主机配对")

        target = self.relay + "/h/" + host_id if self.multi_host else self.upstream
        api_path = "/api/v1/" + request.rel_url.raw_path.partition("/api/v1/")[2]
        url = URL(target + api_path, encoded=True)
        if request.rel_url.raw_query_string:
            url = URL(str(url) + "?" + request.rel_url.raw_query_string, encoded=True)

        try:
            if websocket:
                if tail != "stream":
                    return error(404, "not_found", "接口不存在")
                return await self.stream(request, url, headers)
            async with self.client.request(
                request.method, url, headers=headers, data=body, ssl=self.ssl, allow_redirects=False
            ) as upstream:
                if 300 <= upstream.status < 400 and upstream.status != 304:
                    return error(502, "upstream_redirect", "主机返回了意外的跳转")
                if pairing and upstream.status < 300:
                    data = await upstream.json()
                    token = data.get("deviceToken", "")
                    if not isinstance(token, str) or not TOKEN.fullmatch(token):
                        return error(502, "invalid_receipt", "主机未返回有效的配对凭据")
                    receipt = {"paired": True}
                    if self.multi_host:
                        receipt["hostId"] = host_id
                    response = web.json_response(receipt)
                    if self.multi_host:
                        self.cookie(response, LAST_COOKIE, host_id)
                    self.cookie(response, device_cookie, token)
                    self.remember_access(response)
                    return response
                response = web.StreamResponse(
                    status=upstream.status,
                    headers={name: upstream.headers[name] for name in RESPONSE_HEADERS if name in upstream.headers},
                )
                if forget or (upstream.status == 401 and not pairing):
                    self.cookie(response, device_cookie, "")
                elif self.multi_host and tail == "bootstrap" and upstream.status == 200:
                    self.cookie(response, LAST_COOKIE, host_id)
                await response.prepare(request)
                try:
                    async for chunk in upstream.content.iter_chunked(65536):
                        await response.write(chunk)
                    await response.write_eof()
                except (ClientError, asyncio.TimeoutError, OSError):
                    if request.transport:
                        request.transport.close()
                return response
        except (ClientError, asyncio.TimeoutError, OSError):
            response = error(502, "host_offline", "暂时连不上 AgentsHost")
            if forget:
                self.cookie(response, device_cookie, "")
            return response

    async def stream(self, request, url, headers):
        async with self.client.ws_connect(
            url, headers=headers, ssl=self.ssl, heartbeat=25, max_msg_size=32 * 1024 * 1024
        ) as upstream:
            downstream = web.WebSocketResponse(heartbeat=25, max_msg_size=32 * 1024 * 1024)
            await downstream.prepare(request)
            pumps = [
                asyncio.create_task(copy_frames(upstream, downstream)),
                asyncio.create_task(copy_frames(downstream, upstream)),
            ]
            try:
                await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
            finally:
                for pump in pumps:
                    pump.cancel()
                await asyncio.gather(*pumps, return_exceptions=True)
                await downstream.close()
            return downstream


async def copy_frames(source, target):
    async for message in source:
        if message.type == WSMsgType.TEXT:
            await target.send_str(message.data)
        elif message.type == WSMsgType.BINARY:
            await target.send_bytes(message.data)
        elif message.type == WSMsgType.ERROR:
            break


def create_app(config, site):
    gateway = Gateway(config)
    app = web.Application(client_max_size=MAX_BODY)
    app.on_response_prepare.append(set_response_headers)
    app.cleanup_ctx.append(gateway.session)
    app.router.add_route("*", PREFIX + "/api/v1/{tail:.*}", gateway.forward)
    app.router.add_route("*", PREFIX + "/h/{host_id}/api/v1/{tail:.*}", gateway.forward)
    if site:
        async def home(request):
            return web.FileResponse(site / "index.html")

        app.router.add_get("/", home)
        app.router.add_static("/", site)
    return app


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("--site", required=True, type=Path)
    parser.add_argument("--listen", default="127.0.0.1")
    parser.add_argument("--port", default=8769, type=int)
    parser.add_argument("--tls-cert", type=Path)
    parser.add_argument("--tls-key", type=Path)
    args = parser.parse_args()
    config = json.loads(args.config.read_text(encoding="utf-8"))
    tls = None
    if args.tls_cert and args.tls_key:
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.minimum_version = ssl.TLSVersion.TLSv1_2
        tls.load_cert_chain(args.tls_cert, args.tls_key)
    elif args.listen not in ("127.0.0.1", "::1"):
        parser.error("TLS certificate and key are required when listening outside loopback")
    web.run_app(create_app(config, args.site), host=args.listen, port=args.port,
                ssl_context=tls, access_log=None)


if __name__ == "__main__":
    main()
