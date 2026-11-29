"""参考实现的单元测试。

运行（仓库根目录）：python -m unittest discover -s orchestrator/reference -v
"""

import json
import unittest

import plan as plans
from engine import SAFETY_ROUNDS, Run, ToolError
from simulate import DEFAULT_PLAN, ROSTER, Simulation

PEOPLE = {"a": "A", "b": "B", "c": "C", "d": "D"}


def task(tid, owner, deps=(), *, kind="implement", access="write", workspace=None, worktree="inherit",
         acceptance=None, cycle=False, desktop=False):
    return {"id": tid, "title": tid, "owner": owner, "kind": kind, "dependsOn": list(deps), "access": access,
            "workspace": workspace, "worktree": worktree, "acceptanceCheckId": acceptance,
            "computerUse": desktop, "inCycle": cycle, "instruction": "", "addedBy": "user"}


def make_plan(tasks, **extra):
    plan = {"version": 1, "source": "", "goal": "", "deliverables": [], "doneWhen": [], "roles": [],
            "tasks": tasks, "channels": [], "cycle": None, "reports": [], "checkpoints": [],
            "supervision": {"stallMinutes": 20, "followUpMinutes": 15, "maxNudges": 2},
            "budget": {"maxTurns": 40, "maxMinutes": 600, "maxParallel": 3},
            "worktreeMode": "auto", "readOnlyObserve": False, "proposedCheckCommands": [], "templateId": None,
            "locks": [], "assumptions": [], "questions": []}
    plan.update(extra)
    return plan


def channel(members, rounds, scope="perIteration"):
    return {"id": "ab", "members": members, "rounds": rounds, "scope": scope, "purpose": ""}


class PlanTests(unittest.TestCase):
    def test_example_plan_is_valid(self):
        plan = json.loads(DEFAULT_PLAN.read_text(encoding="utf-8"))
        self.assertEqual(plans.validate(plan, ROSTER), [])

    def test_reports_unknown_owner_missing_dependency_and_loops(self):
        plan = make_plan([task("x", "zz"), task("y", "a", ["missing"]), task("p", "a", ["q"]), task("q", "b", ["p"])])
        problems = "\n".join(plans.validate(plan, PEOPLE))
        self.assertIn("zz", problems)
        self.assertIn("missing", problems)
        self.assertIn("成环", problems)

    def test_conductor_cannot_change_locked_fields_but_user_can(self):
        plan = make_plan([task("x", "a")], locks=["tasks.x.owner"])
        reassign = [{"op": "set", "path": "tasks.x.owner", "value": "b"}]
        with self.assertRaises(plans.LockedError):
            plans.apply_patch(plan, reassign, actor="conductor", roster=PEOPLE)
        with self.assertRaises(plans.LockedError):  # 删掉整个任务同样会碰到锁
            plans.apply_patch(plan, [{"op": "remove", "path": "tasks.x"}], actor="conductor", roster=PEOPLE)
        changed = plans.apply_patch(plan, reassign, actor="user", roster=PEOPLE)
        self.assertEqual(changed["tasks"][0]["owner"], "b")
        self.assertEqual(changed["version"], 2)
        self.assertEqual(plan["tasks"][0]["owner"], "a")  # 原安排不变

    def test_conductor_may_add_a_helper_task(self):
        plan = make_plan([task("x", "a")], locks=["tasks.x.owner"])
        helper = task("helper", "b", ["x"], kind="read", access="read-only")
        changed = plans.apply_patch(plan, [{"op": "add", "path": "tasks", "value": helper}], actor="conductor", roster=PEOPLE)
        self.assertEqual([t["id"] for t in changed["tasks"]], ["x", "helper"])


