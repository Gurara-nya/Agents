"""Paired-device coverage for the structured plan and concurrency contract."""

from unittest import IsolatedAsyncioTestCase
from unittest.mock import AsyncMock, patch

if __package__:
    from . import test_collaboration_platform as fixtures
    from .test_orchestrator import example
else:
    import test_collaboration_platform as fixtures
    from test_orchestrator import example


class Checks(IsolatedAsyncioTestCase):
    call = fixtures.Platform.call

    async def asyncSetUp(self):
        await fixtures.Platform.asyncSetUp(self)
        self.e = self.host.orchestrator.e
        self.e.conductor.schedule = lambda *args: None

    async def create(self, mid="a", **options):
        res = await self.call(
            "POST",
            "rooms/r/messages",
            {"mode": "orchestrate", "clientMessageId": mid, "body": "inspect", "orchestrate": options},
            code=202,
        )
        return self.e.get("r", res["run"]["id"])

    async def draft(self):
        r = await self.create()
        p = example("sol")
        p["proposedCheckCommands"] = [
            {"id": "test", "label": "测试", "argv": ["tool", "带 空格"], "workspace": None},
            {"id": "shell", "label": "compound", "argv": ["echo", "a", "&&", "b"], "workspace": None},
        ]
        p["tasks"][0]["acceptanceCheckId"] = "test"
        with self.s.transaction():
            self.e.adopt(r, p, "conductor", "compile")
            self.e.save(r)
        return r

    async def test_confirm_and_execute_exact_args(self):
        caps = await self.call("GET", "capabilities")
        self.assertTrue({"orchestrator.checkIds", "members.agentPage"} <= set(caps["features"]))
        r = await self.draft()
        self.assertEqual(r["estimate"], {"turnsMin": 1, "turnsMax": 2})
        self.assertEqual([c["grantable"] for c in r["checkCandidates"]], [True, False])
        path = "rooms/r/runs/" + r["id"] + "/confirm"
        for ids in (["test", "shell"], ["missing"]):
            err = await self.call("POST", path, {"checkIds": ids}, tag=r["planEtag"], code=400)
            self.assertEqual(err["code"], "invalid_request")
            self.assertFalse(self.e.get("r", r["id"])["approvedCheckGrants"])
        out = await self.call("POST", path, {"checkIds": ["test"]}, tag=r["planEtag"])
        self.assertTrue(out["checkCandidates"][0]["granted"])
        gate = AsyncMock(return_value=(0, "passed"))
        with patch.object(self.host.work_items, "run_gate", gate):
            check = await self.e.check("r", r["id"], {"command": ["tool", "带 空格"]})
        gate.assert_awaited_once_with(["tool", "带 空格"], str(self.repo))
        self.assertTrue(check["preApproved"])

    async def test_deny_rule_rechecked_and_no_default_grant(self):
        r = await self.draft()
        rules = self.q.rules.get("r", "orchestrator")
        self.q.rules.put(
            "r",
            "orchestrator",
            [{"match": "commandPrefix", "prefix": ["tool"], "decision": "deny"}],
            rules["etag"],
        )
        path = "rooms/r/runs/" + r["id"] + "/confirm"
        await self.call("POST", path, {"checkIds": ["test"]}, tag=r["planEtag"], code=400)
        out = await self.call("POST", path, {}, tag=r["planEtag"])
        self.assertFalse(out["approvedCheckGrants"])
        self.assertFalse(out["checkCandidates"][0]["grantable"])

    async def test_limit_rollback_route_and_compilation_cancel(self):
        r = await self.create()
        self.assertIsNone(r["estimate"])
        for state in ("compiling", "draft", "running", "waiting_user", "paused"):
            with self.s.transaction():
                r["state"] = state
                self.e.save(r)
            res = await self.call(
                "POST",
                "rooms/r/messages",
                {"mode": "orchestrate", "clientMessageId": "limited", "body": "new"},
                code=409,
            )
            self.assertEqual(res["code"], "run_limit")
            self.assertEqual(res["details"]["limit"], 1)
            self.assertEqual(res["details"]["activeRuns"][0]["id"], r["id"])
        self.assertFalse(self.s.sql.execute("SELECT 1 FROM host_messages WHERE id='limited'").fetchone())
        res = await self.call(
            "POST",
            "rooms/r/messages",
            {"mode": "orchestrate", "clientMessageId": "follow", "body": "@指挥者 继续"},
            code=202,
        )
        self.assertEqual(res["run"]["id"], r["id"])
        with self.s.transaction():
            r["state"] = "compiling"
            self.e.save(r)
        out = await self.call("POST", "rooms/r/runs/" + r["id"] + "/stop", {}, tag=r["etag"])
        self.assertEqual(out["state"], "draft")
        self.assertIn("取消", out["userItems"][-1]["question"])

    async def test_compile_failure_and_settings_scope(self):
        r = await self.create()
        with (
            patch("asyncio.sleep", AsyncMock()),
            patch.object(
                self.e.conductor, "turn", AsyncMock(side_effect=RuntimeError("fixture unavailable"))
            ),
        ):
            await self.e.conductor.loop("r", r["id"])
        out = self.e.get("r", r["id"])
        self.assertEqual(out["state"], "draft")
        self.assertIn("fixture unavailable", out["userItems"][-1]["question"])
        path = "rooms/r/orchestrator/settings"
        cfg = await self.call("GET", path)
        await self.call("PATCH", path, {"maxActiveRunsPerRoom": 2}, tag=cfg["etag"], code=400)

    async def test_alias_conflicts_on_create_and_update(self):
        p = await self.call("GET", "members/sol")
        await self.call("PATCH", "members/sol", {"aliases": ["My Sol"]}, tag=p["etag"])
        for alias in (" MYSol ", "a s T r A"):
            err = await self.call(
                "POST",
                "members",
                {"name": "New", "vendor": "openai", "model": "x", "aliases": [alias]},
                code=409,
            )
            self.assertEqual(err["code"], "alias_conflict")
        p = await self.call("GET", "members/carbon")
        err = await self.call("PATCH", "members/carbon", {"aliases": [" my   SOL "]}, tag=p["etag"], code=409)
        self.assertEqual(err["details"]["memberId"], "sol")

    async def test_legacy_plan_reads_and_explicit_old_confirmation(self):
        import json

        r = await self.draft()
        raw = self.s.sql.execute("SELECT payload FROM orchestrator_runs WHERE id=?", (r["id"],)).fetchone()[0]
        old = json.loads(raw)
        del old["checkCandidates"], old["estimate"]
        old["plan"]["proposedCheckCommands"] = ["git rev-parse HEAD"]
        task = old["plan"]["tasks"][0]
        task.pop("acceptanceCheckId")
        task["acceptanceCommand"] = "git rev-parse HEAD"
        with self.s.transaction():
            self.s.sql.execute(
                "UPDATE orchestrator_runs SET payload=? WHERE id=?", (json.dumps(old), r["id"])
            )
        path = "rooms/r/runs/" + r["id"]
        detail = await self.call("GET", path)
        self.assertEqual(detail["plan"]["tasks"][0]["acceptanceCheckId"], detail["checkCandidates"][0]["id"])
        self.assertEqual(detail["checkCandidates"][0]["argv"], ["git", "rev-parse", "HEAD"])
        self.assertFalse(detail["checkCandidates"][0]["granted"])
        out = await self.call(
            "POST",
            path + "/confirm",
            {"approvedCheckGrants": [{"argv": ["git", "rev-parse", "HEAD"]}]},
            tag=detail["etag"],
        )
        self.assertTrue(out["checkCandidates"][0]["granted"])

    async def test_cap_and_current_policy(self):
        cfg = await self.call("GET", "host/settings")
        for limit in [0, 4, True]:
            await self.call(
                "PATCH",
                "host/settings",
                {"orchestrator": {"maxActiveRunsPerRoom": limit}},
                tag=cfg["etag"],
                code=400,
            )
        await self.call(
            "PATCH", "host/settings", {"orchestrator": {"maxActiveRunsPerRoom": 2}}, tag=cfg["etag"]
        )
        await self.create("one")
        await self.create("two")
        err = await self.call(
            "POST",
            "rooms/r/messages",
            {"mode": "orchestrate", "clientMessageId": "three", "body": "third"},
            code=409,
        )
        self.assertEqual(err["details"]["limit"], 2)
        self.assertEqual(len(err["details"]["activeRuns"]), 2)
