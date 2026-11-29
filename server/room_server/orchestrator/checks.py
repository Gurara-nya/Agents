"""Preflight and compatibility for proposed commands. Grants always use argv and cwd."""

from ..approval_rules import argv, inspect_request
from ..file_store import ApiError

OBSERVE_QUERIES = (
    ["git", "rev-parse", "HEAD"],
    ["git", "rev-parse", "--show-toplevel"],
    ["git", "cat-file", "-t", "HEAD"],
    ["git", "ls-tree", "--name-only", "HEAD"],
)


def upgrade_stored(plan):
    if not plan:
        return plan
    commands = plan["proposedCheckCommands"]
    if not any(isinstance(c, str) for c in commands) and not any(
        "acceptanceCommand" in t for t in plan["tasks"]
    ):
        return plan
    proposals = [c for c in commands if isinstance(c, dict)]

    def legacy(text, cwd=None):
        args = argv(text)
        found = next((c for c in proposals if c["argv"] == args and c["workspace"] == cwd), None)
        if not found:
            number = len(proposals) + 1
            while any(c["id"] == f"legacy-{number}" for c in proposals):
                number += 1
            found = {"id": f"legacy-{number}", "label": text, "argv": args, "workspace": cwd}
            proposals.append(found)
        return found["id"]

    for command in commands:
        if isinstance(command, str):
            legacy(command)
    for task in plan["tasks"]:
        command = task.pop("acceptanceCommand", None)
        task.setdefault("acceptanceCheckId", legacy(command, task.get("workspace")) if command else None)
    plan["proposedCheckCommands"] = proposals
    return plan


def preflight(engine, run, args, directory):
    from .engine import workspace

    root = engine.trees.root(run)
    try:
        cwd = str(workspace(root, directory))
    except (ApiError, OSError, ValueError) as exc:
        return str(directory or root), str(exc)
    info = inspect_request(
        "gate", {"command": args, "cwd": cwd}, {"configuredCwd": cwd, "projectRoot": str(root)}
    )
    seat = engine.sql.execute(
        "SELECT id FROM member_profiles WHERE builtin=1 AND id IN ('orchestrator','@orchestrator')"
    ).fetchone()[0]
    decision, rule = engine.h.q.rules.decide(run["roomId"], seat, info)
    if not info["simple"] or decision == "deny":
        return cwd, (
            "审批规则拒绝：" + str(rule)
        ) if decision == "deny" else "需要不含 shell 运算符的简单命令"
    if run["observeOnly"] and args not in OBSERVE_QUERIES:
        return cwd, "此命令超出观察运行的只读范围"
    return cwd, None


def candidates(engine, run, plan):
    result = []
    for check in plan["proposedCheckCommands"]:
        cwd, reason = preflight(engine, run, check["argv"], check["workspace"])
        granted = any(
            g["argv"] == check["argv"] and g["workspace"] == cwd for g in run["approvedCheckGrants"]
        )
        result.append(
            {**check, "workspace": cwd, "grantable": reason is None, "reason": reason, "granted": granted}
        )
    return result


def estimate(plan):
    if not plan:
        return None
    tasks = len(plan["tasks"])
    cycles = sum(t["inCycle"] for t in plan["tasks"])
    rounds = (plan["cycle"] or {}).get("maxIterations", 1)
    return {
        "turnsMin": min(tasks, plan["budget"]["maxTurns"]),
        "turnsMax": min(plan["budget"]["maxTurns"], (tasks + cycles * (rounds - 1)) * 2),
    }
