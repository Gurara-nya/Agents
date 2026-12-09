"""v1 timeline extensions shared by live OpenAPI and the offline kit."""

from .contract import NI, NS, B, I, S, arr, enum, nullable, obj, param, ref


def types(s):
    s["Snapshot"]["properties"]["timeline"] = obj(
        "view rounds", view=ref("RoomView"),
        rounds=obj("items nextBefore", items=arr(ref("Round")), nextBefore=NS),
    )
    from .tool_activity import PHASE_CODES

    brief = {"kind": S, "toolKind": NS, "server": NS, "tool": NS, "detail": {**S, "maxLength": 160}}
    s["TurnPhase"] = obj(
        "code label fromMemberId toMemberIds target detail",
        code=enum(*PHASE_CODES),
        label=S,
        fromMemberId=NS,
        toMemberIds=arr(S),
        target=NS,
        detail={**S, "maxLength": 160},
    )
    s["Round"] = obj(
        "id roomId mode recipients authors messageCount replyCount startedAt lastAt state last",
        id=S,
        roomId=S,
        mode=S,
        recipients=arr(S),
        authors=arr(S),
        messageCount=I,
        replyCount=I,
        startedAt=S,
        lastAt=S,
        state=enum("active", "done", "failed", "cancelled"),
        last=obj("messageId authorId excerpt", messageId=S, authorId=S, excerpt=S),
    )
    s["ProcessCard"] = obj(
        "state revision availability startedAt finishedAt durationMs counts current latestNarration sourceAuthorId targetMemberIds phase",
        sourceAuthorId=NS,
        targetMemberIds=arr(S),
        phase={**ref("TurnPhase"), "x-capability": "turns.phase"},
        state=S,
        revision=I,
        availability=enum("recorded", "legacy", "none"),
        startedAt=NS,
        finishedAt=NS,
        durationMs=NI,
        counts=obj(
            "tools toolsFailed approvalsPending changes steps",
            tools=I,
            toolsFailed=I,
            approvalsPending=I,
            changes=I,
            steps=I,
        ),
        current=nullable(obj("stepId group title status", stepId=S, group=S, title=S, status=S, **brief)),
        latestNarration=nullable(obj("stepId text at", stepId=S, text=S, at=S)),
    )
    fields = s["Message"]["properties"]
    s["Message"]["required"].extend(("roundId", "excerpt", "revision", "deliveryRecords"))
    fields.update(
        roundId=NS,
        updatedAt=S,
        excerpt=S,
        revision=I,
        mode=S,
        deliveryRecords={
            "type": "object",
            "additionalProperties": obj(
                "state replyId",
                state=enum("queued", "running", "done", "failed", "cancelled", "uncertain"),
                replyId=NS,
                turnKey=NS,
            ),
        },
    )
    fields["processRef"]["properties"]["summary"] = ref("ProcessCard")
    s["ProcessStep"]["properties"].update(preview=S, previewTail=B)
    s["Workspace"]["properties"]["verificationError"] = S
    s["Approval"]["properties"]["stepId"] = NS
    s["Task"]["properties"]["roundId"] = NS
    s["RoomView"] = obj(
        "authorFilter showEvents rounds",
        authorFilter=arr(S),
        showEvents=B,
        rounds={"type": "object", "additionalProperties": B},
    )
    s["RoomViewUpdate"] = {
        **obj(
            authorFilter=arr(S),
            showEvents=B,
            rounds={"type": "object", "additionalProperties": nullable(B)},
        ),
        "additionalProperties": False,
        "minProperties": 1,
    }
    s["SearchHit"] = obj(
        "scope messageId turnKey stepId authorId createdAt snippet highlights",
        scope=enum("messages", "process"),
        messageId=NS,
        turnKey=NS,
        stepId=NS,
        authorId=S,
        createdAt=S,
        snippet=S,
        highlights=arr({**arr(I), "minItems": 2, "maxItems": 2}),
    )
    s["MessagePatch"] = obj(
        **{
            k: fields[k]
            for k in (
                "body",
                "updatedAt",
                "state",
                "to",
                "deliveries",
                "deliveryRecords",
                "processRef",
                "excerpt",
                "attachmentIds",
                "artifactIds",
                "toolCalls",
            )
        }
    )
    s["MemberSummary"] = obj(
        **{
            k: v
            for k, v in s["Member"]["properties"].items()
            if k not in ("instructions", "agentSettings", "workspace", "nativeProject")
        }
    )


def events(existing):
    existing["round.updated"] = ref("Round")
    existing["message.updated"] = obj(
        "roomId messageId revision patch", roomId=S, messageId=S, revision=I, patch=ref("MessagePatch")
    )
    existing["message.delta"]["properties"]["revision"] = I
    existing["turn.process.updated"]["properties"].update(
        summary=ref("ProcessCard"),
        overflow=B,
        changed=arr(obj("stepId group status detailLength", stepId=S, group=S, status=S, detailLength=I)),
    )
    existing["member.profile.updated"]["properties"]["profile"] = ref("MemberSummary")
    existing["approval.resolved"]["properties"].update(turnKey=NS, stepId=NS)


def routes(add, paths):
    r = "rooms/{roomId}"
    add(
        "GET",
        r + "/rounds",
        "listRounds",
        "按用户轮次倒序分页",
        obj("items nextBefore", items=arr(ref("Round")), nextBefore=NS),
        q=(param("before"), param("limit", I)),
    )
    add("GET", r + "/view", "getRoomView", "读取本设备的房间视图", ref("RoomView"))
    add(
        "PATCH",
        r + "/view",
        "patchRoomView",
        "合并本设备的筛选与轮次折叠偏好",
        ref("RoomView"),
        body=ref("RoomViewUpdate"),
    )
    add(
        "GET",
        r + "/search",
        "searchRoom",
        "搜索本桌消息及公开过程步骤",
        obj("items", items=arr(ref("SearchHit"))),
        q=(param("q", required=True), param("authorId"), param("scope"), param("limit", I)),
    )
    add(
        "POST",
        r + "/workspaces/verify",
        "verifyRoomWorkspaces",
        "按运行时复用查询连接批量核对目录",
        obj("roomId items", roomId=S, items=arr(ref("Workspace"))),
        body=obj(),
    )
    add(
        "POST",
        r + "/members/{memberId}/past-sessions/{sessionId}/restore",
        "restorePastSession",
        "恢复本席位历史目录、模型和会话",
        ref("Workspace"),
        q=(param("If-Match", where="header", required=True),),
        body=obj(),
    )
    op = paths["/api/v1/" + r + "/members/{memberId}/past-sessions/{sessionId}/restore"]["post"]
    for n in ("412", "428"):
        op["responses"][n] = {"$ref": "#/components/responses/HostError"}
    op["responses"]["200"]["headers"] = {"ETag": {"schema": S}}
    paths["/api/v1/projects/{projectId}/files"]["get"]["parameters"].append(
        param("type", enum("file", "directory"))
    )
    paths["/api/v1/" + r + "/turns/{turnKey}/process/steps/{stepId}"]["get"]["parameters"].append(
        param("tail", {**I, "minimum": 1, "maximum": 16384})
    )
    for path, default in (("events", "patch"), ("stream", "legacy")):
        paths["/api/v1/" + path]["get"]["parameters"].append(
            param("messageEvents", {**enum("patch","legacy","live"), "default": default})
        )
