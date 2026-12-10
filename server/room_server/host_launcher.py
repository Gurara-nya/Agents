"""Interactive Windows startup and local host diagnostics."""

import http.client
import json
import os
import shutil
import socket
import subprocess
import time

from .native import executable
from .settings_page import KEY_HEADER, PREFIX, read_page_file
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


def query_settings(page, *, renew_pair=False):
    """Contact the loopback admin endpoint for the specific published data directory."""
    port, key = page
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        method, action = ("POST", "pair") if renew_pair else ("GET", "state")
        connection.request(method, f"{PREFIX}/api/{action}", headers={KEY_HEADER: key})
        response = connection.getresponse()
        if response.status == 200:
            data = json.loads(response.read(8 * 1024 * 1024))
            if isinstance(data, dict):
                return data
    except (OSError, ValueError, http.client.HTTPException):
        pass
    finally:
        connection.close()
    return None


def startup_check(command, root, port, *, no_tray=False, env=None):
    address = f"http://127.0.0.1:{port}"
    pairing = (
        "接下来：\n"
        f"1. 打开 Agents 客户端，主机地址填 {address}\n"
        "2. 右键任务栏右下角的 AgentsHost 图标，选「获取配对码」\n"
        "3. 把 6 位配对码填进客户端（5 分钟内有效）"
    )
    info = health(port)
    if info:
        if info.get("version") != HOST_VERSION:
            return False, (
                f"这台电脑上已经有一个 AgentsHost {info.get('version', '（版本未知）')} 在 {address} 运行。\n\n"
                f"要换成刚安装的 {HOST_VERSION}：等成员的回复结束，右键任务栏右下角的 AgentsHost 图标，"
                "选「停止主机」，然后再启动一次。"
            )
        return (
            True,
            f"AgentsHost {info.get('version', '')} 已经在运行，可以连接。\n\n{pairing}",
        )
    try:
        with socket.socket() as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            probe.bind(("127.0.0.1", port))
    except OSError:
        return (
            False,
            f"端口 {port} 已被其他程序占用。\n\n可以关掉占用它的程序；或者重新打开安装包，换一个端口（例如 {port + 1}），"
            "客户端里的主机地址也要改成同一个端口。",
        )

    args = [*command, "serve", "--data-dir", str(root), "--port", str(port)]
    if no_tray:
        args.append("--no-tray")
    try:
        child = subprocess.Popen(args, creationflags=subprocess.CREATE_NO_WINDOW, env=env)
    except OSError as exc:
        return False, f"AgentsHost 没能启动：{exc}\n\n可以从开始菜单打开「AgentsHost → 环境诊断」查看原因。"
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
        "AgentsHost 启动超时。常见原因是另一个 AgentsHost 已经在用同一个数据目录"
        "（看看任务栏右下角有没有它的图标）。\n\n"
        f"连接地址  {address}\n诊断日志  {root / 'host.log'}"
    )


def diagnostics(root, port):
    state = None
    if os.name == "nt":
        info = health(port)
        stopped = "没有运行（可从开始菜单启动 AgentsHost）"
    else:
        found = read_page_file(root)
        if found:
            port = found[0]
            state = query_settings(found)
        info = state.get("host") if state else None
        stopped = "没有运行（可使用 systemctl --user start agents-host）"
    lines = [
        f"主机状态  {'正在运行，可以连接 · ' + str(info.get('version', '')) if info else stopped}",
        f"连接地址  http://127.0.0.1:{port}",
        f"数据目录  {root}",
        f"诊断日志  {root / 'host.log'}",
        "",
    ]
    if state and state.get("relay"):
        lines.insert(3, f"转发状态  {state['relay']['status']['state']}")
    for name, vendor, override in (
        ("Codex CLI", "openai", "AGENTS_CODEX_EXE"),
        ("Antigravity CLI", "google", "AGENTS_AGY_EXE"),
        ("DeepSeek Harness", "deepseek", "AGENTS_DSH_EXE"),
    ):
        try:
            path = executable(vendor)
            if not os.path.isfile(path):
                raise FileNotFoundError(path)
            lines.append(f"{name}  {path}")
        except (OSError, RuntimeError, subprocess.SubprocessError):
            lines.append(f"{name}  未找到。要让这类成员回答，请先安装并登录它（或设置环境变量 {override} 指向它）。")
    lines.append(f"Git  {shutil.which('git') or '未找到。项目要用 Git 时再安装即可。'}")
    lines.append("\n提示：用哪家的 AI 成员，就先在这台电脑上用运行主机的账户登录那家的工具。")
    if os.name != "nt":
        lines.append("配对码请运行 agents-host pair；远程访问和设备管理请运行 agents-host settings。")
    return "\n".join(lines)
