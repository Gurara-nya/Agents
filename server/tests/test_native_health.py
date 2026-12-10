import asyncio
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from room_server.http_api import create_default_server


class NativeHealth(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        self.host = create_default_server(root / "host.sqlite3", native_projects=False)
        self.addCleanup(self.host.db.close)
        self.addAsyncCleanup(self.host.stop)
        self.host.db.upsert_project(project_id="p", name="project", path=str(root))
        self.native = self.host.f.native
        self.native.enabled = True
        self.host.db.create_room(room_id="r", project_id="p", name="room", member_ids=["sol"])
        self.s = self.host.s
        self.effects = self.host.effects

    def job(self):
        return self.s.sql.execute(
            "SELECT * FROM effects WHERE kind='native_schedule' AND room='r'"
        ).fetchone()

    def seed_legacy_failure(self, code, error):
        with self.s.transaction():
            self.s.sql.execute(
                "UPDATE effects SET state='failed',attempts=3,last_error='原生项目尚未就绪' WHERE kind='native_schedule'"
            )
            for vendor in ("openai", "google"):
                self.s.save(
                    "nativeProject",
                    "p",
                    vendor,
                    {"projectId": "p", "vendor": vendor, "status": "ready"},
                )
            for member in ("sol", "scribe"):
                self.native.record("r", member, status="error", code=code, error=error)

    async def test_old_account_visibility_failure_waits_for_user_then_room_start_clears_it(
        self,
    ):
        self.seed_legacy_failure("native_project_mismatch", "Codex 项目未列出有历史的会话")
        with patch.object(self.native, "start_room", new_callable=AsyncMock) as prepare:
            self.effects.native_pending("r", startup=True)
            self.effects.native_pending("r", startup=True)
            self.assertEqual(self.job()["state"], "blocked")
            health = self.effects.status()
            self.assertEqual((health["status"], health["degraded"]), ("ok", []))
            self.assertEqual(health["roomIssues"][0]["roomId"], "r")
            items = self.host.collaboration_api.insights.attention("r")["items"]
            self.assertTrue(any(i["kind"] == "blocker" and "账号" in i["title"] for i in items))
            prepare.assert_not_awaited()
            prepare.return_value = {
                "roomId": "r",
                "status": "ready",
                "members": [],
                "projects": [],
            }
            response = await self.host.desktop_api.dispatch(
                SimpleNamespace(method="POST"),
                ["rooms", "r", "start"],
                {"openCodex": False},
            )
            self.assertEqual(json.loads(response.body)["status"], "ready")
            self.assertEqual(self.job()["state"], "done")
            self.assertFalse(self.effects.status()["roomIssues"])
            self.assertFalse(self.host.collaboration_api.insights.attention("r")["items"])

    async def test_missing_workspace_blocks_once_but_mixed_runtime_fault_retries(self):
        for code, expected in (
            ("workspace_unavailable", "blocked"),
            ("native_unavailable", "queued"),
        ):
            with self.subTest(code=code):
                with self.s.transaction():
                    self.s.sql.execute(
                        "UPDATE effects SET state='queued',attempts=0,last_error=NULL WHERE kind='native_schedule'"
                    )
                    job = self.job()
                    self.s.sql.execute(
                        "UPDATE effects SET state='running',attempts=1 WHERE kind='native_schedule'"
                    )
                result = {
                    "roomId": "r",
                    "status": "partial",
                    "members": [{"memberId": "sol", "status": "error", "code": code}],
                    "projects": [
                        {
                            "vendor": "openai",
                            "status": "error",
                            "code": "workspace_unavailable",
                        }
                    ],
                }
                with patch.object(self.native, "start_room", AsyncMock(return_value=result)):
                    await self.effects.execute(("native_schedule", "r", "roster"), [job])
                self.assertEqual(self.job()["state"], expected)
                if expected == "blocked":
                    self.assertIn("目录", self.job()["last_error"])
                else:
                    self.assertEqual(self.effects.status()["status"], "degraded")
                    self.assertIn("native_unavailable", self.job()["last_error"])

    async def test_other_legacy_project_mismatch_still_requires_verification(self):
        self.seed_legacy_failure("native_project_mismatch", "此 Codex 会话已属于其他桌面项目")
        self.effects.native_pending("r", startup=True)
        self.assertEqual(self.job()["state"], "queued")

    async def test_disconnected_room_start_still_clears_resolved_blocker(self):
        self.seed_legacy_failure("workspace_unavailable", "成员工作目录不可用")
        self.effects.native_pending("r", startup=True)
        started, release = asyncio.Event(), asyncio.Event()

        async def restored(room):
            started.set()
            await release.wait()
            return {"roomId": room, "status": "ready", "members": [], "projects": []}

        with patch.object(self.native, "start_room", restored):
            request = asyncio.create_task(
                self.host.desktop_api.dispatch(
                    SimpleNamespace(method="POST"),
                    ["rooms", "r", "start"],
                    {"openCodex": False},
                )
            )
            await started.wait()
            request.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await request
            release.set()
            await self.native.jobs["r"]
            self.assertEqual(self.job()["state"], "done")

    async def test_restart_preserves_queued_backoff(self):
        with self.s.transaction():
            self.s.sql.execute("""UPDATE effects SET attempts=2,due_at=4000000000,last_error='native_unavailable'
                WHERE kind='native_schedule'""")
        self.effects.native_pending("r", startup=True)
        self.assertEqual((self.job()["attempts"], self.job()["due_at"]), (2, 4000000000))

    async def test_known_room_blocker_becoming_a_runtime_fault_retries_durably(self):
        self.seed_legacy_failure("workspace_unavailable", "成员工作目录不可用")
        self.effects.native_pending("r", startup=True)
        result = {
            "roomId": "r",
            "status": "partial",
            "members": [{"memberId": "sol", "status": "error", "code": "native_unavailable"}],
            "projects": [],
        }
        with patch.object(self.native, "start_room", AsyncMock(return_value=result)):
            await self.native.schedule("r")
        self.assertEqual((self.job()["state"], self.job()["attempts"]), ("queued", 1))
        self.assertEqual(self.effects.status()["status"], "degraded")
        self.assertEqual(self.effects.status()["roomIssues"], [])

    async def test_manual_only_room_starts_without_desktop_providers_or_scribe(self):
        with self.s.transaction():
            self.s.profiles.create({"id": "human", "vendor": "manual", "name": "Human"})
        self.host.db.create_room(room_id="manual", project_id="p", name="manual", member_ids=["human"])
        with patch.object(
            self.native, "ensure", AsyncMock(side_effect=AssertionError("unexpected desktop provider"))
        ) as ensure:
            result = await self.native.start_room("manual")
        self.assertEqual(result["status"], "ready")
        self.assertEqual(result["projects"], [])
        self.assertEqual([member["memberId"] for member in result["members"]], ["human"])
        ensure.assert_not_awaited()

    async def test_selected_codex_seat_retains_its_scribe_and_reports_provider_failure(self):
        with patch.object(self.native, "ensure", AsyncMock(side_effect=OSError("unavailable"))) as ensure:
            result = await self.native.start_room("r")
        self.assertEqual(result["status"], "partial")
        self.assertEqual([p["vendor"] for p in result["projects"]], ["openai"])
        self.assertEqual({m["memberId"] for m in result["members"]}, {"sol", "scribe"})
        self.assertTrue(all(c.args[1] == "openai" for c in ensure.await_args_list))

    async def test_hook_recovers_only_after_same_handler_succeeds_and_index_is_listed_once(self):
        from room_server.hooks import HookContext, HookEvent

        handler = AsyncMock(side_effect=[ValueError("do not publish"), None])
        self.host.hooks.on(HookEvent.ARTIFACT_PINNED, handler)
        ctx = HookContext(HookEvent.ARTIFACT_PINNED)
        await self.host.hooks.emit(ctx)
        await self.host.hooks.emit(HookContext(HookEvent.GIT_UPDATED))
        self.host.search.last_error = "indexing unavailable"
        health = self.effects.status()
        self.assertEqual(
            sorted(v["component"] for v in health["degraded"]), ["hook:artifact.pinned", "search_index"]
        )
        self.assertNotIn("do not publish", str(health))
        await self.host.hooks.emit(ctx)
        with self.s.transaction():
            self.effects.enqueue("search_index", "", "dirty", {})
            self.s.sql.execute(
                "UPDATE effects SET state='failed', attempts=3,last_error='indexing unavailable' WHERE kind='search_index'"
            )
        self.assertEqual([v["component"] for v in self.effects.status()["degraded"]], ["search_index"])
        self.assertEqual(self.host.hooks.failures, 1)
        self.assertEqual(self.effects.status()["hookFailures"], 0)
        with self.s.transaction():
            self.s.sql.execute("UPDATE effects SET state='done', last_error=NULL WHERE kind='search_index'")
        self.host.search.last_error = None
        self.assertEqual(self.effects.status()["status"], "ok")

    async def test_existing_warm_action_clears_blocker_without_preparing_warmed_seat_twice(self):
        self.seed_legacy_failure("workspace_unavailable", "成员工作目录不可用")
        self.effects.native_pending("r", startup=True)
        self.assertIn("提前启动成员（第一次回复更快）", self.job()["last_error"])

        begun = asyncio.Event()
        release = asyncio.Event()

        async def warm_seat(room, mid):
            begun.set()
            await release.wait()
            self.native.record(room, mid, status="ready", code=None, error=None)
            return SimpleNamespace(sid="session", reused=False)

        async def prepare(room, mid):
            self.assertEqual(mid, "scribe", "a cold warm already checked the selected Codex seat")
            return self.native.record(room, mid, status="ready", code=None, error=None)

        with (
            patch.object(self.host.f, "ensure", AsyncMock(side_effect=warm_seat)) as started,
            patch.object(self.native, "prepare_member", AsyncMock(side_effect=prepare)) as remaining,
            patch.object(self.native, "ensure", AsyncMock(return_value={"status": "ready"})),
        ):

            async def click():
                return await self.host.route("POST", ["rooms", "r", "warm"], {}, {}, "fixture")

            first = asyncio.create_task(click())
            await begun.wait()
            second = asyncio.create_task(click())
            await asyncio.sleep(0)
            release.set()
            result, result2 = await asyncio.gather(first, second)
            self.assertEqual(result2, result)
            self.assertEqual(result["items"][0]["state"], "ready")
            self.assertEqual(self.job()["state"], "done")
            self.assertFalse(self.host.collaboration_api.insights.attention("r")["items"])
            await click()
            self.assertEqual(remaining.await_count, 1)
            self.assertEqual(started.await_count, 2)
