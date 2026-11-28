"""Offline ACP v1 child for the configurable host adapter test."""

import json
import sys

for line in sys.stdin:
    frame = json.loads(line)
    if "id" not in frame:
        continue
    method = frame.get("method")
    p = frame.get("params", {})
    if method == "initialize":
        result = {
            "protocolVersion": 1,
            "agentCapabilities": {
                "loadSession": True,
                "sessionCapabilities": {"resume": {}},
                "mcpCapabilities": {"http": True},
            },
        }
    elif method in ("session/new", "session/resume", "session/load"):
        result = {"sessionId": p.get("sessionId", "private-fixture"), "cwd": p["cwd"], "configOptions": []}
    elif method == "session/prompt":
        print(
            json.dumps(
                {
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": p["sessionId"],
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": "fixture response"},
                        },
                    },
                }
            ),
            flush=True,
        )
        result = {"stopReason": "end_turn"}
    elif method == "session/list":
        result = {"sessions": []}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": frame["id"], "result": result}), flush=True)
