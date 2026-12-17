"""HTTP file resources. Device authorization is performed by RoomHttpServer."""

from __future__ import annotations

import asyncio
import codecs
import hashlib
import io
import ipaddress
import json
import os
import re
import secrets
import subprocess
import time
import uuid
from collections import OrderedDict
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlencode

from aiohttp import web

from . import git_api
from .attachments import Attachments
from .file_search import ProjectSearch
from .file_store import (
    COPY_LIMIT,
    TEXT_LIMIT,
    UPLOAD_LIMIT,
    ApiError,
    WorkspaceFiles,
    number,
    project_root,
    relative,
)
from .file_transport import io_job, receive, send_bytes, send_stream
from .previews import (
    DOCUMENT_LIMIT,
    ENCODINGS,
    FORMATS,
    IMAGE_PIXELS,
    classify,
    preview,
    read_text,
    text_window,
)
from .projects import initialize
from .version import HOST_VERSION


@dataclass(frozen=True)
class Asset:
    name: str
    base: str
    query: dict
    path: Path | None = None
    data: bytes | None = None
    expected: str | None = None
    declared_kind: str | None = None


_FORWARD_HEADERS = frozenset(
    {
        "forwarded",
        "via",
        "x-forwarded",
        "x-real-ip",
        "cf-connecting-ip",
        "cf-connecting-ipv6",
        "true-client-ip",
        "x-client-ip",
        "x-original-forwarded-for",
        "x-envoy-external-address",
    }
)
_AUTHORITY = re.compile(r"(?:\[([A-Fa-f0-9:.]+)\]|([A-Za-z0-9.-]+))(?::([0-9]{1,5}))?")


def _loopback_authority(value):
    match = _AUTHORITY.fullmatch(value) if isinstance(value, str) else None
    if not match or (match[3] and not 1 <= int(match[3]) <= 65535):
        return False
    host = match[1] or match[2]
    if host.lower() == "localhost":
        return True
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return False
    return address.is_loopback and address.version == (6 if match[1] else 4)


def is_local_client(req):
    if req is None or getattr(req, "remote", None) not in ("127.0.0.1", "::1"):
        return False
    if any(
        name.lower() in _FORWARD_HEADERS or name.lower().startswith("x-forwarded-") for name in req.headers
    ):
        return False
    if hasattr(req.headers, "getall"):
        hosts = req.headers.getall("Host", [])
    else:
        hosts = [v for k, v in req.headers.items() if k.lower() == "host"] or [getattr(req, "host", None)]
    return (
        len(hosts) == 1
        and _loopback_authority(hosts[0])
        and _loopback_authority(getattr(req, "host", hosts[0]))
    )


def reveal_route(parts):
    return (
        len(parts) == 4
        and parts[0] == "projects"
        and parts[2:] == ["files", "reveal"]
        or len(parts) == 5
        and parts[0] == "rooms"
        and parts[2] == "artifacts"
        and parts[4] == "reveal"
    )


def local_only():
    return ApiError(403, "local_only", "仅本机连接支持打开文件所在位置")


def launch_explorer(ref):
    explorer = Path(os.environ["SystemRoot"]) / "explorer.exe"
    subprocess.Popen(
        ["explorer.exe", str(ref) if ref.is_dir() else f"/select,{ref}"],
        executable=str(explorer),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        creationflags=subprocess.DETACHED_PROCESS | subprocess.CREATE_NEW_PROCESS_GROUP,
    )


