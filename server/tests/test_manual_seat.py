import asyncio
import json
import unittest
from types import SimpleNamespace

from room_server.manual_seat import ManualSeat, first_paragraph, mentions, parse, parse_reply, render, resolve, with_task
from room_server.prompt_builder import Segment
from room_server.work_state import transition

try:
    from . import test_collaboration_platform as platform
    from .test_orchestrator import example
except ImportError:
    import test_collaboration_platform as platform
    from test_orchestrator import example

ROSTER = [
    {"id": "sol", "name": "Sol", "aliases": ["小索"], "description": "测试与复核"},
    {"id": "carbon", "name": "Carbon", "aliases": [], "description": ""},
    {"id": "outside", "name": "外部顾问", "aliases": [], "description": ""},
]


class ReplyParsing(unittest.TestCase):
    def test_handoff_block_wins_and_is_removed_from_the_body(self):
        body, req = parse_reply(
            "方案如下。\n\n```handoff\nto: Sol, carbon\nnote: 请复核断网场景\n补充一行\n```\n交付：@carbon", ROSTER
        )
        self.assertEqual(body, "方案如下。\n\n交付：@carbon")
        self.assertEqual(req, {"names": ["Sol", "carbon"], "note": "请复核断网场景\n补充一行", "source": "block"})
        self.assertEqual(resolve(req["names"], ROSTER), (["sol", "carbon"], []))

    def test_trailing_directive_line_with_aliases_and_notes(self):
        body, req = parse_reply("结论 A\n\n交付：@小索 @carbon，说明：请补测试", ROSTER)
        self.assertEqual((body, req["note"], resolve(req["names"], ROSTER)[0]), ("结论 A", "请补测试", ["sol", "carbon"]))
        body, req = parse_reply("Done.\n**Handoff to:** Sol: please review", ROSTER)
        self.assertEqual((body, req["note"], req["names"]), ("Done.", "please review", ["Sol"]))

    def test_ordinary_endings_and_unknown_names_stay_in_the_body(self):
        for text in ("我们交给你来决定吧。", "正文\n交付：无", "正文\n交给：某位不存在的人"):
            self.assertEqual(parse_reply(text, ROSTER), (text, None))

    def test_user_and_mentions(self):
        _, req = parse_reply("正文\n交给：用户", ROSTER)
        self.assertEqual(resolve(req["names"], ROSTER), (["user"], []))
        self.assertEqual(mentions("建议 @Sol 看第 2 节，`@carbon` 不算吗？\n```\n@carbon\n```", ROSTER), ["sol", "carbon"])
        self.assertEqual(resolve(["Sol", "nobody", "SOL"], ROSTER), (["sol"], ["nobody"]))

    def test_ambiguous_seats_require_an_explicit_routing_id(self):
        seats = [{"id": "astra", "name": "Luna"}, {"id": "review", "name": "Luna"}]
        self.assertEqual(resolve(["Luna", "astra", "review"], seats), (["astra", "review"], ["Luna"]))

    def test_render_is_complete_markdown_without_tool_instructions(self):
        md = render(
            "重试设计",
            {"id": "outside", "name": "外部顾问"},
            [
                Segment("delivery", "人工席位", []),
                Segment("request", "请评估重试方案", ["m1"]),
                Segment("roleInstructions", '{"name": "外部顾问", "description": "第二意见", "instructions": ""}', []),
                Segment("handoff", '{"mode": "relay", "goal": "定方案", "turn": 2, "limit": 6}', []),
                Segment("workspace", "C:/repo", []),
                Segment("publicMessages", "**Sol**：先查回执\n", []),
            ],
            ROSTER,
        )
        self.assertTrue(md.startswith("# 重试设计 · 交给「外部顾问」\n"))
        for part in ("## 你的角色\n\n- 名称：外部顾问\n- 职责：第二意见", "## 本次交给你的内容\n\n请评估重试方案",
                     "- 模式：接力", "**Sol**：先查回执", "```handoff\nto:", "- Sol：测试与复核；也叫 小索",
                     "- 用户（user）"):
            self.assertIn(part, md)
        self.assertLess(md.index("## 你的角色"), md.index("## 本次交给你的内容"))
        self.assertNotIn("C:/repo", md)
        self.assertNotIn("外部顾问（outside）", md)
        self.assertNotIn("get_message", md)

    def test_structured_blocks_become_readable_text(self):
        reply = (
            "我选 SQLite。\n\n```position\nstance: 选 SQLite\narguments: 零运维; 单机足够\n- 备份简单\n"
            "confidence: 80%\nready: no\n```\n\n```challenge\ntarget: @小索\nclaim: 必须上 Postgres\n"
            "objection: 没有并发证据\nseverity: blocking（会推翻结论）\n```\n\n```challenge\nissue: iss_2\n"
            "objection: 仍未回答\nseverity: 很严重\n```\n\n```answer\nissue: iss_1\noutcome: 坚持\n"
            "explanation: 见基准\n```\n\n```verdict\nrecommendation: 用 SQLite\ndissent: Sol: 并发; 无名氏\n"
            "needsUser: 是\n```\n\n```report\nstatus: 已完成（全部读完）\nsummary: 读完了\nfailures: 0\ntotal: 12\n```"
        )
        p = parse(reply, ROSTER)
        self.assertEqual(
            (p["position"]["stance"], p["position"]["arguments"], p["position"]["confidence"], p["position"]["readyToConverge"]),
            ("选 SQLite", ["零运维", "单机足够", "备份简单"], 0.8, False),
        )
        first, second = p["challenges"]
        self.assertEqual((first["targetId"], first["severity"], first["claim"]), ("sol", "blocking", "必须上 Postgres"))
        self.assertEqual((second["issueId"], second["severity"], second["severityRaw"]), ("iss_2", None, "很严重"))
        self.assertEqual((p["answers"][0]["issueId"], p["answers"][0]["outcome"]), ("iss_1", "defend"))
        self.assertEqual(p["verdict"]["dissent"], [{"member": "Sol", "argument": "并发"}, {"member": "", "argument": "无名氏"}])
        self.assertTrue(p["verdict"]["needsUser"])
        self.assertEqual((p["report"]["status"], p["report"]["failures"], p["report"]["total"]), ("done", 0, 12))
        for part in ("我选 SQLite。", "**立场**（置信度 0.80）：选 SQLite", "- 论据：零运维；单机足够；备份简单",
                     "**质询 → Sol**（阻塞）：“必须上 Postgres”——没有并发证据", "**继续追问 iss_2**",
                     "**答辩 iss_1**（坚持）：见基准", "**裁决**：用 SQLite", "- 保留分歧（Sol）：并发", "- 需要你拍板"):
            self.assertIn(part, p["body"])
        self.assertNotIn("```", p["body"])
        self.assertNotIn("读完了", p["body"])
        self.assertIsNone(p["handoff"])
        self.assertEqual(first_paragraph("## 结论\n\n可以上线。\n\n细节"), "结论")

    def test_brief_variants(self):
        sections = [Segment("request", "请评估", ["m1"]), Segment("debate", "结束前调用 debate_position 提交立场。用上面的工具提交", [])]
        md = render("桌", {"id": "outside", "name": "外部顾问"}, sections, ROSTER, debating=True, phase="challenge",
                    handoff="本轮属于接力或讨论任务，宿主会按任务顺序交给下一位")
        self.assertIn("在回复末尾写 position 块提交立场", md)
        self.assertIn("```challenge\ntarget:", md)
        self.assertNotIn("debate_", md)
        self.assertNotIn("```handoff", md)
        self.assertIn("不需要写交付块：本轮属于接力或讨论任务", md)
        self.assertNotIn("- 用户（user）", md)
        md = render("桌", {"id": "outside", "name": "外部顾问"}, sections[:1], ROSTER, handoff="各自作答模式只回复用户")
        self.assertNotIn("```handoff", md)
        brief = with_task(
            render("桌", {"id": "outside", "name": "外部顾问"}, sections[:1], ROSTER),
            "[指挥者派单 · 重试 · 任务 task0 · 第 1/3 轮]\n\n目标：读代码\n交流：你可以直接和 sol 交流\n"
            "      超出后，把问题写进报告，或用 ask_conductor 交给指挥者。\n完成后调用 task_report：status=done",
            "review",
        )
        self.assertIn("## 指挥者派给你的任务\n\n[指挥者派单 · 重试 · 任务 task0 · 第 1/3 轮]\n目标：读代码", brief)
        for gone in ("task_report", "ask_conductor", "交流：", "```handoff"):
            self.assertNotIn(gone, brief)
        self.assertIn("```report\nstatus: done", brief)
        self.assertIn("approved: yes", brief)
        self.assertLess(brief.index("## 指挥者派给你的任务"), brief.index("## 本次交给你的内容"))
        self.assertEqual(brief.count("## 回复要求"), 1)


