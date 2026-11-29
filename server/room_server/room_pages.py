"""Opt-in bounded snapshots and room-scoped keyset pagination."""

import json

from .file_store import ApiError, number
from .models import MinuteTrack


def minutes_page(db, room, query):
    limit = number(query.get("limit"), 50, 1, 200, "limit")
    where = ["room_id=?"]
    args = [room]
    if track := query.get("track"):
        where.append("track=?")
        args.append(MinuteTrack(track).value)
    if cursor := query.get("before"):
        anchor = db._conn.execute(
            "SELECT aligned_at,seq FROM minutes_entries WHERE room_id=? AND id=?", (room, cursor)
        ).fetchone()
        if not anchor:
            raise ApiError(404, "minute_not_found", "纪要游标不在此桌")
        where.append("(aligned_at,seq)<(?,?)")
        args.extend(anchor)
    rows = db._conn.execute(
        "SELECT * FROM minutes_entries WHERE "
        + " AND ".join(where)
        + " ORDER BY aligned_at DESC,seq DESC LIMIT ?",
        (*args, limit + 1),
    ).fetchall()
    entries = [db._row_to_minute(r).to_json() for r in reversed(rows[:limit])]
    return {"roomId": room, "entries": entries, "nextBefore": entries[0]["id"] if len(rows) > limit else None}


def approval_page(store, room, query, *, compact=False):
    limit = number(query.get("limit"), 50, 1, 200, "limit")
    where = ["room=?"]
    args = [room]
    state = query.get("state")
    if state:
        if state not in ("pending", "resolved"):
            raise ApiError(400, "invalid_filter", "审批状态无效")
        where.append(
            "json_extract(payload,'$.resolvedOptionId') IS " + ("NULL" if state == "pending" else "NOT NULL")
        )
    if before := query.get("before"):
        anchor = store.sql.execute(
            "SELECT rowid FROM approvals WHERE room=? AND id=?", (room, before)
        ).fetchone()
        if not anchor:
            raise ApiError(404, "approval_not_found", "审批游标不在此桌")
        where.append("rowid<?")
        args.append(anchor[0])
    select = (
        "json_remove(payload,'$.changes','$.detail') AS value,substr(json_extract(payload,'$.detail'),1,256) AS preview"
        if compact
        else "payload AS value"
    )
    rows = store.sql.execute(
        "SELECT " + select + " FROM approvals WHERE " + " AND ".join(where) + " ORDER BY rowid DESC LIMIT ?",
        (*args, limit + 1),
    ).fetchall()
    items = [
        {**json.loads(r["value"]), **({"detail": r["preview"], "compact": True} if compact else {})}
        for r in rows[:limit]
    ]
    return {"roomId": room, "items": items, "nextBefore": items[-1]["id"] if len(rows) > limit else None}


def bounded_extras(store, room):
    minutes = minutes_page(store.db, room, {"limit": 50})
    pending = approval_page(store, room, {"state": "pending", "limit": 200}, compact=True)
    resolved = approval_page(store, room, {"state": "resolved", "limit": 20}, compact=True)
    rows = store.sql.execute(
        """SELECT json_remove(payload,'$.diff','$.detail','$.changes') AS meta,
        length(CAST(json_extract(payload,'$.diff') AS BLOB)) AS bytes FROM artifacts
        WHERE room=? ORDER BY rowid DESC LIMIT 51""",
        (room,),
    ).fetchall()
    return {
        "minutes": minutes["entries"],
        "minutesCursor": minutes["nextBefore"],
        "artifacts": [
            {**json.loads(r["meta"]), "diffBytes": json.loads(r["meta"]).get("diffBytes", r["bytes"] or 0)}
            for r in rows[:50]
        ],
        "artifactsNextOffset": 50 if len(rows) > 50 else None,
        "approvals": pending["items"] + resolved["items"],
        "pendingApprovalsCursor": pending["nextBefore"],
        "resolvedApprovalsCursor": resolved["nextBefore"],
    }
