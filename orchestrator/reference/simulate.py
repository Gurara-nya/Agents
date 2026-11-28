"""用脚本化的成员和一个固定策略的“指挥者”跑一遍示例安排，打印时间线。

真实系统里，指挥者是模型：每次被唤醒，读一遍状态摘要，然后调用工具。这里用固定策略代替它，
用来检验宿主一侧的机制：派单、交流轮次、催办、迭代和收尾。

用法（在仓库根目录运行）：
    python orchestrator/reference/simulate.py             # 打印时间线；卡住时附带指挥者看到的摘要
    python orchestrator/reference/simulate.py --digest    # 每次唤醒都打印摘要
"""

from __future__ import annotations

import argparse
import heapq
import itertools
import json
import sys
import unicodedata
from pathlib import Path

from engine import Run, ToolError, clock

HERE = Path(__file__).resolve().parent
DEFAULT_PLAN = HERE.parent / "examples" / "plan.json"
ROSTER = {"astra": "Astra", "sol": "Sol", "carbon": "Neon", "sol61": "Sol 6.1", "terra61": "Terra 6.1", "astra6": "Astra 6"}

# 每个任务在第几轮做多久（分钟）、交什么报告。时长为 None 表示这一轮会卡住，被催之后才继续。
SCRIPT = {
    "read": {1: (8, {"summary": "调度在 scheduler.py，流程图在 flow_graph.dart；host_work 锚点和 FlowGraph 可以复用"})},
    "design": {
        1: (20, {"summary": "设计 v1：运行引擎、指挥者会话、指挥面板，接口草案 3 个"}),
        2: (10, {"summary": "设计 v2：分页改用 cursor，重连后补拉运行状态，空状态由前端处理"}),
    },
    "frontend": {
        1: (30, {"summary": "指挥面板 v1：安排卡、成员状态、调度日志"}),
        2: (15, {"summary": "按 v2 改了分页和空状态"}),
    },
    "backend": {
        1: (35, {"summary": "运行引擎 v1：派单、交流计数、迭代"}),
        2: (None, {"summary": "按 v2 改了分页和重连补拉"}),
    },
    "test": {
        1: (12, {"summary": "14 项中 3 项失败：分页越界、空状态报错、重连后状态丢失", "failures": 3, "total": 14}),
        2: (12, {"summary": "14 项全部通过", "failures": 0, "total": 14}),
    },
    "review": {
        1: (6, {"summary": "需要优化分页、重连和空状态三处设计", "approved": False}),
        2: (4, {"summary": "设计不需要再改，认可", "approved": True}),
    },
}

# 第 1 轮里前后端之间的交流：（开工后第几分钟，发送人，接收人，内容）
CHATS = [
    (8, "sol", "carbon", "运行列表接口怎么分页？"),
    (12, "carbon", "sol", "先用 offset，看测试结果再定。"),
    (18, "sol", "carbon", "成员状态走 WebSocket 推送吗？"),
    (22, "carbon", "sol", "走，事件名 run.task.updated。"),
    (26, "sol", "carbon", "空状态的文案由后端给吗？"),
]


def conductor(run, events):
    """固定策略版的指挥者：对事件做出反应。派发就绪任务由 Simulation.dispatch_ready 负责。"""
    calls = []
    for e in events:
        kind = e["kind"]
        if kind == "run.started":
            calls.append(("report_to_user", {"text": "已按你的安排开工：Sol 6.1 先读代码，然后 Astra 做设计，"
                                             "之后 Sol 和 Neon 并行做前后端，Terra 6.1 测试后把报告交给 Astra。"}))
        elif kind == "member.question":
            calls.append(("message", {"to": [e["member"]], "kind": "answer",
                                      "text": "先按设计稿实现，不做默认文案；把分歧写进报告，我转给 Astra 定。"}))
            calls.append(("note", {"text": "空状态文案的分歧，留给 Astra 在下一轮设计里定。"}))
        elif kind == "task.stalled":
            title = run.tasks[e["task"]]["title"]
            calls.append(("message", {"to": [e["member"]], "kind": "followUp", "wake": True,
                                      "text": f"「{title}」已经 {int(e['minutes'])} 分钟没有进展，卡在哪里？需要我协调谁吗？"}))
        elif kind == "task.escalated":
            calls.append(("ask_user", {"question": f"{run.name(e['member'])} 催了两次仍没有进展，要换人吗？",
                                       "options": ["换成 Astra 6", "再等等"]}))
        elif kind == "task.reported":
            task, rep = run.tasks[e["task"]], e["report"]
            if task["kind"] == "test" and rep.get("failures"):
                calls.append(("report_to_user", {"text": f"第 {run.iteration} 轮测试 {rep['failures']}/{rep['total']} 项失败，"
                                                 "报告已转给 Astra。"}))
            if task["kind"] == "review":
                if run.done_met():
                    calls.append(("finish", {"summary": summary(run)}))
                elif run.iteration < run.plan["cycle"]["maxIterations"]:
                    calls.append(("start_iteration", {"reason": "Astra 要求优化：" + rep["summary"]}))
                else:
                    calls.append(("ask_user", {"question": "已到迭代上限，测试还没全部通过。再来一轮，还是先收尾？",
                                               "options": ["再来一轮", "先收尾"], "blocking": True}))
    return calls


