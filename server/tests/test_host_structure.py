"""Migration failure, durable workers, audit budget and opt-in runtime integration."""

import asyncio
import json
import sqlite3
import sys
import unittest
from contextlib import closing
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from room_server import schema
from room_server.models import utc_now_iso
from room_server.storage import SCHEMA_SQL, RoomDatabase
from room_server.work_state import transition


class PortableLauncher(unittest.TestCase):
    def test_opening_client_reuses_active_host(self):
        import agents_host

        with (
            patch.object(Path, "is_file", return_value=True),
            patch.dict(agents_host.os.environ, LOCALAPPDATA="local"),
            patch.object(agents_host, "choose_startup"),
            patch.object(agents_host, "health", return_value={"appId": "agents-host"}),
            patch.object(agents_host, "startup_check") as start,
            patch.object(agents_host.subprocess, "Popen") as launch,
        ):
            agents_host.launch()
        start.assert_not_called()
        launch.assert_called_once()
        self.assertEqual(Path(launch.call_args.args[0][0]).name, "agents_client.exe")

if __package__:
    from .test_collaboration_platform import Platform as _Platform
else:
    from test_collaboration_platform import Platform as _Platform


# Share the paired temporary fixture without also discovering its test methods.
class Structure(unittest.IsolatedAsyncioTestCase):
    asyncSetUp = _Platform.asyncSetUp
    call = _Platform.call
    turn = _Platform.turn

    async def test_ds_seat_prepares_in_normal_desktop_mode_with_other_runtimes_offline(self):
        await self.call("POST", "members", {"id": "ds-test", "name": "Luna", "vendor": "deepseek", "model": "ds"}, code=201)
        room = (await self.call("POST", "projects/p/rooms", {"name": "DS", "memberIds": ["ds-test"]}, code=201))["id"]
        self.s.bind(room, "ds-test", "dsh-session", "ds")
        self.s.sql.commit()
        native = self.host.f.native
        with (
            patch.object(native, "enabled", True),
            patch.object(native, "ensure", AsyncMock(side_effect=OSError("desktop fixture offline"))) as desktop,
            patch.object(self.host.f, "ensure", AsyncMock(return_value=SimpleNamespace(sid="dsh-session"))) as runtime,
        ):
            status = await self.call("POST", f"rooms/{room}/start", {"openCodex": False})
        result = next(m for m in status["members"] if m["memberId"] == "ds-test")
        self.assertEqual((result["status"], result["nativeVisibility"], result["sessionId"]), ("ready", "runtimeManaged", "dsh-session"))
        self.assertEqual((await self.call("GET", f"rooms/{room}/members/ds-test/native"))["sessionId"], "dsh-session")
        runtime.assert_awaited_once_with(room, "ds-test")
        self.assertTrue(all(call.args[1] in ("openai", "google") for call in desktop.await_args_list))

    async def test_codex_idle_context_uses_current_public_names(self):
        self.s.profiles.patch("astra", {"name": "Luna"}, self.s.profiles.profile("astra")["etag"])
        with self.s.transaction():
            self.s.bind("r", "sol", "native-sol", "fixture")
            self.s.post("r", "astra", "前文", mid="renamed-message")
        peer = SimpleNamespace(sid="native-sol", inject_public=AsyncMock(), close=AsyncMock())
        self.host.f.peers["r", "sol"] = (peer, False, None)
        await self.q.inject_idle("r")
        messages = peer.inject_public.await_args.args[0]
        self.assertEqual(next(m for m in messages if m["id"] == "renamed-message")["author"], "Luna")
        self.assertNotIn("authorId", messages[-1])
        self.host.f.peers.pop(("r", "sol"))

    async def test_renamed_seat_identity_and_history_on_resumed_turns(self):
        profile = self.s.profiles
        self.s.bind("r", "astra", "same-native-session", "fixture")
        self.s.sql.commit()
        for index, name in enumerate(("Astra", "Luna", "Luna")):
            if index == 1:
                profile.patch("astra", {"name": name}, profile.profile("astra")["etag"])
            with self.s.transaction():
                self.s.post("r", "astra", "席位的历史发言", mid=f"history{index}")
            row = self.turn("astra", f"question{index}")
            with self.s.transaction():
                self.q.prompt(row)
                sections = {s["kind"]: s["text"] for s in self.s.obj("turnContext", "r", row["reply"])["segments"]}
                self.assertIn(f"「{name}」", sections["seat"])
                self.assertIn(f"{name} [history{index}]", sections["publicMessages"])
                self.assertNotIn("astra [", sections["publicMessages"])
                if index < 2:
                    self.assertIn({"name": name}, json.loads(sections["roster"]))
                    self.assertNotIn("toolId", sections["roster"])
                self.q.commit_context("r", "astra", row["reply"])
                transition(self.s, row["id"], "done")
            self.assertEqual(self.s.binding("r", "astra")["native"], "same-native-session")

    async def test_versioned_migration_from_wal_and_rollback(self):
        path = Path(self.tmp.name) / "v07" / "room.sqlite3"
        path.parent.mkdir()
        with closing(sqlite3.connect(path)) as old:
            old.executescript(SCHEMA_SQL)
            old.execute("PRAGMA user_version=3")
            old.execute(
                "CREATE TABLE host_objects(kind TEXT,room TEXT,id TEXT,payload TEXT,PRIMARY KEY(kind,room,id))"
            )
            old.execute(
                "INSERT INTO host_objects VALUES('approval','r','ap',?)",
                (json.dumps({"id": "ap", "memberId": "sol"}),),
            )
            old.commit()

            def fail(c):
                c.execute("CREATE TABLE partial_upgrade(id)")
                raise RuntimeError("fixture migration failure")

            with patch.object(schema, "MIGRATIONS", ((4, schema.typed_state), (5, fail))), self.assertRaisesRegex(RuntimeError, "fixture migration"):
                RoomDatabase(path)
            self.assertEqual(old.execute("PRAGMA user_version").fetchone()[0], 3)
            self.assertEqual(old.execute("SELECT id FROM host_objects").fetchone()[0], "ap")
            self.assertFalse(
                old.execute(
                    "SELECT 1 FROM sqlite_master WHERE name IN ('partial_upgrade','approvals')"
                ).fetchone()
            )
        new = RoomDatabase(path)
        try:
            self.assertEqual(
                new._conn.execute("SELECT member FROM approvals WHERE id='ap'").fetchone()[0], "sol"
            )
            self.assertEqual(new._conn.execute("PRAGMA quick_check").fetchone()[0], "ok")
        finally:
            new.close()
        self.assertTrue(list((path.parent / "backups").glob("schema-4-*.sqlite3")))

    async def test_context_budget_30_turns_retention_and_startup_choice(self):
        cfg = await self.call("GET", "host/settings")
        await self.call(
            "PATCH", "host/settings", {"contextBudgetTokens": 512, "retentionTurns": 1}, tag=cfg["etag"]
        )
        self.s.bind("r", "sol", "fixture-sid", "fixture")
        self.s.sql.commit()
        keys = []
        for n in range(30):
            row = self.turn(mid=f"prompt{n}")
            key = row["reply"]
            keys.append(key)
            with self.s.transaction():
                self.s.post("r", "system", "公开上下文" * 500, round_source=row["source"])
                text, _seen = self.q.prompt(row)
                rec = self.s.obj("turnContext", "r", key)
                self.assertLessEqual(rec["estimatedTokens"], 512)
                self.assertEqual(text, rec["text"])
                self.assertEqual("roleInstructions" in [s["kind"] for s in rec["segments"]], n == 0)
                self.q.commit_context("r", "sol", key)
                transition(self.s, row["id"], "done")
                self.q.trace.finish("r", key, "done")
        latest = await self.call("GET", f"rooms/r/turns/{keys[-1]}/context")
        self.assertEqual(latest["charCount"], len(latest["text"]))
        self.assertEqual(self.host.settings.prune(self.q.trace), 29)
        self.assertEqual(self.q.trace._legacy("r", keys[0])[0]["availability"], "legacy")
        from agents_host import choose_startup

        choices = []
        root = Path(self.tmp.name) / "startup-test"
        self.assertFalse(choose_startup(root, lambda: False, choices.append))
        self.assertFalse(
            choose_startup(root, lambda: self.fail("unexpected repeated prompt"), choices.append)
        )
        self.assertEqual(choices, [False])

    async def test_scribe_batch_retry_checkpoint_and_health(self):
        h = self.host
        calls = []
        attempt = 0

        class Scribe:
            model = "fixture"

            async def run(peer, text, update, approve):
                nonlocal attempt
                attempt += 1
                if attempt == 1:
                    raise RuntimeError("fixture retry")
                contexts = json.loads(text.split("\n", 1)[1])
                calls.append(len(contexts))
                return json.dumps({"summaries": [{"id": v["id"], "bullets": ["summary"]} for v in contexts]})

        self.q.f.ensure = AsyncMock(return_value=Scribe())
        with self.s.transaction():
            for n in range(6):
                mid = f"mile-{n}"
                h.effects.enqueue(
                    "scribe",
                    "r",
                    mid,
                    {
                        "mid": mid,
                        "at": utc_now_iso(),
                        "kind": "handoff",
                        "title": "node",
                        "bullets": ["summary"],
                        "refs": [],
                        "item": None,
                        "git": None,
                    },
                    delay=0.1,
                )
        for _ in range(180):
            if (
                self.s.sql.execute(
                    "SELECT count(*) FROM minutes_entries WHERE room_id='r' AND track='scribe'"
                ).fetchone()[0]
                == 6
            ):
                break
            await asyncio.sleep(0.05)
        self.assertEqual(sum(calls), 6)
        self.assertLessEqual(len(calls), 2)
        self.assertEqual(
            self.s.sql.execute(
                "SELECT count(DISTINCT milestone_id) FROM minutes_entries WHERE track='scribe'"
            ).fetchone()[0],
            6,
        )
        with self.s.transaction():
            h.effects.enqueue("brief", "r", "failure", {"test": True})
        self.q.flush_brief = AsyncMock(side_effect=RuntimeError("fixture unavailable"))
        for _ in range(10):
            await asyncio.sleep(0.12)
            with self.s.transaction():
                self.s.sql.execute("UPDATE effects SET due_at=0 WHERE kind='brief' AND state='queued'")
            h.effects.wake.set()
        health = await self.call("GET", "host/health")
        self.assertTrue(any(v["component"] == "brief" and v["failures"] == 3 for v in health["degraded"]))

    async def test_generic_acp_registry_stdio_and_terms(self):
        script = str(Path(__file__).parent / "fixtures" / "generic_acp_fixture.py")
        body = {
            "id": "fixture",
            "name": "ACP fixture",
            "executable": sys.executable,
            "args": [script],
            "readOnlyArgs": [script, "--read-only"],
            "models": ["default"],
        }
        p = await self.call("POST", "host/acp-profiles", body)
        self.assertFalse(p["enabled"])
        await self.call("PATCH", "host/acp-profiles/fixture", {"enabled": True}, p["etag"], 400)
        p = await self.call(
            "PATCH", "host/acp-profiles/fixture", {"enabled": True, "termsAcknowledged": True}, p["etag"]
        )
        await self.call(
            "POST",
            "members",
            {"id": "bench", "name": "Bench", "vendor": "acp:fixture", "model": "default"},
            code=201,
        )
        await self.call("POST", "rooms/r/members", {"memberId": "bench"}, code=201)
        peer = await self.host.f.ensure("r", "bench")

        async def ignore(*_):
            pass

        self.assertEqual(await peer.run("fixture", ignore, ignore), "fixture response")
        sid = peer.sid
        await self.host.f.retire("r", "bench")
        self.assertEqual((await self.host.f.ensure("r", "bench")).sid, sid)
        await self.call("DELETE", "host/acp-profiles/fixture", tag=p["etag"], code=409)

    async def test_shutdown_waits_for_background_git_and_sqlite_handles(self):
        import threading

        entered = threading.Event()
        release = threading.Event()

        def read():
            entered.set()
            release.wait(3)

        async def refresh(project):
            await asyncio.to_thread(read)

        self.host.board.refresh_git_status = refresh
        with self.s.transaction():
            self.host.effects.enqueue("git_refresh", "r", "p", {"turn": "finish"})
        self.assertTrue(await asyncio.to_thread(entered.wait, 3))
        closing_task = asyncio.create_task(self.host.effects.close())
        try:
            await asyncio.sleep(0.03)
            self.assertFalse(closing_task.done())
        finally:
            release.set()
            await closing_task
        self.assertEqual(
            self.s.sql.execute("SELECT state FROM effects WHERE kind='git_refresh'").fetchone()[0], "done"
        )


del _Platform
