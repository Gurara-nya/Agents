"""工作安排（plan）的校验与修改。纯函数，不做 I/O。

宿主在三处用到它：
- 指挥者提交安排（propose_plan）；
- 运行中调整安排（update_plan）；
- 你在安排卡上直接修改。

你锁定的内容，指挥者不能改；你自己改不受限制。

路径写法：
- 顶层字段直接写字段名，如 "reports"、"cycle.maxIterations"；
- tasks 与 channels 按 id 寻址，如 "tasks.backend.owner"、"channels.fe-be.rounds"。
"""

from __future__ import annotations

import copy
import json
from pathlib import Path

from jsonschema import Draft202012Validator

TASK_KINDS = {"read", "design", "implement", "test", "review", "report", "other"}
ACCESS = {"read-only", "write"}
WORKTREE_MODES = {"auto", "always", "serialize"}
TASK_WORKTREE = {"inherit", "isolated", "shared"}
DONE_KINDS = {"testsPass", "approvedBy", "userApproves", "custom"}
REPORT_FORMATS = {"testReport", "summary", "review"}
KEYED = ("tasks", "channels")
LISTS = (
    "deliverables",
    "doneWhen",
    "roles",
    "reports",
    "checkpoints",
    "assumptions",
    "questions",
    "proposedCheckCommands",
)


class PlanError(ValueError):
    """安排不合法。"""


class LockedError(PermissionError):
    """指挥者想改你锁定的内容，必须先问你。"""


def index(plan, key):
    return {item["id"]: item for item in plan.get(key) or []}


