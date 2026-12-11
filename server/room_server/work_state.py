"""Single write path for durable room deliveries. Only SQLite receipts advance delivery state."""

from dataclasses import dataclass

from .storage import new_id

TRANSITIONS = {
    "preparing": ("queued",),
    "working": ("preparing",),
    "done": ("working", "preparing"),
    "failed": ("working", "preparing", "queued"),
    "uncertain": ("working", "preparing"),
    "cancelled": ("queued", "preparing", "working"),
    # working → queued 只用于宿主重启后让人工席位重新等待粘贴（见 Recovery.recover）。
    "queued": ("preparing", "working"),
}


@dataclass(frozen=True)
class Delivery:
    id: int
    room: str
    member: str
    source: str
    reply: str
    task: str | None
    state: str
    native_turn: str | None

    def __getitem__(self, name):
        return getattr(self, name)


def enqueue(store, room, source, member, task):
    before = store.room_active(room)
    cur = store.sql.execute(
        "INSERT OR IGNORE INTO host_work(room,member,source,reply,task,state) VALUES(?,?,?,?,?,'queued')",
        (room, member, source, new_id("reply"), task),
    )
    if cur.rowcount:
        store.delivery(room, source, member, "queued")
        if not before:
            store.room_activity_changed(room, before)
    return store.sql.execute(
        "SELECT reply FROM host_work WHERE room=? AND source=? AND member=?", (room, source, member)
    ).fetchone()[0]


def transition(store, key, state, *, expected=None):
    states = (expected,) if expected else TRANSITIONS[state]
    changed = store.sql.execute(
        "UPDATE host_work SET state=? WHERE id=? AND state IN (" + ",".join("?" for _ in states) + ")",
        (state, key, *states),
    )
    if changed.rowcount and state in ("done", "failed", "uncertain", "cancelled"):
        room = store.sql.execute("SELECT room FROM host_work WHERE id=?", (key,)).fetchone()[0]
        store.room_activity_changed(room, True)
    return changed


def native_started(store, key, native):
    store.sql.execute("UPDATE host_work SET native_turn=? WHERE id=?", (native, key))
