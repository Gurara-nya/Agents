"""Native-protocol fixtures traversing the real HTTP, scheduling, and authenticated MCP paths."""

import asyncio
import json
from types import SimpleNamespace
from unittest import IsolatedAsyncioTestCase

if __package__:
    from . import test_collaboration_platform as fixtures
    from .test_orchestrator import example
else:
    import test_collaboration_platform as fixtures
    from test_orchestrator import example


class Runtime(IsolatedAsyncioTestCase):
    call = fixtures.Platform.call
    asyncSetUp = fixtures.Platform.asyncSetUp

    async def test_complete_run_from_paired_message_to_verified_delivery(self):
        outer = self
        observed = []
        done = asyncio.Event()

        class Peer:
            def __init__(self, vendor, cwd, url, token):
                self.proc = SimpleNamespace(pid=100, returncode=None)
                self.token = token
                self.cwd = cwd

            async def start(self):
                pass

            async def setup(self, sid, model, writable):
                self.model = model
                self.sid = sid or "thread-" + self.token[:12]
                self.applied = {"accessMode": "workspace-write" if writable else "read-only"}
                return self.sid

            async def rpc(self, name, args):
                _, reply = await outer.host.mcp.handle_jsonrpc(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "tools/call",
                        "params": {"name": name, "arguments": args},
                    },
                    authorization="Bearer " + self.token,
                )
                value = reply["result"]
                outer.assertFalse(value["isError"], value)
                return value["structuredContent"]

            async def run(self, text, update, approve):
                observed.append((self.model, self.cwd))
                await update("started", "native-turn")
                if self.roundtable_tools[0]["name"] == "task_report":
                    await self.rpc(
                        "task_report", {"task": "task0", "status": "done", "summary": "Read complete"}
                    )
                    return "Read complete"
                state = outer.host.orchestrator.e.page("r")["runs"][0]
                if state["state"] == "compiling":
                    return json.dumps(example("sol"))
                if not state["totalTaskCount"]:
                    return ""
                r = outer.host.orchestrator.e.get("r", state["id"])
                if r["tasks"][0]["state"] == "planned":
                    await self.rpc("assign", {"task": "task0"})
                elif r["tasks"][0]["state"] == "done":
                    await self.rpc("finish", {"summary": "Verified"})
                    done.set()
                return ""

            async def close(self):
                self.proc.returncode = 0

        self.host.f.factory = Peer
        self.q.recovering = False
        value = await self.call(
            "POST",
            "rooms/r/messages",
            {
                "mode": "orchestrate",
                "clientMessageId": "full",
                "body": "read",
                "orchestrate": {"autoStart": True},
            },
            code=202,
        )
        await asyncio.wait_for(done.wait(), 18)
        r = await self.call("GET", "rooms/r/runs/" + value["run"]["id"])
        self.assertEqual(r["state"], "done")
        self.assertEqual(r["tasks"][0]["report"]["evidenceStatus"], "verified")
        self.assertEqual(
            self.s.sql.execute("SELECT count(*) FROM orchestrator_member_locks").fetchone()[0], 0
        )
        self.assertEqual(self.s.sql.execute("SELECT count(*) FROM orchestrator_scopes").fetchone()[0], 0)
        self.assertIsNone(self.s.binding("r", "sol"))
        board = await self.call("GET", "rooms/r/board")
        self.assertEqual(board["items"][0]["runId"], r["id"])
        self.assertGreaterEqual(r["usage"]["conductorTurns"], 2)

    async def test_wire_settings_lock_habits_discussion_and_desktop(self):
        e = self.host.orchestrator.e
        e.conductor.schedule = lambda *a: None
        host = await self.call("GET", "host/settings")
        host = await self.call(
            "PATCH", "host/settings", {"orchestrator": {"defaultMaxIterations": 4}}, tag=host["etag"]
        )
        p = "rooms/r/orchestrator/settings"
        room = await self.call("GET", p)
        self.assertEqual(room["effective"]["defaultMaxIterations"], 4)
        room = await self.call("PATCH", p, {"defaultMaxIterations": 2}, tag=room["etag"])
        room = await self.call("PATCH", p, {"defaultMaxIterations": None}, tag=room["etag"])
        self.assertEqual(room["effective"]["defaultMaxIterations"], 4)
        habit = await self.call("GET", "orchestrator/habits")
        await self.call("PUT", "orchestrator/habits", {"markdown": "review first"}, tag=habit["etag"])
        msg = e.send("r", {"mode": "orchestrate", "clientMessageId": "desktop", "body": "desktop"})
        r = e.get("r", msg["run"]["id"])
        plan = example("sol", "astra")
        for task in plan["tasks"]:
            task["computerUse"] = True
        plan["locks"] = ["tasks.task0.owner"]
        with self.s.transaction():
            e.adopt(r, plan, "conductor", "")
            e.confirm(r, {})
            e.save(r)
            proposal = e.tool(
                r,
                "update_plan",
                {"ops": [{"op": "set", "path": "tasks.task0.owner", "value": "astra"}], "reason": "swap"},
            )
            self.assertEqual(proposal["kind"], "plan_proposal")
            e.answer(r, {"userItemId": proposal["id"], "approve": False})
            self.assertIn("turnKey", e.assign(r, "task0"))
            self.assertTrue(e.assign(r, "task1")["waiting"])
            e.save(r)
        self.assertEqual(
            self.s.sql.execute("SELECT count(*) FROM orchestrator_desktop_lock").fetchone()[0], 1
        )
