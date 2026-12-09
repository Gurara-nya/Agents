"""Versioned reliability/agent interaction extensions to the v1 contract."""

from .contract import ANY, NI, NS, B, I, S, arr, enum, nullable, obj, param, ref


def types(s):
    s["ApprovalRule"] = {
        **obj(
            "match decision",
            id=S,
            match=enum("commandPrefix", "pathGlob"),
            decision=enum("allow", "ask", "deny"),
            prefix=arr(S),
            glob=S,
        ),
        "additionalProperties": False,
    }
    s["ApprovalRules"] = obj(
        "roomId memberId etag revision rules guards",
        roomId=S,
        memberId=S,
        etag=S,
        revision=I,
        rules=arr(ref("ApprovalRule")),
        guards=arr(obj("id text",id=S,text=S)),
    )
    s["Approval"]["properties"].update(risk=arr(S), suggestedRule=nullable(ref("ApprovalRule")), compact=B)
    s["Approval"]["properties"]["options"]["items"]["properties"]["prefix"] = arr(S)
    s["Question"] = obj(
        "id roomId memberId turnKey stepId method questions state createdAt isBlocking",
        id=S,
        roomId=S,
        memberId=S,
        turnKey=S,
        stepId=NS,
        method=S,
        questions=arr(
            {
                "type": "object",
                "required": ["id", "type", "question", "required"],
                "properties": {
                    "id": S,
                    "type": S,
                    "question": S,
                    "required": B,
                    "header": S,
                    "isSecret": B,
                    "isOther": B,
                    "options": arr(ANY),
                    "enum": arr({}),
                    "url": S,
                },
            }
        ),
        state=enum("pending", "answered", "cancelled", "expired"),
        createdAt=S,
        answeredAt=S,
        isBlocking=B,
        autoResolutionMs=NI,
        answer=nullable(ANY),
    )
    s["Snapshot"]["properties"].update(
        questions=arr(ref("Question")),
        minutesCursor=NS,
        pendingApprovalsCursor=NS,
        resolvedApprovalsCursor=NS,
        artifactsNextOffset=NI,
    )


def events(e):
    e["message.delta"]["properties"]["offset"] = {**I, "minimum": 0}
    e.update(
        {
            "question.requested": ref("Question"),
            "question.answered": ref("Question"),
            "approval.rules.updated": ref("ApprovalRules"),
        }
    )


def routes(add, paths):
    room = "rooms/{roomId}"
    seat = room + "/members/{memberId}"
    add("GET", seat + "/approval-rules", "getApprovalRules", "读取席位审批规则", ref("ApprovalRules"))
    add(
        "PUT",
        seat + "/approval-rules",
        "putApprovalRules",
        "按 ETag 替换规则",
        ref("ApprovalRules"),
        body={
            **obj("rules", rules=arr(ref("ApprovalRule"))),
            "additionalProperties": False,
            "x-error-code": "invalid_rules",
        },
        q=(param("If-Match", where="header", required=True),),
    )
    add(
        "GET",
        room + "/questions",
        "listQuestions",
        "本桌提问",
        obj("items", items=arr(ref("Question"))),
        q=(param("state"),),
    )
    add(
        "POST",
        "questions/{questionId}/answer",
        "answerQuestion",
        "向原生提问回包",
        ref("Question"),
        body={**obj(answers=ANY, cancel=B), "additionalProperties": False, "x-error-code": "invalid_answer"},
    )
    add(
        "GET",
        room + "/approvals",
        "listRoomApprovals",
        "按状态及游标读取审批",
        obj("roomId items nextBefore", roomId=S, items=arr(ref("Approval")), nextBefore=NS),
        q=(
            param("state", enum("pending", "resolved")),
            param("before"),
            param("limit", {**I, "minimum": 1, "maximum": 200}),
        ),
    )
    add("GET", room + "/approvals/{approvalId}", "getRoomApproval", "审批完整详情", ref("Approval"))
    add("GET", "host/diagnostics", "hostDiagnostics", "本机运行时故障、队列与事件循环", ANY)
    paths["/api/v1/" + room]["get"]["parameters"].append(param("shape", enum("v1", "v2")))
    paths["/api/v1/" + room]["get"]["parameters"].append(param("include", enum("timeline")))
    minutes = paths["/api/v1/" + room + "/minutes"]["get"]
    minutes["parameters"] += [param("before"), param("limit", {**I, "minimum": 1, "maximum": 200})]
    minutes["responses"]["200"]["content"]["application/json"]["schema"] = {
        "anyOf": [
            minutes["responses"]["200"]["content"]["application/json"]["schema"],
            obj("roomId entries nextBefore", roomId=S, entries=arr(ref("Minute")), nextBefore=NS),
        ]
    }
    schema = paths["/api/v1/" + room + "/search"]["get"]["responses"]["200"]["content"]["application/json"][
        "schema"
    ]
    schema["properties"]["indexing"] = obj("pending", pending=I)
    for path, name, field in (
        ("approvals/{approvalId}/resolve", "prefix", arr(S)),
        (room + "/board/items", "expectedVersion", {**I, "minimum": 0}),
    ):
        op = paths["/api/v1/" + path]["post"]
        op["requestBody"]["content"]["application/json"]["schema"]["properties"][name] = field
