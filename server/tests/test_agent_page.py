"""Device-facing agent page, migration and native configuration checks."""

import sqlite3
from types import SimpleNamespace
from unittest import IsolatedAsyncioTestCase, TestCase
from unittest.mock import AsyncMock, patch

from room_server.approval_rules import inspect_request
from room_server.base_tables import BINDINGS, PROFILE
from room_server.native import Codex, RpcRejected, adapter
from room_server.schema import model_inheritance

if __package__:
    from . import test_collaboration_platform as fixtures
else:
    import test_collaboration_platform as fixtures


class ModelMigration(TestCase):
    def test_legacy_source_is_classified_once(self):
        with sqlite3.connect(":memory:") as db:
            db.execute(BINDINGS)
            db.execute(PROFILE)
            db.execute(
                "INSERT INTO member_profiles(id,name,vendor,model) VALUES('m','Member','google','one')"
            )
            db.executemany(
                "INSERT INTO host_bindings(room,member,vendor,model,verified) VALUES(?,'m','google',?,1)",
                [("a", "one"), ("b", "two")],
            )
            model_inheritance(db)
            db.execute("UPDATE member_profiles SET model='two'")
            model_inheritance(db)
            self.assertEqual(
                db.execute(
                    "SELECT room,model,model_source,verified FROM host_bindings ORDER BY room"
                ).fetchall(),
                [("a", "two", "profile", 0), ("b", "two", "seat", 1)],
            )


