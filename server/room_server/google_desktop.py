"""Local Antigravity project management through a short-lived, host-owned native service."""

from __future__ import annotations

import asyncio
import os
import re
import secrets
import subprocess
import tempfile
import uuid
from pathlib import Path
from urllib.parse import unquote, urlsplit

import aiohttp
from agy_acp.processes import kill_owned_process, spawn_external

from .file_store import ApiError
from .google_history import copy_history, publish, session_file
from .win_process import OwnedJob


def desktop_binary():
    override = os.environ.get("AGENTS_AGY_DESKTOP_SERVER")
    if override:
        paths = [Path(override)]
    elif os.name == "nt":
        paths = [
            Path(os.environ.get("LOCALAPPDATA", ""))
            / "Programs/antigravity/resources/bin/language_server.exe",
            Path(os.environ.get("ProgramFiles", "")) / "Antigravity/resources/bin/language_server.exe",
        ]
    else:
        paths = [
            Path(root) / relative
            for root in ("/usr/share/antigravity", "/opt/antigravity", "/opt/Antigravity")
            for relative in (
                "resources/bin/language_server",
                "resources/app/extensions/antigravity/bin/language_server_linux_x64",
            )
        ]
    for path in paths:
        if path.is_absolute() and path.is_file() and (os.name == "nt" or os.access(path, os.X_OK)):
            return path
    raise ApiError(503, "native_desktop_unavailable", "未找到 Antigravity 桌面版的本机项目服务")


def folder_path(uri):
    if not isinstance(uri, str):
        return None
    u = urlsplit(uri)
    if u.scheme != "file":
        return None
    path = unquote(u.path)
    if u.netloc and u.netloc != "localhost":
        path = "//" + u.netloc + path
    elif re.match(r"^/[A-Za-z]:", path):
        path = path[1:]
    return Path(path).resolve()


def project_roots(project):
    return [
        p
        for r in (project.get("projectResources") or {}).get("resources", [])
        if isinstance(r, dict)
        and (p := folder_path(r.get("folderUri") or (r.get("gitFolder") or {}).get("folderUri")))
    ]


