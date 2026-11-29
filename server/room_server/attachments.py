"""Immutable room attachments, with content-addressed storage outside Git."""

from __future__ import annotations

import hashlib
import os
import tempfile
from pathlib import Path

from .file_store import UPLOAD_LIMIT, ApiError, file_key, leaf
from .file_transport import CHUNK, io_job, receive
from .models import utc_now_iso
from .previews import classify
from .storage import new_id


class Attachments:
    def __init__(self, store, home):
        self.store = store
        self.home = home / "attachments"
        with store.transaction():
            store.sql.execute("CREATE TABLE IF NOT EXISTS file_attachment_gc(sha TEXT PRIMARY KEY)")
            store.sql.execute("""CREATE TABLE IF NOT EXISTS file_attachments(
                id TEXT PRIMARY KEY, room TEXT NOT NULL REFERENCES rooms(id), name TEXT NOT NULL,
                sha TEXT NOT NULL, size INTEGER NOT NULL, created TEXT NOT NULL, UNIQUE(room,name,sha))""")
            store.sql.execute(
                "CREATE INDEX IF NOT EXISTS ix_attachments_room ON file_attachments(room,created,id)"
            )

    def collect(self):
        for (sha,) in self.store.sql.execute("SELECT sha FROM file_attachment_gc LIMIT 32").fetchall():
            if not self.store.sql.execute(
                "SELECT 1 FROM file_attachments WHERE sha=? LIMIT 1", (sha,)
            ).fetchone():
                try:
                    self.blob(sha).unlink(missing_ok=True)
                except OSError:
                    continue
            with self.store.transaction():
                self.store.sql.execute("DELETE FROM file_attachment_gc WHERE sha=?", (sha,))

    def stage(self):
        self.home.mkdir(parents=True, exist_ok=True)
        fd, path = tempfile.mkstemp(prefix="pending-", dir=self.home)
        os.close(fd)
        return Path(path)

    def blob(self, sha):
        return self.home / sha[:2] / sha

    @staticmethod
    def meta(row):
        kind, mime = classify(row["name"])
        return {
            "id": row["id"],
            "roomId": row["room"],
            "name": row["name"],
            "size": row["size"],
            "sha256": row["sha"],
            "etag": '"sha256-' + row["sha"] + '"',
            "createdAt": row["created"],
            "mime": mime,
            "previewKind": kind,
        }

    def get(self, room, aid):
        row = self.store.sql.execute(
            "SELECT * FROM file_attachments WHERE room=? AND id=?", (room, aid)
        ).fetchone()
        if not row:
            raise ApiError(404, "attachment_not_found", "该圆桌没有这个附件")
        return self.meta(row)

    def list(self, room, offset, limit):
        sql = self.store.sql
        total = sql.execute("SELECT count(*) FROM file_attachments WHERE room=?", (room,)).fetchone()[0]
        rows = sql.execute(
            "SELECT * FROM file_attachments WHERE room=? ORDER BY created,id LIMIT ? OFFSET ?",
            (room, limit, offset),
        )
        return {
            "items": [self.meta(r) for r in rows],
            "offset": offset,
            "total": total,
            "nextOffset": offset + limit if offset + limit < total else None,
        }

    def commit(self, room, name, stage, size, sha):
        # Publishing bytes before the row makes every committed attachment immediately readable.
        blob = self.blob(sha)
        blob.parent.mkdir(exist_ok=True)
        if not blob.exists():
            os.replace(stage, blob)
        with self.store.transaction():
            row = self.store.sql.execute(
                "SELECT * FROM file_attachments WHERE room=? AND name=? AND sha=?", (room, name, sha)
            ).fetchone()
            if row:
                return self.meta(row), False
            aid = new_id("att")
            self.store.sql.execute(
                "INSERT INTO file_attachments VALUES(?,?,?,?,?,?)",
                (aid, room, name, sha, size, utc_now_iso()),
            )
            meta = self.get(room, aid)
            self.store.event("attachment.created", room, meta)
        return meta, True

    async def upload(self, room, name, req):
        leaf(name)
        stage = self.stage()
        try:
            size, sha = await receive(req, stage)
            return self.commit(room, name, stage, size, sha)
        finally:
            stage.unlink(missing_ok=True)

    async def snapshot(self, room, path, match=None):
        leaf(path.name)
        if not path.is_file():
            raise ApiError(404, "file_not_found", "请选择项目中的文件")
        stage = self.stage()

        def copy():
            h = hashlib.sha256()
            count = 0
            with path.open("rb") as src, stage.open("wb") as dest:
                old = file_key(os.fstat(src.fileno()))
                if old[2] > UPLOAD_LIMIT:
                    raise ApiError(413, "upload_limit", "文件超过附件上限", maxBytes=UPLOAD_LIMIT)
                while chunk := src.read(CHUNK):
                    count += len(chunk)
                    if count > UPLOAD_LIMIT:
                        raise ApiError(413, "upload_limit", "文件超过附件上限", maxBytes=UPLOAD_LIMIT)
                    h.update(chunk)
                    dest.write(chunk)
                if file_key(os.fstat(src.fileno())) != old or file_key(path.stat())[:4] != old[:4]:
                    raise ApiError(409, "file_changed", "文件在制作附件期间发生变化")
                dest.flush()
                os.fsync(dest.fileno())
            return count, h.hexdigest()

        try:
            count, sha = await io_job(copy)
            if match and match != '"sha256-' + sha + '"':
                raise ApiError(412, "revision_conflict", "源文件版本已变化")
            return self.commit(room, path.name, stage, count, sha)
        finally:
            stage.unlink(missing_ok=True)

    def remove_draft(self, room, aid):
        meta = self.get(room, aid)
        with self.store.transaction():
            used = self.store.sql.execute(
                """SELECT 1 FROM host_messages m,json_each(m.payload,'$.attachmentIds') a
                WHERE m.room=? AND a.value=? LIMIT 1""",
                (room, aid),
            ).fetchone()
            artifact = self.store.sql.execute(
                """SELECT 1 FROM artifacts WHERE room=?
                AND json_extract(payload,'$.attachmentId')=? LIMIT 1""",
                (room, aid),
            ).fetchone()
            if used or artifact:
                raise ApiError(409, "attachment_in_use", "已发布的消息或产物正在引用此附件")
            self.store.sql.execute("DELETE FROM file_attachments WHERE id=?", (aid,))
            self.store.event("attachment.removed", room, {"roomId": room, "id": aid})
            self.store.sql.execute("INSERT OR IGNORE INTO file_attachment_gc VALUES(?)", (meta["sha256"],))
        self.collect()
