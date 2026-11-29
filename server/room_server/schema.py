"""Numbered, transactional schema upgrades. SQLite's online backup includes committed WAL pages."""

import sqlite3
import time
import uuid
from contextlib import closing
from pathlib import Path

TYPED = {"approval": "approvals", "artifact": "artifacts", "member": "member_states"}
CONTROL = {"cancel", "depth"}
EFFECT_KINDS = {"scribeJob": "scribe", "briefJob": "brief"}


def backup(conn, path, version):
    if (
        path == ":memory:"
        or not conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' LIMIT 1").fetchone()
    ):
        return None
    directory = Path(path).resolve().parent / "backups"
    directory.mkdir(exist_ok=True)
    target = directory / f"schema-{version}-{time.strftime('%Y%m%d-%H%M%S')}-{uuid.uuid4().hex[:8]}.sqlite3"
    with closing(sqlite3.connect(target)) as copy:
        conn.backup(copy)
        if copy.execute("PRAGMA quick_check").fetchone()[0] != "ok":
            raise RuntimeError("迁移前备份完整性校验失败")
    return target


def typed_state(conn):
    fields = {
        "approvals": ",member TEXT GENERATED ALWAYS AS (json_extract(payload,'$.memberId')) VIRTUAL,resolved TEXT GENERATED ALWAYS AS (json_extract(payload,'$.resolvedOptionId')) VIRTUAL",
        "artifacts": ",artifact_kind TEXT GENERATED ALWAYS AS (json_extract(payload,'$.kind')) VIRTUAL,project TEXT GENERATED ALWAYS AS (json_extract(payload,'$.projectId')) VIRTUAL",
        "member_states": ",status TEXT GENERATED ALWAYS AS (json_extract(payload,'$.status')) VIRTUAL",
    }
    for table, extra in fields.items():
        conn.execute(
            f"CREATE TABLE IF NOT EXISTS {table}(room TEXT NOT NULL,id TEXT NOT NULL,payload TEXT NOT NULL {extra},PRIMARY KEY(room,id))"
        )
    conn.execute("CREATE INDEX IF NOT EXISTS approvals_state ON approvals(room,resolved)")
    conn.execute("CREATE INDEX IF NOT EXISTS artifacts_project ON artifacts(project,artifact_kind)")
    conn.execute("CREATE INDEX IF NOT EXISTS member_state_status ON member_states(room,status)")
    conn.execute(
        "CREATE TABLE IF NOT EXISTS control_state(kind TEXT,room TEXT,id TEXT,payload TEXT NOT NULL,PRIMARY KEY(kind,room,id))"
    )
    conn.execute("""CREATE TABLE IF NOT EXISTS effects(kind TEXT,room TEXT,key TEXT,payload TEXT NOT NULL,state TEXT NOT NULL DEFAULT 'queued',
          due_at REAL NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0,last_error TEXT,generation INTEGER NOT NULL DEFAULT 1,PRIMARY KEY(kind,room,key))""")
    conn.execute("CREATE INDEX IF NOT EXISTS due_effects ON effects(state,due_at,kind)")
    if conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='host_objects'").fetchone():
        for kind, table in TYPED.items():
            conn.execute(
                f"INSERT OR IGNORE INTO {table}(room,id,payload) SELECT room,id,payload FROM host_objects WHERE kind=? ORDER BY rowid",
                (kind,),
            )
        for kind in CONTROL:
            conn.execute(
                "INSERT OR IGNORE INTO control_state SELECT kind,room,id,payload FROM host_objects WHERE kind=?",
                (kind,),
            )
        for k, kind in EFFECT_KINDS.items():
            conn.execute(
                """INSERT OR IGNORE INTO effects(kind,room,key,payload,state,attempts,last_error)
                SELECT ?,room,id,payload,CASE json_extract(payload,'$.state') WHEN 'done' THEN 'done' WHEN 'failed' THEN 'failed' ELSE 'queued' END,
                CASE WHEN json_extract(payload,'$.state')='failed' THEN 3 ELSE 0 END,json_extract(payload,'$.error') FROM host_objects WHERE kind=?""",
                (kind, k),
            )
        kinds = (*TYPED, *CONTROL, *EFFECT_KINDS)
        conn.execute("DELETE FROM host_objects WHERE kind IN (" + ",".join("?" for _ in kinds) + ")", kinds)


def collaboration_tables(conn):
    columns = {r[1] for r in conn.execute("PRAGMA table_info(board_items)")}
    for name, definition in {
        "depends_on": "TEXT NOT NULL DEFAULT '[]'",
        "claimed_by": "TEXT",
        "claimed_at": "TEXT",
        "acceptance": "TEXT",
        "paths": "TEXT NOT NULL DEFAULT '[]'",
        "mandate": "TEXT",
    }.items():
        if name not in columns:
            conn.execute(f"ALTER TABLE board_items ADD COLUMN {name} {definition}")
    conn.execute("CREATE INDEX IF NOT EXISTS board_claims ON board_items(room_id,status,claimed_by)")
    conn.execute(
        """CREATE TABLE IF NOT EXISTS reviews(room TEXT,id TEXT PRIMARY KEY,reviewer TEXT,author TEXT,target TEXT,state TEXT,payload TEXT NOT NULL)"""
    )
    conn.execute(
        "CREATE TABLE IF NOT EXISTS review_comments(room TEXT,id TEXT PRIMARY KEY,review TEXT,artifact TEXT,path TEXT,line INTEGER,side TEXT,severity TEXT,payload TEXT NOT NULL)"
    )
    conn.execute("CREATE INDEX IF NOT EXISTS review_by_item ON review_comments(room,review,artifact)")
    conn.execute(
        "CREATE TABLE IF NOT EXISTS automations(id TEXT PRIMARY KEY,room TEXT,enabled INTEGER,payload TEXT NOT NULL)"
    )
    conn.execute(
        "CREATE TABLE IF NOT EXISTS automation_receipts(automation TEXT,slot TEXT,message TEXT,PRIMARY KEY(automation,slot))"
    )


from .orchestrator.migration import install as orchestrator_tables


def model_inheritance(conn):
    from .base_tables import BINDINGS

    conn.execute(BINDINGS)
    if "model_source" not in {row[1] for row in conn.execute("PRAGMA table_info(host_bindings)")}:
        conn.execute("ALTER TABLE host_bindings ADD COLUMN model_source TEXT NOT NULL DEFAULT 'profile' CHECK(model_source IN ('seat','profile'))")
        conn.execute("""UPDATE host_bindings SET model_source='seat' WHERE NOT EXISTS(
            SELECT 1 FROM member_profiles p WHERE p.id=host_bindings.member AND p.model=host_bindings.model)""")
    conn.execute("""CREATE TRIGGER IF NOT EXISTS inherit_profile_model AFTER UPDATE OF model ON member_profiles
        WHEN NEW.model<>OLD.model BEGIN
          UPDATE host_bindings SET model=NEW.model,verified=0 WHERE member=NEW.id AND model_source='profile';
        END""")


MIGRATIONS = ((4, typed_state), (5, collaboration_tables), (6, orchestrator_tables), (7, model_inheritance))


def migrate(conn, path, initial_backup=None):
    for version, apply in MIGRATIONS:
        old = conn.execute("PRAGMA user_version").fetchone()[0]
        if old >= version:
            continue
        if initial_backup and (version != MIGRATIONS[0][0] or old < 3):
            backup(conn, path, old)
        try:
            conn.execute("BEGIN IMMEDIATE")
            apply(conn)
            conn.execute(f"PRAGMA user_version={version}")
            conn.commit()
        except BaseException:
            conn.rollback()
            raise
