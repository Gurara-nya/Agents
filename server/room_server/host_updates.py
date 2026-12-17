"""On-demand AgentsHost version discovery from a pinned relay or official releases."""

import asyncio
import hashlib
import json
import platform
import re
import tempfile
from itertools import count
from pathlib import Path
from urllib.request import getproxies, proxy_bypass

import aiohttp
from yarl import URL

from .file_store import ApiError
from .relay_link import normalize_server
from .version import HOST_VERSION

REPOSITORY = "Gurara-nya/Agents"
RELEASES = f"https://github.com/{REPOSITORY}/releases"
GITHUB_API = f"https://api.github.com/repos/{REPOSITORY}/releases"
NUMBER = r"(?:0|[1-9][0-9]{0,8})"
VERSION = rf"{NUMBER}\.{NUMBER}\.{NUMBER}"
TARGETS = {
    "Windows": ("windows", rf"agents-host-({VERSION})-windows-x64\.msi"),
    "Linux": ("linux", rf"agents-host_({VERSION})_amd64\.deb"),
}
PAGE_SIZE = 30
JSON_LIMIT = 4 * 1024 * 1024


def _version_key(version):
    return tuple(map(int, version.split(".")))


def _invalid(source):
    return ApiError(502, "update_manifest_invalid", f"{source} 返回的更新清单无效。")


async def _read_json(session, url, *, source, pin=None, missing_ok=False):
    # Consult the system's HTTPS proxy for GitHub only. trust_env would also load
    # origin credentials from .netrc; both update catalogs are public.
    proxy = None
    if source == "GitHub" and not proxy_bypass("api.github.com"):
        proxy = getproxies().get("https")
    async with session.get(url, ssl=pin or True, allow_redirects=False, proxy=proxy) as response:
        if missing_ok and response.status == 404:
            return None
        if response.status != 200:
            raise ApiError(502, "update_source_unavailable", f"{source} 检查更新失败（HTTP {response.status}）。")
        data = bytearray()
        async for chunk in response.content.iter_chunked(65536):
            if len(data) + len(chunk) > JSON_LIMIT:
                raise _invalid(source)
            data.extend(chunk)
        try:
            return json.loads(data)
        except (ValueError, UnicodeError, RecursionError) as exc:
            raise _invalid(source) from exc


def _relay_package(manifest, system, pattern):
    if (not isinstance(manifest, dict) or manifest.get("product") != "agents"
            or not isinstance(manifest.get("files"), list)):
        raise _invalid("转发服务器")
    candidates = []
    for item in manifest["files"]:
        if not isinstance(item, dict) or item.get("platform") != system:
            continue
        name = item.get("name")
        match = re.fullmatch(pattern, name) if isinstance(name, str) else None
        if match:
            candidates.append((match[1], item))
    if not candidates:
        return None
    version, asset = max(candidates, key=lambda pair: _version_key(pair[0]))
    name = asset["name"]
    if (
        asset.get("url") != "files/" + name
        or type(asset.get("size")) is not int or asset["size"] <= 0
        or not isinstance(asset.get("sha256"), str) or not re.fullmatch(r"[0-9a-fA-F]{64}", asset["sha256"])
    ):
        raise _invalid("转发服务器")
    # Older relays classify all .deb files as "deb". The filename and platform
    # identify the backend independently of kind or the client manifest version.
    return version, name, asset["size"], asset["sha256"].lower()


async def _github_package(session, pattern):
    newest = None
    for page in count(1):
        releases = await _read_json(session, f"{GITHUB_API}?per_page={PAGE_SIZE}&page={page}", source="GitHub")
        if not isinstance(releases, list):
            raise _invalid("GitHub")
        for item in releases:
            if not isinstance(item, dict):
                raise _invalid("GitHub")
            if item.get("draft") is not False or item.get("prerelease") is not False:
                continue
            tag = item.get("tag_name")
            match = re.fullmatch(rf"host-v({VERSION})", tag) if isinstance(tag, str) else None
            if match and (newest is None or _version_key(match[1]) > _version_key(newest[0])):
                newest = (match[1], item)
        if len(releases) < PAGE_SIZE:
            break
    if newest:
        version, item = newest
        if not isinstance(item.get("assets"), list):
            raise _invalid("GitHub")
        for asset in item["assets"]:
            if not isinstance(asset, dict) or asset.get("state") != "uploaded":
                continue
            name = asset.get("name")
            match = re.fullmatch(pattern, name) if isinstance(name, str) else None
            if match and match[1] == version:
                digest = asset.get("digest")
                sha256 = digest.removeprefix("sha256:") if isinstance(digest, str) else ""
                return version, name, asset.get("size"), sha256
    raise ApiError(404, "update_package_missing", "GitHub 尚未发布适用于本机的稳定版 AgentsHost 安装包。")


