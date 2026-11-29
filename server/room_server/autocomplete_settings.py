"""Host-owned autocomplete settings, CurrentUser DPAPI credentials and aggregate usage."""

import asyncio
import json
import math
import time
from copy import deepcopy
from pathlib import Path
from urllib.parse import urlsplit

from .autocomplete_catalog import (
    BOUNDS,
    DEFAULTS,
    EFFORTS,
    PRESETS,
    PROVIDERS,
    STYLES,
    defaults,
)
from .autocomplete_keys import HostKeys
from .file_store import ApiError


def invalid(field):
    raise ApiError(400, "invalid_autocomplete_settings", "补全设置字段无效", field=field)


def checked_url(value, field):
    if not isinstance(value, str) or len(value) > 2048:
        invalid(field)
    url = value.strip().rstrip("/")
    if not url:
        return ""
    try:
        parsed = urlsplit(url)
        port = parsed.port
        if (
            parsed.scheme not in ("http", "https")
            or not parsed.hostname
            or parsed.username is not None
            or parsed.password is not None
            or parsed.query
            or parsed.fragment
            or port == 0
            or any(ord(c) <= 32 or ord(c) == 127 or c == "\\" for c in url)
        ):
            invalid(field)
    except ValueError:
        invalid(field)
    return url


def merge_settings(current, patch):
    """Return a new config and ephemeral credential operations; plaintext never enters the config."""
    cfg = deepcopy(current)
    keys = {}
    for name, value in patch.items():
        if name in ("providers", "revision", "etag"):
            continue
        if name not in DEFAULTS:
            invalid(name)
        if name in BOUNDS:
            lo, hi = BOUNDS[name]
            if type(value) not in (int, float) or (type(value) is float and not math.isfinite(value)):
                invalid(name)
            value = max(lo, min(hi, value))
            if type(DEFAULTS[name]) is int:
                value = int(value)
        elif name in ("provider", "style", "reasoningEffort"):
            choices = {"provider": PROVIDERS, "style": STYLES, "reasoningEffort": EFFORTS}[name]
            if not isinstance(value, str) or value not in choices:
                invalid(name)
        elif name == "proxyUrl":
            value = checked_url(value, name)
        elif name == "customPromptHint":
            if not isinstance(value, str) or len(value) > 2000:
                invalid(name)
        elif type(value) is not bool:
            invalid(name)
        cfg[name] = value

    profiles = patch.get("providers", {})
    if not isinstance(profiles, dict):
        invalid("providers")
    for provider, changes in profiles.items():
        if provider not in PROVIDERS or not isinstance(changes, dict):
            invalid("providers")
        allowed = {"baseUrl", "model", "apiKey", "clearApiKey", "hasApiKey", "apiKeyMasked"}
        if provider == "openai_compat":
            allowed.add("preset")
        if changes.keys() - allowed:
            invalid("providers." + provider)
        profile = cfg["providers"][provider]
        if "preset" in changes:
            preset = changes["preset"]
            if not isinstance(preset, str) or preset not in PRESETS:
                invalid("preset")
            if preset != profile["preset"]:
                _, url, _, entries = PRESETS[preset]
                profile.update(preset=preset, baseUrl=url, model=entries[0]["id"])
        if "baseUrl" in changes:
            profile["baseUrl"] = checked_url(changes["baseUrl"], "baseUrl")
        if "model" in changes:
            model = changes["model"]
            if (
                not isinstance(model, str)
                or not model.strip()
                or len(model) > 256
                or any(ord(c) < 32 for c in model)
            ):
                invalid("model")
            profile["model"] = model.strip()
        raw = changes.get("apiKey", "")
        clear = changes.get("clearApiKey", False)
        if not isinstance(raw, str) or len(raw) > 8192 or type(clear) is not bool:
            invalid("apiKey")
        key = raw.strip()
        if any(ord(c) < 32 or ord(c) == 127 for c in key):
            invalid("apiKey")
        if clear:
            keys[provider] = None
        elif key:
            keys[provider] = key
    return cfg, keys


