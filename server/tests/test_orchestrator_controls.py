"""Run controls, replays, Git publication and provider fallback on Windows."""

import sys
from pathlib import Path
from unittest import IsolatedAsyncioTestCase

if __package__:
    from . import test_collaboration_platform as fixtures
    from .test_orchestrator import example
else:
    import test_collaboration_platform as fixtures
    from test_orchestrator import example

from room_server.file_store import ApiError
from room_server.worktrees import git


class Controls(IsolatedAsyncioTestCase):
    call = fixtures.Platform.call

    async def asyncSetUp(self):
        await fixtures.Platform.asyncSetUp(self)
        self.host.settings.patch({"orchestrator":{"maxActiveRunsPerRoom":2}},self.host.settings.get()["etag"])
        self.e = self.host.orchestrator.e
        self.e.conductor.schedule = lambda *args: None

    def run_plan(self, p, **options):
        e = self.e
        msg = e.send(
            "r",
            {"mode": "orchestrate", "clientMessageId": "round", "body": "inspect", "orchestrate": options},
        )
        r = e.get("r", msg["run"]["id"])
        with self.s.transaction():
            e.adopt(r, p, "conductor", "test")
            if r["state"] == "draft":
                e.confirm(r, {})
            e.save(r)
        return r

    def initialize_git(self):
        git(self.repo, "init")
        git(self.repo, "config", "user.name", "Fixture")
        git(self.repo, "config", "user.email", "fixture@localhost")
        (self.repo / "base").write_text("base")
        git(self.repo, "add", "base")
        git(self.repo, "commit", "-m", "base")

    async def test_merge_pinned_review_publish_and_abandon(self):
        self.initialize_git()
        r = self.run_plan(example("sol"))
        old = git(self.repo, "rev-parse", "HEAD")
        for member in ("sol", "astra"):
            p = Path(self.e.trees.ensure(r, member)["worktreeRoot"])
            (p / member).write_text(member)
            git(p, "add", member)
            git(p, "commit", "-m", member)
        url = "rooms/r/runs/" + r["id"] + "/worktrees/merge"
        preview = await self.call("POST", url, {"action": "preview"}, tag=r["etag"])
        merge = await self.call("POST", url, {"action": "merge"}, tag=preview["run"]["etag"])
        self.assertTrue(all(item["ok"] for item in merge["results"]))
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), old)
        where = self.e.trees.checkout(r, "test", merge["integrationCommit"])
        self.assertEqual((where / "astra").read_text(), "astra")
        self.assertEqual((where / "sol").read_text(), "sol")
        published = await self.call(
            "POST", url, {"action": "merge", "target": "workspace"}, tag=merge["run"]["etag"]
        )
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), published["integrationCommit"])
        removed = await self.call(
            "POST", url, {"action": "abandon", "memberId": "sol"}, tag=published["run"]["etag"]
        )
        self.assertEqual(removed["results"][0]["state"], "removed")
        self.assertTrue((where / "sol").exists())

    async def test_limits_timer_escalation_and_late_attempt(self):
        p = example("sol")
        p["tasks"][0]["inCycle"] = True
        p["cycle"] = {"tasks": ["task0"], "maxIterations": 1, "until": [], "onExhausted": "askUser"}
        r = self.run_plan(p)
        url = "rooms/r/runs/" + r["id"]
        with self.s.transaction():
            item = self.e.tool(r, "start_iteration", {"reason": "next"})
            self.e.save(r)
        await self.call(
            "POST", url + "/answers", {"userItemId": item["id"], "extendIterations": 1}, tag=r["etag"]
        )
        r = self.e.get("r", r["id"])
        with self.s.transaction():
            self.e.tool(r, "start_iteration", {"reason": "next"})
            self.e.tool(r, "set_timer", {"minutes": 1, "note": "timer-fired"})
            self.e.save(r)
        self.assertEqual(r["iteration"], 2)
        self.assertEqual(
            (
                await self.call(
                    "POST",
                    url + "/tasks/task0/action",
                    {"action": "skip", "iteration": 1},
                    tag=r["etag"],
                    code=409,
                )
            )["code"],
            "stale_task_attempt",
        )
        with self.s.transaction():
            self.s.sql.execute("UPDATE orchestrator_timers SET due_at=0")
        self.e.tick()
        self.e.tick()
        self.assertEqual(
            self.s.sql.execute(
                "SELECT count(*) FROM orchestrator_wakes WHERE reason='timer-fired'"
            ).fetchone()[0],
            1,
        )
        with self.s.transaction():
            self.e.assign(r, "task0")
            t = r["tasks"][-1]
            t["lastActivityAt"] = "2020-01-01T00:00:00Z"
            t["nudges"] = 2
            self.e.save(r)
        self.e.tick()
        self.assertEqual(self.e.get("r", r["id"])["state"], "waiting_user")

    async def test_discussion_channel_and_memory_habit_decision(self):
        p = example("sol", "astra")
        p["roles"] = [{"member": "sol", "responsibility": "review"}]
        p["channels"] = [
            {"id": "pair", "members": ["sol", "astra"], "rounds": 1, "scope": "total", "purpose": "review"}
        ]
        r = self.run_plan(p)
        with self.s.transaction():
            self.e.assign(r, "task0")
            self.e.assign(r, "task1")
            self.e.save(r)
            for actor, dst in zip(r["tasks"], ["astra", "sol"]):
                self.e.member_tool(r, actor, "send_message", {"to": [dst], "body": "handoff"})
            with self.assertRaises(ApiError):
                self.e.member_tool(r, r["tasks"][0], "send_message", {"to": ["astra"], "body": "over limit"})
            self.assertEqual(r["channels"][0]["usedRounds"], 1)
            self.e.tool(
                r, "open_discussion", {"topic": "verification", "members": ["sol", "astra"], "rounds": 1}
            )
            self.assertEqual(r["discussions"][0]["state"], "active")
            self.e.save(r)
        # Exercise finishing an independent completed run for the habit and memory decisions.
        msg = self.e.send("r", {"mode": "orchestrate", "clientMessageId": "empty", "body": "report"})
        other = self.e.get("r", msg["run"]["id"])
        empty = example()
        empty["roles"] = p["roles"]
        with self.s.transaction():
            self.e.adopt(other, empty, "conductor", "")
            self.e.confirm(other, {})
            self.e.tool(other, "finish", {"summary": "deliverable"})
            self.e.save(other)
        habits = await self.call("GET", "orchestrator/habits/suggestions")
        item = habits["suggestions"][0]
        await self.call(
            "POST", "orchestrator/habits/suggestions/" + item["id"] + "/resolve", {"decision": "accept"}
        )
        self.assertIn("review", (await self.call("GET", "rooms/r/orchestrator/habits"))["markdown"])
        other = self.e.get("r", other["id"])
        saved = await self.call(
            "POST", "rooms/r/runs/" + other["id"] + "/sync-memory", {"mode": "propose"}, tag=other["etag"]
        )
        self.api.history.resolve("r", saved["proposalId"], "approve")
        self.assertEqual(self.e.get("r", other["id"])["memorySyncState"], "synced")

    async def test_observe_readonly_check_and_real_acp_fixture(self):
        self.initialize_git()
        r = self.run_plan(example("sol"), observeOnly=True)
        with self.s.transaction():
            self.e.grant(r, ["git", "rev-parse", "HEAD"], ".")
            self.e.save(r)
        check = await self.e.check("r", r["id"], {"command": "git rev-parse HEAD"})
        self.assertEqual(check["outputExcerpt"], git(self.repo, "rev-parse", "HEAD"))
        with self.assertRaises(ApiError) as err:
            await self.e.check("r", r["id"], {"command": "git status"})
        self.assertEqual(err.exception.code, "readonly_unsupported")
        script = str(Path(__file__).parent / "fixtures" / "generic_acp_fixture.py")
        reg = await self.call(
            "POST",
            "host/acp-profiles",
            {
                "id": "fixture",
                "name": "fixture",
                "executable": sys.executable,
                "args": [script],
                "readOnlyArgs": [script, "--read-only"],
                "models": ["default"],
            },
        )
        await self.call(
            "PATCH",
            "host/acp-profiles/fixture",
            {"enabled": True, "termsAcknowledged": True},
            tag=reg["etag"],
        )
        cfg = self.e.settings("r")
        await self.call(
            "PATCH",
            "rooms/r/orchestrator/settings",
            {"vendor": "acp:fixture", "routineModel": "unsupported", "planningModel": "default"},
            tag=cfg["etag"],
        )
        await self.e.conductor.turn(self.e.get("r", r["id"]), "routine", ["fixture"])
        session = self.s.sql.execute(
            "SELECT * FROM orchestrator_sessions WHERE run_id=?", (r["id"],)
        ).fetchone()
        self.assertEqual((session["active_tier"], session["model"]), ("planning", "default"))
        self.assertIsNone(session["token_hash"])
