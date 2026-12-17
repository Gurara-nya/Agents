"""Relay link: keep this host reachable through the user's own Agents relay server.

Several AgentsHost instances on different computers connect out to one relay (``agents_relay.py``
on the user's Linux server). The host keeps one control connection and a few idle data
connections open; when a client asks the relay for this host, the relay hands an idle data
connection over and the host pipes it into its own loopback HTTP server. The host still listens
on 127.0.0.1 only; pairing codes and device tokens are checked here as before.

The relay uses a self-signed certificate: the host pins its SHA-256 fingerprint (entered in the
installer, or remembered on first contact) and refuses to talk to anything else.
"""

from __future__ import annotations

import asyncio
import hashlib
import hmac
import ipaddress
import json
import logging
import os
import re
import secrets
import socket
import ssl
import time
from importlib.resources import files
from pathlib import Path
from urllib.parse import quote

from .file_store import ApiError
from .models import utc_now_iso
from .version import HOST_VERSION

log = logging.getLogger(__name__)

DEFAULTS = {"enabled": False, "server": "", "port": 18900, "key": "", "name": "", "fingerprint": "", "hostAlias": ""}
FORWARDED_HOST = "relay.invalid"
POOL = 6
BACKOFF = (2, 4, 8, 15, 30, 60)
STABLE_SECONDS = 60
CONNECT_TIMEOUT = 15
PING_SECONDS = 20
SILENCE_SECONDS = 75


class RelayRefused(Exception):
    def __init__(self, status, message, retry):
        super().__init__(message)
        self.status, self.retry = status, retry


class PinMismatch(Exception):
    def __init__(self, seen):
        super().__init__(seen)
        self.seen = seen


def fingerprint_hex(der):
    digest = hashlib.sha256(der).hexdigest().upper()
    return ":".join(digest[i : i + 2] for i in range(0, len(digest), 2))


_HOSTNAME = re.compile(
    r"^(?=.{1,253}$)[A-Za-z0-9](?:[A-Za-z0-9_-]{0,62})?(?:[.][A-Za-z0-9](?:[A-Za-z0-9_-]{0,62})?)*[.]?$"
)


def normalize_server(value):
    text = str(value or "").strip()
    if text.startswith("[") and text.endswith("]"):
        text = text[1:-1]
    if not text:
        return ""
    try:
        return str(ipaddress.ip_address(text))
    except ValueError:
        pass
    if not _HOSTNAME.fullmatch(text):
        raise ApiError(
            400, "invalid_relay_settings", "服务器地址只能是 IP 或域名，例如 203.0.113.8", field="server"
        )
    return text.rstrip(".").lower()


def normalize_fingerprint(value):
    raw = re.sub(r"[^0-9A-Fa-f]", "", str(value or ""))
    if not raw:
        return ""
    if len(raw) != 64:
        raise ApiError(
            400,
            "invalid_relay_settings",
            "证书指纹应是 64 位十六进制（服务器上 agents_relay.py info 显示的那一行）",
            field="fingerprint",
        )
    raw = raw.upper()
    return ":".join(raw[i : i + 2] for i in range(0, 64, 2))


def checked(body, prior=None):
    """Validate a settings patch against the previous settings; returns the full settings."""
    if not isinstance(body, dict) or body.keys() - DEFAULTS.keys():
        raise ApiError(400, "invalid_relay_settings", "转发设置字段无效")
    out = {**DEFAULTS, **(prior or {}), **body}
    if type(out["enabled"]) is not bool:
        raise ApiError(400, "invalid_relay_settings", "enabled 必须是布尔值", field="enabled")
    out["server"] = normalize_server(out["server"])
    if type(out["port"]) is not int or not 1 <= out["port"] <= 65535:
        raise ApiError(400, "invalid_relay_settings", "端口应在 1–65535 之间", field="port")
    key = str(out["key"] or "").strip()
    if len(key) > 200 or any(ch.isspace() or not ch.isprintable() for ch in key):
        raise ApiError(400, "invalid_relay_settings", "转发密钥里不能有空格或特殊字符", field="key")
    out["key"] = key
    name = " ".join(str(out["name"] or "").split())
    if len(name) > 60:
        raise ApiError(400, "invalid_relay_settings", "本机名称最多 60 个字", field="name")
    out["name"] = name
    alias = str(out["hostAlias"] or "").strip().lower()
    if alias and not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,31}", alias):
        raise ApiError(400, "invalid_relay_settings", "主机 ID 以字母或数字开头，可用英文字母、数字、下划线和连字符，最多 32 位", field="hostAlias")
    out["hostAlias"] = alias
    out["fingerprint"] = normalize_fingerprint(out["fingerprint"])
    if out["enabled"] and not out["server"]:
        raise ApiError(400, "invalid_relay_settings", "开启前先填写转发服务器地址", field="server")
    if out["enabled"] and not out["key"]:
        raise ApiError(400, "invalid_relay_settings", "开启前先填写转发密钥", field="key")
    return out


