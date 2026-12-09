"""Orchestrator acceptance at the device, native, MCP, SQLite and Git boundaries."""

import json
import sqlite3
from datetime import datetime, timezone
from pathlib import Path
from unittest import IsolatedAsyncioTestCase, TestCase

if __package__:
    from . import test_collaboration_platform as fixtures
else:
    import test_collaboration_platform as fixtures
from room_server.models import utc_now_iso
from room_server.native import Codex
from room_server.orchestrator import plan as plans
from room_server.orchestrator.conductor import TOOLS, hashed
from room_server.orchestrator.migration import PROFILE, install
from room_server.worktrees import git


def example(*owners, access="read-only"):
    return {
        "version": 1,
        "source": "fixture",
        "goal": "Regression",
        "deliverables": [],
        "doneWhen": [],
        "roles": [],
        "cycle": None,
        "tasks": [
            {
                "id": "task" + str(n),
                "title": "Task " + str(n),
                "owner": owner,
                "kind": "read",
                "dependsOn": [],
                "access": access,
                "workspace": None,
                "worktree": "inherit",
                "acceptanceCheckId": None,
                "computerUse": False,
                "inCycle": False,
                "instruction": "Read and report",
                "addedBy": "user",
            }
            for n, owner in enumerate(owners)
        ],
        "channels": [],
        "reports": [],
        "checkpoints": [],
        "supervision": {"stallMinutes": 20, "followUpMinutes": 15, "maxNudges": 2},
        "budget": {"maxTurns": 40, "maxMinutes": 300, "maxParallel": 3},
        "worktreeMode": "auto",
        "readOnlyObserve": False,
        "proposedCheckCommands": [],
        "templateId": None,
        "locks": [],
        "assumptions": [],
        "questions": [],
    }


class Migration(TestCase):
    def test_ordinary_name_collision_preserves_identity(self):
        with sqlite3.connect(":memory:") as db:
            db.execute(PROFILE)
            db.execute(
                "INSERT INTO member_profiles(id,name,vendor,model) VALUES('orchestrator','Legacy','google','legacy')"
            )
            db.execute("CREATE TABLE board_items(id TEXT PRIMARY KEY)")
            install(db)
            install(db)
            self.assertEqual(
                db.execute(
                    "SELECT name,builtin,aliases FROM member_profiles WHERE id='orchestrator'"
                ).fetchone(),
                ("Legacy", 0, "[]"),
            )
            self.assertEqual(
                db.execute("SELECT id FROM member_profiles WHERE builtin").fetchone()[0], "@orchestrator"
            )


