"""Host OpenAPI 3.1 definitions for the frozen orchestration protocol."""

from ..contract import ANY, NI, NS, B, I, S, arr, enum, nullable, obj, param, ref
from .plan import SCHEMA
from .settings import DEFAULTS

STRINGS = arr(S)
POS = {"type": "integer", "minimum": 1}
MODE = enum("auto", "always", "serialize")
STATES = enum("compiling", "draft", "running", "waiting_user", "paused", "done", "stopped", "failed")
SETTINGS = {k: (POS if isinstance(v, int) else S) for k, v in DEFAULTS.items()}
SETTINGS["defaultWorktreeMode"] = MODE
SETTINGS["maxActiveRunsPerRoom"] = {"type": "integer", "minimum": 1, "maximum": 3}
ROOM_SETTINGS = {k: v for k, v in SETTINGS.items() if k != "maxActiveRunsPerRoom"}
PRICE = {"type": ["number", "null"]}


def tool_catalogs():
    from .conductor import allowed

    return {role: allowed(role) for role in ("conductor", "member")}


def fields(**kw):
    return obj(" ".join(kw), **kw)


def body(required="", **kw):
    return {**obj(required, **kw), "additionalProperties": False}


def extend(s, events):
    for key in ("CreateProfile", "PatchProfile", "Member", "MemberProfile", "MemberSummary"):
        s[key]["properties"]["aliases"] = {
            **arr({"type": "string", "minLength": 1, "maxLength": 40}),
            "maxItems": 16,
        }
    s["HostSettings"]["properties"]["orchestrator"] = body(**SETTINGS)
    s["BoardItem"]["properties"].update(runId=NS, orchestratorTaskId=NS, iteration=NI)
    s["SendRequest"]["properties"]["mode"]["enum"].append("orchestrate")
    s["SendRequest"]["properties"]["orchestrate"] = body(
        runId=NS, templateId=NS, autoStart=B, observeOnly=B, worktreeMode=MODE
    )
    s["Snapshot"]["properties"].update(
        activeRuns={**arr(ref("RunSummary")), "maxItems": 10}, runsNextBefore=NS
    )
    s["Attention"]["properties"]["counts"]["properties"].update(decisions=I, orchestrator=I)
    s["Attention"]["properties"]["items"]["items"]["properties"].update(runId=S, userItemId=S, blocking=B)
    s["OrchestratorPlan"] = {k: v for k, v in SCHEMA.items() if k not in ("$id", "$schema")}
    tokens = {
        "turns": I,
        "measuredTurns": I,
        "durationMs": I,
        "inputTokens": I,
        "outputTokens": I,
        "totalTokens": I,
        "cachedInputTokens": I,
        "reasoningOutputTokens": I,
        "estimatedUsd": PRICE,
    }
    s["RunUsage"] = fields(
        **tokens,
        conductorTurns=I,
        byMember=arr(fields(**tokens, memberId=S, actorRole=S, model=S)),
        byTask=arr(obj(taskId=S, iteration=I, ownerId=S, **tokens)),
        byIteration=arr(obj(iteration=I, conductorTurns=I, **tokens)),
    )
    s["Usage"]["properties"]["byRun"] = arr({"allOf": [ref("RunUsage"), fields(runId=S)]})
    sums = {
        "id": S,
        "roomId": S,
        "title": S,
        "state": STATES,
        "observeOnly": B,
        "iteration": I,
        "maxIterations": I,
        "planVersion": I,
        "activeTaskCount": I,
        "doneTaskCount": I,
        "totalTaskCount": I,
        "pendingUserItemCount": I,
        "estimate": nullable(fields(turnsMin=I, turnsMax=I)),
        "turnsUsed": I,
        "maxTurns": I,
        "elapsedMinutes": I,
        "maxMinutes": I,
        "totalTokens": I,
        "estimatedUsd": PRICE,
        "rootMessageId": S,
        "planCardMessageId": NS,
        "createdAt": S,
        "updatedAt": S,
        "finishedAt": NS,
        "revision": I,
        "etag": S,
    }
    s["RunSummary"] = fields(**sums)
    s["RunGrant"] = fields(id=S, argv=STRINGS, workspace=S, grantedAt=S)
    s["RunTask"] = fields(
        taskId=S,
        iteration=I,
        attempt=I,
        ownerId=S,
        state=enum(
            "planned", "waiting_member", "working", "done", "blocked", "failed", "skipped", "uncertain"
        ),
        startedAt=NS,
        finishedAt=NS,
        lastActivityAt=NS,
        lastNudgeAt=NS,
        nudges=I,
        stallFlagged=B,
        turnKey=NS,
        boardItemId=NS,
        worktree=nullable(
            obj(
                isolated=B,
                worktreeRoot=S,
                branch=S,
                baseCommit=S,
                headCommit=S,
                dirty=B,
                mergeState=S,
                conflicts=STRINGS,
            )
        ),
        report=nullable(
            obj(
                at=S,
                status=S,
                summary=S,
                artifacts=STRINGS,
                risks=STRINGS,
                needs=STRINGS,
                failures=I,
                total=I,
                approved=B,
                evidenceStatus=S,
                evidenceWarnings=STRINGS,
            )
        ),
    )
    s["RunUserItem"] = fields(
        id=S,
        kind=S,
        title=S,
        question=S,
        options=STRINGS,
        blocking=B,
        resolved=B,
        answer=NS,
        metadata=ANY,
        createdAt=S,
        resolvedAt=NS,
    )
    s["RunChannel"] = fields(
        id=S,
        members=STRINGS,
        rounds=NI,
        effectiveLimit=I,
        scope=S,
        usedMessages=I,
        usedRounds=I,
        unreadByMember={"type": "object", "additionalProperties": I},
        purpose=S,
    )
    s["RunCheck"] = fields(
        id=S,
        iteration=I,
        argv=STRINGS,
        command=S,
        workspace=S,
        preApproved=B,
        exitCode=I,
        passed=B,
        summary=S,
        outputExcerpt=S,
        at=S,
    )
    s["OrchestratorRun"] = fields(
        **sums,
        plan=nullable(ref("OrchestratorPlan")),
        planEtag=S,
        approvedCheckGrants=arr(ref("RunGrant")),
        checkCandidates=arr(
            fields(id=S, label=S, argv=STRINGS, workspace=S, grantable=B, reason=NS, granted=B)
        ),
        integration=fields(branch=NS, commit=NS, state=S, conflicts=STRINGS),
        tasks=arr(ref("RunTask")),
        channels=arr(ref("RunChannel")),
        checks=arr(ref("RunCheck")),
        discussions=arr(
            fields(id=S, topic=S, members=STRINGS, roundsLimit=I, usedRounds=I, state=S, summary=NS)
        ),
        iterations=arr(
            fields(
                iteration=I,
                startedAt=S,
                finishedAt=NS,
                testsPassed=I,
                testsTotal=I,
                testsFailed=I,
                reviewerId=NS,
                approved=nullable(B),
                reviewSummary=NS,
            )
        ),
        userItems=arr(ref("RunUserItem")),
        notes=arr(fields(id=S, at=S, text=S)),
        budget=fields(
            turnsUsed=I,
            maxTurns=I,
            conductorTurns=I,
            elapsedMinutes=I,
            maxMinutes=I,
            maxParallel=I,
            warningIssued=B,
        ),
        usage=ref("RunUsage"),
        summary=NS,
        memorySyncState=S,
    )
    s["RunLogEntry"] = obj(
        "seq id runId at actor kind title detail",
        seq=I,
        id=S,
        runId=S,
        at=S,
        actor=S,
        kind=S,
        title=S,
        detail=S,
        digest=S,
        tool=S,
        toolArgs=ANY,
        model=S,
        iteration=I,
        taskId=S,
    )
    s["OrchestratorHabits"] = fields(scope=S, roomId=NS, markdown=S, revision=I, etag=S, updatedAt=S)
    s["HabitSuggestion"] = fields(
        id=S, runId=S, roomId=S, scope=S, proposedText=S, reason=S, state=S, createdAt=S
    )
    s["OrchestratorTemplate"] = fields(
        id=S,
        name=S,
        description=S,
        roomId=NS,
        sourceRunId=NS,
        planSkeleton=ref("OrchestratorPlan"),
        tags=STRINGS,
        useCount=I,
        revision=I,
        etag=S,
        createdAt=S,
        updatedAt=S,
    )
    s["OrchestratorSettings"] = fields(
        roomId=S, overrides=obj(**ROOM_SETTINGS), effective=fields(**SETTINGS), revision=I, etag=S
    )
    meta = {"roomId": S, "runId": S, "revision": I}
    events.update(
        {
            "run.created": fields(roomId=S, run=ref("RunSummary")),
            "run.updated": fields(**meta, patch=ANY),
            "run.plan.updated": fields(
                **meta, planVersion=I, planEtag=S, plan=ref("OrchestratorPlan"), actor=S, note=S
            ),
            "run.task.updated": fields(**meta, task=ref("RunTask")),
            "run.channel.updated": fields(**meta, channel=ref("RunChannel")),
            "run.check.recorded": fields(**meta, check=ref("RunCheck")),
            "run.worktree.conflict": fields(
                **meta, memberId=S, branch=S, conflicts=STRINGS, userItem=ref("RunUserItem")
            ),
            "run.user_item.updated": fields(**meta, item=ref("RunUserItem")),
            "run.log": fields(roomId=S, runId=S, entry=ref("RunLogEntry")),
            "orchestrator.habits.updated": obj("habits", roomId=NS, habits=ref("OrchestratorHabits")),
            "orchestrator.template.updated": obj(
                "id", id=S, roomId=NS, template=ref("OrchestratorTemplate"), deleted=B
            ),
            "orchestrator.settings.updated": obj("settings", roomId=NS, settings=ANY),
        }
    )


