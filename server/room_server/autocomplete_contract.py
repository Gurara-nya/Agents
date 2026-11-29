"""Public catalog, settings, predictions and telemetry schema for paired composer clients."""

from .autocomplete_catalog import (
    BOUNDS,
    DEFAULTS,
    EFFORTS,
    MODES,
    PRESETS,
    PROVIDERS,
    STYLES,
)
from .contract import NS, B, I, N, S, arr, enum, nullable, obj, param, ref


def strict(required="", **fields):
    return {**obj(required, **fields), "additionalProperties": False}


def complete_object(**fields):
    return strict(" ".join(fields), **fields)


def types(s):
    provider = enum(*PROVIDERS)
    style = enum(*STYLES)
    effort = enum(*EFFORTS)
    s["AutocompleteCatalogModel"] = complete_object(id=S, tag=S, desc=S)
    catalog_models = arr(ref("AutocompleteCatalogModel"))
    common = {"label": S, "docsUrl": S, "defaultBaseUrl": S, "defaultModel": S}
    s["AutocompletePreset"] = complete_object(label=S, baseUrl=S, docsUrl=S, models=catalog_models)
    standard = complete_object(**common, models=catalog_models)
    compatible = complete_object(
        **common, presets=complete_object(**{p: ref("AutocompletePreset") for p in PRESETS})
    )
    s["AutocompleteCatalog"] = complete_object(
        providers=complete_object(
            **{p: compatible if p == "openai_compat" else standard for p in PROVIDERS}
        ),
        styles=arr(style),
        reasoningEfforts=arr(effort),
    )
    base = {
        "enabled": B,
        "provider": provider,
        "style": style,
        "reasoningEffort": effort,
        "includeWorkspaceFiles": B,
        "autoTriggerAfterAccept": B,
        "customPromptHint": {**S, "maxLength": 2000},
        "proxyUrl": S,
    }
    read = dict(base)
    write = dict(base)
    for name, (lo, hi) in BOUNDS.items():
        numeric = I if type(DEFAULTS[name]) is int else N
        read[name] = {**numeric, "minimum": lo, "maximum": hi, "default": DEFAULTS[name]}
        write[name] = {**numeric, "description": f"保存时限制在 {lo} 到 {hi}。"}
    safe = {"baseUrl": S, "model": S, "hasApiKey": B, "apiKeyMasked": S}
    credential = {
        "type": "string",
        "maxLength": 8192,
        "writeOnly": True,
        "description": "空字符串保留已保存的密钥。",
    }
    writable = {
        "baseUrl": S,
        "model": {**S, "minLength": 1, "maxLength": 256},
        "apiKey": credential,
        "clearApiKey": B,
        "hasApiKey": {**B, "description": "表单回显，写入时忽略。"},
        "apiKeyMasked": {**S, "description": "表单回显，写入时忽略。"},
    }
    s["AutocompleteSettings"] = complete_object(
        etag=S,
        revision=I,
        **read,
        providers=complete_object(
            **{
                p: complete_object(**safe, **({"preset": enum(*PRESETS)} if p == "openai_compat" else {}))
                for p in PROVIDERS
            }
        ),
    )
    write["providers"] = strict(
        **{
            p: strict(**writable, **({"preset": enum(*PRESETS)} if p == "openai_compat" else {}))
            for p in PROVIDERS
        }
    )
    write.update(etag={**S, "description": "表单回显。版本校验使用 If-Match 请求头。"}, revision=I)
    s["AutocompleteSettingsPatch"] = strict(**write)
    s["AutocompleteOverride"] = strict(**write, **writable, preset=enum(*PRESETS))
    s["AutocompleteProbe"] = strict(override=ref("AutocompleteOverride"))
    s["AutocompleteModels"] = complete_object(
        ok=B,
        provider=provider,
        endpoint=S,
        count=I,
        models=arr(complete_object(id=S, name=S, desc=S)),
        latencyMs=I,
        error=S,
    )
    s["AutocompleteTest"] = complete_object(
        ok=B, provider=provider, model=S, latencyMs=I, sample=S, error=S
    )
    s["AutocompleteInput"] = strict(
        "prefix",
        roomId=NS,
        prefix=S,
        suffix=S,
        mode=enum(*MODES),
        recipients={**arr(S), "maxItems": 32},
        replyToId=NS,
        forceFresh=B,
        editorId={**S, "minLength": 1, "maxLength": 100},
        style=nullable(style),
    )
    s["AutocompletePrediction"] = complete_object(
        completion=S,
        mode=enum("ai", "local_fallback", "disabled", "idle", "error"),
        provider=provider,
        model=S,
        style=style,
        latencyMs=I,
        fromCache=B,
        contextTurns=I,
        error=S,
    )
    s["AutocompleteEvent"] = strict(
        "event",
        event=enum("accept", "partial_accept", "dismiss", "send"),
        chars={**I, "minimum": 0},
        roomId=NS,
    )
    s["AutocompleteStats"] = complete_object(
        **{
            k: I
            for k in (
                "predictions",
                "aiPredictions",
                "cacheHits",
                "accepts",
                "partialAccepts",
                "dismisses",
                "totalAccepts",
                "charsAccepted",
                "messagesSent",
                "avgLatencyMs",
                "since",
            )
        },
        acceptRate=N,
        cacheHitRate=N,
        byProvider={"type": "object", "additionalProperties": I},
    )


def routes(add, paths):
    add(
        "GET",
        "autocomplete/catalog",
        "autocompleteCatalog",
        "读取补全服务商和预设",
        ref("AutocompleteCatalog"),
    )
    add(
        "GET",
        "autocomplete/settings",
        "autocompleteSettings",
        "读取脱敏的宿主补全设置",
        ref("AutocompleteSettings"),
    )
    add(
        "PATCH",
        "autocomplete/settings",
        "updateAutocompleteSettings",
        "局部保存设置并广播脱敏结果",
        ref("AutocompleteSettings"),
        body=ref("AutocompleteSettingsPatch"),
        q=(param("If-Match", where="header"),),
    )
    add(
        "POST",
        "autocomplete/models",
        "autocompleteModels",
        "拉取当前设置或临时表单的模型列表",
        ref("AutocompleteModels"),
        body=ref("AutocompleteProbe"),
    )
    add(
        "POST",
        "autocomplete/test",
        "testAutocomplete",
        "使用固定草稿测试服务商",
        ref("AutocompleteTest"),
        body=ref("AutocompleteProbe"),
    )
    add(
        "POST",
        "autocomplete/predict",
        "predictAutocomplete",
        "预测用户光标处的续写",
        ref("AutocompletePrediction"),
        body=ref("AutocompleteInput"),
    )
    add("GET", "autocomplete/stats", "autocompleteStats", "读取补全使用统计", ref("AutocompleteStats"))
    add(
        "POST",
        "autocomplete/events",
        "recordAutocompleteEvent",
        "记录采纳、放弃或发送",
        ref("AutocompleteStats"),
        body=ref("AutocompleteEvent"),
    )
    add(
        "POST",
        "autocomplete/stats/reset",
        "resetAutocompleteStats",
        "重新开始统计",
        ref("AutocompleteStats"),
        body=strict(),
    )
    settings = paths["/api/v1/autocomplete/settings"]
    for verb in ("get", "patch"):
        settings[verb]["responses"]["200"]["headers"] = {"ETag": {"schema": S}}
    settings["patch"]["responses"]["412"] = {"$ref": "#/components/responses/HostError"}
    for path in ("models", "test", "stats/reset"):
        paths["/api/v1/autocomplete/" + path]["post"]["requestBody"]["required"] = False
