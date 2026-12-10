"""Inventory, explicit transfers and ownership of native processes."""

import asyncio
import logging
import os
import secrets
import subprocess
import time
import uuid
from collections import defaultdict
from pathlib import Path

from agy_acp.paths import normalize_workspace_path
from agy_acp.processes import kill_owned_process, spawn_external

from .agent_settings import AgentSettings, config_options, model_details, model_option
from .errors import NotFound
from .file_store import ApiError
from .google_desktop import GoogleDesktop, folder_path
from .ledger import digest
from .models import utc_now_iso
from .native import RpcRejected, adapter, executable
from .native_projects import NativeProjects, attach_codex, verify_codex


class Conflict(ValueError):
    pass


class Fleet:
    def __init__(self, ledger, data_dir, factory=adapter):
        self.store = ledger
        self.root = Path(data_dir).resolve()
        self.factory = factory
        self.url = ""
        self.peers = {}
        self.warm_recoveries = {}
        self.run_workspaces = {}
        self.last_used = {}
        self.locks = defaultdict(asyncio.Lock)
        self.discovered = {}
        self.versions = {}
        self.options = {}
        self.catalog_locks = defaultdict(asyncio.Lock)
        from .worktrees import Worktrees

        self.worktrees = Worktrees(self)
        self.turn_policy = {}
        self.settings = AgentSettings(self)
        from .runtime_profiles import Profiles

        self.profiles = Profiles(self)
        self.native = NativeProjects(self)
        self.native.enabled = factory is adapter

    def project(self, room):
        rec = self.store.db.get_room(room)
        if not rec:
            raise NotFound("未知圆桌")
        return self.store.db.get_project(rec.project_id)

    def workspace_project(self, room, member):
        return self.store.profiles.target(room, member, self.root)[0]

    def writable(self, room, member):
        effective = self.settings.view(room, member)["effective"]
        return effective["accessMode"] != "read-only" and effective.get("agyMode") != "plan"

    def workspace(self, room, member):
        if (room, member) in self.run_workspaces:
            return self.run_workspaces[room, member]
        profile = self.store.profiles
        project, sub, cwd, row = profile.target(room, member, self.root)
        binding = self.store.binding(room, member)
        peer = self.peers.get((room, member))
        active = bool(peer and peer[0].proc and peer[0].proc.returncode is None)
        source = row["evidence"] if row else None
        reported = row["native_cwd"] if row else None
        matches = Path(reported) == cwd if reported else None
        ver = row["version"] if row else 1
        available = cwd.is_dir()
        if available and member != "scribe":
            try:
                profile.validated_target(room, member, {"projectId": project.id, "relativePath": sub})
            except (ApiError, OSError):
                available = False
        return {
            "roomId": room,
            "memberId": member,
            "roomName": self.store.db.get_room(room).name,
            "memberName": self.store.profiles.profile(member)["name"],
            "roomProjectId": self.project(room).id,
            "projectId": project.id,
            "projectName": project.name,
            "projectRoot": project.path,
            "isolation": self.store.obj("agentSettings", room, member, {})
            .get("overrides", {})
            .get("isolation", "shared"),
            "worktreeRoot": (self.store.obj("worktree", room, member, {}) or {}).get("worktreeRoot"),
            "baseCommit": (self.store.obj("worktree", room, member, {}) or {}).get("baseCommit"),
            "relativePath": sub,
            "configuredCwd": str(cwd),
            "displayCwd": reported or (getattr(peer[0], "launch_cwd", None) if active else None) or str(cwd),
            "displaySource": ("native" if active else "lastNative")
            if reported
            else "process"
            if active
            else "configuration",
            "sourceMode": "projectReadOnly"
            if member == "scribe"
            else "assigned"
            if row and row["project"]
            else "roomProject",
            "available": available,
            "processCwd": getattr(peer[0], "launch_cwd", None) if active else None,
            "lastLaunchCwd": row["launched"] if row else None,
            "nativeCwd": reported,
            "matchesConfigured": matches,
            "evidence": source or "configured",
            "checkedAt": row["checked"] if row else None,
            "nativeSessionId": binding["native"] if binding else None,
            "writable": self.writable(room, member),
            "revision": ver,
            "etag": f'"workspace-{ver}"',
        }

    async def native_directories(self, vendor, sessions, *, desktop=None):
        if vendor == "google" and self.native.enabled and desktop is not False:
            results = {}
            async with GoogleDesktop() as client:
                for sid in sessions:
                    try:
                        data = await client.call(
                            client.lang + "GetConversationMetadata", {"conversationId": sid}
                        )
                        uris = (data.get("metadata") or {}).get("workspaceUris", [])
                        path = folder_path(uris[0]) if len(uris) == 1 else None
                        results[sid] = str(path) if path else None
                    except ApiError as exc:
                        results[sid] = None if exc.details.get("nativeCode") == "not_found" else exc
            return results
        if vendor.startswith("acp:"):
            config = self.profiles.get(vendor[4:], True)
            readonly = config["readOnlyArgs"] is not None
            peer = self.profiles.peer(
                vendor,
                str(self.root),
                None,
                None,
                {"accessMode": "read-only" if readonly else "workspace-write"},
            )
        else:
            peer = self.factory(vendor, str(self.root))
        try:
            peer.desktop_store = (
                False if vendor.startswith("acp:") else self.native.enabled if desktop is None else desktop
            )
            await peer.start()
            if hasattr(peer, "native_directories"):
                return await peer.native_directories(sessions)
            results = {}
            for sid in sessions:
                try:
                    results[sid] = await peer.native_directory(sid)
                except (RuntimeError, OSError, TimeoutError) as exc:
                    results[sid] = exc
            return results
        finally:
            await peer.close()

    async def verify_workspaces(self, room, members, *, strict=False):
        groups = defaultdict(dict)
        errors = {}
        for mid in members:
            row = self.store.binding(room, mid)
            if row and row["native"]:
                groups[row["vendor"]][mid] = row["native"]

        async def verify(vendor, seats):
            try:
                reported = await self.native_directories(vendor, list(seats.values()))
            except Exception as exc:
                if strict:
                    raise
                reported = {sid: exc for sid in seats.values()}
            with self.store.transaction():
                for mid, sid in seats.items():
                    current = self.store.binding(room, mid)
                    value = reported.get(sid)
                    if not current or current["native"] != sid:
                        value = Conflict("核对期间会话已更换")
                    if isinstance(value, Exception):
                        if strict:
                            raise value
                        errors[mid] = str(value)[:300]
                        continue
                    cwd = normalize_workspace_path(str(value)) if value else None
                    self.store.profiles.observation(
                        room, mid, None, cwd, "nativeMetadata" if cwd else "notReported"
                    )
                    self.store.event("member.workspace.updated", room, self.workspace(room, mid))

        await asyncio.gather(*(verify(vendor, seats) for vendor, seats in groups.items()))
        return [
            {**self.workspace(room, mid), **({"verificationError": errors[mid]} if mid in errors else {})}
            for mid in members
        ]

    async def verify_workspace(self, room, member):
        return (await self.verify_workspaces(room, [member], strict=True))[0]

    async def ensure(self, room, member):
        started = time.perf_counter()
        key = (room, member)
        self.last_used[key] = time.monotonic()
        writable = self.writable(*key)
        binding = self.store.binding(*key)
        model = binding["model"] if binding else self.store.profiles.profile(member)["model"]
        vendor = self.store.profiles.profile(member)["vendor"]
        settings = self.settings.view(room, member)["effective"]
        location = self.workspace(room, member)
        cwd = location["configuredCwd"]
        if not location["available"]:
            raise ApiError(409, "workspace_unavailable", "成员工作目录已移动、不可用或不属于登记项目")
        if key in self.peers:
            peer, mode, token = self.peers[key]
            if (
                peer.proc.returncode is None
                and mode == writable
                and peer.model == model
                and peer.launch_cwd == cwd
                and getattr(peer, "settings", {}) == settings
                and location["matchesConfigured"] is not False
            ):
                peer.reused = True
                return peer
            await self.retire(*key)
        native_id = binding["native"] if binding else None
        project = self.workspace_project(room, member)
        desktop = None
        title = self.store.db.get_room(room).name + " · " + self.store.profiles.profile(member)["name"]
        if self.native.enabled and vendor in ("openai", "google"):
            mapping = await self.native.ensure(project, vendor)
            desktop = mapping["nativeProjectId"]
            if member == "scribe" and native_id:
                native_id = await self.native.migrate_scribe(room, native_id, cwd, desktop)
            if vendor == "google":
                session = native_id or str(
                    uuid.uuid5(
                        uuid.NAMESPACE_URL,
                        "agentshost/" + room + "/" + member + "/" + str(location["revision"]),
                    )
                )
                async with GoogleDesktop() as google:
                    native_id = await google.prepare(desktop, session, cwd, title, legacy=bool(native_id))
                with self.store.transaction():
                    self.store.bind(room, member, native_id, model)
        token = secrets.token_urlsafe(32) if member != "scribe" else None
        peer = (
            self.profiles.peer(vendor, cwd, self.url, token, settings)
            if vendor.startswith("acp:")
            else self.factory(vendor, cwd, self.url, token)
        )
        peer.launch_cwd = cwd
        peer.on_limits = lambda value: self.record_limits(vendor, value)
        peer.settings = settings
        if vendor in ("google", "deepseek"):
            peer.on_applied_change = lambda: self.applied_changed(room, member, peer)
        peer.project_id = desktop
        peer.desktop_store = bool(desktop)
        if token:
            self.store.db.register_member_token(token=token, room_id=room, member_id=member)
        self.peers[key] = (peer, writable, token)
        try:
            await peer.start()
            with self.store.transaction():
                self.store.sql.execute(
                    """INSERT INTO member_workspaces(room,member,launched) VALUES(?,?,?)
                    ON CONFLICT(room,member) DO UPDATE SET launched=excluded.launched""",
                    (room, member, cwd),
                )
            fork = self.store.obj("forkNative", room, member)
            if not native_id and fork and vendor == "openai":
                result = await peer.request(
                    "thread/fork",
                    {
                        "threadId": fork["threadId"],
                        "lastTurnId": fork["lastTurnId"],
                        "cwd": cwd,
                        "model": model,
                        "deferGoalContinuation": True,
                    },
                )
                native_id = result["thread"]["id"]
                with self.store.transaction():
                    self.store.bind(room, member, native_id, model)
            try:
                if desktop and vendor == "openai" and native_id:
                    await attach_codex(peer, native_id, desktop, cwd, mapping.get("previousNativeProjectIds", []))
                sid = await peer.setup(native_id, model, writable)
            except RpcRejected as exc:
                if vendor != "openai" or not native_id or str(exc) != f"no rollout found for thread id {native_id}":
                    raise
                if self.store.obj("unstartedCodexThread", *key) != native_id:
                    raise ApiError(409, "native_session_unavailable", "Codex 找不到该历史会话，请核对原生会话绑定。") from exc
                # app-server can keep a new thread in memory until the first turn.
                native_id = None
                sid = await peer.setup(None, model, writable)
            if native_id and native_id != sid:
                raise Conflict("运行时返回了不同的会话 ID")
            if desktop and vendor == "openai":
                with self.store.transaction():
                    self.store.bind(room, member, sid, model)
                if not native_id:
                    await peer.request("thread/name/set", {"threadId": sid, "name": title})
                visibility = await verify_codex(peer, sid, desktop)
            reported = getattr(peer, "reported_cwd", None)
            if desktop and vendor == "google" and not reported:
                reported = cwd  # prepare() verified GetConversationMetadata.workspaceUris for this exact ID.
            if not reported and hasattr(peer, "native_directory"):
                try:
                    reported = await asyncio.wait_for(peer.native_directory(sid), 10)
                except (OSError, RuntimeError, TimeoutError):
                    reported = None
            reported = normalize_workspace_path(str(reported)) if reported else None
            with self.store.transaction():
                self.store.profiles.observation(
                    room, member, cwd, reported, "nativeMetadata" if reported else "launchArguments"
                )
            if reported and Path(reported) != Path(cwd):
                raise Conflict("原生会话报告的工作目录与成员配置不一致")
            with self.store.transaction():
                self.store.bind(room, member, sid, model)
                if vendor == "openai" and not native_id:
                    self.store.save("unstartedCodexThread", *key, sid)
                if vendor == "openai" and self.store.obj("unstartedCodexThread", *key) == sid:
                    def before_first_turn():
                        with self.store.transaction():
                            if self.store.obj("unstartedCodexThread", *key) == sid:
                                self.store.save("unstartedCodexThread", *key, None)

                    peer.before_first_turn = before_first_turn
                self.settings.observed(room, member, peer)
                if desktop:
                    self.native.record(
                        room,
                        member,
                        status="ready",
                        nativeProjectId=desktop,
                        sessionId=sid,
                        nativeVisibility=visibility if vendor == "openai" else "listed",
                        code=None,
                        error=None,
                    )
                self.store.event("member.workspace.updated", room, self.workspace(room, member))
                self.store.event("room.updated", room, self.store.room(room))
            if vendor == "google" and getattr(peer, "options", None):
                self.options["google"] = peer.options
                if getattr(peer, "model_details", None):
                    state = self.store.obj("catalog", "", vendor, {})
                    if peer.model_details != state.get("modelDetails") or peer.options != state.get("models"):
                        with self.store.transaction():
                            self.store.save(
                                "catalog",
                                "",
                                vendor,
                                {
                                    **state,
                                    "models": peer.options,
                                    "modelDetails": peer.model_details,
                                    "checkedAt": utc_now_iso(),
                                },
                            )
            peer.cold_start_ms = round((time.perf_counter() - started) * 1000)
            peer.reused = False
            return peer
        except BaseException:
            await self.retire(*key)
            raise

    def applied_changed(self, room, member, peer):
        entry = self.peers.get((room, member))
        if entry and entry[0] is peer:
            with self.store.transaction():
                self.settings.observed(room, member, peer)
                self.store.event("member.settings.updated", room, self.settings.view(room, member))

    async def warm(self, room, members):
        effects = self.store.db.effects
        job = effects.native_job(room) if effects and self.native.enabled else None
        if not job or job["state"] != "blocked" or members != self.store.db.get_room(room).member_ids:
            return await self._warm(room, members)

        key = room, job["generation"]
        if key not in self.warm_recoveries:
            task = asyncio.create_task(self._warm(room, members, job))
            self.warm_recoveries[key] = task

            def finished(done):
                self.warm_recoveries.pop(key, None)
                if not done.cancelled():
                    done.exception()

            task.add_done_callback(finished)
        return await asyncio.shield(self.warm_recoveries[key])

    async def _warm(self, room, members, blocked_job=None):
        checked = {}
        slots = asyncio.Semaphore(3)

        async def start(mid):
            key = (room, mid)
            lock = self.locks[key]
            if lock.locked():
                return {"memberId": mid, "state": "busy"}
            try:
                async with slots, lock:
                    peer = await self.ensure(*key)
                    if blocked_job and not getattr(peer, "reused", False):
                        seat = self.native.seat(*key)
                        if seat["status"] == "ready":
                            checked[mid] = seat
                    return {
                        "memberId": mid,
                        "state": "ready",
                        "sessionId": peer.sid,
                        "coldStartMs": getattr(peer, "cold_start_ms", None),
                        "reused": getattr(peer, "reused", False),
                    }
            except Exception as exc:
                logging.getLogger(__name__).debug("Runtime discovery or session setup failed", exc_info=True)
                error = str(exc)[:500]
                if blocked_job:
                    vendor = self.store.profiles.profile(mid)["vendor"]
                    code = str(getattr(exc, "code", "native_unavailable"))
                    if vendor in ("openai", "google", "deepseek") or code == "workspace_unavailable":
                        checked[mid] = {"vendor": vendor, "status": "error", "code": code, "error": error}
                return {"memberId": mid, "state": "error", "error": error}

        items = await asyncio.gather(*(start(m) for m in members))
        if blocked_job and not any(item["state"] == "busy" for item in items):
            current = self.store.db.effects.native_job(room)
            if current and current["state"] == "blocked" and current["generation"] == blocked_job["generation"]:
                task = self.native.schedule(room, warm_checks=checked)
                if task:
                    await asyncio.shield(task)
        return {"roomId": room, "items": items}

    async def retire(self, room, member):
        entry = self.peers.pop((room, member), None)
        if entry:
            peer, _, token = entry
            try:
                await peer.close()
            finally:
                if token:
                    self.store.db.revoke_member_token(token)
                rec = self.store.db.get_room(room)
                if rec and (member == "scribe" or member in rec.member_ids):
                    with self.store.transaction():
                        self.store.event("member.workspace.updated", room, self.workspace(room, member))

    def record_limits(self, vendor, value):
        from .host_insights import rate_limits

        with self.store.transaction():
            self.store.save("rateLimits", "", vendor, rate_limits(value), "usage.updated")

    async def runtimes(self):
        async def describe(vendor):
            info = {"id": vendor, "name": {"openai": "Codex", "google": "Agy", "deepseek": "DeepSeek Harness"}[vendor], "instances": []}
            try:
                if vendor not in self.versions:
                    path = await asyncio.to_thread(executable, vendor)
                    args, env = [path, "--version"], None
                    if vendor == "deepseek":
                        from .deepseek import launch_args

                        args, env = launch_args(path, ["--version"])
                    p = await spawn_external(
                        *args, env=env, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                        creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
                    )
                    try:
                        raw, _ = await asyncio.wait_for(p.communicate(), 8)
                    finally:
                        kill_owned_process(p)
                        await p.communicate()
                    if p.returncode:
                        raise RuntimeError(f"{info['name']} 版本查询失败，退出码 {p.returncode}")
                    self.versions[vendor] = (str(path), raw.decode(errors="replace").strip())
                info["path"], info["version"] = self.versions[vendor]
                info["available"] = True
            except Exception as e:
                logging.getLogger(__name__).debug("Runtime discovery or session setup failed", exc_info=True)
                info.update(available=False, error=str(e))
            for (room, member), (peer, _, _) in list(self.peers.items()):
                if (
                    self.store.profiles.profile(member)["vendor"] == vendor
                    and peer.proc
                    and peer.proc.returncode is None
                ):
                    info["instances"].append(
                        {
                            "roomId": room,
                            "memberId": member,
                            "pid": peer.proc.pid,
                            "sessionId": peer.sid,
                            "workspace": self.workspace(room, member),
                        }
                    )
            return info

        native = await asyncio.gather(describe("openai"), describe("google"), describe("deepseek"))
        return native + [
            {
                "id": p["vendor"],
                "name": p["name"],
                "available": p["enabled"],
                "path": p["executable"],
                "instances": [],
            }
            for p in self.store.objects("acpProfile", "")
        ]

    async def inventory(self, vendor, cursor=None, archived=False, query=""):
        if vendor.startswith("acp:"):
            self.profiles.get(vendor[4:])
            return {
                "vendor": vendor,
                "sessions": [
                    {"id": b["native"], "roomId": b["room"], "memberId": b["member"], "model": b["model"]}
                    for b in self.store.sql.execute(
                        "SELECT b.* FROM host_bindings b JOIN member_profiles p ON p.id=b.member WHERE p.vendor=? AND b.native IS NOT NULL",
                        (vendor,),
                    )
                ],
                "nextCursor": None,
            }
        if vendor not in ("openai", "google", "deepseek"):
            raise ValueError("未知运行时")
        peer = self.factory(vendor, self.root)
        try:
            await peer.start()
            if vendor == "openai":
                args = {
                    "limit": 45,
                    "currentAccountOnly": True,
                    "archived": archived,
                    "sourceKinds": [
                        "cli",
                        "vscode",
                        "exec",
                        "appServer",
                        "subAgent",
                        "subAgentReview",
                        "subAgentCompact",
                        "subAgentThreadSpawn",
                        "subAgentOther",
                        "unknown",
                    ],
                }
                if query:
                    args["searchTerm"] = query
                if cursor:
                    args["cursor"] = cursor
                page = await peer.request("thread/list", args)
                rows = [
                    {
                        "id": r["id"],
                        "title": r.get("name") or r.get("preview", "")[:80],
                        "cwd": r.get("cwd", ""),
                        "updatedAt": r.get("updatedAt"),
                        "state": "running" if (r.get("status") or {}).get("type") == "active" else "unknown",
                    }
                    for r in page["data"]
                ]
                cursor = page.get("nextCursor")
            else:
                items, cursor = await peer.client.list_sessions(cursor=cursor)
                rows = [
                    {
                        "id": s.session_id,
                        "title": s.title or s.session_id,
                        "cwd": s.normalized_cwd,
                        "updatedAt": s.updated_at,
                        "state": "unknown",
                    }
                    for s in items
                    if not query
                    or query.casefold()
                    in (str(s.title) + " " + s.normalized_cwd + " " + s.session_id).casefold()
                ]
            for row in rows:
                row["vendor"] = vendor
                bound = self.store.sql.execute(
                    "SELECT room,member FROM host_bindings WHERE vendor=? AND native=?", (vendor, row["id"])
                ).fetchone()
                if bound:
                    row.update(state="managed", roomId=bound[0], memberId=bound[1])
                self.discovered[vendor, row["id"]] = row
            return {"sessions": rows, "nextCursor": cursor}
        finally:
            await peer.close()

    def model_catalog(self, vendor):
        if vendor == "manual":
            return {
                "vendor": vendor,
                "models": ["manual"],
                "modelDetails": [{"id": "manual", "name": "人工转交", "description": "由你把输入交给外部助手"}],
                "source": "configuredProfiles",
                "checkedAt": None,
            }
        if vendor.startswith("acp:"):
            p = self.profiles.get(vendor[4:])
            return {
                "vendor": vendor,
                "models": p["models"],
                "modelDetails": [{"id": v, "name": v} for v in p["models"]],
                "source": "configuredProfiles",
                "checkedAt": p["updatedAt"],
            }
        cached = self.store.obj("catalog", "", vendor, {})
        models = self.options.get(vendor) or cached.get("models")
        native = bool(models)
        if not native:
            models = sorted(
                {
                    self.store.profiles.profile(m)["model"]
                    for m in [*self.store.profiles.ids(), "scribe"]
                    if self.store.profiles.profile(m)["vendor"] == vendor
                }
            )
        details = {v["id"]: v for v in cached.get("modelDetails", [])}
        return {
            "vendor": vendor,
            "models": models,
            "modelDetails": [details.get(m, {"id": m, "name": m, "description": None}) for m in models],
            "source": "nativeCatalog" if native else "configuredProfiles",
            "checkedAt": cached.get("checkedAt") if native else None,
        }

    async def google_catalog_session(self, client, state):
        sid = state.get("catalogSessionId")
        if sid:
            try:
                return await client.resume_session(sid, mcp_servers=[])
            except Exception:
                logging.getLogger(__name__).debug("Runtime discovery or session setup failed", exc_info=True)
                # A failed resume is recoverable for this disposable catalog session only.
        setup = await client.new_session(mcp_servers=[])
        state["catalogSessionId"] = setup.session_id
        with self.store.transaction():
            self.store.save("catalog", "", "google", state)
        return setup

    async def deepseek_catalog(self, model=None, *, refresh=False):
        vendor = "deepseek"
        async with self.catalog_locks[vendor]:
            cached = self.store.obj("catalog", "", vendor, {})
            if not refresh and cached.get("models") and (model is None or model in cached.get("details", {})):
                return cached
            directory = self.root / "model-catalog" / vendor
            directory.mkdir(parents=True, exist_ok=True)
            peer = self.factory(vendor, directory)
            peer.settings = {"accessMode": "read-only"}
            try:
                await peer.start()
                sid = cached.get("catalogSessionId")
                if sid:
                    from agy_acp.client import AcpRpcError

                    try:
                        options = await peer.open_native(sid)
                    except AcpRpcError as exc:
                        if not exc.is_not_found and "not found" not in str(exc).casefold():
                            raise
                        # This session belongs exclusively to model discovery.
                        options = await peer.open_native(None)
                else:
                    options = await peer.open_native(None)
                if model is not None:
                    options = await peer.select_options(options, model)
                metadata, selected = peer.catalog_data(options)
                models = [m["id"] for m in metadata]
                details = {} if refresh else {k: v for k, v in cached.get("details", {}).items() if k in models}
                details[selected["model"]] = selected
                value = {"catalogSessionId": peer.sid, "models": models, "modelDetails": metadata,
                         "details": details, "checkedAt": utc_now_iso()}
                with self.store.transaction():
                    self.store.save("catalog", "", vendor, value)
                self.options[vendor] = models
                return value
            finally:
                await peer.close()

    async def refresh_catalog(self, vendor):
        if vendor == "deepseek":
            await self.deepseek_catalog(refresh=True)
            return self.model_catalog(vendor)
        if vendor.startswith("acp:") or vendor == "manual":
            return self.model_catalog(vendor)
        async with self.catalog_locks[vendor]:
            directory = self.root / "model-catalog"
            directory.mkdir(parents=True, exist_ok=True)
            state = self.store.obj("catalog", "", vendor, {})
            peer = self.factory(vendor, directory)
            try:
                await peer.start()
                metadata = []
                if vendor == "openai":
                    details = {}
                    cursor = None
                    seen = set()
                    while True:
                        page = await peer.request("model/list", {"limit": 100, "cursor": cursor})
                        for row in page["data"]:
                            metadata.append(
                                {
                                    "id": row["model"],
                                    "name": row.get("displayName") or row.get("name") or row["model"],
                                    "description": row.get("description"),
                                }
                            )
                            details[row["model"]] = {
                                "reasoningEfforts": [
                                    v["reasoningEffort"] for v in row.get("supportedReasoningEfforts", [])
                                ],
                                "defaultReasoningEffort": row.get("defaultReasoningEffort"),
                            }
                        cursor = page.get("nextCursor")
                        if not cursor or cursor in seen:
                            break
                        seen.add(cursor)
                    state["details"] = details
                else:
                    setup = await self.google_catalog_session(peer.client, state)
                    metadata = model_details(setup.config_options)
                    primary = model_option(setup.config_options)
                    state["details"] = (
                        {primary.current_value: config_options(setup.config_options)}
                        if primary and primary.current_value
                        else {}
                    )
                if not metadata:
                    raise ApiError(502, "catalog_unavailable", "运行时没有返回模型选项")
                self.options[vendor] = list(dict.fromkeys(m["id"] for m in metadata))
                with self.store.transaction():
                    self.store.save(
                        "catalog",
                        "",
                        vendor,
                        {
                            **state,
                            "models": self.options[vendor],
                            "modelDetails": metadata,
                            "checkedAt": utc_now_iso(),
                        },
                    )
                return self.model_catalog(vendor)
            finally:
                await peer.close()

    async def models(self, room, member):
        vendor = self.store.profiles.profile(member)["vendor"]
        if vendor.startswith("acp:") or vendor == "manual":
            return self.model_catalog(vendor)["models"]
        if vendor not in self.options:
            await self.refresh_catalog(vendor)
        return self.options[vendor]

    async def adopt(self, room, member, sid, confirmed):
        vendor = self.store.profiles.profile(member)["vendor"]
        info = self.discovered.get((vendor, sid))
        if not info or not confirmed:
            raise ValueError("请从目录选择会话，并确认原端已经结束操作")
        target = self.workspace_project(room, member)
        directory = Path(normalize_workspace_path(str(info["cwd"]))).resolve()
        if not directory.is_relative_to(Path(target.path).resolve()):
            raise Conflict("外部会话的工作目录与目标项目不一致")
        if info["state"] == "running":
            raise Conflict("原端仍在运行，请结束操作后刷新目录")
        if self.locks[room, member].locked():
            raise Conflict("该角色正在执行回合")
        async with self.locks[room, member]:
            bound = self.store.sql.execute(
                "SELECT room,member FROM host_bindings WHERE vendor=? AND native=?", (vendor, sid)
            ).fetchone()
            if bound and tuple(bound) != (room, member):
                raise Conflict("会话已被其他角色接管")
            old = self.store.binding(room, member)
            if old and old["native"] and old["native"] != sid:
                raise Conflict("该角色已有会话，请选择新圆桌或未绑定的角色")
            previous = self.store.profiles.workspace_row(room, member)
            changed = False
            current = self.workspace(room, member)
            if directory != Path(current["configuredCwd"]):
                if (previous and previous["project"]) or (old and old["native"]):
                    raise Conflict("外部会话目录与已配置目录不一致")
                sub = directory.relative_to(Path(target.path).resolve()).as_posix()
                pid, sub, _ = self.store.profiles.validated_target(
                    room, member, {"projectId": target.id, "relativePath": sub}
                )
                changed = True
            with self.store.transaction():
                if changed:
                    self.store.profiles.set_location(room, member, pid, sub)
                self.store.bind(room, member, sid, old["model"] if old else None)
            try:
                await self.ensure(room, member)
            except BaseException:
                if not old or not old["native"]:
                    with self.store.transaction():
                        self.store.sql.execute(
                            "UPDATE host_bindings SET native=NULL WHERE room=? AND member=?", (room, member)
                        )
                        if changed:
                            self.store.sql.execute(
                                "DELETE FROM member_workspaces WHERE room=? AND member=?", (room, member)
                            )
                            if previous:
                                keys = previous.keys()
                                self.store.sql.execute(
                                    "INSERT INTO member_workspaces("
                                    + ",".join(keys)
                                    + ") VALUES("
                                    + ",".join("?" for _ in keys)
                                    + ")",
                                    tuple(previous),
                                )
                raise
        return self.store.room(room)

    async def history(self, room, member):
        if self.locks[room, member].locked():
            raise Conflict("请等待当前回合结束后查看原生历史")
        async with self.locks[room, member]:
            binding = self.store.binding(room, member)
            if not binding or not binding["native"]:
                raise ValueError("角色尚未绑定原生会话")
            peer = await self.ensure(room, member)
            try:
                rows = await peer.history(peer.sid)
            finally:
                if self.store.profiles.profile(member)["vendor"] == "google":
                    await peer.setup(peer.sid, binding["model"], self.writable(room, member))
            return [
                {"index": i, "turnId": t, "role": k, "text": body, "hash": digest(body)}
                for i, (t, k, body) in enumerate(rows)
                if body
            ]

    async def reap_idle(self, idle_seconds=600):
        for key in list(self.peers):
            if self.locks[key].locked() or time.monotonic() - self.last_used.get(key, 0) < idle_seconds:
                continue
            async with self.locks[key]:
                await self.retire(*key)
                self.last_used.pop(key, None)

    async def close(self):
        recovering = list(self.warm_recoveries.values())
        for task in recovering:
            task.cancel()
        await asyncio.gather(*recovering, return_exceptions=True)
        await asyncio.gather(*(self.retire(*key) for key in list(self.peers)), return_exceptions=True)
