import asyncio
import hashlib
import io
import json
import os
import re
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from aiohttp import ClientSession
from dulwich.repo import Repo
from jsonschema import Draft202012Validator
from PIL import Image
from room_server.contract import specification
from room_server.http_api import create_default_server
from room_server.models import GitState


def office(parts):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for path, content in parts.items():
            z.writestr(path, content)
    return out.getvalue()


def pdf_fixture():
    data = b"BT /F1 16 Tf 20 30 Td (Visible page text) Tj ET"
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>",
        b"<< /Length " + str(len(data)).encode() + b" >>\nstream\n" + data + b"\nendstream",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    out = bytearray(b"%PDF-1.4\n")
    offsets = []
    for i, obj in enumerate(objects, 1):
        offsets.append(len(out))
        out.extend(f"{i} 0 obj\n".encode() + obj + b"\nendobj\n")
    xref = len(out)
    out.extend(b"xref\n0 6\n0000000000 65535 f \n")
    for off in offsets:
        out.extend(f"{off:010} 00000 n \n".encode())
    out.extend(f"trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF".encode())
    return bytes(out)


@unittest.skipUnless(sys.platform == "linux", "Linux filesystem semantics")
class LinuxWorkspaceFiles(unittest.TestCase):
    def test_irregular_entries_are_not_project_files(self):
        from room_server.file_search import scan
        from room_server.file_store import ApiError, WorkspaceFiles, relative

        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            os.mkfifo(root / "worker.pipe")
            with self.assertRaises(ApiError):
                relative(root, "worker.pipe")
            self.assertFalse(WorkspaceFiles().listing(root, root, 0, 10, "")["items"])
            self.assertFalse(scan(root)[0])

    def test_concurrent_destination_survives_move_and_copy(self):
        from room_server.file_store import WorkspaceFiles

        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            with Repo.init(folder):
                pass
            fs = WorkspaceFiles()
            source = root / "source"
            source.write_text("source")
            destination = root / "destination"
            for copy in [False, True]:
                with patch.object(fs, "check_tree", side_effect=lambda *a, **kw: destination.write_text("new")):
                    with self.assertRaises(FileExistsError):
                        fs.transfer(root, "source", "destination", fs.revision(source), copy)
                self.assertEqual(destination.read_text(), "new")
                self.assertEqual(source.read_text(), "source")
                destination.unlink()

    def test_restore_retains_trashed_directory_when_destination_appears(self):
        from room_server.file_store import WorkspaceFiles

        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            with Repo.init(folder):
                pass
            fs = WorkspaceFiles()
            source = root / "source"
            source.mkdir()
            (source / "child").write_text("saved")
            record = fs.remove(root, "source", fs.revision(source))
            original_is_dir = Path.is_dir

            def parent_ready(path):
                if path == root:
                    source.mkdir(exist_ok=True)
                return original_is_dir(path)

            with patch.object(Path, "is_dir", parent_ready):
                with self.assertRaises(FileExistsError):
                    fs.restore(root, record["id"], None)
            self.assertFalse(list(source.iterdir()))
            fs.restore(root, record["id"], "recovered")
            self.assertEqual((root / "recovered/child").read_text(), "saved")


