"""Sequence-accounted in-memory events for explicitly negotiated live text streams."""

from collections import deque

from .models import utc_now_iso


class LiveJournal:
    def __init__(self, store):
        self.s = store
        self.sql = store.sql
        self.db = store.db
        self.frames = deque(maxlen=2048)
        self.clients = {}
        self.db.live = self
        self.sql.execute(
            "CREATE TABLE IF NOT EXISTS live_watermark(id INTEGER PRIMARY KEY CHECK(id=1),last_seq INTEGER NOT NULL)"
        )
        row = self.sql.execute("SELECT last_seq FROM live_watermark WHERE id=1").fetchone()
        if row:
            self.s.replay_epoch = max(self.s.replay_epoch, row[0])

    def enabled(self):
        return bool(self.clients) and all(self.clients.values())

    def emit(self, kind, data):
        # Reserving from the same SQLite sequence keeps durable and transient frames in one cursor space.
        value = self.sql.execute(
            "UPDATE sqlite_sequence SET seq=seq+1 WHERE name='events' RETURNING seq"
        ).fetchone()
        if not value:
            self.sql.execute("INSERT INTO sqlite_sequence(name,seq) VALUES('events',1)")
            seq = 1
        else:
            seq = value[0]
        self.sql.execute(
            "INSERT INTO live_watermark VALUES(1,?) ON CONFLICT(id) DO UPDATE SET last_seq=excluded.last_seq",
            (seq,),
        )
        frame = {"seq": seq, "type": kind, "createdAt": utc_now_iso(), "data": data}

        def publish():
            if len(self.frames) == self.frames.maxlen:
                self.s.replay_epoch = max(self.s.replay_epoch, self.frames[0]["seq"])
            self.frames.append(frame)
            if self.db.event_listener:
                self.db.event_listener()

        self.db.after_commit(publish)
        return seq

    def replay(self, events, cursor, limit):
        if not self.frames or cursor >= self.frames[-1]["seq"]:
            return events
        return sorted([*events, *(e for e in self.frames if e["seq"] > cursor)], key=lambda e: e["seq"])[
            :limit
        ]

    def snapshots(self):
        with self.s.transaction():
            for room, mid in tuple(self.s.streams.drafts):
                self.s.streams.flush(room, mid)
                msg = self.s.message(room, mid)
                self.emit(
                    "message.updated",
                    {
                        "roomId": room,
                        "messageId": mid,
                        "revision": msg["revision"],
                        "patch": {"body": msg["body"], "state": msg["state"], "updatedAt": msg["updatedAt"]},
                    },
                )
