"""Provider downgrade and denial paths use the same scoped conductor credentials."""

from unittest import IsolatedAsyncioTestCase

if __package__:
    from . import test_collaboration_platform as fixtures
    from .test_orchestrator import example
else:
    import test_collaboration_platform as fixtures
    from test_orchestrator import example


class Providers(IsolatedAsyncioTestCase):
    asyncSetUp = fixtures.Platform.asyncSetUp
    call = fixtures.Platform.call

    async def test_agy_fallback_readonly_mcp_and_native_permission_denial(self):
        e = self.host.orchestrator.e
        e.conductor.schedule = lambda *args: None
        res = e.send("r", {"clientMessageId": "google", "mode": "orchestrate", "body": "read"})
        r = e.get("r", res["run"]["id"])
        with self.s.transaction():
            e.adopt(r, example("sol"), "conductor", "")
            e.confirm(r, {})
            e.save(r)
        endpoint = "rooms/r/orchestrator/settings"
        await self.call(
            "PATCH",
            endpoint,
            {"vendor": "google", "routineModel": "fast", "planningModel": "strong"},
            tag=e.settings("r")["etag"],
        )
        attempts = []
        permissions = []

        class Google:
            sid = None

            async def start(self):
                assert self.settings["agyMode"] == "plan" and not self.settings["agyTurbo"]

            async def setup(self, sid, model, writable):
                attempts.append((model, writable))
                if model == "fast":
                    raise RuntimeError("tier unavailable")
                self.sid = "google-private"
                self.applied = {"accessMode": "read-only"}
                return self.sid

            async def run(self, text, update, approve):
                options = [{"id": "yes", "kind": "allowOnce"}, {"id": "no", "kind": "rejectOnce"}]
                for data in (
                    {"name": "roundtable.note"},
                    {"name": "roundtable.board_upsert_item"},
                    {"kind": "execute", "name": "roundtable.note"},
                ):
                    permissions.append(await approve("session/request_permission", data, options))
                return "waiting"

            async def close(self):
                pass

        self.host.f.factory = lambda *args: Google()
        await e.conductor.turn(r, "routine", ["status"])
        self.assertEqual(attempts, [("fast", False), ("strong", False)])
        self.assertEqual(permissions, ["yes", "no", "no"])
        session = self.s.sql.execute(
            "SELECT active_tier,model FROM orchestrator_sessions WHERE run_id=?", (r["id"],)
        ).fetchone()
        self.assertEqual(tuple(session), ("planning", "strong"))

    async def test_recovery_reconciles_known_native_turn_without_resending(self):
        e = self.host.orchestrator.e
        e.conductor.schedule = lambda *args: None
        result = e.send("r", {"clientMessageId": "recover", "mode": "orchestrate", "body": "inspect"})
        r = e.get("r", result["run"]["id"])
        with self.s.transaction():
            e.adopt(r, example("sol"), "conductor", "")
            e.confirm(r, {})
            e.save(r)
            key = e.assign(r, "task0")["turnKey"]
            e.save(r)
            e.member_tool(
                r, r["tasks"][0], "task_report", {"task": "task0", "status": "done", "summary": "read"}
            )
            e.save(r)
            row = self.s.sql.execute("SELECT * FROM host_work WHERE reply=?", (key,)).fetchone()
            self.s.post("r", "sol", "", mid=key, reply_to=row["source"], state="streaming")
            self.s.sql.execute(
                "UPDATE host_work SET state='working',native_turn='native' WHERE reply=?", (key,)
            )
            self.s.save(
                "runNative",
                "r",
                key,
                {
                    "thread": "private",
                    "vendor": "openai",
                    "model": "fixture",
                    "workspace": self.host.f.workspace("r", "sol"),
                },
            )
            self.q.trace.begin(
                "r",
                key,
                "sol",
                "message",
                row["source"],
                {"vendor": "openai", "model": "fixture"},
                self.host.f.workspace("r", "sol"),
            )
        calls = []

        class Reader:
            async def start(self):
                pass

            async def close(self):
                pass

            async def recorded_status(self, sid, turn):
                calls.append((sid, turn))
                return "completed"

            async def completed_answer(self, sid, turn, marker):
                return "verified" if str(row["id"]) in marker and key in marker else None

        self.host.f.factory = lambda *args: Reader()
        await self.q.recover()
        self.assertEqual(calls, [("private", "native")])
        self.assertEqual(self.s.sql.execute("SELECT count(*) FROM host_work").fetchone()[0], 1)
        self.assertEqual(e.get("r", r["id"])["tasks"][0]["state"], "done")
