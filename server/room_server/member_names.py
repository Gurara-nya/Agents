"""Resolve public names and legacy tool addresses within a single room roster."""

import re


def _fold(value):
    return re.sub(r"[\s@]", "", value).casefold()


def public_authors(roster):
    return {
        "user": "用户",
        "system": "系统",
        "scribe": "书记员",
        "orchestrator": "指挥者",
        "@orchestrator": "指挥者",
        **{p["id"]: p["name"] for p in roster},
    }


class MemberNames:
    def __init__(self, roster):
        self.ids = {p["id"] for p in roster}
        self.by_name = {}
        self.by_id = {_fold(mid): mid for mid in self.ids}
        for profile in roster:
            for name in (profile["name"], *(profile.get("aliases") or [])):
                self.by_name.setdefault(_fold(name), set()).add(profile["id"])

    def one(self, name):
        if not isinstance(name, str):
            return None
        key = _fold(name)
        if key in {"user", "用户", "我"}:
            return "user"
        if name.strip() in self.ids:
            return name.strip()
        hits = self.by_name.get(key)
        if hits:
            return next(iter(hits)) if len(hits) == 1 else None
        return self.by_id.get(key)

    def many(self, names):
        ids, unknown = [], []
        for name in names:
            mid = self.one(name)
            if mid is None:
                unknown.append(name)
            elif mid not in ids:
                ids.append(mid)
        return ids, unknown