def relay_script():
    """The relay server program shipped with the host (deployed to the user's Linux server)."""
    return files("room_server").joinpath("relay").joinpath("agents_relay.py").read_text(encoding="utf8")


def deploy_prompt(port, script):
    digest = hashlib.sha256(script.encode("utf8")).hexdigest()
    return f"""你现在在我的 Linux 服务器上工作，有 sudo 权限。请帮我部署「Agents 转发服务」：我有几台 Windows 电脑各装了一个 AgentsHost，它们会主动连到这台服务器；手机和其他电脑再经这台服务器访问其中任意一台。

## 要求
- 转发服务是一个只依赖 Python 3.8+ 标准库的单文件程序 agents_relay.py，完整内容在本文末尾，SHA-256 为 {digest}。不要修改它，也不要换成别的方案（不要用 frp、nginx、Caddy 或 SSH 隧道）。
- 用 TCP 端口 {port}。服务器没有域名，大家用公网 IP 访问；程序自己用 openssl 生成自签证书，主机和客户端核对证书指纹。

## 步骤
1. 先检查：`python3 --version`（需要 3.8 及以上，没有就用系统包管理器装 python3）、`openssl version`（没有就装 openssl）、systemd 是否可用、端口 {port} 是否已被占用（`ss -ltnp`）。端口被占用时先停下来问我。
2. 把文末的程序原样保存为 /tmp/agents_relay.py，用 `sha256sum /tmp/agents_relay.py` 核对，结果必须是 {digest}；不一致就重新保存，不要继续。
3. 安装并启动：`sudo python3 /tmp/agents_relay.py install --port {port} --open-firewall`
   它会把程序复制到 /opt/agents-relay/，创建系统用户 agents-relay，在 /var/lib/agents-relay 生成配置、转发密钥和自签证书，写入并启动 systemd 服务 agents-relay，并在正在运行的 ufw 或 firewalld 里放行端口。
4. 验证：`systemctl status agents-relay --no-pager`、`journalctl -u agents-relay -n 20 --no-pager`，以及
   `curl -sk https://127.0.0.1:{port}/relay/v1/hosts -H "X-Relay-Key: <转发密钥>"` 应该返回 {{"relay": …, "hosts": […]}}。
5. 如果用了别的防火墙（iptables / nftables），放行 TCP {port}；并提醒我去云厂商控制台的安全组也放行 TCP {port}。
6. 最后把 `sudo python3 /opt/agents-relay/agents_relay.py info` 的输出原样告诉我（端口、转发密钥、证书指纹），以及这台服务器的公网 IP。

## 注意
- 转发密钥相当于密码，不要贴到公开的地方。
- 以后升级：用新版 agents_relay.py 再运行一次 install，配置、密钥、证书和主机登记都会保留。
- 常用命令：`agents_relay.py hosts` 查看登记过的主机，`forget <主机编号>` 移除一台，`rotate-key` 更换密钥（之后所有主机和客户端都要换成新密钥）。

## agents_relay.py（SHA-256 {digest}）
```python
{script}```
"""