class GoogleDesktop:
    lang = "exa.language_server_pb.LanguageServerService/"
    conversations = "product.v1.ConversationService/"

    def __init__(self, *, profile=None, store="antigravity"):
        self.profile = profile
        self.store = store
        self.proc = self.job = self.reader = self.http = None
        self.port = None
        self.secret = secrets.token_urlsafe(32)

    async def __aenter__(self):
        args = [
            str(desktop_binary()),
            "-standalone",
            "-headless",
            "-subclient_type",
            "cli",
            "-disable_telemetry",
            "-app_data_dir",
            self.store,
            "-csrf_token",
            self.secret,
        ]
        if self.profile is not None:
            args.extend(["-gemini_dir", str(self.profile)])
        self.proc = await spawn_external(
            *args,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.PIPE,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        try:
            self.job = OwnedJob(self.proc.pid)
            ready = asyncio.get_running_loop().create_future()

            async def drain():
                try:
                    while line := await self.proc.stderr.readline():
                        match = re.search(rb"port at (\d+) for HTTP(?:\s|$)", line)
                        if match and not ready.done():
                            ready.set_result(int(match[1]))
                finally:
                    if not ready.done():
                        ready.set_exception(ConnectionError("Antigravity 项目服务未就绪"))

            self.reader = asyncio.create_task(drain())
            self.port = await asyncio.wait_for(ready, 15)
            self.http = aiohttp.ClientSession(trust_env=False, timeout=aiohttp.ClientTimeout(total=18))
            return self
        except BaseException:
            await self.close()
            raise

    async def __aexit__(self, *_):
        await self.close()

    async def close(self):
        if self.http:
            await self.http.close()
        if self.job:
            self.job.close()
        if self.proc:
            if self.proc.returncode is None:
                try:
                    self.proc.terminate()
                except ProcessLookupError:
                    pass
            try:
                await asyncio.wait_for(self.proc.wait(), 5)
            except TimeoutError:
                pass
            kill_owned_process(self.proc)
            await self.proc.wait()
        if self.reader:
            await asyncio.gather(self.reader, return_exceptions=True)

    async def call(self, route, data):
        async with self.http.post(
            f"http://127.0.0.1:{self.port}/" + route,
            json=data,
            headers={"Connect-Protocol-Version": "1", "X-Antigravity-CSRF-Token": self.secret},
            allow_redirects=False,
        ) as res:
            result = await res.json(content_type=None)
            if res.status >= 300:
                error = str(result.get("message") or result.get("code") or res.status).replace(
                    self.secret, "[redacted]"
                )
                raise ApiError(
                    502,
                    "native_project_error",
                    error[:500],
                    method=route.rsplit("/", 1)[-1],
                    nativeCode=result.get("code"),
                )
            return result

    async def projects(self):
        ids = (await self.call(self.lang + "ListProjects", {"backend": "BACKEND_TYPE_LOCAL"})).get(
            "projectIds", []
        )
        found = []
        for i in range(0, len(ids), 100):
            result = await self.call(self.lang + "ReadProjects", {"ids": ids[i : i + 100]})
            found.extend(
                p for p in result.get("projects", []) if not p.get("archived") and not p.get("sidecar")
            )
        return found

    async def ensure_project(self, name, root, branch, prior=None):
        root = Path(root).resolve()
        rows = await self.projects()
        candidates = [p for p in rows if root in project_roots(p)]
        selected = next((p for p in candidates if p.get("id") == prior), None)
        if not selected:
            best = [p for p in candidates if len(project_roots(p)) == 1]
            pool = best or candidates
            if len(pool) > 1:
                exact = [p for p in pool if p.get("name") == name]
                if len(exact) != 1:
                    raise ApiError(
                        409,
                        "native_project_ambiguous",
                        "多个 Antigravity 项目包含相同目录",
                        candidateIds=[p["id"] for p in pool],
                    )
                selected = exact[0]
            elif pool:
                selected = pool[0]
        if not selected:
            identity = str(root).casefold() if os.name == "nt" else str(root)
            pid = str(uuid.uuid5(uuid.NAMESPACE_URL, "agentshost/google/" + identity))
            resource = {"folderUri": root.as_uri()}
            if (root / ".git").exists():
                resource = {
                    "gitFolder": {
                        "folderUri": root.as_uri(),
                        **({"defaultBranch": branch} if branch and branch not in ("HEAD", "—") else {}),
                    }
                }
            await self.call(
                self.lang + "CreateProject",
                {
                    "backend": "BACKEND_TYPE_LOCAL",
                    "project": {"id": pid, "name": name, "projectResources": {"resources": [resource]}},
                },
            )
        else:
            pid = selected["id"]
        record = (await self.call(self.lang + "ReadProject", {"id": pid})).get("project", {})
        if (
            record.get("id") != pid
            or root not in project_roots(record)
            or record.get("sidecar")
            or record.get("archived")
        ):
            raise ApiError(409, "native_project_mismatch", "Antigravity 未确认项目根目录")
        return {
            "id": pid,
            "name": record.get("name", name),
            "roots": [str(p) for p in project_roots(record)],
        }

    async def info(self, sid):
        return await self.call(self.conversations + "GetConversation", {"conversationId": sid})

    async def start_conversation(self, pid, sid, cwd):
        data = await self.call(
            self.lang + "StartCascade",
            {
                "backend": "BACKEND_TYPE_LOCAL",
                "source": "CORTEX_TRAJECTORY_SOURCE_AGENT_API",
                "trajectoryType": "CORTEX_TRAJECTORY_TYPE_CASCADE",
                "cascadeId": sid,
                "projectEnvConfig": {"projectId": pid, "defaultProjectEnvironment": {}},
                "overrideWorkspaceUris": [Path(cwd).resolve().as_uri()],
                "tags": ["agents-roundtable"],
            },
        )
        if data.get("cascadeId") != sid:
            raise ApiError(409, "native_session_mismatch", "Antigravity 返回了不同的会话 ID")

    async def prepare(self, project, sid, cwd, title, *, legacy=False):
        profile = self.profile or Path.home() / ".gemini"
        target = session_file(profile, "antigravity", sid)
        old = session_file(profile, "antigravity-cli", sid)
        if not target.is_file():
            if legacy and not old.is_file():
                raise ApiError(409, "native_session_missing", "未找到已绑定的 Antigravity 会话")
            if legacy:
                async with GoogleDesktop(profile=self.profile, store="antigravity-cli") as cli:
                    source = await cli.info(sid)
                    if (source.get("state") or {}).get("runState") != "RUN_STATE_IDLE":
                        raise ApiError(409, "native_session_busy", "原生会话仍在运行")
                with tempfile.TemporaryDirectory(prefix="AgentsHost-Agy-") as tmp:
                    staging = Path(tmp)
                    async with GoogleDesktop(profile=staging) as native:
                        record = (await self.call(self.lang + "ReadProject", {"id": project}))["project"]
                        await native.call(
                            native.lang + "CreateProject",
                            {
                                "backend": "BACKEND_TYPE_LOCAL",
                                "project": {
                                    "id": project,
                                    "name": record["name"],
                                    "projectResources": record["projectResources"],
                                },
                            },
                        )
                        await native.start_conversation(project, sid, cwd)
                    fresh = session_file(staging, "antigravity", sid)
                    count = await asyncio.to_thread(copy_history, old, fresh, sid)
                    async with GoogleDesktop(profile=staging) as native:
                        result = await native.call(native.lang + "GetCascadeTrajectory", {"cascadeId": sid})
                        if len(
                            result.get("trajectory", {}).get("steps", [])
                        ) != count or not await native.listed(project, sid):
                            raise ApiError(409, "history_integrity", "原生桌面未确认迁入历史和项目")
                    async with GoogleDesktop(profile=self.profile, store="antigravity-cli") as cli:
                        current = (await cli.info(sid)).get("state", {})
                        if current.get("runState") != "RUN_STATE_IDLE" or current.get("updateTime") != (
                            source.get("state") or {}
                        ).get("updateTime"):
                            raise ApiError(409, "native_session_busy", "原 CLI 会话在迁移期间发生变化")
                    try:
                        await asyncio.to_thread(publish, fresh, target)
                    except FileExistsError:
                        pass
            else:
                await self.start_conversation(project, sid, cwd)
        conv = await self.info(sid)
        if (
            conv.get("id") != sid
            or (conv.get("metadata") or {}).get("projectId") != project
            or not await self.listed(project, sid)
        ):
            raise ApiError(409, "native_project_mismatch", "Antigravity 桌面未确认此会话属于目标项目")
        meta = (await self.call(self.lang + "GetConversationMetadata", {"conversationId": sid})).get(
            "metadata", {}
        )
        if Path(cwd).resolve() not in [folder_path(x) for x in meta.get("workspaceUris", [])]:
            raise ApiError(409, "native_workspace_mismatch", "Antigravity 未确认成员实际工作目录")
        if not (conv.get("annotations") or {}).get("title"):
            await self.call(
                self.conversations + "UpdateConversation",
                {"conversationId": sid, "annotations": {"title": title}},
            )
        return sid

    async def listed(self, pid, sid):
        cursor = None
        while True:
            page = await self.call(
                self.conversations + "ListConversations",
                {"projectId": pid, "pageSize": 100, **({"pageToken": cursor} if cursor else {})},
            )
            if any(
                c.get("id") == sid and (c.get("metadata") or {}).get("projectId") == pid
                for c in page.get("conversations", [])
            ):
                return True
            new = page.get("nextPageToken")
            if not new or new == cursor:
                return False
            cursor = new
