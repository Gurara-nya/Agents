"""Relay for several hosts: the relay program, each host's relay link, and the local settings page."""

import asyncio
import importlib.util
import json
import os
import shutil
import ssl
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from aiohttp import ClientSession, CookieJar, TCPConnector
from aiohttp.test_utils import TestClient, TestServer
from dulwich.repo import Repo

from room_server import relay_link as rl
from room_server import host_updates
from room_server.file_store import ApiError
from room_server.http_api import create_default_server
from room_server.installer_config import _normalize
from room_server.settings_page import KEY_HEADER, PAGE_FILE, read_page_file

HERE = Path(__file__).resolve().parent
CERT = HERE / "fixtures" / "relay_test.crt"
KEY = HERE / "fixtures" / "relay_test.key"
RELAY_KEY = "test-relay-key-0123456789"
SCRIPT = HERE.parent / "room_server" / "relay" / "agents_relay.py"


def load_relay():
    spec = importlib.util.spec_from_file_location("agents_relay_under_test", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


relay_mod = load_relay()
FINGERPRINT = relay_mod.pem_fingerprint(CERT)


def relay_data(root):
    data = Path(root) / "relay-data"
    data.mkdir()
    shutil.copy(CERT, data / "relay.crt")
    shutil.copy(KEY, data / "relay.key")
    (data / "config.json").write_text(json.dumps({"port": 0, "key": RELAY_KEY, "listen": "127.0.0.1"}), encoding="utf8")
    return data


class Units(unittest.TestCase):
    def test_windows_installers_do_not_share_an_update_kind(self):
        self.assertEqual(relay_mod._kind("agents-client-1.20.1-windows-x64.msi"), ("windows", "client-msi"))
        self.assertEqual(relay_mod._kind("agents-host-1.20.0-windows-x64.msi"), ("windows", "host-msi"))

    def test_fresh_windows_pairing_roundoff_is_bounded_to_five_minutes(self):
        # On Windows a whole renewal may fit in a single monotonic clock tick.
        tick = 212.007
        ttl = (tick + 300) - tick
        self.assertGreater(ttl, 300)
        link = relay_mod.HostLink("qa1234", "QA", "1.20.0", None)
        with patch.object(relay_mod.time, "monotonic", return_value=120.0):
            link.announce_pairing({"proof": "a" * 64, "ttl": ttl})
        self.assertEqual(link.pair_proof, "a" * 64)
        self.assertEqual(link.pair_expires, 420.0)

    def test_linux_host_package_is_distinct_from_the_desktop_client(self):
        self.assertEqual(relay_mod._kind("agents-host_1.13.0_amd64.deb"), ("linux", "host-deb"))
        self.assertEqual(relay_mod._kind("agents-client_1.12.0_amd64.deb"), ("linux", "deb"))

    def test_settings_validation(self):
        cfg = rl.checked({"enabled": True, "server": "203.0.113.8", "key": "k" * 20, "fingerprint": FINGERPRINT.lower().replace(":", "")})
        self.assertEqual(cfg["port"], 18900)
        self.assertEqual(cfg["fingerprint"], FINGERPRINT)
        self.assertEqual(rl.checked({"server": "[2001:db8::1]"})["server"], "2001:db8::1")
        self.assertEqual(rl.checked({"name": "  家里   台式机 "})["name"], "家里 台式机")
        for bad in (
            {"server": "-oProxy=x"},
            {"server": "a b"},
            {"port": 0},
            {"port": "18900"},
            {"key": "has space"},
            {"enabled": True, "server": "203.0.113.8"},
            {"enabled": True, "key": "k"},
            {"fingerprint": "abcd"},
            {"name": "x" * 61},
            {"unknown": 1},
        ):
            with self.subTest(bad=bad), self.assertRaises(ApiError):
                rl.checked(bad)

    def test_deploy_prompt_embeds_the_exact_relay_program(self):
        script = rl.relay_script()
        self.assertEqual(script, SCRIPT.read_text(encoding="utf8"))
        import hashlib

        digest = hashlib.sha256(script.encode("utf8")).hexdigest()
        prompt = rl.deploy_prompt(18901, script)
        self.assertIn(digest, prompt)
        self.assertIn("install --port 18901 --open-firewall", prompt)
        self.assertIn(script, prompt)

    def test_installer_values(self):
        self.assertIsNone(_normalize({}))
        self.assertEqual(
            _normalize({"server": " 203.0.113.8 ", "port": "18901", "key": "k", "enabled": "0"}),
            {"server": "203.0.113.8", "port": 18901, "key": "k", "enabled": False},
        )
        self.assertEqual(_normalize({"port": "abc"}), {"port": 18900})

    def test_http_framing(self):
        head = relay_mod.Head(b"POST /h/abc123/x HTTP/1.1\r\nContent-Length: 5\r\nHost: a", request=True)
        self.assertEqual(head.framing(), ("length", 5))
        with self.assertRaises(relay_mod.BadRequest):
            relay_mod.Head(
                b"POST / HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked", request=True
            ).framing()
        with self.assertRaises(relay_mod.BadRequest):
            relay_mod.Head(b"GET http://evil/ HTTP/1.1", request=True)
        response = relay_mod.Head(b"HTTP/1.1 304 Not Modified\r\nContent-Length: 10", request=False)
        self.assertEqual(response.framing("GET"), ("none", 0))
        self.assertEqual(relay_mod.Head(b"HTTP/1.1 200 OK", request=False).framing("GET"), ("eof", 0))


class RelayCase(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.data = relay_data(self.tmp.name)
        self.server, self.relay = await relay_mod.start(self.data, port=0)
        self.port = self.server.sockets[0].getsockname()[1]
        self.hosts = []
        self.client = ClientSession(connector=TCPConnector(ssl=False))
        self.addAsyncCleanup(self.client.close)
        self.addAsyncCleanup(self.stop_relay)

    async def stop_relay(self):
        self.relay.drop_all()
        self.server.close()
        await self.server.wait_closed()

    async def add_host(self, name, **settings):
        root = Path(self.tmp.name) / f"host-{len(self.hosts)}"
        repo = root / "project"
        repo.mkdir(parents=True)
        with Repo.init(str(repo)):
            pass
        host = create_default_server(root / "state" / "db.sqlite3", port=0, native_projects=False)

        def no_providers(*args):
            raise AssertionError("no model providers in this fixture")

        host.f.factory = no_providers
        self.addCleanup(host.db.close)
        host.db.upsert_project(project_id="p", name="fixture", path=str(repo))
        await host.start()
        self.addAsyncCleanup(host.stop)
        await host.q.recovery
        host.q.recovering = True
        cfg = {"enabled": True, "server": "127.0.0.1", "port": self.port, "key": RELAY_KEY, "name": name, "fingerprint": FINGERPRINT}
        cfg.update(settings)
        with patch.object(rl, "BACKOFF", (0.2,)):
            await host.relay.update(cfg)
        self.hosts.append(host)
        return host

    async def until(self, predicate, seconds=10):
        end = time.monotonic() + seconds
        while not predicate() and time.monotonic() < end:
            await asyncio.sleep(0.05)
        self.assertTrue(predicate())

    def url(self, path):
        return f"https://127.0.0.1:{self.port}{path}"

    async def call(self, method, path, *, key=RELAY_KEY, headers=None, code=200, **kw):
        sent = {**({"X-Relay-Key": key} if key else {}), **(headers or {})}
        async with self.client.request(method, self.url(path), headers=sent, **kw) as r:
            body = await r.read()
            self.assertEqual(r.status, code, (path, body[:300]))
            return json.loads(body) if r.content_type == "application/json" else body

    async def pair(self, host):
        code = host.renew_pairing()
        token = (await self.call("POST", f"/h/{host.relay.identity['id']}/api/v1/pair", json={"code": code, "deviceName": "Phone"}))["deviceToken"]
        return {"Authorization": "Bearer " + token}


class Updates(RelayCase):
    async def test_settings_download_is_authenticated_and_verified_for_both_platforms(self):
        host = await self.add_host("Updates")
        endpoint = f"http://127.0.0.1:{host.port}/host-settings/api/updates/download"
        headers = {KEY_HEADER: read_page_file(host.data_dir)[1]}
        for system, name in [("Windows", "agents-host-99.0.0-windows-x64.msi"),
                             ("Linux", "agents-host_99.0.0_amd64.deb")]:
            with self.subTest(system=system), patch.object(host_updates.platform, "system", return_value=system), \
                    patch.object(host_updates.platform, "machine", return_value="x86_64"):
                pkg = Path(self.tmp.name) / name
                pkg.write_bytes(b"published package")
                relay_mod.main(["publish", "--data", str(self.data), "--version", "99.0.0", str(pkg)])
                body = {"packageName": name}
                async with self.client.post(endpoint, json=body) as r:
                    self.assertEqual(r.status, 401)
                async with self.client.post(endpoint, json={"packageName": "../bad"}, headers=headers) as r:
                    self.assertEqual(r.status, 409)
                async with self.client.post(endpoint, json=body, headers=headers) as r:
                    self.assertEqual(r.status, 200, await r.read())
                    self.assertEqual(await r.read(), pkg.read_bytes())
                    self.assertIn(name, r.headers["Content-Disposition"])
                (self.data / "updates" / name).write_bytes(b"x" * pkg.stat().st_size)
                async with self.client.post(endpoint, json=body, headers=headers) as r:
                    self.assertEqual(r.status, 502)
                    self.assertEqual((await r.json())["code"], "update_integrity")
                self.assertEqual((host.data_dir / "updates" / name).read_bytes(), pkg.read_bytes())
                self.assertFalse(list((host.data_dir / "updates").glob("*.part")))

    async def test_host_check_queries_public_catalog_with_existing_certificate_pin(self):
        name = "agents-host_1.15.0_amd64.deb"
        pkg = Path(self.tmp.name) / name
        pkg.write_bytes(b"fixture")
        relay_mod.main(["publish", "--data", str(self.data), "--version", "9.9.9", str(pkg)])
        cfg = {"enabled": True, "server": "127.0.0.1", "port": self.port, "fingerprint": FINGERPRINT}
        with patch.object(host_updates.platform, "system", return_value="Linux"), \
                patch.object(host_updates.platform, "machine", return_value="x86_64"):
            result = await host_updates.check_host_updates(cfg)
            self.assertEqual((result["source"], result["latestVersion"], result["packageName"]),
                             ("relay", "1.15.0", name))
            self.assertNotIn("downloadUrl", result)
            cfg["fingerprint"] = "0b" * 32
            with self.assertRaises(ApiError) as failure:
                await host_updates.check_host_updates(cfg)
        self.assertEqual(failure.exception.code, "update_certificate_mismatch")
        self.assertEqual(cfg["fingerprint"], "0b" * 32)

    async def test_published_packages_are_public_and_resumable(self):
        await self.call("GET", "/updates/v1/latest.json", key=None, code=404)
        pkg = Path(self.tmp.name) / "agents-1.12.0-android.apk"
        pkg.write_bytes(bytes(range(256)) * 4096)
        msi = Path(self.tmp.name) / "agents-host-1.12.0-windows-x64.msi"
        msi.write_bytes(b"msi" * 1000)
        notes = Path(self.tmp.name) / "notes.txt"
        notes.write_text("\n".join(["离线查看", "", "统一的提示", ""]), encoding="utf8")
        relay_mod.main(["publish", "--data", str(self.data), "--version", "1.12.0", "--notes", "检查更新",
                        "--notes-file", str(notes), str(pkg), str(msi)])
        manifest = await self.call("GET", "/updates/v1/latest.json", key=None)
        self.assertEqual(manifest["version"], "1.12.0")
        self.assertEqual(manifest["notes"], ["检查更新", "离线查看", "统一的提示"])
        files = {f["name"]: f for f in manifest["files"]}
        import hashlib

        apk = files["agents-1.12.0-android.apk"]
        self.assertEqual((apk["platform"], apk["kind"], apk["size"]), ("android", "apk", pkg.stat().st_size))
        self.assertEqual(apk["sha256"], hashlib.sha256(pkg.read_bytes()).hexdigest())
        self.assertEqual(files["agents-host-1.12.0-windows-x64.msi"]["kind"], "host-msi")

        body = await self.call("GET", "/updates/v1/" + apk["url"], key=None)
        self.assertEqual(body, pkg.read_bytes())
        async with self.client.get(self.url("/updates/v1/files/agents-1.12.0-android.apk"), headers={"Range": "bytes=1000-"}) as r:
            self.assertEqual(r.status, 206)
            self.assertEqual(r.headers["Content-Range"], f"bytes 1000-{apk['size'] - 1}/{apk['size']}")
            self.assertEqual(await r.read(), pkg.read_bytes()[1000:])
        async with self.client.head(self.url("/updates/v1/files/agents-1.12.0-android.apk")) as r:
            self.assertEqual((r.status, int(r.headers["Content-Length"])), (200, apk["size"]))
        async with self.client.get(self.url("/updates/v1/files/agents-1.12.0-android.apk"), headers={"Range": f"bytes={apk['size']}-"}) as r:
            self.assertEqual(r.status, 416)
        for bad in ("../config.json", "..%2Fconfig.json", "latest.json", "nope.apk", "%2E%2E"):
            await self.call("GET", "/updates/v1/files/" + bad, key=None, code=404)
        await self.call("POST", "/updates/v1/latest.json", key=None, code=405)
        # 其他路径照样要转发密钥。
        await self.call("GET", "/relay/v1/hosts", key=None, code=401)

        # 再发布一次：旧版本的安装包被清掉。
        newer = Path(self.tmp.name) / "agents-1.12.1-android.apk"
        newer.write_bytes(b"new")
        relay_mod.main(["publish", "--data", str(self.data), "--version", "1.12.1", str(newer)])
        self.assertEqual(sorted(x.name for x in (self.data / "updates").iterdir()), ["agents-1.12.1-android.apk", "latest.json"])
        self.assertEqual((await self.call("GET", "/updates/v1/latest.json", key=None))["version"], "1.12.1")


class Relay(RelayCase):
    async def test_removed_host_cannot_rejoin_until_id_is_reconfigured(self):
        host = await self.add_host("test", hostAlias="old-id")
        await self.until(lambda: host.relay.online)
        identity = host.relay.identity["id"]
        await host.relay.close()
        await self.until(lambda: identity not in self.relay.hosts)
        await self.stop_relay()
        relay_mod.main(["forget", identity, "--data", str(self.data), "--require-setup"])
        self.server, self.relay = await relay_mod.start(self.data, port=self.port)
        for alias in ("old-id", ""):
            await host.relay.update({"hostAlias": alias})
            await self.until(lambda: host.relay.state == "failed")
            self.assertIn("主机 ID", host.relay.status()["message"])
            self.assertEqual(self.relay.listing()["hosts"], [])
        await host.relay.update({"hostAlias": "new-id"})
        await self.until(lambda: host.relay.online)
        self.assertEqual(self.relay.registry[identity]["hostAlias"], "new-id")
        self.assertEqual(json.loads((self.data / "setup-required.json").read_text()), {})

    async def test_code_routes_only_to_the_right_online_host_and_expires(self):
        a = await self.add_host("同名", hostAlias="Desk-A")
        b = await self.add_host("同名", hostAlias="desk-b")
        ida, idb = a.relay.identity["id"], b.relay.identity["id"]
        await self.until(lambda: all(self.relay.hosts.get(i) and self.relay.hosts[i].pair_proof for i in (ida, idb)))
        endpoint = "/relay/v1/resolve"
        code = b.pair_code
        headers = {"X-Relay-Pair-Code": code}
        await self.call("POST", endpoint, key=None, headers=headers, code=401)
        result = await self.call("POST", endpoint, headers=headers)
        self.assertEqual((result["id"], result["hostAlias"]), (idb, "desk-b"))
        self.assertNotIn("proof", json.dumps(self.relay.listing()))
        a.relay.set_pairing(code, a.expires)
        await self.until(lambda: self.relay.hosts[ida].pair_proof == self.relay.hosts[idb].pair_proof)
        await self.call("POST", endpoint, headers=headers, code=409)
        self.assertEqual((a.attempts, b.attempts), (0, 0))
        self.relay.hosts[ida].pair_expires = time.monotonic() - 1
        await self.call("POST", f"/h/{idb}/api/v1/pair", json={"code": code})
        await self.until(lambda: not self.relay.hosts[idb].pair_proof)
        await self.call("POST", endpoint, headers=headers, code=404)
        self.assertEqual(a.attempts, 0)
        b.renew_pairing()
        await self.until(lambda: self.relay.hosts[idb].pair_proof)
        await b.relay.update({"hostAlias": "work"})
        await self.until(lambda: self.relay.registry[idb].get("hostAlias") == "work" and self.relay.hosts[idb].pair_proof)
        result = await self.call("POST", endpoint, headers={"X-Relay-Pair-Code": b.pair_code})
        self.assertEqual(result["id"], idb)
        duplicate = await self.add_host("第三台", hostAlias="WORK")
        await self.until(lambda: duplicate.relay.state == "failed")
        self.assertNotIn(duplicate.relay.identity["id"], self.relay.registry)
        await b.relay.close()
        await self.until(lambda: idb not in self.relay.hosts)
        await self.call("POST", endpoint, headers={"X-Relay-Pair-Code": b.pair_code}, code=404)

    async def test_two_browser_hosts_keep_separate_http_and_websocket_sessions(self):
        from agents_web import PREFIX, create_app

        hosts = [await self.add_host("甲"), await self.add_host("乙")]
        await self.until(lambda: len(self.relay.hosts) == 2 and all(link.pair_proof for link in self.relay.hosts.values()))
        origin = "http://127.0.0.1:8769"
        config = {"origin": origin, "upstream": self.url("/"), "relayKey": RELAY_KEY, "relayFingerprint": FINGERPRINT}
        headers = {"Origin": origin}
        async with TestClient(TestServer(create_app(config, None)), cookie_jar=CookieJar(unsafe=True)) as browser:
            session = PREFIX + "/api/v1/web/session"
            pair = PREFIX + "/api/v1/pair"
            self.assertFalse((await (await browser.get(session)).json())["trusted"])
            denied = await browser.post(pair, json={"code": hosts[0].pair_code}, headers=headers)
            self.assertEqual(denied.status, 403)
            routes = []
            for i, host in enumerate(hosts):
                body = {"code": host.pair_code, "deviceName": "browser", "platform": "web"}
                if i == 0:
                    body["relayKey"] = RELAY_KEY
                r = await browser.post(pair, json=body, headers=headers)
                self.assertEqual(r.status, 200, await r.text())
                host_id = host.relay.identity["id"]
                self.assertEqual(await r.json(), {"paired": True, "hostId": host_id})
                routes.append(f"{PREFIX}/h/{host_id}/api/v1/")
                state = await (await browser.get(session)).json()
                self.assertTrue(state["trusted"])
                self.assertEqual(state["lastHost"], host_id)
            listing = await (await browser.post(session, json={}, headers=headers)).json()
            self.assertTrue(all(h["paired"] for h in listing["hosts"]))
            for route in routes:
                self.assertEqual((await browser.get(route + "bootstrap")).status, 200)
                async with browser.ws_connect(route + "stream?cursor=0", headers=headers):
                    pass
            self.assertEqual((await browser.delete(routes[0] + "device", headers=headers)).status, 204)
            self.assertEqual((await browser.get(routes[0] + "bootstrap")).status, 401)
            self.assertEqual((await browser.get(routes[1] + "bootstrap")).status, 200)

    async def test_two_hosts_share_one_relay(self):
        a = await self.add_host("台式机")
        b = await self.add_host("笔记本")
        await self.until(lambda: a.relay.state == "online" and b.relay.state == "online")
        await self.until(lambda: a.relay.idle >= 1 and b.relay.idle >= 1)
        listing = await self.call("GET", "/relay/v1/hosts")
        self.assertEqual({h["name"] for h in listing["hosts"] if h["online"]}, {"台式机", "笔记本"})
        error = await self.call("GET", "/relay/v1/hosts", key="wrong", code=401)
        self.assertEqual(error["code"], "relay_key")
        await self.call("GET", f"/h/{a.relay.identity['id']}/api/v1/health", key=None, code=401)

        ida, idb = a.relay.identity["id"], b.relay.identity["id"]
        health = await self.call("GET", f"/h/{ida}/api/v1/health")
        self.assertEqual(health["appId"], "agents-host")
        token_a = await self.pair(a)
        token_b = await self.pair(b)
        # One kept-alive client connection, requests alternating between hosts and the host list.
        for _ in range(3):
            await self.call("GET", f"/h/{ida}/api/v1/device", headers=token_a)
            await self.call("GET", f"/h/{idb}/api/v1/device", headers=token_a, code=401)
            await self.call("GET", f"/h/{idb}/api/v1/device", headers=token_b)
            await self.call("GET", "/relay/v1/hosts")

        # Requests through the relay are never local.
        error = await self.call("GET", f"/h/{ida}/host-settings/api/state", headers={KEY_HEADER: a.settings_page.key}, code=403)
        self.assertEqual(error["code"], "local_only")
        await self.call("POST", f"/h/{ida}/mcp", json={}, code=403)

        # Large bodies both ways, including a chunked upload.
        blob = os.urandom(3 * 1024 * 1024 + 17)
        path = f"/h/{ida}/api/v1/projects/p/files/content?path=big.bin"
        await self.call("PUT", path, headers={**token_a, "If-None-Match": "*"}, data=blob, code=201)
        self.assertEqual(await self.call("GET", path, headers=token_a), blob)

        async def chunks():
            for i in range(0, len(blob), 300_000):
                yield blob[i : i + 300_000]

        path2 = f"/h/{ida}/api/v1/projects/p/files/content?path=chunked.bin"
        await self.call("PUT", path2, headers={**token_a, "If-None-Match": "*"}, data=chunks(), code=201)
        self.assertEqual(await self.call("GET", path2, headers=token_a), blob)

        # WebSocket event stream through the relay.
        ws = await self.client.ws_connect(
            self.url(f"/h/{ida}/api/v1/stream?cursor=0"), headers={"X-Relay-Key": RELAY_KEY, **token_a}
        )
        await ws.ping()
        await ws.close()
        self.assertEqual(ws.close_code, 1000)

    async def test_offline_squatting_and_reconnect(self):
        a = await self.add_host("台式机")
        await self.until(lambda: a.relay.state == "online")
        ida = a.relay.identity["id"]

        # Another computer cannot take over a registered host id.
        impostor = await self.add_host("冒充")
        await impostor.relay.close()
        impostor.relay.identity = {"id": ida, "secret": "x" * 43}
        with patch.object(rl, "BACKOFF", (0.2,)):
            await impostor.relay.start(impostor.port)
        await self.until(lambda: impostor.relay.state == "failed")
        self.assertIn("另一台电脑", impostor.relay.status()["message"])

        # The relay restarts: the host comes back by itself.
        with patch.object(rl, "BACKOFF", (0.2,)):
            self.relay.drop_all()
            await self.until(lambda: a.relay.state in ("retrying", "connecting", "online") and a.relay.last_error)
            await self.until(lambda: a.relay.state == "online", 15)
        await self.until(lambda: a.relay.idle >= 1)
        await self.call("GET", f"/h/{ida}/api/v1/health")

        # The host stops: clients get a clear "offline" answer.
        await a.relay.close()
        await self.until(lambda: ida not in self.relay.hosts)
        listing = await self.call("GET", "/relay/v1/hosts")
        self.assertFalse(next(h for h in listing["hosts"] if h["id"] == ida)["online"])
        error = await self.call("GET", f"/h/{ida}/api/v1/health", code=503)
        self.assertEqual(error["code"], "host_offline")
        error = await self.call("GET", "/h/unknownhost1/api/v1/health", code=404)
        self.assertEqual(error["code"], "host_unknown")

    async def test_certificate_pinning(self):
        trusting = await self.add_host("首次", fingerprint="")
        await self.until(lambda: trusting.relay.state == "online")
        self.assertEqual(trusting.relay.cfg["fingerprint"], FINGERPRINT)
        self.assertTrue(trusting.relay.status()["pinnedNow"])
        saved = json.loads((trusting.data_dir / "relay" / "settings.json").read_text(encoding="utf8"))
        self.assertEqual(saved["fingerprint"], FINGERPRINT)

        wrong = await self.add_host("钉错", fingerprint="AB" * 32)
        await self.until(lambda: wrong.relay.state == "failed")
        self.assertIn("证书指纹", wrong.relay.status()["message"])

        bad_key = await self.add_host("错密钥", key="not-the-key")
        await self.until(lambda: bad_key.relay.state == "failed")
        self.assertIn("转发密钥不对", bad_key.relay.status()["message"])

    async def test_installer_settings_are_applied_once(self):
        host = await self.add_host("占位", enabled=False)
        values = {"server": "127.0.0.1", "port": self.port, "key": RELAY_KEY, "name": "安装时填的名字", "fingerprint": FINGERPRINT}
        self.assertTrue(host.relay.apply_installer(values))
        self.assertFalse(host.relay.apply_installer(values))
        self.assertTrue(host.relay.cfg["enabled"])
        self.assertEqual(host.relay.cfg["name"], "安装时填的名字")
        await host.relay.update({"name": "后来改的"})
        self.assertFalse(host.relay.apply_installer(values))
        self.assertEqual(host.relay.cfg["name"], "后来改的")
        self.assertFalse(host.relay.apply_installer(None))

    async def test_settings_page_manages_the_relay(self):
        host = await self.add_host("台式机")
        await self.until(lambda: host.relay.state == "online")
        base = f"http://127.0.0.1:{host.port}/host-settings/api/"
        key = read_page_file(host.data_dir)[1]
        async with ClientSession(headers={KEY_HEADER: key}) as local:
            async with local.get(base + "state") as r:
                state = await r.json()
            self.assertEqual(state["relay"]["status"]["state"], "online")
            self.assertEqual(state["relay"]["hostId"], host.relay.identity["id"])
            self.assertIn("经转发服务器", [a["label"] for a in state["host"]["addresses"]])
            async with local.post(base + "relay/check") as r:
                check = await r.json()
            self.assertTrue(check["ok"], check)
            async with local.get(base + "relay/prompt") as r:
                prompt = await r.json()
            self.assertIn(prompt["sha256"], prompt["prompt"])
            async with local.put(base + "relay", json={"port": 0}) as r:
                self.assertEqual(r.status, 400)
                self.assertEqual((await r.json())["details"]["field"], "port")
            async with local.post(base + "relay/forget-fingerprint") as r:
                self.assertEqual((await r.json())["relay"]["settings"]["fingerprint"], "")
        await self.until(lambda: host.relay.state == "online" and host.relay.cfg["fingerprint"] == FINGERPRINT)


class LocalPage(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "state"
        self.host = create_default_server(self.root / "db.sqlite3", port=0, native_projects=False)
        self.addCleanup(self.host.db.close)
        port = await self.host.start()
        self.addAsyncCleanup(self.host.stop)
        await self.host.q.recovery
        self.origin = f"http://127.0.0.1:{port}"
        self.client = ClientSession()
        self.addAsyncCleanup(self.client.close)
        self.key = read_page_file(self.root)[1]

    async def call(self, method, path, body=None, *, key=True, headers=None, code=200):
        sent = {**({KEY_HEADER: self.key} if key else {}), **(headers or {})}
        async with self.client.request(method, self.origin + path, json=body, headers=sent) as r:
            data = await r.json() if r.content_type == "application/json" else await r.text()
            self.assertEqual(r.status, code, (path, data))
            return data, r

    async def test_page_is_local_and_needs_the_run_key(self):
        html, r = await self.call("GET", "/host-settings", key=False)
        self.assertIn("AgentsHost 主机设置", html)
        self.assertIn("script-src 'self'", r.headers["Content-Security-Policy"])
        error, _ = await self.call("GET", "/host-settings/api/state", key=False, code=401)
        self.assertEqual(error["code"], "settings_key_required")
        error, _ = await self.call("GET", "/host-settings/api/state", headers={"X-Forwarded-For": "203.0.113.9"}, code=403)
        self.assertEqual(error["code"], "local_only")
        state, _ = await self.call("GET", "/host-settings/api/state")
        self.assertFalse(state["relay"]["settings"]["enabled"])
        self.assertEqual(state["relay"]["status"]["state"], "off")
        # relay.invalid is trusted as a Host (relayed traffic) but such requests are never local.
        health, _ = await self.call("GET", "/api/v1/health", key=False, headers={"Host": "relay.invalid"})
        self.assertEqual(health["appId"], "agents-host")
        await self.call("GET", "/api/v1/health", key=False, headers={"Host": "evil.example"}, code=403)
        error, _ = await self.call("POST", "/mcp", {}, key=False, headers={"Host": "relay.invalid"}, code=403)
        self.assertEqual(error["code"], "local_only")

    async def test_check_host_updates_is_an_explicit_local_authenticated_action(self):
        endpoint = "/host-settings/api/updates/check"
        with patch("room_server.settings_page.check_host_updates", return_value={"status": "upToDate"}) as check:
            await self.call("GET", endpoint, code=404)
            await self.call("POST", endpoint, key=False, code=401)
            await self.call("POST", endpoint, headers={"Host": "relay.invalid"}, code=403)
            await self.call("POST", endpoint, body={"url": "https://example.com"}, code=400)
            check.assert_not_awaited()
            result, _ = await self.call("POST", endpoint, body={})
            self.assertEqual(result["status"], "upToDate")
            check.assert_awaited_once_with(self.host.relay.cfg)
        self.assertEqual(self.host.settings_page.url(check_updates=True),
                         f"{self.origin}/host-settings?check=updates#key={self.key}")

    async def test_pairing_and_removing_a_device(self):
        paired, _ = await self.call("POST", "/host-settings/api/pair", {})
        self.assertRegex(paired["code"], r"^\d{6}$")
        token_body, _ = await self.call("POST", "/api/v1/pair", {"code": paired["code"], "deviceName": "Pixel"}, key=False)
        bearer = {"Authorization": "Bearer " + token_body["deviceToken"]}
        await self.call("GET", "/api/v1/device", key=False, headers=bearer)
        state, _ = await self.call("GET", "/host-settings/api/state")
        self.assertEqual([d["name"] for d in state["devices"]], ["Pixel"])
        await self.call("DELETE", "/host-settings/api/devices/" + state["devices"][0]["id"])
        await self.call("GET", "/api/v1/device", key=False, headers=bearer, code=401)

    async def test_page_file_is_withdrawn(self):
        self.host.settings_page.withdraw()
        self.assertFalse((self.root / PAGE_FILE).exists())
        self.host.settings_page.publish()
        self.assertEqual(read_page_file(self.root)[1], self.key)


class OpenSettingsCommand(unittest.TestCase):
    def test_uses_running_host_or_starts_one(self):
        import agents_host

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            opened = []
            (root / PAGE_FILE).write_text(json.dumps({"port": 18820, "key": "k1"}), encoding="utf8")
            with patch.object(agents_host, "health", return_value={"appId": "agents-host"}):
                ok, _ = agents_host.open_settings(root, 18820, opener=opened.append, start=self.fail)
            self.assertTrue(ok)
            self.assertEqual(opened, ["http://127.0.0.1:18820/host-settings#key=k1"])

            def start():
                (root / PAGE_FILE).write_text(json.dumps({"port": 18821, "key": "k2"}), encoding="utf8")
                return True, ""

            with patch.object(agents_host, "health", return_value=None):
                ok, _ = agents_host.open_settings(root, 18821, opener=opened.append, start=start, wait=2)
            self.assertTrue(ok)
            self.assertEqual(opened[-1], "http://127.0.0.1:18821/host-settings#key=k2")


if __name__ == "__main__":
    unittest.main()
