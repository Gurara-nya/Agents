"""Browsing host folders so a phone or another PC can pick a project / working directory."""

import json
import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from aiohttp import ClientSession
from jsonschema import Draft202012Validator
from room_server import host_dirs
from room_server.contract import specification
from room_server.file_store import ApiError
from room_server.http_api import create_default_server


class BrowseFolders(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="AgentsDirs-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for name in ("beta", "alpha", "item10", "item2", ".config", "repo"):
            (self.root / name).mkdir()
        (self.root / "repo" / ".git").mkdir()
        (self.root / "notes.txt").write_text("not a folder", encoding="utf8")

    def browse(self, path, **kw):
        kw.setdefault("projects_home", self.root / "projects")
        return host_dirs.browse(str(path) if path is not None else None, **kw)

    def test_lists_only_folders_in_natural_order_and_marks_git_repositories(self):
        out = self.browse(self.root)
        names = [i["name"] for i in out["items"]]
        self.assertEqual(names, ["alpha", "beta", "item2", "item10", "repo"])
        self.assertNotIn("notes.txt", names)
        repo = next(i for i in out["items"] if i["name"] == "repo")
        self.assertTrue(repo["git"])
        self.assertFalse(next(i for i in out["items"] if i["name"] == "alpha")["git"])
        self.assertEqual(out["path"], str(self.root))
        self.assertEqual(out["parent"], str(self.root.parent))
        self.assertFalse(out["truncated"])

    def test_hidden_folders_only_when_asked(self):
        self.assertNotIn(".config", [i["name"] for i in self.browse(self.root)["items"]])
        self.assertIn(".config", [i["name"] for i in self.browse(self.root, hidden=True)["items"]])

    def test_marks_folders_that_are_already_projects(self):
        project = SimpleNamespace(id="project_x", name="repo", path=str(self.root / "repo"))
        out = self.browse(self.root, projects=[project])
        self.assertEqual(next(i for i in out["items"] if i["name"] == "repo")["projectId"], "project_x")
        inside = self.browse(self.root / "repo", projects=[project])
        self.assertEqual(inside["projectId"], "project_x")
        self.assertTrue(inside["git"])

    def test_empty_path_gives_shortcuts_and_drives(self):
        out = self.browse(None, projects=[SimpleNamespace(id="p", name="项目", path=str(self.root))])
        self.assertEqual(out["path"], "")
        self.assertIsNone(out["parent"])
        kinds = {s["kind"] for s in out["shortcuts"]}
        self.assertIn("home", kinds)
        self.assertIn("drive", kinds)
        self.assertIn("project", kinds)
        paths = [s["path"] for s in out["shortcuts"]]
        self.assertEqual(len(paths), len({os.path.normcase(p) for p in paths}), "shortcuts are de-duplicated")

    def test_walking_up_from_a_drive_root_returns_to_the_drive_list(self):
        anchor = Path(self.root.anchor)
        self.assertEqual(self.browse(anchor)["parent"], "")

    def test_rejects_relative_unc_missing_and_file_paths(self):
        for bad, code in (
            ("relative\\path", 400),
            ("\\\\server\\share", 400),
            (str(self.root / "missing"), 404),
            (str(self.root / "notes.txt"), 404),
        ):
            with self.subTest(bad=bad), self.assertRaises(ApiError) as caught:
                self.browse(bad)
            self.assertEqual(caught.exception.status, code)

    def test_long_folders_are_truncated(self):
        with patch.object(host_dirs, "LIMIT", 3):
            out = self.browse(self.root)
        self.assertEqual(len(out["items"]), 3)
        self.assertTrue(out["truncated"])


class BrowseFoldersOverHttp(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="AgentsDirsHttp-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.env = patch.dict(os.environ, {"AGENTS_PROJECTS_DIR": str(self.root / "projects")})
        self.env.start()
        self.addCleanup(self.env.stop)
        self.host = create_default_server(self.root / "state" / "rooms.sqlite3", port=0, native_projects=False)
        self.addCleanup(self.host.db.close)
        self.base = f"http://127.0.0.1:{await self.host.start()}/api/v1/"
        self.addAsyncCleanup(self.host.stop)
        self.http = ClientSession()
        self.addAsyncCleanup(self.http.close)
        async with self.http.post(self.base + "pair", json={"code": self.host.pair_code, "deviceName": "phone"}) as r:
            self.auth = {"Authorization": "Bearer " + (await r.json())["deviceToken"]}

    def validate(self, op_path, data):
        spec = specification()
        schema = spec["paths"][op_path]["get"]["responses"]["200"]["content"]["application/json"]["schema"]
        Draft202012Validator({**schema, "components": spec["components"]}).validate(data)

    async def test_paired_device_can_browse_host_folders(self):
        (self.root / "work" / "site").mkdir(parents=True)
        async with self.http.get(self.base + "host/directories", params={"path": str(self.root / "work")}, headers=self.auth) as r:
            self.assertEqual(r.status, 200)
            data = await r.json()
        self.validate("/api/v1/host/directories", data)
        self.assertEqual([i["name"] for i in data["items"]], ["site"])

        async with self.http.get(self.base + "host/directories", headers=self.auth) as r:
            roots = await r.json()
        self.validate("/api/v1/host/directories", roots)
        self.assertTrue(any(s["kind"] == "projectsHome" or s["kind"] == "home" for s in roots["shortcuts"]))

        async with self.http.get(self.base + "capabilities", headers=self.auth) as r:
            self.assertIn("host.directories", (await r.json())["features"])

    async def test_requires_pairing_and_reports_bad_paths(self):
        async with self.http.get(self.base + "host/directories") as r:
            self.assertEqual(r.status, 401)
        async with self.http.get(self.base + "host/directories", params={"path": "relative"}, headers=self.auth) as r:
            self.assertEqual(r.status, 400)
            self.assertEqual((json.loads(await r.read()))["code"], "invalid_path")


if __name__ == "__main__":
    unittest.main()