async def check_host_updates(relay_cfg=None):
    """Check the running platform; never acquire a relay pin or fetch an installer."""
    target = TARGETS.get(platform.system())
    if not target or platform.machine().lower() not in ("amd64", "x86_64"):
        raise ApiError(422, "update_platform_unsupported", "主机更新目前提供 Windows x64 和 Ubuntu amd64 安装包。")
    system, pattern = target
    cfg = relay_cfg or {}
    package = None
    note = None
    source = "github"
    try:
        async with asyncio.timeout(20), aiohttp.ClientSession(
            timeout=aiohttp.ClientTimeout(total=12), cookie_jar=aiohttp.DummyCookieJar(),
            headers={"User-Agent": f"AgentsHost/{HOST_VERSION}", "Accept-Encoding": "identity"},
            auto_decompress=False,
        ) as session:
            if cfg.get("enabled") and cfg.get("server") and cfg.get("fingerprint"):
                source = "relay"
                try:
                    pin = aiohttp.Fingerprint(bytes.fromhex(cfg["fingerprint"].replace(":", "")))
                    host = normalize_server(cfg["server"])
                    port = cfg["port"]
                    if not host or type(port) is not int or not 1 <= port <= 65535:
                        raise ValueError("invalid relay address")
                    url = URL.build(scheme="https", host=host, port=port, path="/updates/v1/latest.json")
                except (AttributeError, KeyError, TypeError, ValueError) as exc:
                    raise ApiError(400, "invalid_relay_settings", "请核对转发服务器的地址、端口和证书指纹。") from exc
                manifest = await _read_json(session, url, source="转发服务器", pin=pin, missing_ok=True)
                if manifest is not None:
                    package = _relay_package(manifest, system, pattern)
                if not package:
                    note = "转发服务器尚未发布适用于本机的主机安装包，已查询 GitHub。"
            if not package:
                source = "github"
                package = await _github_package(session, pattern)
    except aiohttp.ServerFingerprintMismatch as exc:
        raise ApiError(502, "update_certificate_mismatch", "转发服务器的证书指纹与已保存的指纹不一致，请核对证书。") from exc
    except TimeoutError as exc:
        label = "GitHub" if source == "github" else "转发服务器"
        raise ApiError(504, "update_check_timeout", f"{label} 检查更新超时，请稍后再试。") from exc
    except (aiohttp.ClientError, OSError) as exc:
        label = "GitHub" if source == "github" else "转发服务器"
        raise ApiError(502, "update_source_unavailable", f"连接{label}失败，请检查网络后重试。") from exc
    version, name, size, sha256 = package
    result = {
        "currentVersion": HOST_VERSION,
        "latestVersion": version,
        "status": "available" if _version_key(version) > _version_key(HOST_VERSION) else "upToDate",
        "source": source,
        "packageName": name,
        "size": size,
        "sha256": sha256,
        # A private relay can publish a version before an official GitHub tag exists.
        "releaseUrl": f"{RELEASES}/tag/host-v{version}" if source == "github" else RELEASES,
    }
    if source == "github":
        result["downloadUrl"] = f"{RELEASES}/download/host-v{version}/{name}"
    if note:
        result["sourceNote"] = note
    return result


async def download_host_update(info, relay_cfg, directory):
    """Save only the exact platform package from a server-side catalog check."""
    name = info["packageName"]
    size, sha256 = info["size"], info["sha256"]
    if (type(size) is not int or not 0 < size <= 512 * 1024 * 1024
            or not re.fullmatch(r"[a-f0-9]{64}", sha256)):
        raise ApiError(502, "invalid_checksum", "缺少安装包大小或 SHA-256 校验信息，请重新检查更新。")
    relay = info["source"] == "relay"
    proxy = None
    if relay:
        url = URL.build(scheme="https", host=normalize_server(relay_cfg["server"]), port=relay_cfg["port"],
                        path="/updates/v1/files/" + name)
        pin = aiohttp.Fingerprint(bytes.fromhex(relay_cfg["fingerprint"].replace(":", "")))
    else:
        url = URL(info["downloadUrl"])
        pin = True
        if not proxy_bypass("github.com"):
            proxy = getproxies().get("https")

    directory = Path(directory)
    pending = None
    try:
        directory.mkdir(parents=True, exist_ok=True)
        timeout = aiohttp.ClientTimeout(total=600, connect=20, sock_read=60)
        async with aiohttp.ClientSession(timeout=timeout, cookie_jar=aiohttp.DummyCookieJar(),
                                         auto_decompress=False, headers={"Accept-Encoding": "identity"}) as session:
            async with session.get(url, ssl=pin, proxy=proxy, allow_redirects=not relay) as response:
                if response.status != 200 or response.url.scheme != "https":
                    raise ApiError(502, "update_download_failed", f"下载主机安装包失败（HTTP {response.status}）。")
                digest = hashlib.sha256()
                with tempfile.NamedTemporaryFile(dir=directory, suffix=".part", delete=False) as output:
                    pending = Path(output.name)
                    async for chunk in response.content.iter_chunked(256 * 1024):
                        if output.tell() + len(chunk) > size:
                            raise _invalid("转发服务器" if relay else "GitHub")
                        digest.update(chunk)
                        output.write(chunk)
                    if output.tell() != size or digest.hexdigest() != sha256:
                        raise ApiError(502, "update_integrity", "安装包大小或 SHA-256 校验失败，请重新下载。")
        return pending.replace(directory / name)
    except aiohttp.ServerFingerprintMismatch as exc:
        raise ApiError(502, "update_certificate_mismatch", "转发服务器证书指纹与保存的指纹不一致。") from exc
    except (aiohttp.ClientError, OSError) as exc:
        raise ApiError(502, "update_download_failed", "下载失败，请检查网络连接和保存目录。") from exc
    finally:
        if pending is not None:
            pending.unlink(missing_ok=True)
