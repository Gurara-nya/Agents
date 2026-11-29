"""Local changes, history, diffs and explicit staging/commits for project clients."""

from __future__ import annotations

import difflib
import hashlib
import re
from pathlib import Path

from dulwich import porcelain
from dulwich.errors import CommitError, ObjectFormatException
from dulwich.index import ConflictedIndexEntry
from dulwich.object_store import tree_lookup_path
from dulwich.objects import Blob
from dulwich.repo import Repo

from .file_store import TEXT_LIMIT, ApiError, iso_time, number, relative


def _head(repo):
    refs, head = repo.refs.follow(b"HEAD")
    branch = refs[-1].decode(errors="replace").removeprefix("refs/heads/") if len(refs) > 1 else None
    return branch, head


def _index_tag(repo):
    index = repo.open_index()
    h = hashlib.sha256()
    for name in sorted(index):
        row = index[name]
        entries = (row.ancestor, row.this, row.other) if isinstance(row, ConflictedIndexEntry) else (row,)
        h.update(name + b"\0")
        for entry in entries:
            h.update((entry.sha + str(entry.mode).encode()) if entry else b"-")
            h.update(b"\0")
    return h.hexdigest()


def _changes(repo):
    status = porcelain.status(repo, untracked_files="all", optional_locks=False)
    rows = {}

    def row(k):
        path = k.decode("utf8", errors="replace").replace("\\", "/")
        return rows.setdefault(path, {"path": path, "staged": None, "working": None})

    for kind, files in status.staged.items():
        for name in files:
            row(name)["staged"] = kind
    for name in status.unstaged:
        r = row(name)
        r["working"] = "modify" if (Path(repo.path) / r["path"]).exists() else "delete"
    for name in status.untracked:
        row(name)["working"] = "untracked"
    return sorted(rows.values(), key=lambda x: (x["path"].casefold(), x["path"]))


def changes(root, q):
    with Repo(str(root)) as repo:
        rows = _changes(repo)
        branch, head = _head(repo)
        offset = number(q.get("offset"), 0, 0, 5000000, "offset")
        limit = number(q.get("limit"), 100, 1, 500, "limit")
        return {
            "branch": branch,
            "head": head.decode() if head else None,
            "indexVersion": _index_tag(repo),
            "items": rows[offset : offset + limit],
            "offset": offset,
            "total": len(rows),
            "nextOffset": offset + limit if offset + limit < len(rows) else None,
        }


def history(root, q):
    offset = number(q.get("offset"), 0, 0, 100000, "offset")
    limit = number(q.get("limit"), 50, 1, 200, "limit")
    with Repo(str(root)) as repo:
        _, head = _head(repo)
        items = []
        if head:
            import itertools

            for entry in itertools.islice(repo.get_walker(max_entries=offset + limit + 1), offset, None):
                c = entry.commit
                items.append(
                    {
                        "sha": c.id.decode(),
                        "parents": [p.decode() for p in c.parents],
                        "author": c.author.decode(errors="replace"),
                        "at": iso_time(c.commit_time),
                        "message": c.message.decode("utf8", errors="replace")[:8192],
                    }
                )
        return {
            "items": items[:limit], "offset": offset, "nextOffset": offset + limit if len(items) > limit else None
        }


def _object_bytes(repo, sha):
    if not sha:
        return b""
    if repo.object_store.contains_loose(sha):
        name = sha.decode("ascii")
        path = Path(repo.object_store.path) / name[:2] / name[2:]
        try:
            return Blob.from_path(
                str(path), sha=sha, object_format=repo.object_format, max_size=TEXT_LIMIT + 96
            ).data
        except ObjectFormatException as exc:
            raise ApiError(413, "preview_limit", "Git 对象损坏或超出文本差异上限") from exc
    kind, content = repo.object_store.get_raw(sha)
    if kind != 3:
        raise ApiError(415, "unsupported_git_entry", "此条目不是普通文件")
    if len(content) > TEXT_LIMIT:
        raise ApiError(413, "preview_limit", "Git 文件超过文本差异上限")
    return content


