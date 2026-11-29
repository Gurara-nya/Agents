"""Join process receipts and retention summaries to stable run ownership."""

import json

from ..process_trace import duration
from .store import blank_usage

COUNTERS = (
    "turns",
    "measuredTurns",
    "durationMs",
    "inputTokens",
    "outputTokens",
    "totalTokens",
    "cachedInputTokens",
    "reasoningOutputTokens",
)


def aggregate(sql, rid, query=None):
    query = query or {}
    result = blank_usage()
    buckets = {key: {} for key in ("byMember", "byTask", "byIteration")}
    rows = sql.execute(
        """SELECT l.*,p.member,p.model,p.started,p.ended,ret.summary,
       (SELECT attributes FROM process_steps WHERE room=l.room AND run=l.turn_key AND category='usage'
        AND kind='tokens' ORDER BY updated DESC,seq DESC LIMIT 1) AS usage
       FROM orchestrator_turn_links l LEFT JOIN process_runs p ON p.room=l.room AND p.id=l.turn_key
       LEFT JOIN retired_runs ret ON ret.room=l.room AND ret.id=l.turn_key WHERE l.run_id=?""",
        (rid,),
    )
    for row in rows:
        old = json.loads(row["summary"] or "{}")
        started = row["started"] or old.get("startedAt")
        if not started or started[:10] < query.get("from", "") or started[:10] > query.get("to", "9999"):
            continue
        usage = json.loads(row["usage"]) if row["usage"] else old.get("usage") or {}
        member = row["member"] or old.get("memberId")
        model = row["model"] or old.get("model")
        metrics = {k: int(usage.get(k) or 0) for k in COUNTERS}
        metrics.update(
            turns=1,
            measuredTurns=int(bool(usage)),
            durationMs=duration(started, row["ended"] or old.get("finishedAt")) or 0,
        )
        metrics["totalTokens"] = metrics["totalTokens"] or metrics["inputTokens"] + metrics["outputTokens"]
        conductor = int(row["actor_role"] == "conductor")
        result["conductorTurns"] += conductor
        dimensions = {
            "byMember": {"memberId": member, "actorRole": row["actor_role"], "model": model},
            "byIteration": {"iteration": row["iteration"]},
        }
        if row["task_id"]:
            dimensions["byTask"] = {
                "taskId": row["task_id"],
                "iteration": row["iteration"],
                "ownerId": member,
            }
        for key, value in metrics.items():
            result[key] += value
        for key, labels in dimensions.items():
            bucket = buckets[key].setdefault(
                tuple(labels.values()), {**labels, **dict.fromkeys(COUNTERS, 0), "estimatedUsd": None}
            )
            for field, value in metrics.items():
                bucket[field] += value
            if key == "byIteration":
                bucket["conductorTurns"] = bucket.get("conductorTurns", 0) + conductor
    for k, v in buckets.items():
        result[k] = list(v.values())
    return result
