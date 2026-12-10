"""Project-scoped paths, revisions and reversible filesystem mutations."""

from __future__ import annotations

import errno
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import tempfile
import threading
import time
import uuid
from collections import OrderedDict
from datetime import datetime, timezone
from pathlib import Path, PureWindowsPath

from dulwich.repo import Repo

UPLOAD_LIMIT = 256 * 1024**2
TEXT_LIMIT = 2 * 1024**2
COPY_LIMIT = 512 * 1024**2
MAX_ITEMS = 10000
PRIVATE = ".git"
CROSS_VOLUME_AREA = ".agents-host-private"
_BAD = re.compile(r'[<>:"\\|?*\x00-\x1f]')
_RESERVED = re.compile(r"^(?:CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9¹²³])(?:\.|$)", re.IGNORECASE)


class ApiError(ValueError):
    def __init__(self, status, code, message, **details):
        super().__init__(message)
        self.status, self.code, self.details = status, code, details


def leaf(value):
    if (
        not isinstance(value, str)
        or not value
        or value in (".", "..")
        or "/" in value
        or _BAD.search(value)
        or value.rstrip(" .") != value
        or len(value) > 255
        or _RESERVED.match(value)
        or value.casefold() == PRIVATE
    ):
        raise ApiError(400, "invalid_path", "名称必须是有效的 Windows 文件名，且不能指向 Git 内部目录")
    return value


def number(value, default, low, high, field):
    if value is None:
        return default
    if not re.fullmatch(r"[0-9]+", str(value)) or not low <= int(value) <= high:
        raise ApiError(400, "invalid_parameter", f"{field} 必须在 {low} 到 {high} 之间", field=field)
    return int(value)


def reparse(path):
    try:
        s = path.lstat()
    except FileNotFoundError:
        return False
    return stat.S_ISLNK(s.st_mode) or bool(getattr(s, "st_file_attributes", 0) & 0x400)


def project_entry(info):
    return (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)) and not (
        getattr(info, "st_file_attributes", 0) & 0x400
    )


def rename_new(source, destination):
    """Atomically fail if an editor or agent has just created the destination."""
    if os.name == "nt":
        os.rename(source, destination)
        return
    import ctypes

    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform.startswith("linux") and hasattr(libc, "renameat2"):
        # renameat2(AT_FDCWD, old, AT_FDCWD, new, RENAME_NOREPLACE)
        rename = libc.renameat2
        rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
        result = rename(-100, os.fsencode(source), -100, os.fsencode(destination), 1)
    elif sys.platform == "darwin" and hasattr(libc, "renamex_np"):
        rename = libc.renamex_np
        rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        result = rename(os.fsencode(source), os.fsencode(destination), 4)  # RENAME_EXCL
    else:
        raise OSError(errno.ENOTSUP, "Atomic no-replace rename is unavailable")
    if result != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), destination)


def project_root(db, pid, *, require_online=True):
    project = db.get_project(pid)
    if not project:
        raise ApiError(404, "project_not_found", "项目不存在")
    saved = Path(project.path)
    root = saved.resolve()
    if root != saved.absolute():
        raise ApiError(403, "protected_path", "注册的项目根路径已被重定向")
    if require_online and not root.is_dir():
        raise ApiError(404, "project_offline", "项目工作树当前不可用")
    return root


def relative(root, value, *, allow_root=False):
    if value in ("", None) and allow_root:
        return root
    if not isinstance(value, str) or not value or len(value) > 4096 or PureWindowsPath(value).drive:
        raise ApiError(400, "invalid_path", "请传入项目相对路径，分隔符为 /")
    result = root
    for component in value.split("/"):
        result = result / leaf(component)
        if result.parent == root and component.casefold() == CROSS_VOLUME_AREA:
            raise ApiError(403, "protected_path", "此目录用于同卷回收和原子写入")
        try:
            info = result.lstat()
        except FileNotFoundError:
            continue
        if not project_entry(info):
            raise ApiError(403, "protected_path", "项目接口仅允许普通文件和目录，不能访问链接或特殊文件")
        if result.is_dir() and (result / PRIVATE).exists():
            raise ApiError(403, "protected_path", "嵌套 Git 项目需要单独注册")
    canonical = result.resolve()
    if not canonical.is_relative_to(root) or any(
        p.casefold() == PRIVATE for p in canonical.relative_to(root).parts
    ):
        raise ApiError(403, "protected_path", "路径超出项目文件范围")
    rel_parts = canonical.relative_to(root).parts
    if rel_parts and rel_parts[0].casefold() == CROSS_VOLUME_AREA:
        raise ApiError(403, "protected_path", "内部存储路径不能从项目接口读取")
    return result


