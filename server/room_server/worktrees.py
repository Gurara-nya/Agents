"""Git worktrees owned by individual seats. Preserve dirty or unmerged work on removal."""

import re
import subprocess
import tempfile
from pathlib import Path

from agy_acp.processes import external_environment

from .file_store import ApiError


def git(root, *args, check=True):
    result = subprocess.run(
        ["git", "-C", str(root), *args],
        stdin=subprocess.DEVNULL,
        check=False,
        capture_output=True,
        timeout=45,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        env={**external_environment(), "GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0"},
    )
    out = result.stdout.decode("utf8", errors="replace").rstrip("\r\n")
    if check and result.returncode:
        raise ApiError(
            409, "git_conflict", result.stderr.decode("utf8", errors="replace")[-1200:] or "Git 操作失败"
        )
    return out if check else (result.returncode, out)


def revision_diff(root, target):
    ids = [
        git(root, "rev-parse", "--verify", "--end-of-options", v + "^{commit}") for v in target.split("..")
    ]
    return git(root, "diff", "--no-ext-diff", *ids, "--")[:64000]


def bounded_diff(root, base):
    with tempfile.TemporaryFile() as output:
        result = subprocess.run(
            ["git", "-C", str(root), "diff", "--no-ext-diff", "--binary", base, "--"],
            stdout=output,
            stderr=subprocess.PIPE,
            stdin=subprocess.DEVNULL,
            check=False,
            timeout=30,
            env=external_environment(),
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        if result.returncode:
            raise ApiError(409, "git_conflict", "无法读取隔离工作树差异")
        size = output.tell()
        output.seek(0)
        return output.read(1024 * 1024).decode("utf8", errors="replace"), size


class Worktrees:
    def __init__(self, fleet):
        self.f = fleet
        self.s = fleet.store
        self.base = fleet.root / "worktrees"

    def location(self, room, member):
        if any(not re.fullmatch(r"[A-Za-z0-9_-]{1,180}", v) for v in (room, member)):
            raise ApiError(400, "invalid_workspace", "无效的工作树标识")
        path = self.base / room / member
        if path.resolve() != path or not path.resolve().is_relative_to(self.f.root):
            raise ApiError(409, "workspace_unavailable", "工作树路径越界")
        return path, "agents/" + room + "/" + member

    def verify(self, root, path, branch):
        if (
            Path(git(path, "rev-parse", "--show-toplevel")).resolve() == path
            and git(path, "symbolic-ref", "--short", "HEAD") == branch
            and (
                Path(git(root, "rev-parse", "--path-format=absolute", "--git-common-dir")).resolve()
                == Path(git(path, "rev-parse", "--path-format=absolute", "--git-common-dir")).resolve()
            )
        ):
            return
        raise ApiError(409, "worktree_mismatch", "项目、分支或工作树登记不符")

    def ensure(self, room, member):
        project = self.f.workspace_project(room, member)
        root = Path(project.path).resolve()
        path, branch = self.location(room, member)
        if member == "scribe":
            raise ApiError(400, "scribe_read_only", "书记员只读")
        if path.is_relative_to(root):
            raise ApiError(409, "worktree_mismatch", "数据目录不能位于此工作项目内")
        owned = self.s.obj("worktree", room, member)
        if owned:
            if Path(owned["projectRoot"]) != root:
                raise ApiError(409, "worktree_mismatch", "请先处理旧项目的工作树")
            self.verify(root, path, branch)
            return owned
        if path.exists():
            raise ApiError(409, "worktree_mismatch", "该目录已存在且未经登记")
        head = git(root, "rev-parse", "--verify", "HEAD")
        path.parent.mkdir(parents=True, exist_ok=True)
        git(root, "worktree", "add", "-b", branch, str(path), head)
        data = {
            "projectRoot": str(root),
            "worktreeRoot": str(path),
            "branch": branch,
            "baseCommit": head,
            "projectId": project.id,
        }
        with self.s.transaction():
            self.s.save("worktree", room, member, data)
        return data

    def merge(self, room, member, action="preview"):
        owned = self.s.obj("worktree", room, member)
        if not owned:
            raise ApiError(404, "worktree_not_found", "本席位没有工作树")
        path, branch = self.location(room, member)
        root = Path(owned["projectRoot"])
        self.verify(root, path, branch)
        dirty = bool(git(path, "status", "--porcelain"))
        main_dirty = bool(git(root, "status", "--porcelain"))
        integrated = git(root, "merge-base", "--is-ancestor", branch, "HEAD", check=False)[0] == 0
        code, output = git(
            root,
            "merge-tree",
            "--write-tree",
            "--name-only",
            "--no-messages",
            "-z",
            "HEAD",
            branch,
            check=False,
        )
        if code not in (0, 1):
            raise ApiError(409, "git_conflict", "Git merge-tree 无法进行预检")
        conflicts = [p for p in output.split("\0")[1:] if p]
        result = {
            **owned,
            "dirty": dirty,
            "projectDirty": main_dirty,
            "merged": integrated,
            "conflicts": conflicts,
            "canMerge": not (dirty or main_dirty or conflicts),
        }
        if action == "preview":
            return result
        if action in ("abandon", "remove"):
            if dirty or not integrated:
                raise ApiError(409, "worktree_in_use", "工作树仍有修改或未合并的提交", **result)
            git(root, "worktree", "remove", str(path))
            git(root, "branch", "-d", branch)
            with self.s.transaction():
                self.s.sql.execute(
                    "DELETE FROM host_objects WHERE kind='worktree' AND room=? AND id=?", (room, member)
                )
            return {**result, "removed": True}
        if action != "merge":
            raise ApiError(400, "invalid_request", "工作树操作无效")
        if not result["canMerge"]:
            raise ApiError(409, "git_conflict", "请先处理变更或冲突", **result)
        if not integrated:
            code, _ = git(root, "-c", "commit.gpgSign=false", "merge", "--no-edit", branch, check=False)
            if code:
                files = git(root, "diff", "--name-only", "--diff-filter=U").splitlines()
                if files:
                    git(root, "merge", "--abort")
                raise ApiError(409, "git_conflict", "合并未完成", conflicts=files)
        return {**result, "merged": True, "commit": git(root, "rev-parse", "HEAD")}
