"""Per-seat policy and provider-confirmed model configuration."""

import re

from .file_store import ApiError
from .models import utc_now_iso

ACCESS = ["inherit", "read-only", "workspace-write", "danger-full-access"]
POLICIES = ["untrusted", "on-request", "never"]
REVIEWERS = ["user", "auto_review"]


PRESETS = {
    "readOnly": ("只读", "读取项目并回答，禁止修改文件。"),
    "askFirst": ("可改项目，先问我", "本桌目录可写，原生审批请求交给你。"),
    "autoRules": ("可改项目，常用命令自动放行", "命中宿主放行规则时自动处理，其余审批交给你。"),
    "handsOff": ("放手做", "在本桌目录内执行，无交互式权限提升。"),
    "fullAccess": ("完全访问", "不限目录，执行命令和改文件都不再逐项询问（高风险）。"),
}
NATIVE_PERMISSION_FIELDS = {"accessMode", "approvalPolicy", "approvalsReviewer", "agyMode", "agyTurbo", "dshApprovalPolicy"}


def preset_values(vendor, preset, *, supports_turbo=True):
    access = {"readOnly": "read-only", "fullAccess": "danger-full-access"}.get(preset, "workspace-write")
    values = {"accessMode": access}
    if vendor == "openai":
        values.update(
            approvalPolicy={"handsOff": "never", "readOnly": "never", "fullAccess": "never"}.get(
                preset, "untrusted"
            ),
            approvalsReviewer="user",
        )
    elif vendor == "deepseek":
        values["dshApprovalPolicy"] = "ask" if preset in ("askFirst", "autoRules") else "never"
    elif vendor == "google":
        values.update(
            agyMode="plan" if preset == "readOnly" else "default",
            # 完全访问 = 不限目录 + 不再逐项询问；旧版 agy 不支持免询问参数时只放开目录。
            agyTurbo=preset == "handsOff" or (preset == "fullAccess" and supports_turbo),
        )
    return values


def ultra_effort(vendor, fallback):
    return {"openai": "max", "google": "highest", "deepseek": "highest"}.get(vendor, fallback)


EFFORT_LEVELS = ("off", "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra")


def codex_max_effort(options):
    available = {option["reasoningEffort"] for option in options}
    return next((level for level in reversed(EFFORT_LEVELS[:-1]) if level in available), "max")


def highest_effort(option):
    if not option or not option.options:
        return None
    # ACP choices are model-dependent. Prefer the provider's stronger named
    # levels when present, and its last listed option for otherwise unknown scales.
    rank = {name: index for index, name in enumerate(EFFORT_LEVELS)}
    values = [str(value.value) for value in option.options]
    return max(reversed(values), key=lambda value: rank.get(value.casefold(), -1))


def permission_presets(options):
    vendor = options["vendor"]
    result = []
    for key, (label, description) in PRESETS.items():
        values = preset_values(vendor, key)
        reason = None
        if vendor == "manual" and key != "readOnly":
            reason = "人工席位不在本机执行任何操作"
        elif values["accessMode"] not in options.get("accessModes", ACCESS):
            reason = "运行时不支持此访问范围"
        elif key == "handsOff" and vendor not in ("openai", "deepseek") and not options.get("supportsTurbo"):
            reason = "此运行时或模型不支持免询问模式"
        elif any(
            values[field] not in options.get(capability, [])
            for field, capability in (
                ("agyMode", "agyModes"),
                ("approvalPolicy", "approvalPolicies"),
                ("approvalsReviewer", "approvalsReviewers"),
            )
            if field in values
        ):
            reason = "当前模型缺少此档位所需的原生选项"
        result.append(
            {
                "id": key,
                "label": label,
                "description": description,
                "available": reason is None,
                **({"reason": reason} if reason else {}),
            }
        )
    return result


