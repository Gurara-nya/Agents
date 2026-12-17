import unittest

from aiohttp import CookieJar, web
from aiohttp.test_utils import TestClient, TestServer

from agents_web import PREFIX, SESSION_COOKIE, create_app


class WebGatewayTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.received = []
        self.origin = "http://127.0.0.1:8769"
        self.relay_key = "fixture-browser-access"
        self.device_token = "fixture-device-token-for-gateway"

        async def upstream(request):
            self.received.append((request.path, request.headers.get("Authorization"), request.headers.get("Origin")))
            self.assertEqual(request.headers.get("X-Relay-Key"), self.relay_key)
            if request.path.endswith("/pair"):
                self.assertEqual(await request.json(), {"code": "112233", "platform": "web"})
                return web.json_response({"deviceToken": self.device_token, "deviceId": "fixture"})
            if request.headers.get("Authorization") != f"Bearer {self.device_token}":
                return web.json_response({"error": "invalid device"}, status=401)
            if request.path.endswith("/stream"):
                ws = web.WebSocketResponse()
                await ws.prepare(request)
                await ws.send_json({"seq": 18, "type": "fixture"})
                await ws.close()
                return ws
            if request.method == "DELETE":
                return web.Response(status=204)
            return web.json_response({"cursor": 17}, headers={"X-Cursor": "17"})

        host = web.Application()
        host.router.add_route("*", "/h/fixture/api/v1/{path:.*}", upstream)
        server = TestServer(host)
        await server.start_server()
        self.addAsyncCleanup(server.close)
        config = {
            "origin": self.origin,
            "upstream": str(server.make_url("/h/fixture/")),
            "relayKey": self.relay_key,
        }
        self.client = TestClient(TestServer(create_app(config, None)), cookie_jar=CookieJar(unsafe=True))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    async def pair(self):
        response = await self.client.post(
            PREFIX + "/api/v1/pair",
            json={"code": "112233", "platform": "web", "relayKey": self.relay_key},
            headers={"Origin": self.origin},
        )
        self.assertEqual(response.status, 200)
        self.assertEqual(await response.json(), {"paired": True})
        self.assertTrue(response.cookies[SESSION_COOKIE]["httponly"])

    async def test_pair_cookie_authenticates_http_and_live_updates(self):
        await self.pair()
        response = await self.client.get(PREFIX + "/api/v1/bootstrap")
        self.assertEqual(await response.json(), {"cursor": 17})
        self.assertEqual(response.headers["X-Cursor"], "17")
        self.assertEqual(response.headers["Cache-Control"], "no-store")
        async with self.client.ws_connect(
            PREFIX + "/api/v1/stream?cursor=17", headers={"Origin": self.origin}
        ) as socket:
            self.assertEqual(await socket.receive_json(), {"seq": 18, "type": "fixture"})
        response = await self.client.delete(PREFIX + "/api/v1/device", headers={"Origin": self.origin})
        self.assertEqual(response.status, 204)
        self.assertEqual((await self.client.get(PREFIX + "/api/v1/bootstrap")).status, 401)
        self.assertTrue(all(origin is None for _, _, origin in self.received))

    async def test_rejected_browser_requests_do_not_reach_the_host(self):
        payload = {"code": "112233", "platform": "web", "relayKey": self.relay_key}
        pair = PREFIX + "/api/v1/pair"
        for origin in ("https://elsewhere.example", None):
            response = await self.client.post(pair, json=payload, headers={} if origin is None else {"Origin": origin})
            self.assertEqual(response.status, 403)
        bad = await self.client.post(
            pair, json={**payload, "relayKey": "wrong"}, headers={"Origin": self.origin},
        )
        self.assertEqual(bad.status, 403)
        unauthenticated = await self.client.get(PREFIX + "/api/v1/bootstrap")
        self.assertEqual(unauthenticated.status, 401)
        self.assertEqual(self.received, [])
