"""Exact native desktop project registration and project-scoped membership reconciliation."""

import asyncio
import logging
import uuid
from collections import defaultdict
from pathlib import Path

from .codex_desktop import desktop_project, sidebar_assignment
from .file_store import ApiError
from .google_desktop import GoogleDesktop
from .models import utc_now_iso
from .projects import project_path_key


def codex_roots(project):
    return [Path(row["path"]).resolve() for row in project.get("roots", []) if row.get("path")]


async def codex_project(peer, project, prior):
    root = Path(project.path).resolve()
    candidates = []
    cursor = None
    while True:
        page = await peer.request("project/list", {"limit": 100, "cursor": cursor})
        candidates.extend(p for p in page["data"] if root in codex_roots(p))
        after = page.get("nextCursor")
        if not after or after == cursor:
            break
        cursor = after
    receipt = desktop_project(root)
    desktop_id = receipt["nativeProjectId"] if receipt else None
    selected = next((p for p in candidates if p["id"] == desktop_id), None) or next(
        (p for p in candidates if p["id"] == prior), None
    )
    if not selected:
        pool = [p for p in candidates if len(codex_roots(p)) == 1] or candidates
        if len(pool) > 1:
            named = [p for p in pool if p["name"] == project.name]
            if len(named) != 1:
                raise ApiError(
                    409,
                    "native_project_ambiguous",
                    "多个 Codex 项目包含此目录",
                    candidateIds=[p["id"] for p in pool],
                )
            selected = named[0]
        elif pool:
            selected = pool[0]
    if not selected:
        result = await peer.request(
            "project/create",
            {
                "idempotencyKey": str(
                    uuid.uuid5(uuid.NAMESPACE_URL, "agentshost/codex/" + project_path_key(root))
                ),
                "name": project.name,
                "roots": [{"path": str(root)}],
                "metadata": {"createdBy": "agents-roundtable"},
            },
        )
        selected = result["project"]
    confirmed = (await peer.request("project/read", {"projectId": selected["id"]}))["project"]
    if root not in codex_roots(confirmed):
        raise ApiError(409, "native_project_mismatch", "Codex 未确认项目根目录")
    return {
        "id": confirmed["id"],
        "name": confirmed["name"],
        "roots": [str(p) for p in codex_roots(confirmed)],
        "desktopProjectId": receipt["desktopProjectId"]
        if receipt and desktop_id == confirmed["id"]
        else None,
    }


async def attach_codex(peer, sid, project, cwd, previous=()):
    thread = (await peer.request("thread/read", {"threadId": sid, "includeTurns": False}))["thread"]
    if Path(thread["cwd"]).resolve() != Path(cwd).resolve():
        raise ApiError(409, "native_workspace_mismatch", "Codex 原会话工作目录不匹配")
    if thread.get("projectId") != project:
        if thread.get("projectId") and thread["projectId"] not in previous:
            raise ApiError(409, "native_project_mismatch", "此 Codex 会话已属于其他桌面项目")
        await peer.request("thread/metadata/update", {"threadId": sid, "projectId": project})


async def verify_codex(peer, sid, project):
    thread = (await peer.request("thread/read", {"threadId": sid, "includeTurns": False}))["thread"]
    listed = await peer.request(
        "thread/list",
        {"projectId": project, "includedThreadIds": [sid], "currentAccountOnly": True, "limit": 100},
    )
    if thread.get("projectId") != project:
        raise ApiError(409, "native_project_mismatch", "Codex 未确认此成员的会话归属")
    if any(t["id"] == sid and t.get("projectId") == project for t in listed["data"]):
        return "listed"
    turns = await peer.request("thread/turns/list", {"threadId": sid, "limit": 1})
    if not turns.get("data"):
        return "afterFirstMessage"
    raise ApiError(409, "native_thread_not_listed", "当前 Codex 账号的项目列表中未找到此会话，请核对登录账号和会话可见性后，在圆桌菜单点击“提前启动成员（第一次回复更快）”")


