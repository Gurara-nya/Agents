import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from aiohttp import ClientSession
from room_server.file_search import ProjectSearch, Row, scan, score
from room_server.http_api import create_default_server


def touch(root: Path, rel: str, text: str = "x", mtime: float | None = None):
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    if mtime is not None:
        os.utime(path, (mtime, mtime))
    return path


class Ranking(unittest.TestCase):
    def rank(self, query, paths):
        rows = [Row(p, p.rsplit("/", 1)[-1], False, 1, 0.0) for p in paths]
        hits = [(score(r, query), r.path) for r in rows]
        return [p for s, p in sorted((h for h in hits if h[0] is not None), key=lambda h: -h[0])]

    def test_exact_name_beats_prefix_beats_substring_beats_fuzzy(self):
        paths = [
            "src/sync/retry_policy.py",
            "docs/retry.md",
            "src/sync/retry.py",
            "tests/test_retry.py",
            "lib/rty.py",
        ]
        ranked = self.rank("retry.py", paths)
        self.assertEqual(ranked[0], "src/sync/retry.py")
        self.assertEqual(self.rank("retry", paths)[0], "docs/retry.md")
        self.assertIn("lib/rty.py", self.rank("rty", paths))
        self.assertEqual(
            self.rank("trp", ["src/sync/retry_policy.py", "a/zzz.py"]), ["src/sync/retry_policy.py"]
        )

    def test_path_queries_match_segments(self):
        paths = ["src/sync/retry.py", "tests/sync/test_retry.py", "src/ui/sync.dart"]
        self.assertEqual(self.rank("src/sync", paths)[0], "src/sync/retry.py")
        self.assertEqual(self.rank("tests/", paths), ["tests/sync/test_retry.py"])
        self.assertIsNone(score(Row("a/b.py", "b.py", False, 1, 0), "/"))


