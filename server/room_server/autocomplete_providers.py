"""Asynchronous network adapters dedicated to inline completion. No agent sessions or tool calls."""

import asyncio
import json
import re
from urllib.parse import quote

import aiohttp

from .autocomplete_fim import redact


class ProviderError(Exception):
    """Safe to return to the client; never contains a raw upstream response or request URL."""


NON_CHAT = (
    "embed",
    "tts",
    "whisper",
    "dall-e",
    "gpt-image",
    "imagen",
    "image-generation",
    "image-preview",
    "moderation",
    "transcribe",
    "realtime",
    "audio",
    "sora",
    "veo",
    "rerank",
    "flux",
    "stable-diffusion",
    "speech",
    "babbage",
    "davinci",
    "search-api",
    "aqa",
)
FAST = (
    "gpt-5.4-mini",
    "gpt-5.4-nano",
    "gemini-2.5-flash-lite",
    "gpt-5-nano",
    "gpt-5-mini",
    "gpt-4.1-mini",
    "gpt-4o-mini",
    "gemini-2.5-flash",
    "flash-lite",
    "deepseek-chat",
    "qwen-turbo",
    "qwen-flash",
    "nano",
    "mini",
    "flash",
    "instant",
    "turbo",
    ":1b",
    ":1.5b",
    ":1.7b",
    ":3b",
    "7b",
    "8b",
)


def score(model):
    name = model["id"].lower()
    rank = next((n for n, s in enumerate(FAST) if s in name), len(FAST) + 8)
    return rank + (6 if re.search(r"-20\d\d-\d\d-\d\d", name) else 0), name


def build_request(cfg, system, user):
    provider = cfg["provider"]
    profile = cfg["providers"][provider]
    model = profile["model"]
    base = profile["baseUrl"]
    if not base:
        raise ProviderError("请填写服务地址")
    tokens = cfg["maxTokens"]
    effort = cfg["reasoningEffort"]
    messages = [{"role": "system", "content": system}, {"role": "user", "content": user}]
    if provider == "gemini":
        gen = {
            "maxOutputTokens": tokens,
            "temperature": cfg["temperature"],
            "responseMimeType": "application/json",
        }
        if cfg["topP"] != 1:
            gen["topP"] = cfg["topP"]
        if "2.5" in model.lower() or "flash" in model.lower():
            gen["thinkingConfig"] = {
                "thinkingBudget": {"auto": 0, "none": 0, "minimal": 256, "low": 1024, "medium": 2048}[
                    effort
                ]
            }
        endpoint = base + "/models/" + quote(model.removeprefix("models/"), safe="") + ":generateContent"
        return endpoint, {
            "systemInstruction": {"parts": [{"text": system}]},
            "contents": [{"role": "user", "parts": [{"text": user}]}],
            "generationConfig": gen,
        }
    if provider == "ollama":
        opts = {"num_predict": tokens, "temperature": cfg["temperature"]}
        if cfg["topP"] != 1:
            opts["top_p"] = cfg["topP"]
        return base + "/api/chat", {
            "model": model,
            "messages": messages,
            "format": "json",
            "stream": False,
            "options": opts,
        }
    body = {
        "model": model,
        "messages": messages,
        "stream": False,
        "response_format": {"type": "json_object"},
    }
    name = model.lower().rsplit("/", 1)[-1]
    sampling = True
    if re.match(r"^gpt-5\.[1-9]", name):
        selected = {"auto": "none", "minimal": "low"}.get(effort, effort)
        body.update(reasoning_effort=selected, max_completion_tokens=tokens)
        sampling = selected == "none"
    elif re.match(r"^gpt-5(?:$|-)", name):
        body.update(
            reasoning_effort="minimal" if effort in ("auto", "none") else effort,
            max_completion_tokens=tokens,
        )
        sampling = False
    elif re.match(r"^o[134](?:$|[-.])", name):
        body["max_completion_tokens"] = tokens
        if effort in ("low", "medium"):
            body["reasoning_effort"] = effort
        sampling = False
    else:
        body["max_tokens"] = tokens
    if sampling:
        body["temperature"] = cfg["temperature"]
        if cfg["topP"] != 1:
            body["top_p"] = cfg["topP"]
    return base + "/chat/completions", body


