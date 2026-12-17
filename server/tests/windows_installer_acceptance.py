"""Exercise the shipped MSI in disposable paths under a Windows account without an installed MSI."""

import argparse
import ctypes
import json
import os
import socket
import subprocess
import tempfile
import time
import urllib.request
import winreg
from contextlib import contextmanager
from pathlib import Path

from installer.build_msi import RUN_KEY, SETTINGS_KEY, UPGRADE_CODE, build, guid
from room_server.version import HOST_VERSION
from room_server.win_process import OwnedJob


def products(upgrade_code=UPGRADE_CODE):
    installed = set()
    buffer = ctypes.create_unicode_buffer(39)
    while True:
        code = ctypes.windll.msi.MsiEnumRelatedProductsW(upgrade_code, 0, len(installed), buffer)
        if code == 259:  # ERROR_NO_MORE_ITEMS
            return installed
        if code:
            raise ctypes.WinError(code)
        installed.add(buffer.value)


def registry(key, name):
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, key) as handle:
            return winreg.QueryValueEx(handle, name)[0]
    except FileNotFoundError:
        return None


def check_wizard(package):
    import msilib

    # An invalid tab order causes MSI error 2810 only when a user opens the GUI.
    db = msilib.OpenDatabase(str(package), msilib.MSIDBOPEN_READONLY)
    try:
        order = {}
        view = db.OpenView("SELECT `Dialog_`, `Control`, `Control_Next` FROM `Control`")
        view.Execute(None)
        while row := view.Fetch():
            dialog, name, after = (row.GetString(i) for i in range(1, 4))
            if after:
                order.setdefault(dialog, {})[name] = after
        view.Close()
        for dialog, controls in order.items():
            first = next(iter(controls))
            seen = set()
            current = first
            while current not in seen:
                seen.add(current)
                current = controls[current]
            assert current == first and len(seen) == len(controls), f"Invalid tab order in {dialog}"
    finally:
        db.Close()


def api(port, endpoint, *, body=None, token=None):
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/api/v1/{endpoint}",
        data=json.dumps(body).encode() if body is not None else None,
    )
    req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=3) as response:
        return json.load(response)


@contextmanager
def serve(exe, data, port, env):
    receipt = data.parent / "test-pair"
    receipt.unlink(missing_ok=True)
    proc = subprocess.Popen(
        [exe, "serve", "--data-dir", data, "--port", str(port), "--no-tray", "--pair-file", receipt], env=env
    )
    try:
        for _ in range(150):
            if proc.poll() is not None:
                raise RuntimeError(f"Host exited before pairing: {proc.returncode}")
            if receipt.exists() and len(receipt.read_text().split()) == 2:
                yield receipt.read_text().split()[1]
                return
            time.sleep(0.1)
        raise TimeoutError("The installed host did not become ready")
    finally:
        proc.terminate()
        proc.wait(timeout=10)