def iso_time(seconds):
    return (
        datetime.fromtimestamp(seconds, timezone.utc)
        .isoformat(timespec="milliseconds")
        .replace("+00:00", "Z")
    )


def disk_error(exc):
    if isinstance(exc, FileNotFoundError):
        return ApiError(404, "file_not_found", "文件或目录不存在")
    if isinstance(exc, FileExistsError):
        return ApiError(409, "destination_exists", "目标已存在")
    if isinstance(exc, (NotADirectoryError, IsADirectoryError)):
        return ApiError(409, "wrong_entry_type", "文件和目录类型不匹配")
    if isinstance(exc, PermissionError):
        return ApiError(409, "file_busy", "文件被占用或当前 Windows 用户没有访问权限")
    return ApiError(
        409,
        "filesystem_error",
        "Windows 无法完成文件操作",
        osError=getattr(exc, "winerror", None) or exc.errno,
    )


def same_volume(first, second):
    return first.stat().st_dev == second.stat().st_dev


def file_key(st):
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


if os.name == "nt":
    import ctypes
    import msvcrt
    from ctypes import wintypes

    class _FileBasicInfo(ctypes.Structure):
        _fields_ = [
            ("creation", ctypes.c_int64),
            ("access", ctypes.c_int64),
            ("write", ctypes.c_int64),
            ("change", ctypes.c_int64),
            ("attributes", wintypes.DWORD),
        ]

    _file_info = ctypes.WinDLL("kernel32", use_last_error=True).GetFileInformationByHandleEx
    _file_info.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
    _file_info.restype = wintypes.BOOL


def handle_key(stream):
    key = file_key(os.fstat(stream.fileno()))
    if os.name != "nt":
        return key
    info = _FileBasicInfo()
    if _file_info(msvcrt.get_osfhandle(stream.fileno()), 0, ctypes.byref(info), ctypes.sizeof(info)):
        return (*key, info.change)
    return None


