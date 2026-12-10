import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from room_server.agent_settings import config_options
from room_server.file_store import ApiError
from room_server.google_desktop import GoogleDesktop
from room_server.message_parts import link_target, parse_message
from room_server.native_projects import codex_project, verify_codex


class DesktopAgents(unittest.IsolatedAsyncioTestCase):
    async def test_reuses_existing_google_desktop_workspace_project(self):
        root = Path.cwd().resolve()
        existing = {
            "id": "existing",
            "name": "workspace",
            "isWorkspaceOnly": True,
            "projectResources": {"resources": [{"folderUri": root.as_uri()}]},
        }

        class Desktop(GoogleDesktop):
            async def call(self, route, body):
                if route.endswith("/ListProjects"):
                    return {"projectIds": ["existing"]}
                if route.endswith("/ReadProjects"):
                    return {"projects": [existing]}
                if route.endswith("/ReadProject"):
                    return {"project": existing}
                raise AssertionError(route)

        project = await Desktop().ensure_project("roundtable", root, "main")
        self.assertEqual(project["id"], "existing")

    def test_markdown_blocks_and_coordinates(self):
        body = "# 标题\r\n\r\n- [x] @sol 和 \x60@astra\x60\r\n\r\n> @sol\r\n\r\n| A | B |\r\n|---|---|\r\n| 1 | 2 |\r\n\r\n~~~diff\r\n-a\r\n+b\r\n~~~"
        msg = {"body": body, "roomId": "r", "id": "msg", "state": "done", "attachmentIds": ["f"]}
        result = parse_message(msg, {"sol", "astra"}, {})
        self.assertEqual(
            [b["kind"] for b in result["items"]], ["heading", "list", "quote", "table", "diff"]
        )

        def walk(block):
            yield block
            for ch in block.get("children", []):
                yield from walk(ch)

        tags = [n for b in result["items"] for n in walk(b) if n["kind"] == "mention"]
        self.assertEqual([x["memberId"] for x in tags], ["sol"])
        self.assertTrue(result["items"][1]["children"][0]["checked"])
        for b in result["items"]:
            self.assertTrue(body[b["start"] : b["end"]].strip())
        self.assertEqual(
            parse_message(msg, {"sol", "astra"}, {"offset": "2", "limit": "1"})["nextOffset"], 3
        )
        self.assertNotEqual(
            result["etag"], parse_message({**msg, "body": body + "!"}, {"sol", "astra"}, {})["etag"]
        )

    def test_passive_links(self):
        for bad in (
            "javascript:alert(1)",
            "file:///C:/docs",
            "%2e%2e/secret",
            "//host/path",
            "https://user:pw@example.org",
            "/%2fexample.org",
        ):
            self.assertIsNone(link_target(bad))
        self.assertEqual(link_target("src/main.py")["type"], "relative")
        self.assertEqual(link_target("https://example.org")["type"], "web")

    async def test_exact_desktop_alias_beats_same_name_and_duplicate(self):
        root = Path.cwd().resolve()
        rows = [
            {"id": k, "name": "repo", "roots": [{"path": str(v)}]}
            for k, v in (("sibling", root.parent), ("old", root), ("real", root))
        ]

        class Peer:
            async def request(self, method, body):
                if method == "project/list":
                    return {"data": rows}
                if method == "project/read":
                    return {"project": next(r for r in rows if r["id"] == body["projectId"])}
                raise AssertionError(method)

        p = SimpleNamespace(path=str(root), name="repo")
        with patch(
            "room_server.native_projects.desktop_project",
            return_value={"nativeProjectId": "real", "desktopProjectId": "ui"},
        ):
            self.assertEqual((await codex_project(Peer(), p, "old"))["id"], "real")
        with (
            patch("room_server.native_projects.desktop_project", return_value=None),
            self.assertRaises(ApiError),
        ):
            await codex_project(Peer(), p, None)

    @unittest.skipUnless(os.name == "posix", "Requires case-sensitive paths")
    async def test_codex_creates_two_projects_for_case_distinct_roots(self):
        class Peer:
            def __init__(self):
                self.rows = {}

            async def request(self, method, payload):
                if method == "project/list":
                    return {"data": list(self.rows.values())}
                if method == "project/create":
                    key = payload["idempotencyKey"]
                    project = self.rows.setdefault(
                        key, {"id": key, "name": payload["name"], "roots": payload["roots"]}
                    )
                    return {"project": project}
                if method == "project/read":
                    return {"project": self.rows[payload["projectId"]]}
                raise AssertionError(method)

        peer = Peer()
        with (
            tempfile.TemporaryDirectory() as temp,
            patch("room_server.native_projects.desktop_project", return_value=None),
        ):
            roots = [Path(temp).resolve() / name for name in ("Project", "project")]
            projects = []
            for root in roots:
                root.mkdir()
                project = SimpleNamespace(path=str(root), name=root.name)
                projects.append(await codex_project(peer, project, None))
            self.assertNotEqual(projects[0]["id"], projects[1]["id"])
            self.assertEqual([p["roots"] for p in projects], [[str(root)] for root in roots])

    async def test_empty_native_thread_is_reserved_until_first_message(self):
        class Peer:
            async def request(self, method, body):
                if method == "thread/read":
                    return {"thread": {"projectId": "p"}}
                return {"data": []}

        self.assertEqual(await verify_codex(Peer(), "s", "p"), "afterFirstMessage")

    def test_google_capabilities_are_model_scoped(self):
        option = SimpleNamespace(
            id="thought_level", current_value="low", options=[SimpleNamespace(value="low")]
        )
        options = config_options([option])
        self.assertEqual(options["reasoningEfforts"], ["low"])
        self.assertEqual(options["defaultReasoningEffort"], "low")
        self.assertEqual(options["agyModes"], [])
        self.assertIsNone(options["defaultAgyMode"])
