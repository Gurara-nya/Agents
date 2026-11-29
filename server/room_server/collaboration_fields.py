"""Shared validation for room-scoped collaboration inputs."""

from pathlib import PureWindowsPath

from .file_store import ApiError


def words(value, field, limit=6000):
    if not isinstance(value, str) or not value.strip() or len(value) > limit or "\0" in value:
        raise ApiError(400, "invalid_request", "字段为空或超出长度", field=field)
    return value.strip()


def strings(value, field, *, required=False):
    if not isinstance(value, list) or len(value) > 64 or (required and not value):
        raise ApiError(400, "invalid_request", "字段须为有界列表", field=field)
    return [words(v, field, 2000) for v in value]


def relative(value):
    path = PureWindowsPath(words(value, "path", 480))
    if path.drive or path.root or ".." in path.parts or any(":" in v for v in path.parts):
        raise ApiError(400, "invalid_path", "须提供项目内的相对路径")
    return path.as_posix()
