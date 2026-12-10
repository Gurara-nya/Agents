"""Read-only file evidence for a turn, keyed by native item and retained patch spans."""

import hashlib
import json
from collections import OrderedDict
from pathlib import Path

from agy_acp.paths import acp_file_path

from .file_store import ApiError, number, project_root, relative
from .patches import display_path, file_id, parse_patch, posix_workspace


class ProcessFiles:
    def __init__(self, trace):
        self.trace = trace
        self.cache = OrderedDict()
        self.epoch = trace.s.rollback_epoch

    def invalidate(self, room, key):
        self.cache.pop((room, key), None)

    def _workspace_project(self, workspace):
        db = self.trace.s.db
        if workspace.get("projectId"):
            return db.get_project(workspace["projectId"])
        location = workspace.get("projectRoot") or workspace.get("configuredCwd")
        location = Path(acp_file_path(location or ""))
        if not location.is_absolute():
            return None
        candidates = [p for p in db.list_projects() if location.is_relative_to(p.path)]
        return max(candidates, key=lambda p: len(Path(p.path).parts), default=None)

    def _with_links(self, room, key, items):
        if not items:
            return []
        workspace = json.loads(self.trace._row(room, key)["workspace"])
        project = self._workspace_project(workspace)
        root = None
        if project and Path(acp_file_path(workspace.get("projectRoot") or project.path)) == Path(
            project.path
        ):
            try:
                root = project_root(self.trace.s.db, project.id, require_online=False)
            except (ApiError, OSError, RuntimeError):
                pass
        isolated = workspace.get("isolation") == "worktree"
        if isolated:
            owned = self.trace.s.obj("worktree", room, workspace.get("memberId"), {})
            path = Path(owned.get("worktreeRoot") or ".")
            root = (
                path
                if owned.get("worktreeRoot") == workspace.get("worktreeRoot") and path.resolve() == path
                else None
            )
        result = []
        for item in items:
            path, exists = None, False
            if root is not None:
                try:
                    ref = relative(root, item["path"])
                    path, exists = ref.relative_to(root).as_posix(), ref.is_file()
                except (ApiError, OSError, RuntimeError):
                    pass
            result.append(
                {
                    **item,
                    "projectId": project.id if project else None,
                    "projectPath": None if isolated else path,
                    **(
                        {"worktreePath": path, "worktreeRoot": str(root) if root else None}
                        if isolated
                        else {}
                    ),
                    "exists": exists,
                }
            )
        return result

    def catalog(self, room, key):
        result = self.evidence(room, key)
        return {**result, "items": self._with_links(room, key, result["items"])}

    def evidence(self, room, key):
        if self.epoch != self.trace.s.rollback_epoch:
            self.cache.clear()
            self.epoch = self.trace.s.rollback_epoch
        cache_key = (room, key)
        if cache_key in self.cache:
            self.cache.move_to_end(cache_key)
            return self.cache[cache_key]
        run = self.trace._row(room, key)
        if not run:
            summary, _ = self.trace._legacy(room, key)
            return {
                "items": [],
                "spans": {},
                "availability": summary["availability"],
                "complete": False,
                "changedCount": 0,
                "readCount": 0,
                "proposedCount": 0,
            }
        workspace = json.loads(run["workspace"])
        if not workspace.get("projectRoot") and (project := self._workspace_project(workspace)):
            workspace["projectRoot"] = project.path
        rows = self.trace.sql.execute(
            """SELECT seq,id,category,kind,state,attributes,truncated,step_revision FROM process_steps
           WHERE room=? AND run=? AND category IN ('changes','tools') ORDER BY seq""",
            (room, key),
        )
        by_path = {}
        applied = {}
        net = {}
        has_net = False
        net_complete = False
        net_revision = -1
        complete = not bool(run["limited"])
        path_key = str if posix_workspace(workspace) else str.casefold

        def touch(path, sid, op):
            k = path_key(path)
            if k not in by_path:
                by_path[k] = {
                    "id": file_id(k), "path": path, "oldPath": None, "operations": [], "stepIds": [], "proposed": False
                }
            f = by_path[k]
            if op not in f["operations"]:
                f["operations"].append(op)
            if sid not in f["stepIds"]:
                f["stepIds"].append(sid)
            return k, f

        for row in rows:
            attrs = json.loads(row["attributes"])
            sid = row["id"]
            if row["category"] == "tools":
                kind = attrs.get("toolKind")
                paths = attrs.get("paths") if isinstance(attrs.get("paths"), list) else []
                if attrs.get("path"):
                    paths = [*paths, attrs["path"]]
                if isinstance(attrs.get("locations"), str):
                    paths = [*paths, *attrs["locations"].splitlines()]
                if kind in ("read", "edit", "delete", "move", "search"):
                    for value in paths:
                        path = display_path(value, workspace)
                        if path:
                            touch(path, sid, kind if row["state"] == "done" else "attempt")
                if row["state"] == "done":
                    for action in attrs.get("commandActions", []):
                        if (
                            isinstance(action, dict)
                            and action.get("type") == "read"
                            and (path := display_path(action.get("path"), workspace))
                        ):
                            touch(path, sid, "read")
                continue
            scope = attrs.get("patchScope") or ("proposal" if row["kind"] == "proposal" else "legacy")
            text = self.trace.public_text(row["seq"])
            files = parse_patch(text)
            clipped = bool(
                row["truncated"]
                or attrs.get("fileListTruncated")
                or (type(attrs.get("fileCount")) is int and len(files) < attrs["fileCount"])
                or (text.strip() and not files)
                or (files and files[-1]["offset"] + files[-1]["length"] < len(text))
            )
            if scope == "turn":
                has_net = True
                net.clear()
                net_complete = not clipped
                net_revision = row["step_revision"]
            if clipped:
                complete = False
            targets = {
                path_key(p)
                for ch in files
                if (p := display_path(ch["path"], workspace, from_root=scope in ("turn", "legacy")))
            }
            for change in files:
                path = display_path(change["path"], workspace, from_root=scope in ("turn", "legacy"))
                if not path:
                    continue
                k, f = touch(path, sid, "propose" if scope == "proposal" else change["kind"])
                if change.get("oldPath") and scope != "proposal":
                    old = display_path(change["oldPath"], workspace, from_root=scope in ("turn", "legacy"))
                    f["oldPath"] = old
                    old_key = path_key(old) if old else None
                    if old_key and old_key != k and old_key not in targets and old_key in by_path:
                        prior = by_path.pop(old_key)
                        f["operations"] = list(dict.fromkeys(prior["operations"] + f["operations"]))
                        f["stepIds"] = list(dict.fromkeys(prior["stepIds"] + f["stepIds"]))
                        f["proposed"] |= prior["proposed"]
                        if old_key in applied:
                            applied[k] = applied.pop(old_key) + applied.get(k, [])
                if scope == "proposal":
                    f["proposed"] = True
                    continue
                entry = (row["seq"], change, clipped, row["step_revision"], scope)
                if scope == "turn":
                    net.setdefault(k, []).append(entry)
                else:
                    applied.setdefault(k, []).append(entry)
        items = []
        spans = {}
        for k, f in by_path.items():
            newer = [p for p in applied.get(k, []) if p[3] > net_revision] if has_net else []
            evidence = (
                net.get(k, []) + newer if has_net and (k in net or net_complete) else applied.get(k, [])
            )

            if evidence:
                basis = (
                    "snapshotPlusEdits"
                    if k in net and newer
                    else "turnDiff"
                    if k in net
                    else "recordedPatch"
                    if all(e[4] == "legacy" for e in evidence)
                    else "appliedEdits"
                )
                changed = True
            else:
                reported = bool(set(f["operations"]) & {"edit", "move", "delete"})
                basis = "turnDiff" if has_net and net_complete else "reportedTool" if reported else "none"
                changed = reported and basis == "reportedTool"
            known = (
                bool(evidence)
                and basis != "snapshotPlusEdits"
                and all(
                    not clipped and ch["statsComplete"] and not ch["binary"]
                    for _, ch, clipped, _, _ in evidence
                )
            )
            parts = [(seq, ch["offset"], ch["length"]) for seq, ch, _, _, _ in evidence]
            spans[f["id"]] = parts
            stamp = [(seq, rev, ch["offset"], ch["length"]) for seq, ch, _, rev, _ in evidence]
            f["patchVersion"] = hashlib.sha256(json.dumps(stamp, separators=(",", ":")).encode()).hexdigest()[
                :24
            ]
            f.update(
                changed=changed,
                basis=basis,
                statsComplete=known,
                additions=sum(ch["additions"] for _, ch, _, _, _ in evidence) if known else None,
                deletions=sum(ch["deletions"] for _, ch, _, _, _ in evidence) if known else None,
                binary=any(ch["binary"] for _, ch, _, _, _ in evidence),
                patchLength=sum(n for _, _, n in parts) + max(0, len(parts) - 1),
                truncated=any(clipped for _, _, clipped, _, _ in evidence),
            )
            items.append(f)
        items.sort(key=lambda item: (not item["changed"], item["path"].casefold()))
        result = {
            "items": items,
            "spans": spans,
            "availability": "recorded",
            "complete": complete,
            "changedCount": sum(f["changed"] for f in items),
            "readCount": sum("read" in f["operations"] for f in items),
            "proposedCount": sum(f["proposed"] for f in items),
        }
        self.cache[cache_key] = result
        if len(self.cache) > 32:
            self.cache.popitem(last=False)
        return result

    def page(self, room, key, query):
        result = self.evidence(room, key)
        offset = number(query.get("offset"), 0, 0, 5000000, "offset")
        limit = number(query.get("limit"), 50, 1, 200, "limit")
        items = result["items"]
        end = offset + limit
        return {
            **{k: v for k, v in result.items() if k not in ("spans", "items")},
            "roomId": room,
            "turnKey": key,
            "items": self._with_links(room, key, items[offset:end]),
            "total": len(items),
            "offset": offset,
            "nextOffset": end if end < len(items) else None,
        }

    def retained_patch(self, room, key):
        result = self.evidence(room, key)
        # Keep the chronological order of native source steps when composing the public artifact.
        spans = sorted({piece for pieces in result["spans"].values() for piece in pieces})
        blocks = []
        used = 0
        for seq, pos, size in spans:
            block = self.trace.public_text(seq)[pos : pos + size]
            blocks.append(block)
            used += len(block) + 1
            if used >= 1024 * 1024:
                break
        return "\n".join(blocks)[: 1024 * 1024]

    def detail(self, room, key, fid, query):
        result = self.evidence(room, key)
        item = next((v for v in result["items"] if v["id"] == fid), None)
        if not item:
            raise ApiError(404, "turn_file_not_found", "此回合没有该文件记录")
        if "version" in query and query["version"] != item["patchVersion"]:
            raise ApiError(
                409, "turn_file_changed", "该文件的差异已有新版本", patchVersion=item["patchVersion"]
            )
        pieces = [self.trace.public_text(seq)[pos : pos + size] for seq, pos, size in result["spans"][fid]]
        text = "\n".join(pieces)
        offset = number(query.get("offset"), 0, 0, 2**31 - 1, "offset")
        limit = number(query.get("limit"), 4096, 1, 16384, "limit")
        end = min(len(text), offset + limit)
        return {
            "file": self._with_links(room, key, [item])[0],
            "text": text[offset:end],
            "offset": offset,
            "endOffset": end,
            "total": len(text),
            "nextOffset": end if end < len(text) else None,
        }