def summary(run):
    tests = sorted((tr for tr in run.runs.values() if tr.report and run.tasks[tr.task]["kind"] == "test"),
                   key=lambda tr: tr.iteration)
    history = "，".join(f"第 {tr.iteration} 轮失败 {tr.report['failures']}/{tr.report['total']}" for tr in tests)
    return (f"共 {run.iteration} 轮完成：{history}；Astra 认可最终设计。"
            f"用了 {run.turns} 个成员回合，指挥者被唤醒 {run.conductor_turns} 次，耗时 {clock(run.now)}。")


class Simulation:
    def __init__(self, plan, *, show_digest=False):
        self.run = Run(plan, ROSTER)
        self.queue, self.seq = [], itertools.count()
        self.show_digest = show_digest
        self.stalled = {}

    def at(self, minutes, action):
        heapq.heappush(self.queue, (minutes, next(self.seq), action))

    def go(self):
        run = self.run
        self.wake()
        self.at(5, self.supervise)
        while self.queue:
            now, _, action = heapq.heappop(self.queue)
            run.now = now
            action()
            self.wake()
            if run.state in ("done", "stopped") or (run.state != "running" and not run.working()):
                break
        return run

    def supervise(self):
        self.run.tick(self.run.now)
        self.at(self.run.now + 5, self.supervise)

    def wake(self):
        run = self.run
        while run.events and run.state == "running":
            events = run.drain()
            if self.show_digest or any(e["kind"] == "task.stalled" for e in events):
                run.say("摘要", "指挥者此刻看到的状态：\n" + "\n".join("        " + line for line in run.digest(events).splitlines()))
            for name, args in conductor(run, events):
                self.apply(name, args)
            self.dispatch_ready()
        if run.state == "running":
            self.dispatch_ready()

    def dispatch_ready(self):
        for tid in self.run.ready():
            try:
                self.run.check_dispatch(tid)
            except ToolError:
                continue
            self.apply("assign", {"task": tid})

    def apply(self, name, args):
        try:
            result = self.run.call(name, **args)
        except ToolError as exc:
            self.run.say("宿主", f"拒绝了指挥者的 {name}：{exc}")
            return None
        if name == "assign":
            self.on_assigned(args["task"])
        elif name == "message" and args.get("kind") == "followUp":
            for member in args["to"]:
                self.on_nudged(member)
        return result

    # ---- 脚本化的成员 ----

    def on_assigned(self, task):
        run, tr = self.run, self.run.current(task)
        start, it = run.now, tr.iteration
        minutes, report = SCRIPT[task].get(it, SCRIPT[task][max(SCRIPT[task])])
        if task == "frontend" and it == 1:
            for offset, sender, to, text in CHATS:
                self.at(start + offset, lambda s=sender, t=to, x=text: self.chat(s, t, x))
        if minutes is None:
            self.at(start + 4, lambda: run.report(task, "progress", "开始改存储层，先跑一遍迁移"))
            self.stalled[tr.owner] = (task, it, report)
            return
        for offset in range(5, minutes, 5):
            self.at(start + offset, lambda m=tr.owner: run.activity(m))
        self.at(start + minutes, lambda: self.finish(task, it, report))

    def finish(self, task, iteration, report):
        run = self.run
        tr = run.current(task)
        if tr.iteration != iteration or tr.state != "working":
            return
        run.read_messages(tr.owner)
        extra = {k: v for k, v in report.items() if k != "summary"}
        run.report(task, "done", report["summary"], **extra)

    def chat(self, sender, to, text):
        run = self.run
        run.read_messages(sender)
        delivered, _ = run.peer_message(sender, to, text)
        if not delivered:
            run.ask_conductor(sender, "空状态文案还没和 Neon 谈拢，交流轮次用完了，怎么定？")

    def on_nudged(self, member):
        if member not in self.stalled:
            return
        task, it, report = self.stalled.pop(member)
        run = self.run
        self.at(run.now + 2, lambda: run.report(task, "progress", "迁移脚本在 Windows 上路径出错，已修好，预计 8 分钟完成"))
        self.at(run.now + 10, lambda: self.finish(task, it, report))


def pad(text, width=11):
    """按显示宽度补空格（中文字符占两格），让时间线对齐。"""
    used = sum(2 if unicodedata.east_asian_width(ch) in "WF" else 1 for ch in text)
    return text + " " * max(1, width - used)


def main():
    parser = argparse.ArgumentParser(description="用示例安排模拟一次指挥")
    parser.add_argument("--plan", type=Path, default=DEFAULT_PLAN)
    parser.add_argument("--digest", action="store_true", help="每次唤醒都打印指挥者看到的摘要")
    args = parser.parse_args()
    if not sys.stdout.isatty():
        sys.stdout.reconfigure(encoding="utf-8")
    plan = json.loads(args.plan.read_text(encoding="utf-8"))
    run = Simulation(plan, show_digest=args.digest).go()
    for at, who, text in run.log:
        print(f"[{clock(at)}] {pad(who)}{text}")
    print(f"\n结果：{run.state}；成员回合 {run.turns}；指挥者唤醒 {run.conductor_turns} 次；耗时 {clock(run.now)}")


if __name__ == "__main__":
    main()