class AgentPage(IsolatedAsyncioTestCase):
    call = fixtures.Platform.call

    async def asyncSetUp(self):
        await fixtures.Platform.asyncSetUp(self)
        for vendor, models in (
            ("openai", ["gpt-6.2-sol", "next"]),
            ("google", ["gemini-4-carbon", "no-turbo"]),
        ):
            with self.s.transaction():
                self.s.save(
                    "catalog",
                    "",
                    vendor,
                    {
                        "models": models,
                        "catalogSessionId": "fixture",
                        "details": {
                            m: {
                                "reasoningEfforts": [],
                                "extraConfigOptions": [],
                                "agyModes": ["default", "plan"],
                                "supportsTurbo": vendor == "google" and m != "no-turbo",
                            }
                            for m in models
                        },
                    },
                )
        self.native = []
        records = self.native

        class Peer:
            def __init__(self, vendor, cwd, url, token):
                self.proc = SimpleNamespace(returncode=None, pid=1)
                self.vendor = vendor
                self.reported_cwd = str(cwd)

            async def start(self):
                pass

            async def setup(self, sid, model, writable):
                self.model = model
                self.sid = sid or "fixture-" + self.vendor
                self.applied = dict(self.settings)
                records.append((self.vendor, model, dict(self.settings)))
                return self.sid

            async def close(self):
                self.proc.returncode = 0

        self.host.f.factory = Peer

    async def test_reconfigure_empty_codex_session_without_replacing_used_history(self):
        peer_type = self.host.f.factory
        original = peer_type.setup
        started = []

        async def setup(peer, sid, model, writable):
            if sid:
                raise RpcRejected({"message": "no rollout found for thread id " + sid})
            await original(peer, sid, model, writable)
            peer.sid = f"empty-{len(started)}"
            started.append(peer.sid)
            return peer.sid

        path = "rooms/r/members/sol/settings"
        with patch.object(peer_type, "setup", setup):
            seat = await self.call("GET", path)
            seat = await self.call("PATCH", path, {"model": "next"}, tag=seat["etag"])
            seat = await self.call("PATCH", path, {"model": None}, tag=seat["etag"])
            self.assertEqual(started, ["empty-0", "empty-1"])
            self.host.f.peers["r", "sol"][0].before_first_turn()
            error = await self.call("PATCH", path, {"model": "next"}, tag=seat["etag"], code=409)
            self.assertEqual(error["code"], "native_session_unavailable")
            self.assertEqual(self.s.binding("r", "sol")["native"], "empty-1")
            self.assertEqual((await self.call("GET", path))["model"], seat["model"])

    async def test_model_inheritance_pin_same_model_and_follow(self):
        path = "rooms/r/members/sol/settings"
        seat = await self.call("GET", path)
        self.assertEqual(
            seat["model"],
            {"source": "profile", "profileDefault": "gpt-6.2-sol", "value": "gpt-6.2-sol", "verified": False},
        )
        pinned = await self.call("PATCH", path, {"model": seat["model"]["value"]}, tag=seat["etag"])
        self.assertEqual(pinned["model"]["source"], "seat")
        profile = await self.call("GET", "members/sol")
        profile = await self.call("PATCH", "members/sol", {"model": "next"}, tag=profile["etag"])
        pinned = await self.call("GET", path)
        self.assertEqual(
            (pinned["model"]["value"], pinned["model"]["profileDefault"]), ("gpt-6.2-sol", "next")
        )
        following = await self.call("PATCH", path, {"model": None}, tag=pinned["etag"])
        self.assertEqual(following["model"]["value"], "next")
        with self.s.transaction():
            self.s.sql.execute("UPDATE host_bindings SET verified=1 WHERE room='r' AND member='sol'")
        await self.call("PATCH", "members/sol", {"model": "gpt-6.2-sol"}, tag=profile["etag"])
        changed = await self.call("GET", path)
        self.assertEqual((changed["model"]["value"], changed["model"]["verified"]), ("gpt-6.2-sol", False))
        self.assertEqual(self.native[-1][1], "next")
        await self.host.f.ensure("r", "sol")
        self.assertEqual(self.native[-1][1], "gpt-6.2-sol")
        codex = Codex(self.repo)
        codex.sid = "thread"
        codex.model = changed["model"]["value"]
        codex.request = AsyncMock(side_effect=RuntimeError("captured"))
        with self.assertRaises(RuntimeError):
            await codex.run("message", None, None)
        self.assertEqual(codex.request.await_args.args[1]["model"], "gpt-6.2-sol")

    async def test_all_presets_reach_native_and_legacy_patch(self):
        for member, vendor, model in [
            ("sol", "openai", "gpt-6.2-sol"),
            ("carbon", "google", "gemini-4-carbon"),
        ]:
            options = await self.call("GET", f"host/runtimes/{vendor}/models/{model}/options")
            presets = options["permissionPresets"]
            self.assertEqual(
                [p["id"] for p in presets], ["readOnly", "askFirst", "autoRules", "handsOff", "fullAccess"]
            )
            path = f"rooms/r/members/{member}/settings"
            seat = await self.call("GET", path)
            for p in presets:
                pid = p["id"]
                with self.subTest(vendor=vendor, preset=pid):
                    self.assertTrue(p["available"])
                    seat = await self.call("PATCH", path, {"permissionPreset": pid}, tag=seat["etag"])
                    self.assertEqual(seat["permission"]["preset"], pid)
                    expected_access = {"readOnly": "read-only", "fullAccess": "danger-full-access"}.get(
                        pid, "workspace-write"
                    )
                    effective = seat["effective"]
                    self.assertEqual(expected_access, effective["accessMode"])
                    self.assertEqual(effective, seat["permission"]["effective"])
                    self.assertEqual(effective, self.native[-1][2])
                    if vendor == "openai":
                        self.assertEqual(
                            effective["approvalPolicy"],
                            {"readOnly": "never", "handsOff": "never", "fullAccess": "never"}.get(
                                pid, "untrusted"
                            ),
                        )
                    else:
                        # 完全访问 = 不限目录 + 不再逐项询问（agy 支持免询问参数时）。
                        self.assertEqual(effective["agyTurbo"], pid in ("handsOff", "fullAccess"))
                        self.assertEqual(effective["agyMode"], "plan" if pid == "readOnly" else "default")
            seat = await self.call("PATCH", path, {"accessMode": "read-only"}, tag=seat["etag"])
            self.assertEqual(seat["permission"]["preset"], "readOnly")
        options = await self.call("GET", "host/runtimes/google/models/no-turbo/options")
        disabled = next(p for p in options["permissionPresets"] if p["id"] == "handsOff")
        self.assertFalse(disabled["available"])
        self.assertTrue(disabled["reason"])
        await self.call(
            "PATCH", path, {"permissionPreset": "handsOff", "model": "no-turbo"}, tag=seat["etag"], code=400
        )

    async def test_restrictions_and_reported_guards(self):
        path = "rooms/r/members/sol/settings"
        seat = await self.call("GET", path)
        seat = await self.call("PATCH", path, {"planGate": "always"}, tag=seat["etag"])
        self.assertIn("planGate", [r["source"] for r in seat["permission"]["restrictions"]])
        self.host.f.turn_policy["r", "sol"] = "read-only"
        self.host.f.run_workspaces["r", "sol"] = {"taskReadOnly": True, "configuredCwd": str(self.repo)}
        seat = await self.call("GET", path)
        self.assertIn("orchestratorTask", [r["source"] for r in seat["permission"]["restrictions"]])
        self.host.f.run_workspaces.clear()
        scribe = await self.call("GET", "rooms/r/members/scribe/settings")
        self.assertIn("scribe", [r["source"] for r in scribe["permission"]["restrictions"]])
        rules = await self.call("GET", "rooms/r/members/sol/approval-rules")
        scope = {"configuredCwd": str(self.repo), "projectRoot": str(self.repo)}
        codes = set()
        for args in (["rm", ".git"], ["git", "push", "--force"], ["touch", "../outside"]):
            info = inspect_request("gate", {"command": args}, scope)
            decision, code = self.q.rules.decide("r", "sol", info)
            self.assertEqual(decision, "deny")
            codes.add(code.removeprefix("guard/"))
        self.assertEqual(codes, {g["id"] for g in rules["guards"]})

    async def test_installed_launcher_capability_limits_model_options(self):
        self.host.f.factory = adapter
        with patch("room_server.native.agy_supports_turbo", AsyncMock(return_value=False)) as probe:
            for _ in range(2):
                opt = await self.call("GET", "host/runtimes/google/models/gemini-4-carbon/options")
                self.assertFalse(opt["supportsTurbo"])
                self.assertFalse(
                    next(p["available"] for p in opt["permissionPresets"] if p["id"] == "handsOff")
                )
            probe.assert_awaited_once()
