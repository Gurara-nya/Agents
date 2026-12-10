"""Build a standalone Windows x64 Flutter client archive (zero backend bundling)."""

from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import zipfile

CLIENT_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = CLIENT_DIR.parent
DEFAULT_OUT_DIR = REPO_ROOT / "dist"


def read_client_version() -> str:
    pubspec = (CLIENT_DIR / "pubspec.yaml").read_text(encoding="utf-8")
    m = re.search(r"^version:\s*([^\s+#]+)", pubspec, flags=re.MULTILINE)
    if not m:
        return "0.1.0"
    return m.group(1).split("+", 1)[0].strip()


def find_flutter() -> str:
    found = shutil.which("flutter.bat") or shutil.which("flutter")
    if found:
        return found
    candidate = Path(os.environ.get("FLUTTER_ROOT", r"G:\dev\flutter")) / "bin" / "flutter.bat"
    if candidate.is_file():
        return str(candidate)
    raise FileNotFoundError("Flutter SDK not found. Add flutter/bin to PATH or set FLUTTER_ROOT.")


def find_vc_crt_dir() -> Path:
    vswhere = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / (
        "Microsoft Visual Studio/Installer/vswhere.exe"
    )
    if not vswhere.is_file():
        raise FileNotFoundError(f"vswhere.exe not found at {vswhere}")
    install_path = subprocess.check_output(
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
        encoding="utf-8",
    ).strip()
    candidates = sorted(
        (Path(install_path) / "VC/Redist/MSVC").glob("*/x64/Microsoft.VC*.CRT/msvcp140.dll")
    )
    if not candidates:
        raise FileNotFoundError("Visual C++ x64 app-local CRT redistributables not found.")
    return candidates[-1].parent


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest().upper()


def build_standalone_client(version: str, out_dir: Path, run_checks: bool = True) -> Path:
    if os.name != "nt":
        raise SystemExit("Run this script on Windows x64.")

    flutter = find_flutter()
    env = dict(os.environ, CI="true", FLUTTER_SUPPRESS_ANALYTICS="true")
    if "PUB_CACHE" not in env and Path(r"G:\dev\pub-cache").is_dir():
        env["PUB_CACHE"] = r"G:\dev\pub-cache"

    out_dir.mkdir(parents=True, exist_ok=True)
    archive_name = f"agents-client-{version}-windows-x64.zip"
    target = out_dir / archive_name

    with tempfile.TemporaryDirectory(prefix="AgentsClientWinBuild-") as tmp:
        work = Path(tmp).resolve()
        staged_client = work / "client"
        shutil.copytree(
            CLIENT_DIR,
            staged_client,
            ignore=shutil.ignore_patterns(
                "build", ".dart_tool", ".idea", "ephemeral", ".plugin_symlinks", "linux", "dist",
                "key.properties", "*.jks", "*.keystore",
            ),
        )

        subprocess.run([flutter, "pub", "get"], cwd=staged_client, env=env, check=True)
        if run_checks:
            # Update tests use the repository’s loopback TLS fixture from their staged working directory.
            fixtures = work / "server/tests/fixtures"
            fixtures.mkdir(parents=True)
            for name in ("relay_test.crt", "relay_test.key"):
                shutil.copyfile(REPO_ROOT / "server/tests/fixtures" / name, fixtures / name)
            subprocess.run([flutter, "analyze"], cwd=staged_client, env=env, check=True)
            subprocess.run([flutter, "test"], cwd=staged_client, env=env, check=True)

        subprocess.run(
            [flutter, "build", "windows", "--release", "--no-pub"],
            cwd=staged_client,
            env=env,
            check=True,
        )

        release_dir = staged_client / "build/windows/x64/runner/Release"
        exe_path = release_dir / "agents_client.exe"
        if not exe_path.is_file():
            raise FileNotFoundError(f"Expected built binary missing: {exe_path}")

        folder_name = f"agents-client-{version}-windows-x64"
        stage = work / folder_name
        shutil.copytree(release_dir, stage)

        crt_dir = find_vc_crt_dir()
        for dll in crt_dir.glob("*.dll"):
            shutil.copy2(dll, stage / dll.name)

        (stage / "Start Demo.cmd").write_text(
            '@echo off\r\nstart "" "%~dp0agents_client.exe" --demo\r\n',
            encoding="ascii",
        )
        (stage / "README.txt").write_text(
            f"Agents Desktop Client v{version} (Windows x64 · Standalone Frontend)\n"
            "====================================================================\n\n"
            "1. Normal mode (connect to any standalone AgentsHost backend):\n"
            "   Double-click agents_client.exe and enter your backend URL + pairing code.\n"
            "   Optional CLI flags:\n"
            "     agents_client.exe --host=http://127.0.0.1:18820/\n"
            "     agents_client.exe --theme=light|dark|system\n\n"
            "2. Offline demo mode (no backend required):\n"
            "   Double-click Start Demo.cmd (or run: agents_client.exe --demo)\n",
            encoding="utf-8",
        )

        tmp_zip = work / archive_name
        with zipfile.ZipFile(tmp_zip, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
            for item in sorted(stage.rglob("*")):
                if item.is_file():
                    zf.write(item, item.relative_to(work))

        staged_target = target.with_suffix(".zip.new")
        shutil.copy2(tmp_zip, staged_target)
        os.replace(staged_target, target)

    print(f"Built standalone Windows client: {target}", flush=True)
    print(f"Size:   {target.stat().st_size:,} bytes", flush=True)
    print(f"SHA256: {sha256_file(target)}", flush=True)
    return target


def main() -> None:
    parser = argparse.ArgumentParser(description="Build standalone Windows x64 Flutter client.")
    parser.add_argument("--version", default=read_client_version(), help="Client package version.")
    parser.add_argument("--out-dir", type=Path, default=DEFAULT_OUT_DIR, help="Output directory.")
    parser.add_argument("--skip-checks", action="store_true", help="Skip flutter analyze/test.")
    args = parser.parse_args()
    build_standalone_client(args.version, args.out_dir, run_checks=not args.skip_checks)


if __name__ == "__main__":
    main()
