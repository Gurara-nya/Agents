"""Serve the Flutter web client and forward its paired browser session to AgentsHost."""

import argparse
import asyncio
import hmac
import json
import re
import ssl
from pathlib import Path
from urllib.parse import urlsplit

from aiohttp import ClientError, ClientSession, ClientTimeout, Fingerprint, WSMsgType, web
from yarl import URL

PREFIX = "/agent-host"
SESSION_COOKIE = "agents_web_device"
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
        url = URL(self.upstream + request.rel_url.raw_path.removeprefix(PREFIX), encoded=True)
        if request.rel_url.raw_query_string:
            url = URL(str(url) + "?" + request.rel_url.raw_query_string, encoded=True)

        token = request.cookies.get(SESSION_COOKIE, "")
        pairing = tail == "pair" and request.method == "POST"
        forget = tail == "device" and request.method == "DELETE"

        headers = {name: request.headers[name] for name in REQUEST_HEADERS if name in request.headers}
        headers["X-Relay-Key"] = self.relay_key
        body = None
        if pairing:
            if request.content_length is not None and request.content_length > 4096:
                return error(413, "pairing_too_large", "配对信息过长")
            try:
                body = await request.read()
                credentials = json.loads(body)
                key = credentials.pop("relayKey", None)
                if not isinstance(key, str) or not hmac.compare_digest(key.encode(), self.relay_key.encode()):
                    return error(403, "relay_key", "转发密钥有误")
                code = credentials.get("code")
                if not isinstance(code, str) or not re.fullmatch(r"[0-9]{6}", code):
                    return error(400, "invalid_code", "请输入 6 位数字配对码")
                body = json.dumps(credentials, ensure_ascii=False).encode()
            except (ValueError, TypeError, AttributeError):
                return error(400, "invalid_pairing", "配对信息无效")
        elif TOKEN.fullmatch(token):
            headers["Authorization"] = "Bearer " + token
            body = await request.read() if request.can_read_body else None
        elif forget:
            response = web.Response(status=204)
            self.clear_cookie(response)
            return response
        else:
            return error(401, "device_not_paired", "浏览器需要和主机配对")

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
                    response = web.json_response({"paired": True})
                    response.set_cookie(
                        SESSION_COOKIE, token, path=PREFIX + "/", secure=self.secure_cookie,
                        httponly=True, samesite="Strict", max_age=30 * 24 * 60 * 60,
                    )
                    return response
                response = web.StreamResponse(
                    status=upstream.status,
                    headers={name: upstream.headers[name] for name in RESPONSE_HEADERS if name in upstream.headers},
                )
                if forget or (upstream.status == 401 and not pairing):
                    self.clear_cookie(response)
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
                self.clear_cookie(response)
            return response

    def clear_cookie(self, response):
        response.set_cookie(SESSION_COOKIE, "", path=PREFIX + "/", secure=self.secure_cookie,
                            httponly=True, samesite="Strict", max_age=0)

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
