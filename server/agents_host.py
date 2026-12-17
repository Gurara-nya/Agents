"""User-session host with Windows tray and headless command-line entry points."""

import argparse
import asyncio
import ctypes
import errno
import json
import logging
import multiprocessing
import os
import signal
import subprocess
import sys
import time
import webbrowser
from contextlib import ExitStack
from logging.handlers import RotatingFileHandler
from pathlib import Path

from room_server.host_launcher import health, query_settings, startup_check
from room_server.http_api import create_default_server
from room_server.settings_page import PAGE_FILE, PREFIX, read_page_file, write_private_text
from room_server.version import HOST_VERSION
from room_server.win_process import logon_environment


def executable_args():
    if getattr(sys, "frozen", False):
        return [sys.executable]
    return [sys.executable, str(Path(__file__).resolve())]


def default_data_dir():
    if os.name == "nt":
        return Path(os.environ.get("LOCALAPPDATA", Path.home())) / "AgentsHost"
    xdg = Path(os.environ.get("XDG_DATA_HOME", ""))
    return (xdg if xdg.is_absolute() else Path.home() / ".local" / "share") / "agents-host"


def startup(enable):
    import winreg

    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Run") as key:
        if enable:
            winreg.SetValueEx(
                key, "AgentsHost", 0, winreg.REG_SZ, subprocess.list2cmdline([*executable_args(), "serve"])
            )
        else:
            try:
                winreg.DeleteValue(key, "AgentsHost")
            except FileNotFoundError:
                pass


def startup_enabled():
    import winreg
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER,r"Software\Microsoft\Windows\CurrentVersion\Run") as key:
            actual=winreg.QueryValueEx(key,"AgentsHost")[0]
    except FileNotFoundError:return False
    return actual==subprocess.list2cmdline([*executable_args(),"serve"])

def choose_startup(root,ask,configure=startup):
    pref=Path(root)/"startup-choice.json"
    if pref.is_file():return json.loads(pref.read_text(encoding="utf8"))["enabled"]
    choice=bool(ask())
    configure(choice)
    pref.parent.mkdir(parents=True,exist_ok=True)
    staged=pref.with_suffix(".tmp");staged.write_text(json.dumps({"enabled":choice}),encoding="utf8");os.replace(staged,pref)
    return choice

def notify(title, text, *, error=False):
    ctypes.windll.user32.MessageBoxW(None, text, title, 0x10 if error else 0x40)


def launch():
    base = Path(sys.executable).resolve().parent.parent
    ui = base / "agents_client.exe"
    if not ui.is_file():
        raise FileNotFoundError(f"未找到 Windows 前端 {ui}")
    root = Path(os.environ["LOCALAPPDATA"]) / "AgentsHost"
    choose_startup(root, lambda: ctypes.windll.user32.MessageBoxW(
        None, "要在每次登录 Windows 时自动启动 AgentsHost 吗？\n\n自动启动后，打开客户端就能直接连上。"
        "以后可以在任务栏右下角的 AgentsHost 图标菜单里关闭。", "AgentsHost", 0x24
    ) == 6)
    if not health(18820):
        env = logon_environment()
        for key in ("AGENTS_CODEX_EXE", "AGENTS_AGY_EXE", "AGENTS_DSH_EXE", "DSH_HOME"):
            if key in os.environ:
                env[key] = os.environ[key]
        ok, message = startup_check(executable_args(), root, 18820, env=env)
        if not ok:
            notify("AgentsHost", message, error=True)
            return
    subprocess.Popen([str(ui)], cwd=base)


def tray(server, loop, done, root, pairing):
    import pystray
    from importlib.resources import files
    from PIL import Image

    with files("room_server").joinpath("agents.png").open("rb") as stream:
        with Image.open(stream) as source:
            im = source.convert("RGBA")

    def refresh_pairing():
        if not done.is_set():
            server.renew_pairing()
            pairing.show(server)

    def pair(*_):
        loop.call_soon_threadsafe(refresh_pairing)

    def settings(*_):
        webbrowser.open(server.settings_page.url())

    def updates(*_):
        webbrowser.open(server.settings_page.url(check_updates=True))

    def stop(*_):
        loop.call_soon_threadsafe(done.set)

    def open_ui(*_):
        ui = Path(sys.executable).resolve().parent.parent / "agents_client.exe"
        if ui.is_file():
            subprocess.Popen([str(ui)], cwd=ui.parent)

    paired_ui = (Path(sys.executable).resolve().parent.parent / "agents_client.exe").is_file()
    default_home = (Path(os.environ.get("LOCALAPPDATA", Path.home())) / "AgentsHost").resolve()
    items = [pystray.MenuItem("打开 Agents", open_ui, default=True)] if paired_ui else []
    items += [
        pystray.MenuItem("获取配对码", pair, default=not paired_ui),
        pystray.MenuItem("主机设置（远程访问、设备）…", settings),
        pystray.MenuItem("检查主机更新…", updates),
        pystray.MenuItem("查看运行日志", lambda *_: os.startfile(root / "host.log")),
    ]
    if paired_ui and server.port == 18820 and root == default_home:
        items += [
            pystray.MenuItem("登录 Windows 时自动启动", lambda *_: startup(True),checked=lambda _:startup_enabled()),
            pystray.MenuItem("不再自动启动", lambda *_: startup(False)),
        ]
    items.append(pystray.MenuItem("停止主机", stop))
    icon = pystray.Icon(
        "AgentsHost-" + str(server.port), im, f"AgentsHost {HOST_VERSION} · {server.port}", menu=pystray.Menu(*items)
    )
    icon.run_detached()
    return icon


