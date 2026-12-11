"""Public contract extensions shared by discovery, input validation and offline SDKs."""

from .contract import ANY, NI, NS, B, I, S, arr, enum, nullable, obj, param, ref
from .host_insights import ATTENTION_EVENTS

REPORT_STATUSES = ("done", "blocked", "failed", "progress")

PLAN = enum("off", "onWrite", "always")
ISOLATION = enum("shared", "worktree")
PURPOSE = enum("normal", "decision_needed", "blocker", "handoff_to_user")
VENDOR = {"type": "string", "pattern": "^(openai|google|deepseek|manual|acp:[a-z][a-z0-9_-]{0,47})$"}
MATCH = param("If-Match", where="header", required=True)
IDS = arr(S)
COMMENT = obj(
    "path line side severity body",
    path=S,
    line={**I, "minimum": 1},
    side=enum("left", "right"),
    severity=enum("comment", "info", "warning", "error", "blocker", "suggestion"),
    body=S,
    suggestion=S,
    reviewId=S,
)
PLAN_DECISION = obj(
    "decision",
    decision=enum("approve", "revise", "reject"),
    comments={"anyOf": [S, arr({})]},
    expectedVersion=I,
)
AUTOMATION = obj(
    name=S,
    roomId=S,
    timezone=S,
    weekdays=arr({**I, "minimum": 1, "maximum": 7}),
    time=S,
    prompt=S,
    recipients=IDS,
    mode=enum("group", "direct", "relay", "fanout", "discuss"),
    enabled=B,
)
PROFILE = obj(
    id=S,
    name=S,
    executable=S,
    args=IDS,
    readOnlyArgs=nullable(IDS),
    enabled=B,
    termsAcknowledged=B,
    models=IDS,
    loginInstructions=S,
)
ITEM = obj(
    "title",
    id=S,
    title=S,
    summary=S,
    dependsOn=IDS,
    paths=IDS,
    acceptance={"anyOf": [S, obj("argv", argv=IDS), {"type": "null"}]},
)
MEMORY = obj("roomId revision markdown etag", roomId=S, revision=I, markdown=S, etag=S, updatedAt=S)
CONFIDENCE = {"type": ["number", "null"]}
DEBATE_OPTIONS = obj(
    protocol=enum("debate"),
    depth={"anyOf": [{**I, "minimum": 1, "maximum": 6}, enum("quick", "standard", "deep")]},
    moderator=S,
    blind=B,
    devilsAdvocate=enum("auto", "off"),
)
DEBATE_POSITION = obj(
    "stance messageId",
    stance=S,
    arguments=IDS,
    assumptions=IDS,
    confidence=CONFIDENCE,
    wouldChangeMind=S,
    messageId=S,
    round=I,
    phase=S,
    inferred=B,
    at=S,
)
DEBATE_ISSUE = obj(
    "id raisedBy target objection severity status",
    id=S,
    raisedBy=S,
    target=S,
    claim=S,
    objection=S,
    evidence=S,
    severity=enum("blocking", "major", "minor"),
    status=enum("open", "conceded", "defended", "refined", "resolved", "escalated"),
    round=I,
    reraised=I,
    challengeMessageId=S,
    messageIds=IDS,
    answer=nullable(
        obj(outcome=enum("concede", "defend", "refine"), explanation=S, evidence=S, messageId=S, round=I)
    ),
)
DEBATE_VERDICT = obj(
    "recommendation",
    recommendation=S,
    rationale=S,
    consensus=IDS,
    dissent=arr(obj("member argument", member=S, argument=S)),
    openQuestions=IDS,
    confidence=CONFIDENCE,
    needsUser=B,
    messageId=S,
    by=S,
    inferred=B,
    at=S,
)
DEBATE = obj(
    "depth moderator phase round positions issues",
    depth=I,
    moderator=S,
    blind=B,
    devilsAdvocate=enum("auto", "off"),
    phase=enum("position", "challenge", "rebuttal", "verdict", "done"),
    round=I,
    phaseSource=S,
    phaseMembers=IDS,
    advocate=NS,
    positions={"type": "object", "additionalProperties": DEBATE_POSITION},
    history=arr(obj(member=S, round=I, phase=S, stance=S, confidence=CONFIDENCE, messageId=S)),
    issues=arr(DEBATE_ISSUE),
    ready={"type": "object", "additionalProperties": B},
    turns={"type": "object", "additionalProperties": obj(member=S, phase=S, round=I, state=S)},
    verdict=nullable(DEBATE_VERDICT),
    maxTurns=I,
    usedTurns=I,
    startedAt=S,
    finishedAt=S,
)


