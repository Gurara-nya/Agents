#!/usr/bin/env python3
"""End-to-end verification CLI for the `agy_acp` package on local Windows/Unix hosts.

Examples:
  python scripts/verify_acp.py --model gemini-4-carbon
  python scripts/verify_acp.py --model gemini-4-carbon --chat "只回复两个字：就绪"
  python scripts/verify_acp.py --model gemini-4-carbon --chat "记住代号 ALPHA-7" --test-restart
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import sys
from pathlib import Path

# Allow running directly without `pip install -e .`
PACKAGE_ROOT = Path(__file__).resolve().parent.parent
if str(PACKAGE_ROOT) not in sys.path:
    sys.path.insert(0, str(PACKAGE_ROOT))

from agy_acp import AgyAcpClient, PermissionRequest  # noqa: E402


async def run(args: argparse.Namespace) -> None:
    cwd = os.path.abspath(args.cwd)
    commands_seen: list[str] = []
    usage_seen: dict | None = None

    def on_update(session_id: str, update: dict) -> None:
        nonlocal usage_seen
        kind = update.get("sessionUpdate")
        if kind == "available_commands_update":
            commands_seen[:] = [c.get("name", "") for c in (update.get("availableCommands") or [])]
        elif kind == "usage_update":
            usage_seen = {"used": update.get("used"), "size": update.get("size")}
        elif kind == "agent_message_chunk" and args.chat:
            content = update.get("content") or {}
            if content.get("type") == "text":
                sys.stdout.write(content.get("text", ""))
                sys.stdout.flush()
        elif kind in ("tool_call", "tool_call_update") and args.chat:
            sys.stderr.write(
                f"\n[tool:{update.get('status')}] {update.get('name') or ''} {update.get('title') or ''}\n"
            )

    async def on_permission(req: PermissionRequest) -> dict:
        sys.stderr.write(
            f"\n[permission id={req.request_id}] tool={req.tool_call.get('name')} title={req.tool_call.get('title')}\n"
        )
        for idx, opt in enumerate(req.options):
            sys.stderr.write(f"  {idx}: [{opt.kind}] {opt.name} (optionId={opt.option_id})\n")
        if not args.chat:
            return {"outcome": {"outcome": "cancelled"}}
        loop = asyncio.get_running_loop()
        raw = await loop.run_in_executor(None, lambda: input("Select option index (Enter=cancel): ").strip())
        if raw.isdigit() and 0 <= int(raw) < len(req.options):
            return {"outcome": {"outcome": "selected", "optionId": req.options[int(raw)].option_id}}
        return {"outcome": {"outcome": "cancelled"}}

    saved_session_id: str | None = None

    async with AgyAcpClient(
        cwd=cwd,
        client_name="agy-acp-verifier",
        client_title="AGY ACP Verifier",
        client_version="0.1.0",
        process_per_session=not args.no_process_per_session,
        on_session_update=on_update,
        on_permission_request=on_permission,
    ) as client:
        info = client.init_result.get("agentInfo") or {}
        mcp_caps = (client.agent_capabilities.get("mcpCapabilities") or {})
        print(f"[1/4] Connected: {info.get('name')} {info.get('version')} (binary={client.agy_path})")
        print(f"      protocolVersion={client.init_result.get('protocolVersion')}, mcpCapabilities={mcp_caps}")

        setup = await client.new_session(cwd=cwd)
        saved_session_id = setup.session_id
        await asyncio.sleep(1.0)
        default_model = setup.get_config("model")
        print(
            f"[2/4] Created session: {setup.session_id} "
            f"(tier={setup.tier_name}, default_model={default_model.current_value if default_model else None}, "
            f"commands={len(commands_seen)}, usage={usage_seen})"
        )

        if args.model:
            opts = await client.select_model(
                setup.session_id,
                args.model,
                thought_level=args.thought_level,
                mode=args.mode,
            )
            summary = {o.id: o.current_value for o in opts}
            thought_choices = [o.value for opt in opts if opt.id == "thought_level" for o in opt.options]
            print(f"[3/4] Verified configOptions: {summary} (thought_level choices={thought_choices})")
        else:
            print("[3/4] Skipped model switch (pass --model gemini-4-carbon to test)")

        if args.chat:
            print("[4/4] Streaming prompt response:")
            turn = await client.prompt(setup.session_id, args.chat)
            print(f"\n      stopReason={turn.stop_reason}, usage={json.dumps(turn.usage)}")
        else:
            print("[4/4] Skipped live chat (pass --chat '...' to run a real turn)")

        await client.close_session(setup.session_id)

    if args.test_restart and saved_session_id:
        print("\n[Restart Test] Spawning fresh `agy acp` process to verify session/resume + model re-bind...")
        async with AgyAcpClient(
            cwd=cwd,
            client_name="agy-acp-verifier",
            client_title="AGY ACP Verifier",
            client_version="0.1.0",
            process_per_session=not args.no_process_per_session,
        ) as client2:
            resumed = await client2.resume_session(saved_session_id, cwd=cwd)
            after_resume_model = resumed.get_config("model")
            print(
                f"      session/resume OK! model immediately after resume="
                f"{after_resume_model.current_value if after_resume_model else None}"
            )
            if args.model:
                opts2 = await client2.select_model(saved_session_id, args.model, thought_level=args.thought_level)
                print(f"      Re-applied configOptions: { {o.id: o.current_value for o in opts2} }")
            await client2.close_session(saved_session_id)


def main() -> None:
    parser = argparse.ArgumentParser(description="Verify local `agy acp` backend integration")
    parser.add_argument("--cwd", default=os.getcwd(), help="Workspace directory")
    parser.add_argument("--model", default="gemini-4-carbon", help="Target model value in configOptions")
    parser.add_argument("--thought-level", default=None, help="Optional thought_level (low|medium|high|xhigh)")
    parser.add_argument("--mode", default="default", help="Session mode (default|accept-edits|auto|plan)")
    parser.add_argument("--chat", default=None, help="Optional real prompt text to test streaming")
    parser.add_argument("--test-restart", action="store_true", help="Restart agy acp and test session/resume")
    parser.add_argument("--no-process-per-session", action="store_true", help="Disable --process-per-session flag")
    args = parser.parse_args()
    asyncio.run(run(args))


if __name__ == "__main__":
    main()
