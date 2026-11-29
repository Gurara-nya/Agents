"""Windows user-session host and tray entry point."""

import argparse
import asyncio
import ctypes
import json
import logging
import multiprocessing
import os
import subprocess
import sys
import time
import urllib.request
from logging.handlers import RotatingFileHandler
from pathlib import Path

from room_server.http_api import create_default_server
from room_server.version import HOST_VERSION
from room_server.win_process import logon_environment


def executable_args():
    if getattr(sys, "frozen", False):
        return [sys.executable]
    return [sys.executable, str(Path(__file__).resolve())]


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
    import json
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
    choose_startup(Path(os.environ["LOCALAPPDATA"])/"AgentsHost",lambda:ctypes.windll.user32.MessageBoxW(None,"要在每次登录 Windows 时自动启动 AgentsHost 吗？\n\n自动启动后，打开客户端就能直接连上。以后可以在任务栏右下角的 AgentsHost 图标菜单里关闭。","AgentsHost",0x24)==6)
    env = logon_environment()
    for key in ("AGENTS_CODEX_EXE", "AGENTS_AGY_EXE"):
        if key in os.environ:
            env[key] = os.environ[key]
    subprocess.Popen([*executable_args(), "serve"], creationflags=subprocess.CREATE_NO_WINDOW, env=env)
    for _ in range(60):
        try:
            with urllib.request.urlopen("http://127.0.0.1:18820/api/v1/health", timeout=0.5) as response:
                if json.load(response).get("appId") == "agents-host":
                    break
        except (OSError, ValueError):
            pass
        time.sleep(0.2)
    else:
        notify("AgentsHost", "AgentsHost 没有按时启动。\n\n请看看任务栏右下角的 AgentsHost 图标是否已经在运行；也可以从开始菜单打开「AgentsHost → 环境诊断」查看原因。", error=True)
        return
    subprocess.Popen([str(ui)], cwd=base)


def tray(server, loop, done, root):
    import pystray
    from PIL import Image, ImageDraw

    im = Image.new("RGBA", (64, 64), (29, 46, 78, 255))
    d = ImageDraw.Draw(im)
    d.ellipse((11, 11, 53, 53), outline="white", width=5)
    d.ellipse((26, 26, 38, 38), fill="#9ae6ce")

    def pair(*_):
        async def fresh():
            return server.renew_pairing()

        code = asyncio.run_coroutine_threadsafe(fresh(), loop).result(5)
        notify(
            "AgentsHost 配对",
            f"在 Agents 客户端里填写：\n\n主机地址  http://127.0.0.1:{server.port}\n配对码  {code}\n\n"
            "配对码 5 分钟内有效，只能用一次。",
        )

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


async def serve(args):
    root = Path(args.data_dir).resolve()
    root.mkdir(parents=True, exist_ok=True)
    # Kernel byte-range lock is released by Windows even after a crash.
    import msvcrt

    owner = (root / "host.lock").open("a+b")
    owner.seek(0)
    try:
        msvcrt.locking(owner.fileno(), msvcrt.LK_NBLCK, 1)
    except OSError:
        owner.close()
        return 0
    logging.getLogger().addHandler(
        RotatingFileHandler(root / "host.log", maxBytes=2_000_000, backupCount=2, encoding="utf8")
    )
    server = create_default_server(root / "rooms.sqlite3", mirror_dir=root / "exports", port=args.port)
    done = asyncio.Event()
    try:
        await server.start()
    except OSError as e:
        logging.getLogger(__name__).error("无法监听本机端口 %s: %s", args.port, e)
        server.db.close()
        owner.close()
        return 1
    icon = None
    try:
        if not args.no_tray:
            icon = tray(server, asyncio.get_running_loop(), done, root)
        if args.pair_file:
            # Used only with an explicitly supplied private integration-test directory.
            Path(args.pair_file).write_text(f"{server.port} {server.pair_code}", encoding="utf8")
        if sys.stdout and args.no_tray:
            print(f"AgentsHost 127.0.0.1:{server.port}  配对码 {server.pair_code}", flush=True)
        await done.wait()
    finally:
        if icon:
            icon.stop()
        await server.stop()
        server.db.close()
        owner.close()
    return 0


def main():
    multiprocessing.freeze_support()
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "command",
        nargs="?",
        default="serve",
        choices=["serve", "start", "diagnose", "launch", "enable-startup", "disable-startup"],
    )
    parser.add_argument(
        "--data-dir", default=str(Path(os.environ.get("LOCALAPPDATA", Path.home())) / "AgentsHost")
    )
    parser.add_argument("--port", type=int, default=18820)
    parser.add_argument("--no-tray", action="store_true")
    parser.add_argument("--quiet", action="store_true", help="omit startup and diagnostics dialogs")
    parser.add_argument("--pair-file")
    args = parser.parse_args()
    if args.command in ("start", "diagnose"):
        from room_server.host_launcher import diagnostics, startup_check

        if not 1 <= args.port <= 65535:
            parser.error("--port must be between 1 and 65535")
        root = Path(args.data_dir).resolve()
        ok = True
        if args.command == "start":
            ok, message = startup_check(executable_args(), root, args.port, no_tray=args.no_tray)
        else:
            message = diagnostics(root, args.port)
        if not args.quiet:
            notify("AgentsHost · 启动" if args.command == "start" else "AgentsHost · 环境诊断", message, error=not ok)
        elif sys.stdout:
            print(message)
        return 0 if ok else 1
    if args.command == "launch":
        launch()
    elif args.command.endswith("-startup"):
        startup(args.command == "enable-startup")
    else:
        if getattr(sys, "frozen", False):
            from room_server.native import use_windows_logon_environment

            use_windows_logon_environment()
        return asyncio.run(serve(args))


if __name__ == "__main__":
    raise SystemExit(main())
