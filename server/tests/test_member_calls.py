"""对话模式里成员之间的点名往来：交流 / 质疑 / 求助（send_message 的 intent）。"""

import asyncio
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

from aiohttp import ClientSession
from room_server import BoardService, HookBus, McpRouter, MinutesService, RoomDatabase, member_calls
from room_server.http_api import RoomHttpServer
from room_server.manual_seat import parse_reply

ROSTER = [
    {"id": "astra", "name": "Astra", "aliases": []},
    {"id": "sol", "name": "Sol", "aliases": []},
    {"id": "carbon", "name": "Carbon", "aliases": []},
]


class MemberCalls(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.db = RoomDatabase(Path(tmp.name) / "state.sqlite")
        self.addCleanup(self.db.close)
        hooks = HookBus()
        board = BoardService(self.db, hooks)
        board.register_project(project_id="p", name="fixture", path=tmp.name)
        board.create_topic_room(project_id="p", room_id="r", name="r", member_ids=["astra", "sol", "carbon"])
        minutes = MinutesService(self.db, hooks, board)
        # 每位成员每次被唤醒时按顺序取一个脚本：script(peer, room, text) -> 最终回复。
        self.scripts = {}
        self.prompts = []
        self.results = []
        outer = self

        class Peer:
            def __init__(self, vendor, cwd, url=None, token=None):
                self.proc = SimpleNamespace(pid=1, returncode=None)
                self.token = token

            async def start(self):
                pass

            async def setup(self, sid, model, writable):
                self.model = model
                self.sid = sid or "test-" + str(id(self))
                return self.sid

            async def run(self, text, update, approve):
                await update("started", "native-turn")
                room, member = outer.db.resolve_member_token(self.token)
                outer.prompts.append((member, text))
                queue = outer.scripts.get(member) or []
                script = queue.pop(0) if queue else (lambda peer, room, text: f"{member} 的回复")
                result = script(self, room, text)
                return await result if asyncio.iscoroutine(result) else result

            async def tool(self, name, args):
                status, body = await outer.host.mcp.handle_jsonrpc(
                    {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}},
                    authorization="Bearer " + self.token,
                )
                self.last = body["result"]
                outer.results.append(body["result"])
                return body["result"]

            async def cancel(self):
                if gate := getattr(self, "gate", None):
                    gate.set()

            async def close(self):
                self.proc.returncode = 0

        self.host = RoomHttpServer(
            db=self.db,
            hooks=hooks,
            board=board,
            minutes=minutes,
            mcp=McpRouter(self.db, board, minutes),
            port=0,
            data_dir=tmp.name,
            factory=Peer,
        )
        self.base = f"http://127.0.0.1:{await self.host.start()}/api/v1/"
        self.client = ClientSession()
        self.addAsyncCleanup(self.client.close)
        self.addAsyncCleanup(self.host.stop)
        async with self.client.post(self.base + "pair", json={"code": self.host.pair_code}) as res:
            self.client.headers["Authorization"] = "Bearer " + (await res.json())["deviceToken"]
        self.s = self.host.s

    async def send(self, key, mode, to, text, **options):
        async with self.client.post(
            self.base + "rooms/r/messages",
            json={"clientMessageId": key, "mode": mode, "recipients": to, "body": text, **options},
        ) as res:
            self.assertEqual(res.status, 202, await res.text())

    async def settled(self, count):
        """等到成员回复数到 count 且没有排队或进行中的回合。"""
        for _ in range(400):
            done = self.s.sql.execute(
                "SELECT count(*) FROM host_work WHERE room='r' AND state IN ('done','failed','cancelled','uncertain')"
            ).fetchone()[0]
            busy = self.s.sql.execute(
                "SELECT count(*) FROM host_work WHERE room='r' AND state IN ('queued','preparing','working')"
            ).fetchone()[0]
            if done >= count and not busy and not self.host.q.running:
                return
            await asyncio.sleep(0.02)
        self.fail(f"回合没有在预期内结束：{self.s.sql.execute('SELECT member,state FROM host_work').fetchall()}")

    def reply_of(self, source, member):
        row = self.s.sql.execute(
            "SELECT reply FROM host_work WHERE room='r' AND source=? AND member=?", (source, member)
        ).fetchone()
        return self.s.message("r", row[0]) if row else None

    async def test_fanout_challenge_is_answered_and_wakes_the_challenger_once(self):
        async def astra_first(peer, room, text):
            result = await peer.tool(
                "send_message",
                {"to": ["sol"], "intent": "challenge", "body": "缓存方案在多实例下会失效，你怎么保证一致性？"},
            )
            self.assertFalse(result["isError"], result)
            return "Astra：我建议加分布式锁。"

        self.scripts = {
            "astra": [astra_first, lambda peer, room, text: "Astra：接受，改成版本号校验。"],
            "sol": [lambda peer, room, text: "Sol：用本地缓存。", lambda peer, room, text: "Sol：加版本号校验即可。"],
        }
        await self.send("root", "fanout", ["astra", "sol"], "怎么做缓存？Astra 去质疑 Sol。")
        await self.settled(4)

        receipt = self.results[0]["structuredContent"]
        self.assertEqual((receipt["intent"], receipt["expectReply"]), ("challenge", True))
        self.assertIn("再唤醒你一次", receipt["next"])

        call = self.s.message("r", receipt["id"])
        self.assertEqual(call["to"], ["sol"])
        self.assertEqual(call["roundId"], "root")
        self.assertEqual(
            call["meta"]["call"], {"intent": "challenge", "expectReply": True, "targets": ["sol"], "origin": "user"}
        )
        self.assertEqual(call["meta"]["producerTurnKey"], self.reply_of("root", "astra")["id"])

        # Sol 先答完用户的问题，再回应质疑；回应交回 Astra 并唤醒 TA。
        defense = self.reply_of(call["id"], "sol")
        self.assertEqual((defense["body"], defense["to"]), ("Sol：加版本号校验即可。", ["astra"]))
        self.assertEqual(
            defense["meta"]["callReply"],
            {"callId": call["id"], "caller": "astra", "intent": "challenge", "wakes": True, "origin": "user"},
        )
        prompt = [text for member, text in self.prompts if member == "sol"][1]
        self.assertIn(f"[call] Astra 质疑了你（消息 {call['id']}）", prompt)
        self.assertIn("交回给 Astra，并唤醒 TA", prompt)

        # Astra 的跟进回合：结论交给用户，不再唤醒 Sol。
        follow = self.reply_of(defense["id"], "astra")
        self.assertEqual((follow["body"], follow["to"]), ("Astra：接受，改成版本号校验。", ["user"]))
        self.assertEqual(
            follow["meta"]["callFollowUp"],
            {"callId": call["id"], "replyId": defense["id"], "with": "sol", "intent": "challenge"},
        )
        prompt = self.prompts[-1][1]
        self.assertIn("[call] Sol 回应了你的质疑", prompt)
        self.assertIn("不会再唤醒 Sol", prompt)
        self.assertEqual(len(self.prompts), 4)

        # 各自作答的首轮提示词写明同轮还有谁、怎么点名 TA。
        first = next(text for member, text in self.prompts if member == "sol")
        self.assertIn("这一轮用户同时请了 Astra 回答", first)
        self.assertIn("intent 写 talk（交流）", first)

        # 流程图接口：点名与回应两条投递都带上往来信息。
        async with self.client.get(self.base + "rooms/r/rounds/root/flow") as res:
            flow = await res.json()
        calls = {e["target"]: e["call"] for e in flow["edges"] if e.get("call")}
        self.assertEqual(
            calls,
            {
                "msg:" + defense["id"]: {"direction": "call", "intent": "challenge", "expectReply": True},
                "msg:" + follow["id"]: {"direction": "reply", "intent": "challenge", "expectReply": True},
            },
        )

        # 过程步骤带上 intent，界面据此写“质疑 Sol”。
        steps = self.s.sql.execute(
            """SELECT attributes FROM process_steps WHERE room='r' AND kind='roundtableAction'
            AND json_extract(attributes,'$.tool')='send_message' AND state='done'"""
        ).fetchall()
        attrs = json.loads(steps[-1][0])
        self.assertEqual((attrs["callIntent"], attrs["targetMemberIds"]), ("challenge", ["sol"]))

    async def test_talk_reply_goes_back_without_waking_and_help_comes_back(self):
        async def astra(peer, room, text):
            await peer.tool("send_message", {"to": ["carbon"], "body": "我先看接口，你看看测试？"})
            await peer.tool("send_message", {"to": ["sol"], "intent": "ask", "body": "重试的上限应该是多少？"})
            return "Astra：已分头处理。"

        self.scripts = {
            "astra": [astra, lambda peer, room, text: "Astra：按 Sol 的建议定为 3 次。"],
            "carbon": [lambda peer, room, text: "Carbon：测试我来补。"],
            "sol": [lambda peer, room, text: "Sol：3 次，指数退避。"],
        }
        await self.send("root", "direct", ["astra"], "修一下重试逻辑")
        await self.settled(4)
        talk, ask = (self.s.message("r", r["structuredContent"]["id"]) for r in self.results)
        self.assertEqual(talk["meta"]["call"]["intent"], "talk")
        self.assertFalse(talk["meta"]["call"]["expectReply"])
        carbon = self.reply_of(talk["id"], "carbon")
        self.assertEqual(carbon["to"], ["astra"])
        self.assertFalse(carbon["meta"]["callReply"]["wakes"])
        self.assertIsNone(self.reply_of(carbon["id"], "astra"))
        sol = self.reply_of(ask["id"], "sol")
        follow = self.reply_of(sol["id"], "astra")
        self.assertEqual((follow["to"], follow["meta"]["callFollowUp"]["intent"]), (["user"], "ask"))
        self.assertIn("[call] Astra 找你交流", next(t for m, t in self.prompts if m == "carbon"))
        self.assertEqual([m for m, _ in self.prompts].count("astra"), 2)

    async def test_independent_round_uses_no_peer_context_or_wakeups(self):
        async def forbidden_call(peer, room, text):
            result = await peer.tool("send_message", {"to": ["sol"], "body": "请复核"})
            self.assertTrue(result["isError"], result)
            return "Astra 独立回答"

        # Prior peer content and this round's other replies are both public, but are
        # omitted from the automatic context when member calls are disabled.
        with self.s.transaction():
            self.s.post("r", "carbon", "别的成员的历史回复")
        self.scripts = {"astra": [forbidden_call]}
        await self.send("root", "fanout", ["astra", "sol"], "独立检查", allowMemberCalls=False)
        await self.settled(2)
        self.assertEqual(len(self.prompts), 2)
        for _, text in self.prompts:
            for injected in ("send_message", "[call]", "[roster]", "别的成员的历史回复", "Astra 独立回答"):
                self.assertNotIn(injected, text)
            self.assertIn("独立检查", text)
        self.assertIsNone(self.reply_of("root", "carbon"))
        self.assertEqual(self.s.message("r", "root")["meta"]["allowMemberCalls"], False)

        self.scripts = {"astra": [lambda peer, room, text: "恢复交流"]}
        await self.send("enabled", "direct", ["astra"], "继续")
        await self.settled(3)
        self.assertIn("send_message", self.prompts[-1][1])
        self.assertIn("[roster]", self.prompts[-1][1])

    async def test_stop_all_clears_running_and_queued_turns_in_one_request(self):
        started = asyncio.Event()

        async def running(peer, room, text):
            peer.gate = asyncio.Event()
            started.set()
            await peer.gate.wait()
            return "这条回复不应完成"

        self.scripts = {"astra": [running]}
        await self.send("active", "direct", ["astra"], "开始")
        await asyncio.wait_for(started.wait(), timeout=5)
        await self.send("queued", "direct", ["astra"], "排队")
        async with self.client.post(self.base + "rooms/r/stop-all", json={}) as res:
            self.assertEqual(res.status, 200, await res.text())
            self.assertEqual(await res.json(), {"queued": 1, "active": 1})
        await self.settled(2)
        for root in ("active", "queued"):
            self.assertEqual(self.s.message("r", root)["deliveries"]["astra"], "cancelled")
        self.assertEqual(len(self.prompts), 1)

        await self.send("new", "direct", ["astra"], "新消息")
        await self.settled(3)
        self.assertEqual(self.reply_of("new", "astra")["state"], "done")

    async def test_room_usage_reports_latest_measured_totals_while_a_turn_is_running(self):
        reported = asyncio.Event()
        finish = asyncio.Event()

        async def running(peer, room, text):
            row = self.host.q.active[room, "astra"]
            with self.s.transaction():
                for counts in (
                    {"totalTokens": 30},
                    {"inputTokens": 40, "outputTokens": 10},
                ):
                    self.host.q.trace.step(
                        room, row["reply"], "usage", "tokens", "usage", "本轮用量", "done", attributes=counts
                    )
            reported.set()
            await finish.wait()
            return "完成"

        async with self.client.get(self.base + "rooms/r/token-usage") as res:
            self.assertEqual(await res.json(), {"measuredTurns": 0, "totalTokens": 0})
        self.scripts = {"astra": [running]}
        await self.send("usage", "direct", ["astra"], "用量从运行时回传")
        await asyncio.wait_for(reported.wait(), timeout=5)
        async with self.client.get(self.base + "rooms/r/token-usage") as res:
            self.assertEqual(await res.json(), {"measuredTurns": 1, "totalTokens": 50})
        finish.set()
        await self.settled(1)

    async def test_bad_calls_are_refused_and_the_round_has_a_budget(self):
        member_calls_limit = member_calls.ROUND_CALL_LIMIT
        self.addCleanup(setattr, member_calls, "ROUND_CALL_LIMIT", member_calls_limit)
        member_calls.ROUND_CALL_LIMIT = 1

        async def astra(peer, room, text):
            bad = await peer.tool("send_message", {"to": ["sol"], "intent": "shout", "body": "x"})
            self_call = await peer.tool("send_message", {"to": ["astra"], "body": "x"})
            ok = await peer.tool("send_message", {"to": ["sol"], "intent": "反驳", "body": "第一次"})
            over = await peer.tool("send_message", {"to": ["carbon"], "body": "第二次"})
            user = await peer.tool("send_message", {"to": ["user"], "body": "给你的说明"})
            self.outcome = (bad, self_call, ok, over, user)
            return "Astra：完成。"

        self.scripts = {"astra": [astra], "sol": [lambda peer, room, text: "Sol：收到。"]}
        await self.send("root", "direct", ["astra"], "开始")
        await self.settled(3)
        bad, self_call, ok, over, user = self.outcome
        self.assertTrue(bad["isError"])
        self.assertIn("intent 须为", bad["content"][0]["text"])
        self.assertTrue(self_call["isError"])
        self.assertFalse(ok["isError"])
        self.assertEqual(ok["structuredContent"]["intent"], "challenge")
        self.assertTrue(over["isError"])
        self.assertIn("已经点名 1 次", over["content"][0]["text"])
        # 发给用户的说明不算点名，也不受上限影响。
        self.assertFalse(user["isError"])
        self.assertNotIn("call", self.s.message("r", user["structuredContent"]["id"]).get("meta", {}))

    async def test_relay_turns_keep_their_own_handoff_rules(self):
        async def astra(peer, room, text):
            self.relayed = await peer.tool("send_message", {"to": ["carbon"], "intent": "ask", "body": "插队"})
            return "Astra：交给 Sol。"

        self.scripts = {"astra": [astra]}
        async with self.client.post(
            self.base + "rooms/r/messages",
            json={"clientMessageId": "relay", "mode": "relay", "recipients": ["astra", "sol"], "body": "接力"},
        ) as res:
            self.assertEqual(res.status, 202)
        await self.settled(2)
        self.assertTrue(self.relayed["isError"])
        self.assertIn("本轮按顺序交给", self.relayed["content"][0]["text"])
        self.assertFalse(
            any((self.s.message("r", m["id"]).get("meta") or {}).get("callReply") for m in self.s.messages("r"))
        )


