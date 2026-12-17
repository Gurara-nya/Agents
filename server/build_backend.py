"""Create the Windows backend release and a small handoff kit without invoking Flutter."""

from __future__ import annotations

import argparse
import hashlib
import importlib.metadata as md
import os
import shutil
import subprocess
import sys
import sysconfig
import tempfile
import zipfile
from pathlib import Path

import tomllib
from export_api import export
from packaging.requirements import Requirement

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
VERSION = tomllib.loads((HERE / "pyproject.toml").read_text(encoding="utf8"))["project"]["version"]
DOCS = ("DEEPSEEK_HARNESS.md", "MEMBER_CALLS.md", "MANUAL_SEAT.md", "AGENT_PAGE.md", "ORCHESTRATOR_HANDOFF.md", "RELIABILITY.md", "COLLABORATION.md", "IMPROVEMENT_VALIDATION.md", "FLOW_AND_PROCESS.md", "AUTOCOMPLETE.md", "TIMELINE_API.md", "DESKTOP_AND_AGENTS.md", "MEMBERS_AND_PROCESS.md", "FRONTEND_HANDOFF.md", "openapi.json", "agents-client.mjs", "smoke.py")


def host_command(work):
    platform_args = (
        ["--windowed", "--icon", str(ROOT / "client/windows/runner/resources/app_icon.ico"),
         "--hidden-import", "pystray._win32"]
        if os.name == "nt" else ["--console", "--exclude-module", "pystray"]
    )
    return [
        sys.executable,
        "-m",
        "PyInstaller",
        "--noconfirm",
        "--onedir",
        *platform_args,
        "--name",
        "AgentsHost",
        "--add-data",
        f"{HERE / 'room_server/agents.png'}:room_server",
        "--add-data",
        f"{HERE / 'room_server/dsh_seat_policy.cjs'}:room_server",
        "--add-data",
        f"{HERE / 'room_server/settings_ui'}:room_server/settings_ui",
        "--add-data",
        f"{HERE / 'room_server/relay/agents_relay.py'}:room_server/relay",
        "--paths",
        str(HERE),
        "--paths",
        str(ROOT / "agy_acp"),
        "--collect-all",
        "pypdfium2_raw",
        "--collect-data",
        "pypdfium2",
        "--collect-data",
        "jsonschema_specifications",
        "--collect-data",
        "room_server.orchestrator",
        "--collect-binaries",
        "dulwich",
        "--copy-metadata",
        "dulwich",
        "--copy-metadata",
        "jsonschema",
        "--exclude-module",
        "openapi_spec_validator",
        *([] if os.name == "nt" else ["--exclude-module", "tkinter"]),
        "--exclude-module",
        "pytest",
        *[
            arg
            for name in ("playwright", "pptx", "docx", "openpyxl", "imageio_ffmpeg")
            for arg in ("--exclude-module", name)
        ],
        "--distpath",
        str(work / "host"),
        "--workpath",
        str(work / "pybuild"),
        "--specpath",
        str(work),
        str(HERE / "agents_host.py"),
    ]


def zip_folder(folder, target):
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False, suffix=".zip.tmp") as tmp:
        staged = Path(tmp.name)
    try:
        with zipfile.ZipFile(staged, "w", zipfile.ZIP_DEFLATED, compresslevel=5) as bundle:
            for file in sorted(folder.rglob("*")):
                if file.is_file():
                    bundle.write(file, file.relative_to(folder))
        os.replace(staged, target)
    finally:
        staged.unlink(missing_ok=True)


def notices(folder):
    folder.mkdir(exist_ok=True)
    spec = tomllib.loads((HERE / "pyproject.toml").read_text(encoding="utf8"))
    requirements = (Requirement(s) for s in spec["project"]["dependencies"])
    queue = [r.name for r in requirements if r.marker is None or r.marker.evaluate()] + ["pyinstaller"]
    seen = set()
    manifest = []
    while queue:
        dist = md.distribution(queue.pop())
        name = dist.metadata["Name"]
        if name in seen:
            continue
        seen.add(name)
        manifest.append(f"{name} {dist.version}")
        for item in dist.files or ():
            parts = item.parts
            if any("license" in s.lower() or s.lower() in ("copying", "notice", "copyright") for s in parts):
                source = Path(dist.locate_file(item))
                if source.is_file() and ".." not in parts:
                    target = folder / name / Path(*parts)
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(source, target)
        for value in dist.requires or []:
            req = Requirement(value)
            if req.marker is None or req.marker.evaluate({"extra": ""}):
                queue.append(req.name)
    license_file = Path(sys.base_prefix) / "LICENSE.txt"
    if not license_file.is_file():
        license_file = Path(sysconfig.get_path("stdlib")) / "LICENSE.txt"
    if license_file.is_file():
        shutil.copy2(license_file, folder / "Python-LICENSE.txt")
    (folder / "packages.txt").write_text("\n".join(sorted(manifest)) + "\n", encoding="utf8")