class ManualSeatFlow(unittest.IsolatedAsyncioTestCase):
    call = platform.Platform.call

    async def asyncSetUp(self):
        await platform.Platform.asyncSetUp(self)
        self.runs = []
        runs = self.runs

        class Native:
            def __init__(self, vendor, cwd, *args):
                self.cwd = str(cwd)
                self.model = self.sid = None
                self.proc = SimpleNamespace(pid=1000, returncode=None)

            async def start(self):
                pass

            async def setup(self, sid, model, writable):
                self.sid, self.model, self.reported_cwd = sid or "native-fixture", model, self.cwd
                return self.sid

            async def run(self, text, update, approve):
                runs.append(text)
                await update("started", "native-turn")
                return "已复核"

            async def cancel(self):
                pass

            async def close(self):
                self.proc.returncode = 0

        def factory(vendor, cwd, url=None, token=None):
            return ManualSeat(cwd, url, token) if vendor == "manual" else Native(vendor, cwd)

        self.host.f.factory = factory
        p = await self.call(
            "POST",
            "members",
            {"id": "outside", "name": "外部顾问", "vendor": "manual", "model": "anything", "description": "第二意见"},
            code=201,
        )
        self.assertEqual((p["vendor"], p["model"]), ("manual", "manual"))
        await self.call("POST", "rooms/r/members", {"memberId": "outside"}, code=201)

    async def ask(self, name, body, recipients=("outside",)):
        await self.call(
            "POST",
            "rooms/r/messages",
            {"clientMessageId": name, "mode": "direct", "recipients": list(recipients), "body": body},
            code=202,
        )
        key = self.s.message("r", name)["deliveryRecords"]["outside"]["turnKey"]
        self.q.recovering = False
        self.q.kick()
        for _ in range(250):
            entry = self.host.f.peers.get(("r", "outside"))
            if entry and entry[0].waiting:
                return key, entry[0]
            await asyncio.sleep(0.02)
        self.fail("manual seat never started waiting")

    async def wait_for(self, check):
        for _ in range(250):
            if check():
                return
            await asyncio.sleep(0.02)
        self.fail("condition not reached")

    async def test_brief_reply_and_handoff(self):
        key, _ = await self.ask("ask", "请评估重试方案")
        md = (await self.call("GET", f"rooms/r/turns/{key}/context"))["text"]
        self.assertTrue(md.startswith("# room · 交给「外部顾问」"))
        for part in ("## 本次交给你的内容\n\n请评估重试方案", "- 职责：第二意见", "```handoff", "- Sol"):
            self.assertIn(part, md)
        self.assertNotIn("send_message", md)
        member = next(m for m in (await self.call("GET", "rooms/r"))["members"] if m["id"] == "outside")
        self.assertEqual(member["status"], "awaitingReply")

        reply = "建议加入幂等键。\n\n```handoff\nto: Sol\nnote: 请复核断网场景\n```\n"
        endpoint = "rooms/r/members/outside/manual-reply"
        preview = await self.call("POST", endpoint, {"turnKey": key, "body": reply, "dryRun": True})
        self.assertEqual(preview["body"], "建议加入幂等键。")
        self.assertEqual(
            preview["handoff"],
            {
                "to": ["sol"],
                "note": "请复核断网场景",
                "intent": "talk",
                "unknown": [],
                "source": "block",
                "deliver": True,
                "reason": None,
            },
        )
        self.assertFalse(preview["accepted"])
        await self.call("POST", endpoint, {"turnKey": "other", "body": reply}, code=409)
        self.assertTrue((await self.call("POST", endpoint, {"turnKey": key, "body": reply}))["accepted"])
        await self.call("POST", endpoint, {"turnKey": key, "body": reply}, code=409)

        await self.wait_for(lambda: self.runs)
        answer = self.s.message("r", key)
        self.assertEqual((answer["state"], answer["body"]), ("done", "建议加入幂等键。"))
        sent = [
            m
            for m in self.s.messages("r")
            if m["authorId"] == "outside" and m["id"] != key
        ]
        self.assertEqual([(m["body"], m["replyToId"], m["to"]) for m in sent], [("请复核断网场景", key, ["sol"])])
        self.assertIn("建议加入幂等键。", self.runs[0])

    async def test_override_and_no_delivery(self):
        key, _ = await self.ask("ask", "第二个问题")
        endpoint = "rooms/r/members/outside/manual-reply"
        body = "回答完毕。\n交给：@Sol"
        preview = await self.call(
            "POST", endpoint, {"turnKey": key, "body": body, "dryRun": True, "handoff": {"to": ["carbon"], "note": "看看"}}
        )
        self.assertEqual((preview["handoff"]["to"], preview["handoff"]["source"]), (["carbon"], "override"))
        result = await self.call("POST", endpoint, {"turnKey": key, "body": body, "deliver": False})
        self.assertEqual((result["handoff"]["to"], result["handoff"]["deliver"]), (["sol"], False))
        await self.wait_for(lambda: self.s.message("r", key)["state"] == "done")
        self.assertEqual(self.s.message("r", key)["body"], "回答完毕。")
        self.assertFalse([m for m in self.s.messages("r") if m["authorId"] == "outside" and m["id"] != key])
        self.assertFalse(self.runs)

    async def test_handoff_block_can_challenge_and_the_answer_comes_back(self):
        """交付块写 intent: 质疑 时按成员点名发出；Sol 的回应交回席位，席位再等一次转交，结论交回用户。"""
        key, _ = await self.ask("challenge-ask", "缓存方案怎么定？")
        endpoint = "rooms/r/members/outside/manual-reply"
        reply = "我倾向版本号校验。\n\n```handoff\nto: Sol\nintent: 质疑\n```"
        preview = await self.call("POST", endpoint, {"turnKey": key, "body": reply, "dryRun": True})
        self.assertEqual((preview["handoff"]["intent"], preview["handoff"]["deliver"]), ("challenge", True))
        # 只改方式、不改收件人：沿用交付块里的收件人和说明。
        switched = await self.call(
            "POST", endpoint, {"turnKey": key, "body": reply, "dryRun": True, "handoff": {"intent": "ask"}}
        )
        self.assertEqual((switched["handoff"]["intent"], switched["handoff"]["source"]), ("ask", "override"))
        self.assertEqual(switched["handoff"]["to"], ["sol"])
        cancelled = await self.call(
            "POST", endpoint, {"turnKey": key, "body": reply, "dryRun": True, "handoff": {"to": [], "intent": "ask"}}
        )
        self.assertEqual(cancelled["handoff"]["to"], [])
        await self.call("POST", endpoint, {"turnKey": key, "body": reply}, code=200)

        follow = await self.waiting(previous=key)
        call = next(m for m in self.s.messages("r") if m["authorId"] == "outside" and (m.get("meta") or {}).get("call"))
        self.assertEqual(call["meta"]["call"]["intent"], "challenge")
        self.assertEqual((call["body"], call["to"]), ("请回应上面这条回复里对你的质疑。", ["sol"]))
        answer = next(m for m in self.s.messages("r") if (m.get("meta") or {}).get("callReply"))
        self.assertEqual((answer["authorId"], answer["to"], answer["body"]), ("sol", ["outside"], "已复核"))
        brief = (await self.call("GET", f"rooms/r/turns/{follow}/context"))["text"]
        self.assertIn("## 成员之间的往来", brief)
        self.assertIn("Sol 回应了你的质疑", brief)
        self.assertIn("在回复末尾再写一个交付块", brief)
        self.assertNotIn("send_message", brief)
        await self.call("POST", endpoint, {"turnKey": follow, "body": "接受，结论是版本号校验。"}, code=200)
        await self.wait_for(lambda: self.s.message("r", follow)["state"] == "done")
        done = self.s.message("r", follow)
        self.assertEqual((done["to"], done["meta"]["callFollowUp"]["with"]), (["user"], "sol"))

    async def test_cancel_while_waiting(self):
        key, peer = await self.ask("ask", "会被取消")
        status = await self.call("POST", "rooms/r/members/outside/cancel-turn", {"turnKey": key})
        self.assertTrue(status["cancelled"])
        await self.wait_for(lambda: not peer.waiting)
        await self.call("POST", "rooms/r/members/outside/manual-reply", {"turnKey": key, "body": "迟到的回复"}, code=409)

    async def waiting(self, previous=None):
        """Wait until the manual seat waits on a turn other than `previous`; returns its turn key."""
        for _ in range(400):
            entry = self.host.f.peers.get(("r", "outside"))
            row = self.q.active.get(("r", "outside"))
            if entry and entry[0].waiting and row and row["reply"] != previous:
                return row["reply"]
            await asyncio.sleep(0.02)
        self.fail("manual seat never started waiting")

    async def test_waiting_seat_frees_its_slot_and_shows_in_attention(self):
        self.q.settings.patch({"maxParallel": 1}, self.q.settings.get()["etag"])
        key, _ = await self.ask("ask", "需要外部意见")
        await self.call(
            "POST",
            "rooms/r/messages",
            {"clientMessageId": "s1", "mode": "direct", "recipients": ["sol"], "body": "顺便看下日志"},
            code=202,
        )
        self.q.kick()
        await self.wait_for(lambda: self.runs)
        self.assertIn("顺便看下日志", self.runs[0])
        feed = await self.call("GET", "attention?roomId=r")
        item = next(i for i in feed["items"] if i["kind"] == "manual_reply")
        self.assertEqual((item["memberId"], item["messageId"], item["priority"]), ("outside", key, 1))
        self.assertEqual((item["title"], feed["counts"]["manualReplies"]), ("等你转交：外部顾问", 1))
        self.assertTrue(item["createdAt"])
        await self.call("POST", "rooms/r/members/outside/manual-reply", {"turnKey": key, "body": "好"})
        await self.wait_for(lambda: self.s.message("r", key)["state"] == "done")
        feed = await self.call("GET", "attention?roomId=r")
        self.assertFalse([i for i in feed["items"] if i["kind"] == "manual_reply"])
        sources = [
            json.loads(v[0]).get("source")
            for v in self.s.sql.execute("SELECT data_json FROM events WHERE type='attention.updated'")
        ]
        self.assertGreaterEqual(sources.count("member.updated"), 2)

    async def test_debate_blocks_are_recorded(self):
        endpoint = "rooms/r/members/outside/manual-reply"
        await self.call(
            "POST",
            "rooms/r/messages",
            {
                "clientMessageId": "d1",
                "mode": "discuss",
                "recipients": ["outside", "sol"],
                "body": "本地存储选 SQLite 还是 Postgres？",
                "discussion": {"depth": "quick", "moderator": "carbon"},
            },
            code=202,
        )
        self.q.recovering = False
        self.q.kick()
        key = await self.waiting()
        md = (await self.call("GET", f"rooms/r/turns/{key}/context"))["text"]
        self.assertIn("```position\nstance:", md)
        self.assertNotIn("debate_position", md)
        self.assertNotIn("```handoff", md)
        reply = "我选 SQLite。\n\n```position\nstance: 选 SQLite\narguments: 零运维; 单机足够\nconfidence: 0.8\n```"
        preview = await self.call("POST", endpoint, {"turnKey": key, "body": reply, "dryRun": True})
        self.assertEqual((preview["debate"]["phase"], preview["debate"]["position"]["ok"], preview["problems"]), ("position", True, []))
        self.assertIn("**立场**（置信度 0.80）：选 SQLite", preview["body"])
        bad = await self.call(
            "POST", endpoint, {"turnKey": key, "body": reply + "\n```challenge\ntarget: Sol\nobjection: x\n```", "dryRun": True}
        )
        self.assertEqual(bad["debate"]["challenges"][0]["problem"], "只有质询阶段可以提出质询")
        done = await self.call("POST", endpoint, {"turnKey": key, "body": reply})
        self.assertEqual(done["applied"], ["立场已记录"])
        position = self.s.obj("task", "r", "current")["debate"]["positions"]["outside"]
        self.assertEqual((position["stance"], position["confidence"], position.get("inferred")), ("选 SQLite", 0.8, None))

        second = await self.waiting(previous=key)
        md = (await self.call("GET", f"rooms/r/turns/{second}/context"))["text"]
        self.assertIn("```challenge\ntarget:", md)
        challenge = "Sol 没给依据。\n\n```challenge\ntarget: Sol\nclaim: 已复核\nobjection: 没有给出任何依据\nseverity: major\n```"
        preview = await self.call("POST", endpoint, {"turnKey": second, "body": challenge, "dryRun": True})
        self.assertEqual((preview["debate"]["challenges"][0]["targetId"], preview["debate"]["challenges"][0]["ok"]), ("sol", True))
        nobody = await self.call(
            "POST", endpoint, {"turnKey": second, "body": challenge.replace("target: Sol", "target: 无名氏"), "dryRun": True}
        )
        self.assertEqual(nobody["problems"], ["质询对象“无名氏”不在本桌"])
        result = await self.call("POST", endpoint, {"turnKey": second, "body": challenge})
        self.assertEqual(result["applied"], ["质询已记录"])
        issues = self.s.obj("task", "r", "current")["debate"]["issues"]
        self.assertEqual([(i["raisedBy"], i["target"], i["objection"]) for i in issues], [("outside", "sol", "没有给出任何依据")])

    async def test_restart_requeues_a_waiting_turn(self):
        self.q.wake_scribe = lambda room: None
        with self.s.transaction():
            self.s.post("r", "user", "重启前的问题", mid="old", mode="direct")
            key = self.s.enqueue("r", "old", "outside", None)
            row = self.s.sql.execute("SELECT id FROM host_work WHERE reply=?", (key,)).fetchone()
            transition(self.s, row["id"], "preparing", expected="queued")
            self.s.post("r", "outside", "", mid=key, reply_to="old", state="streaming")
            transition(self.s, row["id"], "working")
        self.q.recovering = True
        await self.q.recover()
        self.assertEqual(await self.waiting(), key)
        self.assertEqual(self.s.message("r", key)["state"], "streaming")
        await self.call("POST", "rooms/r/members/outside/manual-reply", {"turnKey": key, "body": "重启后补上的回复"})
        await self.wait_for(lambda: self.s.message("r", key)["state"] == "done")

    async def test_profile_settings_and_catalog(self):
        catalog = await self.call("GET", "host/runtimes/manual/models")
        self.assertEqual(catalog["models"], ["manual"])
        settings = await self.call("GET", "rooms/r/members/outside/settings")
        self.assertEqual((settings["effective"]["accessMode"], settings["permission"]["preset"]), ("read-only", "readOnly"))
        options = await self.call("GET", "host/runtimes/manual/models/manual/options")
        available = {p["id"]: p["available"] for p in options["permissionPresets"]}
        self.assertEqual(available, {"readOnly": True, "askFirst": False, "autoRules": False, "handsOff": False, "fullAccess": False})
        self.assertIn("members.manualSeat", (await self.call("GET", "capabilities"))["features"])
        await self.call("POST", "rooms/r/members/sol/manual-reply", {"turnKey": "x", "body": "y"}, code=409)