class Scanning(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="AgentsSearch-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_skips_internal_dependency_and_nested_repositories(self):
        touch(self.root, "src/app.py")
        touch(self.root, ".github/workflows/ci.yml")
        touch(self.root, ".gitignore", "*.log\nbuild/\n")
        touch(self.root, "node_modules/pkg/index.js")
        touch(self.root, ".venv/lib/x.py")
        touch(self.root, ".secret/hidden.txt")
        touch(self.root, "vendor/nested/.git/HEAD")
        touch(self.root, "vendor/nested/inner.py")
        rows, truncated = scan(self.root)
        paths = {r.path for r in rows}
        self.assertFalse(truncated)
        self.assertIn("src/app.py", paths)
        self.assertIn(".github/workflows/ci.yml", paths)
        self.assertIn(".gitignore", paths)
        for hidden in ("node_modules", ".venv/lib/x.py", ".secret/hidden.txt", "vendor/nested/inner.py"):
            self.assertFalse(any(p.startswith(hidden) for p in paths), hidden)

    def test_limit_marks_truncated(self):
        for i in range(30):
            touch(self.root, f"d{i:02}/f.txt")
        rows, truncated = scan(self.root, limit=10)
        self.assertEqual(len(rows), 10)
        self.assertTrue(truncated)

    def test_recent_mode_types_base_and_cache_invalidation(self):
        now = time.time()
        touch(self.root, "src/old.py", mtime=now - 500)
        touch(self.root, "src/new.py", mtime=now - 5)
        touch(self.root, "docs/guide.md", mtime=now - 50)
        search = ProjectSearch()
        recent = search.search(self.root, "")
        self.assertEqual(recent["mode"], "recent")
        self.assertEqual([i["path"] for i in recent["items"]], ["src/new.py", "docs/guide.md", "src/old.py"])
        folders = search.search(self.root, "sr", entry_type="directory")
        self.assertEqual([i["path"] for i in folders["items"]], ["src"])
        self.assertEqual(folders["items"][0]["previewKind"], "directory")
        scoped = search.search(self.root, "py", base="src")
        self.assertEqual({i["path"] for i in scoped["items"]}, {"src/old.py", "src/new.py"})
        touch(self.root, "src/fresh.py")
        self.assertNotIn("src/fresh.py", [i["path"] for i in search.search(self.root, "fresh")["items"]])
        search.invalidate(self.root)
        hit = search.search(self.root, "fresh")["items"][0]
        self.assertEqual((hit["path"], hit["type"], hit["previewKind"]), ("src/fresh.py", "file", "code"))
        both = search.search(self.root, "src new")
        self.assertEqual([i["path"] for i in both["items"]], ["src/new.py"])

    def test_posix_folder_scope_distinguishes_case(self):
        touch(self.root, "Src/upper.py")
        expected = []
        if os.name == "posix" and not (self.root / "src").exists():
            touch(self.root, "src/lower.py")
            expected = ["src/lower.py"]
        with patch("room_server.file_search.os", wraps=os) as search_os:
            search_os.name = "posix"
            result = ProjectSearch().search(self.root, "PY", base="src")
        self.assertEqual([i["path"] for i in result["items"]], expected)


class SearchApi(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="AgentsSearchApi-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        env = patch.dict(os.environ, {"AGENTS_PROJECTS_DIR": str(self.root / "projects")})
        env.start()
        self.addCleanup(env.stop)
        self.host = create_default_server(
            self.root / "state" / "rooms.sqlite3", port=0, native_projects=False
        )
        self.addCleanup(self.host.db.close)
        self.base = f"http://127.0.0.1:{await self.host.start()}/api/v1/"
        self.addAsyncCleanup(self.host.stop)
        self.http = ClientSession()
        self.addAsyncCleanup(self.http.close)
        async with self.http.post(
            self.base + "pair", json={"code": self.host.pair_code, "deviceName": "t"}
        ) as r:
            token = (await r.json())["deviceToken"]
        self.auth = {"Authorization": "Bearer " + token}
        async with self.http.post(self.base + "projects/init", json={"name": "搜索"}, headers=self.auth) as r:
            project = (await r.json())["project"]
        self.pid = project["id"]
        self.project_root = Path(project["path"])

    async def get(self, route, **params):
        async with self.http.get(self.base + route, params=params, headers=self.auth) as r:
            return r.status, await r.json()

    async def test_search_route_capability_and_errors(self):
        touch(self.project_root, "src/sync/retry.py")
        touch(self.project_root, "README.md")
        status, caps = await self.get("capabilities")
        self.assertEqual(status, 200)
        self.assertIn("files.search", caps["features"])
        status, body = await self.get(f"projects/{self.pid}/files/search", q="retry")
        self.assertEqual(status, 200, body)
        self.assertEqual(body["items"][0]["path"], "src/sync/retry.py")
        self.assertEqual(body["mode"], "match")
        status, body = await self.get(f"projects/{self.pid}/files/search", q="sync/", type="directory")
        self.assertEqual([i["path"] for i in body["items"]], ["src/sync"])
        status, body = await self.get(f"projects/{self.pid}/files/search", q="", limit="1")
        self.assertEqual(len(body["items"]), 1)
        status, body = await self.get(f"projects/{self.pid}/files/search", q="x", path="missing")
        self.assertEqual(status, 404)
        status, body = await self.get(f"projects/{self.pid}/files/search", q="x", type="link")
        self.assertEqual((status, body["code"]), (400, "invalid_filter"))
        status, body = await self.get(f"projects/{self.pid}/files/search", q="x", path="../outside")
        self.assertEqual(status, 400)

    @unittest.skipUnless(os.name == "nt", "Requires Windows paths")
    async def test_windows_folder_scope_accepts_case_variant(self):
        touch(self.project_root, "Src/nested/retry.py")
        touch(self.project_root, "Src-other/second.py")
        status, body = await self.get(f"projects/{self.pid}/files/search", q="PY", path="src")
        self.assertEqual(status, 200, body)
        self.assertEqual([i["path"] for i in body["items"]], ["Src/nested/retry.py"])


if __name__ == "__main__":
    unittest.main()