class Orchestration(IsolatedAsyncioTestCase):
    call = fixtures.Platform.call

    async def asyncSetUp(self):
        await fixtures.Platform.asyncSetUp(self)
        self.host.settings.patch({"orchestrator":{"maxActiveRunsPerRoom":3}},self.host.settings.get()["etag"])
        self.e = self.host.orchestrator.e
        self.e.conductor.schedule = lambda *a: None

    async def create(self, mid="new", **options):
        result = await self.call(
            "POST",
            "rooms/r/messages",
            {
                "clientMessageId": mid,
                "mode": "orchestrate",
                "recipients": [],
                "body": "read the project",
                "orchestrate": options,
            },
            code=202,
        )
        self.assertEqual(result["message"]["id"], mid)
        self.assertEqual(result["message"]["roomId"], result["run"]["roomId"])
        return self.e.get("r", result["run"]["id"])

    async def draft(self, mid="new", plan=None, **options):
        r = await self.create(mid, **options)
        with self.s.transaction():
            self.e.adopt(r, plan or example("sol"), "conductor", "fixture")
            self.e.save(r)
        return r

    async def running(self, mid="new", plan=None, **opts):
        r = await self.draft(mid, plan, **opts)
        return await self.call("POST", f"rooms/r/runs/{r['id']}/confirm", {}, tag=r["planEtag"])

    def assign(self, r, task="task0"):
        with self.s.transaction():
            out = self.e.assign(r, task)
            self.e.save(r)
            return out

    async def test_message_receipts_cursor_snapshot_and_state_tags(self):
        r = await self.draft()
        again = await self.create()
        self.assertEqual(again["id"], r["id"])
        await self.create("second")
        path = "rooms/r/runs/" + r["id"]
        await self.call(
            "POST",
            "rooms/r/messages",
            {"mode": "orchestrate", "clientMessageId": "amb", "body": "@指挥者"},
            code=409,
        )
        # Legacy databases may already exceed the newly enforced creation limit.
        with self.s.transaction():
            for n in range(10):
                self.e.new("r","n"+str(n),"legacy",{})
        snap = await self.call("GET", "rooms/r?shape=v2")
        self.assertEqual(len(snap["activeRuns"]), 10)
        self.assertNotIn("tasks", snap["activeRuns"][0])
        next_page = await self.call("GET", "rooms/r/runs?before=" + snap["runsNextBefore"])
        self.assertEqual(len(next_page["runs"]), 2)
        self.assertNotIn("activeRuns", await self.call("GET", "rooms/r"))
        await self.call("POST", path + "/confirm", {}, code=428)
        await self.call("PATCH", path + "/plan", {"ops": []}, tag='"plan-0"', code=412)
        attention = await self.call("GET", "attention")
        pending = next(i for i in attention["items"] if i.get("runId") == r["id"])
        error = await self.call("POST", "rooms/r/attention/" + pending["id"] + "/ack", {}, code=409)
        self.assertEqual(error["code"], "blocking_attention_item")
        plan = await self.call(
            "PATCH",
            path + "/plan",
            {"ops": [{"op": "set", "path": "goal", "value": "updated"}]},
            tag=r["planEtag"],
        )
        confirmed = await self.call("POST", path + "/confirm", {}, tag=plan["planEtag"])
        self.assertEqual(confirmed["state"], "running")
        self.assertEqual(confirmed["pendingUserItemCount"], 0)
        events = (await self.call("GET", "events?limit=500"))["events"]
        self.assertTrue(
            any(v["type"] == "run.plan.updated" and v["data"]["planVersion"] == 2 for v in events)
        )

    async def test_double_run_claim_report_release_and_recovery(self):
        first = await self.running("one")
        second = await self.running("two")
        turn = self.assign(first)["turnKey"]
        self.assertTrue(self.assign(second)["waiting"])
        with self.s.transaction():
            self.e.member_tool(
                first,
                first["tasks"][0],
                "task_report",
                {"task": "task0", "status": "done", "summary": "done"},
            )
            self.e.save(first)
        self.assertEqual(first["tasks"][0]["state"], "working")
        self.assertEqual(
            self.s.sql.execute("SELECT count(*) FROM orchestrator_member_locks").fetchone()[0], 1
        )
        with self.s.transaction():
            self.s.sql.execute("UPDATE host_work SET state='uncertain' WHERE reply=?", (turn,))
            self.e.recover()
        recovered = self.e.get("r", first["id"])
        self.assertEqual(recovered["tasks"][0]["state"], "uncertain")
        self.assertEqual(self.s.sql.execute("SELECT count(*) FROM host_work").fetchone()[0], 1)
        with self.s.transaction():
            self.e.action(recovered, "task0", {"action": "retry", "iteration": 1, "attempt": 1})
            self.e.save(recovered)
        self.assertEqual(recovered["tasks"][-1]["attempt"], 2)
        self.assertIn("turnKey", self.assign(self.e.get("r", second["id"])))

    async def test_evidence_and_usage_retention(self):
        p = example("sol")
        p["tasks"][0]["kind"] = "test"
        r = await self.running(plan=p)
        key = self.assign(r)["turnKey"]
        with self.s.transaction():
            self.q.trace.begin(
                "r",
                key,
                "sol",
                "message",
                r["rootMessageId"],
                {"vendor": "openai", "model": "fixture"},
                {"configuredCwd": str(self.repo)},
            )
            self.q.trace.step(
                "r",
                key,
                "usage",
                "tokens",
                "usage",
                "Usage",
                "done",
                attributes={"inputTokens": 8, "outputTokens": 5},
            )
            self.q.trace.finish("r", key, "done")
            self.e.member_tool(
                r,
                r["tasks"][0],
                "task_report",
                {"task": "task0", "status": "done", "summary": "ok", "total": 5, "failures": 0},
            )
            self.e.save(r)
            self.e.completed("r", key, "done")
        self.assertEqual(self.e.get("r", r["id"])["tasks"][0]["report"]["evidenceStatus"], "warning")
        path = "rooms/r/runs/" + r["id"] + "/usage"
        usage = await self.call("GET", path)
        self.assertEqual((usage["totalTokens"], usage["measuredTurns"]), (13, 1))
        self.assertEqual(usage["byTask"][0]["taskId"], "task0")
        global_usage = await self.call("GET", "usage?runId=" + r["id"])
        self.assertEqual(global_usage["byRun"][0]["totalTokens"], 13)
        with self.s.transaction():
            self.s.sql.execute("DELETE FROM process_steps WHERE room='r' AND run=?", (key,))
            self.s.sql.execute("DELETE FROM process_runs WHERE room='r' AND id=?", (key,))
            self.s.sql.execute(
                "INSERT INTO retired_runs VALUES(?,?,?,?)",
                (
                    "r",
                    key,
                    json.dumps(
                        {
                            "memberId": "sol",
                            "model": "fixture",
                            "startedAt": utc_now_iso(),
                            "finishedAt": utc_now_iso(),
                            "usage": {"totalTokens": 13},
                        }
                    ),
                    utc_now_iso(),
                ),
            )
        self.assertEqual((await self.call("GET", path))["totalTokens"], 13)

    async def test_mcp_token_scope_eight_calls_and_stale_member(self):
        r = await self.running()
        turn = self.assign(r)["turnKey"]
        with self.s.transaction():
            self.s.sql.execute(
                "INSERT INTO orchestrator_sessions(run_id,room,token_hash) VALUES(?,?,?)",
                (r["id"], "r", hashed("conductor")),
            )
            self.s.sql.execute(
                "INSERT INTO orchestrator_scopes VALUES(?,?,?,?,?,?)",
                (hashed("worker"), r["id"], "r", "sol", turn, 1),
            )

        async def rpc(token, method, params):
            _, frame = await self.host.mcp.handle_jsonrpc(
                {"jsonrpc": "2.0", "id": 1, "method": method, "params": params},
                authorization="Bearer " + token,
            )
            return frame

        listed = (await rpc("conductor", "tools/list", {}))["result"]["tools"]
        self.assertEqual({v["name"] for v in listed}, {v["name"] for v in TOOLS["conductor"]})
        for token, tool in [("worker", "assign"), ("conductor", "board_upsert_item")]:
            self.assertTrue(
                (await rpc(token, "tools/call", {"name": tool, "arguments": {}}))["result"]["isError"]
            )
        for n in range(9):
            frame = await rpc("conductor", "tools/call", {"name": "note", "arguments": {"text": str(n)}})
            self.assertEqual(frame["result"]["isError"], n == 8)
        with self.s.transaction():
            self.e.completed("r", turn, "failed")
        self.assertIsNone(self.e.conductor.identity("Bearer worker"))

    async def test_git_cumulative_conflict_dirty_and_publish(self):
        git(self.repo, "init")
        git(self.repo, "config", "user.name", "Fixture")
        git(self.repo, "config", "user.email", "fixture@localhost")
        (self.repo / "f").write_text("base")
        git(self.repo, "add", "f")
        git(self.repo, "commit", "-m", "base")
        r = await self.running()
        trees = self.e.trees
        for seat in ("sol", "astra"):
            t = trees.ensure(r, seat)
            path = Path(t["worktreeRoot"])
            (path / "f").write_text(seat)
            dirty = trees.combine(r, member=seat)
            self.assertEqual(dirty["results"][0]["error"], "dirty_worktree")
            git(path, "commit", "-am", seat)
            self.assertTrue(trees.combine(r, member=seat)["results"][0]["ok"])
        result = trees.combine(r, "merge")
        self.assertEqual(sum(v["ok"] for v in result["results"]), 1)
        self.assertEqual(result["results"][-1]["conflicts"], ["f"])
        self.assertIsNone(result["integrationCommit"])
        self.assertEqual((self.repo / "f").read_text(), "base")

    async def test_weekly_observation_grants_alias_and_templates(self):
        features = (await self.call("GET", "capabilities"))["features"]
        self.assertTrue(
            {"orchestrator.v1", "orchestrator.controls", "orchestrator.multiRun", "members.aliases"}
            <= set(features)
        )
        member = await self.call(
            "POST",
            "members",
            {
                "id": "custom",
                "name": "Member",
                "vendor": "openai",
                "model": "fixture",
                "aliases": [" Neon ", "Neon"],
            },
            code=201,
        )
        self.assertEqual(member["aliases"], ["Neon"])
        self.assertNotIn("orchestrator", [v["id"] for v in (await self.call("GET", "members"))["members"]])
        now = datetime(2026, 11, 29, 10, 0, tzinfo=timezone.utc)
        await self.call(
            "POST",
            "automations",
            {
                "roomId": "r",
                "name": "weekly",
                "timezone": "UTC",
                "time": "10:00",
                "weekdays": [7],
                "prompt": "inspect",
                "mode": "orchestrate_observe",
                "recipients": [],
            },
        )
        self.api.automations.tick(now)
        self.api.automations.tick(now)
        rows = self.e.page("r")["runs"]
        self.assertEqual(len(rows), 1)
        self.assertTrue(rows[0]["observeOnly"])
        obs = self.e.get("r", rows[0]["id"])
        with self.assertRaises(plans.PlanError):
            self.e.adopt(obs, example("sol", access="write"), "conductor", "")
        p = example("sol")
        p["proposedCheckCommands"] = [{"id":"git-head","label":"Commit","argv":["git","rev-parse","HEAD"],"workspace":None}]
        r = await self.running("grants", p)
        self.assertFalse(r["approvedCheckGrants"])
        result = await self.e.check("r", r["id"], {"command": "git rev-parse HEAD"})
        self.assertIn("pendingApproval", result)
        pending = self.e.get("r", r["id"])
        approved = await self.call(
            "POST",
            "rooms/r/runs/" + r["id"] + "/answers",
            {"userItemId": result["pendingApproval"], "approve": True},
            tag=pending["etag"],
        )
        self.assertEqual(approved["run"]["approvedCheckGrants"][0]["argv"], ["git", "rev-parse", "HEAD"])
        tpl = await self.call(
            "POST", "orchestrator/templates", {"name": "example", "planSkeleton": p}, code=201
        )
        self.assertEqual((await self.call("GET", "orchestrator/templates"))["templates"][0]["id"], tpl["id"])

    async def test_two_tiers_native_wire_and_distinct_sessions(self):
        r = await self.draft()
        other = await self.draft("other")
        captured = []

        class Peer(Codex):
            async def start(self):
                pass

            async def setup(self, sid, model, writable):
                self.sid = sid or "thread-" + str(len(captured))
                self.model = model
                self.applied = {"accessMode": "read-only"}
                return self.sid

            async def request(self, method, params):
                if method == "turn/start":
                    captured.append(params)
                    self.events.put_nowait(
                        {
                            "method": "turn/completed",
                            "params": {"threadId": self.sid, "turn": {"id": "turn", "status": "completed"}},
                        }
                    )
                    return {"turn": {"id": "turn"}}
                raise AssertionError(method)

            async def close(self):
                pass

        self.host.f.factory = lambda vendor, cwd, url, token: Peer(cwd, url, token)
        for value, tier in [(r, "planning"), (self.e.get("r", r["id"]), "routine"), (other, "planning")]:
            current = self.e.get("r", value["id"])
            current["state"] = "running"
            with self.s.transaction():
                self.e.save(current)
            await self.e.conductor.turn(current, tier, ["fixture"])
        self.assertEqual(captured[0]["threadId"], captured[1]["threadId"])
        self.assertNotEqual(captured[0]["threadId"], captured[2]["threadId"])
        self.assertEqual([c["model"] for c in captured], ["gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.2-astra"])
        self.assertTrue(
            all(
                c["sandboxPolicy"] == {"type": "readOnly", "networkAccess": False}
                and c["approvalPolicy"] == "never"
                for c in captured
            )
        )

    async def test_two_simultaneous_dispatch_transactions(self):
        import asyncio
        import threading

        runs = [await self.running("first"), await self.running("second")]
        barrier = threading.Barrier(2)

        def dispatch(rid):
            barrier.wait(timeout=5)
            with self.s.transaction():
                r = self.e.get("r", rid)
                value = self.e.assign(r, "task0")
                self.e.save(r)
                return value

        results = await asyncio.gather(*(asyncio.to_thread(dispatch, r["id"]) for r in runs))
        self.assertEqual(sum("turnKey" in x for x in results), 1)
        self.assertEqual(sum(x.get("waiting", False) for x in results), 1)
        self.assertEqual(self.s.sql.execute("SELECT count(*) FROM host_work").fetchone()[0], 1)

    async def test_observe_schedule_cannot_attach_to_a_writable_run(self):
        existing = await self.running()
        now = datetime(2026, 11, 29, 10, 0, tzinfo=timezone.utc)
        await self.call(
            "POST",
            "automations",
            {
                "roomId": "r",
                "name": "weekly",
                "timezone": "UTC",
                "time": "10:00",
                "weekdays": [7],
                "prompt": "@指挥者 inspect",
                "mode": "orchestrate_observe",
                "recipients": [],
            },
        )
        self.api.automations.tick(now)
        runs = self.e.page("r")["runs"]
        self.assertEqual(len(runs), 2)
        self.assertTrue(next(r for r in runs if r["id"] != existing["id"])["observeOnly"])
