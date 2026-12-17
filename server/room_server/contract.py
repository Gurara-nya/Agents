"""OpenAPI 3.1 contract shared by the running host and the offline handoff."""

import re
from functools import lru_cache

from .version import HOST_VERSION

S = {"type": "string"}
I = {"type": "integer"}
N = {"type": "number"}
B = {"type": "boolean"}
NS = {"type": ["string", "null"]}
NI = {"type": ["integer", "null"]}
ANY = {"type": "object"}
BIN = {"type": "string", "format": "binary"}


def ref(n):
    return {"$ref": "#/components/schemas/" + n}


def arr(t):
    return {"type": "array", "items": t}


def obj(required="", **fields):
    d = {"type": "object", "properties": fields}
    if required:
        d["required"] = required.split()
    return d


def enum(*v):
    return {"type": "string", "enum": list(v)}


def nullable(t):
    return {"anyOf": [t, {"type": "null"}]}


def paged(t):
    return obj("items offset total nextOffset", items=arr(t), offset=I, total=I, nextOffset=NI)


def param(name, schema=S, *, where="query", required=False, description=""):
    return {"name": name, "in": where, "required": required, "schema": schema, "description": description}


@lru_cache(maxsize=1)
def specification():
    ids = arr(S)
    schemas = {}

    def r(n):
        return ref(n)

    def rs(n):
        return arr(r(n))

    schemas.update(
        Error=obj("error code details requestId", error=S, code=S, details=ANY, requestId=S),
        Host=obj(
            "appId name version protocol runtimes", appId=S, name=S, version=S, protocol=I, runtimes=ids
        ),
        Capabilities=obj(
            "hostVersion apiVersion features limits previewFormats git projectsHome localClient",
            localClient={
                **B,
                "description": "仅当前请求的实际对端及 Host 均为回环，且未携带代理转发头时为 true。",
            },
            apiVersion=S,
            hostVersion=S,
            features={
                **ids,
                "description": "agy.turbo 表示支持 Agy Turbo 启动参数，agy.richOptions 表示模型目录和选项有展示元数据。",
            },
            projectsHome=S,
            git=obj("embedded cliAvailable defaultBranch", embedded=B, cliAvailable=B, defaultBranch=S),
            limits={"type": "object", "additionalProperties": I},
            previewFormats={"type": "object", "additionalProperties": ids},
        ),
        GitState=obj(
            "branch lastCommit dirtyCount",
            branch=S,
            lastCommit=S,
            dirtyCount=I,
            writeLockRoomId={
                **NS,
                "deprecated": True,
                "description": "当前状态返回 null，旧事件可能含有历史值。",
            },
            writeLockMemberId={
                **NS,
                "deprecated": True,
                "description": "当前状态返回 null，旧事件可能含有历史值。",
            },
            updatedAt=S,
        ),
        Room=obj(
            "id projectId name memberIds sessions",
            id=S,
            projectId=S,
            name=S,
            memberIds=ids,
            sessions={"type": "object", "additionalProperties": S},
            unread=I,
            active=B,
            lastAt=NS,
            lastPreview=NS,
            createdAt=S,
        ),
        Project=obj("id name path git rooms", id=S, name=S, path=S, git=r("GitState"), rooms=rs("Room")),
        Member=obj(
            "id name vendor model status",
            id=S,
            name=S,
            vendor=enum("openai", "google", "deepseek", "manual"),
            model=S,
            status=S,
            roomId=S,
            queued=I,
            modelVerified=B,
            activity=NS,
            unavailableReason=NS,
            turnKey=NS,
        ),
        Tool=obj("id title kind status", id=S, title=S, kind=S, status=S, detail=S),
        Message=obj(
            "id roomId authorId body state to",
            id=S,
            roomId=S,
            authorId=S,
            body=S,
            to=ids,
            replyToId=NS,
            createdAt=S,
            state=enum("streaming", "done", "failed", "cancelled", "uncertain"),
            kind=enum("chat", "event"),
            toolCalls=rs("Tool"),
            attachmentIds=ids,
            artifactIds=ids,
            deliveries={"type": "object", "additionalProperties": S},
            meta=ANY,
        ),
        Task=obj(
            "id roomId goal status",
            id=S,
            roomId=S,
            mode=S,
            goal=S,
            ownerId=S,
            participantIds=ids,
            handoffs=I,
            handoffLimit=I,
            holderId=NS,
            status=S,
            criteria=arr(obj("text done", text=S, done=B)),
            chain=arr(obj("at messageId", at=S, messageId=S, **{"from": S, "to": S})),
        ),
        BoardItem=obj(
            "id roomId title status",
            id=S,
            roomId=S,
            title=S,
            status=enum("todo", "doing", "review", "blocked", "done"),
            ownerId=NS,
            summary=S,
            priority=I,
            artifactIds=ids,
            updatedBy=S,
            updatedAt=S,
            version=I,
        ),
        Board=obj(
            "roomId projectId items goal git version",
            roomId=S,
            projectId=S,
            items=rs("BoardItem"),
            goal=S,
            git=r("GitState"),
            focusItemId=NS,
            version=I,
            updatedAt=S,
        ),
        Minute=obj(
            "id roomId seq milestoneId alignedAt track kind title bullets",
            id=S,
            roomId=S,
            seq=I,
            milestoneId=S,
            alignedAt=S,
            track=enum("participant", "scribe", "user"),
            kind=enum("decision", "handoff", "progress", "risk", "artifact"),
            authorId=S,
            title=S,
            bullets=ids,
            refMessageIds=ids,
            boardItemId=NS,
            gitRef=NS,
            createdAt=S,
        ),
        Milestone=obj(
            "milestoneId alignedAt",
            milestoneId=S,
            alignedAt=S,
            kind=S,
            userEntries=rs("Minute"),
            participantEntries=rs("Minute"),
            scribeEntries=rs("Minute"),
        ),
        Scribe=obj(
            "id model status pending",
            id=S,
            roomId=S,
            model=S,
            status=S,
            pending=I,
            error=NS,
            lastAlignedAt=NS,
        ),
        Artifact=obj(
            "id roomId title kind authorId",
            id=S,
            roomId=S,
            title=S,
            kind=enum("patch", "file", "tests"),
            authorId=S,
            createdAt=S,
            path=S,
            sha256=S,
            attachmentId=S,
            summary=S,
            diff=S,
            additions=I,
            deletions=I,
            status=S,
        ),
        Approval=obj(
            "id roomId memberId action options",
            id=S,
            roomId=S,
            memberId=S,
            action=S,
            detail=S,
            cwd=NS,
            changes=arr(ANY),
            grantRoot=NS,
            options=arr(
                obj(
                    "id label kind",
                    id=S,
                    label=S,
                    kind={
                        **S,
                        "description": "Agy 保留运行时提供的 allowOnce、allowAlways、rejectOnce、rejectAlways。审批提交使用 id。",
                    },
                )
            ),
            resolvedOptionId=NS,
            createdAt=S,
        ),
        Snapshot=obj(
            "room messages cursor members board scribe minutes artifacts approvals",
            room=r("Room"),
            messages=rs("Message"),
            cursor=I,
            members=rs("Member"),
            task=nullable(r("Task")),
            board=r("Board"),
            scribe=r("Scribe"),
            minutes=rs("Minute"),
            artifacts=rs("Artifact"),
            approvals=rs("Approval"),
        ),
        Bootstrap=obj(
            "cursor projects members approvals",
            cursor=I,
            projects=rs("Project"),
            members=rs("Member"),
            approvals=rs("Approval"),
        ),
        Runtime=obj(
            "id name available instances",
            id=S,
            name=S,
            version=S,
            path=S,
            available=B,
            error=S,
            instances=arr(obj("roomId memberId pid", roomId=S, memberId=S, pid=I, sessionId=NS)),
        ),
        NativeSession=obj(
            "id title cwd vendor state",
            id=S,
            title=S,
            cwd=S,
            vendor=S,
            state=S,
            updatedAt={"type": ["string", "integer", "null"]},
            roomId=S,
            memberId=S,
        ),
        HistoryEntry=obj("index role text hash", index=I, role=S, text=S, hash=S, turnId=S),
        Entry=obj(
            "path name type size modifiedAt etag",
            path=S,
            name=S,
            type=enum("directory", "file"),
            size=NI,
            modifiedAt=S,
            etag=NS,
            previewKind=S,
        ),
        Trash=obj("id entry deletedAt", id=S, entry=r("Entry"), deletedAt=S),
        Attachment=obj(
            "id roomId name size sha256 etag mime previewKind createdAt",
            id=S,
            roomId=S,
            name=S,
            size=I,
            sha256=S,
            etag=S,
            mime=S,
            previewKind=S,
            createdAt=S,
        ),
        Links=obj("preview content view-link", preview=S, content=S, render=S, **{"view-link": S}),
        ViewLink=obj("url expiresIn etag", url=S, expiresIn=I, etag=S),
        GitChange=obj("path staged working", path=S, staged=NS, working=NS),
        GitChanges={
            **paged(r("GitChange")),
            "properties": {
                **paged(r("GitChange"))["properties"],
                "branch": NS,
                "head": NS,
                "indexVersion": S,
            },
            "required": ["items", "offset", "total", "nextOffset", "head", "branch", "indexVersion"],
        },
        GitCommit=obj("sha parents author at message", sha=S, parents=ids, author=S, at=S, message=S),
        GitDiff=obj(
            "path scope diff binary changed truncated",
            path=S,
            scope=enum("working", "staged"),
            diff=NS,
            binary=B,
            changed=B,
            truncated=B,
        ),
        PairRequest=obj("code", code={"type": "string", "pattern": "^[0-9]{6}$"}, deviceName=S, platform=S),
        SendRequest=obj(
            "clientMessageId mode",
            clientMessageId=S,
            body=S,
            mode=enum("group", "direct", "fanout", "discuss", "relay"),
            recipients=ids,
            replyToId=NS,
            attachmentIds={"type": "array", "items": S, "maxItems": 16, "uniqueItems": True},
            allowMemberCalls={**B, "default": True, "description": "对话发言是否允许席位互相点名"},
            relay=obj(handoffLimit=I, doneWhen=S),
        ),
        InitProject=obj(name=S, path=S, initialBranch=S, allowNonEmpty=B),
        HostDirectory=obj(
            "name path git projectId",
            name=S,
            path=S,
            git={**B, "description": "这个文件夹本身是 Git 仓库（可以直接打开为项目）"},
            projectId={**NS, "description": "已经登记为项目时的项目 ID"},
        ),
        HostDirectoryShortcut=obj(
            "label path kind",
            label=S,
            path=S,
            kind=enum("home", "folder", "projectsHome", "project", "drive"),
        ),
        HostDirectories=obj(
            "path parent separator git projectId items truncated shortcuts",
            path={**S, "description": "当前目录的绝对路径；空字符串表示“常用位置与磁盘”"},
            parent={**NS, "description": "上一级目录；空字符串表示回到常用位置与磁盘，null 表示已在最上层"},
            separator=S,
            git=B,
            projectId=NS,
            items=rs("HostDirectory"),
            truncated={**B, "description": "子文件夹超过 1000 个时只返回前 1000 个"},
            shortcuts=rs("HostDirectoryShortcut"),
        ),
        FileEvent=obj(
            "projectId operation paths",
            projectId=S,
            operation=enum("write", "mkdir", "move", "copy", "trash", "restore", "refresh"),
            paths=ids,
        ),
    )
    schemas["InitProject"]["anyOf"] = [{"required": ["name"]}, {"required": ["path"]}]
    common = {"name": S, "size": I, "mime": S, "etag": S, "links": r("Links")}
    schemas["Preview"] = {"oneOf": [], "discriminator": {"propertyName": "kind", "mapping": {}}}
    preview_fields = {
        "text": {"text": S, "encoding": S, "offset": I, "nextOffset": NI, "truncated": B},
        "code": {"text": S, "encoding": S, "language": S, "offset": I, "nextOffset": NI, "truncated": B},
        "markdown": {"text": S, "encoding": S, "offset": I, "nextOffset": NI, "truncated": B},
        "diff": {"text": S, "encoding": S, "offset": I, "nextOffset": NI, "truncated": B},
        "table": {"rows": arr(ids), "encoding": S, "offset": I, "nextOffset": NI, "truncated": B},
        "document": {
            "blocks": arr(obj("type", type=enum("paragraph", "tableRow"), text=S, cells=ids)),
            "offset": I,
            "total": I,
            "nextOffset": NI,
        },
        "workbook": {
            "sheet": I,
            "sheets": ids,
            "rows": arr(obj("number cells", number=I, cells=ids)),
            "offset": I,
            "nextOffset": NI,
            "total": I,
        },
        "slides": {"page": I, "pages": I, "paragraphs": ids, "truncated": B},
        "pdf": {"page": I, "pages": I, "width": N, "height": N, "text": S, "truncated": B},
        "image": {"width": I, "height": I, "format": S, "frames": I},
        "audio": {"seekable": B, "playback": S},
        "video": {"seekable": B, "playback": S},
        "archive": {
            "entries": arr(
                obj("name size compressedSize directory", name=S, size=I, compressedSize=I, directory=B)
            ),
            "offset": I,
            "total": I,
            "nextOffset": NI,
        },
        "binary": {"downloadOnly": B},
    }
    for kind, fields in preview_fields.items():
        key = kind.title() + "Preview"
        schemas[key] = obj(
            "kind name size mime etag links " + " ".join(fields), kind={"const": kind}, **common, **fields
        )
        schemas["Preview"]["oneOf"].append(r(key))
        if kind in ("text", "code", "markdown", "diff"):
            schemas[key]["properties"]["startLine"] = {**I, "minimum": 1}
        schemas["Preview"]["discriminator"]["mapping"][kind] = "#/components/schemas/" + key
    from . import (
        autocomplete_contract,
        collaboration_contract,
        desktop_contract,
        flow_contract,
        member_contract,
        reliability_contract,
        timeline_contract,
    )

    member_contract.types(schemas)
    autocomplete_contract.types(schemas)
    desktop_contract.types(schemas)
    timeline_contract.types(schemas)
    flow_contract.types(schemas)
    reliability_contract.types(schemas)
    collaboration_contract.types(schemas)
    events = {
        "project.updated": r("Project"),
        "project.git_updated": obj("projectId git", projectId=S, git=r("GitState")),
        "project.files.changed": r("FileEvent"),
        "message.created": r("Message"),
        "message.delta": obj("roomId messageId text", roomId=S, messageId=S, text=S),
        "member.updated": r("Member"),
        "room.updated": r("Room"),
        "room.activity.updated": obj("roomId active", roomId=S, active=B),
        "task.updated": r("Task"),
        "board.updated": r("Board"),
        "minutes.appended": r("Minute"),
        "scribe.updated": r("Scribe"),
        "artifact.created": r("Artifact"),
        "attachment.created": r("Attachment"),
        "attachment.removed": obj("roomId id", roomId=S, id=S),
        "approval.requested": r("Approval"),
        "approval.resolved": obj("roomId approvalId optionId", roomId=S, approvalId=S, optionId=S),
    }
    events.update(member_contract.events())
    events["autocomplete.settings.updated"] = ref("AutocompleteSettings")
    events.update(desktop_contract.events())
    timeline_contract.events(events)
    reliability_contract.events(events)
    collaboration_contract.events(events)
    events["turn.process.updated"]["properties"]["changed"]["items"]["properties"]["textGeneration"] = I
    from .orchestrator import contract as orchestrator_contract

    orchestrator_contract.extend(schemas, events)
    schemas["Event"] = {
        "oneOf": [
            obj("seq type data", seq=I, type={"const": name}, data=model, createdAt=S)
            for name, model in events.items()
        ]
        + [obj("seq type", seq=I, type={"const": "resync"})]
    }
    paths = {}

    def add(
        method,
        path,
        ident,
        summary,
        out=None,
        *,
        body=None,
        q=(),
        codes=(200,),
        mime="application/json",
        input_mime="application/json",
        auth=True,
        extra=None,
    ):
        full = "/api/v1/" + path if path != "/mcp" else path
        params = [param(n, where="path", required=True) for n in re.findall(r"\{([^}]+)\}", full)] + list(q)
        limit_bounds = {
            "listFiles": (100, 500),
            "listTrash": (60, 200),
            "listArtifacts": (60, 200),
            "listAttachments": (60, 200),
            "gitChanges": (100, 500),
            "gitLog": (50, 200),
            "roomSnapshot": (80, 500),
            "listMessages": (80, 500),
            "listRounds": (30, 100),
            "getRoundFlow": (100, 500),
            "listTurnFiles": (50, 200),
            "getTurnFilePatch": (4096, 16384),
            "searchRoom": (20, 100),
            "listOrchestratorRuns": (30, 100),
            "listOrchestratorLogs": (100, 500),
            "getEvents": (200, 500),
            "hostWorkspaces": (50, 200),
            "listProcessRuns": (50, 200),
            "listProcessSteps": (50, 200),
            "getProcessDetail": (4096, 16384),
        }
        params = [{**p, "schema": dict(p["schema"])} for p in params]
        for p in params:
            if p["in"] != "query":
                continue
            name = p["name"]
            schema = p["schema"]
            if name == "limit":
                default, maximum = limit_bounds.get(ident, (40, 100))
                schema.update(default=default, minimum=1, maximum=maximum)
            elif name == "offset" and ident == "getProcessDetail":
                schema.update(default=0, minimum=0, maximum=65536)
            elif name == "offset" and ident == "listProcessSteps":
                schema.update(default=0, minimum=0, maximum=10000)
            elif name == "offset":
                schema.update(default=0, minimum=0, maximum=100000 if ident == "gitLog" else 5000000)
            elif name == "page":
                schema.update(default=0, minimum=0, maximum=100000)
            elif name == "edge":
                schema.update(default=768, minimum=32, maximum=1600)
            elif name == "cursor" and schema.get("type") == "integer":
                schema.update(default=0, minimum=0)
            elif name == "encoding":
                schema["enum"] = [
                    "utf-8",
                    "utf-8-sig",
                    "utf-16",
                    "utf-16-le",
                    "utf-16-be",
                    "gb18030",
                    "windows-1252",
                ]
        op = {
            "operationId": ident,
            "summary": summary,
            "tags": [("MCP" if path == "/mcp" else path.split("/")[0])],
            "parameters": params,
            "responses": {},
        }
        if not auth:
            op["security"] = []
        elif auth == "member":
            op["security"] = [{"memberBearer": []}]
        if body is not None:
            op["requestBody"] = {"required": True, "content": {input_mime: {"schema": body}}}
        for code in codes:
            resp = {
                "description": {
                    101: "WebSocket protocol upgrade",
                    200: "OK",
                    201: "Created",
                    202: "Accepted",
                    204: "No Content",
                    206: "Partial Content",
                    304: "Not Modified",
                }[code]
            }
            if out is not None and code not in (204, 304, 101) and method != "HEAD":
                types = (
                    [mime]
                    if mime != "application/octet-stream"
                    else [mime, "image/*", "video/*", "audio/*", "application/pdf"]
                )
                resp["content"] = {t: {"schema": out} for t in types}
            if method == "HEAD" or mime in ("application/octet-stream", "image/png"):
                resp["headers"] = {
                    k: {"schema": S} for k in ("ETag", "Content-Type", "Content-Length", "X-Request-Id")
                }
                if mime == "application/octet-stream":
                    resp["headers"].update(
                        {k: {"schema": S} for k in ("Content-Range", "Accept-Ranges", "Content-Disposition")}
                    )
            response_headers = resp.setdefault("headers", {})
            response_headers["X-Request-Id"] = {"schema": S}
            if ident in (
                "statFile",
                "uploadProjectFile",
                "saveText",
                "createMemberProfile",
                "getMemberProfile",
                "patchMemberProfile",
                "archiveMemberProfile",
                "inviteMember",
                "getMemberWorkspace",
                "setMemberWorkspace",
                "getAgentSettings",
                "patchAgentSettings",
                "messageParts",
            ):
                response_headers["ETag"] = {"schema": S}
            if mime == "image/png":
                response_headers["X-Source-ETag"] = {"schema": S}
            op["responses"][str(code)] = resp
        err_ref = {"$ref": "#/components/responses/HostError"}
        op["responses"]["default"] = err_ref
        errors = {400, 403}
        if auth or path.startswith("views/"):
            errors.add(401)
        if "{" in path:
            errors.add(404)
        if method in ("POST", "PUT", "PATCH", "DELETE"):
            errors.add(409)
        if body is not None or path.endswith(("preview", "render")):
            errors.add(413)
        if path.endswith(("preview", "render")):
            errors.update((415, 422))
        if (
            path.endswith(("/content", "/view-link", "/entry", "/text", "/move", "/copy", "/from-project"))
            or path.startswith("views/")
            or path.startswith("projects/")
            and "/git/" in path
        ):
            errors.update((412, 428))
        if mime == "application/octet-stream":
            errors.add(416)
        if any(p["in"] == "header" and p["name"] == "If-Match" for p in params):
            errors.update((412, 428))
        for status in errors:
            op["responses"][str(status)] = (
                {"$ref": "#/components/responses/RangeError"} if status == 416 else err_ref
            )
        if extra:
            op.update(extra)
        paths.setdefault(full, {})[method.lower()] = op

    page = (param("offset", I), param("limit", I))
    filep = param("path", required=True)
    before = (param("before"), param("limit", I))
    previewq = (param("page", I), param("offset", I), param("limit", I), param("encoding"), param("line", {**I, "minimum": 1, "maximum": 5000000}))
    match = param("If-Match", where="header", required=True, description="原样传回当前双引号 ETag")
    pre = (
        param("If-Match", where="header"),
        param("If-None-Match", where="header", description="新建使用 *"),
    )
    rawq = (
        param("Range", where="header"),
        param("If-Range", where="header"),
        param("If-None-Match", where="header"),
        param("disposition", enum("inline", "attachment")),
    )
    proj = "projects/{projectId}"
    room = "rooms/{roomId}"
    role = room + "/members/{memberId}"
    f = proj + "/files"
    at = room + "/attachments"
    ar = room + "/artifacts"
    add("GET", "health", "health", "探测宿主", r("Host"), auth=False)
    add(
        "POST",
        "pair",
        "pairDevice",
        "配对设备",
        obj("deviceId deviceToken", deviceId=S, deviceToken=S),
        body=r("PairRequest"),
        auth=False,
    )
    add("GET", "device", "getDevice", "检查调用设备", obj("deviceId", deviceId=S))
    add("DELETE", "device", "revokeDevice", "解除本设备配对", codes=(204,))
    add("GET", "capabilities", "capabilities", "获得格式、功能、限额与默认项目目录", r("Capabilities"))
    add("GET", "openapi.json", "getOpenApi", "本机接口规范", ANY)
    add("GET", "bootstrap", "bootstrap", "加载应用快照", r("Bootstrap"))
    add(
        "GET",
        "members",
        "listMembers",
        "查看角色",
        obj("members", members=rs("Member")),
        q=(param("roomId"), param("includeArchived", B)),
    )
    add("GET", "host/runtimes", "listRuntimes", "运行时与受管实例", obj("runtimes", runtimes=rs("Runtime")))
    add(
        "GET",
        "host/directories",
        "browseHostDirectories",
        "浏览主机上的文件夹（只列文件夹），供远程设备选择项目或工作目录；path 为空时返回常用位置与磁盘",
        r("HostDirectories"),
        q=(param("path", description="主机上的绝对路径；为空时返回常用位置与磁盘"), param("hidden", B)),
    )
    add(
        "GET",
        "host/sessions",
        "listSessions",
        "原生会话目录",
        obj("sessions nextCursor", sessions=rs("NativeSession"), nextCursor=NS),
        q=(param("vendor", enum("openai", "google", "deepseek")), param("q"), param("cursor"), param("archived", B)),
    )
    add("GET", "projects", "listProjects", "所有项目", obj("projects", projects=rs("Project")))
    add(
        "POST",
        "projects",
        "registerProject",
        "登记已存在的 Git 工作树",
        r("Project"),
        body=obj("path", path=S, name=S),
    )
    add(
        "POST",
        "projects/init",
        "initProject",
        "创建本地 Git 仓库并登记",
        obj("project initialized", project=r("Project"), initialized=B),
        body=r("InitProject"),
        codes=(200, 201),
    )
    add("GET", proj, "getProject", "单个项目", r("Project"))
    add("GET", proj + "/rooms", "listRooms", "项目圆桌", obj("rooms", rooms=rs("Room")))
    add(
        "POST",
        proj + "/rooms",
        "createRoom",
        "创建专题圆桌",
        r("Room"),
        body=obj("name", name=S, goal=S, memberIds=ids),
        codes=(201,),
    )
    add("POST", proj + "/git", "refreshGit", "刷新共享 Git 状态", r("GitState"))
    add(
        "POST",
        proj + "/git/lock",
        "setWriter",
        "兼容旧客户端，返回当前 Git 状态",
        r("GitState"),
        body=obj("memberId", roomId=S, memberId=NS),
        extra={
            "deprecated": True,
            "description": "成员依据自己的访问设置编辑。调用此端点对权限和会话均无影响。",
        },
    )
    g = proj + "/git/"
    add("GET", g + "changes", "gitChanges", "分支、暂存与工作树变更", r("GitChanges"), q=page)
    add(
        "GET",
        g + "log",
        "gitLog",
        "本地提交历史",
        obj("items offset nextOffset", items=rs("GitCommit"), offset=I, nextOffset=NI),
        q=page,
    )
    add(
        "GET",
        g + "diff",
        "gitDiff",
        "单个文件的差异",
        r("GitDiff"),
        q=(filep, param("scope", enum("working", "staged"))),
    )
    for op in ("stage", "unstage"):
        add(
            "POST",
            g + op,
            op + "Files",
            "更新明确选中文件的暂存状态",
            obj("head indexVersion paths", head=NS, indexVersion=S, paths=ids),
            body=obj("expectedHead indexVersion paths", expectedHead=NS, indexVersion=S, paths=ids),
        )
    add(
        "POST",
        g + "commits",
        "commitIndex",
        "提交暂存区到本地分支",
        obj("sha head branch indexVersion", sha=S, head=S, branch=S, indexVersion=S),
        body=obj(
            "expectedHead indexVersion message author",
            expectedHead=NS,
            indexVersion=S,
            message=S,
            author=obj("name email", name=S, email=S),
        ),
        codes=(201,),
    )
    add(
        "GET",
        f,
        "listFiles",
        "列出目录内容",
        obj(
            "items offset nextOffset total path",
            items=rs("Entry"),
            path=S,
            total=I,
            offset=I,
            nextOffset=NI,
        ),
        q=(param("path"), param("q"), *page),
    )
    add(
        "GET",
        f + "/search",
        "searchFiles",
        "按名称或路径模糊搜索项目文件（输入框路径补全、快速打开）。q 为空时按修改时间返回最近的文件；"
        "跳过 Git 内部目录、嵌套仓库、依赖与构建目录，并遵守 .gitignore",
        obj(
            "query path mode items total scanned truncated",
            query=S,
            path=S,
            mode=enum("match", "recent"),
            items=rs("Entry"),
            total=I,
            scanned=I,
            truncated=B,
        ),
        q=(
            param("q", description="空格分隔多个关键词时需全部命中；含 / 时按路径匹配"),
            param("path", description="只在这个项目相对目录下搜索"),
            param("type", enum("file", "directory")),
            param("limit", I),
        ),
    )
    add("GET", f + "/entry", "statFile", "获取文件或目录及其 ETag", r("Entry"), q=(param("path"),))
    add(
        "PUT",
        f + "/content",
        "uploadProjectFile",
        "流式新建或覆盖项目文件",
        r("Entry"),
        body=BIN,
        input_mime="application/octet-stream",
        q=(filep, *pre),
        codes=(200, 201),
    )
    add(
        "PUT",
        f + "/text",
        "saveText",
        "按编码保存编辑内容",
        r("Entry"),
        body=obj("text", text=S, encoding=S),
        q=(filep, *pre),
        codes=(200, 201),
    )
    add(
        "POST",
        f + "/directories",
        "makeDirectory",
        "新建目录",
        r("Entry"),
        body=obj("path", path=S),
        codes=(201,),
    )
    for op, code in (("move", 200), ("copy", 201)):
        add(
            "POST",
            f + "/" + op,
            op + "Entry",
            "重命名或移动" if op == "move" else "复制文件或目录",
            r("Entry"),
            body=obj("from to", **{"from": S, "to": S}),
            q=(match,),
            codes=(code,),
        )
    add("DELETE", f + "/entry", "trashEntry", "移动到项目回收区", r("Trash"), q=(filep, match))
    add("GET", f + "/trash", "listTrash", "查看回收区", paged(r("Trash")), q=page)
    add(
        "POST",
        f + "/trash/{trashId}/restore",
        "restoreEntry",
        "恢复，可以指定新路径",
        r("Entry"),
        body=obj(path=S),
    )
    paths["/api/v1/" + f + "/trash/{trashId}/restore"]["post"]["requestBody"]["required"] = False
    add(
        "POST",
        at,
        "uploadAttachment",
        "上传不可变圆桌附件",
        r("Attachment"),
        body=BIN,
        input_mime="application/octet-stream",
        q=(param("name", required=True),),
        codes=(200, 201),
    )
    add("GET", at, "listAttachments", "分页查看圆桌附件", paged(r("Attachment")), q=page)
    add(
        "POST",
        at + "/from-project",
        "snapshotFile",
        "按原文件版本制作附件",
        r("Attachment"),
        body=obj("path", path=S, projectId=S),
        q=(match,),
        codes=(200, 201),
    )
    add("GET", at + "/{attachmentId}", "getAttachment", "查看附件元数据", r("Attachment"))
    add("DELETE", at + "/{attachmentId}", "removeDraft", "移除未被引用的附件", codes=(204,))
    add("GET", ar, "listArtifacts", "分页查看产物", paged(r("Artifact")), q=page)
    add("GET", ar + "/{artifactId}", "getArtifact", "查看产物", r("Artifact"))
    for base, key, params in (
        (f, "File", (filep,)),
        (at + "/{attachmentId}", "Attachment", ()),
        (ar + "/{artifactId}", "Artifact", ()),
    ):
        add(
            "GET",
            base + "/preview",
            "preview" + key,
            "读取结构化预览",
            r("Preview"),
            q=(*params, *previewq),
        )
        add(
            "GET",
            base + "/render",
            "render" + key,
            "生成图片缩略图或 PDF 页 PNG",
            BIN,
            q=(*params, param("page", I), param("edge", I), param("If-None-Match", where="header")),
            mime="image/png",
            codes=(200, 304),
        )
        for meth in ("GET", "HEAD"):
            add(
                meth,
                base + "/content",
                ("read" if meth == "GET" else "head") + key,
                "原始内容与范围读取",
                BIN,
                mime="application/octet-stream",
                q=(*params, *rawq),
                codes=(200, 206, 304),
            )
        add(
            "POST",
            base + "/view-link",
            "viewLink" + key,
            "签发限时单资源播放链接",
            r("ViewLink"),
            q=params,
            codes=(201,),
        )
    for meth in ("GET", "HEAD"):
        add(
            meth,
            "views/{ticket}",
            ("read" if meth == "GET" else "head") + "ViewLink",
            "读取限定版本的单个文件",
            BIN,
            mime="application/octet-stream",
            q=rawq,
            codes=(200, 206, 304),
            auth=False,
        )
    add("GET", room, "roomSnapshot", "读取圆桌快照", r("Snapshot"), q=before)
    add(
        "GET",
        room + "/messages",
        "listMessages",
        "分页查看时间线",
        obj("items nextBefore nextAfter cursor", items=rs("Message"), nextBefore=NS, nextAfter=NS, cursor=I),
        q=(
            *before,
            param("after"),
            param("around"),
            param("authorId"),
            param("roundId"),
            param("kind", enum("chat", "event")),
            param("includeRoots", B),
        ),
    )
    add(
        "POST",
        room + "/messages",
        "postMessage",
        "发布消息并调度指定角色",
        obj("id", id=S, message=r("Message")),
        body=r("SendRequest"),
        codes=(202,),
    )
    add("GET", room + "/messages/{messageId}", "getMessage", "查看公开原话", r("Message"))
    for method, suffix, operation, title, capability in (
        ("POST", "/recall", "recallQueuedMessage", "撤回仍在排队的投递", "messages.recall"),
        ("DELETE", "", "deleteMessage", "删除圆桌中的单条消息或答复", "messages.delete"),
    ):
        add(
            method, room + "/messages/{messageId}" + suffix, operation, title,
            obj("removedIds cancelled", removedIds=arr(S), cancelled=arr(S)),
            extra={"x-capability": capability},
        )
    add("POST", room + "/read", "markRead", "标记此设备已读", codes=(204,))
    add(
        "POST", room + "/stop-all", "stopAllRoomWork", "停止本桌进行中与排队的任务",
        obj("queued active", queued=I, active=I),
        extra={"x-capability": "rooms.stopAll"},
    )
    add(
        "GET", room + "/token-usage", "getRoomTokenUsage", "读取本桌已记录的 Token 用量",
        obj("measuredTurns totalTokens", measuredTurns=I, totalTokens=I),
        extra={"x-capability": "rooms.tokenUsage"},
    )
    add(
        "POST",
        room + "/relay",
        "controlRelay",
        "控制接力或讨论",
        body=obj("command", command=enum("pause", "resume", "stop", "retry"), taskId=S),
        codes=(204,),
    )
    add("GET", room + "/board", "getBoard", "查看跟踪面板", r("Board"))
    add(
        "PATCH",
        room + "/board",
        "updateBoard",
        "更新目标或焦点",
        r("Board"),
        body=obj(goal=S, focusItemId=NS),
    )
    add(
        "POST",
        room + "/board/items",
        "saveBoardItem",
        "新建或更新工作项",
        obj("item board", item=r("BoardItem"), board=r("Board")),
        body=obj(
            "title",
            title=S,
            id=S,
            status=schemas["BoardItem"]["properties"]["status"],
            ownerId=NS,
            priority=I,
            summary=S,
            artifactIds=ids,
        ),
    )
    add("DELETE", room + "/board/items/{itemId}", "deleteBoardItem", "移除工作项", r("Board"))
    add(
        "GET",
        room + "/minutes",
        "getMinutes",
        "查看双轨纪要",
        obj("roomId entries milestones", roomId=S, entries=rs("Minute"), milestones=rs("Milestone")),
        q=(param("track", enum("user", "participant", "scribe")),),
    )
    add(
        "POST",
        room + "/minutes",
        "writeMinute",
        "记入人工纪要",
        obj("entry", entry=r("Minute")),
        body=obj(
            "title bullets",
            title=S,
            bullets=ids,
            kind=schemas["Minute"]["properties"]["kind"],
            track=enum("user"),
            milestoneId=S,
            alignedAt=S,
            refMessageIds=ids,
            boardItemId=NS,
            triggerScribe=B,
        ),
        codes=(201,),
    )
    add("GET", room + "/minutes/export", "exportMinutes", "导出 Markdown", S, mime="text/markdown")
    add("POST", room + "/scribe/retry", "retryScribe", "重试待补纪要", r("Scribe"))
    add(
        "POST",
        role + "/attach",
        "adoptSession",
        "移交选中的原生会话",
        r("Room"),
        body=obj("sessionId released", sessionId=S, released={"const": True}),
    )
    add(
        "GET",
        role + "/history",
        "nativeHistory",
        "查看已接入角色的历史",
        obj("entries", entries=rs("HistoryEntry")),
    )
    add(
        "POST",
        role + "/quote",
        "quoteHistory",
        "引用选中的原生消息",
        r("Message"),
        body=obj("index hash", index=I, hash=S),
    )
    add("GET", role + "/models", "listModels", "运行时模型目录", obj("models", models=ids))
    add("POST", role + "/model", "selectModel", "切换并核验模型", r("Member"), body=obj("model", model=S))
    for op in ("start", "stop", "restart"):
        add("POST", role + "/" + op, op + "Member", "管理受管角色实例", r("Member"))
    add(
        "POST",
        role + "/cancel-turn",
        "cancelTurn",
        "精准停止此席位的活跃或排队回合",
        obj("cancelled turnKey scope", cancelled={"const": True}, turnKey=S, scope=enum("active", "queued")),
        body=obj(turnKey=NS),
        extra={
            "x-capability": "turns.cancelQueued",
            "description": "按 roomId、memberId 和 turnKey 定位。未传键只取消当前活跃回合；目标终态、未知或不属于此席位时返回 409 conflict。",
        },
    )

    paths["/api/v1/" + role + "/cancel-turn"]["post"]["requestBody"]["required"] = False
    add(
        "POST",
        "members/{memberId}/cancel-turn",
        "cancelLegacyTurn",
        "兼容旧客户端，须恰好一个活动回合",
        codes=(204,),
        extra={"deprecated": True},
    )
    add(
        "POST",
        "approvals/{approvalId}/resolve",
        "resolveApproval",
        "响应原生审批",
        body=obj("optionId", optionId=S),
        codes=(204,),
    )
    add(
        "GET",
        "events",
        "getEvents",
        "从事件序号补读",
        obj("events nextCursor hasMore", events=rs("Event"), nextCursor=I, hasMore=B),
        q=(param("cursor", I), param("limit", I)),
    )
    add(
        "POST",
        "stream/ticket",
        "issueStreamTicket",
        "浏览器换取单次 WebSocket 握手票据",
        obj("ticket expiresIn", ticket=S, expiresIn=I),
        codes=(201,),
    )
    add(
        "GET",
        "stream",
        "liveEvents",
        "WebSocket 升级，按序补发",
        q=(param("cursor", I), param("ticket")),
        codes=(101,),
        extra={"security": [{"deviceBearer": []}, {"wsTicket": []}], "x-messageSchema": r("Event")},
    )
    add(
        "POST",
        "/mcp",
        "memberMcp",
        "角色专用 JSON-RPC，通知返回 202",
        ANY,
        body=obj("method", jsonrpc=S, id={}, method=S, params=ANY),
        codes=(200, 202),
        auth="member",
    )
    paths["/mcp"]["post"]["responses"]["202"] = {"description": "通知已接收，无响应体"}
    revealed = obj("revealed path absolutePath", revealed={"const": True}, path=S, absolutePath=S)
    for path, ident, title, body in (
        (
            "projects/{projectId}/files/reveal",
            "revealProjectFile",
            "在本机定位项目文件或目录",
            {**obj("path", path=S), "additionalProperties": False},
        ),
        (
            "rooms/{roomId}/artifacts/{artifactId}/reveal",
            "revealArtifact",
            "在本机定位产物关联的工作树文件",
            {**obj(), "additionalProperties": False},
        ),
    ):
        description = "需要已配对的本机直连设备。反代或远程请求返回 403 local_only。"
        description += (
            "不存在的项目文件或目录返回 404 file_not_found。"
            if ident == "revealProjectFile"
            else "产物没有可定位的工作树文件时返回 409 no_local_file。"
        )
        add(
            "POST",
            path,
            ident,
            title,
            revealed,
            body=body,
            extra={"description": description, "x-capability": "files.revealLocal"},
        )
        for code in ("501", "502"):
            paths["/api/v1/" + path]["post"]["responses"][code] = {"$ref": "#/components/responses/HostError"}
    member_contract.routes(add)
    autocomplete_contract.routes(add, paths)
    desktop_contract.routes(add)
    timeline_contract.routes(add, paths)
    flow_contract.routes(add, paths)
    reliability_contract.routes(add, paths)
    collaboration_contract.routes(add, paths, schemas)
    orchestrator_contract.routes(add, paths, schemas)
    paths["/api/v1/rooms/{roomId}/members/{memberId}/settings"]["patch"]["responses"].update(
        {str(n): {"$ref": "#/components/responses/HostError"} for n in (412, 428)}
    )
    paths["/api/v1/rooms/{roomId}/messages/{messageId}/parts"]["get"]["responses"]["304"] = {
        "description": "消息版本未变"
    }
    from .mcp_tools import TOOLS_CATALOG

    paths["/mcp"]["post"]["responses"]["401"] = {
        "description": "缺少角色令牌",
        "content": {"application/json": {"schema": obj("error", error=S)}},
    }
    error_response = {
        "description": "结构化错误，code 供程序判定，requestId 用于定位。",
        "headers": {"X-Request-Id": {"schema": S}},
        "content": {"application/json": {"schema": r("Error")}},
    }
    return {
        "openapi": "3.1.0",
        "info": {
            "title": "AgentsHost Local API",
            "version": HOST_VERSION,
            "description": "API v1，路径在运行 AgentsHost 的 Windows 或 Ubuntu 主机上解释。文件、附件、项目与圆桌状态由同一设备授权管理。",
        },
        "servers": [
            {"url": "http://127.0.0.1:18820", "description": "使用本版本的默认宿主"},
        ],
        "security": [{"deviceBearer": []}],
        "paths": paths,
        "components": {
            "schemas": schemas,
            "responses": {
                "HostError": error_response,
                "RangeError": {
                    **error_response,
                    "headers": {**error_response["headers"], "Content-Range": {"schema": S}},
                },
            },
            "securitySchemes": {
                "deviceBearer": {"type": "http", "scheme": "bearer"},
                "memberBearer": {"type": "http", "scheme": "bearer"},
                "wsTicket": {"type": "apiKey", "in": "query", "name": "ticket"},
            },
        },
        "x-error-codes": {
            "400": ["invalid_rules", "invalid_answer", "invalid_dependencies", "invalid_paths", "invalid_acceptance", "invalid_decision", "invalid_memory", "invalid_automation", "invalid_executable", "terms_required", "invalid_rule_prefix", "invalid_comment", "invalid_cursor", "invalid_filter", "invalid_search", "invalid_request", "invalid_json", "invalid_parameter", "invalid_path", "invalid_precondition", "invalid_project_name", "invalid_branch", "invalid_author", "invalid_profile", "invalid_member_id", "invalid_workspace", "invalid_view", "invalid_group", "not_git_repository", "page_out_of_range", "unsupported_encoding", "unsupported_setting", "scribe_read_only", "unsupported_model"],
            "401": ["unauthorized", "device_revoked", "stream_ticket_expired"],
            "403": ["local_only", "host_forbidden", "origin_forbidden", "protected_path", "workspace_project_mismatch"],
            "404": ["approval_not_found", "question_not_found", "plan_not_found", "review_not_found", "review_target_not_found", "worktree_not_found", "profile_not_found", "automation_not_found", "minute_not_found", "proposal_not_found", "suggestion_not_found", "item_not_found", "turn_file_not_found", "round_not_found", "message_not_found", "past_session_not_found", "not_found", "route_not_found", "project_not_found", "project_offline", "room_not_found", "file_not_found", "directory_not_found", "parent_not_found", "attachment_not_found", "artifact_not_found", "member_not_found", "step_not_found", "trash_not_found", "view_link_expired"],
            "405": ["method_not_allowed"],
            "409": ["history_unavailable", "ambiguous_run", "alias_conflict", "run_limit", "stale_task_attempt", "blocking_attention_item", "invalid_run_state", "tool_limit", "approval_closed", "question_closed", "board_version_conflict", "plan_closed", "plan_changed", "plan_scope_changed", "dependency_conflict", "turn_not_active", "readonly_unsupported", "profile_disabled", "profile_in_use", "worktree_in_use", "worktree_mismatch", "item_not_claimable", "observe_first", "no_local_file", "turn_file_changed", "step_text_changed", "session_already_bound", "native_session_unavailable", "unsupported_model", "native_workspace_mismatch", "native_project_mismatch", "native_thread_not_listed", "conflict", "attachment_in_use", "bare_repository", "destination_exists", "detached_head", "directory_not_empty", "member_busy", "member_exists", "member_in_use", "member_unavailable", "session_rebind_required", "system_member", "workspace_not_registered", "workspace_project_mismatch", "workspace_unavailable", "file_busy", "file_changed", "filesystem_error", "git_busy", "git_commit_failed", "git_conflict", "invalid_destination", "invalid_repository", "nested_repository", "not_stageable", "not_staged", "nothing_staged", "storage_conflict", "unversioned_artifact", "wrong_entry_type"],
            "412": ["git_state_changed", "revision_conflict"],
            "413": ["copy_limit", "preview_limit", "request_too_large", "tree_limit", "upload_limit"],
            "415": ["no_raster_preview", "not_text", "unsupported_git_entry"],
            "416": ["invalid_range"],
            "422": ["encoding_error", "invalid_document"],
            "428": ["precondition_required"],
            "501": ["reveal_unavailable"],
            "502": ["runtime_error", "reveal_failed", "catalog_unavailable"],
        },
        "x-process-groups": ["run", "plan", "progress", "tools", "approvals", "changes", "usage"],
        "x-websocket-events": events,
        "x-mcp-tools": TOOLS_CATALOG,
        "x-orchestrator-mcp-tools": orchestrator_contract.tool_catalogs(),
    }


@lru_cache(maxsize=1)
def request_validators():
    from jsonschema import Draft202012Validator

    spec = specification()
    table = {}
    for route, verbs in spec["paths"].items():
        parts = route.strip("/").split("/")
        entry = tuple(None if p.startswith("{") else p for p in parts)
        for method, op in verbs.items():
            content = op.get("requestBody", {}).get("content", {}).get("application/json")
            if content and route != "/mcp":
                schema = {**content["schema"], "components": spec["components"]}
                table.setdefault((method.upper(), len(parts)), []).append(
                    (entry, Draft202012Validator(schema))
                )
    return table


def validate_input(method, path, body):
    from .file_store import ApiError

    parts = path.strip("/").split("/")
    for pattern, validator in request_validators().get((method, len(parts)), ()):
        if all(expect is None or expect == actual for expect, actual in zip(pattern, parts)):
            error = next(validator.iter_errors(body), None)
            if error:
                field = ".".join(str(k) for k in error.absolute_path)
                raise ApiError(
                    400,
                    error.schema.get("x-error-code", validator.schema.get("x-error-code", "invalid_request")),
                    "请求字段不符合接口契约",
                    field=field,
                    rule=error.validator,
                )
            return