class HandoffBlockIntent(unittest.TestCase):
    def test_intent_line_in_the_handoff_block(self):
        body, req = parse_reply("结论。\n\n```handoff\nto: Sol\nintent: 质疑\nnote: 你的估算偏乐观\n```", ROSTER)
        self.assertEqual(body, "结论。")
        self.assertEqual(req, {"names": ["Sol"], "note": "你的估算偏乐观", "source": "block", "intent": "challenge"})
        _, copied = parse_reply("```handoff\nto: Sol\nintent: 交流 / 质疑 / 求助（可省略，默认交流）\n```", ROSTER)
        self.assertEqual(copied["intent"], "talk")
        _, unknown = parse_reply("```handoff\nto: Sol\nintent: 辩论\n```", ROSTER)
        self.assertEqual((unknown.get("intent"), unknown["intentRaw"]), (None, "辩论"))
        _, plain = parse_reply("```handoff\nto: Sol\nnote: 求助：帮我看看\n```", ROSTER)
        self.assertNotIn("intent", plain)

    def test_intent_aliases(self):
        self.assertEqual(
            [member_calls.intent_of(v) for v in ("Challenge", "求助", "help", "交流", "rebut", "?", None)],
            ["challenge", "ask", "ask", "talk", "challenge", None, None],
        )
        self.assertEqual(member_calls.call_options({}), ("talk", False))
        self.assertEqual(member_calls.call_options({"intent": "ask"}), ("ask", True))
        self.assertEqual(member_calls.call_options({"intent": "challenge", "expectReply": False}), ("challenge", False))
        with self.assertRaises(ValueError):
            member_calls.call_options({"expectReply": "yes"})


if __name__ == "__main__":
    unittest.main()