class NativeProjects:
    def __init__(self, fleet):
        self.f = fleet
        self.locks = defaultdict(asyncio.Lock)
        self.verified = set()
        self.jobs = {}
        self.revisions = defaultdict(int)
        self.slots = asyncio.Semaphore(2)
        self.enabled = True
        self.checked_scribes = set()

    async def migrate_scribe(self, room, sid, cwd, pid):
        key = (sid, str(cwd))
        if key in self.checked_scribes:
            return sid
        peer = self.f.factory("openai", str(cwd))
        native = sid
        try:
            await peer.start()
            thread = (await peer.request("thread/read", {"threadId": sid}))["thread"]
            old_cwd = Path(thread["cwd"]).resolve()
            if old_cwd == Path(cwd).resolve():
                self.checked_scribes.add(key)
                return sid
            if old_cwd != (self.f.root / "scribe").resolve():
                raise ApiError(409, "native_workspace_mismatch", "书记员绑定了其他工作目录")
            if (thread.get("status") or {}).get("type") == "active":
                raise ApiError(409, "native_session_busy", "书记员还有活动回合")
            model = self.f.store.binding(room, "scribe")["model"]
            peer.settings = {
                "accessMode": "read-only",
                "approvalPolicy": "never",
                "approvalsReviewer": "user",
            }
            try:
                await peer.setup(sid, model, False)
            except RuntimeError as exc:
                if "already has an active writer" not in str(exc):
                    raise
                native = await self.copy_idle_scribe(peer, room, sid, model, cwd, old_cwd, pid)
            else:
                await peer.request("thread/settings/update", {"threadId": sid, "cwd": str(cwd)})
        finally:
            await peer.close()
        self.checked_scribes.add((native, str(cwd)))
        return native

    async def copy_idle_scribe(self, peer, room, old_id, model, cwd, old_cwd, pid):
        """A desktop viewer can retain the writer lease even after the last turn completed."""
        source = (await peer.request("thread/read", {"threadId": old_id, "includeTurns": True}))["thread"]
        turns = source.get("turns", [])
        if any(t.get("status") not in ("completed", "failed", "interrupted") for t in turns):
            raise ApiError(409, "native_session_busy", "原书记员会话有未结束的回合")
        key = "scribe/" + old_id
        pending = self.f.store.obj("scribeMigration", room, key, {})
        target = pending.get("target")
        if not target:
            result = await peer.request(
                "thread/fork",
                {
                    "threadId": old_id,
                    "model": model,
                    "cwd": str(cwd),
                    "sandbox": "read-only",
                    "approvalPolicy": "never",
                    "approvalsReviewer": "user",
                    "attachToSource": False,
                    "deferGoalContinuation": True,
                    "excludeTurns": True,
                },
            )
            target = result["thread"]["id"]
            if target == old_id:
                raise ApiError(409, "native_session_mismatch", "原生分支未获得独立会话 ID")
            with self.f.store.transaction():
                self.f.store.save("scribeMigration", room, key, {"target": target})
        name = self.f.store.db.get_room(room).name + " · " + self.f.store.profiles.profile("scribe")["name"]
        await peer.request("thread/name/set", {"threadId": target, "name": name})
        await peer.request("thread/metadata/update", {"threadId": target, "projectId": pid})
        clone = (await peer.request("thread/read", {"threadId": target, "includeTurns": True}))["thread"]
        if (
            [t.get("id") for t in clone.get("turns", [])] != [t.get("id") for t in turns]
            or Path(clone["cwd"]).resolve() != Path(cwd).resolve()
            or clone.get("projectId") != pid
        ):
            raise ApiError(409, "native_history_mismatch", "原生分支的既有回合、目录或项目未完整核对")
        await verify_codex(peer, target, pid)
        before = {
            **self.f.workspace(room, "scribe"),
            "configuredCwd": str(old_cwd),
            "nativeCwd": str(old_cwd),
            "displayCwd": str(old_cwd),
            "sourceMode": "scribePrivate",
            "projectId": None,
            "projectRoot": None,
            "projectName": None,
        }
        with self.f.store.transaction():
            self.f.store.profiles.removed_binding(room, "scribe", old_id, model, before)
            self.f.store.bind(room, "scribe", target, model)
        return target

    def mapping(self, pid, vendor):
        return self.f.store.obj(
            "nativeProject",
            pid,
            vendor,
            {"projectId": pid, "vendor": vendor, "status": "pending", "nativeProjectId": None},
        )

    async def ensure(self, project, vendor, refresh=False):
        if vendor not in ("openai", "google"):
            raise ApiError(400, "unknown_vendor", "此运行时使用席位工作目录，无需登记桌面项目")
        key = project.id, vendor
        async with self.locks[key]:
            saved = self.mapping(*key)
            receipt = desktop_project(project.path) if vendor == "openai" else None
            if (
                key in self.verified
                and not refresh
                and (not receipt or receipt["nativeProjectId"] == saved.get("nativeProjectId"))
            ):
                return saved
            try:
                if not Path(project.path).is_dir():
                    raise ApiError(409, "workspace_unavailable", "项目目录不可用")
                if vendor == "google":
                    async with GoogleDesktop() as desktop:
                        info = await desktop.ensure_project(
                            project.name, project.path, project.git.branch, saved.get("nativeProjectId")
                        )
                else:
                    peer = self.f.factory(vendor, project.path)
                    try:
                        await peer.start()
                        info = await codex_project(peer, project, saved.get("nativeProjectId"))
                    finally:
                        await peer.close()
                previous = list(saved.get("previousNativeProjectIds", []))
                if (
                    saved.get("nativeProjectId")
                    and saved["nativeProjectId"] != info["id"]
                    and saved["nativeProjectId"] not in previous
                ):
                    previous.append(saved["nativeProjectId"])
                saved = {
                    "projectId": project.id,
                    "vendor": vendor,
                    "nativeProjectId": info["id"],
                    "name": info["name"],
                    "roots": info["roots"],
                    "status": "ready",
                    "checkedAt": utc_now_iso(),
                    "previousNativeProjectIds": previous,
                    "desktopProjectId": info.get("desktopProjectId") if vendor == "openai" else info["id"],
                    "desktopStatus": "registered"
                    if vendor == "google" or info.get("desktopProjectId")
                    else "awaitingDesktopRegistration",
                }
                self.verified.add(key)
            except Exception as exc:
                self.verified.discard(key)
                saved = {
                    **saved,
                    "status": "error",
                    "code": str(getattr(exc, "code", "native_unavailable")),
                    "error": str(exc)[:500],
                    "checkedAt": utc_now_iso(),
                }
                self.save_project(*key, saved)
                raise
            self.save_project(*key, saved)
            return saved

    def save_project(self, pid, vendor, record):
        with self.f.store.transaction():
            self.f.store.save("nativeProject", pid, vendor, record)
            self.f.store.event("native.project.updated", None, record)

    def seat(self, room, mid):
        tag = self.f.store.obj("desktopSeat", room, mid, {})
        binding = self.f.store.binding(room, mid)
        project = self.f.workspace_project(room, mid)
        current = binding["native"] if binding else None
        if tag.get("projectId") != project.id or tag.get("sessionId") != current:
            tag = {}
        vendor = self.f.store.profiles.profile(mid)["vendor"]
        return {
            "roomId": room,
            "memberId": mid,
            "vendor": vendor,
            "projectId": project.id,
            "sessionId": current,
            "status": "pending",
            **tag,
            "desktopAssignment": sidebar_assignment(current)
            if vendor == "openai" and current
            else tag.get("nativeProjectId"),
            "desktopLink": "codex://threads/" + current if vendor == "openai" and current else None,
        }

    def record(self, room, mid, **fields):
        data = {**self.seat(room, mid), **fields, "checkedAt": utc_now_iso()}
        with self.f.store.transaction():
            self.f.store.save("desktopSeat", room, mid, data, "member.native.updated")
        return data

    def refresh_desktop_registrations(self):
        if not self.enabled:
            return
        for project in self.f.store.db.list_projects():
            mapping = self.mapping(project.id, "openai")
            if not mapping.get("nativeProjectId"):
                continue
            receipt = desktop_project(project.path)
            if receipt and receipt["nativeProjectId"] != mapping["nativeProjectId"]:
                for room in self.f.store.db.list_rooms():
                    _, desktops = self.preparation_roster(room)
                    if "openai" not in desktops:
                        continue
                    if room.project_id == project.id or any(
                        self.f.workspace_project(room.id, m).id == project.id for m in room.member_ids
                    ):
                        self.schedule(room.id)

    def schedule(self, room, *, warm_checks=None):
        if not self.enabled:
            return None
        pending = self.jobs.get(room)
        if warm_checks is not None and pending and not pending.done():
            return pending
        self.revisions[room] += 1
        requested_revision = self.revisions[room]
        if not pending or pending.done():

            async def reconcile():
                while True:
                    revision = self.revisions[room]
                    effects = self.f.store.db.effects
                    job = effects.native_job(room) if effects else None
                    if warm_checks is not None and revision == requested_revision:
                        result = await self.start_room(room, warm_checks=warm_checks)
                    else:
                        result = await self.start_room(room)
                    if self.revisions[room] == revision:
                        if job and job["state"] in ("failed", "blocked", "done"):
                            effects.finish_native_check(room, job, result)
                        return result

            self.jobs[room] = asyncio.create_task(reconcile())
        return self.jobs[room]

    async def prepare_member(self, room, mid):
        project, _, cwd, _ = self.f.store.profiles.target(room, mid, self.f.root)
        if not self.f.workspace(room, mid)["available"]:
            raise ApiError(409, "workspace_unavailable", "成员工作目录不可用")
        profile = self.f.store.profiles.profile(mid)
        vendor = profile["vendor"]
        if vendor == "deepseek":
            peer = await self.f.ensure(room, mid)
            return self.record(
                room, mid, status="ready", nativeVisibility="runtimeManaged",
                sessionId=peer.sid, nativeProjectId=None, code=None, error=None,
            )
        if vendor.startswith("acp:") or vendor == "manual":
            return self.record(room, mid, status="ready", nativeVisibility="runtimeManaged")
        if self.f.store.obj("forkNative",room,mid) and not (self.f.store.binding(room,mid) or {"native":None})["native"]:
            await self.f.ensure(room,mid)
        mapping = await self.ensure(project, vendor)
        pid = mapping["nativeProjectId"]
        visibility = "listed"
        row = self.f.store.binding(room, mid)
        sid = row["native"] if row else None
        model = row["model"] if row else profile["model"]
        title = self.f.store.db.get_room(room).name + " · " + profile["name"]
        if mid == "scribe" and sid:
            sid = await self.migrate_scribe(room, sid, cwd, pid)
        if vendor == "google":
            requested = sid or str(
                uuid.uuid5(
                    uuid.NAMESPACE_URL,
                    "agentshost/" + room + "/" + mid + "/" + str(self.f.workspace(room, mid)["revision"]),
                )
            )
            async with GoogleDesktop() as google:
                sid = await google.prepare(pid, requested, cwd, title, legacy=bool(sid))
        else:
            peer = self.f.factory(vendor, str(cwd))
            try:
                await peer.start()
                if not sid:
                    peer.project_id = pid
                    peer.settings = self.f.settings.view(room, mid)["effective"]
                    sid = await peer.setup(None, model, self.f.writable(room, mid))
                    with self.f.store.transaction():
                        self.f.store.bind(room, mid, sid, model)
                    await peer.request("thread/name/set", {"threadId": sid, "name": title})
                else:
                    await attach_codex(peer, sid, pid, cwd, mapping.get("previousNativeProjectIds", []))
                visibility = await verify_codex(peer, sid, pid)
            finally:
                await peer.close()
        with self.f.store.transaction():
            self.f.store.bind(room, mid, sid, model)
            self.f.store.profiles.observation(room, mid, None, str(cwd), "nativeMetadata")
            self.f.store.event("room.updated", room, self.f.store.room(room))
        return self.record(
            room,
            mid,
            status="ready",
            nativeProjectId=pid,
            sessionId=sid,
            nativeVisibility=visibility,
            code=None,
            error=None,
        )

    def preparation_roster(self, room):
        members = list(room.member_ids)
        vendors = {self.f.store.profiles.profile(mid)["vendor"] for mid in members}
        desktops = [vendor for vendor in ("openai", "google") if vendor in vendors]
        # Scribe milestones prepare their own runtime on demand.
        if self.f.store.profiles.profile("scribe")["vendor"] in desktops:
            members.append("scribe")
        return members, desktops

    async def start_room(self, room, *, warm_checks=None):
        rec = self.f.store.db.get_room(room)
        if not rec:
            raise ApiError(404, "room_not_found", "圆桌不存在")
        project = self.f.project(room)
        members, desktops = self.preparation_roster(rec)
        checked = warm_checks or {}
        # A freshly warmed member already registered its own desktop project.
        verified = {row["vendor"] for row in checked.values() if row.get("projectId") == project.id
                    and self.mapping(project.id, row["vendor"])["status"] in ("ready", "error")}
        await asyncio.gather(*(self.ensure(project, v) for v in desktops if v not in verified), return_exceptions=True)

        async def seat(mid):
            try:
                async with self.slots, self.f.locks[room, mid]:
                    live = self.f.store.db.get_room(room)
                    if mid != "scribe" and mid not in live.member_ids:
                        return None
                    if mid in checked:
                        row = checked[mid]
                        if row["status"] == "error":
                            return self.record(room, mid, status="error", code=row["code"], error=row["error"])
                        return row
                    return await self.prepare_member(room, mid)
            except Exception as exc:
                logging.getLogger(__name__).debug("Native project preparation failed", exc_info=True)
                return self.record(
                    room,
                    mid,
                    status="error",
                    code=str(getattr(exc, "code", "native_unavailable")),
                    error=str(exc)[:500],
                )

        items = [v for v in await asyncio.gather(*(seat(mid) for mid in members)) if v]
        projects = [self.mapping(project.id, v) for v in desktops]
        return {
            "roomId": room,
            "status": "ready" if all(v["status"] == "ready" for v in items + projects) else "partial",
            "members": items,
            "projects": projects,
        }

    async def close(self):
        for task in self.jobs.values():
            task.cancel()
        await asyncio.gather(*self.jobs.values(), return_exceptions=True)
