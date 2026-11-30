"""Debate protocol for discuss mode: blind positions, cross challenges, rebuttals and a moderated verdict."""

import json
import tempfile
import unittest
from pathlib import Path

from room_server.approval_rules import READ_TOOLS
from room_server.debate import SAFETY_ROUNDS, debate_budget, debate_options
from room_server.fleet import Conflict
from room_server.http_api import create_default_server
from room_server.ledger import MEMBERS
from room_server.mcp_tools import TOOLS_CATALOG
from room_server.work_state import transition

QUESTION = "桌面端本地存储选 SQLite 还是 Postgres？"


class Debate(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name)
        self.h = create_default_server(self.path / "db.sqlite3", port=0, native_projects=False)
        self.addCleanup(self.h.db.close)
        self.s, self.db, self.q = self.h.s, self.h.db, self.h.q
        self.db.upsert_project(project_id="p", name="test", path=str(self.path))
        self.db.create_room(room_id="r", project_id="p", name="room", member_ids=["sol", "carbon", "astra"])
        await self.h.start()
        self.addAsyncCleanup(self.h.stop)
        await self.q.recovery
        self.q.recovering = True
        self.q.wake_scribe = lambda room: None
        with self.s.transaction():
            for member in ("sol", "carbon", "astra"):
                self.s.bind("r", member, "fixture-" + member, MEMBERS[member]["model"])
        self.addCleanup(self.q.active.clear)

    # ------------------------------------------------------------------ helpers

    def ask(self, members, discussion):
        self.q.send(
            "r",
            {
                "clientMessageId": "q1",
                "mode": "discuss",
                "recipients": members,
                "body": QUESTION,
                "discussion": discussion,
            },
        )
        return self.task()

    def task(self):
        return self.s.obj("task", "r", "current")

    def work(self, source):
        rows = self.s.sql.execute("SELECT * FROM host_work WHERE room='r' AND source=? ORDER BY id", (source,))
        return {row["member"]: row for row in rows}

    def start(self, member, source):
        row = self.work(source)[member]
        with self.s.transaction():
            transition(self.s, row["id"], "preparing", expected="queued")
            self.s.post("r", member, "", mid=row["reply"], reply_to=source, state="streaming")
            self.q.trace.begin(
                "r",
                row["reply"],
                member,
                "message",
                source,
                self.q.member("r", member),
                self.h.f.workspace("r", member),
            )
            transition(self.s, row["id"], "working")
        self.q.active["r", member] = row
        return row

    async def finish(self, row, answer):
        await self.q.finish(row, answer, 0, MEMBERS[row["member"]]["model"])
        self.q.active.pop(("r", row["member"]), None)

    def fail(self, row):
        self.q._failed(row, "failed", "fixture failure")
        self.q.active.pop(("r", row["member"]), None)

    async def tool(self, member, name, args):
        return await self.h.mcp._execute_tool(name, args, "r", member)

    def events(self, kind):
        rows = self.s.sql.execute("SELECT payload FROM host_messages WHERE room='r' ORDER BY seq").fetchall()
        messages = [json.loads(r[0]) for r in rows]
        return [m for m in messages if (m.get("meta") or {}).get("type") == kind]

    def stamp(self, row):
        return self.s.message("r", row["reply"])["meta"]["debate"]

    # ------------------------------------------------------------------ tests

    def test_options_budget_and_tool_registration(self):
        members = ["sol", "carbon", "astra"]
        standard = debate_options({"depth": "standard"}, members, members)
        self.assertEqual(standard["moderator"], "sol")  # 没有局外人时由第一位参与者主持
        self.assertIsNone(standard["depth"])  # 旧客户端传来的深度不再限制轮数
        # 只剩防死循环的安全阀：3 ×（1 + 2 × 安全轮数）+ 裁决，深度不影响。
        self.assertEqual(debate_budget(members, standard), 3 * (1 + 2 * SAFETY_ROUNDS) + 1)
        self.assertEqual(debate_budget(members, debate_options({"depth": "deep"}, members, members)), 3 * (1 + 2 * SAFETY_ROUNDS) + 1)
        self.assertEqual(debate_budget(members, {"depth": None, "moderator": "user"}), 3 * (1 + 2 * SAFETY_ROUNDS))
        self.assertEqual(debate_options({}, ["sol"], members)["moderator"], "carbon")
        for bad in (
            {"depth": 99},
            {"depth": True},
            {"protocol": "vote"},
            {"moderator": "nobody"},
            {"devilsAdvocate": "maybe"},
            {"blind": "yes"},
        ):
            with self.assertRaises(ValueError, msg=bad):
                debate_options(bad, members, members)
        names = {t["name"] for t in TOOLS_CATALOG}
        for tool in ("debate_position", "debate_challenge", "debate_answer", "debate_verdict"):
            self.assertIn(tool, names)
            self.assertIn(tool, READ_TOOLS)

    async def test_blind_positions_cross_challenges_rebuttals_and_verdict(self):
        with self.assertRaises(Conflict):
            await self.tool("sol", "debate_position", {"stance": "不在讨论回合"})
        task = self.ask(["sol", "carbon"], {"depth": "quick"})
        debate = task["debate"]
        self.assertEqual(task["protocol"], "debate")
        self.assertEqual((debate["phase"], debate["round"], debate["moderator"]), ("position", 0, "astra"))
        self.assertEqual(task["handoffLimit"], 2 * (1 + 2 * SAFETY_ROUNDS) + 1)  # 只是安全阀，不是轮数上限
        self.assertEqual(set(self.work("q1")), {"sol", "carbon"})  # 立论并行派发
        start = self.events("discuss.start")[-1]
        self.assertEqual((start["meta"]["protocol"], start["meta"]["moderator"], start["meta"]["blind"]), ("debate", "astra", True))
        self.assertNotIn("最多", start["body"])
        self.assertNotIn("depth", start["meta"])

        # 立论：盲答
        sol = self.start("sol", "q1")
        carbon = self.start("carbon", "q1")
        await self.tool(
            "sol",
            "debate_position",
            {"stance": "用 SQLite：单机部署、零运维", "arguments": ["单用户"], "confidence": 0.7},
        )
        await self.finish(sol, "我主张 SQLite。")
        self.assertEqual(self.task()["debate"]["phase"], "position")  # carbon 还没交
        text, seen = self.q.prompt(carbon)
        self.assertIn(QUESTION, text)
        self.assertIn("[debate]", text)
        self.assertNotIn("预算", text)  # 不再告诉成员回合预算
        self.assertIn("不设轮数上限", text)
        self.assertNotIn(sol["reply"], text)
        self.assertNotIn("单机部署", text)
        hidden_seq = self.s.sql.execute(
            "SELECT seq FROM host_messages WHERE room='r' AND id=?", (sol["reply"],)
        ).fetchone()[0]
        self.assertLess(seen, hidden_seq)  # 被隐藏的立论不算已读
        with self.assertRaises(Conflict):
            await self.tool("carbon", "get_message", {"id": sol["reply"]})
        await self.tool("carbon", "debate_position", {"stance": "用 Postgres：并发写入与扩展", "confidence": 0.6})
        await self.finish(carbon, "我主张 Postgres。")
        self.assertEqual(self.stamp(sol)["stance"], "用 SQLite：单机部署、零运维")

        # 第 1 轮质询：交叉反驳
        debate = self.task()["debate"]
        self.assertEqual((debate["phase"], debate["round"], debate["advocate"]), ("challenge", 1, "sol"))
        source = debate["phaseSource"]
        self.assertEqual(self.s.message("r", source)["meta"]["type"], "debate.phase")
        self.assertEqual(set(self.work(source)), {"sol", "carbon"})
        sol_c = self.start("sol", source)
        carbon_c = self.start("carbon", source)
        # 进行中的讨论回合由宿主的阶段事件触发，但发言写给其他参与者——卡片上不能显示“交付给 system”。
        card = self.q.trace.card(self.q.trace._row("r", sol_c["reply"]))
        self.assertEqual((card["sourceAuthorId"], card["targetMemberIds"]), ("system", ["carbon"]))
        text, _ = self.q.prompt(carbon_c)
        self.assertIn(QUESTION, text)  # [request] 仍是原始问题，不是上一位的发言
        self.assertIn("用 SQLite：单机部署", text)  # 立场表
        self.assertIn(sol["reply"], text)  # 立论阶段结束后可以看到对方原文
        self.assertNotIn("[handoff]", text)
        self.assertIsNotNone(await self.tool("carbon", "get_message", {"id": sol["reply"]}))
        with self.assertRaises(ValueError):
            await self.tool("sol", "debate_challenge", {"target": "sol", "claim": "x", "objection": "y"})
        with self.assertRaises(Conflict):
            await self.tool("sol", "debate_answer", {"issueId": "iss_1", "outcome": "concede", "explanation": "好"})
        first = await self.tool(
            "sol",
            "debate_challenge",
            {
                "target": "carbon",
                "claim": "需要并发写入",
                "objection": "单用户桌面应用没有并发写入",
                "severity": "blocking",
            },
        )
        second = await self.tool(
            "carbon",
            "debate_challenge",
            {"target": "sol", "claim": "零运维", "objection": "备份与迁移仍需要运维", "severity": "minor"},
        )
        self.assertEqual((first["issueId"], second["issueId"]), ("iss_1", "iss_2"))
        await self.finish(sol_c, "反驳 carbon 的并发论点。")
        await self.finish(carbon_c, "反驳 sol 的零运维。")
        info = self.stamp(sol_c)
        self.assertEqual((info["phase"], info["round"], info["advocate"]), ("challenge", 1, True))
        self.assertEqual([c["target"] for c in info["challenges"]], ["carbon"])

        # 第 1 轮答辩：被质询的人逐条回应
        debate = self.task()["debate"]
        self.assertEqual((debate["phase"], debate["round"], debate["phaseMembers"]), ("rebuttal", 1, ["sol", "carbon"]))
        source = debate["phaseSource"]
        sol_r = self.start("sol", source)
        carbon_r = self.start("carbon", source)
        with self.assertRaises(ValueError):  # 坚持必须给出新论据
            await self.tool("sol", "debate_answer", {"issueId": "iss_2", "outcome": "defend", "explanation": "不同意"})
        with self.assertRaises(ValueError):  # 只能回应指向自己的争点
            await self.tool("sol", "debate_answer", {"issueId": "iss_1", "outcome": "concede", "explanation": "好"})
        await self.tool(
            "sol",
            "debate_answer",
            {"issueId": "iss_2", "outcome": "defend", "explanation": "备份只是复制一个文件", "evidence": "在线备份 API"},
        )
        await self.tool(
            "carbon",
            "debate_answer",
            {"issueId": "iss_1", "outcome": "concede", "explanation": "确实是单用户，没有并发写入"},
        )
        await self.tool(
            "carbon", "debate_position", {"stance": "改为支持 SQLite", "confidence": 0.8, "readyToConverge": True}
        )
        await self.tool("sol", "debate_position", {"stance": "用 SQLite", "confidence": 0.75, "readyToConverge": True})
        await self.finish(sol_r, "坚持：备份只是复制文件。")
        await self.finish(carbon_r, "让步：同意 SQLite。")
        info = self.stamp(carbon_r)
        self.assertEqual(
            info["answers"],
            [{"issueId": "iss_1", "outcome": "concede", "challenger": "sol", "challengeMessageId": sol_c["reply"]}],
        )
        self.assertEqual(info["confidence"], 0.8)
        self.assertTrue(info["ready"])

        # 全体可以收敛、没有未决的阻塞争点 → 主持人裁决（不是轮数用完）
        debate = self.task()["debate"]
        self.assertEqual(debate["phase"], "verdict")
        self.assertEqual({i["id"]: i["status"] for i in debate["issues"]}, {"iss_1": "resolved", "iss_2": "defended"})
        source = debate["phaseSource"]
        self.assertEqual(set(self.work(source)), {"astra"})
        astra = self.start("astra", source)
        card = self.q.trace.card(self.q.trace._row("r", astra["reply"]))
        self.assertEqual(card["targetMemberIds"], ["user"])  # 裁决写给你
        with self.assertRaises(Conflict):
            await self.tool("astra", "debate_position", {"stance": "主持人没有立场"})
        text, _ = self.q.prompt(astra)
        self.assertIn("已处理的争点", text)
        await self.tool(
            "astra",
            "debate_verdict",
            {
                "recommendation": "用 SQLite",
                "rationale": "单用户、零运维；备份成本可控",
                "consensus": ["单用户场景"],
                "dissent": [{"member": "carbon", "argument": "将来多端同步时需要服务端数据库"}],
                "confidence": 0.85,
                "needsUser": False,
            },
        )
        await self.finish(astra, "裁决：用 SQLite。")
        task = self.task()
        debate = task["debate"]
        self.assertEqual((debate["phase"], task["status"], task["holderId"]), ("done", "awaitingUser", "user"))
        self.assertTrue(task["criteria"][0]["done"])
        self.assertEqual((debate["usedTurns"], task["handoffs"]), (7, 7))
        self.assertEqual(self.s.message("r", astra["reply"])["to"], ["user"])
        self.assertEqual(self.stamp(astra)["verdict"]["recommendation"], "用 SQLite")
        done = self.events("debate.done")[-1]["meta"]
        self.assertFalse(done["needsUser"])
        self.assertEqual(done["escalated"], [])

    async def test_one_ready_member_cannot_close_and_blocking_issue_keeps_it_open(self):
        task = self.ask(["sol", "carbon"], {"depth": 4, "moderator": "user", "devilsAdvocate": "off"})
        self.assertEqual(task["handoffLimit"], 2 * (1 + 2 * SAFETY_ROUNDS))  # 由你裁决不占回合
        for member, stance, ready in (("sol", "方案 A", False), ("carbon", "方案 B", True)):
            row = self.start(member, "q1")
            await self.tool(member, "debate_position", {"stance": stance, "readyToConverge": ready})
            await self.finish(row, stance)

        # 第 1 轮：sol 提出阻塞争点，carbon 坚持
        debate = self.task()["debate"]
        self.assertIsNone(debate["advocate"])
        sol = self.start("sol", debate["phaseSource"])
        carbon = self.start("carbon", debate["phaseSource"])
        await self.tool(
            "sol",
            "debate_challenge",
            {"target": "carbon", "claim": "方案 B", "objection": "方案 B 忽略了离线场景", "severity": "blocking"},
        )
        await self.finish(sol, "质询 carbon。")
        await self.finish(carbon, "这轮没有要质询的。")
        debate = self.task()["debate"]
        self.assertEqual((debate["phase"], debate["phaseMembers"]), ("rebuttal", ["carbon"]))  # 只有被质询的人答辩
        carbon = self.start("carbon", debate["phaseSource"])
        await self.tool(
            "carbon",
            "debate_answer",
            {
                "issueId": "iss_1",
                "outcome": "defend",
                "explanation": "离线时写入本地队列，恢复后同步",
                "evidence": "offline_queue_test 通过",
            },
        )
        await self.finish(carbon, "坚持方案 B。")
        # 最后发言的 carbon 早已表示可以收敛，但阻塞争点未决、sol 也没表态 → 继续第 2 轮
        task = self.task()
        self.assertEqual((task["debate"]["phase"], task["debate"]["round"], task["status"]), ("challenge", 2, "running"))
        self.assertEqual(task["convergence"]["ready"], 1)

        # 第 2 轮：sol 继续追问同一争点，carbon 让步
        source = task["debate"]["phaseSource"]
        sol = self.start("sol", source)
        carbon = self.start("carbon", source)
        with self.assertRaises(ValueError):
            await self.tool("carbon", "debate_challenge", {"issueId": "iss_1", "objection": "不是我提的"})
        pressed = await self.tool(
            "sol", "debate_challenge", {"issueId": "iss_1", "objection": "同步冲突怎么解决？", "severity": "blocking"}
        )
        self.assertEqual(pressed, {"issueId": "iss_1", "status": "open"})
        await self.finish(sol, "继续追问。")
        await self.finish(carbon, "无。")
        debate = self.task()["debate"]
        self.assertEqual((debate["phase"], debate["round"], debate["phaseMembers"]), ("rebuttal", 2, ["carbon"]))
        carbon = self.start("carbon", debate["phaseSource"])
        await self.tool(
            "carbon", "debate_answer", {"issueId": "iss_1", "outcome": "concede", "explanation": "冲突合并确实没有方案"}
        )
        await self.finish(carbon, "让步。")
        debate = self.task()["debate"]
        self.assertEqual((debate["phase"], debate["round"]), ("challenge", 3))  # sol 仍未表态可以收敛
        self.assertEqual(debate["issues"][0]["status"], "resolved")

        # 第 3 轮：全体可以收敛、没有未决阻塞争点 → 提前进入裁决（由你裁决）
        source = debate["phaseSource"]
        sol = self.start("sol", source)
        carbon = self.start("carbon", source)
        await self.tool("sol", "debate_position", {"stance": "方案 A，接受离线队列", "readyToConverge": True})
        await self.finish(sol, "可以收敛。")
        await self.finish(carbon, "可以收敛。")
        task = self.task()
        self.assertEqual((task["debate"]["phase"], task["debate"]["round"], task["status"]), ("done", 3, "awaitingUser"))
        self.assertFalse(task["criteria"][0]["done"])
        self.assertTrue(self.events("debate.done")[-1]["meta"]["needsUser"])
        self.assertEqual(task["handoffs"], 10)

    async def test_failed_or_cancelled_member_abstains_and_empty_phase_halts(self):
        self.ask(["sol", "carbon"], {"depth": 2, "moderator": "astra"})
        sol = self.start("sol", "q1")
        await self.finish(sol, "我主张方案 A，理由是部署简单。")
        carbon = self.work("q1")["carbon"]
        await self.q.cancel("r", "carbon", expected=carbon["reply"])
        task = self.task()
        self.assertEqual((task["debate"]["phase"], task["status"]), ("challenge", "running"))
        self.assertTrue(task["debate"]["positions"]["sol"]["inferred"])  # 没调用工具时用正文兜底
        self.assertEqual(task["debate"]["turns"][carbon["reply"]]["state"], "cancelled")
        source = task["debate"]["phaseSource"]
        for member in ("sol", "carbon"):
            self.fail(self.start(member, source))
        # 本阶段没人发言成功：先自动重来一次，不打扰你。
        task = self.task()
        self.assertEqual((task["status"], task["debate"]["phase"], task["debate"]["round"]), ("running", "challenge", 1))
        retry = task["debate"]["phaseSource"]
        self.assertNotEqual(retry, source)
        self.assertTrue(self.s.message("r", retry)["meta"]["retry"])
        self.assertEqual(self.events("debate.halted"), [])
        for member in ("sol", "carbon"):
            self.fail(self.start(member, retry))
        task = self.task()
        self.assertEqual(task["status"], "awaitingUser")
        halted = self.events("debate.halted")[-1]
        self.assertEqual(halted["meta"]["taskId"], task["id"])
        self.assertIn("重试本阶段", halted["body"])
        self.assertEqual(task["debate"]["phase"], "challenge")
        # 「重试本阶段」：从中断的阶段重新开始。
        self.q.control("r", "retry", task["id"])
        task = self.task()
        self.assertEqual((task["status"], task["debate"]["phase"]), ("running", "challenge"))
        again = task["debate"]["phaseSource"]
        self.assertNotIn(again, (source, retry))
        self.assertEqual(set(self.work(again)), {"sol", "carbon"})
        with self.assertRaises(Conflict):
            self.q.control("r", "retry", task["id"])  # 没有中断时不能重试

    async def test_rounds_continue_while_progress_and_stop_when_stalled(self):
        """不设轮数上限：每轮有新进展就继续；双方只是重复追问 / 坚持时交给主持人裁决。"""
        self.ask(["sol", "carbon"], {"moderator": "astra", "devilsAdvocate": "off"})
        for member in ("sol", "carbon"):
            row = self.start(member, "q1")
            await self.tool(member, "debate_position", {"stance": member + " 的方案", "confidence": 0.6})
            await self.finish(row, member + " 的方案")
        for round_no in (1, 2, 3):
            debate = self.task()["debate"]
            self.assertEqual((debate["phase"], debate["round"]), ("challenge", round_no))
            sol = self.start("sol", debate["phaseSource"])
            carbon = self.start("carbon", debate["phaseSource"])
            # 每轮都提出新的重要争点 → 有进展，继续（旧的 2 轮深度上限已经不存在）
            await self.tool(
                "sol",
                "debate_challenge",
                {"target": "carbon", "claim": f"论点 {round_no}", "objection": f"第 {round_no} 个新问题", "severity": "major"},
            )
            await self.finish(sol, "质询。")
            await self.finish(carbon, "没有新的实质分歧。")
            debate = self.task()["debate"]
            self.assertEqual((debate["phase"], debate["round"]), ("rebuttal", round_no))
            carbon = self.start("carbon", debate["phaseSource"])
            await self.tool(
                "carbon",
                "debate_answer",
                {"issueId": f"iss_{round_no}", "outcome": "defend", "explanation": "坚持原方案，理由如下：" + "证据" * 20},
            )
            await self.finish(carbon, "坚持。")
        # 第 4 轮：sol 只是把旧争点再追问一遍，carbon 继续坚持 → 没有新进展 → 主持人裁决
        debate = self.task()["debate"]
        self.assertEqual((debate["phase"], debate["round"]), ("challenge", 4))
        sol = self.start("sol", debate["phaseSource"])
        carbon = self.start("carbon", debate["phaseSource"])
        await self.tool("sol", "debate_challenge", {"issueId": "iss_3", "objection": "还是不成立", "severity": "major"})
        await self.finish(sol, "继续追问。")
        await self.finish(carbon, "无。")
        debate = self.task()["debate"]
        carbon = self.start("carbon", debate["phaseSource"])
        await self.tool(
            "carbon",
            "debate_answer",
            {"issueId": "iss_3", "outcome": "defend", "explanation": "仍然坚持，补充理由：" + "证据" * 20},
        )
        await self.finish(carbon, "坚持。")
        debate = self.task()["debate"]
        self.assertEqual((debate["phase"], debate["phaseMembers"]), ("verdict", ["astra"]))

    async def test_handoff_is_refused_inside_a_debate(self):
        self.ask(["sol", "carbon"], {"depth": 1})
        self.start("sol", "q1")
        with self.assertRaises(Exception) as caught:
            await self.tool("sol", "handoff", {"to": "carbon", "reason": "交给你"})
        self.assertEqual(getattr(caught.exception, "code", None), "debate_protocol")


if __name__ == "__main__":
    unittest.main()