def open_settings(root, port, *, opener=webbrowser.open, start=None, wait=10.0):
    """Open the running host's settings page, starting the host first when needed."""
    found = read_page_file(root)
    if found and not health(found[0]):
        (root / PAGE_FILE).unlink(missing_ok=True)
        found = None
    if not found:
        ok, message = (start or (lambda: startup_check(executable_args(), root, port)))()
        if not ok:
            return False, message
        deadline = time.monotonic() + wait
        while (found := read_page_file(root)) is None and time.monotonic() < deadline:
            time.sleep(0.2)
        if not found:
            return False, "主机已经启动，但设置页还没准备好。稍后右键任务栏的 AgentsHost 图标，选「主机设置」。"
    opener(f"http://127.0.0.1:{found[0]}/host-settings#key={found[1]}")
    return True, ""


def running_host_command(command, root):
    found = read_page_file(root)
    if not found:
        return False, f"未找到正在运行的 AgentsHost。数据目录  {root}"
    port, key = found
    data = query_settings(found, renew_pair=command == "pair")
    if data:
        if command == "settings" and data.get("host", {}).get("port") == port:
            return True, f"http://127.0.0.1:{port}{PREFIX}#key={key}"
        code = data.get("code")
        if command == "pair" and isinstance(code, str) and code.isascii() and code.isdigit() and len(code) == 6:
            return True, code
    return False, f"无法验证此数据目录对应的主机。数据目录  {root}"


def check_update_command(root, *, download=False):
    from room_server.file_store import ApiError
    from room_server.host_updates import check_host_updates, download_host_update

    settings = {}
    try:
        saved = json.loads((root / "relay" / "settings.json").read_text(encoding="utf8"))
        if not isinstance(saved, dict):
            raise ValueError("invalid relay settings")
        settings = {key: saved[key] for key in ("enabled", "server", "port", "fingerprint") if key in saved}
    except FileNotFoundError:
        pass
    except (OSError, ValueError):
        return False, "读取本机转发设置失败，请在主机设置中检查更新来源。"
    try:
        info = asyncio.run(check_host_updates(settings))
    except ApiError as exc:
        return False, str(exc)
    source = "转发服务器" if info["source"] == "relay" else "GitHub"
    lines = [f"当前主机 {info['currentVersion']}，{source} 提供的主机版本为 {info['latestVersion']}。"]
    if info["status"] == "available":
        lines.append(f"可更新，安装包为 {info['packageName']}。")
        if download:
            try:
                saved = asyncio.run(download_host_update(info, settings, Path.cwd()))
            except ApiError as exc:
                return False, str(exc)
            lines.append(f"已下载并校验  {saved}")
        else:
            command = "AgentsHost.exe" if os.name == "nt" else "agents-host"
            lines.append(f"下载到当前目录  {command} check-update --download")
    else:
        lines.append("当前来源没有更高版本。")
    if info.get("sourceNote"):
        lines.append(info["sourceNote"])
    return True, "\n".join(lines)


