"""Local HTTP MCP JSON-RPC router compatible with Google agy acp v1.5.18 and OpenAI codex app-server."""

from __future__ import annotations

import json
import logging
from typing import Any

from .board_service import BoardService
from .collaboration_tools import register as register_collaboration_tools
from .minutes_service import MinutesService
from .models import BoardItemStatus, MinuteKind
from .storage import RoomDatabase
from .tool_activity import clean
from .version import HOST_VERSION
from .write_receipts import WriteReceipts

MCP_PROTOCOL_VERSION = "2025-03-26"

TOOLS_CATALOG: list[dict[str, Any]] = [
    {
        "name": "board_get",
        "description": "Read the current roundtable tracking board snapshot, including shared project Git state and items.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "board_upsert_item",
        "description": "Atomically create or update a single tracking board item without overwriting other members' items.",
        "inputSchema": {
            "type": "object",
            "required": ["title", "status"],
            "properties": {
                "id": {
                    "type": "string",
                    "description": "Existing item id to update; omit to create a new item.",
                },
                "title": {"type": "string"},
                "status": {"type": "string", "enum": [s.value for s in BoardItemStatus]},
                "ownerId": {"type": "string"},
                "summary": {"type": "string"},
                "priority": {"type": "integer"},
                "artifactIds": {"type": "array", "items": {"type": "string"}},
            },
        },
    },
    {
        "name": "board_set_focus",
        "description": "Set the shared goal or focused tracking item on the roundtable desk.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "goal": {"type": "string"},
                "focusItemId": {"type": ["string", "null"]},
            },
        },
    },
    {
        "name": "minutes_append",
        "description": (
            "Append your handoff/milestone brief to the roundtable minutes. "
            "Automatically triggers the parallel lightweight Scribe on the exact same milestone timestamp."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["title", "bullets"],
            "properties": {
                "title": {"type": "string"},
                "bullets": {"type": "array", "items": {"type": "string"}, "minItems": 1},
                "kind": {"type": "string", "enum": [k.value for k in MinuteKind], "default": "handoff"},
                "milestoneId": {"type": "string"},
                "alignedAt": {"type": "string", "description": "ISO-8601 UTC timestamp anchor."},
                "to": {"type": "string", "description": "Next recipient member id when handing off."},
                "refMessageIds": {"type": "array", "items": {"type": "string"}},
                "boardItemId": {"type": "string"},
                "gitRef": {"type": "string"},
            },
        },
    },
    {
        "name": "minutes_list",
        "description": "Read the time-aligned dual-track minutes (participant handoff track + lightweight scribe track).",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "send_message",
        "description": (
            "Call other roundtable members during your turn: talk with them, challenge (rebut) a specific claim, "
            "or ask them for help. Each member in `to` is woken and replies to you. With intent challenge or ask "
            "(or expectReply: true) their reply comes back to you and wakes you once more, so you can accept it, "
            "press further or wrap up. Members answering the same message in parallel cannot see each other's "
            "answer until it is published: to rebut one that is not out yet, state your view and challenge them; "
            "they will answer after finishing theirs. Your final reply is already published to the table as your "
            "public statement, so do not repeat it here."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["to", "body"],
            "properties": {
                "to": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Seat names from the table roster, aliases or member IDs. Use user to address the user.",
                },
                "body": {"type": "string", "description": "What you say to them: the point, the objection or the question."},
                "intent": {
                    "type": "string",
                    "enum": ["talk", "challenge", "ask"],
                    "description": "talk (default): share or discuss; challenge: dispute a claim, the target must "
                    "concede, defend with reasons or refine; ask: ask for help, information or a review.",
                },
                "expectReply": {
                    "type": "boolean",
                    "description": "Wake you again with their reply. Defaults to true for challenge and ask, false for talk.",
                },
                "replyTo": {"type": "string", "description": "Message id you are responding to or quoting."},
            },
        },
    },
    {
        "name": "artifact_publish",
        "description": "Pin a project file reference or a real terminal tool result from your current turn on this table.",
        "inputSchema": {
            "type": "object",
            "required": ["kind", "title"],
            "properties": {
                "kind": {"type": "string", "enum": ["file", "tests"]},
                "title": {"type": "string"},
                "path": {"type": "string", "description": "Project-relative existing file for kind=file."},
                "toolCallId": {"type": "string", "description": "Native terminal tool id for kind=tests."},
                "boardItemId": {"type": "string"},
            },
        },
    },
    {
        "name": "get_message",
        "description": "Read a public message from this roundtable by message ID.",
        "inputSchema": {
            "type": "object",
            "required": ["id"],
            "properties": {"id": {"type": "string"}},
        },
    },
]


