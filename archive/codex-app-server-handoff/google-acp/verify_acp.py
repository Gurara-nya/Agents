#!/usr/bin/env python3
"""
Antigravity ACP v1 Verification & Reference Probe (Zero external dependencies, Python 3.10+)

Usage:
  python verify_acp.py                     # Run initialize handshake + print capabilities
  python verify_acp.py --probe-session     # Also test session/list + session/new + session/close
  python verify_acp.py --save captured_capabilities.json --probe-session
  python verify_acp.py --chat "Say hi in one sentence"  # Test a real streaming prompt turn

Compliance note:
  This script invokes the official, unmodified `agy acp` binary over standard
  ACP v1 JSON-RPC 2.0 (NDJSON over stdio) for single-user local verification.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import shutil
import sys
from pathlib import Path
from typing import Any


def find_agy_binary(explicit_path: str | None = None) -> str:
    if explicit_path:
        if Path(explicit_path).is_file():
            return explicit_path
        raise FileNotFoundError(f"Specified agy binary not found: {explicit_path}")

    found = shutil.which("agy")
    if found:
        return found

    candidates = [
        Path(os.environ.get("LOCALAPPDATA", "")) / "agy" / "bin" / "agy.exe",
        Path.home() / ".local" / "bin" / ("agy.exe" if os.name == "nt" else "agy"),
    ]
    for candidate in candidates:
        if candidate.is_file():
            return str(candidate)

    raise FileNotFoundError(
        "Could not find `agy` binary. Install via:\n"
        "  Windows (PowerShell): irm https://antigravity.google/cli/install.ps1 | iex\n"
        "  macOS / Linux:        curl -fsSL https://antigravity.google/cli/install.sh | bash"
    )


class AcpClient:
    """Minimal, deadlock-free async ACP v1 client over stdio NDJSON."""

    def __init__(self, agy_path: str, cwd: str, extra_args: list[str] | None = None):
        self.agy_path = agy_path
        self.cwd = os.path.abspath(cwd)
        self.extra_args = extra_args or []
        self.proc: asyncio.subprocess.Process | None = None
        self._next_id = 1
        self._pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self._reader_task: asyncio.Task[None] | None = None
        self._stderr_task: asyncio.Task[None] | None = None
        self.notifications: list[dict[str, Any]] = []
        self.stderr_lines: list[str] = []
        self.on_notification = None
        self.on_permission_request = None
        self.on_elicitation = None

    async def start(self) -> None:
        cmd = [self.agy_path, "acp", *self.extra_args]
        self.proc = await asyncio.create_subprocess_exec(
            *cmd,
            cwd=self.cwd,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        self._reader_task = asyncio.create_task(self._read_stdout())
        self._stderr_task = asyncio.create_task(self._read_stderr())

    async def close(self) -> None:
        if self.proc and self.proc.stdin:
            try:
                self.proc.stdin.close()
                await self.proc.stdin.wait_closed()
            except Exception:
                pass
        if self.proc and self.proc.returncode is None:
            try:
                self.proc.terminate()
                await asyncio.wait_for(self.proc.wait(), timeout=3.0)
            except Exception:
                try:
                    self.proc.kill()
                except Exception:
                    pass
        for task in (self._reader_task, self._stderr_task):
            if task and not task.done():
                task.cancel()
                try:
                    await task
                except asyncio.CancelledError:
                    pass

    async def _send_raw(self, payload: dict[str, Any]) -> None:
        assert self.proc and self.proc.stdin
        line = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
        self.proc.stdin.write(line)
        await self.proc.stdin.drain()

    async def request(self, method: str, params: dict[str, Any], timeout: float = 30.0) -> dict[str, Any]:
        req_id = self._next_id
        self._next_id += 1
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[dict[str, Any]] = loop.create_future()
        self._pending[req_id] = fut
        await self._send_raw({
            "jsonrpc": "2.0",
            "id": req_id,
            "method": method,
            "params": params,
        })
        try:
            return await asyncio.wait_for(fut, timeout=timeout)
        finally:
            self._pending.pop(req_id, None)

    async def notify(self, method: str, params: dict[str, Any]) -> None:
        await self._send_raw({
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        })

    async def _read_stderr(self) -> None:
        assert self.proc and self.proc.stderr
        while True:
            raw = await self.proc.stderr.readline()
            if not raw:
                break
            line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
            self.stderr_lines.append(line)

    async def _read_stdout(self) -> None:
        assert self.proc and self.proc.stdout
        while True:
            raw = await self.proc.stdout.readline()
            if not raw:
                # Fail all pending futures if server exited unexpectedly
                for fut in self._pending.values():
                    if not fut.done():
                        fut.set_exception(EOFError("agy acp stdout closed unexpectedly"))
                break
            text = raw.decode("utf-8", errors="replace").strip()
            if not text:
                continue
            try:
                msg = json.loads(text)
            except json.JSONDecodeError:
                self.stderr_lines.append(f"[non-json stdout] {text}")
                continue

            # 1. Response to a client-initiated request
            if "id" in msg and ("result" in msg or "error" in msg) and "method" not in msg:
                fut = self._pending.get(msg["id"])
                if fut and not fut.done():
                    fut.set_result(msg)
                continue

            # 2. Server-initiated request (requires JSON-RPC response!)
            if "id" in msg and "method" in msg:
                asyncio.create_task(self._handle_server_request(msg))
                continue

            # 3. Server-initiated notification (e.g., session/update)
            self.notifications.append(msg)
            if self.on_notification:
                self.on_notification(msg)

    async def _handle_server_request(self, msg: dict[str, Any]) -> None:
        req_id = msg["id"]
        method = msg["method"]
        params = msg.get("params", {})

        if method == "session/request_permission":
            if self.on_permission_request:
                result = await self.on_permission_request(params)
            else:
                result = {"outcome": {"outcome": "cancelled"}}
            await self._send_raw({"jsonrpc": "2.0", "id": req_id, "result": result})
            return

        if method == "elicitation/create":
            if self.on_elicitation:
                result = await self.on_elicitation(params)
            else:
                result = {"action": "cancel"}
            await self._send_raw({"jsonrpc": "2.0", "id": req_id, "result": result})
            return

        # Method not implemented by this lightweight probe
        await self._send_raw({
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        })


async def run_probe(args: argparse.Namespace) -> dict[str, Any]:
    agy_path = find_agy_binary(args.agy_path)
    cwd = os.path.abspath(args.cwd)

    client = AcpClient(agy_path, cwd=cwd)

    def handle_notif(msg: dict[str, Any]) -> None:
        if not args.chat:
            return
        if msg.get("method") != "session/update":
            return
        upd = msg.get("params", {}).get("update", {})
        kind = upd.get("sessionUpdate")
        if kind == "agent_message_chunk":
            content = upd.get("content", {})
            if content.get("type") == "text":
                sys.stdout.write(content.get("text", ""))
                sys.stdout.flush()
        elif kind == "agent_thought_chunk":
            pass  # Omit thought spam in simple CLI chat test
        elif kind in ("tool_call", "tool_call_update"):
            sys.stderr.write(
                f"\n[tool:{upd.get('status')}] {upd.get('title') or upd.get('toolCallId')}\n"
            )

    async def handle_perm(params: dict[str, Any]) -> dict[str, Any]:
        options = params.get("options", [])
        sys.stderr.write("\n[permission requested]\n")
        for idx, opt in enumerate(options):
            sys.stderr.write(f"  {idx}: [{opt.get('kind')}] {opt.get('name')} ({opt.get('optionId')})\n")
        # Default safe behavior in non-interactive probe: reject/cancel unless chat interactive
        if not args.chat:
            return {"outcome": {"outcome": "cancelled"}}
        loop = asyncio.get_running_loop()
        choice = await loop.run_in_executor(None, lambda: input("Choose option index (or Enter to cancel): ").strip())
        if choice.isdigit() and 0 <= int(choice) < len(options):
            return {"outcome": {"outcome": "selected", "optionId": options[int(choice)]["optionId"]}}
        return {"outcome": {"outcome": "cancelled"}}

    client.on_notification = handle_notif
    client.on_permission_request = handle_perm

    report: dict[str, Any] = {
        "agyBinary": agy_path,
        "cwd": cwd,
        "initialize": None,
        "sessionList": None,
        "sessionNew": None,
        "initialNotifications": [],
        "sessionClose": None,
        "chatResult": None,
        "stderr": [],
    }

    await client.start()
    try:
        init_resp = await client.request(
            "initialize",
            {
                "protocolVersion": 1,
                "clientCapabilities": {
                    "auth": {"terminal": True},
                    "elicitation": {"form": {}, "url": {}},
                    "plan": {},
                    "session": {
                        "configOptions": {"boolean": {}},
                        "compaction": {},
                        "notices": {},
                    },
                    "subagents": {},
                },
                "clientInfo": {
                    "name": "local-acp-probe",
                    "title": "Local ACP Probe",
                    "version": "0.1.0",
                },
            },
            timeout=30.0,
        )
        report["initialize"] = init_resp

        agent_caps = (init_resp.get("result") or {}).get("agentCapabilities") or {}
        session_caps = agent_caps.get("sessionCapabilities") or {}

        if args.probe_session or args.chat:
            if "list" in session_caps and session_caps["list"] is not None:
                list_resp = await client.request("session/list", {"cwd": cwd}, timeout=20.0)
                report["sessionList"] = list_resp

            new_resp = await client.request(
                "session/new",
                {"cwd": cwd, "mcpServers": []},
                timeout=30.0,
            )
            report["sessionNew"] = new_resp

            # Wait briefly for immediate post-setup notifications (e.g. available_commands_update)
            await asyncio.sleep(1.5)
            report["initialNotifications"] = list(client.notifications)

            session_id = (new_resp.get("result") or {}).get("sessionId")
            if session_id and args.chat:
                chat_resp = await client.request(
                    "session/prompt",
                    {
                        "sessionId": session_id,
                        "prompt": [{"type": "text", "text": args.chat}],
                    },
                    timeout=120.0,
                )
                sys.stdout.write("\n")
                report["chatResult"] = chat_resp

            if session_id and "close" in session_caps and session_caps["close"] is not None:
                close_resp = await client.request(
                    "session/close",
                    {"sessionId": session_id},
                    timeout=15.0,
                )
                report["sessionClose"] = close_resp

    finally:
        report["stderr"] = client.stderr_lines
        await client.close()

    return report


def main() -> None:
    parser = argparse.ArgumentParser(description="Verify local `agy acp` ACP v1 backend")
    parser.add_argument("--agy-path", default=None, help="Explicit path to agy.exe / agy")
    parser.add_argument("--cwd", default=os.getcwd(), help="Workspace directory for session")
    parser.add_argument("--probe-session", action="store_true", help="Probe session/list + session/new + session/close")
    parser.add_argument("--chat", default=None, help="Send a real single-turn prompt to verify streaming")
    parser.add_argument("--save", default=None, help="Save JSON probe report to file")
    args = parser.parse_args()

    report = asyncio.run(run_probe(args))
    formatted = json.dumps(report, indent=2, ensure_ascii=False)
    if args.save:
        Path(args.save).write_text(formatted, encoding="utf-8")
        print(f"Saved probe report to: {args.save}", file=sys.stderr)
    else:
        print(formatted)


if __name__ == "__main__":
    main()