class WorkspaceApi(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="AgentsFilesQA-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.env = patch.dict(
            os.environ,
            {
                "AGENTS_PROJECTS_DIR": str(self.root / "projects"),
                "AGENTS_UI_ORIGINS": "http://localhost:5173",
            },
        )
        self.env.start()
        self.addCleanup(self.env.stop)
        self.host = None
        self.addAsyncCleanup(self.close_host)
        await self.start_host()
        self.http = ClientSession()
        self.addAsyncCleanup(self.http.close)
        self.auth = {}
        _, pair, _ = await self.req(
            "POST", "pair", json={"code": self.host.pair_code, "deviceName": "test"}
        )
        self.auth = {"Authorization": "Bearer " + pair["deviceToken"]}
        code, created, _ = await self.req("POST", "projects/init", json={"name": "中文 项目"})
        self.assertEqual(code, 201, created)
        self.project = created["project"]
        self.pid = self.project["id"]
        self.proj = "projects/" + self.pid
        self.files = self.proj + "/files"
        self.work = Path(self.project["path"])
        _, room, _ = await self.req(
            "POST", self.proj + "/rooms", json={"name": "room", "memberIds": ["sol"]}
        )
        self.rid = room["id"]
        self.room = "rooms/" + self.rid

    async def start_host(self):
        self.host = create_default_server(
            self.root / "state" / "rooms.sqlite3", port=0, native_projects=False
        )
        self.base = f"http://127.0.0.1:{await self.host.start()}"

    async def close_host(self):
        host = self.host
        self.host = None
        if host is not None:
            try:
                await host.stop()
            finally:
                host.db.close()

    async def req(self, method, path, *, auth=True, headers=None, **kwargs):
        url = self.base + path if path.startswith("/") else self.base + "/api/v1/" + path
        async with self.http.request(
            method, url, headers={**(self.auth if auth else {}), **(headers or {})}, **kwargs
        ) as response:
            raw = await response.read()
            data = json.loads(raw) if raw and response.content_type == "application/json" else raw
            if isinstance(data, dict):
                spec = specification()
                if response.status >= 400:
                    self.check_schema("Error", data)
                elif method != "OPTIONS":
                    full = response.url.path
                    matches = [
                        verbs[method.lower()]
                        for route, verbs in spec["paths"].items()
                        if method.lower() in verbs
                        and re.fullmatch(re.sub(r"\{[^}]+\}", r"[^/]+", route), full)
                    ]
                    self.assertTrue(matches, (method, full))
                    schema = matches[0]["responses"][str(response.status)]["content"]["application/json"][
                        "schema"
                    ]
                    Draft202012Validator({**schema, "components": spec["components"]}).validate(data)
            return response.status, data, response.headers.copy()

    async def upload(self, name, data, **kwargs):
        return await self.req(
            "PUT",
            self.files + "/content",
            params={"path": name},
            headers={"If-None-Match": "*"},
            data=data,
            **kwargs,
        )

    def check_schema(self, name, data):
        doc = specification()
        Draft202012Validator(
            {"$ref": "#/components/schemas/" + name, "components": doc["components"]}
        ).validate(data)

    async def test_new_git_without_cli_first_commit_and_history(self):
        with patch.dict(os.environ, {"PATH": ""}):
            target = self.root / "no git"
            code, record, _ = await self.req(
                "POST", "projects/init", json={"path": str(target), "initialBranch": "training"}
            )
            self.assertEqual(code, 201, record)
            p = "projects/" + record["project"]["id"]
            self.assertEqual(record["project"]["git"]["branch"], "training")
            status, retry, _ = await self.req(
                "POST", "projects/init", json={"path": str(target), "initialBranch": "other"}
            )
            self.assertEqual(
                (status, retry["initialized"], retry["project"]["git"]["branch"]), (200, False, "training")
            )
            _, registered, _ = await self.req("POST", "projects", json={"path": str(target)})
            self.assertEqual(registered["id"], record["project"]["id"])
            code, _, _ = await self.req(
                "PUT",
                p + "/files/text",
                params={"path": "a.txt"},
                headers={"If-None-Match": "*"},
                json={"text": "one\n"},
            )
            self.assertEqual(code, 201)
            _, change, _ = await self.req("GET", p + "/git/changes")
            self.assertEqual(change["items"], [{"path": "a.txt", "staged": None, "working": "untracked"}])
            version = {"expectedHead": None, "indexVersion": change["indexVersion"]}
            code, staged, _ = await self.req("POST", p + "/git/stage", json={**version, "paths": ["a.txt"]})
            self.assertEqual(code, 200, staged)
            code, diff, _ = await self.req(
                "GET", p + "/git/diff", params={"scope": "staged", "path": "a.txt"}
            )
            self.assertEqual(code, 200, diff)
            self.assertIn("+one", diff["diff"])
            code, unstaged, _ = await self.req(
                "POST",
                p + "/git/unstage",
                json={"expectedHead": None, "indexVersion": staged["indexVersion"], "paths": ["a.txt"]},
            )
            self.assertEqual(code, 200, unstaged)
            self.assertTrue((target / "a.txt").exists())
            _, staged, _ = await self.req("POST", p + "/git/stage", json={**version, "paths": ["a.txt"]})
            cmd = {
                "message": "first",
                "author": {"name": "QA", "email": "qa@example.invalid"},
                "expectedHead": None,
                "indexVersion": staged["indexVersion"],
            }
            code, commit, _ = await self.req("POST", p + "/git/commits", json=cmd)
            self.assertEqual(code, 201, commit)
            self.assertEqual((await self.req("POST", p + "/git/commits", json=cmd))[0], 412)
            _, logs, _ = await self.req("GET", p + "/git/log")
            self.assertEqual(logs["items"][0]["sha"], commit["sha"])
            _, git, _ = await self.req("POST", p + "/git")
            self.assertEqual((git["branch"], git["dirtyCount"]), ("training", 0))
            with Repo(target) as repo:
                self.assertEqual(repo.head().decode(), commit["sha"])

    async def test_init_nonempty_and_nested(self):
        folder = self.root / "previous"
        folder.mkdir()
        (folder / "my.txt").write_bytes(b"existing")
        self.assertEqual((await self.req("POST", "projects/init", json={"path": str(folder)}))[0], 409)
        self.assertFalse((folder / ".git").exists())
        status, _, _ = await self.req(
            "POST", "projects/init", json={"path": str(folder), "allowNonEmpty": True}
        )
        self.assertEqual(status, 201)
        self.assertEqual((folder / "my.txt").read_bytes(), b"existing")
        self.assertEqual(
            (await self.req("POST", "projects/init", json={"path": str(folder / "nested")}))[0], 409
        )
        self.assertFalse((folder / "nested").exists())
        self.assertEqual((await self.req("POST", "projects/init", json={"name": "../x"}))[0], 400)
        self.assertEqual(
            (await self.req("POST", "projects/init", json={"name": "clean", "initialBranch": "bad..ref"}))[
                0
            ],
            400,
        )

    async def test_init_explicit_native_parent_preserves_path_and_display_name(self):
        parent = self.root / "custom parent"
        parent.mkdir()
        target = parent / "worktree"
        code, created, _ = await self.req(
            "POST", "projects/init", json={"path": str(target), "name": "Display Name"}
        )
        self.assertEqual(
            (code, created["project"]["path"], created["project"]["name"]),
            (201, str(target.resolve()), "Display Name"),
        )
        self.assertTrue((target / ".git").is_dir())

    @unittest.skipUnless(os.name == "posix", "Requires POSIX paths")
    async def test_init_accepts_windows_client_join_from_posix_parent(self):
        parent = self.root / "custom parent"
        parent.mkdir()
        name = "中文 项目"
        payload = {"path": str(parent) + "\\" + name, "name": name}
        code, created, _ = await self.req("POST", "projects/init", json=payload)
        self.assertEqual(code, 201, created)
        target = parent / name
        self.assertEqual(created["project"]["path"], str(target.resolve()))
        self.assertTrue((target / ".git").is_dir())
        self.assertFalse(Path(payload["path"]).exists())
        _, repeated, _ = await self.req("POST", "projects/init", json=payload)
        self.assertEqual(
            (repeated["initialized"], repeated["project"]["id"]), (False, created["project"]["id"])
        )

    @unittest.skipUnless(os.name == "posix", "Requires POSIX paths")
    async def test_init_preserves_explicit_posix_path_with_literal_backslash(self):
        parent = self.root / "custom parent"
        parent.mkdir()
        target = self.root / "custom parent\\worktree"
        target.mkdir()
        code, created, _ = await self.req(
            "POST", "projects/init", json={"path": str(target), "name": "worktree"}
        )
        self.assertEqual(code, 201, created)
        self.assertEqual(created["project"]["path"], str(target.resolve()))
        self.assertTrue((target / ".git").is_dir())
        self.assertFalse((parent / "worktree").exists())

    @unittest.skipUnless(os.name == "posix", "Requires POSIX symlinks")
    async def test_init_windows_client_join_does_not_bypass_parent_protection(self):
        link = self.root / "linked"
        actual = self.root / "actual"
        actual.mkdir()
        link.symlink_to(actual, target_is_directory=True)
        code, error, _ = await self.req(
            "POST", "projects/init", json={"path": str(link) + "\\repo", "name": "repo"}
        )
        self.assertEqual((code, error["code"]), (403, "protected_path"))
        self.assertFalse((actual / "repo").exists())

    @unittest.skipUnless(os.name == "posix", "Requires a case-sensitive filesystem")
    async def test_posix_project_ids_survive_reopen_with_legacy_case_collision(self):
        temp = tempfile.TemporaryDirectory(dir="/tmp", prefix="agents-project-case-")
        self.addCleanup(temp.cleanup)
        parent = Path(temp.name).resolve()
        old, new, upper = (parent / name for name in ("CaseRepo", "caserepo", "CASEREPO"))
        with Repo.init(str(old), mkdir=True, default_branch=b"main"):
            pass
        self.assertEqual(str(old).casefold(), str(new))
        legacy = "project_" + hashlib.sha256(str(new).encode()).hexdigest()[:18]
        self.host.db.upsert_project(project_id=legacy, name=old.name, path=str(old), git=GitState())
        _, room, _ = await self.req(
            "POST", f"projects/{legacy}/rooms", json={"name": "persisted", "memberIds": ["sol"]}
        )
        projects = {old: legacy}
        for path in (new, upper):
            code, created, _ = await self.req("POST", "projects/init", json={"path": str(path)})
            self.assertEqual(code, 201, created)
            projects[path] = created["project"]["id"]
        self.assertEqual(len(set(projects.values())), 3)
        await self.close_host()
        await self.start_host()

        for path, expected in projects.items():
            code, project, _ = await self.req("POST", "projects", json={"path": str(path)})
            self.assertEqual((code, project["id"], project["path"]), (200, expected, str(path)))
            (path / "identity.txt").write_text(path.name, encoding="utf-8")
            code, content, _ = await self.req(
                "GET", f"projects/{expected}/files/content", params={"path": "identity.txt"}
            )
            self.assertEqual((code, content), (200, path.name.encode()))
        code, data, _ = await self.req("GET", f"projects/{legacy}/rooms")
        self.assertEqual((code, [item["id"] for item in data["rooms"]]), (200, [room["id"]]))

    async def test_headless_host_does_not_advertise_local_reveal(self):
        if os.name == "nt":
            await self.close_host()
            with patch("room_server.file_api.os", wraps=os) as host_os:
                host_os.name = "posix"
                await self.start_host()
        _, caps, _ = await self.req("GET", "capabilities")
        self.assertTrue(caps["localClient"])
        self.assertNotIn("files.revealLocal", caps["features"])
        (self.work / "example.txt").write_text("example", encoding="utf-8")
        endpoint = self.files + "/reveal"
        payload = {"path": "example.txt"}
        code, error, _ = await self.req("POST", endpoint, json=payload)
        self.assertEqual((code, error["code"]), (501, "reveal_unavailable"))
        code, error, _ = await self.req("POST", endpoint, json=payload, headers={"Via": "relay"})
        self.assertEqual((code, error["code"]), (403, "local_only"))

    async def test_writes_optimistic_lock_recycle_restore_and_restart(self):
        path = "两 次.txt"
        code, m, _ = await self.upload(path, "甲".encode("utf-16"))
        self.assertEqual(code, 201, m)
        self.assertEqual(
            (await self.req("PUT", self.files + "/text", params={"path": path}, json={"text": "X"}))[0], 428
        )

        async def save(text):
            return await self.req(
                "PUT",
                self.files + "/text",
                params={"path": path},
                headers={"If-Match": m["etag"]},
                json={"text": text},
            )

        results = await asyncio.gather(save("甲乙"), save("甲丙"))
        self.assertEqual(sorted(r[0] for r in results), [200, 412])
        final = next(r[1] for r in results if r[0] == 200)
        self.assertIn((self.work / path).read_bytes().decode("utf-16"), ("甲乙", "甲丙"))
        await self.req("POST", self.proj + "/git/lock", json={"roomId": self.rid, "memberId": "sol"})
        self.assertEqual((await self.upload("independent.txt", b"x"))[0], 201)
        await self.req("POST", self.proj + "/git/lock", json={"roomId": self.rid, "memberId": None})
        self.assertEqual(
            (await self.req("POST", self.files + "/directories", json={"path": "docs"}))[0], 201
        )
        code, cp, _ = await self.req(
            "POST",
            self.files + "/copy",
            headers={"If-Match": final["etag"]},
            json={"from": path, "to": "docs/copy.txt"},
        )
        self.assertEqual(code, 201, cp)
        code, moved, _ = await self.req(
            "POST",
            self.files + "/move",
            headers={"If-Match": cp["etag"]},
            json={"from": "docs/copy.txt", "to": "docs/final.txt"},
        )
        self.assertEqual(code, 200, moved)
        code, trash, _ = await self.req(
            "DELETE",
            self.files + "/entry",
            params={"path": "docs/final.txt"},
            headers={"If-Match": moved["etag"]},
        )
        self.assertEqual(code, 200, trash)
        self.assertFalse((self.work / "docs/final.txt").exists())
        _, listed, _ = await self.req("GET", self.files + "/trash")
        self.assertEqual(listed["items"][0]["id"], trash["id"])
        # A second service with the same project and persisted trash sees the original bytes.
        from room_server.file_store import WorkspaceFiles

        fs = WorkspaceFiles()
        self.assertEqual(fs.trash(self.work)[0]["id"], trash["id"])
        await self.upload("docs/final.txt", b"new occupant")
        endpoint = self.files + "/trash/" + trash["id"] + "/restore"
        self.assertEqual((await self.req("POST", endpoint))[0], 409)
        self.assertEqual((await self.req("POST", endpoint, json={"path": "docs/restored.txt"}))[0], 200)
        self.assertEqual((self.work / "docs/restored.txt").read_bytes(), (self.work / path).read_bytes())
        _, items, _ = await self.req("GET", self.files, params={"path": "docs", "limit": 1})
        self.assertEqual((items["total"], items["nextOffset"]), (2, 1))
        _, events, _ = await self.req("GET", "events")
        kinds = [e["data"]["operation"] for e in events["events"] if e["type"] == "project.files.changed"]
        self.assertIn("move", kinds)
        self.assertIn("restore", kinds)

    async def test_range_conditional_tickets_origin_device_and_scope(self):
        _, entry, _ = await self.upload("track.mp4", b"0123456789")
        query = {"path": "track.mp4"}
        endpoint = self.files + "/content"
        for header, expected in (("bytes=2-5", b"2345"), ("bytes=-3", b"789"), ("bytes=8-", b"89")):
            code, data, h = await self.req("GET", endpoint, params=query, headers={"Range": header})
            self.assertEqual((code, data), (206, expected))
            self.assertEqual(h["ETag"], entry["etag"])
        code, _, h = await self.req("GET", endpoint, params=query, headers={"Range": "bytes=99-"})
        self.assertEqual((code, h["Content-Range"]), (416, "bytes */10"))
        self.assertEqual((await self.req("HEAD", endpoint, params=query))[2]["Content-Length"], "10")
        self.assertEqual(
            (await self.req("GET", endpoint, params=query, headers={"If-None-Match": entry["etag"]}))[0],
            304,
        )
        code, link, _ = await self.req("POST", self.files + "/view-link", params=query)
        self.assertEqual(code, 201)
        self.assertEqual(
            (await self.req("GET", link["url"], auth=False, headers={"Range": "bytes=0-1"}))[:2],
            (206, b"01"),
        )
        await self.req("PUT", endpoint, params=query, headers={"If-Match": entry["etag"]}, data=b"new")
        self.assertEqual((await self.req("GET", link["url"], auth=False))[0], 412)
        self.assertEqual(
            (await self.req("OPTIONS", endpoint, auth=False, headers={"Origin": "http://localhost:5173"}))[
                2
            ]["Access-Control-Allow-Origin"],
            "http://localhost:5173",
        )
        code, err, h = await self.req(
            "GET",
            "capabilities",
            headers={"Origin": "http://unexpected.invalid", "X-Request-Id": "trace-qa"},
        )
        self.assertEqual((code, err["code"], h["X-Request-Id"]), (403, "origin_forbidden", "trace-qa"))
        self.assertEqual((await self.req("GET", "capabilities", auth=False))[0], 401)
        self.assertEqual(
            (await self.req("GET", "health", auth=False, headers={"Host": "unexpected.invalid"}))[0], 403
        )
        _, ticket, _ = await self.req("POST", "stream/ticket")
        ws = await self.http.ws_connect(
            self.base + "/api/v1/stream",
            params={"ticket": ticket["ticket"], "cursor": 0},
            origin="http://localhost:5173",
        )
        await ws.receive_json(timeout=4)
        await ws.close()
        status, _, _ = await self.req("GET", "stream", auth=False, params={"ticket": ticket["ticket"]})
        self.assertEqual(status, 401)
        _, link, _ = await self.req("POST", self.files + "/view-link", params=query)
        await self.req("DELETE", "device")
        self.assertEqual((await self.req("GET", link["url"], auth=False))[0], 401)

    async def test_formats_and_corrupt_fallbacks(self):
        pix = io.BytesIO()
        Image.new("RGB", (80, 40), "navy").save(pix, format="PNG")
        rel = '<Relationships><Relationship Id="r1" Target="{}"/></Relationships>'
        tests = {
            "a.md": (b"# Project", "markdown"),
            "table.csv": (b'"a,b",c\n1,2\n', "table"),
            "icon.svg": (b'<svg xmlns="http://www.w3.org/2000/svg"></svg>', "code"),
            "a.png": (pix.getvalue(), "image"),
            "a.pdf": (pdf_fixture(), "pdf"),
            "a.wav": (b"RIFF", "audio"),
            "a.mp4": (b"\x00\x00media", "video"),
            "dump.xyz": (b"\x00\x80\x00", "binary"),
            "a.zip": (office({"folder/a.txt": b"x"}), "archive"),
            "a.docx": (
                office(
                    {
                        "word/document.xml": '<w:document xmlns:w="u"><w:body><w:p><w:r><w:t>正文段落</w:t></w:r></w:p><w:tbl><w:tr><w:tc><w:p><w:r><w:t>单元格</w:t></w:r></w:p></w:tc></w:tr></w:tbl></w:body></w:document>'
                    }
                ),
                "document",
            ),
            "a.xlsx": (
                office(
                    {
                        "xl/workbook.xml": '<workbook xmlns:r="u"><sheets><sheet name="数据" r:id="r1"/></sheets></workbook>',
                        "xl/_rels/workbook.xml.rels": rel.format("worksheets/sheet1.xml"),
                        "xl/worksheets/sheet1.xml": '<worksheet><sheetData><row r="4"><c r="B4" t="s"><v>0</v></c><c r="C4"><f>2+3</f><v>5</v></c></row></sheetData></worksheet>',
                        "xl/sharedStrings.xml": "<sst><si><t>真实值</t></si></sst>",
                    }
                ),
                "workbook",
            ),
            "a.pptx": (
                office(
                    {
                        "ppt/presentation.xml": '<presentation xmlns:r="u"><sldIdLst><sldId r:id="r1"/></sldIdLst></presentation>',
                        "ppt/_rels/presentation.xml.rels": rel.format("slides/slide1.xml"),
                        "ppt/slides/slide1.xml": "<slide><p><r><t>第一页</t></r></p></slide>",
                    }
                ),
                "slides",
            ),
        }
        for name, (data, kind) in tests.items():
            with self.subTest(name=name):
                (self.work / name).write_bytes(data)
                code, result, _ = await self.req("GET", self.files + "/preview", params={"path": name})
                self.assertEqual(code, 200, result)
                self.assertEqual(result["kind"], kind)
                self.check_schema("Preview", result)
                if kind == "pdf":
                    self.assertIn("Visible page text", result["text"])
                if kind == "workbook":
                    self.assertEqual(result["rows"][0]["cells"], ["", "真实值", "=2+3"])
                if kind == "document":
                    self.assertEqual(result["blocks"][1]["cells"], ["单元格"])
                if kind == "slides":
                    self.assertEqual(result["paragraphs"], ["第一页"])
                if kind == "table":
                    self.assertEqual(result["rows"][0], ["a,b", "c"])
                if kind in ("pdf", "image"):
                    c, png, h = await self.req(
                        "GET", self.files + "/render", params={"path": name, "edge": 64}
                    )
                    self.assertEqual((c, h["Content-Type"]), (200, "image/png"))
                    self.assertEqual(Image.open(io.BytesIO(png)).size, (64, 32))
        (self.work / "broken.pdf").write_bytes(b"not a PDF")
        c, err, _ = await self.req("GET", self.files + "/preview", params={"path": "broken.pdf"})
        self.assertEqual((c, err["code"]), (422, "invalid_document"))
        self.assertEqual(
            (
                await self.req(
                    "GET",
                    self.files + "/content",
                    params={"path": "broken.pdf", "disposition": "attachment"},
                )
            )[1],
            b"not a PDF",
        )
        self.assertEqual(
            (await self.req("GET", self.files + "/render", params={"path": "a.pdf", "page": 9}))[0], 400
        )
        self.assertTrue(
            (await self.req("GET", self.files + "/content", params={"path": "icon.svg"}))[2][
                "Content-Disposition"
            ].startswith("attachment")
        )

    async def test_attachments_artifacts_and_messages_are_versioned(self):
        code, entry, _ = await self.upload("note.md", b"original")
        self.assertEqual(code, 201)
        at = self.room + "/attachments"
        code, a, _ = await self.req(
            "POST", at + "/from-project", headers={"If-Match": entry["etag"]}, json={"path": "note.md"}
        )
        self.assertEqual(code, 201, a)
        self.assertEqual((await self.req("POST", at, params={"name": "note.md"}, data=b"original"))[0], 200)
        await self.req(
            "PUT",
            self.files + "/content",
            params={"path": "note.md"},
            headers={"If-Match": entry["etag"]},
            data=b"modified",
        )
        code, p, _ = await self.req("GET", at + "/" + a["id"] + "/preview")
        self.assertEqual(p["text"], "original")
        self.check_schema("Attachment", a)
        _, r2, _ = await self.req("POST", self.proj + "/rooms", json={"name": "another"})
        msg = {
            "clientMessageId": "with-files", "mode": "group", "body": "", "recipients": [], "attachmentIds": [a["id"]]
        }
        self.assertEqual((await self.req("POST", "rooms/" + r2["id"] + "/messages", json=msg))[0], 404)
        with self.assertRaises(ValueError):
            await self.host.files.member_preview(self.rid, {"id": a["id"]})
        self.assertEqual((await self.req("POST", self.room + "/messages", json=msg))[0], 202)
        self.assertEqual((await self.req("POST", self.room + "/messages", json=msg))[0], 202)
        _, timeline, _ = await self.req("GET", self.room + "/messages")
        self.assertEqual(timeline["items"][0]["attachmentIds"], [a["id"]])
        self.assertEqual((await self.req("DELETE", at + "/" + a["id"]))[0], 409)
        self.assertEqual(
            (await self.host.files.member_preview(self.rid, {"id": a["id"]}))["text"], "original"
        )
        with self.host.s.transaction():
            self.host.s.save(
                "artifact",
                self.rid,
                "old",
                {
                    "id": "old", "roomId": self.rid, "kind": "file", "path": "note.md", "summary": "SHA-256 " + a["sha256"]
                },
            )
            self.host.s.save(
                "artifact",
                self.rid,
                "patch",
                {"id": "patch", "roomId": self.rid, "kind": "patch", "diff": "+modified"},
            )
        self.assertEqual((await self.req("GET", self.room + "/artifacts/old/preview"))[0], 412)
        self.assertEqual((await self.req("GET", self.room + "/artifacts/patch/preview"))[1]["kind"], "diff")
        _, draft, _ = await self.req("POST", at, params={"name": "draft.bin"}, data=b"\0draft")
        self.assertEqual((await self.req("DELETE", at + "/" + draft["id"]))[0], 204)
        self.assertEqual((await self.req("GET", at + "/" + draft["id"]))[0], 404)

    async def test_contract_paths_upload_limits_and_protected_names(self):
        c, spec, _ = await self.req("GET", "openapi.json")
        self.assertEqual(c, 200)
        self.assertEqual(spec, specification())
        from openapi_spec_validator import validate

        validate(spec)
        for path in ("../other", ".git/config", "C:/outside", "bad:stream", "name.", "NUL.txt", "x\\y"):
            with self.subTest(path=path):
                self.assertIn(
                    (await self.req("GET", self.files + "/entry", params={"path": path}))[0], (400, 403)
                )
        (self.work / "nested").mkdir()
        with Repo.init(self.work / "nested"):
            pass
        self.assertNotIn("nested", [x["name"] for x in (await self.req("GET", self.files))[1]["items"]])
        with patch("room_server.file_transport.UPLOAD_LIMIT", 5):

            async def pieces():
                yield b"123"
                yield b"456"

            c, error, _ = await self.upload("partial.bin", pieces())
            self.assertEqual((c, error["code"]), (413, "upload_limit"))
        self.assertFalse((self.work / "partial.bin").exists())
        caps = (await self.req("GET", "capabilities"))[1]
        self.check_schema("Capabilities", caps)

    async def test_endianness_content_revision_and_large_text(self):
        import codecs

        body = "".join(f"第{n}行 🚀\r\n" for n in range(1, 15001))
        (self.work / "引用.py").write_bytes(body.encode())
        status, excerpt, _ = await self.req("GET", self.files + "/preview", params={"path": "引用.py", "line": 14000})
        self.assertEqual(status, 200, excerpt)
        self.assertEqual(excerpt["startLine"], 14000)
        self.assertTrue(excerpt["text"].startswith("第14000行 🚀\r\n"))
        self.assertEqual(excerpt["offset"], body.index("第14000行"))

        original = codecs.BOM_UTF16_BE + "一".encode("utf-16-be")
        _, entry, _ = await self.upload("encoding.txt", original)
        code, edited, _ = await self.req(
            "PUT",
            self.files + "/text",
            params={"path": "encoding.txt"},
            headers={"If-Match": entry["etag"]},
            json={"text": "二"},
        )
        self.assertEqual(code, 200, edited)
        path = self.work / "encoding.txt"
        self.assertEqual(path.read_bytes(), codecs.BOM_UTF16_BE + "二".encode("utf-16-be"))
        mtime = path.stat().st_mtime_ns
        path.write_bytes(codecs.BOM_UTF16_BE + "三".encode("utf-16-be"))
        os.utime(path, ns=(mtime, mtime))
        _, external, _ = await self.req("GET", self.files + "/entry", params={"path": path.name})
        self.assertNotEqual(external["etag"], edited["etag"])
        self.assertEqual(
            (
                await self.req(
                    "PUT",
                    self.files + "/text",
                    params={"path": path.name},
                    headers={"If-Match": edited["etag"]},
                    json={"text": "four"},
                )
            )[0],
            412,
        )
        _, big, _ = await self.upload("long.txt", io.BytesIO(b"x" * (2 * 1024**2 + 1)))
        c, err, _ = await self.req(
            "PUT",
            self.files + "/text",
            params={"path": "long.txt"},
            headers={"If-Match": big["etag"]},
            json={"text": "partial"},
        )
        self.assertEqual((c, err["code"]), (413, "preview_limit"))

    async def test_worktree_private_area_recovery_and_junctions(self):
        with patch("room_server.file_store.same_volume", return_value=False):
            c, file, _ = await self.upload("source.txt", b"x")
            self.assertEqual(c, 201, file)
            c, trashed, _ = await self.req(
                "DELETE",
                self.files + "/entry",
                params={"path": "source.txt"},
                headers={"If-Match": file["etag"]},
            )
            self.assertEqual(c, 200, trashed)
            _, listing, _ = await self.req("GET", self.files)
            self.assertNotIn(".agents-host-private", [r["name"] for r in listing["items"]])
            self.assertEqual((await self.req("GET", self.proj + "/git/changes"))[1]["items"], [])
            c, _, _ = await self.req("POST", self.files + "/trash/" + trashed["id"] + "/restore")
            self.assertEqual(c, 200)
        external = self.root / "external"
        external.mkdir()
        (external / "only.txt").write_text("elsewhere")
        link = self.work / "outside"
        if os.name == "nt":
            import subprocess

            await asyncio.to_thread(subprocess.run,
                ["cmd.exe", "/d", "/c", "mklink", "/J", str(link), str(external)],
                capture_output=True,
                check=True,
            )
        else:
            link.symlink_to(external, target_is_directory=True)
        try:
            c, err, _ = await self.req("GET", self.files + "/content", params={"path": "outside/only.txt"})
            self.assertEqual((c, err["code"]), (403, "protected_path"))
            self.assertEqual((await self.upload("outside/new.txt", b"x"))[0], 403)
            self.assertFalse((external / "new.txt").exists())
        finally:
            if os.name == "nt":
                link.rmdir()
            else:
                link.unlink()

    async def test_idle_event_stream_replay_and_interrupted_write_marker(self):
        _, boot, _ = await self.req("GET", "bootstrap")
        with patch.object(self.host.db, "list_events_since", wraps=self.host.db.list_events_since) as reads:
            sock = await self.http.ws_connect(
                self.base + "/api/v1/stream", params={"cursor": boot["cursor"]}, headers=self.auth
            )
            try:
                await asyncio.sleep(0.1)
                before = reads.call_count
                await asyncio.sleep(0.35)
                self.assertEqual(reads.call_count, before)
                with self.host.s.transaction():
                    self.host.s.sql.execute(
                        "INSERT INTO file_pending_ops VALUES(?,?,?,?)",
                        ("interrupted", self.pid, "write", '["a.txt"]'),
                    )
                self.host.files.recover_pending()
                event = await sock.receive_json(timeout=3)
                self.assertEqual(
                    (event["type"], event["data"]["operation"]), ("project.files.changed", "refresh")
                )
                _, page, _ = await self.req("GET", "events", params={"cursor": boot["cursor"], "limit": 1})
                self.assertEqual(page["nextCursor"], event["seq"])
                await self.req("DELETE", "device")
                await asyncio.wait_for(sock.receive(), 3)
                self.assertTrue(sock.closed)
            finally:
                await sock.close()

    async def test_offline_contract_is_identical(self):
        path = Path(__file__).resolve().parents[1] / "handoff/openapi.json"
        self.assertEqual(json.loads(path.read_text(encoding="utf8")), specification())
        ops = [v["operationId"] for verbs in specification()["paths"].values() for v in verbs.values()]
        self.assertEqual(len(ops), len(set(ops)))
