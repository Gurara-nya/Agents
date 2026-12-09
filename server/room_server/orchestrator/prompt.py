"""Render the compile, wake and assignment prompts from current host evidence."""

import re

from .store import summary


def digest(run):
    current = {}
    for t in run["tasks"]:
        if t["iteration"] > run["iteration"]:
            continue
        current[t["taskId"]] = {
            k: t[k]
            for k in (
                "taskId",
                "ownerId",
                "iteration",
                "attempt",
                "state",
                "turnKey",
                "nudges",
                "lastActivityAt",
                "report",
            )
        }
    return {
        **summary(run),
        "plan": run["plan"],
        "tasks": list(current.values()),
        "budget": run["budget"],
        "channels": run["channels"],
        "discussions": run["discussions"][-8:],
        "checks": run["checks"][-6:],
        "integration": run["integration"],
        "pendingItems": [i for i in run["userItems"] if not i["resolved"]],
        "notes": run["notes"][-10:],
    }


def assignment(template, r, t, spec, cwd, source, names=None):
    if "discussion" in t:
        return "圆桌交流 · " + r["title"] + "\n请根据本次消息作答，必要时使用 ask_conductor。"
    template = template.split("```text\n", 1)[1].split("\n```", 1)[0]
    inputs = []
    names = names or {}
    for prior in r["tasks"]:
        report = prior.get("report")
        routed = any(
            x["fromTask"] == prior["taskId"] and x["to"] == t["ownerId"] for x in r["plan"]["reports"]
        )
        if report and (prior["taskId"] in spec["dependsOn"] or routed):
            inputs.append(f"- {names.get(prior['ownerId'], prior['ownerId'])} · {report['summary'][:1200]} ({prior['turnKey']})")
    channels = [c for c in r["channels"] if t["ownerId"] in c["members"]]
    values = {
        "runTitle": r["title"],
        "taskId": t["taskId"],
        "iteration": t["iteration"],
        "maxIterations": r["maxIterations"],
        "title": spec["title"],
        "instruction": spec["instruction"],
        "extraInstruction": source if source != spec["instruction"] else "",
        "deliverable": "；".join(r["plan"]["deliverables"]),
        "doneCriteria": "；".join(c["text"] for c in r["plan"]["doneWhen"]),
        "access": spec["access"],
        "workspace": cwd,
        "peers": "、".join(sorted({names.get(m, m) for c in channels for m in c["members"] if m != t["ownerId"]})),
        "roundsLeft": "、".join(
            f"{c['id']} {max(0, c['effectiveLimit'] - c['usedRounds'])}" for c in channels
        ),
    }
    template = re.sub(
        r"{{#each inputs}}.*?{{/each}}", lambda _: "\n".join(inputs[-12:]), template, flags=re.DOTALL
    )
    for flag, kind in (("isTest", "test"), ("isReview", "review")):
        template = re.sub(
            "{{#if " + flag + "}}(.*?){{/if}}",
            lambda m, kind=kind: m[1] if spec["kind"] == kind else "",
            template,
            flags=re.DOTALL,
        )
    return re.sub(r"{{(\w+)}}", lambda m: str(values[m[1]]), template)
