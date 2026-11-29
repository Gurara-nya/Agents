"""Codex App Server stdio example. Python 3.11+, standard library only."""

import argparse
import asyncio
import json
import os
from pathlib import Path
import shutil
import sys
import uuid


CLIENT = {"name": "local_codex_handoff", "title": "Local Codex Handoff", "version": "1.0"}
HERE = Path(__file__).resolve().parent


def server_command(executable, auth):
    binary = executable or shutil.which("codex.exe") or shutil.which("codex")
    if not binary:
        raise ValueError("Codex CLI is missing. Set --codex to the official executable.")
    command = [binary, "app-server", "--listen", "stdio://"]
    if auth == "app":
        if not os.environ.get("ROOM_OPENAI_ACCESS_TOKEN"):
            raise ValueError("Set ROOM_OPENAI_ACCESS_TOKEN from your own app's OAuth flow.")
        options = {
            "model_provider": "openai_chatgpt_plan",
            "model_providers.openai_chatgpt_plan.name": "ChatGPT plan",
            "model_providers.openai_chatgpt_plan.base_url": "https://api.openai.com/v1",
            "model_providers.openai_chatgpt_plan.env_key": "ROOM_OPENAI_ACCESS_TOKEN",
            "model_providers.openai_chatgpt_plan.wire_api": "responses",
            "model_providers.openai_chatgpt_plan.requires_openai_auth": False,
            "model_providers.openai_chatgpt_plan.supports_websockets": False,
        }
        for key, value in options.items():
            command.extend(["-c", key + "=" + json.dumps(value)])
    return command


def reverse_reply(request):
    """Safe noninteractive answers. A real UI resolves these by server request ID."""
    method = request["method"]
    if method in ("item/commandExecution/requestApproval", "item/fileChange/requestApproval"):
        result = {"decision": "decline"}
    elif method == "item/permissions/requestApproval":
        result = {"permissions": {}, "scope": "turn"}
    elif method == "mcpServer/elicitation/request":
        result = {"action": "cancel", "content": None, "_meta": None}
    elif method == "item/tool/requestUserInput":
        result = {"answers": {}}
    else:
        return {"id": request["id"], "error": {"code": -32601, "message": "Unsupported client request: " + method}}
    return {"id": request["id"], "result": result}