class WorkspaceFiles:
    def __init__(self):
        self._hashes = OrderedDict()
        self._mutex = threading.Lock()

    def revision(self, path, source=None, *, fresh=False):
        if source is None and path.is_dir():
            h = hashlib.sha256()
            for item in sorted(path.iterdir(), key=lambda p: (p.name.casefold(), p.name)):
                if item.name.casefold() in (PRIVATE, CROSS_VOLUME_AREA):
                    continue
                s = item.lstat()
                h.update(f"{item.name}\0{file_key(s)}\0".encode("utf8", errors="surrogatepass"))
            return '"dir-' + h.hexdigest() + '"'
        if source is None:
            with path.open("rb") as handle:
                return self.revision(path, handle, fresh=fresh)
        stamp = handle_key(source)
        key = (str(path), stamp)
        with self._mutex:
            cached = self._hashes.get(key)
            if stamp is not None and cached and not fresh:
                self._hashes.move_to_end(key)
                return cached
        source.seek(0)
        value = '"sha256-' + hashlib.file_digest(source, "sha256").hexdigest() + '"'
        source.seek(0)
        if stamp is not None and stamp != handle_key(source):
            raise ApiError(409, "file_changed", "文件正在被其他程序修改，请重新读取")
        with self._mutex:
            self._hashes[key] = value
            if len(self._hashes) > 512:
                self._hashes.popitem(last=False)
        return value

    def meta(self, root, path, *, version=True):
        s = path.stat()
        is_dir = stat.S_ISDIR(s.st_mode)
        return {
            "path": path.relative_to(root).as_posix() if path != root else "",
            "name": path.name,
            "type": "directory" if is_dir else "file",
            "size": None if is_dir else s.st_size,
            "modifiedAt": iso_time(s.st_mtime),
            "etag": self.revision(path) if version else None,
        }

    def listing(self, root, path, offset, limit, query, entry_type=None):
        from .previews import classify

        if not path.is_dir():
            raise ApiError(404, "directory_not_found", "目录不存在")
        if entry_type not in (None,"directory","file"):
            raise ApiError(400,"invalid_filter","type 应为 file 或 directory")
        names = []
        with os.scandir(path) as entries:
            for item in entries:
                if query.casefold() not in item.name.casefold() or item.name.casefold() in (
                    PRIVATE,
                    CROSS_VOLUME_AREA,
                ):
                    continue
                try:
                    leaf(item.name)
                    st = item.stat(follow_symlinks=False)
                    if not project_entry(st):
                        continue
                    directory = stat.S_ISDIR(st.st_mode)
                    if entry_type and directory!=(entry_type=='directory'):continue
                    if directory and (Path(item.path) / PRIVATE).exists():
                        continue
                    names.append((not directory, item.name.casefold(), item.name))
                except (ApiError, FileNotFoundError, PermissionError):
                    continue
        names.sort()
        end = offset + limit
        rows = []
        for _, __, name in names[offset:end]:
            file = path / name
            try:
                safe = relative(root, file.relative_to(root).as_posix())
                row = self.meta(root, safe, version=False)
            except (ApiError, FileNotFoundError, PermissionError):
                continue
            row["previewKind"] = "directory" if row["type"] == "directory" else classify(name)[0]
            rows.append(row)
        return {
            "path": path.relative_to(root).as_posix() if path != root else "",
            "items": rows,
            "total": len(names),
            "offset": offset,
            "nextOffset": end if end < len(names) else None,
        }

    def condition(self, path, match, none):
        if match and none:
            raise ApiError(400, "invalid_precondition", "If-Match 与 If-None-Match 只能指定一个")
        if none:
            if none != "*":
                raise ApiError(400, "invalid_precondition", "新建时使用 If-None-Match: *")
            if path.exists():
                raise ApiError(412, "revision_conflict", "目标已经存在")
        elif match:
            if not path.exists() or match != self.revision(path, fresh=True):
                raise ApiError(412, "revision_conflict", "文件版本已变化，请刷新再保存")
        else:
            raise ApiError(
                428, "precondition_required", "新建使用 If-None-Match: *，修改使用当前 ETag 的 If-Match"
            )

    @staticmethod
    def private_dir(root):
        with Repo(str(root)) as repo:
            gitdir = Path(repo.controldir()).resolve()
        if not same_volume(root, gitdir):
            parent = root / CROSS_VOLUME_AREA
            if reparse(parent):
                raise ApiError(403, "protected_path", "项目内部目录存在重解析点")
            if not parent.exists():
                with tempfile.TemporaryDirectory(dir=root, prefix=".agents-storage-") as tmp:
                    ready = Path(tmp) / "new"
                    ready.mkdir()
                    (ready / "layout").write_text("AgentsHost storage v1", encoding="ascii")
                    (ready / ".gitignore").write_text("*\n", encoding="ascii")
                    try:
                        ready.rename(parent)
                    except FileExistsError:
                        pass
            marker = parent / "layout"
            if (
                not marker.is_file()
                or reparse(marker)
                or marker.stat().st_size > 128
                or marker.read_bytes() != b"AgentsHost storage v1"
            ):
                raise ApiError(409, "storage_conflict", "同卷私有目录名称已被其他文件占用")
        else:
            parent = gitdir / "agents-host-files-v1"
        if reparse(parent):
            raise ApiError(403, "protected_path", "项目回收区路径无效")
        parent.mkdir(exist_ok=True)
        dest = parent / hashlib.sha256(str(root).casefold().encode()).hexdigest()[:24]
        if reparse(dest):
            raise ApiError(403, "protected_path", "文件操作存储区不是普通目录")
        dest.mkdir(exist_ok=True)
        return dest

    def new_stage(self, root):
        fd, name = tempfile.mkstemp(prefix="upload-", dir=self.private_dir(root))
        os.close(fd)
        return Path(name)

    @staticmethod
    def publish(stage, path, replace=False):
        if not path.parent.is_dir():
            raise ApiError(404, "parent_not_found", "目标父目录不存在")
        if path.is_dir():
            raise ApiError(409, "wrong_entry_type", "目标是目录")
        if replace:
            if os.name != "nt":
                shutil.copymode(path, stage)
            os.replace(stage, path)
        elif os.name == "nt":
            os.rename(stage, path)
        else:
            os.link(stage, path)
            stage.unlink()

    def put(self, root, name, stage, match, none):
        path = relative(root, name)
        self.condition(path, match, none)
        self.publish(stage, path, bool(match))
        return self.meta(root, path)

    def directory(self, root, name):
        dest = relative(root, name)
        if not dest.parent.is_dir():
            raise ApiError(404, "parent_not_found", "目标父目录不存在")
        dest.mkdir()
        return self.meta(root, dest)

    def check_tree(self, root, source, *, copy=False):
        if not source.is_dir():
            if copy and source.stat().st_size > COPY_LIMIT:
                raise ApiError(413, "copy_limit", "文件超过复制上限")
            return
        seen = total = 0

        def walk_error(error):
            raise error

        for folder, dirs, files in os.walk(source, followlinks=False, onerror=walk_error):
            for name in dirs + files:
                p = Path(folder) / name
                relative(root, p.relative_to(root).as_posix())
                seen += 1
                if copy and p.is_file():
                    total += p.stat().st_size
                if seen > MAX_ITEMS or total > COPY_LIMIT:
                    raise ApiError(413, "tree_limit", "目录操作超过当前条目数或复制字节上限")

    def transfer(self, root, src, dst, match, copy):
        source, dest = relative(root, src), relative(root, dst)
        self.condition(source, match, None)
        if dest.exists():
            if (
                os.name == "nt"
                and not copy
                and src != dst
                and source.parent == dest.parent
                and source.name.casefold() == dest.name.casefold()
                and source.samefile(dest)
            ):
                source.rename(dest)
                return self.meta(root, dest)
            raise ApiError(409, "destination_exists", "目标已存在")
        if not dest.parent.is_dir():
            raise ApiError(404, "parent_not_found", "目标父目录不存在")
        if dest.is_relative_to(source):
            raise ApiError(409, "invalid_destination", "不能将目录移入其自身")
        self.check_tree(root, source, copy=copy)
        if copy:
            with tempfile.TemporaryDirectory(prefix="copy-", dir=self.private_dir(root)) as temp:
                stage = Path(temp) / "data"
                if source.is_dir():
                    shutil.copytree(source, stage, symlinks=True)
                else:
                    shutil.copy2(source, stage)
                self.condition(source, match, None)
                rename_new(stage, dest)
        else:
            rename_new(source, dest)
        return self.meta(root, dest)

    def trash_dir(self, root):
        d = self.private_dir(root) / "trash"
        if reparse(d):
            raise ApiError(403, "protected_path", "回收区路径无效")
        d.mkdir(exist_ok=True)
        return d

    def remove(self, root, name, match):
        source = relative(root, name)
        self.condition(source, match, None)
        self.check_tree(root, source)
        info = self.meta(root, source)
        slot = self.trash_dir(root) / uuid.uuid4().hex
        slot.mkdir()
        record = {"id": slot.name, "entry": info, "deletedAt": iso_time(time.time())}
        try:
            (slot / "entry.json").write_text(json.dumps(record, ensure_ascii=False), encoding="utf8")
            source.rename(slot / "payload")
        except BaseException:
            if not (slot / "payload").exists():
                (slot / "entry.json").unlink(missing_ok=True)
                slot.rmdir()
            raise
        return record

    def trash(self, root):
        result = []
        for slot in self.trash_dir(root).iterdir():
            if re.fullmatch("[0-9a-f]{32}", slot.name) and not reparse(slot) and (slot / "payload").exists():
                result.append(json.loads((slot / "entry.json").read_text(encoding="utf8")))
        return sorted(result, key=lambda v: v["deletedAt"], reverse=True)

    def restore(self, root, tid, new_path):
        if not re.fullmatch("[0-9a-f]{32}", tid):
            raise ApiError(404, "trash_not_found", "回收记录不存在")
        slot = self.trash_dir(root) / tid
        if reparse(slot) or not (slot / "payload").exists():
            raise ApiError(404, "trash_not_found", "回收记录不存在")
        record = json.loads((slot / "entry.json").read_text(encoding="utf8"))
        dest = relative(root, new_path if new_path is not None else record["entry"]["path"])
        if dest.exists():
            raise ApiError(409, "destination_exists", "恢复目标已存在，可指定另一个路径")
        if not dest.parent.is_dir():
            raise ApiError(404, "parent_not_found", "目标父目录不存在")
        rename_new(slot / "payload", dest)
        (slot / "entry.json").unlink(missing_ok=True)
        slot.rmdir()
        return self.meta(root, dest)
