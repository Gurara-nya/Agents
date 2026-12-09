"""OpenAPI additions for configurable roles, their workspaces and public process panels."""

from .contract import ANY, NI, NS, B, I, S, arr, enum, nullable, obj, paged, param, ref


def types(s):
    vendor = enum("openai", "google", "deepseek", "manual")
    boolmap = {"type": "object", "additionalProperties": B}
    fields = {
        "name": {"type": "string", "minLength": 1, "maxLength": 80},
        "model": {"type": "string", "minLength": 1, "maxLength": 160},
        "description": {"type": "string", "maxLength": 500},
        "instructions": {"type": "string", "maxLength": 8000},
        "color": {"type": ["string", "null"], "pattern": "^#[0-9a-fA-F]{6}$"},
    }
    s["CreateProfile"] = {
        **obj(
            "name vendor model",
            id={"type": "string", "pattern": "^[a-z][a-z0-9_-]{0,47}$"},
            vendor=vendor,
            **fields,
        ),
        "additionalProperties": False,
    }
    s["PatchProfile"] = {**obj(**fields, archived=B), "minProperties": 1, "additionalProperties": False}
    s["MemberProfile"] = obj(
        "id name model vendor builtin archived revision etag",
        id=S,
        vendor=vendor,
        **fields,
        builtin=B,
        archived=B,
        revision=I,
        etag=S,
    )
    s["WorkspaceAssignment"] = {**obj(projectId=S, relativePath=S, cwd=S), "additionalProperties": False}
    s["Workspace"] = obj(
        "roomId memberId roomProjectId projectId configuredCwd sourceMode available processCwd nativeCwd matchesConfigured evidence revision etag",
        roomId=S,
        memberId=S,
        roomName=S,
        memberName=S,
        roomProjectId=S,
        projectId=NS,
        projectName=NS,
        projectRoot=NS,
        relativePath=S,
        configuredCwd=S,
        displayCwd=S,
        displaySource=enum("native", "lastNative", "process", "configuration"),
        processCwd=NS,
        lastLaunchCwd=NS,
        nativeCwd=NS,
        matchesConfigured={"type": ["boolean", "null"]},
        available=B,
        nativeSessionId=NS,
        checkedAt=NS,
        evidence=enum("configured", "launchArguments", "nativeMetadata", "notReported"),
        sourceMode=enum("roomProject", "assigned", "scribePrivate", "projectReadOnly"),
        revision=I,
        etag=S,
        writable={**B, "description": "当前席位的访问设置是否允许编辑工作文件。"},
    )
    s["Member"]["properties"].update(
        {
            **s["MemberProfile"]["properties"],
            "defaultModel": S,
            "profileEtag": S,
            "workspace": ref("Workspace"),
        }
    )
    s["Scribe"]["properties"].update(latestTurnKey=NS, workspace=ref("Workspace"))
    s["Message"]["properties"]["processRef"] = obj("turnKey defaultCollapsed", turnKey=S, defaultCollapsed=B)
    s["Minute"]["properties"]["gitProjectId"] = NS
    s["Artifact"]["properties"].update(projectId=S, workspaceCwd=S)
    s["Approval"]["properties"].update(turnKey=S, toolItemId=NS)
    s["Runtime"]["properties"]["instances"]["items"]["properties"]["workspace"] = ref("Workspace")
    s["InviteMember"] = {
        **obj(memberId=S, profile=ref("CreateProfile"), workspace=ref("WorkspaceAssignment")),
        "oneOf": [{"required": ["memberId"]}, {"required": ["profile"]}],
        "additionalProperties": False,
    }
    s["ProcessView"] = obj("collapsed groups steps", collapsed=B, groups=boolmap, steps=boolmap)
    s["ProcessViewUpdate"] = {
        **obj(collapsed=B, groups=boolmap, steps=boolmap, reset=B),
        "minProperties": 1,
        "additionalProperties": False,
    }
    s["ProcessGroup"] = obj(
        "id title count states collapsed",
        id=S,
        title=S,
        count=I,
        states={"type": "object", "additionalProperties": I},
        collapsed=B,
    )
    s["ProcessRun"] = obj(
        "turnKey roomId memberId origin state availability defaultCollapsed revision",
        turnKey=S,
        roomId=S,
        memberId=S,
        origin=enum("message", "milestone"),
        sourceId=NS,
        state=S,
        vendor=NS,
        model=NS,
        workspace=nullable(ref("Workspace")),
        startedAt=NS,
        finishedAt=NS,
        durationMs=NI,
        nativeTurnId=NS,
        attempt=NI,
        revision=I,
        limited=B,
        availability=enum("recorded", "legacy", "none"),
        defaultCollapsed=B,
    )
    s["ProcessPanel"] = {
        "allOf": [
            ref("ProcessRun"),
            obj("groups view", groups=arr(ref("ProcessGroup")), view=ref("ProcessView")),
        ]
    }
    s["ProcessStep"] = obj(
        "id group kind title status defaultCollapsed hasDetail detailLength",
        id=S,
        group=S,
        kind=S,
        title=S,
        status=S,
        parentId=NS,
        startedAt=NS,
        finishedAt=NS,
        updatedAt=NS,
        durationMs=NI,
        attributes=ANY,
        hasDetail=B,
        hasText=B,
        detailAvailability=enum("text", "metadataOnly", "none"),
        detailLength=I,
        truncated=B,
        defaultCollapsed=B,
    )
    s["ProcessDetail"] = obj(
        "step text offset total nextOffset", step=ref("ProcessStep"), text=S, offset=I, total=I, nextOffset=NI
    )
    s["ModelDetail"] = obj("id name description", id=S, name=S, description=NS)
    s["ModelCatalog"] = obj(
        "vendor models modelDetails source checkedAt",
        vendor=vendor,
        models=arr(S),
        modelDetails=arr(ref("ModelDetail")),
        source=enum("nativeCatalog", "configuredProfiles"),
        checkedAt=NS,
    )