def types(s):
    s["CreateProfile"]["properties"]["vendor"] = VENDOR
    for v in s.values():
        if "vendor" in v.get("properties", {}) and "enum" in v["properties"]["vendor"]:
            v["properties"]["vendor"] = VENDOR
    for k in ("AgentPatch", "AgentValues"):
        s[k]["properties"].update(planGate=PLAN, isolation=ISOLATION)
    s["Workspace"]["properties"].update(isolation=ISOLATION, worktreeRoot=NS, baseCommit=NS)
    s["BoardItem"]["properties"].update(
        dependsOn=IDS,
        claimedBy=NS,
        claimedAt=NS,
        paths=IDS,
        acceptance=ITEM["properties"]["acceptance"],
        mandate=nullable(ANY),
    )
    for k in ("SendRequest", "Message", "Round", "Task"):
        props = s[k]["properties"]
        if "mode" in props and "enum" in props["mode"] and "board" not in props["mode"]["enum"]:
            props["mode"]["enum"].append("board")
    s["SendRequest"]["properties"].update(
        board=obj(items=arr(ITEM), budget={**I, "minimum": 1, "maximum": 100}),
        workItemId=S,
        discussion=DEBATE_OPTIONS,
    )
    s["DebateState"] = DEBATE
    s["Task"]["properties"].update(protocol=enum("debate"), debate=ref("DebateState"))
    s["Message"]["properties"].update(
        purpose=PURPOSE, systemPurpose=enum("ack", "answer", "result", "attention")
    )
    s["MessagePatch"]["properties"].update(
        purpose=PURPOSE, systemPurpose=enum("ack", "answer", "result", "attention"), toolCall=ref("Tool")
    )
    s["Artifact"]["properties"]["diffBytes"] = I
    s["PermissionOption"] = s["Approval"]["properties"]["options"]["items"]
    s["PermissionOption"]["properties"]["kind"] = enum(
        "allowOnce",
        "allowAlways",
        "rejectOnce",
        "rejectAlways",
        "allowSession",
        "allowPrefix",
        "cancel",
        "cancelled",
        "unknown",
    )
    s["ApprovalRequest"] = s["Approval"]
    s["HostHealth"] = obj(
        "status degraded effects",
        status=enum("ok", "degraded"),
        degraded=arr(
            obj("component failures", component=S, roomId=NS, failures=I, lastError=S, nextRetryAt=NS)
        ),
        effects=ANY,
        roomIssues=arr(obj("roomId component lastError", roomId=S, component=S, lastError=S)),
        hookFailures=I,
    )
    s["HostDiagnostics"] = obj(
        "generatedAt host runtimes recentErrors storage",
        generatedAt=S,
        host=obj("name version python platform", name=S, version=S, python=S, platform=S),
        runtimes=arr(
            obj(
                "vendor binary status recentStderr",
                vendor=S,
                binary=S,
                version=NS,
                status=S,
                recentStderr=IDS,
            )
        ),
        recentErrors=arr(obj("at code source message", at=S, source=S, code=S, message=S)),
        storage=obj("dbBytes attachmentsBytes", dbBytes=I, attachmentsBytes=I),
    )
    s["TurnContext"] = obj(
        "turnKey memberId mode charCount estimatedTokens segments",
        turnKey=S,
        memberId=S,
        mode=S,
        text=S,
        charCount=I,
        estimatedTokens=I,
        budgetTokens=I,
        segments=arr(
            obj(
                "kind title chars",
                kind=S,
                title=S,
                chars=I,
                text=S,
                preview=S,
                messageIds=IDS,
                attachmentIds=IDS,
                minuteIds=IDS,
                focusItemId=NS,
            )
        ),
    )
    s["Attention"] = obj(
        "items counts",
        items=arr(
            obj(
                "id kind priority roomId title",
                id=S,
                kind=S,
                priority=I,
                roomId=S,
                title=S,
                memberId=NS,
                messageId=NS,
                approvalId=NS,
                questionId=NS,
                sourceId=NS,
                createdAt=NS,
            )
        ),
        counts=obj("total approvals questions blockers", total=I, approvals=I, questions=I, blockers=I),
    )
    s["WorkPlan"] = obj(
        "id roomId memberId turnKey steps files risks state revision",
        id=S,
        roomId=S,
        memberId=S,
        turnKey=S,
        steps=IDS,
        files=IDS,
        risks=IDS,
        state=S,
        revision=I,
        scope=ANY,
        followupTurnKey=S,
    )
    s["Review"] = obj(
        "id roomId target reviewerId state turnKey",
        id=S,
        roomId=S,
        target=S,
        reviewerId=S,
        authorId=NS,
        state=S,
        turnKey=S,
        result=S,
        comments=arr(COMMENT),
    )
    s["RoomMemory"] = MEMORY
    s["Usage"] = obj(
        "groups rateLimits limitsStatus",
        groups=arr(
            obj(
                "roomId memberId model day turns totalTokens durationMs",
                roomId=S,
                memberId=S,
                model=S,
                day=S,
                turns=I,
                measuredTurns=I,
                totalTokens=I,
                inputTokens=I,
                outputTokens=I,
                cachedInputTokens=I,
                reasoningOutputTokens=I,
                durationMs=I,
            )
        ),
        rateLimits=nullable(ANY),
        limitsStatus=S,
    )
    s["Automation"] = {
        **AUTOMATION,
        "properties": {**AUTOMATION["properties"], "id": S, "etag": S, "revision": I},
    }
    s["AcpProfile"] = {
        **PROFILE,
        "properties": {**PROFILE["properties"], "vendor": S, "etag": S, "revision": I},
    }
    s["HostSettings"] = obj(
        defaultMembers=IDS,
        scribeModel=S,
        idleMinutes=I,
        contextBudgetTokens=I,
        scribeBatchSeconds=I,
        retentionDays=I,
        retentionTurns=I,
        maxParallel=I,
        ultraMode={**B, "default": False},
        revision=I,
        etag=S,
    )
    s["HostStorage"] = obj(tables=arr(ANY), bytes=I, walBytes=I, sizeSource=S)
    s["WorktreeMerge"] = obj(
        "worktreeRoot branch merged dirty projectDirty conflicts canMerge",
        worktreeRoot=S,
        branch=S,
        baseCommit=S,
        merged=B,
        dirty=B,
        projectDirty=B,
        conflicts=IDS,
        canMerge=B,
    )
    checked = {"ok": B, "problem": NS}
    s["ManualReply"] = obj(
        "turnKey body handoff suggested accepted",
        turnKey=S,
        body=S,
        handoff=obj(
            "to note unknown deliver",
            to=IDS,
            note=S,
            intent=enum("talk", "challenge", "ask"),
            unknown=IDS,
            source=nullable(enum("block", "line", "override")),
            deliver=B,
            reason=NS,
        ),
        suggested=IDS,
        task=nullable(
            obj(
                "runId taskId title kind",
                runId=S,
                runTitle=S,
                taskId=S,
                title=S,
                kind=S,
                access=S,
            )
        ),
        report=nullable(
            obj(
                "status summary source",
                status=enum(*REPORT_STATUSES),
                summary=S,
                risks=IDS,
                needs=IDS,
                artifacts=IDS,
                approved={"type": ["boolean", "null"]},
                failures=NI,
                total=NI,
                source=enum("block", "override", "default"),
            )
        ),
        debate=nullable(
            obj(
                "phase challenges answers",
                phase=NS,
                position=nullable(
                    obj(
                        "stance",
                        stance=S,
                        arguments=IDS,
                        assumptions=IDS,
                        confidence={"type": ["number", "null"]},
                        wouldChangeMind=S,
                        readyToConverge={"type": ["boolean", "null"]},
                        **checked,
                    )
                ),
                challenges=arr(
                    obj(
                        "objection",
                        target=S,
                        targetId=NS,
                        claim=S,
                        objection=S,
                        evidence=S,
                        severity=nullable(enum("blocking", "major", "minor")),
                        issueId=S,
                        **checked,
                    )
                ),
                answers=arr(
                    obj(
                        "issueId",
                        issueId=S,
                        outcome=nullable(enum("concede", "defend", "refine")),
                        explanation=S,
                        evidence=S,
                        **checked,
                    )
                ),
                verdict=nullable(
                    obj(
                        "recommendation",
                        recommendation=S,
                        rationale=S,
                        consensus=IDS,
                        dissent=arr(obj("member argument", member=S, argument=S)),
                        openQuestions=IDS,
                        confidence={"type": ["number", "null"]},
                        needsUser={"type": ["boolean", "null"]},
                        **checked,
                    )
                ),
            )
        ),
        problems=IDS,
        applied=IDS,
        accepted=B,
    )
    s["SteerReceipt"] = obj(
        "turnKey memberId delivered mode",
        turnKey=S,
        memberId=S,
        delivered=B,
        mode=enum("live", "queued_next_turn", "uncertain"),
        messageId=S,
        nextTurnKey=S,
    )
    s["ForkReceipt"] = obj(
        "roomId sourceRoomId fromMessageId copiedMessages",
        roomId=S,
        sourceRoomId=S,
        fromMessageId=S,
        copiedMessages=I,
        partialMessageIds=IDS,
        messageId=S,
    )
    conv = obj("ready total blockingConcerns", ready=I, total=I, blockingConcerns=IDS)
    s["Round"]["properties"]["convergence"] = conv
    s["Task"]["properties"]["convergence"] = conv


