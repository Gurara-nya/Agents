"""A member's orchestration attempt has its own cwd, native session and bearer."""

import secrets
import time
from pathlib import Path

from ..file_store import ApiError
from .conductor import PROMPTS, hashed
from .engine import spec_for, workspace


async def launch(e, row):
    room, member, key = row["room"], row["member"], row["reply"]
    r, t = e.linked(room, key)
    spec = spec_for(r, t["taskId"])
    fleet = e.h.f
    await fleet.retire(room, member)
    profile = e.s.profiles.profile(member)
    view = fleet.settings.view(room, member)
    plan_gate_readonly = any(v["source"] == "planGate" for v in view["permission"]["restrictions"])
    settings = dict(view["effective"])
    readonly = spec["access"] == "read-only" or r["observeOnly"]
    if profile["vendor"] == "manual" and not readonly:
        raise ApiError(
            409, "manual_seat_readonly", "人工席位只能接只读任务（方案、审阅、第二意见），写文件的任务请派给模型成员"
        )
    if readonly:
        settings.update(accessMode="read-only", approvalPolicy="never", agyMode="plan", agyTurbo=False)
        fleet.turn_policy[room, member] = "read-only"
    root = e.trees.root(r)
    seat, sub, _, _ = e.s.profiles.target(room, member, fleet.root)
    if Path(seat.path).resolve() != root:
        raise ApiError(409, "workspace_unavailable", "任务工作目录与成员项目不一致")
    rel = spec["workspace"] or sub
    cwd = workspace(root, rel)
    if not cwd.is_relative_to(workspace(root, sub)):
        raise ApiError(409, "workspace_unavailable", "任务超出成员的已授予工作目录")
    work = fleet.workspace(room, member)
    if t.get("_isolate"):
        tree = e.trees.ensure(r, member)
        cwd = workspace(tree["worktreeRoot"], rel)
        work.update(isolation="worktree", worktreeRoot=tree["worktreeRoot"], baseCommit=tree["baseCommit"])
        with e.s.transaction():
            t["worktree"] = tree
            e.save(r)
    elif spec["kind"] in ("test", "review") and r["integration"]["commit"]:
        cwd = workspace(e.trees.checkout(r, member, r["integration"]["commit"]), rel)
    work.update(
        configuredCwd=str(cwd),
        displayCwd=str(cwd),
        available=True,
        runId=r["id"],
        taskReadOnly=readonly,
        planGateReadOnly=plan_gate_readonly,
    )
    fleet.run_workspaces[room, member] = work
    token = secrets.token_urlsafe(32)
    peer = e.conductor.peer(profile["vendor"], cwd, token, settings, "member")
    peer.launch_cwd = str(cwd)
    fleet.peers[room, member] = peer, not readonly, token
    fleet.last_used[room, member] = time.monotonic()
    with e.s.transaction():
        e.sql.execute(
            "INSERT INTO orchestrator_scopes VALUES(?,?,?,?,?,?)",
            (hashed(token), r["id"], room, member, key, t["attempt"]),
        )
    await peer.start()
    sid = await peer.setup(None, settings["model"], settings["accessMode"] != "read-only")
    with e.s.transaction():
        e.s.save(
            "runNative",
            room,
            key,
            {"thread": sid, "vendor": profile["vendor"], "model": peer.model, "workspace": work},
        )
    if getattr(peer, "reported_cwd", None) and Path(peer.reported_cwd).resolve() != cwd:
        raise ApiError(409, "workspace_unavailable", "成员原生会话工作目录不匹配")
    if readonly and getattr(peer, "applied", {}).get("accessMode") != "read-only":
        raise ApiError(409, "readonly_unsupported", "未确认成员只读设置")
    return peer


def prompt(e, row, text):
    r, t = e.linked(row["room"], row["reply"])
    with e.s.transaction():
        for c in r["channels"]:
            if t["ownerId"] in c["unreadByMember"]:
                c["unreadByMember"][t["ownerId"]] = 0
        e.save(r)
    from .prompt import assignment

    source = e.s.message(row["room"], row["source"])
    envelope = assignment(
        PROMPTS["assignment"],
        r,
        t,
        spec_for(r, t["taskId"]),
        e.h.f.workspace(row["room"], row["member"])["configuredCwd"],
        source["body"],
        names={p["id"]: p["name"] for p in e.s.profiles.roster(row["room"])},
    )
    return envelope + "\n" + text
