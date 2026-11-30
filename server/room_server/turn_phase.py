"""Derive the visible turn phase from scoped messages, dispatch receipts and public steps."""

import json

from .tool_activity import (
    ROUNDTABLE_ACTIONS,
    clean,
    member_ids,
    phase,
    tool_identity,
    tool_kind,
    tool_phase,
)

TERMINAL_STATES = {"done", "cancelled", "failed", "uncertain"}


def step_identity(attrs, title):
    namespace = attrs.get("namespace")
    server = attrs.get("server")
    if (
        not server
        and isinstance(namespace, str)
        and (namespace == "roundtable" or namespace.startswith(("mcp__", "mcp_")))
    ):
        server = namespace
    name = attrs.get("tool") or attrs.get("toolName")
    if name:
        return tool_identity(server, name)
    server, tool = tool_identity(server, title)
    return (server, tool) if server else ("", "")


def step_info(trace, row):
    attrs = json.loads(row["attributes"])
    server, tool = step_identity(attrs, row["title"])
    kind = attrs.get("toolKind")
    if row["category"] == "tools" or row["kind"] == "roundtableAction":
        kind = "mcp" if server == "roundtable" and tool else tool_kind(attrs.get("nativeType"), tool, kind)
    detail = attrs.get("resultSummary") if row["state"] in ("done", "failed") else None
    detail = detail or attrs.get("inputSummary") or attrs.get("command") or attrs.get("path")
    if not detail and row["category"] in ("approvals", "progress", "plan") and row["chars"]:
        detail = trace.public_text(row["seq"])
    return {
        "stepId": row["id"],
        "group": row["category"],
        "kind": row["kind"],
        "title": row["title"],
        "status": row["state"],
        "toolKind": kind,
        "server": server or None,
        "tool": tool or None,
        "detail": clean(detail or row["title"])[:160],
    }


def message_context(store, room, key, source, origin, member, state):
    db = store.sql
    if origin == "milestone":
        author = db.execute(
            "SELECT author_id FROM minutes_entries WHERE room_id=? AND milestone_id=? AND track='participant' ORDER BY seq DESC LIMIT 1",
            (room, source),
        ).fetchone()
        return (author[0] if author else None), [], False
    parent = db.execute(
        "SELECT json_extract(payload,'$.authorId'),round_id FROM host_messages WHERE room=? AND id=?",
        (room, source),
    ).fetchone()
    author = parent[0] if parent else None
    msg = db.execute(
        """SELECT json_extract(payload,'$.to'),length(json_extract(payload,'$.body'))>0
                      FROM host_messages WHERE room=? AND id=?""",
        (room, key),
    ).fetchone()
    targets = member_ids(json.loads(msg[0] or "[]")) if msg else []
    working = state not in TERMINAL_STATES
    job = db.execute(
        "SELECT task FROM host_work WHERE room=? AND member=? AND reply=?", (room, member, key)
    ).fetchone()
    if job and job[0] and parent and working and not targets:
        # 讨论协议的回合由宿主的阶段事件（作者是 system）触发，但发言是写给其他参与者的（裁决写给你），
        # 不能把“交给谁”退回成触发者，否则卡片上会显示“交付给 system”。
        full = store.task(room, job[0])
        debate = full.get("debate") if full.get("protocol") == "debate" else None
        if debate:
            turn = debate.get("turns", {}).get(key)
            phase = turn["phase"] if turn else (debate.get("phase") if source == debate.get("phaseSource") else None)
            if phase == "verdict":
                return author, ["user"], bool(msg and msg[1])
            if phase:
                others = [m for m in full.get("participantIds") or [] if m != member]
                return author, others, bool(msg and msg[1])
    if job and job[0] and parent:
        plan = store.obj("flowTask", room, parent[1], {})
        if plan.get("id") != job[0]:
            plan = store.obj("task", room, "current", {})
        if plan.get("id") == job[0]:
            chain = plan.get("chain") or []
            hop = next(
                (h for h in reversed(chain) if h.get("fromTurnKey") == key or h.get("messageId") == key),
                None,
            )
            if hop:
                targets = member_ids(hop.get("to"))
            elif working and not targets and plan.get("holderId") == member:
                people = plan.get("participantIds") or []
                n = len(chain) + 1
                if people:
                    last = (
                        n >= (plan.get("handoffLimit") or 32)
                        or plan.get("mode") == "relay"
                        and n >= len(people)
                    )
                    targets = ["user"] if last else member_ids(people[n % len(people)])
    if working and not targets and author and author != "system":
        targets = [author]
    return author, targets, bool(msg and msg[1])