class FileApi:
    def __init__(self, host, *, reveal_launcher=None):
        self.h = host
        self.fs = WorkspaceFiles()
        self.search = ProjectSearch()
        self.reveal_launcher = reveal_launcher
        if reveal_launcher is None and os.name == "nt":
            self.reveal_launcher = launch_explorer
        self.attachments = Attachments(host.s, host.f.root)
        self.home = Path(
            os.environ.get("AGENTS_PROJECTS_DIR") or Path.home() / "Documents" / "Agents Projects"
        ).absolute()
        self.init_lock = asyncio.Lock()
        self.tickets = OrderedDict()
        self.ws_tickets = OrderedDict()
        self.preview_slots = asyncio.Semaphore(3)

        with host.s.transaction():
            host.s.sql.execute("""CREATE TABLE IF NOT EXISTS file_pending_ops(
                id TEXT PRIMARY KEY, project TEXT NOT NULL, operation TEXT NOT NULL, paths TEXT NOT NULL)""")

    def recover_pending(self):
        # The filesystem and SQLite cannot share a commit. Revalidate on restart, never replay a write.
        with self.h.s.transaction():
            for pid, paths in self.h.s.sql.execute("SELECT project,paths FROM file_pending_ops").fetchall():
                self.h.s.event(
                    "project.files.changed",
                    None,
                    {"projectId": pid, "operation": "refresh", "paths": json.loads(paths)},
                )
            self.h.s.sql.execute("DELETE FROM file_pending_ops")

    def capabilities(self, req=None):
        import shutil

        from .process_trace import DETAIL_LIMIT, STEP_LIMIT, TURN_LIMIT

        return {
            "apiVersion": "1",
            "localClient": is_local_client(req),
            "hostVersion": HOST_VERSION,
            "projectsHome": str(self.home),
            "git": {"embedded": True, "cliAvailable": shutil.which("git") is not None, "defaultBranch": "main"},
            "previewFormats": {k: v.split() for k, v in FORMATS.items()},
            "limits": {
                "uploadBytes": UPLOAD_LIMIT,
                "textScanBytes": TEXT_LIMIT,
                "documentPreviewBytes": DOCUMENT_LIMIT,
                "copyBytes": COPY_LIMIT,
                "imagePixels": IMAGE_PIXELS,
                "attachmentsPerMessage": 16,
                "viewLinkSeconds": 300,
                "processSteps": STEP_LIMIT,
                "stepDetailChars": DETAIL_LIMIT,
                "turnDetailChars": TURN_LIMIT,
            },
            "features": sorted(
                {
                    "messagePatch.toolCall",
                    "messageEvents.live",
                    "host.health",
                    "host.settings",
                    "host.storage",
                    "host.directories",
                    "rooms.warm",
                    "turn.context",
                    "turns.steer",
                    "attention",
                    "board.collaboration",
                    "plans.gate",
                    "reviews",
                    "rooms.fork",
                    "workspaces.worktree",
                    "board.acceptanceGate",
                    "rooms.memory",
                    "host.usage",
                    "orchestrator.checkIds",
                    "orchestrator.v1",
                    "orchestrator.controls",
                    "orchestrator.multiRun",
                    "members.aliases",
                    "members.agentPage",
                    "members.manualSeat",
                    "members.partialHandoff",
                    "members.calls",
                    "members.callsToggle",
                    "rooms.stopAll",
                    "rooms.tokenUsage",
                    "host.ultraMode",
                    "runtimes.acpProfiles",
                    "runtimes.deepseek",
                    "host.automations",
                    "messages.deltaOffset",
                    "host.diagnostics",
                    "snapshot.v2",
                    "snapshot.timeline",
                    "search.background",
                    "discussion.signal",
                    "discussion.debate",
                    "board.expectedVersion",
                    "approvals.rules",
                    "questions",
                    "turns.phase",
                    "turns.cancelQueued",
                    "agy.turbo",
                    "agy.richOptions",
                    "autocomplete",
                    "projects.sharedWrites",
                    "rounds.flow",
                    "turns.fileEvidence",
                    "turns.activitySummary",
                    "turns.detailGeneration",
                    "messages.rounds",
                    "messages.recall",
                    "messages.delete",
                    "messages.patches",
                    "turns.summary",
                    "rooms.view",
                    "rooms.search",
                    "workspaces.batchVerify",
                    "workspaces.restoreSession",
                    "project.init",
                    "files.browse",
                    "files.search",
                    "files.edit",
                    "files.trash",
                    "preview.raster",
                    "preview.range",
                    "attachments.immutable",
                    "messages.attachments",
                    "artifacts.preview",
                    "events.replay",
                    "stream.ticket",
                    "git.localCommits",
                    "members.custom",
                    "members.workspaces",
                    "turns.process",
                    "turns.foldState",
                    "projects.native",
                    "members.agentSettings",
                    "models.reasoningEffort",
                    "messages.parts",
                    "messages.slimTools",
                    "http.contentHash",
                    "bootstrap.capabilities",
                    "updates.relay",
                    "openapi",
                } | ({"files.revealLocal"} if self.reveal_launcher is not None else set())
            ),
        }

    @staticmethod
    def handles(parts):
        return (
            parts in (["capabilities"], ["openapi.json"], ["projects", "init"], ["stream", "ticket"])
            or len(parts) >= 3
            and (
                (
                    parts[0] == "projects"
                    and (
                        parts[2] == "files"
                        or len(parts) == 4
                        and parts[2] == "git"
                        and parts[3] in ("changes", "log", "diff", "stage", "unstage", "commits")
                    )
                )
                or (
                    parts[0] == "rooms"
                    and parts[2] in ("attachments", "artifacts")
                    and not (len(parts) == 5 and parts[2] == "artifacts" and parts[4] == "comments")
                )
            )
        )

    def project(self, pid):
        return project_root(self.h.db, pid)

    async def reveal(self, req, parts):
        if not is_local_client(req):
            raise local_only()
        if self.reveal_launcher is None:
            raise ApiError(501, "reveal_unavailable", "当前宿主未提供本机文件定位")
        body = await self.h.json_body(req)
        if parts[0] == "projects":
            root = self.project(parts[1])
            ref = relative(root, body.get("path"))
            if not ref.exists():
                raise ApiError(404, "file_not_found", "项目文件或目录不存在")
        else:
            room = self.room(parts[1])
            artifact = self.artifact(room.id, parts[3])
            missing = ApiError(409, "no_local_file", "此产物没有对应的本地项目文件")
            if artifact.get("kind") not in ("file", "patch", "tests") or not artifact.get("path"):
                raise missing
            try:
                root = self.artifact_root(room, artifact)
                ref = relative(root, artifact["path"])
            except (ApiError, OSError, RuntimeError):
                raise missing from None
            if not ref.is_file():
                raise missing
        try:
            self.reveal_launcher(ref)
        except OSError as exc:
            raise ApiError(502, "reveal_failed", "无法启动 Windows 资源管理器") from exc
        return web.json_response(
            {"revealed": True, "path": ref.relative_to(root).as_posix(), "absolutePath": str(ref)}
        )

    def room(self, rid):
        r = self.h.db.get_room(rid)
        if not r:
            raise ApiError(404, "room_not_found", "圆桌不存在")
        return r

    def links(self, asset):
        return {
            op: asset.base + "/" + op + ("?" + urlencode(asset.query) if asset.query else "")
            for op in (
                "preview",
                "content",
                "view-link",
                *(("render",) if classify(asset.name)[0] in ("pdf", "image") else ()),
            )
        }

    def artifact_root(self, room, data):
        if data.get("worktreeRoot"):
            member = data.get("authorId")
            owned = self.h.s.obj("worktree", room.id, member, {})
            path, _ = self.h.f.worktrees.location(room.id, member)
            if (
                owned.get("worktreeRoot") != str(path)
                or data["worktreeRoot"] != str(path)
                or data.get("projectId") != owned.get("projectId")
            ):
                raise ApiError(409, "worktree_mismatch", "此产物所属的工作树已归档")
            return path
        return self.project(data.get("projectId") or room.project_id)

    def artifact(self, room, aid):
        a = self.h.s.obj("artifact", room, aid)
        if not a:
            raise ApiError(404, "artifact_not_found", "该圆桌没有此产物")
        return a

    def asset(self, parts, q):
        typ = parts[2]
        if typ == "files":
            root = self.project(parts[1])
            ref = relative(root, q.get("path"))
            if not ref.is_file():
                raise ApiError(404, "file_not_found", "项目文件不存在")
            return Asset(ref.name, f"/api/v1/projects/{parts[1]}/files", {"path": q["path"]}, path=ref)
        rid, aid = parts[1], parts[3]
        room = self.room(rid)
        base = f"/api/v1/rooms/{rid}/{typ}/{aid}"
        if typ == "attachments":
            a = self.attachments.get(rid, aid)
            return Asset(a["name"], base, {}, path=self.attachments.blob(a["sha256"]), expected=a["etag"])
        a = self.artifact(rid, aid)
        if a["kind"] == "file":
            if a.get("attachmentId"):
                att = self.attachments.get(rid, a["attachmentId"])
                return Asset(
                    att["name"], base, {}, path=self.attachments.blob(att["sha256"]), expected=att["etag"]
                )
            root = self.artifact_root(room, a)
            ref = relative(root, a.get("path"))
            match = re.fullmatch(r"SHA-256 ([0-9a-f]{64})", a.get("summary", ""))
            if not match and not a.get("sha256"):
                raise ApiError(409, "unversioned_artifact", "此旧产物缺少内容指纹，请重新发布")
            return Asset(
                ref.name, base, {}, path=ref, expected='"sha256-' + (a.get("sha256") or match[1]) + '"'
            )
        patch = a["kind"] == "patch"
        return Asset(
            aid + (".diff" if patch else ".txt"),
            base,
            {},
            data=(a.get("diff" if patch else "summary") or "").encode(),
            declared_kind="diff" if patch else "text",
        )

    def revision(self, asset):
        tag = (
            self.fs.revision(asset.path)
            if asset.path is not None
            else '"sha256-' + hashlib.sha256(asset.data).hexdigest() + '"'
        )
        if asset.expected and asset.expected != tag:
            raise ApiError(412, "revision_conflict", "引用的文件内容已变化")
        return tag

    def make_preview(self, asset, q, render):
        tag = self.revision(asset)
        if asset.path:
            data = preview(asset.path, asset.name, q, render)
            size = asset.path.stat().st_size
        elif render:
            raise ApiError(415, "no_raster_preview", "此产物不支持图片渲染")
        else:
            size = len(asset.data)
            value = asset.data.decode()
            data = {
                **text_window(value, q),
                "kind": asset.declared_kind,
                "mime": "text/plain",
                "encoding": "utf-8",
                "truncated": False,
            }
        if asset.path and tag != self.revision(asset):
            raise ApiError(409, "file_changed", "生成预览期间文件已变化")
        if render:
            return data, tag
        return dict(name=asset.name, size=size, etag=tag, links=self.links(asset), **data), tag

    async def member_preview(self, room, args):
        aid = args.get("id")
        visible = self.h.s.sql.execute(
            """SELECT 1 FROM host_messages m,json_each(m.payload,'$.attachmentIds') a
            WHERE m.room=? AND a.value=? UNION ALL SELECT 1 FROM artifacts WHERE room=?
            AND json_extract(payload,'$.attachmentId')=? LIMIT 1""",
            (room, aid, room, aid),
        ).fetchone()
        if not visible:
            raise ApiError(404, "attachment_not_found", "附件尚未发布到此圆桌")
        asset = self.asset(["rooms", room, "attachments", aid], {})
        async with self.preview_slots:
            result, _ = await io_job(self.make_preview, asset, args, False)
        result.pop("links", None)
        return result

    async def resource(self, req, op, asset, scope=None, device=None, expected=None):
        q = req.query
        if op == "content":
            disposition = q.get("disposition", "inline")
            if disposition not in ("attachment", "inline"):
                raise ApiError(400, "invalid_parameter", "disposition 无效")
            if asset.path:
                if asset.expected and expected and asset.expected != expected:
                    raise ApiError(412, "revision_conflict", "预览版本已过期")
                return await send_bytes(
                    req,
                    asset.path,
                    asset.name,
                    self.fs.revision,
                    disposition=disposition,
                    expected=expected or asset.expected,
                )
            with io.BytesIO(asset.data) as stream:
                return await send_stream(
                    req, stream, len(asset.data), self.revision(asset), asset.name, disposition, expected
                )
        if op == "view-link" and req.method == "POST":
            tag = await io_job(self.revision, asset)
            now = time.monotonic()
            while self.tickets and (len(self.tickets) >= 512 or next(iter(self.tickets.values()))[0] <= now):
                self.tickets.popitem(last=False)
            token = secrets.token_urlsafe(32)
            self.tickets[token] = (now + 300, device, scope, dict(asset.query), tag)
            return web.json_response({"url": "/api/v1/views/" + token, "expiresIn": 300, "etag": tag}, status=201)
        if op not in ("preview", "render") or req.method != "GET":
            raise ApiError(405, "method_not_allowed", "当前资源不支持该操作")
        async with self.preview_slots:
            data, tag = await io_job(self.make_preview, asset, q, op == "render")
        if op == "render":
            render_tag = '"png-' + hashlib.sha256(data).hexdigest() + '"'
            if req.headers.get("If-None-Match") == render_tag:
                return web.Response(status=304, headers={"ETag": render_tag})
            return web.Response(
                body=data, content_type="image/png", headers={"ETag": render_tag, "X-Source-ETag": tag}
            )
        return web.json_response(data)

    async def view(self, req, token):
        entry = self.tickets.get(token)
        if not entry or entry[0] <= time.monotonic():
            raise ApiError(404, "view_link_expired", "预览链接无效或已到期")
        _, device, parts, q, tag = entry
        if not self.h.s.sql.execute("SELECT 1 FROM host_devices WHERE hash=?", (device,)).fetchone():
            raise ApiError(401, "device_revoked", "预览链接所属设备已解除配对")
        if req.method not in ("GET", "HEAD"):
            raise ApiError(405, "method_not_allowed", "链接仅供读取内容")
        return await self.resource(req, "content", self.asset(parts, q), expected=tag)

    async def mutate(self, pid, operation, paths, fn, *args):
        async with self.h.git_lock[pid]:
            if not self.h.db.get_project(pid):
                raise ApiError(404, "project_not_found", "项目不存在")
            opid = uuid.uuid4().hex
            hints = [v for v in paths if isinstance(v, str) and v]
            with self.h.s.transaction():
                self.h.s.sql.execute(
                    "INSERT INTO file_pending_ops VALUES(?,?,?,?)",
                    (opid, pid, operation, json.dumps(hints)),
                )
            try:
                result = await io_job(fn, *args)
            except BaseException as error:
                with self.h.s.transaction():
                    if not isinstance(error, (ApiError, FileNotFoundError, FileExistsError)):
                        self.h.s.event(
                            "project.files.changed",
                            None,
                            {"projectId": pid, "operation": "refresh", "paths": hints},
                        )
                    self.h.s.sql.execute("DELETE FROM file_pending_ops WHERE id=?", (opid,))
                raise
            with self.h.s.transaction():
                self.h.s.event(
                    "project.files.changed",
                    None,
                    {"projectId": pid, "operation": operation, "paths": hints or [result.get("path", "")]},
                )
                self.h.s.sql.execute("DELETE FROM file_pending_ops WHERE id=?", (opid,))
            self.search.invalidate()
            await self.h.board.refresh_git_status(pid)
            return result

    def stream_device(self, token):
        entry = self.ws_tickets.pop(token, None)
        if not entry or entry[0] <= time.monotonic():
            raise ApiError(401, "stream_ticket_expired", "订阅票据无效或已使用")
        return entry[1]

    async def dispatch(self, req, parts, device):
        method = req.method
        q = req.query
        if parts == ["stream", "ticket"] and method == "POST":
            now = time.monotonic()
            while self.ws_tickets and (
                len(self.ws_tickets) >= 512 or next(iter(self.ws_tickets.values()))[0] <= now
            ):
                self.ws_tickets.popitem(last=False)
            token = secrets.token_urlsafe(32)
            self.ws_tickets[token] = (now + 30, device)
            return web.json_response({"ticket": token, "expiresIn": 30}, status=201)
        if parts == ["capabilities"] and method == "GET":
            return web.json_response(self.capabilities(req))
        if method == "POST" and reveal_route(parts):
            return await self.reveal(req, parts)
        if parts == ["openapi.json"] and method == "GET":
            from .contract import specification

            return web.json_response(specification())
        if parts == ["projects", "init"] and method == "POST":
            body = await self.h.json_body(req)
            async with self.init_lock:
                root, created = await io_job(initialize, body, self.home)
                project = await self.h.register_root(root, body.get("name"))
            return web.json_response(
                {"project": project, "initialized": created}, status=201 if created else 200
            )
        if len(parts) < 3:
            raise ApiError(405, "method_not_allowed", "方法不适用")
        if parts[0] == "projects" and parts[2] == "git":
            pid, op = parts[1], parts[3]
            root = self.project(pid)
            reads = {"changes": git_api.changes, "log": git_api.history, "diff": git_api.diff}
            if op in reads and method == "GET":
                return web.json_response(await io_job(reads[op], root, q))
            if op in ("stage", "unstage", "commits") and method == "POST":
                body = await self.h.json_body(req)
                async with self.h.git_lock[pid]:
                    result = await io_job(git_api.mutate, root, op, body)
                    await self.h.board.refresh_git_status(pid)
                return web.json_response(result, status=201 if op == "commits" else 200)
            raise ApiError(405, "method_not_allowed", "该 Git 资源不支持此方法")
        if parts[0] == "projects":
            return await self.project_routes(req, parts, device)
        rid, typ = parts[1:3]
        self.room(rid)
        if len(parts) == 3:
            if method == "GET":
                offset = number(q.get("offset"), 0, 0, 5000000, "offset")
                limit = number(q.get("limit"), 60, 1, 200, "limit")
                if typ == "attachments":
                    return web.json_response(self.attachments.list(rid, offset, limit))
                rows = self.h.s.objects("artifact", rid)
                return web.json_response(
                    {
                        "items": rows[offset : offset + limit],
                        "offset": offset,
                        "total": len(rows),
                        "nextOffset": offset + limit if offset + limit < len(rows) else None,
                    }
                )
            if typ == "attachments" and method == "POST":
                meta, created = await self.attachments.upload(rid, q.get("name"), req)
                return web.json_response(meta, status=201 if created else 200)
        if len(parts) == 4:
            if typ == "attachments" and parts[3] == "from-project" and method == "POST":
                body = await self.h.json_body(req)
                rec = self.room(rid)
                pid = body.get("projectId") or rec.project_id
                if pid != rec.project_id and not any(
                    self.h.f.workspace_project(rid, m).id == pid for m in rec.member_ids
                ):
                    raise ApiError(403, "workspace_project_mismatch", "项目未连接到这张圆桌")
                root = self.project(pid)
                path = relative(root, body.get("path"))
                match = req.headers.get("If-Match")
                if not match:
                    raise ApiError(428, "precondition_required", "制作项目附件须提供当前文件的 If-Match")
                meta, created = await self.attachments.snapshot(rid, path, match)
                return web.json_response(meta, status=201 if created else 200)
            if method == "GET":
                obj = (
                    self.attachments.get(rid, parts[3])
                    if typ == "attachments"
                    else self.artifact(rid, parts[3])
                )
                return web.json_response(obj)
            if method == "DELETE" and typ == "attachments":
                self.attachments.remove_draft(rid, parts[3])
                return web.Response(status=204)
        if len(parts) == 5 and (
            (method in ("GET", "HEAD") and parts[4] in ("content", "preview", "render"))
            or method == "POST"
            and parts[4] == "view-link"
        ):
            return await self.resource(req, parts[4], self.asset(parts, q), tuple(parts[:4]), device)
        raise ApiError(404, "route_not_found", "文件资源接口不存在")

    async def project_routes(self, req, parts, device):
        pid = parts[1]
        root = self.project(pid)
        method = req.method
        q = req.query
        sub = parts[3:]
        name = q.get("path", "")
        if not sub and method == "GET":
            path = relative(root, name, allow_root=True)
            return web.json_response(
                await io_job(
                    self.fs.listing,
                    root,
                    path,
                    number(q.get("offset"), 0, 0, 5000000, "offset"),
                    number(q.get("limit"), 100, 1, 500, "limit"),
                    q.get("q", ""),
                    q.get("type"),
                )
            )
        if sub == ["search"] and method == "GET":
            base = q.get("path", "")
            if base:
                folder = relative(root, base)
                if not folder.is_dir():
                    raise ApiError(404, "directory_not_found", "目录不存在")
            limit = number(q.get("limit"), 50, 1, 200, "limit")
            text, kind = q.get("q", "")[:200], q.get("type") or None
            return web.json_response(
                await io_job(lambda: self.search.search(root, text, limit=limit, entry_type=kind, base=base))
            )
        match = req.headers.get("If-Match")
        none = req.headers.get("If-None-Match")
        if sub == ["entry"] and method == "GET":
            meta = await io_job(self.fs.meta, root, relative(root, name, allow_root=True))
            return web.json_response(meta, headers={"ETag": meta["etag"]})
        if sub in (["content"], ["preview"], ["render"], ["view-link"]) and (
            method in ("GET", "HEAD") or sub == ["view-link"] and method == "POST"
        ):
            return await self.resource(req, sub[0], self.asset(parts, q), tuple(parts[:3]), device)
        if sub in (["content"], ["text"]) and method == "PUT":
            path = relative(root, name)
            await io_job(self.fs.condition, path, match, none)
            stage = await io_job(self.fs.new_stage, root)
            try:
                if sub == ["content"]:
                    await receive(req, stage)
                else:
                    body = await self.h.json_body(req)
                    if not isinstance(body.get("text"), str):
                        raise ApiError(400, "invalid_parameter", "text 必须是字符串")
                    enc = body.get("encoding")
                    if match and path.stat().st_size > TEXT_LIMIT:
                        raise ApiError(413, "preview_limit", "原文超过可编辑范围。如需完整替换请上传整个文件")
                    preserve = enc is None and bool(match)
                    if enc is None:
                        enc = (await io_job(read_text, path))[1] if match else "utf-8"
                    if enc not in ENCODINGS:
                        raise ApiError(400, "unsupported_encoding", "不支持所选编码")
                    prefix = b""
                    if preserve and enc == "utf-16":
                        with path.open("rb") as stream:
                            prefix = stream.read(2)
                        enc = "utf-16-be" if prefix == codecs.BOM_UTF16_BE else "utf-16-le"
                    try:
                        raw = prefix + body["text"].encode(enc)
                    except UnicodeEncodeError as exc:
                        raise ApiError(
                            422, "encoding_error", "所选编码不能表示输入字符，可改用 UTF-8"
                        ) from exc
                    if len(raw) > TEXT_LIMIT:
                        raise ApiError(413, "preview_limit", "文本编辑超过大小上限")
                    await io_job(stage.write_bytes, raw)
                result = await self.mutate(pid, "write", [name], self.fs.put, root, name, stage, match, none)
                return web.json_response(
                    result, status=200 if match else 201, headers={"ETag": result["etag"]}
                )
            finally:
                stage.unlink(missing_ok=True)
        if sub == ["directories"] and method == "POST":
            body = await self.h.json_body(req)
            result = await self.mutate(
                pid, "mkdir", [body.get("path")], self.fs.directory, root, body.get("path")
            )
            return web.json_response(result, status=201)
        if sub in (["move"], ["copy"]) and method == "POST":
            body = await self.h.json_body(req)
            src = body.get("from")
            dst = body.get("to")
            result = await self.mutate(
                pid, sub[0], [src, dst], self.fs.transfer, root, src, dst, match, sub == ["copy"]
            )
            return web.json_response(result, status=201 if sub == ["copy"] else 200)
        if sub == ["entry"] and method == "DELETE":
            return web.json_response(
                await self.mutate(pid, "trash", [name], self.fs.remove, root, name, match)
            )
        if sub == ["trash"] and method == "GET":
            rows = await io_job(self.fs.trash, root)
            offset = number(q.get("offset"), 0, 0, 5000000, "offset")
            limit = number(q.get("limit"), 60, 1, 200, "limit")
            return web.json_response(
                {
                    "items": rows[offset : offset + limit],
                    "offset": offset,
                    "total": len(rows),
                    "nextOffset": offset + limit if offset + limit < len(rows) else None,
                }
            )
        if len(sub) == 3 and sub[0] == "trash" and sub[2] == "restore" and method == "POST":
            body = await self.h.json_body(req)
            result = await self.mutate(
                pid, "restore", [body.get("path")], self.fs.restore, root, sub[1], body.get("path")
            )
            return web.json_response(result)
        raise ApiError(404, "route_not_found", "项目文件接口不存在")