def validate(package, work):
    if products() or registry(SETTINGS_KEY, "Port") or registry(RUN_KEY, "AgentsHostBackend"):
        raise SystemExit("Use a Windows account without an existing AgentsHost MSI installation.")
    check_wizard(package)
    app = work / "程序 Files"
    menu = work / "临时 Start Menu"
    data = work / "User Data" / "AgentsHost"
    env = dict(
        os.environ,
        LOCALAPPDATA=str(data.parent),
        AGENTS_NATIVE_PROJECTS="0",
        PATH=str(Path(os.environ["SystemRoot"]) / "System32"),
    )
    exe = app / "AgentsHost.exe"
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    folder = work / "older"
    folder.mkdir()
    (folder / "AgentsHost.exe").write_bytes(b"installer upgrade fixture")
    (folder / "QUICKSTART.txt").write_text("old guide")
    (folder / "obsolete.txt").write_text("old MSI only")
    older = work / "old.msi"
    build(folder, older, "0.0.1")

    def install(step, action, target, *args, expected=0):
        logfile = work / (step + ".log")
        command = subprocess.list2cmdline(["msiexec", action, target, "/qn", "/norestart", "/l*v", logfile])
        # Windows Installer requires the quotes around the value of a directory property.
        command += f' INSTALLFOLDER="{app}" HOSTMENU="{menu}" ' + " ".join(args)
        result = subprocess.run(command, timeout=150, check=False)
        if result.returncode != expected:
            raw = logfile.read_bytes() if logfile.exists() else b""
            log = raw.decode("utf-16" if raw.startswith(b"\xff\xfe") else "mbcs", errors="replace")
            pos = log.find("Return value 3")
            print(log[max(0, pos - 2500) : pos + 80] if pos >= 0 else log[-3000:])
            raise AssertionError(f"{step}: expected {expected}, got {result.returncode}")

    def check_login():
        assert registry(RUN_KEY, "AgentsHostBackend") == f'"{exe}" serve --port {port}'

    try:
        install("invalid-port", "/i", package, "HOSTPORT=70000", expected=1603)
        install("old", "/i", older, f"HOSTPORT={port}", "AUTOSTART=1")
        check_login()
        install("upgrade", "/i", package)
        assert products() == {guid("product/" + HOST_VERSION)}
        assert not (app / "obsolete.txt").exists()
        assert registry(SETTINGS_KEY, "Port") == str(port)
        check_login()
        assert {p.stem for p in menu.glob("*.lnk")} == {"启动 AgentsHost", "主机设置", "环境诊断", "使用指南"}
        print("Upgrade, saved settings and shortcuts passed.", flush=True)

        cold = subprocess.Popen([exe, "start", "--port", str(port), "--no-tray", "--quiet"], env=env)
        job = OwnedJob(cold.pid)
        try:
            assert cold.wait(timeout=30) == 0
            assert api(port, "health")["version"] == HOST_VERSION
            subprocess.run([exe, "start", "--port", str(port), "--quiet"], env=env, check=True, timeout=12)
        finally:
            job.close()
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            with socket.socket() as probe:
                if probe.connect_ex(("127.0.0.1", port)):
                    break
            time.sleep(0.1)
        with socket.socket() as other:
            other.bind(("127.0.0.1", 0))
            other.listen()
            rc = subprocess.run(
                [exe, "start", "--port", str(other.getsockname()[1]), "--quiet"],
                env=env,
                timeout=12,
                check=False,
            ).returncode
            assert rc == 1
        with serve(exe, data, port, env) as code:
            token = api(port, "pair", body={"code": code, "deviceName": "installer acceptance"})[
                "deviceToken"
            ]
            assert "features" in api(port, "capabilities", token=token)
        print("Cold start, duplicate start, occupied port and device pairing passed.", flush=True)

        (app / "QUICKSTART.txt").unlink()
        install("repair", "/i", package, "AUTOSTART=0")
        assert (app / "QUICKSTART.txt").is_file() and registry(RUN_KEY, "AgentsHostBackend") is None
        install("downgrade", "/i", older, expected=1603)
        install("uninstall", "/x", package)
        assert not exe.exists() and not list(menu.glob("*.lnk"))
        assert registry(SETTINGS_KEY, "Port") is None and (data / "rooms.sqlite3").is_file()
        install("reinstall", "/i", package, f"HOSTPORT={port}")
        with serve(exe, data, port, env):
            assert "features" in api(port, "capabilities", token=token)
        print("Repair, downgrade protection, uninstall and paired-device recovery passed.", flush=True)
    finally:
        for version, target in ((HOST_VERSION, package), ("0.0.1", older)):
            if guid("product/" + version) in products():
                install("cleanup-" + version, "/x", target)


if __name__ == "__main__":
    cli = argparse.ArgumentParser()
    cli.add_argument("package", type=Path)
    with tempfile.TemporaryDirectory(prefix="Agents-MSI-QA-") as tmp:
        validate(cli.parse_args().package.resolve(strict=True), Path(tmp))
