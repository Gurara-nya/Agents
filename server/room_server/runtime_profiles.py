"""Manually enabled local ACP executables and their declared launch modes."""

import os
import re
from pathlib import Path

from .agent_settings import model_option
from .file_store import ApiError
from .models import utc_now_iso
from .native import Agy, NativeFailure


class Profiles:
    def __init__(self, f):
        self.f = f
        self.s = f.store

    def get(self, pid, enabled=False):
        p = self.s.obj("acpProfile", "", pid)
        if not p:
            raise ApiError(404, "profile_not_found", "ACP 配置不存在")
        if enabled and not p["enabled"]:
            raise ApiError(409, "profile_disabled", "请手动启用 ACP 运行时")
        return p

    def put(self, pid, body, tag, new=False):
        if not isinstance(pid, str) or not re.fullmatch("[a-z][a-z0-9_-]{0,47}", pid):
            raise ApiError(400, "invalid_profile", "ACP 标识无效")
        old = self.s.obj("acpProfile", "", pid)
        if old:
            if new:
                raise ApiError(409, "profile_exists", "配置已存在")
            self.s.profiles.check_tag(tag, old["etag"])
        elif not new:
            raise ApiError(404, "profile_not_found", "配置不存在")
        if set(body) - {
            "id",
            "name",
            "executable",
            "args",
            "readOnlyArgs",
            "models",
            "enabled",
            "termsAcknowledged",
            "loginInstructions",
        }:
            raise ApiError(400, "invalid_profile", "配置字段无效")
        p = {
            **(
                old
                or {
                    "enabled": False,
                    "termsAcknowledged": False,
                    "args": [],
                    "models": ["default"],
                    "readOnlyArgs": None,
                }
            ),
            **body,
        }
        if (
            old
            and any(p.get(k) != old.get(k) for k in ("executable", "args", "readOnlyArgs"))
            and "termsAcknowledged" not in body
        ):
            p.update(enabled=False, termsAcknowledged=False)
        exe = Path(p.get("executable", ""))
        if (
            not exe.is_absolute()
            or not exe.is_file()
            or (os.name == "nt" and exe.suffix.lower() != ".exe")
            or not os.access(exe, os.X_OK)
        ):
            raise ApiError(400, "invalid_executable", "需要已安装的可执行文件绝对路径")
        p["executable"] = str(exe.resolve())
        for k in ("args", "readOnlyArgs", "models"):
            a = p.get(k)
            if k == "readOnlyArgs" and a is None:
                continue
            if (
                not isinstance(a, list)
                or len(a) > 80
                or any(not isinstance(v, str) or "\0" in v or len(v) > 2048 for v in a)
            ):
                raise ApiError(400, "invalid_profile", "参数列表无效", field=k)
        if not p["models"] or any(not v for v in p["models"]):
            raise ApiError(400, "invalid_profile", "至少需要一个模型")
        if p["readOnlyArgs"] == p["args"]:
            raise ApiError(400, "invalid_profile", "只读启动配置须明确区分")
        if (
            type(p["enabled"]) != bool
            or type(p["termsAcknowledged"]) != bool
            or p["enabled"]
            and not p["termsAcknowledged"]
        ):
            raise ApiError(400, "terms_required", "启用前请确认已核对厂商条款与启动权限")
        if old and any(self.s.profiles.profile(m)["vendor"] == "acp:" + pid for _, m in self.f.peers):
            raise ApiError(409, "member_busy", "请先停止此运行时的席位")
        rev = (old or {}).get("revision", 0) + 1
        p.update(
            id=pid,
            vendor="acp:" + pid,
            name=p.get("name") or pid,
            revision=rev,
            etag=f'"acp-{rev}"',
            updatedAt=utc_now_iso(),
        )
        with self.s.transaction():
            self.s.save("acpProfile", "", pid, p, "runtime.profile.updated")
        return p

    def remove(self, pid, tag):
        p = self.get(pid)
        self.s.profiles.check_tag(tag, p["etag"])
        if self.s.sql.execute("SELECT 1 FROM member_profiles WHERE vendor=?", ("acp:" + pid,)).fetchone():
            raise ApiError(409, "profile_in_use", "成员仍引用此运行时")
        with self.s.transaction():
            self.s.sql.execute(
                "DELETE FROM host_objects WHERE kind='acpProfile' AND room='' AND id=?", (pid,)
            )
            self.s.event("runtime.profile.updated", None, {"id": pid, "deleted": True})
        return {"deleted": True, "id": pid}

    def peer(self, vendor, cwd, url, token, settings):
        p = self.get(vendor[4:], True)
        readonly = settings["accessMode"] == "read-only"
        args = p["readOnlyArgs"] if readonly else p["args"]
        if args is None:
            raise ApiError(409, "readonly_unsupported", "未配置此运行时的只读启动方式")
        return GenericACP(cwd, url, token, command=[p["executable"], *args])


class GenericACP(Agy):
    async def setup(self, sid, model, writable):
        if sid:
            caps = self.client.agent_capabilities
            if "resume" in (caps.get("sessionCapabilities") or {}):
                result = await self.client.resume_session(sid, mcp_servers=self.mcp())
            elif caps.get("loadSession"):
                result = await self.client.load_session(sid, mcp_servers=self.mcp())
            else:
                raise NativeFailure("ACP 运行时未声明恢复既有会话的能力")
        else:
            result = await self.client.new_session(mcp_servers=self.mcp())
        self.sid = result.session_id
        self.reported_cwd = result.raw.get("cwd")
        opt = model_option(result.config_options)
        if opt and opt.current_value != model:
            opts = await self.client.set_config_option(self.sid, opt.id, model)
            opt = model_option(opts)
        if opt and opt.current_value != model:
            raise NativeFailure("ACP 运行时未确认所选模型")
        if not opt and model != "default":
            raise NativeFailure("此 ACP 未提供模型选择，请使用 default")
        self.model = model
        self.applied = {
            "model": model,
            "accessMode": self.settings["accessMode"],
            "source": "registeredLaunchProfile",
        }
        return self.sid
