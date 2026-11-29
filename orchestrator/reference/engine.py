"""指挥者运行引擎中由宿主负责的确定性部分（参考实现）。

宿主负责这些事：
- 派单前检查：依赖是否完成、成员是否空闲、是否超出并行上限、是否与正在写同一目录的任务冲突、
  桌面是否被独占、预算是否用完；
- 数交流轮次，超出上限的消息直接拒绝；
- 管迭代：开启下一轮，到上限后停下；
- 发现卡住的任务，按“提醒 → 再提醒 → 交给你”逐级处理；
- 把事件攒成一批交给指挥者，再执行指挥者的工具调用，越权的调用一律拒绝。

指挥者（模型）只通过工具调用表达决定。本模块没有 I/O，也不用 asyncio；时间由调用方传入
（单位为分钟），方便移植进宿主，也方便用模拟时钟测试。
"""

from __future__ import annotations

import shlex
from collections import Counter, defaultdict
from dataclasses import dataclass

import plan as plans

SAFETY_ROUNDS = 8  # 交流“不限轮次”时，每轮迭代的安全上限
REPORT_GAP_MINUTES = 10  # 向你汇报的最短间隔；level="warning" 不受限
STATE_NAMES = {
    "running": "进行中",
    "waiting_user": "等你回复",
    "paused": "已暂停",
    "done": "已完成",
    "stopped": "已停止",
}


class ToolError(Exception):
    """宿主拒绝了这次工具调用。拒绝原因作为工具结果返回给指挥者。"""


@dataclass
class TaskRun:
    task: str
    iteration: int
    owner: str
    state: str = "planned"  # planned → working → done / blocked / failed；没用上的标为 skipped
    started: float | None = None
    last_activity: float | None = None
    last_nudge: float | None = None
    nudges: int = 0
    stall_flagged: bool = False
    report: dict | None = None


def clock(minutes):
    return f"{int(minutes) // 60:02d}:{int(minutes) % 60:02d}"


def overlaps(a, b):
    """两个工作目录是否重叠。None 或 "." 表示项目根目录。"""
    a, b = (a or ".").strip("/"), (b or ".").strip("/")
    if "." in (a, b):
        return True
    return a == b or a.startswith(b + "/") or b.startswith(a + "/")


