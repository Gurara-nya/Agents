"""Interactive startup and diagnostics for the Windows user-session host."""

import http.client
import json
import os
import shutil
import socket
import subprocess
import time

from .native import executable
from .version import HOST_VERSION


def health(port):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=0.6)
    try:
        connection.request("GET", "/api/v1/health")
        response = connection.getresponse()
        if response.status == 200:
            info = json.loads(response.read(8192))
            if isinstance(info, dict) and info.get("appId") == "agents-host":
                return info
    except (OSError, ValueError, http.client.HTTPException):
        pass
    finally:
        connection.close()
    return None


def startup_check(command, root, port, *, no_tray=False):
    address = f"http://127.0.0.1:{port}"
    pairing = "在 Windows 通知区域打开 AgentsHost，选择「获取配对码」，然后在客户端填写地址和六位码。"
    info = health(port)
    if info:
        if info.get("version") != HOST_VERSION:
            return False, (
                f"{address} 正在运行 AgentsHost {info.get('version', '未知版本')}。"
                f"要使用当前安装的 {HOST_VERSION}，请等任务完成，从原宿主托盘停止服务，再重新启动。"
            )
        return (
            True,
            f"{address} 已有可连接的 AgentsHost {info.get('version', '')}。\n\n{pairing}",
        )
    try:
        with socket.socket() as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            probe.bind(("127.0.0.1", port))
    except OSError:
        return (
            False,
            f"端口 {port} 无法使用。请检查占用此端口的程序，或在安装向导中选择其他端口。",
        )

    args = [*command, "serve", "--data-dir", str(root), "--port", str(port)]
    if no_tray:
        args.append("--no-tray")
    try:
        child = subprocess.Popen(args, creationflags=subprocess.CREATE_NO_WINDOW)
    except OSError as exc:
        return False, f"无法启动宿主程序。\n{exc}"
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        info = health(port)
        if info:
            return (
                True,
                f"AgentsHost {info.get('version', '')} 已就绪。\n\n连接地址  {address}\n\n{pairing}",
            )
        if child.poll() is not None:
            break
        time.sleep(0.2)
    return False, (
        f"宿主尚未就绪。请检查通知区域是否已在其他端口运行同一数据目录的宿主。\n\n"
        f"连接地址  {address}\n诊断日志  {root / 'host.log'}"
    )


def diagnostics(root, port):
    info = health(port)
    lines = [
        f"服务状态  {'可连接 · ' + str(info.get('version', '')) if info else '未就绪'}",
        f"连接地址  http://127.0.0.1:{port}",
        f"数据目录  {root}",
        f"诊断日志  {root / 'host.log'}",
        "",
    ]
    for name, vendor, override in (
        ("Codex CLI", "openai", "AGENTS_CODEX_EXE"),
        ("Antigravity CLI", "google", "AGENTS_AGY_EXE"),
    ):
        try:
            path = executable(vendor)
            if not os.path.isfile(path):
                raise FileNotFoundError(path)
            lines.append(f"{name}  {path}")
        except (OSError, RuntimeError, subprocess.SubprocessError):
            lines.append(f"{name}  未找到，请安装对应 CLI 或设置 {override}。")
    lines.append(f"Git  {shutil.which('git') or '未找到，可按项目需要安装 Git。'}")
    lines.append("\n使用哪个厂商的成员，就先用当前 Windows 账户完成该厂商的登录。")
    return "\n".join(lines)