class RelayLink:
    """Settings, identity and the supervised connections to the relay for one host instance."""

    def __init__(self, root, *, on_change=None):
        self.folder = Path(root) / "relay"
        self.on_change = on_change
        self.persist = None
        self.cfg, self.stamp = self._load()
        self.identity = self._identity()
        self.local_port = None
        self.task = None
        self.state = "off"
        self.message = "未开启"
        self.since = None
        self.connected_at = None
        self.last_error = None
        self.retry_at = None
        self.pinned_now = False
        self.idle = 0
        self.active = 0
        self.opening = 0
        self.online = False
        self._control = None
        self._pair_code = None
        self._pair_expires = 0
        self._pool = set()
        self._busy = set()
        self._lock = asyncio.Lock()

    # ---- settings -------------------------------------------------------
    def _load(self):
        try:
            data = json.loads((self.folder / "settings.json").read_text(encoding="utf8"))
            return checked({k: data[k] for k in DEFAULTS if k in data}), data.get("installerStamp")
        except FileNotFoundError:
            return dict(DEFAULTS), None
        except (OSError, ValueError, ApiError) as e:
            log.warning("Ignoring unreadable relay settings: %s", e)
            return dict(DEFAULTS), None

    def _save(self):
        self.folder.mkdir(parents=True, exist_ok=True)
        staged = self.folder / "settings.json.tmp"
        staged.write_text(
            json.dumps({**self.cfg, "installerStamp": self.stamp}, ensure_ascii=False, indent=2), encoding="utf8"
        )
        os.replace(staged, self.folder / "settings.json")

    def _identity(self):
        path = self.folder / "identity.json"
        try:
            data = json.loads(path.read_text(encoding="utf8"))
            if re.fullmatch(r"[a-z0-9]{12}", data.get("id", "")) and len(data.get("secret", "")) >= 32:
                return data
        except (OSError, ValueError):
            pass
        alphabet = "abcdefghijkmnpqrstuvwxyz23456789"
        data = {"id": "".join(secrets.choice(alphabet) for _ in range(12)), "secret": secrets.token_urlsafe(32)}
        self.folder.mkdir(parents=True, exist_ok=True)
        staged = path.with_suffix(".tmp")
        staged.write_text(json.dumps(data), encoding="utf8")
        os.replace(staged, path)
        return data

    @property
    def display_name(self):
        return self.cfg["name"] or socket.gethostname()

    def apply_installer(self, values):
        """Settings the installer wrote (registry). Applied once per distinct installer configuration."""
        if not values:
            return False
        stamp = hashlib.sha256(json.dumps(values, sort_keys=True).encode()).hexdigest()
        if stamp == self.stamp:
            return False
        patch = {k: values[k] for k in ("server", "port", "key", "name", "fingerprint") if k in values}
        patch["enabled"] = bool(values.get("server") and values.get("key")) and values.get("enabled", True)
        try:
            cfg = checked(patch, self.cfg)
        except ApiError as e:
            log.warning("Installer relay settings ignored: %s", e)
            self.stamp = stamp
            self._save()
            return False
        self.cfg, self.stamp = cfg, stamp
        self._save()
        if self.on_change:
            self.on_change()
        log.info("Relay settings from the installer applied: %s:%s", cfg["server"], cfg["port"])
        return True

    def _write_back(self):
        if self.persist:
            try:
                values = self.persist(self.cfg)
                if values is not None:
                    self.stamp = hashlib.sha256(json.dumps(values, sort_keys=True).encode()).hexdigest()
            except OSError as e:
                log.warning("Could not store relay settings for the installer: %s", e)

    # ---- lifecycle ------------------------------------------------------
    async def start(self, local_port):
        self.local_port = local_port
        async with self._lock:
            await self._restart()

    async def update(self, body):
        cfg = checked(body, self.cfg)
        async with self._lock:
            if (cfg["server"], cfg["port"]) != (self.cfg["server"], self.cfg["port"]) and "fingerprint" not in body:
                cfg["fingerprint"] = ""
            self.cfg = cfg
            self._write_back()
            self._save()
            if self.on_change:
                self.on_change()
            await self._restart()
        return self.cfg

    async def forget_fingerprint(self):
        async with self._lock:
            self.cfg = {**self.cfg, "fingerprint": ""}
            self._write_back()
            self._save()
            await self._restart()

    async def close(self):
        await self._stop()
        self._set("off", "主机已停止")

    async def _restart(self):
        await self._stop()
        self.last_error = None
        self.pinned_now = False
        if self.local_port is None:
            return
        if not self.cfg["enabled"]:
            self._set("off", "未开启")
            return
        self.task = asyncio.create_task(self._run(), name="relay-link")

    async def _stop(self):
        task, self.task = self.task, None
        if task:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
        pool, self._pool = self._pool, set()
        for item in pool:
            item.cancel()
        await asyncio.gather(*pool, return_exceptions=True)

    def _set(self, state, message, *, retry_in=None):
        if state != self.state:
            self.since = utc_now_iso()
        self.state, self.message = state, message
        self.retry_at = time.time() + retry_in if retry_in else None
        if state == "online":
            self.connected_at = self.connected_at or utc_now_iso()
            self.last_error = None
        elif state != "connecting":
            self.connected_at = None

    async def _run(self):
        attempt = 0
        while True:
            started = time.monotonic()
            self._set("connecting", f"正在连接 {self.cfg['server']}:{self.cfg['port']} …")
            try:
                await self._session()
                reason, retry = "和转发服务器的连接断开了，会自动重连。", True
            except asyncio.CancelledError:
                raise
            except PinMismatch as e:
                reason, retry = (
                    "转发服务器的证书指纹和记住的不一致（现在是 "
                    f"{e.seen[:23]}…）。如果服务器重装过，核对后点「重新核对证书」；否则可能有人在冒充服务器。",
                    False,
                )
            except RelayRefused as e:
                reason, retry = str(e), e.retry
            except (ConnectionRefusedError,) as e:
                reason, retry = f"转发服务器拒绝连接：确认服务在运行、端口 {self.cfg['port']} 已放行（{e.strerror or e}）。", True
            except socket.gaierror:
                reason, retry = f"找不到服务器 {self.cfg['server']}：检查地址拼写和这台电脑的网络。", True
            except (asyncio.TimeoutError, TimeoutError):
                reason, retry = "连接转发服务器超时：检查地址、端口、服务器防火墙和云安全组。", True
            except ssl.SSLError as e:
                reason, retry = f"和转发服务器的 TLS 握手失败：{e.reason or e}", True
            except (ConnectionError, OSError, asyncio.IncompleteReadError) as e:
                reason, retry = f"和转发服务器的连接断开了：{e}", True
            self.last_error = reason
            log.warning("Relay link: %s", reason)
            if not retry:
                self._set("failed", reason)
                return
            if time.monotonic() - started >= STABLE_SECONDS:
                attempt = 0
            delay = BACKOFF[min(attempt, len(BACKOFF) - 1)]
            attempt += 1
            self._set("retrying", reason, retry_in=delay)
            await asyncio.sleep(delay)

    async def _open(self, path, upgrade):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        reader, writer = await asyncio.wait_for(
            asyncio.open_connection(self.cfg["server"], self.cfg["port"], ssl=ctx, limit=1 << 17), CONNECT_TIMEOUT
        )
        try:
            der = writer.get_extra_info("ssl_object").getpeercert(binary_form=True)
            seen = fingerprint_hex(der)
            pinned = self.cfg["fingerprint"]
            if pinned and seen != pinned:
                raise PinMismatch(seen)
            head = (
                f"GET {path} HTTP/1.1\r\n"
                "Host: agents-relay\r\n"
                f"X-Relay-Key: {self.cfg['key']}\r\n"
                f"X-Relay-Host-Id: {self.identity['id']}\r\n"
                f"X-Relay-Host-Secret: {self.identity['secret']}\r\n"
                f"X-Relay-Host-Name: {quote(self.display_name)}\r\n"
                f"X-Relay-Host-Alias: {self.cfg['hostAlias']}\r\n"
                f"X-Relay-Host-Version: {HOST_VERSION}\r\n"
                f"Upgrade: {upgrade}\r\n"
                "Connection: Upgrade\r\n\r\n"
            )
            writer.write(head.encode("latin-1"))
            await writer.drain()
            raw = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), CONNECT_TIMEOUT)
            lines = raw.decode("latin-1").split("\r\n")
            status = int(lines[0].split(" ", 2)[1])
            if status != 101:
                length = next(
                    (int(v.split(":", 1)[1]) for v in lines if v.lower().startswith("content-length:")), 0
                )
                body = await asyncio.wait_for(reader.readexactly(min(length, 65536)), CONNECT_TIMEOUT) if length else b""
                try:
                    message = json.loads(body)["error"]
                except (ValueError, KeyError, TypeError):
                    message = f"HTTP {status}"
                if status == 401:
                    raise RelayRefused(status, f"转发密钥不对：和服务器上 agents_relay.py info 显示的密钥核对。（{message}）", False)
                if status == 409:
                    if "主机 ID" in message:
                        raise RelayRefused(status, message, False)
                    raise RelayRefused(
                        status,
                        f"{message}。这台电脑的主机编号是 {self.identity['id']}；如果是重装后换了身份，"
                        f"在服务器上运行 agents_relay.py forget {self.identity['id']} 后重启服务。",
                        path.endswith("/data"),
                    )
                raise RelayRefused(status, f"转发服务器拒绝了连接：{message}", True)
            if not pinned and path.endswith("/agent"):
                # First contact: remember the certificate so every later connection must match it.
                self.cfg = {**self.cfg, "fingerprint": seen}
                self.pinned_now = True
                self._write_back()
                self._save()
            return reader, writer
        except BaseException:
            writer.close()
            raise

    def set_pairing(self, code=None, expires=0):
        self._pair_code = code
        self._pair_expires = expires
        self._announce_pairing()

    def _announce_pairing(self):
        # Only the live control connection carries the short-lived routing hint.
        if not self._control or self._control.is_closing():
            return
        remaining = self._pair_expires - time.monotonic()
        message = {"t": "pair"}
        if self._pair_code and remaining > 0:
            payload = ("agents-pair-v1:" + self._pair_code).encode("ascii")
            message["proof"] = hmac.new(self.cfg["key"].encode(), payload, "sha256").hexdigest()
            message["ttl"] = remaining
        self._control.write((json.dumps(message) + "\n").encode())

    async def _session(self):
        reader, writer = await self._open("/relay/v1/agent", "agents-relay")
        pinger = None
        try:
            self._control = writer
            self._announce_pairing()
            await writer.drain()
            self.online = True
            self._set(
                "online",
                f"已连接转发服务器 {self.cfg['server']}:{self.cfg['port']}，客户端可以在主机列表里看到「{self.display_name}」",
            )
            log.info("Relay link online at %s:%s as %s", self.cfg["server"], self.cfg["port"], self.identity["id"])
            self._fill()

            async def ping():
                while True:
                    await asyncio.sleep(PING_SECONDS)
                    writer.write(b'{"t":"ping"}\n')
                    await writer.drain()

            pinger = asyncio.create_task(ping())
            while True:
                line = await asyncio.wait_for(reader.readline(), SILENCE_SECONDS)
                if not line:
                    raise ConnectionResetError("转发服务器关闭了连接")
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if isinstance(message, dict) and message.get("t") == "need":
                    self._fill(extra=min(int(message.get("n") or 1), 8))
        finally:
            self._control = None
            self.online = False
            if pinger:
                pinger.cancel()
            writer.close()
            for item in list(self._pool - self._busy):
                item.cancel()

    def _fill(self, extra=0):
        want = POOL + extra - (self.idle + self.opening)
        for _ in range(max(0, min(want, 12))):
            task = asyncio.create_task(self._data())
            self._pool.add(task)
            task.add_done_callback(self._pool.discard)

    async def _data(self):
        task = asyncio.current_task()
        self.opening += 1
        try:
            reader, writer = await self._open("/relay/v1/data", "agents-relay-data")
        except (ConnectionError, OSError, asyncio.TimeoutError, ssl.SSLError, RelayRefused, PinMismatch, ValueError):
            return
        finally:
            self.opening -= 1
        local = None
        try:
            self.idle += 1
            try:
                while True:
                    marker = await asyncio.wait_for(reader.readexactly(1), SILENCE_SECONDS)
                    if marker == b"\x01":
                        break
                    if marker != b"\x00":
                        return
            finally:
                self.idle -= 1
            self._busy.add(task)
            if self.online:
                self._fill()
            self.active += 1
            try:
                local_reader, local = await asyncio.open_connection("127.0.0.1", self.local_port)
                await _splice(reader, writer, local_reader, local)
            finally:
                self.active -= 1
        except (ConnectionError, OSError, asyncio.TimeoutError, asyncio.IncompleteReadError, ssl.SSLError):
            pass
        finally:
            self._busy.discard(task)
            writer.close()
            if local:
                local.close()

    # ---- reporting ------------------------------------------------------
    def update_source(self):
        """Where this host's clients check for new versions: the relay server (same pinned certificate)."""
        cfg = self.cfg
        if not (cfg.get("enabled") and cfg.get("server") and cfg.get("fingerprint")):
            return None
        return {"server": cfg["server"], "port": cfg["port"], "fingerprint": cfg["fingerprint"]}

    def status(self):
        return {
            "state": self.state,
            "message": self.message,
            "since": self.since,
            "connectedAt": self.connected_at,
            "lastError": self.last_error,
            "retryIn": max(0, round(self.retry_at - time.time())) if self.retry_at else None,
            "pinnedNow": self.pinned_now,
            "idle": self.idle,
            "active": self.active,
        }

    def snapshot(self):
        return {
            "settings": dict(self.cfg),
            "status": self.status(),
            "hostId": self.identity["id"],
            "defaultName": socket.gethostname(),
        }

    def prompt(self):
        script = relay_script()
        return {
            "prompt": deploy_prompt(self.cfg["port"], script),
            "script": script,
            "sha256": hashlib.sha256(script.encode("utf8")).hexdigest(),
        }

    async def check(self):
        """Ask the relay for its host list the way a client would, and find this host in it."""
        if not self.cfg["server"] or not self.cfg["key"]:
            raise ApiError(400, "relay_not_configured", "先填写并保存转发服务器地址和密钥")
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        started = time.monotonic()
        try:
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection(self.cfg["server"], self.cfg["port"], ssl=ctx), CONNECT_TIMEOUT
            )
        except (OSError, asyncio.TimeoutError, ssl.SSLError) as e:
            return {"ok": False, "message": f"连不上转发服务器：{e or type(e).__name__}"}
        try:
            seen = fingerprint_hex(writer.get_extra_info("ssl_object").getpeercert(binary_form=True))
            if self.cfg["fingerprint"] and seen != self.cfg["fingerprint"]:
                return {"ok": False, "message": "证书指纹和记住的不一致", "fingerprint": seen}
            writer.write(
                (
                    "GET /relay/v1/hosts HTTP/1.1\r\nHost: agents-relay\r\n"
                    f"X-Relay-Key: {self.cfg['key']}\r\nConnection: close\r\n\r\n"
                ).encode("latin-1")
            )
            await writer.drain()
            raw = await asyncio.wait_for(reader.read(), CONNECT_TIMEOUT)
        except (OSError, asyncio.TimeoutError, ssl.SSLError) as e:
            return {"ok": False, "message": f"请求失败：{e or type(e).__name__}"}
        finally:
            writer.close()
        ms = round((time.monotonic() - started) * 1000)
        head, _, body = raw.partition(b"\r\n\r\n")
        status = int(head.split(b" ", 2)[1]) if head.startswith(b"HTTP/") else 0
        try:
            data = json.loads(body)
        except ValueError:
            data = {}
        if status == 401:
            return {"ok": False, "message": "转发密钥不对"}
        if status != 200 or not isinstance(data.get("hosts"), list):
            return {"ok": False, "message": f"转发服务器返回了 HTTP {status}"}
        hosts = data["hosts"]
        me = next((h for h in hosts if h.get("id") == self.identity["id"]), None)
        online = sum(1 for h in hosts if h.get("online"))
        summary = f"转发服务器上登记了 {len(hosts)} 台主机，{online} 台在线；往返 {ms} ms"
        if me and me.get("online"):
            return {"ok": True, "message": f"这台主机在线。{summary}", "hosts": hosts}
        return {"ok": False, "message": f"转发服务器能访问，但这台主机不在线。{summary}", "hosts": hosts}


async def _splice(a_reader, a_writer, b_reader, b_writer):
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

    tasks = [asyncio.create_task(pump(a_reader, b_writer)), asyncio.create_task(pump(b_reader, a_writer))]
    try:
        _, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