def deliver_docs(dest, validation=False):
    dest.mkdir(parents=True, exist_ok=True)
    for name in DOCS:
        shutil.copy2(HERE / "handoff" / name, dest / name)
    if validation:
        shutil.copy2(HERE / "handoff/VALIDATION.md", dest / "VALIDATION.md")


def deliver_installer(work, dist):
    from installer.build_msi import build

    subprocess.run(host_command(work), cwd=work, check=True)
    folder = work / "host/AgentsHost"
    notices(folder / "licenses")
    shutil.copy2(HERE / "installer/QUICKSTART.txt", folder)
    name = f"agents-host-{VERSION}-windows-x64.msi"
    with tempfile.TemporaryDirectory(dir=dist, prefix=".installer-") as tmp:
        stage = Path(tmp)
        package = stage / name
        # Build the MSI on the scratch volume, then publish on the destination volume.
        build(folder, work / name, VERSION)
        shutil.copyfile(work / name, package)
        checksum = stage / (name + ".sha256")
        with package.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        checksum.write_text(f"{digest}  {name}\n", encoding="ascii")
        script = stage / "Install-AgentsHost.ps1"
        shutil.copy2(HERE / "installer" / script.name, script)
        for source in (package, checksum, script):
            os.replace(source, dist / source.name)
    print(dist / name, flush=True)


def main():
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--attach-validation", action="store_true")
    mode.add_argument("--installer-only", action="store_true", help="build the per-user Windows MSI and SHA-256 file")
    args = parser.parse_args()
    if os.name != "nt":
        raise SystemExit("Use Windows x64 for this release.")
    export(check=True)
    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    host_zip = dist / f"agents-host-{VERSION}-windows-x64.zip"
    kit_zip = dist / f"agents-frontend-handoff-{VERSION}.zip"
    with tempfile.TemporaryDirectory(prefix="AgentsBackendBuild-") as tmp:
        work = Path(tmp)
        if args.installer_only:
            deliver_installer(work, dist)
            return
        if args.attach_validation:
            with zipfile.ZipFile(host_zip) as bundle:
                entries = [
                    n
                    for n in sorted(bundle.namelist())
                    if n.startswith("AgentsHost/") and not n.endswith("/")
                ]
                h = hashlib.sha256()
                for n in entries:
                    h.update(n.encode() + b"\0" + hashlib.sha256(bundle.read(n)).digest())
                if h.hexdigest() not in (HERE / "handoff/VALIDATION.md").read_text(encoding="utf8"):
                    raise ValueError("Validation fingerprint differs from shipped runtime")
                if any(
                    not (work / "release" / n).resolve().is_relative_to((work / "release").resolve())
                    for n in bundle.namelist()
                ):
                    raise ValueError("Invalid ZIP")
                bundle.extractall(work / "release")
        else:
            subprocess.run(host_command(work), cwd=work, check=True)
            (work / "release").mkdir()
            shutil.copytree(work / "host/AgentsHost", work / "release/AgentsHost")
            notices(work / "release/licenses")
            (work / "release/Start Backend.cmd").write_text(
                '@echo off\nsetlocal\nif not defined AGENTS_UI_ORIGINS set "AGENTS_UI_ORIGINS=http://localhost:5173,http://127.0.0.1:5173"\n'
                'start "" "%~dp0AgentsHost\\AgentsHost.exe" start --port 18820 --data-dir "%LOCALAPPDATA%\\AgentsHost"\n',
                encoding="ascii",
            )
        deliver_docs(work / "release", args.attach_validation)
        deliver_docs(work / "kit", args.attach_validation)
        zip_folder(work / "release", host_zip)
        zip_folder(work / "kit", kit_zip)
    print(host_zip, flush=True)
    print(kit_zip, flush=True)


if __name__ == "__main__":
    main()