def empty_stats():
    return {
        "predictions": 0,
        "aiPredictions": 0,
        "cacheHits": 0,
        "accepts": 0,
        "partialAccepts": 0,
        "dismisses": 0,
        "charsAccepted": 0,
        "messagesSent": 0,
        "totalLatencyMs": 0,
        "byProvider": {},
        "since": int(time.time()),
    }


class AutocompleteStore:
    def __init__(self, ledger):
        self.ledger = ledger
        self.sql = ledger.sql
        self.keys = HostKeys(
            None if ledger.db._path == ":memory:" else Path(ledger.db._path).resolve().parent
        )
        self.sql.executescript("""
        CREATE TABLE IF NOT EXISTS autocomplete_state(
            id INTEGER PRIMARY KEY CHECK(id=1),revision INTEGER NOT NULL,config TEXT NOT NULL,stats TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS autocomplete_keys(
            provider TEXT PRIMARY KEY,protected BLOB NOT NULL,masked TEXT NOT NULL);
        """)
        with self.sql:
            self.sql.execute(
                "INSERT OR IGNORE INTO autocomplete_state VALUES(1,1,?,?)",
                (json.dumps(defaults()), json.dumps(empty_stats())),
            )
            if "destination" not in {
                r[1] for r in self.sql.execute("PRAGMA table_info(autocomplete_keys)")
            }:
                self.sql.execute("ALTER TABLE autocomplete_keys ADD COLUMN destination TEXT")
                _, cfg = self.config()
                for (name,) in self.sql.execute("SELECT provider FROM autocomplete_keys").fetchall():
                    if name in cfg["providers"]:
                        self.sql.execute(
                            "UPDATE autocomplete_keys SET destination=? WHERE provider=?",
                            (self.destination(cfg, name), name),
                        )

    @staticmethod
    def destination(cfg, provider):
        return json.dumps([cfg["providers"][provider]["baseUrl"], cfg["proxyUrl"]], separators=(",", ":"))

    def config(self):
        row = self.sql.execute("SELECT revision,config FROM autocomplete_state WHERE id=1").fetchone()
        return row[0], json.loads(row[1])

    def public(self):
        rev, cfg = self.config()
        masks = {
            name: mask
            for name, mask, bound in self.sql.execute(
                "SELECT provider,masked,destination FROM autocomplete_keys"
            )
            if name in cfg["providers"] and bound == self.destination(cfg, name)
        }
        for name, prof in cfg["providers"].items():
            prof.update(hasApiKey=name == "ollama" or name in masks, apiKeyMasked=masks.get(name, ""))
        return {"etag": f'"ac-{rev}"', "revision": rev, **cfg}

    def patch(self, changes, tag):
        with self.ledger.transaction():
            rev, current = self.config()
            if tag is not None and tag.strip() not in ("*", f'"ac-{rev}"'):
                raise ApiError(412, "revision_conflict", "补全设置已更新，请重新读取", etag=f'"ac-{rev}"')
            cfg, keys = merge_settings(current, changes)
            for provider, key in keys.items():
                if key is None:
                    self.sql.execute("DELETE FROM autocomplete_keys WHERE provider=?", (provider,))
                else:
                    blob = self.keys.protect(key, provider)
                    masked = "••••" + (key[-4:] if len(key) > 8 else "")
                    self.sql.execute(
                        """INSERT INTO autocomplete_keys(provider,protected,masked,destination) VALUES(?,?,?,?) ON CONFLICT(provider)
                        DO UPDATE SET protected=excluded.protected,masked=excluded.masked,destination=excluded.destination""",
                        (provider, blob, masked, self.destination(cfg, provider)),
                    )
            self.sql.execute(
                "UPDATE autocomplete_state SET revision=revision+1,config=? WHERE id=1",
                (json.dumps(cfg, ensure_ascii=False),),
            )
            result = self.public()
            self.ledger.event("autocomplete.settings.updated", None, result)
        return result

    async def probe_key(self, provider, override):
        if override is not None:
            return override
        row = self.sql.execute(
            "SELECT protected FROM autocomplete_keys WHERE provider=?", (provider,)
        ).fetchone()
        return await asyncio.to_thread(self.keys.unprotect, row[0], provider) if row else ""

    async def prediction_keys(self, active):
        rows = self.sql.execute("SELECT provider,protected FROM autocomplete_keys").fetchall()
        if not rows:
            return {}

        def unlock():
            result = {}
            for provider, blob in rows:
                try:
                    result[provider] = self.keys.unprotect(blob, provider)
                except ApiError:
                    if provider == active:
                        raise
            return result

        return await asyncio.to_thread(unlock)

    def connection(self, override=None):
        rev, saved = self.config()
        patch = dict(override or {})
        provider = patch.get("provider", saved["provider"])
        if not isinstance(provider, str) or provider not in PROVIDERS:
            invalid("provider")
        profiles = deepcopy(patch.get("providers", {}))
        if not isinstance(profiles, dict):
            invalid("providers")
        flat = {
            k: patch.pop(k) for k in ("baseUrl", "model", "apiKey", "clearApiKey", "preset") if k in patch
        }
        if flat:
            inner = profiles.get(provider, {})
            if not isinstance(inner, dict):
                invalid("providers")
            profiles[provider] = {**inner, **flat}
        patch["providers"] = profiles
        cfg, keys = merge_settings(saved, patch)
        if provider in keys:
            secret = keys[provider] or ""
        elif (
            saved["providers"][provider]["baseUrl"] == cfg["providers"][provider]["baseUrl"]
            and saved["proxyUrl"] == cfg["proxyUrl"]
        ):
            secret = None
        else:
            secret = ""  # An unsaved destination or proxy must not receive the saved credential.
        return rev, cfg, secret

    def _counts(self):
        return json.loads(self.sql.execute("SELECT stats FROM autocomplete_state WHERE id=1").fetchone()[0])

    def _write_counts(self, value):
        self.sql.execute("UPDATE autocomplete_state SET stats=? WHERE id=1", (json.dumps(value),))

    def stats(self):
        counts = self._counts()
        elapsed = counts.pop("totalLatencyMs")
        total = counts["predictions"]
        accepts = counts["accepts"] + counts["partialAccepts"]
        return {
            **counts,
            "totalAccepts": accepts,
            "avgLatencyMs": round(elapsed / counts["aiPredictions"]) if counts["aiPredictions"] else 0,
            "acceptRate": round(min(100, 100 * accepts / total), 1) if total else 0.0,
            "cacheHitRate": round(100 * counts["cacheHits"] / total, 1) if total else 0.0,
        }

    def prediction(self, provider, latency, *, ai, cached):
        with self.ledger.transaction():
            counts = self._counts()
            counts["predictions"] += 1
            if cached:
                counts["cacheHits"] += 1
            elif ai:
                counts["aiPredictions"] += 1
                counts["totalLatencyMs"] += latency
                counts["byProvider"][provider] = counts["byProvider"].get(provider, 0) + 1
            self._write_counts(counts)

    def event(self, event, chars=0):
        field = {
            "accept": "accepts",
            "partial_accept": "partialAccepts",
            "dismiss": "dismisses",
            "send": "messagesSent",
        }[event]
        with self.ledger.transaction():
            counts = self._counts()
            counts[field] += 1
            if event in ("accept", "partial_accept"):
                counts["charsAccepted"] += chars
            self._write_counts(counts)
        return self.stats()

    def reset(self):
        with self.ledger.transaction():
            self._write_counts(empty_stats())
        return self.stats()
