"""Public types for desktop project registration, member settings and parsed messages."""

from .contract import ANY, NS, B, I, S, arr, enum, nullable, obj, paged, param, ref


def types(s):
    s["NativeProject"] = obj(
        "projectId vendor status nativeProjectId",
        projectId=S,
        vendor=enum("openai", "google"),
        status=enum("pending", "ready", "error"),
        nativeProjectId=NS,
        desktopProjectId=NS,
        desktopStatus=enum("registered", "awaitingDesktopRegistration"),
        previousNativeProjectIds=arr(S),
        name=S,
        roots=arr(S),
        checkedAt=S,
        code=NS,
        error=NS,
    )
    s["DesktopSeat"] = obj(
        "roomId memberId projectId vendor status sessionId",
        roomId=S,
        memberId=S,
        projectId=S,
        vendor=S,
        status=enum("pending", "ready", "error"),
        sessionId=NS,
        nativeProjectId=NS,
        nativeVisibility=enum("listed", "afterFirstMessage", "runtimeManaged"),
        desktopAssignment=NS,
        desktopLink=NS,
        checkedAt=S,
        code=NS,
        error=NS,
    )
    s["AgyModeDetail"] = obj("value name description", value=S, name=S, description=NS)
    s["AcpOptionValue"] = obj("value name description", value=S, name=S, description=NS, group=S)
    s["AcpConfigOption"] = obj(
        "id name description type currentValue options",
        id=S,
        name=S,
        description=NS,
        type=S,
        currentValue={"type": ["string", "boolean", "null"]},
        options=arr(ref("AcpOptionValue")),
    )
    s["AgentOptions"] = obj(
        "vendor model modelName reasoningEfforts defaultReasoningEffort accessModes approvalPolicies approvalsReviewers supportsAgentName defaultAgyMode agyModeDetails supportsTurbo extraConfigOptions",
        vendor=S,
        model=S,
        modelName=S,
        defaultAgyMode=NS,
        agyModeDetails=arr(ref("AgyModeDetail")),
        supportsTurbo=B,
        extraConfigOptions=arr(ref("AcpConfigOption")),
        reasoningEfforts=arr(S),
        defaultReasoningEffort=NS,
        accessModes=arr(S),
        approvalPolicies=arr(S),
        approvalsReviewers=arr(S),
        agyModes=arr(S),
        supportsAgentName=B,
    )
    s["AgentValues"] = obj(
        model=S,
        reasoningEffort=NS,
        accessMode=enum("inherit", "read-only", "workspace-write", "danger-full-access"),
        approvalPolicy=nullable(enum("untrusted", "on-request", "never")),
        dshApprovalPolicy=enum("ask", "never"),
        approvalsReviewer=nullable(enum("user", "auto_review")),
        agyMode=NS,
        agyTurbo={**B, "description": "Google 成员请求或实际使用的 Turbo 状态。"},
        skipPermissionsFlag={
            **B,
            "description": "已启动 Agy 进程使用的 --dangerously-skip-permissions 标志。",
        },
        agentName=NS,
        sandboxFlag=B,
        accessEvidence=S,
    )
    preset_id=enum("readOnly","askFirst","autoRules","handsOff","fullAccess")
    s["AgentOptions"]["properties"]["permissionPresets"]=arr(obj("id label description available",id=preset_id,label=S,description=S,available=B,reason=S))
    s["AgentOptions"]["required"].append("permissionPresets")
    s["AgentSettings"] = obj(
        "roomId memberId vendor revision etag requested effective applied lastApplied writeLockHeld restrictedByWriteLock",
        roomId=S,
        memberId=S,
        vendor=S,
        revision=I,
        etag=S,
        model=obj("value source profileDefault verified",value=S,source=enum("seat","profile"),profileDefault=S,verified=B),
        permission=obj("preset summary effective restrictions",preset=preset_id,summary=arr(S),effective=ref("AgentValues"),
                       restrictions=arr(obj("source text",source=enum("planGate","orchestratorTask","scribe","hostGuard"),text=S))),
        requested=ref("AgentValues"),
        effective=ref("AgentValues"),
        applied=nullable(ref("AgentValues")),
        lastApplied=nullable(ref("AgentValues")),
        writeLockHeld={**B, "deprecated": True, "description": "当前设置返回 false。"},
        restrictedByWriteLock={**B, "deprecated": True, "description": "当前设置返回 false。"},
    )
    s["AgentPatch"] = {
        **s["AgentValues"],
        "minProperties": 1,
        "additionalProperties": False,
        "properties": {
            k: v
            for k, v in s["AgentValues"]["properties"].items()
            if k not in ("sandboxFlag", "accessEvidence", "skipPermissionsFlag", "agyTurbo")
        },
    }
    s["AgentSettings"]["required"].extend(["model","permission"])
    s["AgentPatch"]["properties"].update(model=NS,permissionPreset=preset_id)
    s["AgentPatch"]["properties"]["agyTurbo"] = {
        "type": ["boolean", "null"],
        "description": "Google 专用，null 恢复默认 false。书记员不能启用。",
        "x-error-code": "unsupported_setting",
    }
    s["MessagePart"] = obj(
        "kind",
        kind=S,
        id=S,
        start=I,
        end=I,
        lineStart=I,
        lineEnd=I,
        text=S,
        level=I,
        startNumber=I,
        language=S,
        checked=B,
        ordered=B,
        header=B,
        alt=S,
        memberId=S,
        defaultCollapsed=B,
        target=nullable(obj("type url", type=enum("web", "email", "relative", "anchor"), url=S)),
        children=arr(ref("MessagePart")),
    )
    s["ParsedMessage"] = {
        **paged(ref("MessagePart")),
        "properties": {
            **paged(ref("MessagePart"))["properties"],
            "formatVersion": I,
            "roomId": S,
            "messageId": S,
            "etag": S,
            "state": S,
            "attachmentIds": arr(S),
            "processRef": nullable(ANY),
        },
    }
    s["Member"]["properties"].update(agentSettings=ref("AgentSettings"), nativeProject=ref("DesktopSeat"))
    s["ProcessRun"]["properties"]["agentSettings"] = nullable(ref("AgentValues"))