def add_phase(trace, card, room, key, source, origin, member, *, attempt=1):
    state = card["state"]
    author, targets, has_body = message_context(trace.s, room, key, source, origin, member, state)
    entry=trace.s.streams.drafts.get((room,key))
    if entry and (entry.length or entry.pending):has_body=True
    current = None
    selected_attrs = {}
    floor = 0
    if attempt > 1:
        setup = trace.step_id(room, key, "setup", f"setup-{attempt}")
        receipt = trace.sql.execute(
            "SELECT seq FROM process_steps WHERE room=? AND run=? AND id=?", (room, key, setup)
        ).fetchone()
        floor = receipt[0] if receipt else 2**63 - 1
    if state in TERMINAL_STATES:
        if state == "done" and not targets:
            receipt = trace.sql.execute(
                """SELECT json_extract(attributes,'$.targetMemberIds') FROM process_steps
                WHERE room=? AND run=? AND seq>=? AND state='done' AND json_extract(attributes,'$.server')='roundtable'
                AND json_extract(attributes,'$.tool') IN ('send_message','minutes_append')
                AND json_array_length(attributes,'$.targetMemberIds')>0 ORDER BY step_revision DESC,seq DESC LIMIT 1""",
                (room, key, floor),
            ).fetchone()
            if receipt:
                targets = member_ids(json.loads(receipt[0]))
        code = "delivered" if state == "done" and targets else state
    else:
        active = trace.sql.execute(
            """SELECT * FROM process_steps WHERE room=? AND run=? AND seq>=? AND state IN ('pending','running','waiting')
            AND (category IN ('approvals','tools') OR kind='roundtableAction') ORDER BY step_revision DESC,seq DESC""",
            (room, key, floor),
        )
        rank = 4
        active_targets = None
        for row in active:
            attrs = json.loads(row["attributes"])
            server, tool = step_identity(attrs, row["title"])
            semantic = server == "roundtable" and tool in ROUNDTABLE_ACTIONS
            if semantic and tool in ("minutes_append", "send_message") and not active_targets:
                active_targets = member_ids(attrs.get("targetMemberIds"))
            ordinary = tool_kind(attrs.get("nativeType"), tool, attrs.get("toolKind"))
            recognized = tool_phase({"group": row["category"], "toolKind": ordinary})
            priority = 0 if row["category"] == "approvals" else 1 if semantic else 2 if recognized else 3
            if priority < rank:
                current = step_info(trace, row)
                selected_attrs = attrs
                rank = priority
        if active_targets:
            targets = active_targets
        code = tool_phase(current) if current else None
        if not code:
            if origin == "milestone" and state == "running":
                code = "writing_minutes"
            elif has_body:
                code = "responding"
            elif trace.sql.execute(
                """SELECT 1 FROM process_steps WHERE room=? AND run=? AND seq>=? AND
                (category='plan' OR (category='progress' AND kind IN ('summary','activity','narration'))) LIMIT 1""",
                (room, key, floor),
            ).fetchone():
                code = "thinking"
            else:
                code = "received_task"
    target = None
    detail = ""
    if current and tool_phase(current) == code:
        target = (
            current["tool"]
            or selected_attrs.get("command")
            or selected_attrs.get("path")
            or current["title"]
        )
        detail = current["detail"]
    elif code == "writing_minutes":
        target = "minutes_append"
    elif code == "thinking" and card.get("latestNarration"):
        detail = card["latestNarration"]["text"]
    card.update(
        sourceAuthorId=author,
        targetMemberIds=targets,
        current=current,
        phase=phase(code, author, targets, target, detail),
    )
    return card