def downgrade(provider, body, error):
    """Only change fields named by the provider's HTTP 400 diagnostic."""
    msg = error.lower()
    if provider == "gemini":
        gen = body["generationConfig"]
        fields = (
            ("thinkingConfig", ("thinking", "thinking_budget")),
            (
                "responseMimeType",
                (
                    "responsemimetype",
                    "response_mime_type",
                    "response mime type",
                    "application/json",
                    "json mode",
                    "json not supported",
                ),
            ),
            ("temperature", ("temperature",)),
            ("topP", ("topp", "top_p")),
        )
    elif provider == "ollama":
        if "format" in msg and "format" in body:
            del body["format"]
            return True
        gen = body["options"]
        fields = tuple((k, (k,)) for k in ("num_predict", "temperature", "top_p"))
    else:
        changed = False
        if "reasoning_effort" in msg and "reasoning_effort" in body:
            old = body["reasoning_effort"]
            supported = msg.split("supported values", 1)[-1] if "supported values" in msg else msg
            if old == "minimal" and re.search(r"['\"]none['\"]", supported):
                body["reasoning_effort"] = "none"
            elif old == "none" and re.search(r"['\"]minimal['\"]", supported):
                body["reasoning_effort"] = "minimal"
                body.pop("temperature", None)
                body.pop("top_p", None)
            else:
                body.pop("reasoning_effort")
            changed = True
        current = "max_completion_tokens" if "max_completion_tokens" in body else "max_tokens"
        alternative = "max_tokens" if current == "max_completion_tokens" else "max_completion_tokens"
        unsupported = any(
            word in msg
            for word in ("unsupported", "not supported", "unknown", "unrecognized", "not allowed")
        )
        if alternative in msg or (current in msg and unsupported):
            body[alternative] = body.pop(current)
            changed = True
        for k in ("temperature", "top_p", "response_format"):
            if k in body and (
                k in msg
                or (
                    k == "response_format"
                    and any(x in msg for x in ("json mode", "response format", "json_object"))
                )
            ):
                del body[k]
                changed = True
        return changed
    changed = False
    for key, aliases in fields:
        if key in gen and any(a in msg for a in aliases):
            del gen[key]
            changed = True
    return changed


def content(provider, data):
    if provider == "gemini":
        candidates = data.get("candidates", [])
        if not candidates:
            return ""
        parts = (candidates[0].get("content") or {}).get("parts", [])
        return "".join(
            p["text"]
            for p in parts
            if isinstance(p, dict) and not p.get("thought") and isinstance(p.get("text"), str)
        )
    if provider == "ollama":
        value = (data.get("message") or {}).get("content", "")
    else:
        choices = data.get("choices") or []
        if not choices:
            return ""
        value = (choices[0].get("message") or {}).get("content", "")
    if isinstance(value, list):
        return "".join(
            p["text"]
            for p in value
            if isinstance(p, dict) and p.get("type", "text") == "text" and isinstance(p.get("text"), str)
        )
    return value if isinstance(value, str) else ""


def http_error(status):
    label = {
        400: "请求参数未被接受",
        401: "API Key 未通过验证",
        403: "服务商拒绝访问",
        404: "地址或模型不存在",
        407: "代理认证失败",
        429: "请求过于频繁或配额不足",
    }.get(status, "上游请求失败")
    return ProviderError(f"HTTP {status} · {label}")