def validate(plan, roster):
    """返回问题列表，空列表表示合法。roster 是可用成员 ID 的集合或字典。"""
    problems = []
    roster = set(roster)
    checks = plan.get("proposedCheckCommands", [])
    ids = set()
    for check in checks:
        if (
            not isinstance(check, dict)
            or not isinstance(check.get("id"), str)
            or not check["id"]
            or check["id"] in ids
        ):
            problems.append("验证命令需要唯一 id")
            continue
        ids.add(check["id"])
        if (
            not check.get("label")
            or not isinstance(check.get("argv"), list)
            or not check["argv"]
            or not all(isinstance(a, str) and a for a in check["argv"])
        ):
            problems.append("验证命令需要 label 和 argv")
    for task in plan.get("tasks", []):
        if task.get("acceptanceCheckId") is not None and task["acceptanceCheckId"] not in ids:
            problems.append("任务引用未知验证命令")
    tasks = index(plan, "tasks")
    if len(tasks) != len(plan.get("tasks") or []):
        problems.append("任务 ID 有重复")
    wt_mode = plan.get("worktreeMode", "auto")
    if wt_mode not in WORKTREE_MODES:
        problems.append(f"worktreeMode 无效：{wt_mode}")
    observe_only = bool(plan.get("readOnlyObserve", False))
    for tid, t in tasks.items():
        if "." in tid:
            problems.append(f"任务 ID {tid} 不能含“.”")
        if t.get("owner") not in roster:
            problems.append(f"任务 {tid} 的负责人 {t.get('owner')} 不在名单里")
        if t.get("kind") not in TASK_KINDS:
            problems.append(f"任务 {tid} 的类型 {t.get('kind')} 无效")
        if t.get("access") not in ACCESS:
            problems.append(f"任务 {tid} 的权限 {t.get('access')} 无效")
        if observe_only and t.get("access") == "write":
            problems.append(f"只读观察模式下任务 {tid} 不允许 write 权限")
        if t.get("worktree", "inherit") not in TASK_WORKTREE:
            problems.append(f"任务 {tid} 的 worktree 策略无效")
        for dep in t.get("dependsOn") or []:
            if dep not in tasks:
                problems.append(f"任务 {tid} 依赖的 {dep} 不存在")
            elif tasks[dep].get("inCycle") and not t.get("inCycle"):
                problems.append(f"非循环任务 {tid} 不能依赖循环任务 {dep}；收尾工作放进 finish 的汇总")

    color = {}

    def cyclic(tid):
        color[tid] = "visiting"
        for dep in tasks[tid].get("dependsOn") or []:
            if dep not in tasks:
                continue
            if color.get(dep) == "visiting" or (dep not in color and cyclic(dep)):
                return True
        color[tid] = "done"
        return False

    if any(tid not in color and cyclic(tid) for tid in list(tasks)):
        problems.append("任务依赖成环；需要反复执行的部分请用 cycle 表达")

    channels = index(plan, "channels")
    if len(channels) != len(plan.get("channels") or []):
        problems.append("交流渠道 ID 有重复")
    for cid, ch in channels.items():
        members = ch.get("members") or []
        if len(set(members)) < 2:
            problems.append(f"交流渠道 {cid} 至少要有两位不同的成员")
        problems += [f"交流渠道 {cid} 的成员 {m} 不在名单里" for m in members if m not in roster]
        rounds = ch.get("rounds")
        if rounds is not None and (not isinstance(rounds, int) or rounds < 1):
            problems.append(f"交流渠道 {cid} 的轮次须为正整数，或 null 表示不限")
        if ch.get("scope") not in ("perIteration", "total"):
            problems.append(f"交流渠道 {cid} 的计数范围无效")

    done_ids = set()
    for cond in plan.get("doneWhen") or []:
        done_ids.add(cond.get("id"))
        if cond.get("kind") not in DONE_KINDS:
            problems.append(f"完成标准 {cond.get('id')} 的类型无效")
        if cond.get("kind") == "approvedBy" and cond.get("member") not in roster:
            problems.append(f"完成标准 {cond.get('id')} 的认可人不在名单里")

    cycle = plan.get("cycle")
    in_cycle = {tid for tid, t in tasks.items() if t.get("inCycle")}
    if cycle is None:
        if in_cycle:
            problems.append("有任务标为循环，但安排里没有 cycle")
    else:
        if set(cycle.get("tasks") or []) != in_cycle:
            problems.append("cycle.tasks 必须正好是标为循环的那些任务")
        n = cycle.get("maxIterations")
        if not isinstance(n, int) or not 1 <= n <= 10:
            problems.append("迭代上限须在 1–10 之间")
        problems += [
            f"cycle.until 引用的完成标准 {c} 不存在" for c in cycle.get("until") or [] if c not in done_ids
        ]
        if cycle.get("onExhausted") not in ("askUser", "stop"):
            problems.append("cycle.onExhausted 只能是 askUser 或 stop")

    for rep in plan.get("reports") or []:
        if rep.get("fromTask") not in tasks:
            problems.append(f"报告来源任务 {rep.get('fromTask')} 不存在")
        if rep.get("to") not in roster:
            problems.append(f"报告接收人 {rep.get('to')} 不在名单里")
        if rep.get("format") not in REPORT_FORMATS:
            problems.append(f"报告格式 {rep.get('format')} 无效")

    for section, fields in (
        ("supervision", ("stallMinutes", "followUpMinutes", "maxNudges")),
        ("budget", ("maxTurns", "maxMinutes", "maxParallel")),
    ):
        for name in fields:
            value = (plan.get(section) or {}).get(name)
            if not isinstance(value, int) or value < 1:
                problems.append(f"{section}.{name} 须为正整数")

    for path in plan.get("locks") or []:
        try:
            get(plan, path)
        except KeyError:
            problems.append(f"锁定路径 {path} 不存在")
    return problems


def get(plan, path):
    head, *rest = path.split(".")
    if head not in plan:
        raise KeyError(path)
    node = plan[head]
    if head in KEYED and rest:
        node = index(plan, head).get(rest[0])
        if node is None:
            raise KeyError(path)
        rest = rest[1:]
    for part in rest:
        if not isinstance(node, dict) or part not in node:
            raise KeyError(path)
        node = node[part]
    return node


def touches(path, lock):
    """修改 path 会不会碰到锁定的 lock：相等，或一方包含另一方。"""
    return path == lock or path.startswith(lock + ".") or lock.startswith(path + ".")