class Run:
    def __init__(self, plan, roster, *, now=0.0, git_available=False, external_busy=None):
        """roster：成员 ID → 显示名。external_busy 可选函数 (member)->bool 用于跨 Run 成员占用检查。"""
        problems = plans.validate(plan, roster)
        if problems:
            raise plans.PlanError("；".join(problems))
        self.plan = plan
        self.names = dict(roster)
        self.now = now
        self.git_available = git_available
        self.external_busy = external_busy
        self.iteration = 1
        self.state = "running"
        self.turns = 0  # 成员回合数（计入预算）
        self.conductor_turns = 0  # 指挥者被唤醒的次数
        self.runs = {}  # (任务 ID, 迭代) → TaskRun
        self.channel_use = Counter()  # (渠道 ID, 迭代或 0) → 已发消息数
        self.pending = defaultdict(list)  # 成员 → 还没处理的同伴消息
        self.inbox = defaultdict(list)  # 成员 → 转给他的报告
        self.discussions = []
        self.checks = []
        self.events = []
        self.log = []
        self.user_items = []
        self.timers = []
        self.last_user_report = None
        self.budget_warned = False
        self.user_approved = False
        self.custom_done = {}
        self.approved_check_grants = set()  # 设备用户确认后才写入，与模型提议的 proposedCheckCommands 分离
        self._instantiate()
        self.emit("run.started")

    # ---------------------------------------------------------------- 基础

    @property
    def tasks(self):
        return plans.index(self.plan, "tasks")

    def name(self, member):
        return self.names.get(member, member)

    def key(self, tid):
        return (tid, self.iteration if self.tasks[tid].get("inCycle") else 1)

    def current(self, tid):
        if tid not in self.tasks:
            raise ToolError(f"没有任务 {tid}")
        return self.runs[self.key(tid)]

    def working(self):
        return [tr for tr in self.runs.values() if tr.state == "working"]

    def _instantiate(self):
        for tid, t in self.tasks.items():
            key = (tid, self.iteration) if t.get("inCycle") else (tid, 1)
            if key not in self.runs:
                self.runs[key] = TaskRun(tid, key[1], t["owner"])

    def say(self, who, text):
        self.log.append((self.now, who, text))

    def emit(self, kind, **data):
        self.events.append({"at": self.now, "kind": kind, **data})

    def drain(self):
        """取走待处理的事件，作为一次唤醒交给指挥者。唤醒期间新来的事件留到下一次。"""
        events, self.events = self.events, []
        if events:
            self.conductor_turns += 1
        return events

    # ---------------------------------------------------------------- 派单

    def ready(self):
        if self.state != "running":
            return []
        out = []
        for tid, t in self.tasks.items():
            tr = self.runs.get(self.key(tid))
            if tr and tr.state == "planned" and all(self._satisfied(dep) for dep in t.get("dependsOn") or []):
                out.append(tid)
        return out

    def _satisfied(self, dep):
        tr = self.runs.get(self.key(dep))
        # 上游成员还有没处理的同伴消息时，下游先等一等。比如测试要等前后端把交流处理完。
        return bool(tr) and tr.state == "done" and not self.pending.get(tr.owner)

    def check_dispatch(self, tid):
        if self.state != "running":
            raise ToolError(f"运行{STATE_NAMES[self.state]}，不能派单")
        tr = self.current(tid)
        if tr.state != "planned":
            raise ToolError(f"{tid} 当前状态是 {tr.state}，不能再派")
        if tid not in self.ready():
            raise ToolError(f"{tid} 的前置任务还没完成，或上游还有没处理完的交流")
        task, busy = self.tasks[tid], self.working()
        if any(r.owner == tr.owner for r in busy) or (self.external_busy and self.external_busy(tr.owner)):
            raise ToolError(f"{self.name(tr.owner)} 正在做别的任务")
        if len(busy) >= self.plan["budget"]["maxParallel"]:
            raise ToolError("已到并行上限")
        if task["access"] == "write":
            wt_mode = self.plan.get("worktreeMode", "auto")
            task_wt = task.get("worktree", "inherit")
            can_isolate = self.git_available and wt_mode != "serialize" and task_wt != "shared"
            for r in busy:
                other = self.tasks[r.task]
                if not can_isolate and other["access"] == "write" and overlaps(task.get("workspace"), other.get("workspace")):
                    raise ToolError(f"{r.task} 正在写同一目录，写任务需要排队")
        if task.get("computerUse") and any(self.tasks[r.task].get("computerUse") for r in busy):
            raise ToolError("桌面正被另一个任务使用")
        if self.turns >= self.plan["budget"]["maxTurns"]:
            raise ToolError("回合预算已用完")
        return tr

    # ---------------------------------------------------------------- 指挥者的工具

    def call(self, tool, **args):
        handler = getattr(self, "tool_" + tool, None)
        if handler is None:
            raise ToolError(f"没有工具 {tool}")
        if self.state in ("done", "stopped") and tool != "wait":
            raise ToolError("运行已结束")
        result = handler(**args)
        return "ok" if result is None else result

    def tool_assign(self, task, instruction=""):
        tr = self.check_dispatch(task)
        tr.state, tr.started, tr.last_activity = "working", self.now, self.now
        self.turns += 1
        t = self.tasks[task]
        self.say("指挥者", f"→ {self.name(tr.owner)}：{t['title']}" + (f"（第 {tr.iteration} 轮）" if t.get("inCycle") else ""))
        inputs, self.inbox[tr.owner] = self.inbox[tr.owner], []
        self._budget_check()
        return {"task": task, "iteration": tr.iteration, "inputs": inputs}

    def tool_message(self, to, text, kind="info", wake=False):
        unknown = [m for m in to if m not in self.names]
        if unknown:
            raise ToolError("不在名单里：" + "、".join(unknown))
        for member in to:
            label = {"followUp": "（催办）", "answer": "（答复）"}.get(kind, "")
            self.say("指挥者", f"→ {self.name(member)}{label}：{text}")
            busy = [tr for tr in self.working() if tr.owner == member]
            if kind == "followUp":
                for tr in busy:
                    tr.nudges += 1
                    tr.last_nudge = self.now
                    tr.stall_flagged = False
            # 对正在工作的成员插话（Codex 用 turn/steer），不另起回合；空闲成员需要新开一个回合。
            if wake and not busy:
                self.turns += 1
        self._budget_check()

    def tool_request_report(self, member, about=""):
        self.tool_message([member], about or "请用 task_report 汇报当前进展。", kind="followUp", wake=True)

    def tool_ask_user(self, question, options=None, blocking=False):
        self.user_items.append({"at": self.now, "question": question, "options": list(options or []), "blocking": blocking})
        self.say("指挥者", f"问你：{question}" + (f"（{' / '.join(options)}）" if options else ""))
        if blocking:
            self.state = "waiting_user"

    def tool_report_to_user(self, text, level="milestone"):
        recent = self.last_user_report is not None and self.now - self.last_user_report < REPORT_GAP_MINUTES
        if level != "warning" and recent:
            raise ToolError(f"距上次汇报不到 {REPORT_GAP_MINUTES} 分钟；不紧急的进展记在面板上，紧急情况用 level=warning")
        self.last_user_report = self.now
        self.say("指挥者", f"→ 你：{text}")

    def tool_update_plan(self, ops, reason):
        for op in ops:
            head, *rest = op["path"].split(".")
            if op["op"] == "remove" and head == "tasks" and rest:
                tr = self.runs.get((rest[0], self.iteration)) or self.runs.get((rest[0], 1))
                if tr and tr.state == "working":
                    raise ToolError(f"{rest[0]} 正在进行，不能删除")
        try:
            new = plans.apply_patch(self.plan, ops, actor="conductor", roster=self.names)
        except (plans.LockedError, plans.PlanError) as exc:
            raise ToolError(str(exc)) from None
        self._adopt(new)
        self.say("指挥者", f"调整安排（第 {new['version']} 版）：{reason}")

    def tool_set_timer(self, minutes, note):
        self.timers.append((self.now + minutes, note))
        self.say("指挥者", f"设提醒：{minutes} 分钟后{note}")

    def tool_start_iteration(self, reason):
        cycle = self.plan.get("cycle")
        if not cycle:
            raise ToolError("这份安排没有迭代")
        current = [self.runs[(tid, self.iteration)] for tid in cycle["tasks"] if (tid, self.iteration) in self.runs]
        if any(tr.state == "working" for tr in current):
            raise ToolError("本轮还有任务在进行")
        if self.iteration >= cycle["maxIterations"]:
            raise ToolError("已到迭代上限，要继续需要先问你")
        for tr in current:
            if tr.state == "planned":
                tr.state = "skipped"
        self.iteration += 1
        self._instantiate()
        self.say("指挥者", f"开始第 {self.iteration} 轮：{reason}")

    def tool_mark_done(self, condition, evidence):
        cond = next((c for c in self.plan["doneWhen"] if c["id"] == condition), None)
        if not cond or cond["kind"] != "custom":
            raise ToolError("只有自定义的完成标准可以由指挥者标记，并且要给出证据")
        self.custom_done[condition] = True
        self.say("指挥者", f"标记完成标准「{cond['text']}」：{evidence}")

    def tool_finish(self, summary, force=False):
        if not force and (self.working() or not self.done_met()):
            raise ToolError("还有任务在进行，或完成标准没有满足；确实要结束请带 force=true 并写明原因")
        for tr in self.runs.values():
            if tr.state == "planned":
                tr.state = "skipped"
        self.state = "done"
        self.say("指挥者", f"→ 你（收尾）：{summary}")

    def tool_note(self, text):
        self.say("指挥者", f"笔记：{text}")

    def tool_open_discussion(self, members, topic, rounds=2, goal=""):
        unknown = [m for m in members if m not in self.names]
        if unknown or len(set(members)) < 2:
            raise ToolError("专题讨论至少需要两位名单内的不同成员")
        effective = SAFETY_ROUNDS if rounds is None else max(1, int(rounds))
        disc = {
            "id": f"disc_{len(self.discussions) + 1}",
            "members": list(members),
            "topic": topic,
            "roundsLimit": effective,
            "goal": goal,
            "state": "active",
        }
        self.discussions.append(disc)
        self.say("指挥者", f"发起专题讨论「{topic}」（{'↔'.join(self.name(m) for m in members)}，上限 {effective} 轮）")
        return disc

    def confirm_checks(self,check_ids=()):
        proposals={c["id"]:c for c in self.plan["proposedCheckCommands"]}
        selected=[]
        for key in check_ids:
            c=proposals.get(key)
            if not c or any(any(x in token for x in ";&|<>") for token in c["argv"]):
                raise ToolError("命令不可授权")
            selected.append((tuple(c["argv"]),c["workspace"]))
        self.approved_check_grants.update(selected)

    def tool_run_check(self, command, workspace=None, *, exit_code=0, output=""):
        args=command if isinstance(command,list) else [s.strip(chr(34)).strip(chr(39)) for s in shlex.split(command,posix=False)]
        approved=(tuple(args),workspace) in self.approved_check_grants
        entry = {
            "id": f"chk_{len(self.checks) + 1}",
            "iteration": self.iteration,
            "command": command,
            "workspace": workspace,
            "preApproved": approved,
            "exitCode": exit_code,
            "passed": exit_code == 0,
            "outputExcerpt": output[:500],
            "at": self.now,
        }
        self.checks.append(entry)
        self.say("宿主", f"执行检查「{command}」：{'通过' if entry['passed'] else f'失败(exit={exit_code})'}")
        return entry

    def tool_wait(self, reason=""):
        return None

    # ---------------------------------------------------------------- 成员一侧

    def activity(self, member):
        for tr in self.working():
            if tr.owner == member:
                tr.last_activity = self.now

    def report(self, task, status, summary, **data):
        """成员调用 task_report。status 取 progress、done、blocked 或 failed。"""
        tr = self.current(task)
        if tr.state != "working":
            raise ToolError(f"{task} 不在进行中")
        tr.last_activity = self.now
        if status == "progress":
            self.say(self.name(tr.owner), f"进展：{summary}")
            return
        tr.state = status if status in ("blocked", "failed") else "done"
        tr.report = {"at": self.now, "summary": summary, **data}
        verb = {"done": "完成", "blocked": "受阻", "failed": "失败"}[tr.state]
        self.say(self.name(tr.owner), f"{verb}「{self.tasks[task]['title']}」：{summary}")
        self.emit("task.reported", task=task, member=tr.owner, status=tr.state, report=tr.report)
        if tr.state == "done":
            for route in self.plan.get("reports") or []:
                if route["fromTask"] == task:
                    self.inbox[route["to"]].append({"task": task, "iteration": tr.iteration, "summary": summary, **data})
                    self.say("宿主", f"把「{self.tasks[task]['title']}」的报告转给 {self.name(route['to'])}")
            for cp in self.plan.get("checkpoints") or []:
                if cp["after"] == task:
                    self.emit("checkpoint", task=task, action=cp["action"])
                    if cp["action"] == "askUser" and self.state == "running":
                        self.state = "waiting_user"
                        self.user_items.append({"at": self.now, "question": f"「{self.tasks[task]['title']}」完成了，看过后再继续？",
                                                "options": ["继续", "修改后继续", "停止"], "blocking": True})

    def peer_message(self, sender, to, text):
        """成员之间用 send_message 交流。返回 (是否送达, 说明)。"""
        channel = next(
            (c for c in self.plan.get("channels") or [] if {sender, to} <= set(c["members"])),
            None,
        )
        if channel is None:
            return self._reject(sender, to, text, "你们之间没有交流渠道，请改用 ask_conductor")
        size = len(channel["members"])
        limit = channel["rounds"] if channel["rounds"] is not None else SAFETY_ROUNDS
        key = (channel["id"], self.iteration if channel["scope"] == "perIteration" else 0)
        used = self.channel_use[key]
        if used >= limit * size:
            self.emit("channel.limit", channel=channel["id"], member=sender)
            scope = "本轮" if channel["scope"] == "perIteration" else "本次运行"
            return self._reject(sender, to, text, f"{scope}的交流已用完 {limit} 轮")
        self.channel_use[key] = used + 1
        self.pending[to].append((sender, text))
        shown = channel["rounds"] if channel["rounds"] is not None else "不限"
        self.say(self.name(sender), f"→ {self.name(to)}：{text}（交流第 {used // size + 1}/{shown} 轮）")
        self.activity(sender)
        if not any(tr.owner == to for tr in self.working()):
            self.emit("member.idle_message", member=to, sender=sender)
        return True, "已送达"

    def _reject(self, sender, to, text, reason):
        self.say(self.name(sender), f"→ {self.name(to)}：{text}（被拒：{reason}）")
        return False, reason

    def read_messages(self, member):
        if self.pending.pop(member, None):
            self.activity(member)

    def ask_conductor(self, member, question):
        self.say(self.name(member), f"问指挥者：{question}")
        self.activity(member)
        self.emit("member.question", member=member, text=question)

    # ---------------------------------------------------------------- 你

    def user_reply(self, text, approve=False):
        self.say("你", text)
        self.user_approved = self.user_approved or approve
        if self.state == "waiting_user":
            self.state = "running"
        self.emit("user.replied", text=text)

    def user_update_plan(self, ops, note=""):
        new = plans.apply_patch(self.plan, ops, actor="user", roster=self.names)
        self._adopt(new)
        self.say("你", f"修改了安排（第 {new['version']} 版）" + (f"：{note}" if note else ""))
        self.emit("plan.changed_by_user", note=note)

    def user_stop(self, reason=""):
        self.state = "stopped"
        self.say("你", "停止运行" + (f"：{reason}" if reason else ""))

    def _adopt(self, new):
        self.plan = new
        self._instantiate()
        for tr in self.runs.values():
            if tr.state == "planned":
                if tr.task in self.tasks:
                    tr.owner = self.tasks[tr.task]["owner"]
                else:
                    tr.state = "skipped"

    # ---------------------------------------------------------------- 监管

    def tick(self, now):
        """宿主的监管循环：发现卡住的任务、触发到期提醒、检查预算。"""
        self.now = now
        sup = self.plan["supervision"]
        for tr in self.working():
            quiet = now - max(tr.last_activity or tr.started, tr.last_nudge or 0.0)
            # 第一次按 stallMinutes 判定；催过之后，按 followUpMinutes 复查。
            limit = sup["followUpMinutes"] if tr.nudges else sup["stallMinutes"]
            if quiet < limit or tr.stall_flagged:
                continue
            tr.stall_flagged = True
            title = self.tasks[tr.task]["title"]
            if tr.nudges >= sup["maxNudges"]:
                self.say("宿主", f"{self.name(tr.owner)} 的「{title}」催了 {tr.nudges} 次仍无进展，交给你处理")
                self.user_items.append({"at": now, "question": f"{self.name(tr.owner)} 卡住了，要换人、重试还是先停？",
                                        "options": ["换人", "重试", "先停"], "blocking": False})
                self.emit("task.escalated", task=tr.task, member=tr.owner, minutes=quiet)
            else:
                self.say("宿主", f"{self.name(tr.owner)} 的「{title}」已 {int(quiet)} 分钟没有进展")
                self.emit("task.stalled", task=tr.task, member=tr.owner, minutes=quiet, nudges=tr.nudges)
        for due, note in list(self.timers):
            if due <= now:
                self.timers.remove((due, note))
                self.emit("timer.fired", note=note)
        self._budget_check()

    def _budget_check(self):
        if self.state != "running":
            return
        b = self.plan["budget"]
        if self.turns >= b["maxTurns"] or self.now >= b["maxMinutes"]:
            what = "回合" if self.turns >= b["maxTurns"] else "时间"
            self.state = "paused"
            self.say("宿主", f"{what}预算用完，运行暂停，等你决定")
            self.user_items.append({"at": self.now, "question": f"{what}预算用完了，追加预算还是收尾？",
                                    "options": ["追加", "收尾"], "blocking": True})
            self.emit("budget.exhausted", what=what)
        elif not self.budget_warned and (self.turns >= 0.8 * b["maxTurns"] or self.now >= 0.8 * b["maxMinutes"]):
            self.budget_warned = True
            self.emit("budget.warning")

    # ---------------------------------------------------------------- 完成标准与摘要

    def done_met(self):
        cycle = self.plan.get("cycle")
        wanted = set(cycle["until"]) if cycle else {c["id"] for c in self.plan["doneWhen"]}
        return all(self.condition(c) for c in self.plan["doneWhen"] if c["id"] in wanted)

    def condition(self, cond):
        done = sorted((tr for tr in self.runs.values() if tr.state == "done" and tr.report),
                      key=lambda tr: tr.report["at"])
        tests = [tr for tr in done if self.tasks.get(tr.task, {}).get("kind") == "test"]
        if cond["kind"] == "testsPass":
            return bool(tests) and tests[-1].report.get("failures", 1) == 0
        if cond["kind"] == "approvedBy":
            # 认可必须针对最新一次测试：认可发生在最后一份测试报告之后。
            since = tests[-1].report["at"] if tests else float("-inf")
            return any(tr.owner == cond["member"] and tr.report.get("approved") and tr.report["at"] >= since
                       for tr in done)
        if cond["kind"] == "userApproves":
            return self.user_approved
        return self.custom_done.get(cond["id"], False)

    def describe(self, event):
        kind, who = event["kind"], self.name(event.get("member", ""))
        title = self.tasks.get(event.get("task"), {}).get("title", event.get("task"))
        if kind == "task.reported":
            rep = event["report"]
            extra = f"（失败 {rep['failures']}/{rep['total']}）" if "failures" in rep else ""
            verdict = {True: "（认可）", False: "（要求优化）"}.get(rep.get("approved"), "")
            verb = {"done": "完成", "blocked": "受阻", "failed": "失败"}[event["status"]]
            return f"{who} {verb}「{title}」{extra}{verdict}：{rep['summary']}"
        return {
            "run.started": "运行开始",
            "task.stalled": f"{who} 的「{title}」{int(event.get('minutes', 0))} 分钟没有进展（已催 {event.get('nudges', 0)} 次）",
            "task.escalated": f"{who} 的「{title}」催过之后仍无进展，已交给你",
            "channel.limit": f"{who} 想继续交流，但渠道 {event.get('channel')} 已到轮次上限",
            "member.question": f"{who} 提问：{event.get('text')}",
            "member.idle_message": f"{who} 已空闲，但收到了 {self.name(event.get('sender', ''))} 的消息",
            "timer.fired": f"提醒到期：{event.get('note')}",
            "budget.warning": "预算已用到 80%",
            "budget.exhausted": f"{event.get('what')}预算用完，运行已暂停",
            "user.replied": f"你回复：{event.get('text')}",
            "checkpoint": f"检查点：「{title}」完成，" + ("等你确认后继续" if event.get("action") == "askUser" else "给你看一眼"),
            "plan.changed_by_user": "你修改了安排" + (f"：{event['note']}" if event.get("note") else ""),
        }.get(kind, kind)

    def digest(self, events):
        """指挥者每次被唤醒时看到的状态摘要。重启或上下文压缩后，以它为准。"""
        b, cycle = self.plan["budget"], self.plan.get("cycle")
        rounds = f"第 {self.iteration}/{cycle['maxIterations']} 轮" if cycle else "不迭代"
        lines = [(f"[{clock(self.now)} · {rounds} · 回合 {self.turns}/{b['maxTurns']} · "
                 f"已用 {int(self.now)}/{b['maxMinutes']} 分钟 · {STATE_NAMES[self.state]}]")]
        lines.append("完成标准：" + "；".join(
            f"{c['text']}（{'已满足' if self.condition(c) else '未满足'}）" for c in self.plan["doneWhen"]))
        busy = [f"{self.name(tr.owner)}「{self.tasks[tr.task]['title']}」已做 {int(self.now - tr.started)} 分钟，"
                f"最近活动在 {int(self.now - (tr.last_activity or tr.started))} 分钟前，已催 {tr.nudges} 次"
                for tr in self.working()]
        lines.append("进行中：" + ("；".join(busy) or "无"))
        ready = [f"{tid}（{self.name(self.tasks[tid]['owner'])}）" for tid in self.ready()]
        lines.append("可以派单：" + ("、".join(ready) or "无"))
        for ch in self.plan.get("channels") or []:
            size = len(ch["members"])
            used = self.channel_use[(ch["id"], self.iteration if ch["scope"] == "perIteration" else 0)]
            total = ch["rounds"] if ch["rounds"] is not None else "不限"
            lines.append(f"交流 {ch['id']}（{'↔'.join(self.name(m) for m in ch['members'])}）：已用 {-(-used // size)}/{total} 轮")
        unread = [f"{self.name(m)} 有 {len(v)} 条未读的同伴消息" for m, v in self.pending.items() if v]
        if unread:
            lines.append("未读：" + "；".join(unread))
        waiting = [f"{self.name(m)} 有 {len(v)} 份报告待接收" for m, v in self.inbox.items() if v]
        if waiting:
            lines.append("待转交：" + "；".join(waiting))
        if events:
            lines.append("新事件：")
            lines += ["  - " + self.describe(e) for e in events]
        if self.plan.get("locks"):
            lines.append("你锁定的约定（改动要先问你）：" + lock_text(self.plan["locks"]))
        return "\n".join(lines)


def lock_text(locks):
    """把锁定路径写成人能读的说法。"""
    owners = [p.split(".")[1] for p in locks if p.startswith("tasks.") and p.endswith(".owner")]
    parts = ["负责人（" + "、".join(owners) + "）"] if owners else []
    for path in locks:
        if path.startswith("tasks.") and path.endswith(".owner"):
            continue
        if path.startswith("channels."):
            _, cid, *field = path.split(".")
            parts.append(f"交流 {cid} 的" + {"rounds": "轮次", "members": "成员"}.get(field[0] if field else "", "设置"))
        else:
            parts.append({"reports": "报告去向", "cycle.maxIterations": "迭代上限", "roles": "分工"}.get(path, path))
    return "、".join(parts)