def lock_host(owner):
    """Keep the lock file in place; the kernel releases ownership when the descriptor closes."""
    try:
        if os.name == "nt":
            import msvcrt

            owner.seek(0)
            msvcrt.locking(owner.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl

            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        if exc.errno in (errno.EACCES, errno.EAGAIN):
            return False
        raise
    return True


async def serve(args):
    root = Path(args.data_dir).resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if os.name != "nt" and (root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077):
        print(f"AgentsHost 需要当前用户专用的数据目录（权限 0700）：{root}", file=sys.stderr)
        return 1
    with ExitStack() as resources:
        owner = resources.enter_context((root / "host.lock").open("a+b"))
        if not lock_host(owner):
            if os.name == "nt":
                return 0
            print(f"AgentsHost 已在使用数据目录 {root}", file=sys.stderr)
            return 1
        log = RotatingFileHandler(root / "host.log", maxBytes=2_000_000, backupCount=2, encoding="utf8")
        logger = logging.getLogger()
        logger.addHandler(log)
        resources.callback(log.close)
        resources.callback(logger.removeHandler, log)
        return await run_host(args, root)


async def run_host(args, root):
    server = create_default_server(root / "rooms.sqlite3", mirror_dir=root / "exports", port=args.port)
    if os.name == "nt" and server.relay is not None and root == default_data_dir().resolve():
        # Relay server, key and display name chosen in the installer wizard (per-user registry). Only the
        # user's real host uses them: instances with their own --data-dir never join the user's relay.
        from room_server import installer_config

        try:
            server.relay.apply_installer(installer_config.read())
        except OSError as e:
            logging.getLogger(__name__).warning("Could not read installer relay settings: %s", e)
        server.relay.persist = installer_config.write
    done = asyncio.Event()
    loop = asyncio.get_running_loop()
    icon = None
    pairing = None
    try:
        if os.name != "nt":
            loop.add_signal_handler(signal.SIGTERM, done.set)
        try:
            await server.start()
        except OSError as exc:
            logging.getLogger(__name__).error("无法启动本机主机，端口 %s: %s", args.port, exc)
            if os.name != "nt":
                print(f"AgentsHost 启动失败：{exc}", file=sys.stderr)
            return 1
        if os.name == "nt" and not args.no_tray:
            from room_server.pairing_window import PairingWindow

            pairing = PairingWindow()
            icon = tray(server, loop, done, root, pairing)
        if args.pair_file:
            write_private_text(Path(args.pair_file), f"{server.port} {server.pair_code}")
        if sys.stdout and args.no_tray:
            notice = f"AgentsHost 127.0.0.1:{server.port}"
            if os.name == "nt":
                notice += f"  配对码 {server.pair_code}"
            print(notice, flush=True)
        await done.wait()
    finally:
        try:
            if pairing:
                pairing.close()
            if icon:
                icon.stop()
            await server.stop()
        finally:
            server.db.close()
            if os.name != "nt":
                loop.remove_signal_handler(signal.SIGTERM)
    return 0


def main():
    multiprocessing.freeze_support()
    parser = argparse.ArgumentParser()
    commands = ["serve", "diagnose", "settings", "pair", "check-update"]
    if os.name == "nt":
        commands += ["start", "launch", "enable-startup", "disable-startup"]
    parser.add_argument(
        "command",
        nargs="?",
        default="serve",
        choices=commands,
    )
    parser.add_argument(
        "--data-dir", default=str(default_data_dir())
    )
    parser.add_argument("--port", type=int, default=18820)
    parser.add_argument("--no-tray", action="store_true")
    parser.add_argument("--quiet", action="store_true", help="omit startup and diagnostics dialogs")
    parser.add_argument("--pair-file")
    parser.add_argument("--download", action="store_true", help="check-update 时下载并校验新版本安装包")
    args = parser.parse_args()
    if args.download and args.command != "check-update":
        parser.error("--download 只能与 check-update 一起使用")
    root = Path(args.data_dir).resolve()
    if args.command == "check-update":
        ok, message = check_update_command(root, download=args.download)
        if sys.stdout:
            print(message, file=sys.stdout if ok else sys.stderr)
        elif os.name == "nt" and not args.quiet:
            notify("AgentsHost · 检查更新", message, error=not ok)
        return 0 if ok else 1
    if args.command == "pair" or (args.command == "settings" and os.name != "nt"):
        ok, message = running_host_command(args.command, root)
        if sys.stdout:
            print(message, file=sys.stdout if ok else sys.stderr)
        elif os.name == "nt":
            notify("AgentsHost", message, error=not ok)
        return 0 if ok else 1
    if args.command in ("start", "diagnose"):
        from room_server.host_launcher import diagnostics

        if not 1 <= args.port <= 65535:
            parser.error("--port must be between 1 and 65535")
        ok = True
        if args.command == "start":
            ok, message = startup_check(executable_args(), root, args.port, no_tray=args.no_tray)
        else:
            message = diagnostics(root, args.port)
        if os.name == "nt" and not args.quiet:
            notify("AgentsHost · 启动" if args.command == "start" else "AgentsHost · 环境诊断", message, error=not ok)
        elif sys.stdout:
            print(message)
        return 0 if ok else 1
    if args.command == "settings":
        ok, message = open_settings(Path(args.data_dir).resolve(), args.port)
        if not ok:
            if not args.quiet:
                notify("AgentsHost · 主机设置", message, error=True)
            elif sys.stdout:
                print(message)
        return 0 if ok else 1
    if args.command == "launch":
        launch()
    elif args.command.endswith("-startup"):
        startup(args.command == "enable-startup")
    else:
        if os.name == "nt" and getattr(sys, "frozen", False):
            from room_server.native import use_windows_logon_environment

            use_windows_logon_environment()
        return asyncio.run(serve(args))


if __name__ == "__main__":
    raise SystemExit(main())