TOOLS_CATALOG.append(
    {
        "name": "attachment_preview",
        "description": "Read the preview of an attachment published on your current table.",
        "inputSchema": {
            "type": "object",
            "required": ["id"],
            "properties": {
                "id": {"type": "string"},
                "page": {"type": "integer", "minimum": 0},
                "offset": {"type": "integer", "minimum": 0},
                "limit": {"type": "integer", "minimum": 1, "maximum": 100},
            },
            "additionalProperties": False,
        },
    }
)

TOOLS_CATALOG.append(
    {
        "name": "workspace_get",
        "description": "Read your assigned working directory, runtime confirmation and effective file access, plus the table roster.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    }
)

for definition in TOOLS_CATALOG:
    definition["annotations"] = {
        "readOnlyHint": definition["name"]
        in {"get_message", "board_get", "minutes_list", "attachment_preview", "workspace_get"},
        "openWorldHint": False,
        "destructiveHint": False,
    }


TOOLS_CATALOG.append(
    {
        "name": "discussion_signal",
        "description": "Publish this active discussion turn's explicit decision and public conclusion.",
        "inputSchema": {
            "type": "object",
            "required": ["converged", "summary"],
            "properties": {
                "converged": {"type": "boolean"},
                "summary": {"type": "string"},
                **{
                    k: {"type": "array", "items": {"type": "string"}}
                    for k in ("agreements", "disagreements", "openQuestions")
                },
            },
        },
    }
)
next(t for t in TOOLS_CATALOG if t["name"] == "board_upsert_item")["inputSchema"]["properties"][
    "expectedVersion"
] = {"type": "integer", "minimum": 0}

# 圆桌讨论协议（立论 → 质询 → 答辩 → 裁决）的结构化工具；只在讨论协议的回合里可用，宿主据此维护争点台账。
_TEXT = {"type": "string"}
_TEXTS = {"type": "array", "items": _TEXT, "maxItems": 12}
_CONFIDENCE = {"type": "number", "minimum": 0, "maximum": 1}
DEBATE_TOOLS = (
    {
        "name": "debate_position",
        "description": "Debate turns only: record your current stance (position phase, or an update after a "
        "challenge or rebuttal). The host keeps the latest stance and confidence of every participant.",
        "inputSchema": {
            "type": "object",
            "required": ["stance"],
            "properties": {
                "stance": _TEXT,
                "arguments": _TEXTS,
                "assumptions": _TEXTS,
                "confidence": _CONFIDENCE,
                "wouldChangeMind": {**_TEXT, "description": "What evidence would change your mind."},
                "readyToConverge": {"type": "boolean"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "debate_challenge",
        "description": "Debate challenge phase only: challenge one specific claim of another participant "
        "(at most 3 per turn) and get an issue id back. Pass issueId to press an issue you raised earlier "
        "that its target defended or refined.",
        "inputSchema": {
            "type": "object",
            "required": ["objection"],
            "anyOf": [{"required": ["target", "claim"]}, {"required": ["issueId"]}],
            "properties": {
                "target": {**_TEXT, "description": "Seat name, alias or member ID of the participant being challenged."},
                "claim": {**_TEXT, "description": "The claim being challenged, quoted or restated precisely."},
                "objection": _TEXT,
                "evidence": _TEXT,
                "severity": {"type": "string", "enum": ["blocking", "major", "minor"]},
                "issueId": _TEXT,
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "debate_answer",
        "description": "Debate rebuttal phase only: answer one open issue aimed at you. Concede, defend "
        "(with a new argument or evidence) or refine your stance.",
        "inputSchema": {
            "type": "object",
            "required": ["issueId", "outcome", "explanation"],
            "properties": {
                "issueId": _TEXT,
                "outcome": {"type": "string", "enum": ["concede", "defend", "refine"]},
                "explanation": _TEXT,
                "evidence": _TEXT,
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "debate_verdict",
        "description": "Debate moderator only, verdict phase: submit the recommendation, consensus, remaining "
        "dissent with the strongest argument of each side, open questions and whether the user must decide.",
        "inputSchema": {
            "type": "object",
            "required": ["recommendation"],
            "properties": {
                "recommendation": _TEXT,
                "rationale": _TEXT,
                "consensus": _TEXTS,
                "dissent": {
                    "type": "array",
                    "maxItems": 12,
                    "items": {
                        "type": "object",
                        "required": ["member", "argument"],
                        "properties": {"member": _TEXT, "argument": _TEXT},
                    },
                },
                "openQuestions": _TEXTS,
                "confidence": _CONFIDENCE,
                "needsUser": {"type": "boolean"},
            },
            "additionalProperties": False,
        },
    },
)
for _tool in DEBATE_TOOLS:
    _tool["annotations"] = {"readOnlyHint": False, "openWorldHint": False, "destructiveHint": False}
    TOOLS_CATALOG.append(_tool)
DEBATE_TOOL_NAMES = tuple(t["name"] for t in DEBATE_TOOLS)


register_collaboration_tools(TOOLS_CATALOG)


class McpRouter:
    """Handles MCP JSON-RPC requests authenticated via per-member Bearer tokens."""

    def __init__(self, db: RoomDatabase, board: BoardService, minutes: MinutesService) -> None:
        self.db = db
        self.receipts = WriteReceipts(db)
        self.board = board
        self.minutes = minutes
        self.scheduler = None

    async def handle_jsonrpc(
        self,
        payload: dict[str, Any],
        *,
        authorization: str | None,
    ) -> tuple[int, dict[str, Any] | None]:
        """Return (http_status, json_body_or_None).

        Compatible with agy acp v1.5.18:
        - `server/discover` returns JSON-RPC -32601 (never HTTP 500).
        - Notifications (no `id`) return HTTP 202 with empty body.
        """
        engine = getattr(self.scheduler, "orchestrator", None)
        scope = engine.conductor.identity(authorization) if engine else None
        identity = (scope["room"], scope["member"]) if scope else self._authenticate(authorization)
        if not scope and identity and engine and self.scheduler.active.get(identity):
            active = self.scheduler.active[identity]
            if engine.linked(identity[0], active["reply"]):
                identity = None
        if identity is None:
            return 401, {"error": "Unauthorized: invalid or missing Bearer member token"}
        room_id, member_id = identity

        method = payload.get("method")
        req_id = payload.get("id")
        params = payload.get("params") or {}

        # JSON-RPC notifications (no id) -> 202 Accepted
        if req_id is None and isinstance(method, str) and method.startswith("notifications/"):
            return 202, None

        if method == "server/discover":
            return 200, {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": "Method not found: server/discover"},
            }

        if method == "initialize":
            return 200, {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": MCP_PROTOCOL_VERSION,
                    "capabilities": {"tools": {"listChanged": False}},
                    "serverInfo": {"name": "agents-roundtable-mcp", "version": HOST_VERSION},
                },
            }

        from .orchestrator.conductor import allowed

        if method == "tools/list":
            return 200, {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"tools": allowed(scope["role"]) if scope else TOOLS_CATALOG},
            }

        if method == "tools/call":
            tool_name = params.get("name")
            arguments = params.get("arguments") or {}
            try:
                if not isinstance(arguments, dict):
                    raise TypeError("arguments 必须是对象")

                async def execute():
                    return await self._dispatch_tool(
                        tool_name=str(tool_name), args=arguments, room_id=room_id, member_id=member_id
                    )

                if scope:
                    original = execute

                    async def execute():
                        return await engine.conductor.call(scope, tool_name, arguments, original)

                row = self.scheduler.active.get((room_id, member_id)) if self.scheduler else None
                meta = params.get("_meta") or {}
                native = meta.get("toolCallId") if isinstance(meta, dict) else None
                if (
                    scope
                    or tool_name
                    in (
                        "board_upsert_item",
                        "board_set_focus",
                        "minutes_append",
                        "artifact_publish",
                        "send_message",
                        "discussion_signal",
                        *DEBATE_TOOL_NAMES,
                        "task_create",
                        "task_claim",
                        "task_update",
                        "plan_submit",
                        "review_comment",
                        "handoff",
                    )
                    and (row or native)
                ):
                    result_obj = await self.receipts.call(
                        room_id,
                        member_id,
                        (scope.get("turn") or scope["token"]) if scope else (row["reply"] if row else None),
                        tool_name,
                        arguments,
                        native,
                        execute,
                    )
                else:
                    result_obj = await execute()
                return 200, {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": json.dumps(result_obj, ensure_ascii=False)}],
                        "structuredContent": result_obj,
                        "isError": False,
                    },
                }
            except Exception as exc:
                logging.getLogger(__name__).debug("Roundtable tool request failed", exc_info=True)
                return 200, {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [
                            {
                                "type": "text",
                                "text": f"Tool error ({clean(tool_name)[:160]}): {clean(exc)[:4096]}",
                            }
                        ],
                        "isError": True,
                        "structuredContent": {
                            "code": getattr(exc, "code", "invalid_tool_call"),
                            "status": getattr(exc, "status", 400),
                            "details": getattr(exc, "details", {}),
                        },
                    },
                }

        return 200, {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": f"Unknown method: {method}"},
        }

    def _authenticate(self, authorization: str | None) -> tuple[str, str] | None:
        if not authorization or not authorization.lower().startswith("bearer "):
            return None
        token = authorization[7:].strip()
        if not token:
            return None
        return self.db.resolve_member_token(token)

    async def _dispatch_tool(
        self,
        *,
        tool_name: str,
        args: dict[str, Any],
        room_id: str,
        member_id: str,
    ) -> dict[str, Any]:
        async def invoke():
            return await self._execute_tool(tool_name, args, room_id, member_id)

        if self.scheduler:
            return await self.scheduler.roundtable_call(room_id, member_id, tool_name, args, invoke)
        return await invoke()

    async def _execute_tool(self, tool_name, args, room_id, member_id):
        if tool_name == "workspace_get" and self.scheduler:
            r = self.db.get_room(room_id)
            return {
                "workspace": self.scheduler.f.workspace(room_id, member_id),
                "members": [{"id": m, "name": self.scheduler.s.profiles.profile(m)["name"]} for m in r.member_ids],
            }
        if self.scheduler and tool_name in (
            "task_create",
            "task_claim",
            "task_update",
            "handoff",
            "plan_submit",
            "review_comment",
        ):
            return self.scheduler.collab.tool(tool_name, room_id, member_id, args)
        if tool_name == "discussion_signal" and self.scheduler:
            return self.scheduler.discussion_signal(room_id, member_id, args)
        if tool_name in DEBATE_TOOL_NAMES and self.scheduler:
            return getattr(self.scheduler, tool_name)(room_id, member_id, args)
        if tool_name == "board_get":
            result = self.board.get_board(room_id).to_json()
            if self.scheduler:
                result["memberWorkspace"] = self.scheduler.f.workspace(room_id, member_id)
                result["workingGit"] = self.scheduler.f.workspace_project(room_id, member_id).git.to_json()
            return result

        if tool_name == "board_upsert_item":
            item, snap = await self.board.upsert_item(
                room_id,
                item_id=args.get("id"),
                title=str(args["title"]),
                status=str(args["status"]),
                owner_id=args.get("ownerId", member_id),
                summary=str(args.get("summary", "")),
                priority=int(args.get("priority", 0)),
                artifact_ids=args.get("artifactIds"),
                updated_by=member_id,
                expected_version=args.get("expectedVersion"),
            )
            return {"item": item.to_json(), "boardVersion": snap.version}

        if tool_name == "board_set_focus":
            kwargs: dict[str, Any] = {"actor_id": member_id, "expected_version": args.get("expectedVersion")}
            if "goal" in args:
                kwargs["goal"] = str(args["goal"])
            if "focusItemId" in args:
                kwargs["focus_item_id"] = args["focusItemId"]
            snap = await self.board.set_focus(room_id, **kwargs)
            return snap.to_json()

        if tool_name == "minutes_append":
            bullets = [str(b) for b in args.get("bullets", []) if str(b).strip()]
            if not bullets:
                raise ValueError("bullets must contain at least one item")
            entry, scribe_entry = await self.minutes.append_participant_brief(
                room_id=room_id,
                author_id=member_id,
                title=str(args["title"]),
                bullets=bullets,
                kind=str(args.get("kind", "handoff")),
                milestone_id=args.get("milestoneId"),
                aligned_at=args.get("alignedAt"),
                to_member_id=args.get("to"),
                ref_message_ids=[str(x) for x in args.get("refMessageIds", [])],
                board_item_id=args.get("boardItemId"),
                git_ref=args.get("gitRef"),
                trigger_scribe=True,
            )
            return {
                "participantEntry": entry.to_json(),
                "scribeEntry": scribe_entry.to_json() if scribe_entry else None,
                "alignedAt": entry.aligned_at,
                "milestoneId": entry.milestone_id,
            }

        if tool_name == "minutes_list":
            return {
                "roomId": room_id,
                "milestones": [m.to_json() for m in self.minutes.list_aligned_milestones(room_id)],
            }

        if tool_name == "attachment_preview" and self.scheduler:
            return await self.scheduler.files.member_preview(room_id, args)
        if tool_name == "artifact_publish" and self.scheduler:
            return await self.scheduler.publish_artifact(room_id, member_id, args)
        if tool_name == "send_message" and self.scheduler:
            return self.scheduler.tool_message(room_id, member_id, args)
        if tool_name == "get_message" and self.scheduler:
            message = self.scheduler.s.message(room_id, str(args["id"]))
            if self.scheduler.debate_hidden(room_id, member_id, message):
                from .fleet import Conflict

                raise Conflict("立论阶段为独立作答，暂不能查看其他成员的立论")
            return message

        raise ValueError(f"Unknown tool: {tool_name}")