def events(e):
    for name in (
        *sorted(ATTENTION_EVENTS),
        "attention.updated",
        "runtime.profile.updated",
        "task.created",
        "workTask.updated",
        "task.item.updated",
        "board.item.claimed",
        "memory.updated",
        "proactive.updated",
        "automation.updated",
        "automation.failed",
        "usage.updated",
        "host.settings.updated",
    ):
        e.setdefault(name, ANY)
    e["message.delta"]["properties"].update(revision=I, updatedAt=S, offset=I)
    e["host.health.updated"] = ref("HostHealth")
    e["plan.submitted"] = e["plan.resolved"] = ref("WorkPlan")


def routes(add, paths, schemas):
    import copy

    r = "rooms/{roomId}"
    m = r + "/members/{memberId}"
    a = "automations"
    p = "host/acp-profiles"
    v = "/api/v1/"

    def route(verb, path, ident, flag, out, body=None, q=()):
        add(verb, path, ident, ident, out, body=body, q=q, extra={"x-capability": flag})
        op = paths[v + path][verb.lower()]
        if MATCH in q:
            op["responses"].update({str(n): {"$ref": "#/components/responses/HostError"} for n in (412, 428)})
        if MATCH in q or ident in (
            "hostSettings",
            "roomMemory",
            "getAutomation",
            "getAcpProfile",
            "getProactive",
        ):
            op["responses"]["200"]["headers"] = {"ETag": {"schema": S}}

    items = lambda t: obj("items", items=arr(t))
    route("GET", "host/health", "hostHealth", "host.health", ref("HostHealth"))
    route("GET", "host/storage", "hostStorage", "host.storage", ref("HostStorage"))
    route("GET", "host/settings", "hostSettings", "host.settings", ref("HostSettings"))
    route(
        "PATCH",
        "host/settings",
        "changeHostSettings",
        "host.settings",
        ref("HostSettings"),
        ref("HostSettings"),
        (MATCH,),
    )
    route("POST", r + "/warm", "warmSeats", "rooms.warm", ANY, obj(memberIds=IDS))
    route("GET", r + "/turns/{turnKey}/context", "turnContext", "turn.context", ref("TurnContext"))
    route(
        "POST",
        m + "/steer",
        "steerTurn",
        "turns.steer",
        ref("SteerReceipt"),
        obj("turnKey text", turnKey=S, text=S, clientMessageId=S),
    )
    route(
        "POST",
        m + "/manual-reply",
        "submitManualReply",
        "members.manualSeat",
        ref("ManualReply"),
        obj(
            "turnKey body",
            turnKey=S,
            body=S,
            dryRun=B,
            deliver=B,
            handoff=obj(
                to=IDS,
                note=S,
                intent={**enum("talk", "challenge", "ask"), "description": "交流 / 质疑 / 求助；不填时沿用回复里交付块写的方式"},
            ),
            report=obj(
                status=enum(*REPORT_STATUSES),
                summary=S,
                risks=IDS,
                needs=IDS,
                artifacts=IDS,
                approved=B,
                failures=I,
                total=I,
            ),
        ),
    )
    route("GET", "attention", "listAttention", "attention", ref("Attention"), q=(param("roomId"),))
    route("POST", r + "/attention/{attentionId}/ack", "ackAttention", "attention", ANY, obj())
    route("GET", r + "/tasks", "listWorkTasks", "board.collaboration", items(ref("Task")))
    route(
        "PATCH",
        r + "/board/focus",
        "setBoardFocus",
        "board.expectedVersion",
        ref("Board"),
        obj(goal=S, focusItemId=NS, expectedVersion=I),
    )
    board = paths[v + r + "/board/items"]["post"]
    board["requestBody"]["content"]["application/json"]["schema"]["properties"].update(ITEM["properties"])
    paths[v + r + "/board/items"]["put"] = {
        **copy.deepcopy(board),
        "operationId": "putBoardItem",
        "x-capability": "board.expectedVersion",
    }
    route("GET", r + "/plans", "listPlans", "plans.gate", items(ref("WorkPlan")))
    for path, ident in (
        ("plans/{planId}/resolve", "resolvePlan"),
        (r + "/plans/{planId}/resolve", "resolveRoomPlan"),
    ):
        route("POST", path, ident, "plans.gate", ref("WorkPlan"), PLAN_DECISION)
    route(
        "POST",
        r + "/reviews",
        "startReview",
        "reviews",
        ref("Review"),
        obj(
            "reviewerId target",
            reviewerId=S,
            target={"anyOf": [S, obj(artifactId=S, turnKey=S, range=S)]},
            focus=IDS,
            authorId=S,
        ),
    )
    route("GET", r + "/reviews", "listReviews", "reviews", items(ref("Review")))
    route("GET", r + "/reviews/{reviewId}", "getReview", "reviews", ref("Review"))
    route(
        "POST",
        r + "/reviews/{reviewId}/forward",
        "forwardComments",
        "reviews",
        ANY,
        obj("commentIds", commentIds=IDS),
    )
    for verb in ("GET", "POST"):
        route(
            verb,
            r + "/artifacts/{artifactId}/comments",
            "listComments" if verb == "GET" else "postComment",
            "reviews",
            items(COMMENT) if verb == "GET" else COMMENT,
            None if verb == "GET" else COMMENT,
        )
    route(
        "POST",
        r + "/fork",
        "forkRoom",
        "rooms.fork",
        ref("ForkReceipt"),
        obj("fromMessageId name", fromMessageId=S, name=S, clientRequestId=S),
    )
    route("GET", m + "/merge", "previewMerge", "workspaces.worktree", ref("WorktreeMerge"))
    route(
        "POST",
        m + "/merge",
        "mergeWorktree",
        "workspaces.worktree",
        ref("WorktreeMerge"),
        obj(action=enum("merge", "abandon", "remove")),
    )
    route("GET", r + "/memory", "roomMemory", "rooms.memory", ref("RoomMemory"))
    route(
        "PUT",
        r + "/memory",
        "putRoomMemory",
        "rooms.memory",
        ref("RoomMemory"),
        obj("markdown", markdown=S),
        (MATCH,),
    )
    route("GET", r + "/memory/proposals", "listMemoryProposals", "rooms.memory", items(ANY))
    route(
        "POST",
        r + "/memory/proposals/{proposalId}/resolve",
        "resolveMemory",
        "rooms.memory",
        ANY,
        obj("decision", decision=enum("approve", "reject")),
    )
    route(
        "GET",
        "usage",
        "getUsage",
        "host.usage",
        ref("Usage"),
        q=tuple(param(k) for k in ("roomId", "from", "to")),
    )
    for base, flag, schema, body, noun, idname in (
        (p, "runtimes.acpProfiles", "AcpProfile", PROFILE, "AcpProfile", "profileId"),
        (a, "host.automations", "Automation", AUTOMATION, "Automation", "automationId"),
    ):
        one = base + "/{" + idname + "}"
        t = ref(schema)
        route("GET", base, "list" + noun + "s", flag, items(t))
        route("POST", base, "create" + noun, flag, t, body)
        route("GET", one, "get" + noun, flag, t)
        route("PATCH", one, "change" + noun, flag, t, body, (MATCH,))
        route("DELETE", one, "delete" + noun, flag, ANY, q=(MATCH,))
        if base == p:
            route("PUT", one, "replaceAcpProfile", flag, t, body, (MATCH,))
    route("GET", r + "/proactive", "getProactive", "host.automations", ANY)
    route(
        "PUT",
        r + "/proactive",
        "setProactive",
        "host.automations",
        ANY,
        obj("mode", mode=enum("off", "observe", "auto")),
        (MATCH,),
    )
    route("GET", r + "/suggestions", "listSuggestions", "host.automations", items(ANY))
    route(
        "POST", r + "/suggestions/{suggestionId}/review", "reviewSuggestion", "host.automations", ANY, obj()
    )
    search = paths[v + r + "/search"]["get"]["responses"]["200"]["content"]["application/json"]
    schemas["SearchResult"] = search["schema"]
    search["schema"] = ref("SearchResult")
    diag = paths[v + "host/diagnostics"]["get"]
    diag["responses"]["200"]["content"]["application/json"]["schema"] = ref("HostDiagnostics")
    for name in ("GET", "PUT"):
        op = paths[v + m + "/approval-rules"][name.lower()]
        op["responses"]["200"]["headers"] = {"ETag": {"schema": S}}
        if name == "PUT":
            op["responses"].update({str(n): {"$ref": "#/components/responses/HostError"} for n in (412, 428)})