def diff(root, q):
    name = q.get("path")
    path = relative(root, name)
    scope = q.get("scope", "working")
    if scope not in ("working", "staged"):
        raise ApiError(400, "invalid_parameter", "scope 必须为 working 或 staged")
    with Repo(str(root)) as repo:
        idx = repo.open_index()
        key = name.encode()
        try:
            ent=idx[key]
        except KeyError:
            ent=None
        if isinstance(ent, ConflictedIndexEntry):
            raise ApiError(409, "git_conflict", "请先处理索引冲突")
        if ent and ent.size > TEXT_LIMIT:
            raise ApiError(413, "preview_limit", "暂存文件超过文本差异上限")
        staged = _object_bytes(repo, ent.sha if ent else None)
        if scope == "staged":
            _, head = _head(repo)
            old = None
            if head:
                try:
                    _, old = tree_lookup_path(repo.object_store.__getitem__, repo[head].tree, key)
                except KeyError:
                    pass
            left, right = _object_bytes(repo, old), staged
        else:
            if path.exists() and not path.is_file():
                raise ApiError(409, "wrong_entry_type", "差异仅支持文件")
            if path.is_file() and path.stat().st_size > TEXT_LIMIT:
                raise ApiError(413, "preview_limit", "文件超过文本差异上限")
            left = staged
            right = (
                repo.get_blob_normalizer().checkin_normalize(Blob.from_string(path.read_bytes()), key).data
                if path.is_file()
                else b""
            )
        try:
            if b"\0" in left or b"\0" in right:
                raise UnicodeError()
            a, b = left.decode("utf8"), right.decode("utf8")
        except UnicodeError:
            return {
                "path": name, "scope": scope, "binary": True, "changed": left != right, "diff": None, "truncated": False
            }
        left_lines, right_lines = a.splitlines(keepends=True), b.splitlines(keepends=True)
        if max(len(left_lines), len(right_lines)) > 20000:
            raise ApiError(413, "preview_limit", "差异超过行数上限", maxLines=20000)
        lines = difflib.unified_diff(left_lines, right_lines, fromfile="a/" + name, tofile="b/" + name)
        output = []
        used = 0
        for line in lines:
            if not line.endswith("\n"):
                line += "\n\\ No newline at end of file\n"
            room = 131072 - used
            output.append(line[:room])
            used += len(line)
            if used > 131072:
                break
        return {
            "path": name,
            "scope": scope,
            "binary": False,
            "changed": left != right,
            "diff": "".join(output),
            "truncated": used > 131072,
        }


def mutate(root, operation, body):
    with Repo(str(root)) as repo:
        branch, head = _head(repo)
        actual = head.decode() if head else None
        tag = _index_tag(repo)
        if "expectedHead" not in body or not isinstance(body.get("indexVersion"), str):
            raise ApiError(
                428, "precondition_required", "请携带 git/changes 返回的 expectedHead 与 indexVersion"
            )
        if body["expectedHead"] != actual or body["indexVersion"] != tag:
            raise ApiError(412, "git_state_changed", "分支或暂存区已变化", head=actual, indexVersion=tag)
        control = Path(repo.controldir())
        if any(
            (control / p).exists()
            for p in (
                "MERGE_HEAD",
                "CHERRY_PICK_HEAD",
                "REVERT_HEAD",
                "rebase-merge",
                "rebase-apply",
                "index.lock",
            )
        ):
            raise ApiError(409, "git_busy", "仓库有其他 Git 操作正在进行")
        if any(isinstance(val, ConflictedIndexEntry) for _, val in repo.open_index().items()):
            raise ApiError(409, "git_conflict", "请先处理索引冲突")
        if operation in ("stage", "unstage"):
            paths = body.get("paths")
            if not isinstance(paths, list) or not 1 <= len(paths) <= 128:
                raise ApiError(400, "invalid_parameter", "paths 应包含 1 到 128 个文件")
            for name in paths:
                path = relative(root, name)
                if path.is_dir():
                    raise ApiError(400, "invalid_parameter", "请逐项选择文件")
            paths = list(dict.fromkeys(paths))
            indexed = repo.open_index()
            if operation == "stage":
                from dulwich.ignore import IgnoreFilterManager

                ignored = IgnoreFilterManager.from_repo(repo)
                for name in paths:
                    if name.encode() not in indexed and (
                        not (root / name).is_file() or ignored.is_ignored(name)
                    ):
                        raise ApiError(409, "not_stageable", "文件不存在或已由 Git 忽略", path=name)
                repo.get_worktree().stage(paths)
            else:
                staged = {r["path"] for r in _changes(repo) if r["staged"]}
                if any(n not in staged for n in paths):
                    raise ApiError(409, "not_staged", "所选文件不在暂存更改中")
                repo.get_worktree().unstage(paths)
            return {"head": actual, "indexVersion": _index_tag(repo), "paths": paths}
        if not branch:
            raise ApiError(409, "detached_head", "请先切换到本地分支")
        message = body.get("message")
        author = body.get("author")
        if (
            not isinstance(message, str)
            or not message.strip()
            or len(message) > 16384
            or not isinstance(author, dict)
        ):
            raise ApiError(400, "invalid_parameter", "请提供提交说明和作者")
        name, email = author.get("name"), author.get("email")
        if not all(
            isinstance(v, str) and 0 < len(v.strip()) <= 254 and not re.search(r"[\x00-\x1f<>]", v)
            for v in (name, email)
        ) or not re.fullmatch(r"[^\s@]+@[^\s@]+", email):
            raise ApiError(400, "invalid_author", "请提供有效的提交作者姓名和邮箱")
        if not any(r["staged"] for r in _changes(repo)):
            raise ApiError(409, "nothing_staged", "暂存区没有改动")
        identity = f"{name.strip()} <{email.strip()}>".encode()
        # Follow normal local commit/hook behavior. Never change global Git identity or push a ref.
        try:
            key = repo.get_worktree().commit(message=message.encode(), author=identity, committer=identity)
        except CommitError as e:
            raise ApiError(409, "git_commit_failed", str(e)) from e
        return {"sha": key.decode(), "head": key.decode(), "branch": branch, "indexVersion": _index_tag(repo)}