class EngineTests(unittest.TestCase):
    def test_channel_rounds_are_enforced(self):
        plan = make_plan([task("x", "a", workspace="w1"), task("y", "b", workspace="w2")], channels=[channel(["a", "b"], 2)])
        run = Run(plan, PEOPLE)
        pairs = [("a", "b"), ("b", "a"), ("a", "b"), ("b", "a"), ("a", "b")]
        self.assertEqual([run.peer_message(s, t, "hi")[0] for s, t in pairs], [True, True, True, True, False])
        self.assertIn("channel.limit", [e["kind"] for e in run.drain()])
        self.assertFalse(run.peer_message("a", "c", "hi")[0])  # a 和 c 之间没有渠道

    def test_unlimited_rounds_still_have_a_safety_cap(self):
        run = Run(make_plan([task("x", "a")], channels=[channel(["a", "b"], None, "total")]), PEOPLE)
        sent = sum(run.peer_message(*(("a", "b") if i % 2 == 0 else ("b", "a")), "m")[0] for i in range(SAFETY_ROUNDS * 2 + 3))
        self.assertEqual(sent, SAFETY_ROUNDS * 2)

    def test_downstream_waits_until_peer_messages_are_read(self):
        plan = make_plan([task("x", "a", workspace="w1"), task("y", "b", workspace="w2"), task("t", "c", ["x", "y"], kind="test")],
                         channels=[channel(["a", "b"], 2)])
        run = Run(plan, PEOPLE)
        run.call("assign", task="x")
        run.call("assign", task="y")
        run.peer_message("a", "b", "接口改了")
        run.report("x", "done", "ok")
        run.report("y", "done", "ok")
        self.assertEqual(run.ready(), [])  # b 还没读 a 的消息
        run.read_messages("b")
        self.assertEqual(run.ready(), ["t"])

    def test_writers_in_the_same_directory_are_serialized(self):
        plan = make_plan([task("x", "a", workspace="server"), task("y", "b", workspace="server/room_server"),
                          task("z", "c", workspace="client")])
        run = Run(plan, PEOPLE)
        run.call("assign", task="x")
        with self.assertRaises(ToolError):
            run.call("assign", task="y")
        run.call("assign", task="z")  # 不同目录可以并行

    def test_git_worktree_allows_overlapping_writes_unless_serialized(self):
        plan = make_plan([task("x", "a", workspace="server"), task("y", "b", workspace="server/room_server")])
        run = Run(plan, PEOPLE, git_available=True)
        run.call("assign", task="x")
        run.call("assign", task="y")  # Git + auto worktree 允许隔离并行

        ser_plan = make_plan(
            [task("x", "a", workspace="server"), task("y", "b", workspace="server/room_server")],
            worktreeMode="serialize",
        )
        ser_run = Run(ser_plan, PEOPLE, git_available=True)
        ser_run.call("assign", task="x")
        with self.assertRaises(ToolError):
            ser_run.call("assign", task="y")

    def test_observe_mode_rejects_write_tasks(self):
        plan = make_plan([task("x", "a", access="write")], readOnlyObserve=True)
        problems = "\n".join(plans.validate(plan, PEOPLE))
        self.assertIn("只读观察模式", problems)

    def test_open_discussion_run_check_and_external_busy(self):
        plan = make_plan(
            [task("x", "a", workspace="w1"), task("y", "b", workspace="w2")],
            proposedCheckCommands=[{"id":"flutter","label":"测试","argv":["flutter","test"],"workspace":"client"}],
        )
        run = Run(plan, PEOPLE, external_busy=lambda m: m == "a")
        with self.assertRaises(ToolError):
            run.call("assign", task="x")  # a 正被另一个并发 Run 占用
        disc = run.call("open_discussion", members=["a", "b"], topic="接口分页", rounds=2)
        self.assertEqual(disc["state"], "active")
        # 未经设备用户授予时，提案命令不应自动免审
        unapproved = run.call("run_check", command="flutter test", workspace="client")
        self.assertFalse(unapproved["preApproved"])
        run.confirm_checks(["flutter"])
        chk = run.call("run_check", command="flutter test", workspace="client")
        self.assertTrue(chk["preApproved"])
        self.assertTrue(chk["passed"])

    def test_structured_check_reference_and_scoped_grant(self):
        p=make_plan([task("x","a",acceptance="missing")],proposedCheckCommands=[{"id":"one","argv":["tool","two words"],"workspace":"client","label":"test"}])
        self.assertTrue(plans.validate(p,PEOPLE))
        p["tasks"][0]["acceptanceCheckId"]="one"
        run=Run(p,PEOPLE)
        run.confirm_checks(["one"])
        self.assertFalse(run.tool_run_check(["tool","two words"],workspace="server")["preApproved"])
        self.assertTrue(run.tool_run_check(["tool","two words"],workspace="client")["preApproved"])

    def test_computer_use_is_exclusive(self):
        plan = make_plan([task("x", "a", access="read-only", desktop=True), task("y", "b", access="read-only", desktop=True)])
        run = Run(plan, PEOPLE)
        run.call("assign", task="x")
        with self.assertRaises(ToolError):
            run.call("assign", task="y")

    def test_stall_follow_up_then_escalation(self):
        run = Run(make_plan([task("x", "a")]), PEOPLE)
        run.drain()
        run.call("assign", task="x")
        run.tick(21)
        self.assertEqual([e["kind"] for e in run.drain()], ["task.stalled"])
        run.call("message", to=["a"], text="进展如何？", kind="followUp", wake=True)
        run.tick(30)
        self.assertEqual(run.drain(), [])  # 催过之后按 followUpMinutes（15 分钟）复查
        run.tick(37)
        self.assertEqual([e["kind"] for e in run.drain()], ["task.stalled"])
        run.call("message", to=["a"], text="还卡着吗？", kind="followUp", wake=True)
        run.tick(53)
        self.assertEqual([e["kind"] for e in run.drain()], ["task.escalated"])
        self.assertTrue(run.user_items)

    def test_iteration_limit_needs_the_user(self):
        plan = make_plan(
            [task("d", "a", kind="design", workspace="docs", cycle=True), task("t", "b", ["d"], kind="test", cycle=True)],
            doneWhen=[{"id": "tests", "kind": "testsPass", "member": None, "text": "测试通过"}],
            cycle={"tasks": ["d", "t"], "maxIterations": 2, "until": ["tests"], "onExhausted": "askUser"},
        )
        run = Run(plan, PEOPLE)
        for iteration in (1, 2):
            run.call("assign", task="d")
            run.report("d", "done", f"设计 v{iteration}")
            run.call("assign", task="t")
            run.report("t", "done", "失败 1 项", failures=1, total=5)
            if iteration == 1:
                run.call("start_iteration", reason="继续优化")
        with self.assertRaises(ToolError):
            run.call("start_iteration", reason="再来一轮")
        with self.assertRaises(ToolError):
            run.call("finish", summary="收工")  # 完成标准没满足
        run.call("finish", summary="你决定先收尾", force=True)
        self.assertEqual(run.state, "done")

    def test_budget_pauses_dispatch(self):
        plan = make_plan([task("x", "a", workspace="w1"), task("y", "b", workspace="w2")],
                         budget={"maxTurns": 1, "maxMinutes": 600, "maxParallel": 3})
        run = Run(plan, PEOPLE)
        run.call("assign", task="x")
        self.assertEqual(run.state, "paused")
        with self.assertRaises(ToolError):
            run.call("assign", task="y")

    def test_reports_to_the_user_are_rate_limited(self):
        run = Run(make_plan([task("x", "a")]), PEOPLE)
        run.call("report_to_user", text="开始了")
        with self.assertRaises(ToolError):
            run.call("report_to_user", text="又一条进展")
        run.call("report_to_user", text="出问题了", level="warning")

    def test_digest_mentions_the_essentials(self):
        plan = json.loads(DEFAULT_PLAN.read_text(encoding="utf-8"))
        run = Run(plan, ROSTER)
        text = run.digest(run.drain())
        for part in ("完成标准", "可以派单", "交流 fe-be", "你锁定的约定"):
            self.assertIn(part, text)


class SimulationTests(unittest.TestCase):
    def test_example_finishes_in_two_iterations(self):
        plan = json.loads(DEFAULT_PLAN.read_text(encoding="utf-8"))
        run = Simulation(plan).go()
        self.assertEqual(run.state, "done")
        self.assertEqual(run.iteration, 2)
        self.assertTrue(run.done_met())
        texts = [text for _, _, text in run.log]
        self.assertTrue(any("被拒" in t for t in texts))  # 第 3 次交流超出轮次
        self.assertTrue(any("催办" in t for t in texts))  # Neon 卡住后被催
        self.assertLessEqual(run.turns, plan["budget"]["maxTurns"])


if __name__ == "__main__":
    unittest.main()