def apply_patch(plan, ops, *, actor, roster):
    """按 ops 修改安排，返回新安排（版本号 +1）。原安排不变。

    ops 的每一项形如：
      {"op": "set", "path": "tasks.backend.owner", "value": "astra6"}
      {"op": "add", "path": "tasks", "value": {...}}      # 追加到列表
      {"op": "remove", "path": "tasks.read"}              # 按 id 删除
    actor 为 "conductor" 时检查锁定；为 "user" 时不检查。
    """
    if actor == "conductor":
        paths = [_target(op) for op in ops]
        hits = sorted({lock for path in paths for lock in plan.get("locks") or [] if touches(path, lock)})
        if any(touches(path, "locks") for path in paths):
            hits.append("locks")
        if hits:
            raise LockedError("这些是你定的，指挥者要改需要先问你：" + "、".join(hits))
    new = copy.deepcopy(plan)
    for op in ops:
        if op.get("op") in ("set", "add") and "value" not in op:
            raise PlanError("set/add 缺少 value")
        try:
            _apply(new, op)
        except (KeyError, TypeError, AttributeError) as exc:
            raise PlanError("无效的补丁路径或值") from exc
    error = next(VALIDATOR.iter_errors(new), None)
    if error:
        raise PlanError(error.message)
    problems = validate(new, roster)
    if problems:
        raise PlanError("；".join(problems))
    new["version"] = plan.get("version", 1) + 1
    return new


def _target(op):
    """这次修改实际动到的路径。往 tasks、channels 里追加新条目，只动到新条目本身。"""
    if op.get("op") == "add" and op.get("path") in KEYED:
        return f"{op['path']}.{(op.get('value') or {}).get('id', '')}"
    return op.get("path", "")


def _apply(plan, op):
    kind, path = op.get("op"), op.get("path", "")
    head, *rest = path.split(".")
    if kind == "add":
        if rest or head not in KEYED + LISTS:
            raise PlanError(f"add 只能追加到列表：{path}")
        value = copy.deepcopy(op["value"])
        if head in KEYED and value.get("id") in index(plan, head):
            raise PlanError(f"{head} 里已经有 {value.get('id')}")
        plan.setdefault(head, []).append(value)
    elif kind == "remove":
        if head not in KEYED or len(rest) != 1:
            raise PlanError(f"remove 只能按 id 删除任务或交流渠道：{path}")
        before = len(plan.get(head) or [])
        plan[head] = [item for item in plan.get(head) or [] if item["id"] != rest[0]]
        if len(plan[head]) == before:
            raise PlanError(f"找不到 {path}")
    elif kind == "set":
        if not rest:
            plan[head] = copy.deepcopy(op["value"])
            return
        if head in KEYED and len(rest) == 1:
            raise PlanError(f"替换整个条目请先 remove 再 add：{path}")
        try:
            parent = get(plan, ".".join([head, *rest[:-1]]))
        except KeyError:
            raise PlanError(f"找不到 {path}") from None
        if not isinstance(parent, dict):
            raise PlanError(f"找不到 {path}")
        parent[rest[-1]] = copy.deepcopy(op["value"])
    else:
        raise PlanError(f"未知操作 {kind}")


SCHEMA = json.loads(Path(__file__).with_name("plan.schema.json").read_text(encoding="utf8"))
VALIDATOR = Draft202012Validator(SCHEMA)


def checked(plan, roster, observe=False):
    error = next(VALIDATOR.iter_errors(plan), None)
    if error:
        raise PlanError(error.message)
    if observe and (not plan["readOnlyObserve"] or any(t["computerUse"] for t in plan["tasks"])):
        raise PlanError("Observation requires a read-only plan without desktop actions")
    if any(role["member"] not in roster for role in plan["roles"]):
        raise PlanError("职责成员不在本桌")
    ids = set(index(plan, "tasks"))
    if any(checkpoint["after"] not in ids for checkpoint in plan["checkpoints"]):
        raise PlanError("检查点引用未知任务")
    for section in ("questions", "doneWhen"):
        ids = [x["id"] for x in plan[section]]
        if len(set(ids)) != len(ids):
            raise PlanError("重复的标识：" + section)
    errors = validate(plan, roster)
    if errors:
        raise PlanError("; ".join(errors))
    return plan
