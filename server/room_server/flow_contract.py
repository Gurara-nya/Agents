"""Public flow graph, compact turn overview and file evidence contracts."""

from .contract import ANY, NI, NS, B, I, S, arr, enum, nullable, obj, param, ref


def types(s):
    summary = s["ProcessCard"]["properties"]
    summary["recentSteps"] = arr(
        obj(
            "stepId group kind title status at updatedAt",
            stepId=S,
            group=S,
            kind=S,
            title=S,
            status=S,
            at=S,
            updatedAt=S,
            preview=S,
            toolKind=NS,
            server=NS,
            tool=NS,
            detail={**S, "maxLength": 160},
        )
    )
    summary["usage"] = {
        **obj(
            **{
                k: I
                for k in (
                    "inputTokens",
                    "outputTokens",
                    "totalTokens",
                    "cachedInputTokens",
                    "cachedReadTokens",
                    "cachedWriteTokens",
                    "reasoningOutputTokens",
                    "modelContextWindow",
                    "used",
                    "size",
                    "characters",
                )
            }
        )
    }
    summary["counts"]["properties"].update(filesChanged=I, filesRead=I, commands=I)
    s["ProcessStep"]["properties"].update(textGeneration=I, observedDurationMs=NI, durationSource=NS)
    s["ProcessDetail"]["properties"].update(endOffset=I, textGeneration=I)
    s["ProcessPanel"]["allOf"][1]["properties"].update(
        sourceMessage=nullable(
            obj(
                id=S,
                roomId=S,
                roundId=NS,
                authorId=S,
                createdAt=S,
                excerpt=S,
                attachmentIds=arr(S),
                body=S,
                truncated=B,
            )
        ),
        sourceMessageIds=arr(S),
        summary=nullable(ref("ProcessCard")),
    )
    s["FileChangeEvidence"] = obj(
        "path kind additions deletions statsComplete binary offset length",
        path=S,
        oldPath=NS,
        kind=enum("add", "modify", "rename", "delete"),
        additions=NI,
        deletions=NI,
        statsComplete=B,
        binary=B,
        offset=I,
        length=I,
        patch=S,
    )
    s["ProcessStep"]["properties"]["attributes"] = obj(
        fileCount=I,
        fileChanges=arr(ref("FileChangeEvidence")),
        files={"oneOf": [I, arr(ref("FileChangeEvidence"))]},
        patchScope=enum("proposal", "item", "turn"),
        toolKind=S,
        server=S,
        tool=S,
        arguments={**S, "maxLength": 4096},
        inputSummary={**S, "maxLength": 4096},
        resultSummary=S,
        targetMemberIds=arr(S),
        artifactId=S,
        boardItemId=S,
        minuteId=S,
        milestoneId=S,
        messageId=S,
        paths=arr(S),
        path=S,
        cwd=S,
        locations=S,
        model=S,
        reasoningEffort=NS,
        agyMode=S,
        reasoningOutputTokens=I,
        severity=S,
        title=S,
        updatedAt=S,
        compactionId=S,
        status=S,
        commandCount=I,
        command=S,
        commandActions=arr(
            obj(
                "type",
                type=enum("read", "search", "listFiles", "unknown"),
                path=S,
                query=S,
                command=S,
                name=S,
            )
        ),
    )
    s["TurnFile"] = obj(
        "id path operations stepIds changed proposed basis statsComplete additions deletions binary patchLength truncated projectId projectPath exists",
        projectId=NS,
        projectPath=NS,
        exists=B,
        id=S,
        path=S,
        oldPath=NS,
        operations=arr(S),
        stepIds=arr(S),
        changed=B,
        proposed=B,
        basis=enum(
            "none", "reportedTool", "turnDiff", "appliedEdits", "snapshotPlusEdits", "recordedPatch"
        ),
        statsComplete=B,
        additions=NI,
        deletions=NI,
        binary=B,
        patchLength=I,
        patchVersion=S,
        truncated=B,
    )
    s["RoundHandoff"] = obj(
        "type taskId mode from to n limit fromMessageId toMessageId",
        type={"const": "handoff"},
        taskId=S,
        mode=S,
        n=I,
        limit=NI,
        fromMessageId=S,
        toMessageId=NS,
        fromTurnKey=NS,
        **{"from": S, "to": S},
    )
    s["FlowNode"] = obj(
        "id kind messageId authorId state excerpt at",
        id=S,
        kind=enum("root", "chat", "event", "delivery", "return"),
        turnKey=NS,
        messageId=NS,
        authorId=S,
        state=S,
        excerpt=S,
        at=NS,
        replyToId=NS,
        processRef=nullable(s["Message"]["properties"]["processRef"]),
        meta=ANY,
    )
    s["FlowEdge"] = obj(
        "id source target kind handoff",
        id=S,
        source=S,
        target=S,
        kind=enum("dispatch", "reply", "handoff", "post", "return"),
        handoff=nullable(ref("RoundHandoff")),
        call=obj(
            "direction intent",
            direction={
                **enum("call", "reply"),
                "description": "call：成员用 send_message 点名对方；reply：对方的回应交回发起者并唤醒 TA",
            },
            intent=enum("talk", "challenge", "ask"),
            expectReply=B,
        ),
    )
    s["RoundFlow"] = obj(
        "round nodes edges nextAfter cursor",
        round=ref("Round"),
        nodes=arr(ref("FlowNode")),
        edges=arr(ref("FlowEdge")),
        nextAfter=NS,
        cursor=I,
    )


def routes(add, paths):
    room = "rooms/{roomId}"
    base = room + "/turns/{turnKey}/process"
    add(
        "GET",
        room + "/rounds/{roundId}/flow",
        "getRoundFlow",
        "读取有向交接图、排队席位和成员卡片",
        ref("RoundFlow"),
        q=(param("after"), param("limit", I)),
    )
    add(
        "GET",
        base + "/files",
        "listTurnFiles",
        "读取按文件去重的回合证据",
        obj(
            "roomId turnKey availability complete items total offset nextOffset changedCount readCount proposedCount",
            roomId=S,
            turnKey=S,
            availability=S,
            complete=B,
            items=arr(ref("TurnFile")),
            total=I,
            offset=I,
            nextOffset=NI,
            changedCount=I,
            readCount=I,
            proposedCount=I,
        ),
        q=(param("offset", I), param("limit", I)),
    )
    add(
        "GET",
        base + "/files/{fileId}",
        "getTurnFilePatch",
        "读取单个文件保留的差异文本",
        obj(
            "file text offset endOffset total nextOffset",
            file=ref("TurnFile"),
            text=S,
            offset=I,
            endOffset=I,
            total=I,
            nextOffset=NI,
        ),
        q=(param("offset", I), param("limit", I), param("version")),
    )
    paths["/api/v1/" + base + "/files/{fileId}"]["get"]["responses"]["409"] = {
        "$ref": "#/components/responses/HostError"
    }
    detail = paths["/api/v1/" + base + "/steps/{stepId}"]["get"]
    for path in (detail, paths["/api/v1/" + base + "/steps"]["get"]):
        path["parameters"].append(
            param("fileFormat", {**enum("compact", "structured"), "default": "compact"})
        )
    detail["parameters"].append(param("generation", {**I, "minimum": 0}))
    detail["responses"]["409"] = {"$ref": "#/components/responses/HostError"}