def routes(add, paths, s):
    base = "rooms/{roomId}/runs"
    detail = base + "/{runId}"
    tag = param("If-Match", S, where="header", required=True)
    run = ref("OrchestratorRun")

    def endpoint(method, path, name, out, request=None, match=False, query=(), code=200, etag=False):
        add(
            method, path, name, name, out, body=request, q=(*query, *((tag,) if match else ())), codes=(code,)
        )
        op = paths["/api/v1/" + path][method.lower()]
        if etag or match and code != 204:
            op["responses"][str(code)]["headers"]["ETag"] = {"schema": S}

    endpoint(
        "GET",
        base,
        "listOrchestratorRuns",
        fields(runs=arr(ref("RunSummary")), nextBefore=NS),
        query=(param("state", enum("all", "active", "finished")), param("limit", I), param("before")),
    )
    endpoint("GET", detail, "getOrchestratorRun", run, etag=True)
    endpoint(
        "GET",
        detail + "/logs",
        "listOrchestratorLogs",
        fields(logs=arr(ref("RunLogEntry")), nextBeforeSeq=NI),
        query=(param("limit", I), param("beforeSeq", I), param("kind")),
    )
    endpoint("GET", detail + "/usage", "getRunUsage", ref("RunUsage"))
    ops = arr(body("op path", op=enum("set", "add", "remove"), path=S, value={}))
    actions = {
        "confirm": (
            body(
                answers={"type": "object", "additionalProperties": S},
                checkIds={**STRINGS, "uniqueItems": True},
                approvedCheckGrants=arr(body("argv", argv={**STRINGS, "minItems": 1}, workspace=S)),
                worktreeMode=MODE,
            ),
            run,
        ),
        "pause": (body(reason=S), run),
        "resume": (body(), run),
        "stop": (body(reason=S, cancelActiveTurns=B), run),
        "plan": (body("ops", ops=ops, note=S), run),
        "tasks/{taskId}/action": (
            body(
                "action iteration",
                action=enum("skip", "retry", "nudge", "reassign", "cancel"),
                iteration=POS,
                attempt=POS,
                ownerId=S,
                instruction=S,
                reason=S,
            ),
            fields(run=run, task=ref("RunTask")),
        ),
        "answers": (
            body(
                "userItemId",
                userItemId=S,
                text=S,
                option=S,
                approve=B,
                extendTurns=POS,
                extendMinutes=POS,
                extendIterations=POS,
            ),
            fields(run=run, item=ref("RunUserItem")),
        ),
        "worktrees/merge": (
            body(
                "action",
                action=enum("preview", "merge", "abandon"),
                target=enum("integration", "workspace"),
                memberId=S,
            ),
            fields(
                run=run,
                target=S,
                integrationCommit=NS,
                results=arr(obj(memberId=S, branch=S, ok=B, state=S, dirty=B, conflicts=STRINGS, error=S)),
            ),
        ),
        "sync-memory": (
            body(mode=enum("propose", "append"), markdown=S),
            obj("run memorySyncState", run=run, memorySyncState=S, proposalId=S),
        ),
    }
    for path, (request, out) in actions.items():
        name = path.replace("tasks/{taskId}/", "task-").replace("/", "-")
        endpoint(
            "PATCH" if path == "plan" else "POST",
            detail + "/" + path,
            "orchestrator-" + name,
            out,
            request,
            True,
        )
    for prefix, label in (("orchestrator", "Host"), ("rooms/{roomId}/orchestrator", "Room")):
        endpoint("GET", prefix + "/habits", "get" + label + "Habits", ref("OrchestratorHabits"), etag=True)
        endpoint(
            "PUT",
            prefix + "/habits",
            "set" + label + "Habits",
            ref("OrchestratorHabits"),
            body("markdown", markdown=S),
            True,
        )
    settings = "rooms/{roomId}/orchestrator/settings"
    endpoint("GET", settings, "getRoomOrchestratorSettings", ref("OrchestratorSettings"), etag=True)
    endpoint(
        "PATCH",
        settings,
        "setRoomOrchestratorSettings",
        ref("OrchestratorSettings"),
        body(**{k: nullable(v) for k, v in ROOM_SETTINGS.items()}),
        True,
    )
    path = "orchestrator/habits/suggestions"
    endpoint(
        "GET",
        path,
        "listHabitSuggestions",
        fields(suggestions=arr(ref("HabitSuggestion"))),
        query=(param("roomId"), param("state")),
    )
    endpoint(
        "POST",
        path + "/{suggestionId}/resolve",
        "resolveHabitSuggestion",
        ref("HabitSuggestion"),
        body("decision", decision=enum("accept", "dismiss"), scope=enum("room", "host")),
    )
    path = "orchestrator/templates"
    template = ref("OrchestratorTemplate")
    props = {
        "name": S,
        "description": S,
        "roomId": NS,
        "tags": STRINGS,
        "planSkeleton": ref("OrchestratorPlan"),
    }
    endpoint(
        "GET", path, "listOrchestratorTemplates", fields(templates=arr(template)), query=(param("roomId"),)
    )
    endpoint(
        "POST",
        path,
        "createOrchestratorTemplate",
        template,
        body("name", sourceRunId=NS, **props),
        code=201,
        etag=True,
    )
    endpoint("PATCH", path + "/{templateId}", "editOrchestratorTemplate", template, body(**props), True)
    endpoint("DELETE", path + "/{templateId}", "deleteOrchestratorTemplate", None, match=True, code=204)
    paths["/api/v1/usage"]["get"]["parameters"].append(param("runId"))
    result = paths["/api/v1/rooms/{roomId}/messages"]["post"]["responses"]["202"]["content"][
        "application/json"
    ]["schema"]
    result["properties"]["run"] = ref("RunSummary")
    for spec in [
        s["Automation"],
        *[
            paths["/api/v1/" + p][m]["requestBody"]["content"]["application/json"]["schema"]
            for p, m in (("automations", "post"), ("automations/{automationId}", "patch"))
        ],
    ]:
        modes = spec["properties"]["mode"]["enum"]
        if "orchestrate_observe" not in modes:
            modes.append("orchestrate_observe")
