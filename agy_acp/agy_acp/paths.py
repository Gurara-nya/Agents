"""Windows/POSIX binary discovery and cwd normalization helpers for `agy acp`."""

from __future__ import annotations

import os
import re
import shutil
from pathlib import Path
from urllib.parse import unquote

_POSIX_WIN_DRIVE_RE = re.compile(r"^/([a-zA-Z]):(/.*)?$")


def acp_file_path(path: str) -> str:
    """ACP locations may use a POSIX slash before a Windows drive letter."""
    return path[1:] if re.match(r"^/[A-Za-z]:[/\\]", path) else path


def find_agy_binary(explicit_path: str | os.PathLike[str] | None = None) -> str:
    """Locate the official `agy` binary on Windows, macOS, or Linux.

    Checks in order:
      1. `explicit_path` if supplied
      2. `AGY_BINARY_PATH` environment variable if set
      3. `agy` on `PATH`
      4. Default Windows install location (`%LOCALAPPDATA%\\agy\\bin\\agy.exe`)
      5. Default Unix install location (`~/.local/bin/agy`)
    """
    if explicit_path:
        p = Path(explicit_path)
        if p.is_file():
            return str(p)
        raise FileNotFoundError(f"Specified agy binary not found: {p}")

    env_path = os.environ.get("AGY_BINARY_PATH")
    if env_path and Path(env_path).is_file():
        return env_path

    on_path = shutil.which("agy")
    if on_path:
        return on_path

    candidates: list[Path] = []
    local_app_data = os.environ.get("LOCALAPPDATA")
    if local_app_data:
        candidates.append(Path(local_app_data) / "agy" / "bin" / "agy.exe")
    candidates.append(Path.home() / ".local" / "bin" / ("agy.exe" if os.name == "nt" else "agy"))

    for candidate in candidates:
        if candidate.is_file():
            return str(candidate)

    raise FileNotFoundError(
        "Official `agy` CLI binary not found. Install via:\n"
        "  Windows (PowerShell): irm https://antigravity.google/cli/install.ps1 | iex\n"
        "  macOS / Linux:        curl -fsSL https://antigravity.google/cli/install.sh | bash"
    )


def normalize_workspace_path(raw_path: str) -> str:
    """Normalize `cwd` strings returned by `agy acp` `session/list`.

    Antigravity App (Electron) records Windows paths in URI-encoded POSIX form such as
    `/c%3A/Users/LLG-P/Documents/Antigravity%20Design`, whereas CLI sessions store native
    Windows paths such as `c:\\Users\\LLG-P\\Documents\\Antigravity Design`.

    This helper converts both into a canonical path for reliable comparison and grouping.
    """
    if not raw_path:
        return ""

    text = unquote(raw_path.strip())
    if text.lower().startswith("file://"):
        text = text[7:]

    match = _POSIX_WIN_DRIVE_RE.match(text)
    if match:
        drive = match.group(1).lower()
        rest = (match.group(2) or "/").replace("/", "\\")
        text = f"{drive}:{rest}"

    if os.name == "nt":
        norm = os.path.normpath(text)
        if len(norm) >= 2 and norm[1] == ":":
            norm = norm[0].lower() + norm[1:]
        return norm

    return os.path.normpath(text)


def same_workspace(path_a: str, path_b: str) -> bool:
    """Return True if two workspace paths refer to the same directory."""
    a = normalize_workspace_path(path_a)
    b = normalize_workspace_path(path_b)
    if os.name == "nt":
        return a.lower() == b.lower()
    return a == b
