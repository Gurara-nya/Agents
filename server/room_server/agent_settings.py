"""Per-seat policy and provider-confirmed model configuration."""

import re

from .file_store import ApiError
from .models import utc_now_iso

ACCESS = ["inherit", "read-only", "workspace-write", "danger-full-access"]
POLICIES = ["untrusted", "on-request", "never"]
REVIEWERS = ["user", "auto_review"]


def model_option(options):
    return next((o for o in options if o.id == "model" or getattr(o, "category", None) == "model"), None)


def model_details(options):
    opt = model_option(options)
    return [
        {"id": v.value, "name": v.name or v.value, "description": v.description}
        for v in (opt.options if opt else [])
    ]


def config_options(options, model=None):
    by_id = {o.id: o for o in options}
    models = model_option(options)
    selected = model or (models.current_value if models else None)
    levels, mode = by_id.get("thought_level"), by_id.get("mode")

    def choices(opt, *, groups=False):
        return [
            {
                "value": str(v.value),
                "name": v.name or str(v.value),
                "description": v.description,
                **({"group": v.group} if groups and v.group else {}),
            }
            for v in (opt.options if opt else [])
        ]

    return {
        "modelName": next((m["name"] for m in model_details(options) if m["id"] == selected), selected),
        "reasoningEfforts": [str(v.value) for v in levels.options] if levels else [],
        "defaultReasoningEffort": levels.current_value if levels else None,
        "agyModes": [str(v.value) for v in mode.options] if mode else [],
        "defaultAgyMode": mode.current_value if mode else None,
        "agyModeDetails": choices(mode),
        "extraConfigOptions": [
            {
                "id": o.id,
                "name": o.name,
                "description": o.description,
                "type": o.type,
                "currentValue": o.current_value,
                "options": choices(o, groups=True),
            }
            for o in options
            if o is not models and o.id not in ("model", "thought_level", "mode")
        ],
    }


