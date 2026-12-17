#!/usr/bin/env python3
"""Agents 转发服务：多台电脑上的 AgentsHost 连到这里，手机和其他电脑经这里访问它们。

只用 Python 3.8+ 标准库；生成自签证书时调用系统的 openssl 命令。

在 Linux 服务器上（root）：
    python3 agents_relay.py install --port 18900 --open-firewall   # 装成 systemd 服务并启动
    python3 agents_relay.py info                                    # 端口、转发密钥、证书指纹
其他命令：serve、init、hosts、forget <主机编号>、rotate-key、uninstall、
publish --version X.Y.Z 安装包...（发布新版本，客户端「检查更新」从这里下载）。

协议（同一个 TLS 端口）：
* 主机：GET /relay/v1/agent（Upgrade: agents-relay）建立控制连接，GET /relay/v1/data 预先建立几条空闲数据连接。
  请求头带转发密钥、主机编号和主机密钥；某个编号第一次登记时绑定它的主机密钥，之后只认这把，别的电脑冒用不了。
  空闲数据连接上中转每 25 秒发一个 0x00 保活；分配给客户端时先发 0x01，随后是原样的 HTTP 字节流。
* 客户端：GET /relay/v1/hosts 列出主机；/h/<主机编号>/... 去掉前缀后交给那台主机（含 WebSocket）。
  每个请求都要带 X-Relay-Key。转给主机时 Host 改成 relay.invalid，并加上 X-Forwarded-For。
* 更新（公开、只读，不需要转发密钥）：GET /updates/v1/latest.json 是最新版本和安装包清单（版本号、说明、
  每个文件的平台、大小和 SHA-256）；GET/HEAD /updates/v1/files/<文件名> 下载，支持 Range 断点续传。
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import ssl
import subprocess
import sys
import time
from collections import deque
from pathlib import Path
from urllib.parse import unquote

VERSION = "1.20.1"
PROTOCOL = 1
DEFAULT_PORT = 18900
DEFAULT_DATA = "/var/lib/agents-relay"
INSTALL_DIR = "/opt/agents-relay"
SERVICE = "agents-relay"
HOST_ID = re.compile(r"^[a-z0-9]{6,32}$")
POOL_TARGET = 4
MAX_IDLE = 16
MAX_HOSTS = 256
MAX_CONNECTIONS = 1024
MAX_HEAD = 64 * 1024
IDLE_PING = 25
TAKE_TIMEOUT = 10
CLIENT_IDLE = 300
UPSTREAM_REUSE = 50
RESPONSE_TIMEOUT = 600
READ_TIMEOUT = 300
UPDATE_FILE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]{0,159}$")
UPDATE_CHUNK = 256 * 1024
REASONS = {
    101: "Switching Protocols",
    200: "OK",
    206: "Partial Content",
    400: "Bad Request",
    401: "Unauthorized",
    404: "Not Found",
    405: "Method Not Allowed",
    416: "Range Not Satisfiable",
    409: "Conflict",
    429: "Too Many Requests",
    502: "Bad Gateway",
    503: "Service Unavailable",
}


def log(*parts):
    line = " ".join([time.strftime("%Y-%m-%d %H:%M:%S"), *map(str, parts)])
    try:
        print(line, flush=True)
    except UnicodeEncodeError:
        # 控制台不是 UTF-8（例如 Windows 的 cp1252）：转义后照样输出，日志不能打断连接处理。
        print(line.encode("ascii", "backslashreplace").decode("ascii"), flush=True)


def safe_console():
    """命令行输出遇到控制台编码不了的字符时转义，而不是报错退出。"""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(errors="backslashreplace")
        except (AttributeError, ValueError):
            pass


def now_iso():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def fingerprint_hex(der):
    digest = hashlib.sha256(der).hexdigest().upper()
    return ":".join(digest[i : i + 2] for i in range(0, len(digest), 2))


def pem_fingerprint(path):
    text = Path(path).read_text(encoding="ascii")
    match = re.search(r"-----BEGIN CERTIFICATE-----(.+?)-----END CERTIFICATE-----", text, re.S)
    if not match:
        raise ValueError("证书文件里没有 CERTIFICATE 段")
    return fingerprint_hex(base64.b64decode("".join(match.group(1).split())))


class BadRequest(Exception):
    pass


# ---------------------------------------------------------------- storage


class Store:
    def __init__(self, data):
        self.dir = Path(data)
        self.config_file = self.dir / "config.json"
        self.hosts_file = self.dir / "hosts.json"
        self.setup_file = self.dir / "setup-required.json"
        self.cert = self.dir / "relay.crt"
        self.key = self.dir / "relay.key"

    def read(self, path, default):
        try:
            return json.loads(path.read_text(encoding="utf8"))
        except FileNotFoundError:
            return default

    def write(self, path, value):
        self.dir.mkdir(parents=True, exist_ok=True)
        staged = path.with_name(path.name + ".tmp")
        staged.write_text(json.dumps(value, ensure_ascii=False, indent=2), encoding="utf8")
        os.chmod(staged, 0o600)
        if os.name == "posix" and os.geteuid() == 0:
            # Run as root (forget, rotate-key): keep the files owned by the service user.
            owner = path.stat() if path.exists() else self.dir.stat()
            os.chown(staged, owner.st_uid, owner.st_gid)
        os.replace(staged, path)

    def config(self):
        cfg = self.read(self.config_file, None)
        if not cfg:
            raise SystemExit(f"还没有初始化：先运行 {sys.argv[0]} init --data {self.dir}")
        return cfg


def init(data, port=None, listen=None, quiet=False):
    store = Store(data)
    store.dir.mkdir(parents=True, exist_ok=True)
    os.chmod(store.dir, 0o700)
    cfg = store.read(store.config_file, {}) or {}
    cfg.setdefault("key", secrets.token_urlsafe(24))
    cfg["port"] = int(port or cfg.get("port") or DEFAULT_PORT)
    if listen is not None:
        cfg["listen"] = listen
    cfg.setdefault("listen", "")
    store.write(store.config_file, cfg)
    if not store.cert.is_file() or not store.key.is_file():
        openssl = shutil.which("openssl")
        if not openssl:
            raise SystemExit("需要 openssl 命令来生成证书：Debian/Ubuntu 运行 apt install openssl，CentOS 运行 yum install openssl")
        subprocess.run(
            [
                openssl, "req", "-x509", "-newkey", "rsa:2048", "-sha256", "-days", "3650", "-nodes",
                "-subj", "/CN=agents-relay", "-keyout", str(store.key), "-out", str(store.cert),
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        os.chmod(store.key, 0o600)
    if not quiet:
        info(data)
    return store


def info(data):
    store = Store(data)
    cfg = store.config()
    print("Agents 转发服务")
    print(f"  端口        {cfg['port']}（TCP，需要在防火墙和云安全组放行）")
    print(f"  转发密钥    {cfg['key']}")
    print(f"  证书指纹    {pem_fingerprint(store.cert)}")
    print("在每台电脑的 AgentsHost 安装向导（或「主机设置」）和客户端里填：服务器的公网 IP、上面的端口和转发密钥。")
    print("客户端第一次连接时会显示证书指纹，和上面这一行一致再点信任。")


# ---------------------------------------------------------------- HTTP helpers


class Head:
    __slots__ = ("method", "target", "version", "status", "headers", "raw")

    def __init__(self, raw, request):
        self.raw = raw
        try:
            lines = raw.decode("latin-1").split("\r\n")
            first = lines[0].split(" ", 2)
            if request:
                self.method, self.target, self.version = first
                self.status = None
                if not self.target.startswith("/"):
                    raise BadRequest("请求路径无效")
            else:
                self.version, status = first[0], first[1]
                self.status = int(status)
                self.method = self.target = None
        except (ValueError, IndexError) as e:
            raise BadRequest("HTTP 头格式不对") from e
        self.headers = []
        for line in lines[1:]:
            if not line:
                continue
            name, sep, value = line.partition(":")
            if not sep or not name or name != name.strip() or line[0] in " \t":
                raise BadRequest("HTTP 头格式不对")
            self.headers.append((name, value.strip()))

    def get(self, name, default=""):
        name = name.lower()
        for key, value in reversed(self.headers):
            if key.lower() == name:
                return value
        return default

    def token(self, name, token):
        return any(t.strip().lower() == token for t in self.get(name).split(","))

    def framing(self, request_method=None):
        """How the body ends: ('none'|'length'|'chunked'|'eof', length)."""
        if request_method == "HEAD" or (self.status is not None and (self.status < 200 or self.status in (204, 304))):
            return "none", 0
        lengths = {v for k, v in self.headers if k.lower() == "content-length"}
        chunked = self.token("transfer-encoding", "chunked")
        if chunked and lengths:
            raise BadRequest("同时带了 Content-Length 和 Transfer-Encoding")
        if chunked:
            return "chunked", 0
        if len(lengths) > 1:
            raise BadRequest("Content-Length 不一致")
        if lengths:
            value = lengths.pop()
            if not value.isdigit():
                raise BadRequest("Content-Length 无效")
            return "length", int(value)
        return ("none", 0) if self.status is None else ("eof", 0)


async def read_head(reader, timeout=None):
    try:
        if timeout:
            raw = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout)
        else:
            raw = await reader.readuntil(b"\r\n\r\n")
    except asyncio.IncompleteReadError as e:
        if not e.partial.strip():
            return None
        raise BadRequest("连接在 HTTP 头中途断开") from e
    except asyncio.LimitOverrunError as e:
        raise BadRequest("HTTP 头太大") from e
    return raw[:-4]


async def copy_exact(src, dst, length):
    while length > 0:
        chunk = await asyncio.wait_for(src.read(min(length, 1 << 16)), READ_TIMEOUT)
        if not chunk:
            raise ConnectionResetError("连接中途断开")
        dst.write(chunk)
        length -= len(chunk)
        await dst.drain()


async def copy_chunked(src, dst):
    while True:
        line = await asyncio.wait_for(src.readline(), READ_TIMEOUT)
        if not line.endswith(b"\n"):
            raise ConnectionResetError("分块传输中途断开")
        dst.write(line)
        try:
            size = int(line.split(b";", 1)[0].strip(), 16)
        except ValueError as e:
            raise BadRequest("分块长度无效") from e
        if size == 0:
            while True:
                trailer = await src.readline()
                if not trailer.endswith(b"\n"):
                    raise ConnectionResetError("分块传输中途断开")
                dst.write(trailer)
                if trailer in (b"\r\n", b"\n"):
                    break
            await dst.drain()
            return
        await copy_exact(src, dst, size)
        dst.write(await src.readexactly(2))


async def copy_body(kind, length, src, dst):
    if kind == "length":
        await copy_exact(src, dst, length)
    elif kind == "chunked":
        await copy_chunked(src, dst)
    elif kind == "eof":
        while True:
            chunk = await asyncio.wait_for(src.read(1 << 16), READ_TIMEOUT)
            if not chunk:
                break
            dst.write(chunk)
            await dst.drain()
    await dst.drain()


async def splice(a_reader, a_writer, b_reader, b_writer):
    async def pump(src, dst):
        try:
            while True:
                data = await src.read(1 << 16)
                if not data:
                    break
                dst.write(data)
                await dst.drain()
        except (ConnectionError, OSError, ssl.SSLError):
            pass

    tasks = [asyncio.ensure_future(pump(a_reader, b_writer)), asyncio.ensure_future(pump(b_reader, a_writer))]
    _, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    for task in pending:
        task.cancel()
    await asyncio.gather(*pending, return_exceptions=True)


def close(writer):
    try:
        writer.close()
    except Exception:
        pass


async def send_json(writer, status, value, keep_alive=False):
    body = json.dumps(value, ensure_ascii=False).encode("utf8")
    head = (
        f"HTTP/1.1 {status} {REASONS.get(status, 'Error')}\r\n"
        "Content-Type: application/json; charset=utf-8\r\n"
        f"Content-Length: {len(body)}\r\n"
        "Cache-Control: no-store\r\n"
        f"Connection: {'keep-alive' if keep_alive else 'close'}\r\n\r\n"
    )
    writer.write(head.encode("latin-1") + body)
    await writer.drain()


def error(message, code):
    return {"error": message, "code": code, "details": {}}


# ---------------------------------------------------------------- relay


class DataConn:
    def __init__(self, reader, writer):
        self.reader, self.writer = reader, writer
        self.done = asyncio.get_running_loop().create_future()
        self.watch = None
        self.used = time.monotonic()

    def alive(self):
        return not self.done.done() and not self.writer.is_closing() and not self.reader.at_eof()

    def close(self):
        if not self.done.done():
            self.done.set_result(None)
        close(self.writer)


class HostLink:
    def __init__(self, host_id, name, version, writer):
        self.id, self.name, self.version, self.writer = host_id, name, version, writer
        self.idle = deque()
        self.waiters = deque()
        self.closed = False
        self.pair_proof = ""
        self.pair_expires = 0

    def announce_pairing(self, message):
        self.pair_proof = ""
        self.pair_expires = 0
        proof, ttl = message.get("proof"), message.get("ttl")
        if (isinstance(proof, str) and re.fullmatch(r"[0-9a-f]{64}", proof)
                and type(ttl) in (int, float) and ttl > 0):
            self.pair_proof = proof
            # A freshly computed (expires - now) can round just above 300.
            self.pair_expires = time.monotonic() + min(ttl, 300)

    def send(self, message):
        try:
            self.writer.write((json.dumps(message) + "\n").encode("utf8"))
        except Exception:
            pass

    def offer(self, conn):
        while self.waiters:
            waiter = self.waiters.popleft()
            if not waiter.done():
                waiter.set_result(conn)
                return
        self.idle.append(conn)
        conn.watch = asyncio.ensure_future(self._keep(conn))

    async def _keep(self, conn):
        # An idle data connection: answer nothing, ping every IDLE_PING seconds, notice when the host drops it.
        try:
            while True:
                try:
                    await asyncio.wait_for(conn.reader.read(1), IDLE_PING)
                    break
                except asyncio.TimeoutError:
                    conn.writer.write(b"\x00")
                    await conn.writer.drain()
        except asyncio.CancelledError:
            raise
        except Exception:
            pass
        try:
            self.idle.remove(conn)
        except ValueError:
            pass
        conn.close()

    async def take(self, timeout):
        deadline = time.monotonic() + timeout
        while not self.closed:
            while self.idle:
                conn = self.idle.popleft()
                if conn.watch:
                    conn.watch.cancel()
                    await asyncio.gather(conn.watch, return_exceptions=True)
                if conn.alive():
                    conn.writer.write(b"\x01")
                    return conn
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None
            waiter = asyncio.get_running_loop().create_future()
            self.waiters.append(waiter)
            self.send({"t": "need", "n": len(self.waiters)})
            try:
                conn = await asyncio.wait_for(waiter, remaining)
            except asyncio.TimeoutError:
                return None
            if conn is not None and conn.alive():
                conn.writer.write(b"\x01")
                return conn
        return None

    def shutdown(self):
        self.closed = True
        while self.idle:
            conn = self.idle.popleft()
            if conn.watch:
                conn.watch.cancel()
            conn.close()
        while self.waiters:
            waiter = self.waiters.popleft()
            if not waiter.done():
                waiter.set_result(None)
        close(self.writer)


class Relay:
    def __init__(self, store, cfg):
        self.store = store
        self.key = cfg["key"]
        self.registry = store.read(store.hosts_file, {}) or {}
        self.setup_required = store.read(store.setup_file, {})
        for host_id in self.setup_required:
            self.registry.pop(host_id, None)
        self.hosts = {}
        self.failures = {}
        self.pair_failures = {}
        self.connections = 0
        self.writers = set()

    def drop_all(self):
        """Close every open connection (hosts reconnect on their own)."""
        for link in list(self.hosts.values()):
            link.shutdown()
        self.hosts.clear()
        for writer in list(self.writers):
            close(writer)

    # -- auth -----------------------------------------------------------------
    def key_ok(self, head, peer):
        now = time.monotonic()
        count, start = self.failures.get(peer, (0, now))
        if now - start > 600:
            count, start = 0, now
        if count >= 30:
            return False
        if hmac.compare_digest(head.get("x-relay-key").encode("utf8"), self.key.encode("utf8")):
            return True
        self.failures[peer] = (count + 1, start)
        if len(self.failures) > 10000:
            self.failures.clear()
        return False

    def identify(self, head, bind):
        host_id = head.get("x-relay-host-id")
        secret = head.get("x-relay-host-secret")
        if not HOST_ID.match(host_id) or len(secret) < 16:
            return None, "主机编号或主机密钥格式不对"
        digest = hashlib.sha256(secret.encode("utf8")).hexdigest()
        record = self.registry.get(host_id)
        if record is None:
            if not bind:
                return None, "这台主机还没有登记"
            if len(self.registry) >= MAX_HOSTS:
                return None, f"已登记的主机超过 {MAX_HOSTS} 台"
            record = self.registry[host_id] = {"secret": digest, "firstSeen": now_iso()}
        elif not hmac.compare_digest(record["secret"], digest):
            return None, "这个主机编号已经绑定到另一台电脑"
        return host_id, None

    def resolve_pairing(self, code, peer):
        # Never probe every host with a candidate code. The selected host still
        # checks and consumes it atomically in the normal device pairing flow.
        now = time.monotonic()
        count, started = self.pair_failures.get(peer, (0, now))
        if now - started >= 60:
            count, started = 0, now
        if count >= 10:
            return 429, error("配对尝试过于频繁，请稍后再试", "pair_rate_limited")
        if not re.fullmatch(r"[0-9]{6}", code):
            return 400, error("请输入 6 位数字配对码", "invalid_code")
        payload = ("agents-pair-v1:" + code).encode("ascii")
        proof = hmac.new(self.key.encode(), payload, "sha256").hexdigest()
        matches = [
            link for link in self.hosts.values()
            if not link.closed and now < link.pair_expires and hmac.compare_digest(link.pair_proof, proof)
        ]
        if len(matches) == 1:
            link = matches[0]
            return 200, {"id": link.id, "name": link.name, "online": True, "version": link.version,
                         "hostAlias": self.registry[link.id].get("hostAlias", "")}
        if len(self.pair_failures) >= 10000:
            self.pair_failures.clear()
        self.pair_failures[peer] = (count + 1, started)
        if matches:
            return 409, error("多台主机使用了相同的配对码，请在目标电脑重新获取", "pair_ambiguous")
        return 404, error("未找到对应主机。请检查配对码、主机在线状态和版本，旧版主机请从列表选择", "pair_not_found")

    def touch(self, host_id, **fields):
        record = self.registry.get(host_id)
        if record is not None:
            record.update(fields, lastSeen=now_iso())
            try:
                self.store.write(self.store.hosts_file, self.registry)
                return True
            except OSError as e:
                log("无法保存主机列表：", e)
        return False

    def listing(self):
        hosts = []
        for host_id, record in self.registry.items():
            link = self.hosts.get(host_id)
            hosts.append(
                {
                    "id": host_id,
                    "hostAlias": record.get("hostAlias", ""),
                    "name": record.get("name") or host_id,
                    "version": record.get("version", ""),
                    "online": link is not None,
                    "lastSeen": record.get("lastSeen"),
                }
            )
        hosts.sort(key=lambda h: (not h["online"], h["name"].lower(), h["id"]))
        return {"relay": {"version": VERSION, "protocol": PROTOCOL}, "hosts": hosts}

    # -- connections ------------------------------------------------------------
    async def handle(self, reader, writer):
        peer = (writer.get_extra_info("peername") or ("?",))[0]
        self.connections += 1
        self.writers.add(writer)
        try:
            if self.connections > MAX_CONNECTIONS:
                return
            raw = await read_head(reader, timeout=30)
            if raw is None:
                return
            head = Head(raw, request=True)
            path = head.target.split("?", 1)[0]
            if path == "/relay/v1/agent":
                await self.agent(head, reader, writer, peer)
            elif path == "/relay/v1/data":
                await self.data(head, reader, writer, peer)
            else:
                await self.client(head, reader, writer, peer)
        except BadRequest as e:
            try:
                await send_json(writer, 400, error(str(e), "bad_request"))
            except Exception:
                pass
        except (ConnectionError, OSError, ssl.SSLError, asyncio.IncompleteReadError, asyncio.TimeoutError):
            pass
        except Exception as e:
            log("处理连接出错：", repr(e))
        finally:
            self.connections -= 1
            self.writers.discard(writer)
            close(writer)

    async def agent(self, head, reader, writer, peer):
        if not self.key_ok(head, peer):
            await send_json(writer, 401, error("转发密钥不对", "relay_key"))
            return
        # The editable ID is a unique alias. Pairings and saved URLs always use
        # the stable installation ID, including after a rename or upgrade.
        alias = head.get("x-relay-host-alias", None)
        claimed = head.get("x-relay-host-id")
        if alias:
            alias = alias.lower()
            if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,31}", alias):
                await send_json(writer, 400, error("主机 ID 格式无效", "invalid_host_alias"))
                return
        pending = self.setup_required.get(claimed)
        if pending is not None:
            digest = hashlib.sha256(head.get("x-relay-host-secret").encode()).hexdigest()
            if not hmac.compare_digest(pending["secret"], digest):
                await send_json(writer, 409, error("这个主机编号已经绑定到另一台电脑", "host_identity"))
                return
            if not alias or alias == pending["alias"]:
                await send_json(writer, 409, error(
                    "已移除此主机，请在主机设置中填写新的主机 ID 并保存后重新登记", "setup_required"))
                return
        if any(other != claimed and (
            (alias and alias in (other, record.get("hostAlias"))) or claimed == record.get("hostAlias")
        ) for other, record in self.registry.items()):
            await send_json(writer, 409, error("主机 ID 已被其他电脑使用，请在主机设置中更换", "host_alias_taken"))
            return
        host_id, problem = self.identify(head, bind=True)
        if problem:
            await send_json(writer, 409, error(problem, "host_identity"))
            return
        name = unquote(head.get("x-relay-host-name"))[:80].strip() or host_id
        version = head.get("x-relay-host-version")[:40]
        if alias is not None:
            self.registry[host_id]["hostAlias"] = alias
        persisted = self.touch(host_id, name=name, version=version)
        if pending is not None:
            remaining = self.setup_required.copy()
            del remaining[host_id]
            try:
                if not persisted:
                    raise OSError("无法重新登记主机")
                self.store.write(self.store.setup_file, remaining)
            except OSError:
                self.registry.pop(host_id, None)
                await send_json(writer, 503, error("暂时无法保存主机登记，请稍后再试", "registration_failed"))
                return
            self.setup_required = remaining
        old = self.hosts.get(host_id)
        if old:
            old.shutdown()
        link = self.hosts[host_id] = HostLink(host_id, name, version, writer)
        writer.write(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: agents-relay\r\nConnection: Upgrade\r\n\r\n")
        link.send({"t": "hello", "pool": POOL_TARGET, "relay": VERSION})
        await writer.drain()
        log(f"主机上线 {host_id} 「{name}」 {version} 来自 {peer}")
        try:
            while True:
                line = await asyncio.wait_for(reader.readline(), 75)
                if not line:
                    break
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if isinstance(message, dict) and message.get("t") == "ping":
                    link.send({"t": "pong"})
                elif isinstance(message, dict) and message.get("t") == "pair":
                    link.announce_pairing(message)
        except (asyncio.TimeoutError, ConnectionError, OSError, ssl.SSLError, ValueError):
            pass
        finally:
            if self.hosts.get(host_id) is link:
                del self.hosts[host_id]
                self.touch(host_id)
                log(f"主机离线 {host_id} 「{name}」")
            link.shutdown()

    async def data(self, head, reader, writer, peer):
        if not self.key_ok(head, peer):
            await send_json(writer, 401, error("转发密钥不对", "relay_key"))
            return
        host_id, problem = self.identify(head, bind=False)
        link = self.hosts.get(host_id) if host_id else None
        if problem or link is None:
            await send_json(writer, 409, error(problem or "先建立控制连接", "host_identity"))
            return
        if len(link.idle) >= MAX_IDLE:
            await send_json(writer, 429, error("空闲连接太多", "too_many"))
            return
        writer.write(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: agents-relay-data\r\nConnection: Upgrade\r\n\r\n")
        await writer.drain()
        conn = DataConn(reader, writer)
        link.offer(conn)
        await conn.done

    async def client(self, head, reader, writer, peer):
        upstream = None
        try:
            while head is not None:
                path = head.target.split("?", 1)[0]
                closing = head.token("connection", "close") or head.version == "HTTP/1.0"
                if path.startswith("/updates/"):
                    # 更新是公开的只读文件，不要转发密钥，也不算密钥错误次数。
                    if not await self.updates(head, path, reader, writer, closing) or closing:
                        return
                    raw = await read_head(reader, timeout=CLIENT_IDLE)
                    head = Head(raw, request=True) if raw is not None else None
                    continue
                if not self.key_ok(head, peer):
                    await send_json(writer, 401, error("转发密钥不对：在客户端里重新填写转发服务器的密钥", "relay_key"))
                    return
                kind, length = head.framing()
                if path == "/relay/v1/hosts":
                    await copy_body(kind, length, reader, _Sink())
                    await send_json(writer, 200, self.listing(), keep_alive=not closing)
                elif path == "/relay/v1/resolve":
                    if head.method != "POST" or kind == "chunked" or length:
                        await send_json(writer, 400, error("请使用空请求体的 POST 请求", "invalid_request"))
                        return
                    status, data = self.resolve_pairing(head.get("x-relay-pair-code"), peer)
                    await send_json(writer, status, data, keep_alive=not closing)
                elif path.startswith("/h/"):
                    host_id, _, tail = path[3:].partition("/")
                    link = self.hosts.get(host_id)
                    if link is None:
                        if host_id in self.registry:
                            seen = self.registry[host_id].get("lastSeen") or "未知"
                            name = self.registry[host_id].get("name") or host_id
                            await send_json(writer, 503, error(f"「{name}」现在不在线（最后在线 {seen} UTC）", "host_offline"))
                        else:
                            await send_json(writer, 404, error("转发服务器上没有这台主机", "host_unknown"))
                        return
                    if upstream and (
                        upstream[0] != host_id
                        or not upstream[1].alive()
                        or time.monotonic() - upstream[1].used > UPSTREAM_REUSE
                    ):
                        upstream[1].close()
                        upstream = None
                    if upstream is None:
                        conn = await link.take(TAKE_TIMEOUT)
                        if conn is None:
                            await send_json(writer, 503, error("主机暂时没有可用的连接，请稍后再试", "host_busy"))
                            return
                        upstream = (host_id, conn)
                    conn = upstream[1]
                    query = head.target[len(path) :]
                    headers = [("Host", "relay.invalid")]
                    for name, value in head.headers:
                        lower = name.lower()
                        if lower in ("host", "x-relay-key", "x-relay-pair-code", "forwarded", "x-real-ip", "proxy-connection", "keep-alive"):
                            continue
                        if lower.startswith("x-forwarded-"):
                            continue
                        headers.append((name, value))
                    headers += [("X-Forwarded-For", peer), ("X-Forwarded-Proto", "https")]
                    lines = [f"{head.method} /{tail}{query} {head.version}"] + [f"{k}: {v}" for k, v in headers]
                    conn.writer.write(("\r\n".join(lines) + "\r\n\r\n").encode("latin-1"))
                    await copy_body(kind, length, reader, conn.writer)
                    while True:
                        raw = await read_head(conn.reader, timeout=RESPONSE_TIMEOUT)
                        if raw is None:
                            await send_json(writer, 502, error("主机中途断开了连接", "host_closed"))
                            return
                        response = Head(raw, request=False)
                        writer.write(raw + b"\r\n\r\n")
                        if response.status == 101:
                            await writer.drain()
                            conn.used = float("inf")
                            await splice(reader, writer, conn.reader, conn.writer)
                            return
                        if response.status < 200:
                            await writer.drain()
                            continue
                        body, size = response.framing(head.method)
                        await copy_body(body, size, conn.reader, writer)
                        break
                    conn.used = time.monotonic()
                    if body == "eof":
                        return
                    if response.token("connection", "close"):
                        conn.close()
                        upstream = None
                else:
                    await send_json(writer, 404, error("没有这个路径", "route_not_found"))
                    return
                if closing:
                    return
                raw = await read_head(reader, timeout=CLIENT_IDLE)
                head = Head(raw, request=True) if raw is not None else None
        finally:
            if upstream:
                upstream[1].close()


    async def updates(self, head, path, reader, writer, closing):
        """Serve the published update manifest and packages. Returns False when the connection should end."""
        kind, length = head.framing()
        await copy_body(kind, length, reader, _Sink())
        keep = not closing
        if head.method not in ("GET", "HEAD"):
            await send_json(writer, 405, error("只支持 GET", "method_not_allowed"), keep_alive=keep)
            return keep
        folder = self.store.dir / "updates"
        if path == "/updates/v1/latest.json":
            target, ctype, cache = folder / "latest.json", "application/json; charset=utf-8", "no-cache"
        elif path.startswith("/updates/v1/files/"):
            name = unquote(path[len("/updates/v1/files/"):])
            if not UPDATE_FILE.match(name) or name == "latest.json":
                await send_json(writer, 404, error("没有这个文件", "update_not_found"), keep_alive=keep)
                return keep
            target = folder / name
            ctype = "application/vnd.android.package-archive" if name.endswith(".apk") else "application/octet-stream"
            cache = "public, max-age=86400"
        else:
            await send_json(writer, 404, error("没有这个路径", "route_not_found"), keep_alive=keep)
            return keep
        try:
            handle = target.open("rb")
        except OSError:
            await send_json(writer, 404, error("还没有发布新版本", "update_not_found"), keep_alive=keep)
            return keep
        with handle:
            size = os.fstat(handle.fileno()).st_size
            start, status, extra = 0, 200, ""
            wanted = re.fullmatch(r"bytes=(\d+)-", head.get("range").strip())
            if wanted:
                start = int(wanted.group(1))
                if start >= size:
                    writer.write(
                        (f"HTTP/1.1 416 {REASONS[416]}\r\nContent-Range: bytes */{size}\r\nContent-Length: 0\r\n"
                         f"Connection: {'keep-alive' if keep else 'close'}\r\n\r\n").encode("latin-1")
                    )
                    await writer.drain()
                    return keep
                status, extra = 206, f"Content-Range: bytes {start}-{size - 1}/{size}\r\n"
            writer.write(
                (f"HTTP/1.1 {status} {REASONS[status]}\r\nContent-Type: {ctype}\r\nContent-Length: {size - start}\r\n"
                 f"Accept-Ranges: bytes\r\nCache-Control: {cache}\r\n{extra}"
                 f"Connection: {'keep-alive' if keep else 'close'}\r\n\r\n").encode("latin-1")
            )
            if head.method == "GET":
                handle.seek(start)
                while True:
                    chunk = handle.read(UPDATE_CHUNK)
                    if not chunk:
                        break
                    writer.write(chunk)
                    await writer.drain()
            await writer.drain()
        return keep


class _Sink:
    def write(self, data):
        pass

    async def drain(self):
        pass


def quiet_ssl_errors(loop, context):
    error = context.get("exception")
    if isinstance(error, (ssl.SSLError, ConnectionError, OSError)):
        return
    loop.default_exception_handler(context)


async def start(data, port=None, listen=None):
    """Start listening; returns (asyncio server, Relay). port=0 picks a free port."""
    store = Store(data)
    cfg = store.config()
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(str(store.cert), str(store.key))
    relay = Relay(store, cfg)
    server = await asyncio.start_server(
        relay.handle,
        (listen if listen is not None else cfg.get("listen")) or None,
        int(cfg["port"] if port is None else port),
        ssl=ctx,
        limit=MAX_HEAD * 2,
        ssl_handshake_timeout=15,
        reuse_address=True,
    )
    return server, relay


async def serve(data, port=None):
    asyncio.get_running_loop().set_exception_handler(quiet_ssl_errors)
    server, _ = await start(data, port)
    listening = ", ".join(f"{s.getsockname()[0]}:{s.getsockname()[1]}" for s in server.sockets)
    log(f"Agents 转发服务 {VERSION} 监听 {listening}，证书指纹 {pem_fingerprint(Store(data).cert)}")
    async with server:
        await server.serve_forever()


# ---------------------------------------------------------------- service install


UNIT = """[Unit]
Description=Agents relay (forwarding for AgentsHost)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User={user}
Group={user}
ExecStart={python} {script} serve --data {data}
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths={data}
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
"""


def run(*command, check=True):
    return subprocess.run(command, check=check, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)


def install(args):
    if os.name != "posix" or os.geteuid() != 0:
        raise SystemExit("请在 Linux 上用 root 运行（例如 sudo python3 agents_relay.py install）")
    if not shutil.which("systemctl"):
        raise SystemExit("没有找到 systemd：请手动运行 serve 命令，或用你习惯的进程管理器")
    target = Path(INSTALL_DIR) / "agents_relay.py"
    target.parent.mkdir(parents=True, exist_ok=True)
    if Path(__file__).resolve() != target.resolve():
        shutil.copy2(__file__, target)
    os.chmod(target, 0o755)
    if run("id", "-u", SERVICE, check=False).returncode != 0:
        shell = "/usr/sbin/nologin" if Path("/usr/sbin/nologin").exists() else "/sbin/nologin"
        run("useradd", "--system", "--no-create-home", "--shell", shell, SERVICE)
    init(args.data, args.port, quiet=True)
    shutil.chown(args.data, SERVICE, SERVICE)
    for item in Path(args.data).iterdir():
        shutil.chown(item, SERVICE, SERVICE)
    unit = Path("/etc/systemd/system") / f"{SERVICE}.service"
    unit.write_text(UNIT.format(user=SERVICE, python=sys.executable, script=target, data=args.data), encoding="utf8")
    run("systemctl", "daemon-reload")
    run("systemctl", "enable", "--now", SERVICE)
    run("systemctl", "restart", SERVICE)
    port = Store(args.data).config()["port"]
    if args.open_firewall:
        if shutil.which("ufw") and "Status: active" in run("ufw", "status", check=False).stdout:
            run("ufw", "allow", f"{port}/tcp")
            print(f"已在 ufw 放行 TCP {port}")
        elif shutil.which("firewall-cmd") and run("firewall-cmd", "--state", check=False).returncode == 0:
            run("firewall-cmd", "--permanent", f"--add-port={port}/tcp")
            run("firewall-cmd", "--reload")
            print(f"已在 firewalld 放行 TCP {port}")
        else:
            print("没有检测到正在运行的 ufw / firewalld；如果用了别的防火墙，请手动放行端口。")
    time.sleep(1.5)
    state = run("systemctl", "is-active", SERVICE, check=False).stdout.strip()
    print(f"服务状态：{state}（systemctl status {SERVICE} 查看详情，journalctl -u {SERVICE} 查看日志）")
    info(args.data)
    print(f"别忘了在云厂商控制台的安全组里放行 TCP {port}。")


def uninstall(args):
    if os.name != "posix" or os.geteuid() != 0:
        raise SystemExit("请用 root 运行")
    run("systemctl", "disable", "--now", SERVICE, check=False)
    try:
        Path("/etc/systemd/system", f"{SERVICE}.service").unlink()
    except FileNotFoundError:
        pass
    run("systemctl", "daemon-reload", check=False)
    if args.purge:
        shutil.rmtree(args.data, ignore_errors=True)
        shutil.rmtree(INSTALL_DIR, ignore_errors=True)
    print("已停止并移除 agents-relay 服务" + ("，数据也已删除" if args.purge else f"；数据保留在 {args.data}"))


def hosts_command(args):
    store = Store(args.data)
    registry = store.read(store.hosts_file, {}) or {}
    if not registry:
        print("还没有主机登记过。")
    for host_id, record in sorted(registry.items(), key=lambda kv: kv[1].get("name", "")):
        print(f"{host_id}  {record.get('name', '')}  版本 {record.get('version', '')}  最后在线 {record.get('lastSeen', '')}")


def forget(args):
    store = Store(args.data)
    registry = store.read(store.hosts_file, {}) or {}
    record = registry.pop(args.host, None)
    if record is None:
        raise SystemExit(f"没有编号为 {args.host} 的主机")
    if args.require_setup:
        # Keep just the identity binding so an unattended old host cannot
        # immediately undo removal, and a different host cannot take its ID.
        pending = store.read(store.setup_file, {})
        pending[args.host] = {"secret": record["secret"], "alias": record.get("hostAlias", "")}
        store.write(store.setup_file, pending)
    store.write(store.hosts_file, registry)
    print(f"已移除 {args.host}。如果服务正在运行，请执行 systemctl restart {SERVICE} 让它生效。")


def _kind(name):
    """(platform, kind) of a published package, from its file name."""
    if name.endswith(".apk"):
        return "android", "apk"
    if name.endswith(".msi"):
        return "windows", "client-msi" if name.startswith("agents-client-") else "host-msi"
    if name.endswith(".zip"):
        return "windows", "zip"
    if name.endswith(".deb"):
        return "linux", "host-deb" if name.startswith("agents-host_") else "deb"
    if name.endswith(".tar.gz"):
        return "linux", "tar"
    return "other", "file"


def publish(args):
    store = Store(args.data)
    store.config()
    folder = store.dir / "updates"
    folder.mkdir(parents=True, exist_ok=True)
    owner = store.dir.stat()
    if os.name == "posix" and os.geteuid() == 0:
        os.chown(folder, owner.st_uid, owner.st_gid)
    notes = list(args.notes or [])
    if args.notes_file:
        notes += [line.strip() for line in Path(args.notes_file).read_text(encoding="utf8").splitlines() if line.strip()]
    files = []
    for raw in args.files:
        source = Path(raw)
        name = source.name
        if not UPDATE_FILE.match(name):
            raise SystemExit(f"文件名不合适：{name}")
        staged = folder / (name + ".tmp")
        digest = hashlib.sha256()
        with source.open("rb") as src, staged.open("wb") as dst:
            for chunk in iter(lambda: src.read(1 << 20), b""):
                digest.update(chunk)
                dst.write(chunk)
        os.chmod(staged, 0o644)
        if os.name == "posix" and os.geteuid() == 0:
            os.chown(staged, owner.st_uid, owner.st_gid)
        os.replace(staged, folder / name)
        platform, kind = _kind(name)
        files.append({
            "name": name,
            "platform": platform,
            "kind": kind,
            "size": (folder / name).stat().st_size,
            "sha256": digest.hexdigest(),
            "url": "files/" + name,
        })
    manifest = {
        "product": "agents",
        "version": args.version,
        "published": now_iso(),
        "notes": notes,
        "files": files,
    }
    staged = folder / "latest.json.tmp"
    staged.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf8")
    os.chmod(staged, 0o644)
    if os.name == "posix" and os.geteuid() == 0:
        os.chown(staged, owner.st_uid, owner.st_gid)
    os.replace(staged, folder / "latest.json")
    keep = {f["name"] for f in files} | {"latest.json"}
    for old in folder.iterdir():
        if old.is_file() and old.name not in keep:
            old.unlink()
    print(f"已发布 {args.version}：")
    for f in files:
        print(f"  {f['name']}  {f['size']:,} 字节  sha256 {f['sha256'][:16]}…")
    print(f"客户端从 https://<本机地址>:<端口>/updates/v1/latest.json 检查更新（证书指纹同转发服务）。")


def rotate_key(args):
    store = Store(args.data)
    cfg = store.config()
    cfg["key"] = secrets.token_urlsafe(24)
    store.write(store.config_file, cfg)
    print(f"新的转发密钥：{cfg['key']}")
    print(f"执行 systemctl restart {SERVICE} 后生效；所有主机和客户端都要换成新密钥。")


def main(argv=None):
    safe_console()
    parser = argparse.ArgumentParser(description="Agents 转发服务（多台 AgentsHost 共用一台服务器）")
    parser.add_argument("--version", action="version", version=VERSION)
    sub = parser.add_subparsers(dest="command")
    for name in ("serve", "init", "info", "install", "uninstall", "hosts", "forget", "rotate-key", "publish"):
        p = sub.add_parser(name)
        p.add_argument("--data", default=DEFAULT_DATA, help=f"数据目录（默认 {DEFAULT_DATA}）")
        if name in ("serve", "init", "install"):
            p.add_argument("--port", type=int, help=f"监听端口（默认 {DEFAULT_PORT}）")
        if name == "init":
            p.add_argument("--listen", help="监听地址，默认所有网卡")
        if name == "install":
            p.add_argument("--open-firewall", action="store_true", help="在正在运行的 ufw / firewalld 里放行端口")
        if name == "uninstall":
            p.add_argument("--purge", action="store_true", help="同时删除数据和程序")
        if name == "forget":
            p.add_argument("host", help="主机编号（hosts 命令可以查看）")
            p.add_argument("--require-setup", action="store_true", help="阻止自动重登，直到原主机设置新的主机 ID")
        if name == "publish":
            p.add_argument("--version", required=True, help="新版本号，例如 1.12.0")
            p.add_argument("--notes", action="append", help="一条更新说明（可以写多次）")
            p.add_argument("--notes-file", help="更新说明文件，每行一条")
            p.add_argument("files", nargs="+", help="安装包：.apk、Windows 一体包 .zip、主机 .msi 等")
    args = parser.parse_args(argv)
    if args.command == "serve":
        try:
            asyncio.run(serve(args.data, args.port))
        except KeyboardInterrupt:
            pass
    elif args.command == "init":
        init(args.data, args.port, args.listen)
    elif args.command == "info":
        info(args.data)
    elif args.command == "install":
        install(args)
    elif args.command == "uninstall":
        uninstall(args)
    elif args.command == "hosts":
        hosts_command(args)
    elif args.command == "forget":
        forget(args)
    elif args.command == "rotate-key":
        rotate_key(args)
    elif args.command == "publish":
        publish(args)
    else:
        parser.print_help()


if __name__ == "__main__":
    main()
