"""Host-owned inline completion; a prediction never posts a message or starts a room agent."""

import hashlib
import json
import time
from collections import OrderedDict

from .autocomplete_context import ComposerContext
from .autocomplete_fim import anchored_completion, heuristic, prompt, redact
from .autocomplete_providers import ProviderError, Providers
from .autocomplete_settings import AutocompleteStore
from .file_store import ApiError


class Autocomplete:
    def __init__(self, ledger, *, clock=time.monotonic):
        self.store = AutocompleteStore(ledger)
        self.context = ComposerContext(ledger, clock)
        self.network = Providers()
        self.clock = clock
        self.cache = OrderedDict()

    def configure(self, body, etag):
        result = self.store.patch(body, etag)
        self.cache.clear()
        return result

    @staticmethod
    def elapsed(start):
        return round((time.perf_counter() - start) * 1000)

    async def predict(self, body):
        start = time.perf_counter()
        revision, cfg = self.store.config()
        provider = cfg["provider"]
        model = cfg["providers"][provider]["model"]
        style = body.get("style") or cfg["style"]
        prefix = body["prefix"]
        suffix = body.get("suffix", "")
        room = body.get("roomId") or None
        reply = body.get("replyToId") or None
        fresh = body.get("forceFresh", False)
        result = {
            "completion": "",
            "mode": "idle",
            "provider": provider,
            "model": model,
            "style": style,
            "latencyMs": 0,
            "fromCache": False,
            "contextTurns": 0,
            "error": "",
        }
        if not cfg["enabled"]:
            result["mode"] = "disabled"
            return result
        if (
            not prefix.strip()
            or not prefix.rsplit("\n", 1)[-1].strip()
            or (not fresh and len(prefix.strip()) < cfg["minChars"])
        ):
            return result

        try:
            known = await self.store.prediction_keys(provider)
            key = known.get(provider, "")
            secrets = tuple(sorted(known.values(), key=len, reverse=True))
            context = await self.context.build(
                room, reply, body.get("mode") or "group", body.get("recipients") or [], cfg, secrets
            )
            result["contextTurns"] = len(context["history"])
            safe_prefix = redact(prefix, secrets)
            safe_suffix = redact(suffix, secrets)
            system, user, anchor = prompt(
                safe_prefix, safe_suffix, context, style, redact(cfg["customPromptHint"], secrets)
            )
            # Include actual public context and full draft identity, not just the number of messages.
            identity = json.dumps(
                [revision, room, reply, style, system, user, prefix, suffix],
                ensure_ascii=False,
                separators=(",", ":"),
            )
            cache_key = hashlib.sha256(identity.encode()).digest()
            now = self.clock()
            for expired in [k for k, (at, _) in self.cache.items() if now - at >= 45]:
                del self.cache[expired]
            if fresh:
                self.cache.pop(cache_key, None)
            entry = self.cache.get(cache_key)
            if self.store.config()[0] != revision:
                return self.superseded(result, start)
            if entry and not fresh:
                self.cache.move_to_end(cache_key)
                result.update(entry[1], fromCache=True, latencyMs=self.elapsed(start))
                self.store.prediction(provider, result["latencyMs"], ai=False, cached=True)
                return result
            if provider != "ollama" and not key:
                result.update(
                    mode="local_fallback",
                    model="local-heuristic",
                    completion=heuristic(safe_prefix, safe_suffix, context, style),
                )
            else:
                raw = await self.network.complete(cfg, key, system, user)
                result.update(
                    mode="ai",
                    completion=anchored_completion(redact(raw, secrets), safe_prefix, anchor, safe_suffix),
                )
            if self.store.config()[0] != revision:
                return self.superseded(result, start)
            result["latencyMs"] = self.elapsed(start)
            if result["completion"]:
                self.cache[cache_key] = (self.clock(), dict(result))
                self.cache.move_to_end(cache_key)
                if len(self.cache) > 96:
                    self.cache.popitem(last=False)
            self.store.prediction(provider, result["latencyMs"], ai=result["mode"] == "ai", cached=False)
        except ApiError as exc:
            if exc.code != "autocomplete_key_store_unavailable":
                raise
            result.update(mode="error", error=str(exc), latencyMs=self.elapsed(start))
        except ProviderError as exc:
            result.update(mode="error", error=str(exc), latencyMs=self.elapsed(start))
        return result

    def superseded(self, result=None, start=None):
        # The client may already have disabled completion or changed destinations.
        _, cfg = self.store.config()
        return {
            **(result or {"fromCache": False, "error": ""}),
            "latencyMs": self.elapsed(start) if start is not None else 0,
            "contextTurns": 0,
            "completion": "",
            "mode": "idle" if cfg["enabled"] else "disabled",
            "provider": cfg["provider"],
            "model": cfg["providers"][cfg["provider"]]["model"],
            "style": cfg["style"],
        }

    async def models(self, override):
        start = time.perf_counter()
        _, cfg, override_key = self.store.connection(override)
        result = {
            "ok": False,
            "provider": cfg["provider"],
            "endpoint": self.network.list_endpoint(cfg),
            "count": 0,
            "models": [],
            "error": "",
        }
        try:
            key = await self.store.probe_key(cfg["provider"], override_key)
            rows = await self.network.models(cfg, key)
            result.update(ok=True, models=rows, count=len(rows))
        except (ProviderError, ApiError) as exc:
            result["error"] = str(exc)
        return {**result, "latencyMs": self.elapsed(start)}

    async def test(self, override):
        start = time.perf_counter()
        _, cfg, override_key = self.store.connection(override)
        provider = cfg["provider"]
        result = {
            "ok": False, "provider": provider, "model": cfg["providers"][provider]["model"], "sample": "", "error": ""
        }
        prefix = "帮我检查一下这个函数的"
        try:
            key = await self.store.probe_key(provider, override_key)
            system, user, anchor = prompt(
                prefix, "", {}, cfg["style"], redact(cfg["customPromptHint"], (key,))
            )
            raw = await self.network.complete(cfg, key, system, user)
            sample = anchored_completion(redact(raw, (key,)), prefix, anchor, "")
            if not sample:
                raise ProviderError("服务已响应，但未返回符合锚点的续写")
            result.update(ok=True, sample=sample)
        except (ProviderError, ApiError) as exc:
            result["error"] = str(exc)
        return {**result, "latencyMs": self.elapsed(start)}