class Providers:
    def __init__(self):
        self.session = None

    async def close(self):
        if self.session is not None:
            await self.session.close()
            self.session = None

    async def request(self, method, url, cfg, key, *, body=None, params=None):
        if self.session is None:
            self.session = aiohttp.ClientSession(trust_env=False, cookie_jar=aiohttp.DummyCookieJar())
        headers = {}
        if key:
            if cfg["provider"] == "gemini":
                headers["x-goog-api-key"] = key
            else:
                headers["Authorization"] = "Bearer " + key
        try:
            async with self.session.request(
                method,
                url,
                headers=headers,
                json=body,
                params=params,
                proxy=cfg["proxyUrl"] or None,
                allow_redirects=False,
                timeout=aiohttp.ClientTimeout(total=cfg["timeoutSec"]),
            ) as response:
                raw = bytearray()
                async for chunk in response.content.iter_chunked(65536):
                    if len(raw) + len(chunk) > 4 * 1024 * 1024:
                        raise ProviderError("上游响应超过大小限制")
                    raw.extend(chunk)
                if response.status >= 300:
                    # Only use this diagnostic for parameter negotiation. Do not log or return it.
                    return response.status, raw[:16384].decode("utf8", errors="replace")
                try:
                    data = json.loads(raw)
                except (ValueError, UnicodeError, RecursionError):
                    raise ProviderError("上游响应不是有效 JSON") from None
                if not isinstance(data, dict):
                    raise ProviderError("上游响应格式无效")
                return response.status, data
        except (aiohttp.ClientError, OSError, ValueError, UnicodeError) as exc:
            if isinstance(exc, TimeoutError):
                raise
            raise ProviderError("无法连接服务，请检查地址、代理或 TLS 配置") from None

    @staticmethod
    def check_key(provider, key):
        if provider != "ollama" and not key:
            raise ProviderError("当前服务商未配置 API Key")

    async def complete(self, cfg, key, system, user):
        provider = cfg["provider"]
        self.check_key(provider, key)
        endpoint, payload = build_request(cfg, system, user)
        try:
            async with asyncio.timeout(cfg["timeoutSec"]):
                for attempt in range(3):
                    status, data = await self.request("POST", endpoint, cfg, key, body=payload)
                    if status < 300:
                        try:
                            return content(provider, data)
                        except (AttributeError, TypeError, KeyError, IndexError):
                            raise ProviderError("模型回复格式无效") from None
                    if status != 400 or attempt == 2 or not downgrade(provider, payload, data):
                        raise http_error(status)
        except TimeoutError:
            raise ProviderError("补全服务请求超时") from None

    @staticmethod
    def list_endpoint(cfg):
        name = cfg["provider"]
        base = cfg["providers"][name]["baseUrl"]
        return base + ("/api/tags" if name == "ollama" else "/models") if base else ""

    async def models(self, cfg, key):
        provider = cfg["provider"]
        self.check_key(provider, key)
        endpoint = self.list_endpoint(cfg)
        if not endpoint:
            raise ProviderError("请填写服务地址")
        result = {}
        params = {"pageSize": 100} if provider == "gemini" else {}
        cursors = set()
        try:
            async with asyncio.timeout(cfg["timeoutSec"]):
                while True:
                    status, data = await self.request("GET", endpoint, cfg, key, params=params)
                    if status >= 300:
                        raise http_error(status)
                    rows = data.get("data" if provider in ("openai", "openai_compat") else "models")
                    if not isinstance(rows, list):
                        raise ProviderError("服务商未返回模型列表")
                    for row in rows:
                        if not isinstance(row, dict):
                            continue
                        if provider == "gemini":
                            methods = row.get("supportedGenerationMethods")
                            if methods is not None and (
                                not isinstance(methods, list) or "generateContent" not in methods
                            ):
                                continue
                            mid = row.get("name", "")
                            if isinstance(mid, str):
                                mid = mid.removeprefix("models/")
                        elif provider == "ollama":
                            mid = row.get("name") or row.get("model", "")
                        else:
                            mid = row.get("id", "")
                        if (
                            not isinstance(mid, str)
                            or not mid.strip()
                            or any(s in mid.lower() for s in NON_CHAT)
                            or re.search(r"[-_/]image($|[-_/])", mid, re.IGNORECASE)
                        ):
                            continue
                        name = row.get("displayName") or row.get("name") or mid
                        desc = row.get("description") or row.get("owned_by") or provider
                        result[mid] = {
                            "id": redact(mid, (key,))[:256],
                            "name": redact(str(name), (key,))[:256],
                            "desc": redact(str(desc), (key,))[:360],
                        }
                    next_page = (
                        data.get("nextPageToken")
                        if provider == "gemini"
                        else data.get("last_id")
                        if data.get("has_more")
                        else None
                    )
                    if not next_page:
                        break
                    if not isinstance(next_page, str) or next_page in cursors or len(cursors) >= 64:
                        raise ProviderError("服务商模型分页游标无效")
                    cursors.add(next_page)
                    params.update({"pageToken" if provider == "gemini" else "after": next_page})
        except TimeoutError:
            raise ProviderError("模型列表请求超时") from None
        return sorted(result.values(), key=score)