class AppServer:
    """One local stdio connection. The example consumes a single turn at a time."""

    def __init__(self, command, cwd, observe=None):
        self.command = command
        self.cwd = cwd
        self.observe = observe
        self.pending = {}
        self.events = asyncio.Queue()
        self.sequence = 0
        self.closed = None

    async def __aenter__(self):
        self.proc = await asyncio.create_subprocess_exec(
            *self.command, cwd=self.cwd, stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
            limit=32 * 1024 * 1024,
        )
        self.reader = asyncio.create_task(self._read())
        return self

    async def __aexit__(self, *_):
        self.proc.stdin.close()
        try:
            await asyncio.wait_for(self.proc.wait(), 4)
        except TimeoutError:
            if self.proc.returncode is None:
                self.proc.kill()
            await self.proc.wait()
        await self.reader

    async def send(self, frame):
        if self.closed:
            raise self.closed
        raw = (json.dumps(frame, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
        self.proc.stdin.write(raw)
        await self.proc.stdin.drain()
        if self.observe:
            self.observe("client", frame)

    async def _read(self):
        try:
            while line := await self.proc.stdout.readline():
                if not line.strip():
                    continue
                frame = json.loads(line)
                if self.observe:
                    self.observe("server", frame)
                if "method" in frame:
                    if "id" in frame:
                        await self.send(reverse_reply(frame))
                    else:
                        self.events.put_nowait(frame)
                elif "id" in frame:
                    future = self.pending.get(frame["id"])
                    if future is not None and not future.done():
                        future.set_result(frame)
        except (ValueError, OSError, RuntimeError) as exc:
            self.closed = RuntimeError(f"stdio reader stopped: {exc}")
        finally:
            self.closed = self.closed or RuntimeError("Codex app-server closed stdout")
            for future in self.pending.values():
                if not future.done():
                    future.set_exception(self.closed)
            self.events.put_nowait(None)

    async def request(self, method, params, timeout=30):
        if self.closed:
            raise self.closed
        self.sequence += 1
        request_id = self.sequence
        future = asyncio.get_running_loop().create_future()
        self.pending[request_id] = future
        try:
            await self.send({"id": request_id, "method": method, "params": params})
            try:
                frame = await asyncio.wait_for(future, timeout)
            except TimeoutError as exc:
                raise RuntimeError(f"{method} acknowledgment timed out. Inspect the original thread before retrying.") from exc
        finally:
            self.pending.pop(request_id, None)
        if "error" in frame:
            err = frame["error"]
            raise RuntimeError(f"{method} RPC {err.get('code')}: {err.get('message')}")
        return frame["result"]

    async def initialize(self):
        info = await self.request("initialize", {"clientInfo": CLIENT})
        await self.send({"method": "initialized"})
        return {key: info.get(key) for key in ("platformFamily", "platformOs")}

    async def models(self, model_provider=None):
        cursor = None
        seen = set()
        models = []
        while True:
            params = {"limit": 50, "cursor": cursor}
            if model_provider:
                params["modelProvider"] = model_provider
            page = await self.request("model/list", params)
            for model in page["data"]:
                models.append({key: model.get(key) for key in (
                    "model", "displayName", "inputModalities", "defaultReasoningEffort",
                    "supportedReasoningEfforts", "isDefault")})
            cursor = page.get("nextCursor")
            if not cursor:
                return models
            if cursor in seen:
                raise RuntimeError("model/list repeated a page cursor")
            seen.add(cursor)


class TurnOutput:
    """Publishable text is assembled from completed agentMessage snapshots."""

    def __init__(self, thread_id, turn_id, selected_model):
        self.thread_id = thread_id
        self.turn_id = turn_id
        self.model = selected_model
        self.messages = {}
        self.status = "inProgress"
        self.error = None

    def item(self, item):
        if item.get("type") == "agentMessage":
            self.messages[item["id"]] = {
                "id": item["id"], "phase": item.get("phase"), "text": item.get("text", "")}

    def feed(self, frame, stream=False):
        method = frame.get("method")
        p = frame.get("params") or {}
        if p.get("threadId") != self.thread_id:
            return False
        if method == "turn/completed":
            turn = p["turn"]
            if turn["id"] != self.turn_id:
                return False
            for item in turn.get("items", []):
                self.item(item)
            self.status = turn["status"]
            self.error = turn.get("error")
            return self.status in {"completed", "failed", "interrupted"}
        if p.get("turnId") != self.turn_id:
            return False
        if method == "item/completed":
            self.item(p["item"])
        elif method == "item/agentMessage/delta" and stream:
            print(p["delta"], file=sys.stderr, end="", flush=True)
        elif method == "model/rerouted":
            self.model = p["toModel"]
        return False

    def result(self):
        messages = list(self.messages.values())
        final = [m["text"] for m in messages if m["phase"] == "final_answer"]
        if not final:
            # Older servers can omit phase. Keep every phase in messages for richer clients.
            unphased = [m["text"] for m in messages if m["phase"] is None]
            final = unphased[-1:]
        final_text = "\n".join(final) if final and self.status == "completed" else None
        return {"threadId": self.thread_id, "turnId": self.turn_id, "model": self.model,
                "status": self.status, "finalText": final_text, "messages": messages, "error": self.error}


async def chat(server, prompt, model, thread_id, cwd, ephemeral, effort, timeout,
               stream=False, model_provider=None):
    options = {"sandbox": "read-only", "approvalPolicy": "on-request"}
    if model_provider:
        options["modelProvider"] = model_provider
    if model:
        options["model"] = model
    if cwd is not None:
        options["cwd"] = str(cwd)
    if thread_id:
        state = await server.request("thread/resume", {**options, "threadId": thread_id})
        if state["thread"]["id"] != thread_id:
            raise RuntimeError("Resumed thread ID does not match the requested thread")
        if state["thread"]["status"]["type"] == "active":
            raise RuntimeError("This thread already has a running turn. Queue the message until it is idle.")
    else:
        state = await server.request("thread/start", {**options, "ephemeral": ephemeral})
    thread_id = state["thread"]["id"]
    if model_provider and state["modelProvider"] != model_provider:
        raise RuntimeError(f"Thread selected unexpected provider {state['modelProvider']}")
    if model and state["model"] != model:
        raise RuntimeError(f"Requested {model}, thread selected {state['model']}")
    user_message_id = str(uuid.uuid4())
    params = {"threadId": thread_id, "clientUserMessageId": user_message_id,
              "input": [{"type": "text", "text": prompt}]}
    if effort:
        params["effort"] = effort
    # Persist these before dispatch in a real application. They also identify an uncertain turn.
    print(f"threadId={thread_id} clientUserMessageId={user_message_id}", file=sys.stderr, flush=True)
    ack = await server.request("turn/start", params)
    turn_id = ack["turn"]["id"]
    print(f"turnId={turn_id}", file=sys.stderr, flush=True)
    output = TurnOutput(thread_id, turn_id, state["model"])
    try:
        async with asyncio.timeout(timeout):
            while True:
                frame = await server.events.get()
                if frame is None:
                    raise RuntimeError(f"Connection lost. Reconcile thread {thread_id}, turn {turn_id}.")
                if output.feed(frame, stream):
                    break
    except (TimeoutError, asyncio.CancelledError) as exc:
        try:
            await server.request("turn/interrupt", {"threadId": thread_id, "turnId": turn_id}, timeout=5)
        except (RuntimeError, OSError):
            pass
        if isinstance(exc, asyncio.CancelledError):
            raise
        raise RuntimeError(f"Turn deadline reached. Reconcile thread {thread_id}, turn {turn_id}.") from exc
    if stream:
        print(file=sys.stderr)
    return output.result()


def replay(path):
    # Notifications can precede a turn/start reply, even on localhost.
    requests = {}
    turns = {}
    model_by_thread = {}
    early_events = {}
    with path.open(encoding="utf-8") as fixture:
        for line in fixture:
            if not line.strip():
                continue
            row = json.loads(line)
            frame = row["frame"]
            if row["from"] == "client" and "method" in frame and "id" in frame:
                requests[frame["id"]] = frame
            elif row["from"] == "server" and "result" in frame:
                req = requests.get(frame.get("id"), {})
                result = frame["result"]
                if req.get("method") in {"thread/start", "thread/resume"}:
                    model_by_thread[result["thread"]["id"]] = result["model"]
                elif req.get("method") == "turn/start":
                    tid, turn = req["params"]["threadId"], result["turn"]["id"]
                    key = tid, turn
                    state = turns[key] = TurnOutput(tid, turn, model_by_thread.get(tid))
                    for event in early_events.pop(key, []):
                        state.feed(event)
            elif row["from"] == "server" and "method" in frame:
                if frame["method"] not in {"item/completed", "model/rerouted", "turn/completed"}:
                    continue
                params = frame["params"]
                key = params["threadId"], params.get("turnId") or params["turn"]["id"]
                if key in turns:
                    turns[key].feed(frame)
                else:
                    early_events.setdefault(key, []).append(frame)
    if not turns or any(t.status == "inProgress" for t in turns.values()):
        raise ValueError("Fixture has no acknowledged turn or is missing a terminal event.")
    return [t.result() for t in turns.values()]


async def run(args):
    if args.action == "replay":
        return replay(args.file)
    cwd = getattr(args, "cwd", None)
    if cwd is not None:
        cwd = cwd.resolve(strict=True)
        if not cwd.is_dir():
            raise ValueError("--cwd must be a directory")
    async with AppServer(server_command(args.codex, args.auth), cwd or Path.cwd()) as server:
        info = await server.initialize()
        provider = "openai_chatgpt_plan" if args.auth == "app" else "openai"
        if args.action == "inspect":
            return {"runtime": info, "models": await server.models(provider)}
        if args.thread and args.ephemeral:
            raise ValueError("--ephemeral applies to a new thread")
        prompt = sys.stdin.read() if args.prompt == "-" else args.prompt
        if not prompt.strip() or args.timeout <= 0:
            raise ValueError("Provide a non-empty prompt and a positive timeout")
        model = args.model or (None if args.thread else "gpt-6.2-sol")
        return await chat(server, prompt, model, args.thread, cwd, args.ephemeral,
                          args.effort, args.timeout, args.stream, provider)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--codex", help="Path to the official Codex CLI executable")
    parser.add_argument("--auth", choices=("native", "app"), default="native",
                        help="Local CLI developer probe, or your app's authorized OAuth token")
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("inspect", help="Handshake and list models, without an inference turn")
    p = commands.add_parser("chat", help="Run a single turn; pass --thread to continue it")
    p.add_argument("prompt", help="Prompt text or - to read stdin")
    p.add_argument("--model")
    p.add_argument("--thread", help="Exact saved thread ID")
    p.add_argument("--cwd", type=Path)
    p.add_argument("--ephemeral", action="store_true")
    p.add_argument("--effort")
    p.add_argument("--stream", action="store_true", help="Preview text deltas on stderr")
    p.add_argument("--timeout", type=float, default=120, help="Seconds from turn acknowledgment")
    p = commands.add_parser("replay", help="Read a packaged transcript offline")
    p.add_argument("file", nargs="?", type=Path, default=HERE / "examples" / "sol-first.jsonl")
    args = parser.parse_args()
    try:
        result = asyncio.run(run(args))
        print(json.dumps(result, ensure_ascii=False, indent=2))
        rows = result if isinstance(result, list) else [result]
        return int(any(row.get("status", "completed") != "completed" for row in rows))
    except (OSError, RuntimeError, ValueError, KeyError) as exc:
        print(str(exc), file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
