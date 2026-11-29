"""Repeat the B1/B4/B5 fixture against an isolated, unstarted host."""

import asyncio
import json
import tempfile
import time
from pathlib import Path

from room_server.http_api import create_default_server


async def main():
    with tempfile.TemporaryDirectory() as t:
        h = create_default_server(Path(t) / "test.db", native_projects=False)
        try:
            d = h.db
            s = h.s
            d.upsert_project(project_id="p", name="p", path=t)
            d.create_room(room_id="r", project_id="p", name="r", member_ids=["sol"])
            with s.transaction():
                s.post("r", "user", "root", mid="root")
                s.post("r", "sol", "", mid="reply", reply_to="root", state="streaming")
            s.sql.execute("create temp table write_count(n)")
            s.sql.execute(
                "create temp trigger wc after update on host_messages when new.id='reply' begin insert into write_count values(1);end"
            )
            for _ in range(500):
                s.append_text("r", "reply", "😀中文abcdef!")
            with s.transaction():
                s.change("r", "reply", body="😀中文abcdef!" * 500, state="done")
            delta = s.sql.execute("select count(*) from events where type='message.delta'").fetchone()[0]
            writes = s.sql.execute("select count(*) from write_count").fetchone()[0]
            with s.transaction():
                for i in range(998):
                    s.sql.execute(
                        "insert into host_messages(id,room,payload) values(?,?,?)",
                        (
                            str(i),
                            "r",
                            json.dumps(
                                {
                                    "roomId": "r",
                                    "id": str(i),
                                    "body": "公开测试",
                                    "authorId": "sol",
                                    "createdAt": "now",
                                    "state": "done",
                                }
                            ),
                        ),
                    )
                for i in range(200):
                    s.save("artifact", "r", str(i), {"id": str(i), "diff": "x" * 65536, "kind": "patch"})
                for i in range(500):
                    s.save(
                        "approval",
                        "r",
                        str(i),
                        {"id": str(i), "detail": "x" * 3000, "resolvedOptionId": "ok" if i < 496 else None},
                    )
            tic = time.perf_counter()
            snap = h.snapshot("r", "device", {"shape": "v2"})
            ms = (time.perf_counter() - tic) * 1000
            with s.transaction():
                for i in range(1000, 5000):
                    s.sql.execute(
                        "insert into host_messages(id,room,payload) values(?,?,?)",
                        (
                            str(i),
                            "r",
                            json.dumps(
                                {
                                    "roomId": "r",
                                    "id": str(i),
                                    "body": "公开测试",
                                    "authorId": "sol",
                                    "createdAt": "now",
                                    "state": "done",
                                }
                            ),
                        ),
                    )
            tic = time.perf_counter()
            res = await h.search.query("r", {"q": "测试"})
            first = (time.perf_counter() - tic) * 1000
            delays = []
            job = asyncio.create_task(asyncio.to_thread(h.search.batch, 200))
            while not job.done():
                tic = time.perf_counter()
                await asyncio.sleep(0.005)
                delays.append(max(0, (time.perf_counter() - tic - 0.005) * 1000))
            await job
            print(
                {
                    "deltas": delta,
                    "writes": writes,
                    "snapshotBytes": len(json.dumps(snap, ensure_ascii=False).encode()),
                    "snapshotMs": round(ms, 2),
                    "searchMs": round(first, 2),
                    "pending": res["indexing"]["pending"],
                    "lagMs": round(max(delays, default=0), 2),
                }
            )
        finally:
            h.q.trace.close()
            h.db.close()


if __name__ == "__main__":
    asyncio.run(main())