class AgentSettings:
    def __init__(self, fleet):
        self.f = fleet
        self.s = fleet.store

    def view(self, room, member):
        profile = self.s.profiles.profile(member)
        binding = self.s.binding(room, member)
        model = binding["model"] if binding else profile["model"]
        vendor = profile["vendor"]
        stored = self.s.obj("agentSettings", room, member, {})
        requested = {
            "model": model,
            "planGate": "off",
            "isolation": "shared",
            "reasoningEffort": None,
            "accessMode": "inherit",
            "approvalPolicy": None,
            "approvalsReviewer": None,
            "agyMode": None,
            "agentName": None,
            **({"agyTurbo": False} if vendor == "google" else {}),
            **stored.get("overrides", {}),
        }
        requested["model"] = model
        access = requested["accessMode"]
        if member == "scribe":
            access = "read-only"
        elif access == "inherit":
            access = "workspace-write"
        gate = requested["planGate"]
        turn = self.f.turn_policy.get((room, member))
        if turn == "read-only" or (
            turn != "execute" and (gate == "always" or gate == "onWrite" and access != "read-only")
        ):
            access = "read-only"
        can_write = access != "read-only"
        effective = {"model": model, "reasoningEffort": requested["reasoningEffort"], "accessMode": access}
        if vendor == "openai":
            effective.update(
                approvalPolicy=(requested["approvalPolicy"] or "untrusted") if can_write else "never",
                approvalsReviewer=(requested["approvalsReviewer"] or "user") if can_write else "user",
            )
        else:
            mode = (requested["agyMode"] or "default") if can_write else "plan"
            effective.update(
                agyMode=mode,
                agentName=requested["agentName"],
                agyTurbo=can_write and requested.get("agyTurbo") is True,
            )
        rev = stored.get("revision", 1)
        peer = self.f.peers.get((room, member))
        applied = (
            getattr(peer[0], "applied", None)
            if peer and peer[0].proc and peer[0].proc.returncode is None
            else None
        )
        last = self.s.obj("appliedSettings", room, member)
        if vendor == "google" and last is not None:
            # Pre-Turbo hosts never passed the skip-permissions flag.
            last = {"agyTurbo": False, "skipPermissionsFlag": False, **last}
        return dict(
            roomId=room,
            memberId=member,
            vendor=vendor,
            revision=rev,
            etag=f'"settings-{rev}"',
            requested=requested,
            effective=effective,
            applied=applied,
            lastApplied=last,
            writeLockHeld=False,
            restrictedByWriteLock=False,
        )

    async def options(self, vendor, model, refresh=False):
        if vendor.startswith("acp:"):
            p = self.f.profiles.get(vendor[4:], True)
            if model not in p["models"]:
                raise ApiError(400, "unsupported_model", "模型不在配置中")
            return {
                "vendor": vendor,
                "model": model,
                "modelName": model,
                "reasoningEfforts": [],
                "accessModes": ["inherit", "workspace-write"]
                + (["read-only"] if p["readOnlyArgs"] is not None else []),
                "approvalPolicies": [],
                "approvalsReviewers": [],
                "agyModes": [],
                "supportsTurbo": False,
                "supportsAgentName": False,
            }
        if vendor not in ("openai", "google"):
            raise ApiError(404, "unknown_vendor", "未知运行时")
        state = self.s.obj("catalog", "", vendor, {})
        if (
            refresh
            or model not in state.get("models", [])
            or (vendor == "openai" and model not in state.get("details", {}))
        ):
            await self.f.refresh_catalog(vendor)
            state = self.s.obj("catalog", "", vendor, {})
        if model not in state.get("models", []):
            raise ApiError(400, "unsupported_model", "模型不在运行时目录中")

        def needs_probe(state):
            return not state.get("catalogSessionId") or "extraConfigOptions" not in state.get(
                "details", {}
            ).get(model, {})

        if vendor == "google" and needs_probe(state):
            async with self.f.catalog_locks[vendor]:
                state = self.s.obj("catalog", "", vendor, {})
                if needs_probe(state):
                    directory = self.f.root / "model-catalog"
                    directory.mkdir(parents=True, exist_ok=True)
                    peer = self.f.factory(vendor, directory)
                    try:
                        await peer.start()
                        setup = await self.f.google_catalog_session(peer.client, state)
                        options = await peer.client.select_model(setup.session_id, model)
                        state.setdefault("details", {})[model] = config_options(options, model)
                        state["modelDetails"] = model_details(options) or state.get("modelDetails", [])
                        with self.s.transaction():
                            self.s.save("catalog", "", vendor, state)
                    finally:
                        await peer.close()
        info = next((m for m in state.get("modelDetails", []) if m["id"] == model), {})
        return {
            "vendor": vendor,
            "model": model,
            "modelName": info.get("name") or model,
            "supportsTurbo": vendor == "google",
            "defaultAgyMode": None,
            "agyModeDetails": [],
            "extraConfigOptions": [],
            **state.get("details", {}).get(model, {}),
            "accessModes": ACCESS,
            "approvalPolicies": POLICIES if vendor == "openai" else [],
            "approvalsReviewers": REVIEWERS if vendor == "openai" else [],
            "supportsAgentName": vendor == "google",
        }

    async def change(self, room, member, body, match):
        key = (room, member)
        if self.f.locks[key].locked():
            raise ApiError(409, "member_busy", "成员正在工作或应用设置")
        async with self.f.locks[key]:
            view = self.view(room, member)
            self.s.profiles.check_tag(match, view["etag"])
            if self.s.sql.execute(
                "SELECT 1 FROM host_work WHERE room=? AND member=? AND state IN ('queued','preparing','working')",
                key,
            ).fetchone():
                raise ApiError(409, "member_busy", "此成员有待处理回合")
            old = self.s.obj("agentSettings", room, member, {})
            previous = self.s.binding(*key)
            vendor = view["vendor"]
            fields = {"model", "reasoningEffort", "accessMode", "planGate", "isolation"} | (
                {"approvalPolicy", "approvalsReviewer"}
                if vendor == "openai"
                else {"agyMode", "agyTurbo", "agentName"}
            )
            if (
                isinstance(body, dict)
                and body.get("agyTurbo") is not None
                and type(body["agyTurbo"]) is not bool
            ):
                raise ApiError(400, "unsupported_setting", "agyTurbo 必须为布尔值或 null", field="agyTurbo")
            if member == "scribe" and isinstance(body, dict) and body.get("agyTurbo") is True:
                raise ApiError(400, "scribe_read_only", "书记员使用只读工作目录")
            if not isinstance(body, dict) or not body or body.keys() - fields:
                raise ApiError(400, "unsupported_setting", "设置字段不适用于此运行时")
            requested = {**view["requested"], **body}
            if vendor == "google" and requested["agyTurbo"] is None:
                requested["agyTurbo"] = False
            model = requested["model"]
            if not isinstance(model, str):
                raise ApiError(400, "unsupported_model", "请指定模型")
            if model != view["requested"]["model"] and "reasoningEffort" not in body:
                requested["reasoningEffort"] = None
            if (
                vendor.startswith("acp:")
                and requested["planGate"] != "off"
                and self.f.profiles.get(vendor[4:])["readOnlyArgs"] is None
            ):
                raise ApiError(409, "readonly_unsupported", "未配置此运行时的只读启动参数")
            opt = await self.options(vendor, model)
            for field, choices in (
                ("reasoningEffort", opt["reasoningEfforts"]),
                ("accessMode", opt.get("accessModes", ACCESS)),
                ("planGate", ["off", "onWrite", "always"]),
                ("isolation", ["shared", "worktree"]),
                ("approvalPolicy", opt["approvalPolicies"]),
                ("approvalsReviewer", opt["approvalsReviewers"]),
                ("agyMode", opt.get("agyModes", [])),
            ):
                if (field == "accessMode" or requested.get(field) is not None) and requested.get(
                    field
                ) not in choices:
                    raise ApiError(
                        400, "unsupported_setting", "当前模型不支持此选项", field=field, choices=choices
                    )
            if requested.get("agentName") is not None and not re.fullmatch(
                r"[A-Za-z0-9][A-Za-z0-9_.-]{0,79}", str(requested["agentName"])
            ):
                raise ApiError(400, "invalid_agent_name", "请指定已安装的 Antigravity agent 名称")
            if member == "scribe" and (
                requested["accessMode"] not in ("inherit", "read-only")
                or requested.get("approvalsReviewer") == "auto_review"
            ):
                raise ApiError(400, "scribe_read_only", "书记员使用只读工作目录")
            if requested == view["requested"]:
                return view
            moving = requested["isolation"] != view["requested"]["isolation"]
            old_ws = self.f.workspace(*key) if moving else None
            prior_ws = self.s.profiles.workspace_row(*key) if moving else None
            history_seq = None
            if moving and requested["isolation"] == "worktree":
                self.f.worktrees.ensure(*key)
            await self.f.retire(*key)
            record = {
                "revision": view["revision"] + 1,
                "overrides": {k: v for k, v in requested.items() if k != "model" and v is not None},
            }
            native = previous["native"] if previous else None
            with self.s.transaction():
                if moving:
                    if native:
                        self.s.profiles.removed_binding(*key, native, previous["model"], old_ws)
                        history_seq = self.s.sql.execute("SELECT last_insert_rowid()").fetchone()[0]
                    self.s.sql.execute(
                        "UPDATE member_workspaces SET native_cwd=NULL,launched=NULL,evidence=NULL WHERE room=? AND member=?",
                        key,
                    )
                self.s.bind(*key, None if moving else native, model)
                if moving:
                    self.s.sql.execute("UPDATE host_bindings SET last_seen=0 WHERE room=? AND member=?", key)
                self.s.save("agentSettings", *key, record)
                self.s.sql.execute("UPDATE host_bindings SET verified=0 WHERE room=? AND member=?", key)
            try:
                await self.f.ensure(*key)
            except BaseException:
                with self.s.transaction():
                    current = self.s.binding(*key)
                    self.s.bind(
                        *key,
                        native if moving else (current["native"] if current else native),
                        view["requested"]["model"],
                    )
                    if moving:
                        if history_seq:
                            self.s.sql.execute(
                                "DELETE FROM member_session_history WHERE seq=?", (history_seq,)
                            )
                        if previous:
                            self.s.sql.execute(
                                "UPDATE host_bindings SET last_seen=? WHERE room=? AND member=?",
                                (previous["last_seen"], *key),
                            )
                        if prior_ws:
                            self.s.sql.execute(
                                "UPDATE member_workspaces SET native_cwd=?,launched=?,evidence=?,checked=? WHERE room=? AND member=?",
                                (
                                    prior_ws["native_cwd"],
                                    prior_ws["launched"],
                                    prior_ws["evidence"],
                                    prior_ws["checked"],
                                    *key,
                                ),
                            )
                    self.s.save("agentSettings", *key, old)
                    self.s.sql.execute(
                        "UPDATE host_bindings SET verified=? WHERE room=? AND member=?",
                        (previous["verified"] if previous else 0, *key),
                    )
                raise
            result = self.view(*key)
            with self.s.transaction():
                self.s.event("member.settings.updated", room, result)
            return result

    def observed(self, room, member, peer):
        if getattr(peer, "applied", None):
            self.s.save(
                "appliedSettings",
                room,
                member,
                {**peer.applied, "sessionId": peer.sid, "checkedAt": utc_now_iso()},
            )
