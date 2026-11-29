"""Scoped member tool descriptions, also exported as OpenAPI extensions."""

from .collaboration_contract import COMMENT, ITEM
from .contract import B, I, S, arr, enum, obj


def register(catalog):
    entries = (
        ("task_create", "Create a ticket under the current board mandate.", ITEM),
        (
            "task_claim",
            "Claim an unblocked ticket at its observed version.",
            obj("id expectedVersion", id=S, expectedVersion=I),
        ),
        (
            "task_update",
            "Update a claimed ticket. Completion runs its device-authorized acceptance check.",
            obj(
                "id expectedVersion status",
                id=S,
                expectedVersion=I,
                status=enum("todo", "doing", "review", "done", "blocked"),
                summary=S,
            ),
        ),
        (
            "handoff",
            "Choose another participant in this relay or discussion and publish the reason.",
            obj("to reason", to=S, reason=S),
        ),
        (
            "plan_submit",
            "Submit a read-only plan for the paired device to review.",
            obj("steps", steps=arr(S), files=arr(S), risks=arr(S)),
        ),
        ("review_comment", "Publish an inline comment on the target assigned to this review turn.", COMMENT),
    )
    for name, description, schema in entries:
        catalog.append(
            {
                "name": name,
                "description": description,
                "inputSchema": schema,
                "annotations": {"readOnlyHint": False, "idempotentHint": True, "destructiveHint": False},
            }
        )
    for tool in catalog:
        if tool["name"] == "board_set_focus":
            tool["inputSchema"]["properties"]["expectedVersion"] = I
        if tool["name"] == "discussion_signal":
            schema = tool["inputSchema"]
            schema.pop("required", None)
            schema["anyOf"] = [
                {"required": ["converged", "summary"]},
                {"required": ["stance", "readyToConverge"]},
            ]
            schema["properties"].update(stance=S, blockingConcerns=arr(S), readyToConverge=B)
