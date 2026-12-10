"""Create a worktree atomically, including on Windows machines without Git CLI."""

from __future__ import annotations

import os
import tempfile
from pathlib import Path

from dulwich import porcelain
from dulwich.errors import NotGitRepository
from dulwich.refs import check_ref_format
from dulwich.repo import Repo

from .file_store import PRIVATE, ApiError, leaf, reparse
from .models import GitState


def discover(path):
    try:
        with Repo.discover(str(path)) as repo:
            if repo.bare:
                raise ApiError(409, "bare_repository", "请选择含工作树的 Git 仓库")
            return Path(repo.path).resolve()
    except NotGitRepository:
        return None


def project_path_key(root):
    # A POSIX path's key must not collide with a case-folded key saved by an older host.
    return str(root).casefold() if os.name == "nt" else "posix:" + str(root)


def embedded_status(path):
    try:
        with Repo(str(path)) as repo:
            refs, head = repo.refs.follow(b"HEAD")
            branch = (
                refs[-1].decode(errors="replace").removeprefix("refs/heads/") if len(refs) > 1 else "HEAD"
            )
            changes = porcelain.status(repo, untracked_files="normal", optional_locks=False)
            dirty = set(changes.unstaged) | set(changes.untracked)
            for names in changes.staged.values():
                dirty.update(names)
            return GitState(
                branch=branch, dirty_count=len(dirty), last_commit=head[:7].decode() if head else ""
            )
    except (NotGitRepository, OSError, ValueError, KeyError):
        return GitState(branch="—")


def initialize(body, home):
    name = body.get("name")
    if name is not None and (not isinstance(name, str) or not name.strip() or len(name) > 255):
        raise ApiError(400, "invalid_project_name", "项目名不能为空，长度上限为 255")
    branch = body.get("initialBranch", "main")
    if (
        not isinstance(branch, str)
        or not branch
        or branch.startswith("-")
        or branch == "HEAD"
        or not check_ref_format(("refs/heads/" + branch).encode())
    ):
        raise ApiError(400, "invalid_branch", "初始分支名不符合 Git 命名规则")
    allow = body.get("allowNonEmpty", False)
    if type(allow) is not bool:
        raise ApiError(400, "invalid_parameter", "allowNonEmpty 必须是布尔值")
    if "path" in body:
        path = body["path"]
        if (
            not isinstance(path, str)
            or "\x00" in path
            or not Path(path).is_absolute()
            or path.startswith(("\\\\", "//"))
        ):
            raise ApiError(400, "invalid_path", "新项目路径必须是主机本地绝对路径")
        target = Path(path)
        if os.name == "posix" and name:
            # Windows clients join the selected host parent and project name with a backslash.
            parent, sep, child = path.rpartition("\\")
            if (
                sep
                and child == name
                and Path(parent).is_absolute()
                and not reparse(target)
                and not target.exists()
            ):
                target = Path(parent) / leaf(child)
    else:
        if not name:
            raise ApiError(400, "invalid_project_name", "请传入 name 或 path")
        leaf(name)
        home.mkdir(parents=True, exist_ok=True)
        target = home / name
    if target == Path(target.anchor) or not target.parent.is_dir():
        raise ApiError(400, "invalid_path", "请选择现有父目录中的项目文件夹")
    for part in target.parts[1:]:
        if os.name == "nt":
            leaf(part)
        elif part == ".." or part.casefold() == PRIVATE:
            raise ApiError(400, "invalid_path", "新项目路径不能包含父目录跳转或 Git 内部目录")
    if any(reparse(p) for p in [target, *target.parents]):
        raise ApiError(403, "protected_path", "新项目路径不能穿过重解析点")
    target = target.resolve()
    if target.exists() and not target.is_dir():
        raise ApiError(409, "destination_exists", "项目路径已被文件占用")
    existing = discover(target if target.is_dir() else target.parent)
    if existing is not None:
        if existing == target:
            return target, False
        raise ApiError(409, "nested_repository", "该目录位于另一 Git 工作树中", root=str(existing))
    if (target / ".git").exists():
        raise ApiError(409, "invalid_repository", "目录包含无法识别的 Git 元数据")
    if target.is_dir() and any(target.iterdir()) and not allow:
        raise ApiError(
            409, "directory_not_empty", "目录已有文件。如需在原地初始化，请显式传 allowNonEmpty=true"
        )
    # Publish complete Git metadata in one rename. Existing files are never staged.
    with tempfile.TemporaryDirectory(dir=target.parent, prefix=".agents-init-") as tmp:
        seed = Path(tmp) / "worktree"
        with Repo.init(str(seed), mkdir=True, default_branch=branch.encode()):
            pass
        if target.is_dir():
            if not allow and any(target.iterdir()):
                raise ApiError(409, "directory_not_empty", "目录内容已变化")
            if (target / ".git").exists():
                raise ApiError(409, "destination_exists", "Git 元数据已存在")
            os.rename(seed / ".git", target / ".git")
        else:
            os.rename(seed, target)
    return target, True