class ManualSeatOrchestrated(unittest.IsolatedAsyncioTestCase):
    call = platform.Platform.call
    asyncSetUp = platform.Platform.asyncSetUp

    async def test_task_report_from_a_pasted_reply(self):
        outer = self
        done = asyncio.Event()

        class Conductor:
            def __init__(self, vendor, cwd, url, token):
                self.proc = SimpleNamespace(pid=100, returncode=None)
                self.token = token

            async def start(self):
                pass

            async def setup(self, sid, model, writable):
                self.model, self.sid = model, sid or "thread-" + self.token[:12]
                self.applied = {"accessMode": "workspace-write" if writable else "read-only"}
                return self.sid

            async def rpc(self, name, args):
                _, reply = await outer.host.mcp.handle_jsonrpc(
                    {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}},
                    authorization="Bearer " + self.token,
                )
                outer.assertFalse(reply["result"]["isError"], reply["result"])

            async def run(self, text, update, approve):
                await update("started", "native-turn")
                state = outer.host.orchestrator.e.page("r")["runs"][0]
                if state["state"] == "compiling":
                    return json.dumps(example("outside"))
                if not state["totalTaskCount"]:
                    return ""
                r = outer.host.orchestrator.e.get("r", state["id"])
                if r["tasks"][0]["state"] == "planned":
                    await self.rpc("assign", {"task": "task0"})
                elif r["tasks"][0]["state"] == "done":
                    await self.rpc("finish", {"summary": "Verified"})
                    done.set()
                return ""

            async def cancel(self):
                pass

            async def close(self):
                self.proc.returncode = 0

        def factory(vendor, cwd, url=None, token=None):
            return ManualSeat(cwd, url, token) if vendor == "manual" else Conductor(vendor, cwd, url, token)

        self.host.f.factory = factory
        await self.call("POST", "members", {"id": "outside", "name": "外部顾问", "vendor": "manual", "model": "manual"}, code=201)
        await self.call("POST", "rooms/r/members", {"memberId": "outside"}, code=201)
        self.q.recovering = False
        value = await self.call(
            "POST",
            "rooms/r/messages",
            {"mode": "orchestrate", "clientMessageId": "o1", "body": "read", "orchestrate": {"autoStart": True}},
            code=202,
        )
        key = None
        for _ in range(600):
            entry = self.host.f.peers.get(("r", "outside"))
            row = self.q.active.get(("r", "outside"))
            if entry and getattr(entry[0], "waiting", False) and row:
                key = row["reply"]
                break
            await asyncio.sleep(0.03)
        self.assertIsNotNone(key, "the orchestrator never handed the task to the manual seat")
        md = (await self.call("GET", f"rooms/r/turns/{key}/context"))["text"]
        self.assertIn("## 指挥者派给你的任务", md)
        self.assertIn("```report\nstatus: done", md)
        self.assertNotIn("task_report", md)
        endpoint = "rooms/r/members/outside/manual-reply"
        reply = "读完了，没有问题。\n\n```report\nstatus: done\nsummary: Read complete\n```\n交给：Sol"
        preview = await self.call("POST", endpoint, {"turnKey": key, "body": reply, "dryRun": True})
        self.assertEqual(
            (preview["task"]["taskId"], preview["report"]["status"], preview["report"]["source"]), ("task0", "done", "block")
        )
        self.assertEqual(preview["handoff"]["reason"], "这是指挥者派的任务，结果交给指挥者，由它安排下一步")
        self.assertFalse(preview["handoff"]["deliver"])
        override = await self.call(
            "POST", endpoint, {"turnKey": key, "body": "只有正文", "dryRun": True, "report": {"status": "blocked"}}
        )
        self.assertEqual((override["report"]["status"], override["report"]["summary"]), ("blocked", "只有正文"))
        result = await self.call("POST", endpoint, {"turnKey": key, "body": reply})
        self.assertEqual(result["applied"], ["任务报告已记录"])
        await asyncio.wait_for(done.wait(), 18)
        run = await self.call("GET", "rooms/r/runs/" + value["run"]["id"])
        self.assertEqual((run["state"], run["tasks"][0]["report"]["summary"]), ("done", "Read complete"))


if __name__ == "__main__":
    unittest.main()