def legacy_preset(requested):
    if requested["accessMode"] == "read-only" or requested.get("agyMode") == "plan":
        return "readOnly"
    if requested["accessMode"] == "danger-full-access":
        return "fullAccess"
    if requested.get("agyTurbo") or requested.get("approvalPolicy") == "never" or requested.get("dshApprovalPolicy") == "never":
        return "handsOff"
    return "askFirst"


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
        ultra = self.s.obj("hostSettings", "", "current", {}).get("ultraMode") is True
        seat_full = stored.get("permissionPreset") == "fullAccess" and vendor in ("openai", "google")
        if (seat_full or ultra) and member != "scribe" and vendor != "manual":
            # 档位按当前含义生效：早先保存的「完全访问」仍会逐项询问，这里统一改为不再询问。
            catalog = self.s.obj("catalog", "", "google", {})
            supports = catalog.get("supportsTurbo", True) is not False and (
                catalog.get("details", {}).get(model, {}).get("supportsTurbo", True) is not False
            )
            full_access = preset_values(vendor, "fullAccess", supports_turbo=supports)
        else:
            full_access = {}
        if seat_full:
            requested.update(full_access)
        requested["model"] = model
        launch = {**requested, **full_access} if ultra else requested
        if ultra:
            launch["reasoningEffort"] = ultra_effort(vendor, requested["reasoningEffort"])
        access = launch["accessMode"]
        if member == "scribe" or vendor == "manual":
            access = "read-only"
        elif access == "inherit":
            access = "workspace-write"
        gate = "off" if ultra and full_access else requested["planGate"]
        turn = self.f.turn_policy.get((room, member))
        if (
            self.f.run_workspaces.get((room, member), {}).get("taskReadOnly")
            or turn == "read-only"
            or (turn != "execute" and (gate == "always" or gate == "onWrite" and access != "read-only"))
        ):
            access = "read-only"
        can_write = access != "read-only"
        effective = {"model": model, "reasoningEffort": launch["reasoningEffort"], "accessMode": access}
        if ultra and full_access:
            effective.update(ultraMode=True, planGate=gate)
        if vendor == "openai":
            effective.update(
                approvalPolicy=(launch["approvalPolicy"] or "untrusted") if can_write else "never",
                approvalsReviewer=(launch["approvalsReviewer"] or "user") if can_write else "user",
            )
        elif vendor == "deepseek":
            effective["dshApprovalPolicy"] = (launch.get("dshApprovalPolicy") or "ask") if access == "workspace-write" else "never"
        else:
            mode = (launch["agyMode"] or "default") if can_write else "plan"
            effective.update(
                agyMode=mode,
                agentName=requested["agentName"],
                agyTurbo=can_write and launch.get("agyTurbo") is True,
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
        preset = stored.get("permissionPreset") or legacy_preset(requested)
        if not stored.get("permissionPreset") and preset == "askFirst":
            rules = self.s.obj("approvalRules", room, member, {}).get("rules", [])
            if any(rule["decision"] == "allow" for rule in rules):
                preset = "autoRules"
        if member == "scribe" or vendor == "manual":
            preset = "readOnly"
        elif ultra:
            preset = "fullAccess" if can_write else "readOnly"
        policy = self.permission_view(
            room, member, vendor, preset, {**requested, "planGate": gate}, effective, turn, stored.get("permissionPreset")
        )
        return {
            "model": {
                "value": model,
                "source": binding["model_source"] if binding else "profile",
                "profileDefault": profile["model"],
                "verified": bool(binding and binding["verified"]),
            },
            "permission": policy,
            "roomId": room,
            "memberId": member,
            "vendor": vendor,
            "revision": rev,
            "etag": f'"settings-{rev}"',
            "requested": requested,
            "effective": effective,
            "applied": applied,
            "lastApplied": last,
            "writeLockHeld": False,
            "restrictedByWriteLock": False,
        }

    def permission_view(self, room, member, vendor, preset, requested, effective, turn, explicit):
        scoped = self.f.run_workspaces.get((room, member), {})
        seat = self.s.profiles.workspace_row(room, member)
        directory = scoped.get("configuredCwd") or (seat["subdir"] if seat else "") or "本桌工作目录"
        readonly = effective["accessMode"] == "read-only" or effective.get("agyMode") == "plan"
        scope = (
            "只读，可读取：" + directory
            if readonly
            else (
                "可改：系统账户可访问的目录"
                if effective["accessMode"] == "danger-full-access"
                else "可改：" + directory
            )
        )
        if readonly:
            approval = "只允许只读操作，禁止提升写权限"
        elif effective.get("agyTurbo") or effective.get("approvalPolicy") == "never" or effective.get("dshApprovalPolicy") == "never":
            approval = "执行命令不弹出原生审批"
        elif effective.get("approvalsReviewer") == "auto_review":
            approval = "原生审批由自动审阅器处理"
        elif explicit == "askFirst":
            approval = "原生审批请求交给你"
        else:
            approval = "命令和改动触发审批时按宿主规则处理，未命中时询问你"
        if vendor == "openai":
            native = (
                "Codex 实际策略："
                + effective["accessMode"]
                + " · "
                + effective["approvalPolicy"]
                + " · 审批人："
                + ("你" if effective["approvalsReviewer"] == "user" else "自动审阅器")
            )
        elif vendor == "google":
            native = (
                "Agy 实际策略："
                + effective["accessMode"]
                + " · "
                + effective["agyMode"]
                + " · "
                + ("免询问" if effective["agyTurbo"] else "保留审批")
            )
        elif vendor == "deepseek":
            native = "DeepSeek Harness 原生策略：" + effective["accessMode"] + " · 审批 " + effective["dshApprovalPolicy"]
        elif vendor == "manual":
            native = "人工席位：由你把输入交给外部助手，宿主只发布你粘贴回来的回复"
        else:
            native = "ACP 启动策略：" + effective["accessMode"] + " · 审批请求由宿主处理"
        restrictions = []
        if member == "scribe":
            restrictions.append({"source": "scribe", "text": "书记员固定只读"})
        if (
            scoped.get("planGateReadOnly", True)
            and turn != "execute"
            and (
                requested["planGate"] == "always"
                or requested["planGate"] == "onWrite"
                and requested["accessMode"] != "read-only"
            )
        ):
            restrictions.append({"source": "planGate", "text": "本轮须先审计划，目前只读"})
        if scoped.get("taskReadOnly"):
            restrictions.append({"source": "orchestratorTask", "text": "当前指挥任务限制为只读"})
        if turn == "read-only" and not restrictions:
            restrictions.append({"source": "hostGuard", "text": "宿主已将当前回合限制为只读"})
        restrictions.append({"source": "hostGuard", "text": "进入宿主审批的操作须通过路径与 Git 安全守卫"})
        return {
            "preset": preset,
            "effective": dict(effective),
            "summary": [scope, approval, native],
            "restrictions": restrictions,
        }

    async def options(self, vendor, model, refresh=False):
        options = await self.native_options(vendor, model, refresh)
        return {**options, "permissionPresets": permission_presets(options)}

    async def native_options(self, vendor, model, refresh=False):
        if vendor == "deepseek":
            catalog = await self.f.deepseek_catalog(model, refresh=refresh)
            return catalog["details"][model]
        if vendor == "manual":
            return {
                "vendor": vendor,
                "model": "manual",
                "modelName": "人工转交",
                "reasoningEfforts": [],
                "defaultAgyMode": None,
                "defaultReasoningEffort": None,
                "agyModeDetails": [],
                "extraConfigOptions": [],
                "accessModes": ["inherit", "read-only"],
                "approvalPolicies": [],
                "approvalsReviewers": [],
                "agyModes": [],
                "supportsTurbo": False,
                "supportsAgentName": False,
            }
        if vendor.startswith("acp:"):
            p = self.f.profiles.get(vendor[4:], True)
            if model not in p["models"]:
                raise ApiError(400, "unsupported_model", "模型不在配置中")
            return {
                "vendor": vendor,
                "model": model,
                "modelName": model,
                "reasoningEfforts": [],
                "defaultAgyMode": None,
                "defaultReasoningEffort": None,
                "agyModeDetails": [],
                "extraConfigOptions": [],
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
        if vendor == "google":
            from .native import adapter, agy_supports_turbo

            if self.f.factory is adapter and (refresh or "supportsTurbo" not in state):
                async with self.f.catalog_locks[vendor]:
                    state = self.s.obj("catalog", "", vendor, {})
                    if refresh or "supportsTurbo" not in state:
                        supported = await agy_supports_turbo()
                        with self.s.transaction():
                            state = self.s.obj("catalog", "", vendor, {})
                            state["supportsTurbo"] = supported
                            self.s.save("catalog", "", vendor, state)
        info = next((m for m in state.get("modelDetails", []) if m["id"] == model), {})
        return {
            "vendor": vendor,
            "model": model,
            "modelName": info.get("name") or model,
            "defaultReasoningEffort": None,
            "defaultAgyMode": None,
            "agyModeDetails": [],
            "extraConfigOptions": [],
            **state.get("details", {}).get(model, {}),
            "supportsTurbo": vendor == "google"
            and state.get("supportsTurbo", True)
            and state.get("details", {}).get(model, {}).get("supportsTurbo", True),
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
            fields = {
                "permissionPreset",
                "model",
                "reasoningEffort",
                "accessMode",
                "planGate",
                "isolation",
            } | (
                {"approvalPolicy", "approvalsReviewer"}
                if vendor == "openai"
                else {"agyMode", "agyTurbo", "agentName"} if vendor == "google"
                else {"dshApprovalPolicy"} if vendor == "deepseek" else set()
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
            if "dshApprovalPolicy" in body and body["dshApprovalPolicy"] not in ("ask", "never"):
                raise ApiError(400, "unsupported_setting", "DS 审批策略须为 ask 或 never", field="dshApprovalPolicy")
            source = view["model"]["source"]
            if "model" in body:
                source = "profile" if body["model"] is None else "seat"
            explicit = old.get("permissionPreset")
            if body.keys() & NATIVE_PERMISSION_FIELDS:
                explicit = None
            preset = body.get("permissionPreset")
            if "permissionPreset" in body and (not isinstance(preset, str) or preset not in PRESETS):
                raise ApiError(400, "unsupported_setting", "未知权限档位", field="permissionPreset")
            requested = {**view["requested"], **{k: v for k, v in body.items() if k != "permissionPreset"}}
            if source == "profile":
                requested["model"] = view["model"]["profileDefault"]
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
            if preset:
                choice = next(v for v in permission_presets({**opt, "vendor": vendor}) if v["id"] == preset)
                if not choice["available"]:
                    raise ApiError(400, "unsupported_setting", choice["reason"], field="permissionPreset")
                mapped = preset_values(vendor, preset, supports_turbo=opt.get("supportsTurbo") is not False)
                if any(body[k] != v for k, v in mapped.items() if k in body):
                    raise ApiError(400, "unsupported_setting", "档位与原生设置冲突")
                requested.update(mapped)
                explicit = preset
            if vendor == "google" and requested.get("agyTurbo") and opt.get("supportsTurbo") is False:
                raise ApiError(400, "unsupported_setting", "当前模型不支持免询问模式", field="agyTurbo")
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
            if (
                requested == view["requested"]
                and source == view["model"]["source"]
                and explicit == old.get("permissionPreset")
            ):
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
                "permissionPreset": explicit,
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
                self.s.profiles.check_tag(match, self.view(*key)["etag"])
                self.s.bind(*key, None if moving else native, model, source=source)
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
                        source=view["model"]["source"],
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
                    latest = self.s.obj("agentSettings", *key, {})
                    if latest.get("revision", 0) > record["revision"]:
                        old = {**old, "revision": latest["revision"] + 1}
                        if view["model"]["source"] == "profile":
                            old.get("overrides", {}).pop("reasoningEffort", None)
                    self.s.save("agentSettings", *key, old)
                    self.s.sql.execute(
                        "UPDATE host_bindings SET verified=(? AND model=?) WHERE room=? AND member=?",
                        (previous["verified"] if previous else 0, view["model"]["value"], *key),
                    )
                raise
            result = self.view(*key)
            with self.s.transaction():
                self.s.event("member.settings.updated", room, result)
            return result

    def profile_changed(self, member):
        # Called inside the profile mutation. Migration 7 already updated inherited bindings.
        for room in self.s.db.list_rooms():
            if member not in room.member_ids and member != "scribe":
                continue
            binding = self.s.binding(room.id, member)
            record = self.s.obj("agentSettings", room.id, member, {})
            if not binding or binding["model_source"] == "profile":
                record.get("overrides", {}).pop("reasoningEffort", None)
            record["revision"] = record.get("revision", 1) + 1
            self.s.save("agentSettings", room.id, member, record)
            self.s.event("member.settings.updated", room.id, self.view(room.id, member))

    def observed(self, room, member, peer):
        if getattr(peer, "applied", None):
            self.s.save(
                "appliedSettings",
                room,
                member,
                {**peer.applied, "sessionId": peer.sid, "checkedAt": utc_now_iso()},
            )
