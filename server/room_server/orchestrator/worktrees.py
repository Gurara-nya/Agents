"""Registered run worktrees and cumulative integration against pinned commit IDs."""

import json
import os
import re
from pathlib import Path, PureWindowsPath
from uuid import uuid4

from ..file_store import ApiError
from ..worktrees import git


def accumulate(root, current, tip, label):
    code, out = git(
        root, "merge-tree", "--write-tree", "--name-only", "--no-messages", "-z", current, tip, check=False
    )
    if code:
        return current, [p for p in out.split("\0")[1:] if p], "git_conflict" if code == 1 else "git_error"
    if git(root, "merge-base", "--is-ancestor", tip, current, check=False)[0]:
        current = git(
            root,
            "-c",
            "user.name=Agents Host",
            "-c",
            "user.email=host@localhost",
            "commit-tree",
            out.split("\0")[0],
            "-p",
            current,
            "-p",
            tip,
            "-m",
            "Integrate " + label,
        )
    return current, [], None


class RunTrees:
    def __init__(self, host):
        self.h, self.s = host, host.s

    def root(self, r):
        return Path(self.h.f.project(r["roomId"]).path).resolve()

    def location(self, r, seat):
        keys = (r["roomId"], r["id"], seat)
        if any(
            not re.fullmatch(r"[A-Za-z0-9_-]{1,180}", k) or PureWindowsPath(k).is_reserved() for k in keys
        ):
            raise ApiError(400, "invalid_workspace", "非法工作树标识")
        path = self.h.f.root / "worktrees" / keys[0] / "runs" / keys[1] / seat
        if path.resolve() != path or path.is_relative_to(self.root(r)):
            raise ApiError(409, "worktree_mismatch", "工作树路径越界")
        return path, f"agents/{keys[0]}/run-{keys[1]}/{seat}"

    def journal(self, r):
        path, _ = self.location(r, "journal")
        return path.parent / ".operation.json"

    def intent(self, r, operation):
        # Git refs and SQLite commit separately. This journal survives rollback of the outer unit.
        path = self.journal(r)
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name(uuid4().hex + ".tmp")
        with tmp.open("x", encoding="utf8") as f:
            json.dump(operation, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)

    def clear(self, r):
        self.s.db.after_commit(lambda: self.journal(r).unlink(missing_ok=True))

    def reconcile(self, r):
        path = self.journal(r)
        if not path.exists():
            return
        op = json.loads(path.read_text(encoding="utf8"))
        root = self.root(r)
        if str(root) != op["root"]:
            raise ApiError(409, "worktree_mismatch", "工作树意图与项目不符")
        items = self.owned(r)
        if op["action"] == "create":
            seat = op["member"]
            target, branch = self.location(r, seat)
            if target.exists():
                self.h.f.worktrees.verify(root, target, branch)
                items.setdefault("_base", op["item"]["baseCommit"])
                items[seat] = op["item"]
            elif git(root, "show-ref", "--verify", "refs/heads/" + branch, check=False)[0] == 0:
                raise ApiError(409, "worktree_mismatch", "创建未完成，分支需要核对")
        elif op["action"] == "merge":
            code, tip = git(root, "rev-parse", "--verify", op["ref"], check=False)
            if code == 0 and tip == op["oid"]:
                items["_commit"] = tip
                r["integration"].update(state="clean", commit=tip, branch=op["ref"][11:], conflicts=[])
            elif code == 0 and tip != op["old"]:
                raise ApiError(409, "git_conflict", "集成引用已被修改，需核对")
        elif op["action"] == "remove":
            target, branch = self.location(r, op["member"])
            if not target.exists():
                code, tip = git(root, "rev-parse", "--verify", "refs/heads/" + branch, check=False)
                if code == 0:
                    if tip != op["oid"]:
                        raise ApiError(409, "git_conflict", "清理期间分支发生变化")
                    git(root, "update-ref", "-d", "refs/heads/" + branch, tip)
                items.pop(op["member"], None)
        elif op["action"] == "publish":
            if git(root, "rev-parse", "HEAD") == op["oid"]:
                r["integration"].update(state="published", commit=op["oid"])
            else:
                raise ApiError(409, "git_conflict", "发布结果需核对")
        self.record(r, items)
        self.clear(r)

    def owned(self, r):
        return self.s.obj("runTrees", r["roomId"], r["id"], {})

    def record(self, r, items):
        with self.s.transaction():
            self.s.save("runTrees", r["roomId"], r["id"], items)

    def ensure(self, r, member):
        root = self.root(r)
        path, branch = self.location(r, member)
        if Path(git(root, "rev-parse", "--show-toplevel")).resolve() != root:
            raise ApiError(409, "worktree_mismatch", "工作树须基于登记项目的独立仓库")
        items = self.owned(r)
        if member not in items:
            if (
                path.exists()
                or git(root, "show-ref", "--verify", "refs/heads/" + branch, check=False)[0] == 0
            ):
                raise ApiError(409, "worktree_mismatch", "工作树或分支已存在")
            if git(root, "status", "--porcelain"):
                raise ApiError(409, "git_conflict", "隔离基线含未提交文件，需先核对")
            base = items.get("_base") or git(root, "rev-parse", "--verify", "HEAD")
            items["_base"] = base
            items[member] = {
                "isolated": True,
                "worktreeRoot": str(path),
                "projectRoot": str(root),
                "branch": branch,
                "baseCommit": base,
                "headCommit": base,
                "dirty": False,
                "mergeState": "none",
                "conflicts": [],
                "intent": "create",
            }
            self.intent(r, {"action": "create", "root": str(root), "member": member, "item": items[member]})
            self.record(r, items)
        item = items[member]
        if item["projectRoot"] != str(root):
            raise ApiError(409, "worktree_mismatch", "项目已变更")
        if not path.exists() and item.get("intent") == "create":
            path.parent.mkdir(parents=True, exist_ok=True)
            git(root, "worktree", "add", "-b", branch, str(path), item["baseCommit"])
        self.h.f.worktrees.verify(root, path, branch)
        if item.pop("intent", None):
            self.record(r, items)
            self.clear(r)
        return item

    def combine(self, r, action="preview", target="integration", member=None):
        root = self.root(r)
        items = self.owned(r)
        names = sorted(k for k in items if not k.startswith("_") and (not member or k == member))
        if member and not names:
            raise ApiError(404, "not_found", "工作树不存在")
        if not names:
            return {"target": target, "integrationCommit": r["integration"]["commit"], "results": []}
        branch = f"agents/{r['roomId']}/integrations/{r['id']}"
        ref = "refs/heads/" + branch
        status, old = git(root, "rev-parse", "--verify", ref, check=False)
        base = items.get("_base")
        current = old if status == 0 else base
        results = []
        shared = [
            t for t in r["tasks"] if t["state"] == "done" and t.get("_writePath") and not t.get("_isolate")
        ]
        if shared and action != "abandon":
            dirty = bool(git(root, "status", "--porcelain"))
            tip = git(root, "rev-parse", "HEAD")
            conflicts = []
            error = "uncommitted_shared_workspace" if dirty else None
            if not dirty:
                current, conflicts, error = accumulate(root, current, tip, "shared workspace")
            if error:
                return {
                    "target": target,
                    "integrationCommit": old if status == 0 else None,
                    "results": [
                        {
                            "memberId": m,
                            "branch": items[m]["branch"],
                            "ok": False,
                            "state": "conflict",
                            "dirty": dirty,
                            "conflicts": conflicts,
                            "error": error,
                        }
                        for m in names
                    ],
                }
        tips = {}
        for name in names:
            item = items[name]
            path = Path(item["worktreeRoot"])
            self.h.f.worktrees.verify(root, path, item["branch"])
            dirty = bool(git(path, "status", "--porcelain"))
            tip = git(path, "rev-parse", "HEAD")
            tips[name] = tip
            res = {
                "memberId": name,
                "branch": item["branch"],
                "dirty": dirty,
                "conflicts": [],
                "ok": False,
                "state": "none",
            }
            results.append(res)
            if dirty:
                res.update(error="dirty_worktree")
                continue
            if action == "abandon":
                if git(root, "merge-base", "--is-ancestor", tip, current, check=False)[0]:
                    res.update(error="unmerged_worktree")
                    continue
                self.intent(r, {"action": "remove", "root": str(root), "member": name, "oid": tip})
                item["intent"] = "remove"
                self.record(r, items)
                git(root, "worktree", "remove", str(path))
                git(root, "update-ref", "-d", "refs/heads/" + item["branch"], tip)
                del items[name]
                self.record(r, items)
                self.clear(r)
                res.update(ok=True, state="removed")
                continue
            current, conflicts, error = accumulate(root, current, tip, name)
            if error:
                res.update(state="conflict", conflicts=conflicts, error=error)
                continue
            res.update(ok=True, state="clean")
        publishing = target == "workspace" and action != "abandon" and all(v["ok"] for v in results)
        if publishing and (
            git(root, "status", "--porcelain")
            or git(root, "merge-base", "--is-ancestor", "HEAD", current, check=False)[0]
        ):
            for v in results:
                v.update(ok=False, error="target_not_clean_or_fast_forward")
        if action == "merge" and all(v["ok"] for v in results):
            for name, tip in tips.items():
                path = items[name]["worktreeRoot"]
                if git(path, "rev-parse", "HEAD") != tip or git(path, "status", "--porcelain"):
                    raise ApiError(409, "git_conflict", "预检期间源工作树已变更")
            self.intent(
                r,
                {
                    "action": "merge",
                    "root": str(root),
                    "ref": ref,
                    "oid": current,
                    "old": old if status == 0 else None,
                },
            )
            items["_intent"] = {"ref": ref, "oid": current}
            self.record(r, items)
            git(root, "update-ref", ref, current, old if status == 0 else "0" * len(current))
            items["_commit"] = current
            del items["_intent"]
            self.record(r, items)
            if target == "workspace":
                if (
                    git(root, "status", "--porcelain")
                    or git(root, "merge-base", "--is-ancestor", "HEAD", current, check=False)[0]
                ):
                    raise ApiError(409, "git_conflict", "目标工作区有变更，无法快进发布")
                self.intent(r, {"action": "publish", "root": str(root), "oid": current})
                git(root, "merge", "--ff-only", current)
            self.clear(r)
            for v in results:
                v["state"] = "merged"
        return {
            "target": target,
            "integrationCommit": current if all(v["ok"] for v in results) else (old if status == 0 else None),
            "results": results,
        }

    def checkout(self, r, member, commit):
        root = self.root(r)
        path, _ = self.location(r, member)
        if not re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})", commit):
            raise ApiError(409, "git_conflict", "集成提交标识无效")
        path = path.parent / "_review" / commit / member
        if path.resolve() != path:
            raise ApiError(409, "worktree_mismatch", "验收工作树路径越界")
        if not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            git(root, "worktree", "add", "--detach", str(path), commit)
        if (
            path.resolve() != path
            or Path(git(path, "rev-parse", "--show-toplevel")).resolve() != path
            or Path(git(path, "rev-parse", "--path-format=absolute", "--git-common-dir")).resolve()
            != Path(git(root, "rev-parse", "--path-format=absolute", "--git-common-dir")).resolve()
        ):
            raise ApiError(409, "worktree_mismatch", "验收工作树身份不符")
        if git(path, "rev-parse", "HEAD") != commit or git(path, "status", "--porcelain"):
            raise ApiError(409, "git_conflict", "验收工作树已变化")
        return path
