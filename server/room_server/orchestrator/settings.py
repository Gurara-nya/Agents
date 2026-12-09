from ..file_store import ApiError

DEFAULTS = {
    "vendor": "openai",
    "planningModel": "gpt-6.2-astra",
    "planningEffort": "high",
    "routineModel": "gpt-6.2-sol",
    "routineEffort": "medium",
    "defaultWorktreeMode": "auto",
    "maxActiveRunsPerRoom": 1,
    "approvalWaitWarnMinutes": 5,
    "defaultMaxIterations": 3,
    "unlimitedChannelSafetyCap": 8,
    "defaultStallMinutes": 20,
    "defaultFollowUpMinutes": 15,
    "defaultMaxNudges": 2,
}


def checked(values, *, inherit=False, store=None):
    if not isinstance(values, dict) or values.keys() - DEFAULTS.keys():
        raise ApiError(400, "invalid_request", "未知指挥者配置")
    for key, value in values.items():
        if key == "maxActiveRunsPerRoom" and (inherit or type(value) is not int or not 1 <= value <= 3):
            raise ApiError(400, "invalid_request", "并发上限仅主机级可设为 1–3", field=key)
        if inherit and value is None:
            continue
        ok = (
            type(value) is int and 1 <= value <= (10 if key == "defaultMaxIterations" else 1440)
            if isinstance(DEFAULTS[key], int)
            else isinstance(value, str) and 0 < len(value.strip()) <= 160
        )
        if key == "defaultWorktreeMode":
            ok = value in ("auto", "always", "serialize")
        if key == "vendor":
            ok = isinstance(value, str) and (
                value in ("google", "openai", "deepseek") or value.startswith("acp:") and len(value) > 4
            )
        if not ok:
            raise ApiError(400, "invalid_request", "配置值无效", field=key)
    vendor = values.get("vendor") or ""
    if store and vendor.startswith("acp:"):
        profile = store.obj("acpProfile", "", vendor[4:])
        if not profile or not profile.get("enabled"):
            raise ApiError(409, "profile_disabled", "所选 ACP 配置尚未启用")
        if profile.get("readOnlyArgs") is None:
            raise ApiError(409, "readonly_unsupported", "此 ACP 未配置只读启动参数")
    return values