def events():
    return {
        "member.profile.updated": obj("memberId revision archived", memberId=S, revision=I, archived=B),
        "room.roster.updated": obj(
            "roomId memberId action memberIds",
            roomId=S,
            memberId=S,
            action=enum("added", "removed"),
            memberIds=arr(S),
        ),
        "member.workspace.updated": ref("Workspace"),
        "turn.process.updated": obj(
            "roomId turnKey memberId state revision",
            roomId=S,
            turnKey=S,
            memberId=S,
            state=S,
            revision=I,
            group=NS,
            stepId=NS,
        ),
    }


def routes(add):
    m = "members/{memberId}"
    room = "rooms/{roomId}"
    seat = room + "/members/{memberId}"
    w = seat + "/workspace"
    panel = room + "/turns/{turnKey}/process"
    match = param("If-Match", where="header", required=True, description="原样传回配置响应的 ETag")
    page = (param("offset", I), param("limit", I))
    add(
        "POST",
        "members",
        "createMemberProfile",
        "创建可重复邀请的角色档案",
        ref("MemberProfile"),
        body=ref("CreateProfile"),
        codes=(201,),
    )
    add("GET", m, "getMemberProfile", "查看成员档案与修订号", ref("MemberProfile"))
    add(
        "PATCH",
        m,
        "patchMemberProfile",
        "更新角色显示、职责或默认模型",
        ref("MemberProfile"),
        body=ref("PatchProfile"),
        q=(match,),
    )
    add("DELETE", m, "archiveMemberProfile", "归档未在圆桌使用的自定义角色", ref("MemberProfile"), q=(match,))
    add(
        "GET",
        room + "/members",
        "roomMembers",
        "此桌实际参会成员",
        obj("roomId members", roomId=S, members=arr(ref("Member"))),
    )
    add(
        "POST",
        room + "/members",
        "inviteMember",
        "邀请已有角色或在同一事务中创建并邀请",
        ref("Member"),
        body=ref("InviteMember"),
        codes=(200, 201),
    )
    add("GET", seat, "getRoomMember", "成员的本桌状态与工作区", ref("Member"))
    add("DELETE", seat, "removeRoomMember", "移出圆桌，保留历史会话", q=(match,), codes=(204,))
    add(
        "GET",
        room + "/workspaces",
        "roomWorkspaces",
        "本桌成员及书记员目录总览",
        obj("roomId items", roomId=S, items=arr(ref("Workspace"))),
    )
    add(
        "GET",
        "host/workspaces",
        "hostWorkspaces",
        "跨桌查询角色目录",
        paged(ref("Workspace")),
        q=(*page, param("projectId"), param("memberId")),
    )
    add("GET", w, "getMemberWorkspace", "查看配置、进程目录和原生目录证据", ref("Workspace"))
    add(
        "PUT",
        w,
        "setMemberWorkspace",
        "配置该角色的项目或子目录",
        ref("Workspace"),
        body={**obj(projectId=S, relativePath=S, cwd=S, newSession=B), "additionalProperties": False},
        q=(match,),
    )
    add(
        "POST", w + "/verify", "verifyMemberWorkspace", "按已保存的原生会话 ID 只读核验目录", ref("Workspace")
    )
    add(
        "GET",
        seat + "/past-sessions",
        "listPastMemberSessions",
        "因切换工作区保留的旧原生绑定",
        obj(
            "items",
            items=arr(
                obj(
                    "sessionId model workspace endedAt",
                    sessionId=S,
                    model=S,
                    workspace=ref("Workspace"),
                    endedAt=S,
                )
            ),
        ),
    )
    add(
        "GET",
        "host/runtimes/{vendor}/models",
        "getVendorModels",
        "读取配置或缓存的运行时模型目录",
        ref("ModelCatalog"),
    )
    add(
        "POST",
        "host/runtimes/{vendor}/models/refresh",
        "refreshVendorModels",
        "主动读取厂商模型目录",
        ref("ModelCatalog"),
    )
    add(
        "GET",
        room + "/turns",
        "listProcessRuns",
        "本桌已记录的模型回合和纪要回合",
        paged(ref("ProcessRun")),
        q=(param("memberId"), *page),
    )
    add("GET", panel, "getProcessPanel", "折叠概览及当前设备的展开偏好", ref("ProcessPanel"))
    add(
        "GET",
        panel + "/steps",
        "listProcessSteps",
        "按时间或分组列出步骤摘要",
        paged(ref("ProcessStep")),
        q=(param("group"), *page),
    )
    add(
        "GET",
        panel + "/steps/{stepId}",
        "getProcessDetail",
        "按字符偏移读取一个公开步骤的详情",
        ref("ProcessDetail"),
        q=page,
    )
    add(
        "PATCH",
        panel + "/view",
        "setProcessView",
        "为当前设备保存或重置折叠状态",
        ref("ProcessView"),
        body=ref("ProcessViewUpdate"),
    )
