"""Build a self-contained Windows x64 release without writing into a running client's directory."""

import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

from build_backend import VERSION, deliver_docs, host_command
from installer import client_msi

ROOT = Path(__file__).resolve().parents[1]


def release_archive():
    return ROOT / "dist" / f"agents-{VERSION}-windows-x64.zip"


def attach_validation():
    """Add evidence to already tested binaries; reject evidence from another build."""
    archive = release_archive()
    docs = {
        "README.md": ROOT / "server/README.md",
        "API.md": ROOT / "client/docs/API.md",
        "WINDOWS_VALIDATION.md": ROOT / "server/WINDOWS_VALIDATION.md",
    }
    with tempfile.TemporaryDirectory(dir=archive.parent, prefix=".release-notes-") as tmp:
        output = Path(tmp) / "documented.zip"
        fingerprint = hashlib.sha256()
        with (
            zipfile.ZipFile(archive) as original,
            zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED, compresslevel=5) as final,
        ):
            for name in sorted(original.namelist()):
                if name.endswith("/") or name in docs:
                    continue
                data = original.read(name)
                fingerprint.update(name.encode() + b"\0" + hashlib.sha256(data).digest())
                final.writestr(original.getinfo(name), data)
            if fingerprint.hexdigest() not in docs["WINDOWS_VALIDATION.md"].read_text(encoding="utf8"):
                raise ValueError("Validation report does not match these binaries")
            for name, source in docs.items():
                final.write(source, name)
        os.replace(output, archive)
    print(archive, flush=True)


def main():
    if os.name != "nt":
        raise SystemExit("Run the release build on Windows x64.")
    flutter = shutil.which("flutter.bat") or str(
        Path(os.environ.get("FLUTTER_ROOT", r"G:\dev\flutter")) / "bin" / "flutter.bat"
    )
    env = dict(os.environ, CI="true", FLUTTER_SUPPRESS_ANALYTICS="true")
    if "PUB_CACHE" not in env and Path(r"G:\dev\pub-cache").is_dir():
        env["PUB_CACHE"] = r"G:\dev\pub-cache"
    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="AgentsWinBuild-") as tmp:
        work = Path(tmp).resolve()
        if work.parent != Path(tempfile.gettempdir()).resolve() or not work.name.startswith(
            "AgentsWinBuild-"
        ):
            raise RuntimeError("Unexpected build directory")
        client = work / "client"
        shutil.copytree(
            ROOT / "client",
            client,
            ignore=shutil.ignore_patterns(
                "build", ".dart_tool", ".idea", "ephemeral", ".plugin_symlinks", "linux", "android",
                ".widget_preview", "hs_err_pid*.log",
            ),
        )
        subprocess.run([flutter, "pub", "get"], cwd=client, env=env, check=True)
        host_cmd = host_command(work)
        host = subprocess.Popen(host_cmd, cwd=work)
        try:
            subprocess.run(
                [flutter, "build", "windows", "--release", "--no-pub"], cwd=client, env=env, check=True
            )
        finally:
            code = host.wait()
        if code:
            raise SystemExit(code)
        stage = work / "Agents"
        shutil.copytree(client / "build/windows/x64/runner/Release", stage)
        vswhere = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
        installation = subprocess.check_output(
            [
                str(vswhere),
                "-latest",
                "-products",
                "*",
                "-requires",
                "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
                "-property",
                "installationPath",
            ],
            encoding="utf8",
        ).strip()
        candidates = sorted(
            (Path(installation) / "VC/Redist/MSVC").glob("*/x64/Microsoft.VC*.CRT/msvcp140.dll")
        )
        if not candidates:
            raise RuntimeError("Missing Visual C++ x64 app-local redistributables")
        for dll in candidates[-1].parent.glob("*.dll"):
            shutil.copy2(dll, stage / dll.name)
        client_msi.publish(stage, dist, VERSION)
        shutil.copytree(work / "host/AgentsHost", stage / "AgentsHost")
        (stage / "Start Agents.cmd").write_text(
            '@echo off\nstart "" "%~dp0AgentsHost\\AgentsHost.exe" launch\n', encoding="ascii"
        )
        shutil.copy2(ROOT / "server" / "README.md", stage / "README.md")
        shutil.copy2(ROOT / "client/docs/API.md", stage / "API.md")
        deliver_docs(stage/"backend-api")
        target = release_archive()
        with zipfile.ZipFile(work / "release.zip", "w", zipfile.ZIP_DEFLATED, compresslevel=5) as z:
            for f in sorted(stage.rglob("*")):
                if f.is_file():
                    z.write(f, f.relative_to(stage))
        shutil.copy2(work / "release.zip", target.with_suffix(".zip.new"))
        os.replace(target.with_suffix(".zip.new"), target)
        print(target, flush=True)


if __name__ == "__main__":
    if sys.argv[1:] == ["--attach-validation"]:
        attach_validation()
    else:
        main()