def events():
    return {
        "native.project.updated": ref("NativeProject"),
        "member.settings.updated": ref("AgentSettings"),
        "member.native.updated": ref("DesktopSeat"),
    }


def routes(add):
    proj = "projects/{projectId}/native-projects"
    room = "rooms/{roomId}"
    seat = room + "/members/{memberId}"
    mappings = obj("projectId items", projectId=S, items=arr(ref("NativeProject")))
    add("GET", proj, "nativeProjects", "读取两种运行时的原生项目及桌面登记状态", mappings)
    add(
        "POST",
        proj + "/sync",
        "syncNativeProjects",
        "按项目根目录重查和登记原生项目",
        mappings,
        body={**obj(vendor=enum("openai", "google")), "additionalProperties": False},
    )
    add(
        "POST",
        proj + "/open",
        "openCodexProject",
        "通过官方 Windows 桌面入口打开项目目录",
        obj("projectId path status", projectId=S, path=S, status=S),
        body={**obj(), "additionalProperties": False},
    )
    add(
        "POST",
        room + "/start",
        "startRoom",
        "准备全桌原生项目和成员会话",
        obj(
            "roomId status members projects",
            roomId=S,
            status=enum("ready", "partial"),
            members=arr(ref("DesktopSeat")),
            projects=arr(ref("NativeProject")),
            desktopAction=ANY,
        ),
        body={**obj(openCodex=B), "additionalProperties": False},
    )
    add("GET", seat + "/native", "nativeMember", "查询成员的原生项目、桌面和会话归属", ref("DesktopSeat"))
    add("GET", seat + "/settings", "getAgentSettings", "查询成员设置及原生回读", ref("AgentSettings"))
    add(
        "PATCH",
        seat + "/settings",
        "patchAgentSettings",
        "按版本修改并应用成员的模型及运行策略",
        ref("AgentSettings"),
        body=ref("AgentPatch"),
        q=(param("If-Match", where="header", required=True),),
    )
    add(
        "GET",
        "host/runtimes/{vendor}/models/{model}/options",
        "modelOptions",
        "当前原生模型支持的思考等级、权限和审批",
        ref("AgentOptions"),
        q=(param("refresh", B),),
    )
    add(
        "GET",
        room + "/messages/{messageId}/parts",
        "messageParts",
        "分页读取消息展示节点",
        ref("ParsedMessage"),
        q=(param("offset", I), param("limit", I), param("If-None-Match", where="header")),
    )
