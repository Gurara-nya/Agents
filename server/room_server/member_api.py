"""Profile, room roster and directory controls for paired devices."""

import json
from pathlib import Path

from agy_acp.paths import normalize_workspace_path
from aiohttp import web

from .file_store import ApiError


class MemberApi:
    def __init__(self, host):
        self.h = host
        self.s = host.s
        self.profiles = host.s.profiles
        self.f = host.f

    def idle(self, room, mid):
        q = self.h.q
        pending = self.s.sql.execute(
            "SELECT 1 FROM host_work WHERE room=? AND member=? AND state IN ('queued','preparing','working') LIMIT 1",
            (room, mid),
        ).fetchone()
        task = self.s.obj("task", room, "current", {})
        if (
            pending
            or (room, mid) in q.active
            or (task.get("status") in ("running", "paused") and mid in task.get("participantIds", []))
        ):
            raise ApiError(409, "member_busy", "此成员还有活动或已排队的任务")

    def bump(self, room, mid):
        self.s.sql.execute(
            """INSERT INTO member_workspaces(room,member,version) VALUES(?,?,2)
            ON CONFLICT(room,member) DO UPDATE SET version=version+1""",
            (room, mid),
        )

    def roster(self, room, members, mid, action):
        self.s.sql.execute("UPDATE rooms SET member_ids_json=? WHERE id=?", (json.dumps(members), room))
        self.s.event(
            "room.roster.updated", room, {"roomId": room, "memberId": mid, "action": action, "memberIds": members}
        )
        self.s.event("room.updated", room, self.s.room(room))

    def invite(self, room, body):
        rec = self.s.db.get_room(room)
        if ("memberId" in body) == ("profile" in body):
            raise ApiError(400, "invalid_profile", "选择已有成员或提供新角色配置")
        with self.s.transaction():
            profile = (
                self.profiles.create(body["profile"])
                if "profile" in body
                else self.profiles.eligible(body["memberId"])
            )
            mid = profile["id"]
            target = (
                self.profiles.validated_target(room, mid, body["workspace"]) if "workspace" in body else None
            )
            workspace = self.f.workspace(room, mid)
            changed = target and (target[0], target[1]) != (
                workspace["projectId"],
                workspace["relativePath"],
            )
            if mid in rec.member_ids:
                if changed:
                    raise ApiError(409, "member_exists", "成员已在本桌，请使用工作目录配置接口")
                created = False
            else:
                if changed and workspace["nativeSessionId"]:
                    raise ApiError(
                        409, "session_rebind_required", "该角色已有原生会话，请先按原目录加入再显式切换"
                    )
                if target:
                    self.profiles.set_location(room, mid, target[0], target[1])
                else:
                    self.bump(room, mid)
                self.roster(room, [*rec.member_ids, mid], mid, "added")
                self.s.event("member.updated", room, self.h.q.member(room, mid))
                created = True
            self.h.effects.native_pending(room)
        data = self.h.q.member(room, mid)
        return web.json_response(
            data, status=201 if created else 200, headers={"ETag": data["workspace"]["etag"]}
        )

    async def revise_seat(self, room, mid, body, match, remove=False):
        self.h.q.participant(room, mid)
        key = (room, mid)
        if self.f.locks[key].locked():
            active = self.h.q.active.get(key)
            row = (
                self.s.sql.execute("SELECT state FROM host_work WHERE id=?", (active["id"],)).fetchone()
                if active
                else None
            )
            if not row or row["state"] not in ("done", "failed", "cancelled", "uncertain"):
                raise ApiError(409, "member_busy", "成员正在运行或切换状态")
        async with self.f.locks[key]:
            self.h.q.participant(room, mid)
            old = self.f.workspace(room, mid)
            self.profiles.check_tag(match, old["etag"])
            cfg = {k: v for k, v in body.items() if k in ("projectId", "relativePath", "cwd")}
            target = None if remove else self.profiles.validated_target(room, mid, cfg)
            if target and (old["projectId"], old["relativePath"]) == target[:2]:
                return web.json_response(old, headers={"ETag": old["etag"]})
            self.idle(room, mid)
            binding = self.s.binding(room, mid)
            bound = bool(binding and binding["native"])
            if not remove and bound and body.get("newSession") is not True:
                raise ApiError(
                    409,
                    "session_rebind_required",
                    "切换已绑定会话的工作目录须显式传 newSession=true",
                    sessionId=binding["native"],
                )
            managed = self.s.obj("worktree", room, mid)
            if managed:
                if not remove:
                    raise ApiError(409, "worktree_in_use", "先合并并清理该席位的工作树")
                await self.f.retire(*key)
                self.f.worktrees.merge(room, mid, "remove")
            with self.s.transaction():
                self.s.sql.execute("DELETE FROM member_tokens WHERE room_id=? AND member_id=?", (room, mid))
                if remove:
                    if managed:
                        record = self.s.obj("agentSettings", room, mid, {})
                        record.setdefault("overrides", {})["isolation"] = "shared"
                        record["revision"] = record.get("revision", 1) + 1
                        self.s.save("agentSettings", room, mid, record)
                        self.s.bind(room, mid, None)
                    self.bump(room, mid)
                    self.roster(
                        room, [m for m in self.s.db.get_room(room).member_ids if m != mid], mid, "removed"
                    )
                else:
                    if bound:
                        self.profiles.removed_binding(room, mid, binding["native"], binding["model"], old)
                    self.profiles.set_location(room, mid, target[0], target[1], reset=bound)
                    workspace = self.f.workspace(room, mid)
                    workspace["processCwd"] = None
                    self.s.event("member.workspace.updated", room, workspace)
                    self.s.event("room.updated", room, self.s.room(room))
            await self.f.retire(room, mid)
            if remove:
                return web.Response(status=204)
            self.h.effects.native_pending(room)
            result = self.f.workspace(room, mid)
            return web.json_response(result, headers={"ETag": result["etag"]})

    async def restore(self, room, mid, sid, match):
        self.h.q.participant(room, mid)
        key = (room, mid)
        if self.f.locks[key].locked():
            raise ApiError(409, "member_busy", "成员正在工作")
        async with self.f.locks[key]:
            current = self.f.workspace(room, mid)
            self.profiles.check_tag(match, current["etag"])
            prior = self.s.sql.execute(
                "SELECT * FROM member_session_history WHERE room=? AND member=? AND native=? ORDER BY seq DESC LIMIT 1",
                (*key, sid),
            ).fetchone()
            if not prior:
                raise ApiError(404, "past_session_not_found", "此席位没有该历史绑定")
            if current["nativeSessionId"] == sid:
                return web.json_response(current, headers={"ETag": current["etag"]})
            self.idle(*key)
            saved = json.loads(prior["workspace"])
            target_spec = {"projectId": saved["projectId"], "relativePath": saved["relativePath"]}
            pid, sub, cwd = self.profiles.validated_target(*key, target_spec)
            if Path(saved["configuredCwd"]).resolve() != cwd:
                raise ApiError(409, "native_workspace_mismatch", "历史工作目录和当前项目路径不一致")
            vendor = self.profiles.profile(mid)["vendor"]
            catalog = await self.f.refresh_catalog(vendor)
            if prior["model"] not in catalog["models"]:
                raise ApiError(409, "unsupported_model", "历史模型已不可用")
            found = (await self.f.native_directories(vendor, [sid])).get(sid)
            if not found and vendor == "google" and self.f.native.enabled:
                found = (await self.f.native_directories(vendor, [sid], desktop=False)).get(sid)
            if (
                isinstance(found, Exception)
                or not found
                or Path(normalize_workspace_path(str(found))).resolve() != cwd
            ):
                raise ApiError(409, "native_workspace_mismatch", "厂商未确认历史会话与该目录匹配")
            await self.f.retire(*key)
            self.h.q.participant(*key)
            self.idle(*key)
            self.profiles.validated_target(*key, target_spec)
            binding = self.s.binding(*key)
            with self.s.transaction():
                if self.s.sql.execute(
                    "SELECT 1 FROM host_bindings WHERE vendor=? AND native=?", (vendor, sid)
                ).fetchone():
                    raise ApiError(409, "session_already_bound", "此原生会话已分配给其他席位")
                if binding and binding["native"]:
                    self.profiles.removed_binding(*key, binding["native"], binding["model"], current)
                self.s.sql.execute("DELETE FROM member_tokens WHERE room_id=? AND member_id=?", key)
                self.profiles.set_location(*key, pid, sub, reset=True)
                self.s.bind(*key, sid, prior["model"], source="seat" if prior["model"]!=self.profiles.profile(mid)["model"] else "profile")
                self.s.sql.execute(
                    "UPDATE host_bindings SET last_seen=?,verified=0 WHERE room=? AND member=?",
                    (prior["last_seen"], *key),
                )
                self.profiles.observation(*key, None, str(cwd), "nativeMetadata")
                if not binding or binding["model"] != prior["model"]:
                    settings = self.s.obj("agentSettings", *key, {"overrides": {}, "revision": 1})
                    settings["overrides"].pop("reasoningEffort", None)
                    settings["revision"] += 1
                    self.s.save("agentSettings", *key, settings)
                    self.s.event("member.settings.updated", room, self.f.settings.view(*key))
                result = self.f.workspace(*key)
                self.s.event("member.workspace.updated", room, result)
                self.s.event("room.updated", room, self.s.room(room))
            with self.s.transaction():
                self.h.effects.native_pending(room)
            return web.json_response(result, headers={"ETag": result["etag"]})

    async def dispatch(self, req, parts, body):
        method = req.method
        if parts == ["host", "workspaces"] and method == "GET":
            from .file_store import number

            query = req.query
            offset = number(query.get("offset"), 0, 0, 5000000, "offset")
            limit = number(query.get("limit"), 50, 1, 200, "limit")
            entries = []
            for rec in self.s.db.list_rooms():
                for mid in [*rec.member_ids, "scribe"]:
                    if query.get("memberId") and query["memberId"] != mid:
                        continue
                    if query.get("projectId") and (
                        self.f.workspace_project(rec.id, mid).id != query["projectId"]
                    ):
                        continue
                    entries.append((rec, mid))
            rows = [
                {
                    **self.f.workspace(rec.id, mid),
                    "roomName": rec.name,
                    "memberName": self.profiles.profile(mid)["name"],
                }
                for rec, mid in entries[offset : offset + limit]
            ]
            return web.json_response(
                {
                    "items": rows,
                    "total": len(entries),
                    "offset": offset,
                    "nextOffset": offset + limit if offset + limit < len(entries) else None,
                }
            )
        if len(parts) in (4, 5) and parts[:2] == ["host", "runtimes"] and parts[3] == "models":
            vendor = parts[2]
            if vendor not in ("openai", "google", "deepseek", "manual"):
                raise ApiError(400, "invalid_profile", "未知运行时")
            if len(parts) == 4 and method == "GET":
                if vendor == "deepseek":
                    await self.f.deepseek_catalog()
                return web.json_response(self.f.model_catalog(vendor))
            if parts[4:] == ["refresh"] and method == "POST":
                return web.json_response(await self.f.refresh_catalog(vendor))
        if parts == ["members"] and method == "POST":
            with self.s.transaction():
                p = self.profiles.create(body)
            return web.json_response(p, status=201, headers={"ETag": p["etag"]})
        if len(parts) == 2 and parts[0] == "members":
            mid = parts[1]
            p = self.profiles.profile(mid)
            if method in ("PATCH", "DELETE"):
                with self.s.transaction():
                    prior_model=p["model"]
                    p = self.profiles.patch(
                        mid, body if method == "PATCH" else {"archived": True}, req.headers.get("If-Match")
                    )
                    if prior_model!=p["model"]:
                        self.f.settings.profile_changed(mid)
            elif method != "GET":
                return None
            return web.json_response(p, headers={"ETag": p["etag"]})
        if len(parts) < 3 or parts[0] != "rooms":
            return None
        room = parts[1]
        sub = parts[2:]
        if sub[0] not in ("members", "workspaces"):
            return None
        rec = self.s.db.get_room(room)
        if not rec:
            raise ApiError(404, "room_not_found", "未知圆桌")
        if sub == ["workspaces", "verify"] and method == "POST":
            return web.json_response(
                {"roomId": room, "items": await self.f.verify_workspaces(room, [*rec.member_ids, "scribe"])}
            )
        if sub == ["workspaces"] and method == "GET":
            return web.json_response(
                {"roomId": room, "items": [self.f.workspace(room, m) for m in [*rec.member_ids, "scribe"]]}
            )
        if sub == ["members"]:
            if method == "GET":
                return web.json_response({"roomId": room, "members": self.h.members(room)})
            if method == "POST":
                return self.invite(room, body)
        if len(sub) >= 2 and sub[0] == "members":
            mid = sub[1]
            if len(sub) == 2 and method == "DELETE":
                return await self.revise_seat(room, mid, {}, req.headers.get("If-Match"), True)
            if len(sub) == 2 and method == "GET":
                self.h.q.participant(room, mid, True)
                return web.json_response(self.h.q.member(room, mid))
            if sub[2:] == ["workspace"]:
                self.h.q.participant(room, mid, True)
                if method == "GET":
                    w = self.f.workspace(room, mid)
                    return web.json_response(w, headers={"ETag": w["etag"]})
                if method == "PUT":
                    if mid == "scribe":
                        raise ApiError(409, "system_member", "书记员使用圆桌项目的只读目录")
                    return await self.revise_seat(room, mid, body, req.headers.get("If-Match"))
            if sub[2:] == ["workspace", "verify"] and method == "POST":
                self.h.q.participant(room, mid, True)
                return web.json_response(await self.f.verify_workspace(room, mid))
            if len(sub) == 5 and sub[2] == "past-sessions" and sub[4] == "restore" and method == "POST":
                return await self.restore(room, mid, sub[3], req.headers.get("If-Match"))
            if sub[2:] == ["past-sessions"] and method == "GET":
                self.profiles.profile(mid)
                return web.json_response({"items": self.profiles.past(room, mid)})
        return None
