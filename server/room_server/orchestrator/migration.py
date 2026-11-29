"""Transactional schema installation for both pre-Ledger and populated databases."""

from ..base_tables import BOARD_ITEMS, PROFILE

TABLES = {
    "runs": """id TEXT PRIMARY KEY,room TEXT NOT NULL,state TEXT NOT NULL,revision INTEGER NOT NULL,
        plan_version INTEGER NOT NULL,updated_at TEXT NOT NULL,payload TEXT NOT NULL""",
    "plan_versions": "run_id TEXT,version INTEGER,actor TEXT,note TEXT,created_at TEXT,plan_json TEXT,PRIMARY KEY(run_id,version)",
    "task_runs": """run_id TEXT,task_id TEXT,iteration INTEGER,attempt INTEGER,room TEXT,owner TEXT,state TEXT,
        turn_key TEXT,board_item_id TEXT,payload TEXT NOT NULL,PRIMARY KEY(run_id,task_id,iteration,attempt)""",
    "member_locks": "room TEXT NOT NULL,member TEXT NOT NULL,run_id TEXT NOT NULL,task_id TEXT NOT NULL,iteration INTEGER NOT NULL,attempt INTEGER NOT NULL,PRIMARY KEY(room,member)",
    "desktop_lock": "singleton INTEGER PRIMARY KEY CHECK(singleton=1),room TEXT NOT NULL,run_id TEXT NOT NULL,task_id TEXT NOT NULL",
    "channel_use": "run_id TEXT,channel_id TEXT,scope_key INTEGER,used_messages INTEGER,payload TEXT,PRIMARY KEY(run_id,channel_id,scope_key)",
    "logs": "seq INTEGER PRIMARY KEY AUTOINCREMENT,run_id TEXT,kind TEXT,payload TEXT",
    "user_items": "id TEXT PRIMARY KEY,run_id TEXT,room TEXT,blocking INTEGER,resolved INTEGER,payload TEXT",
    "timers": "id TEXT PRIMARY KEY,run_id TEXT,due_at REAL,note TEXT,fired INTEGER DEFAULT 0",
    "turn_links": "room TEXT,turn_key TEXT,run_id TEXT,task_id TEXT,iteration INTEGER,attempt INTEGER,actor_role TEXT,PRIMARY KEY(room,turn_key)",
    "sessions": "run_id TEXT PRIMARY KEY,room TEXT,vendor TEXT,native_thread TEXT,active_tier TEXT,model TEXT,effort TEXT,token_hash TEXT UNIQUE,calls INTEGER DEFAULT 0",
    "check_jobs": "id TEXT PRIMARY KEY,run_id TEXT,room TEXT,iteration INTEGER,argv TEXT,workspace TEXT,state TEXT",
    "check_grants": "id TEXT PRIMARY KEY,run_id TEXT,argv TEXT,workspace TEXT,granted_at TEXT,UNIQUE(run_id,argv,workspace)",
    "habits": "scope_key TEXT PRIMARY KEY,revision INTEGER,updated_at TEXT,markdown TEXT",
    "habit_suggestions": "id TEXT PRIMARY KEY,run_id TEXT,room TEXT,state TEXT,payload TEXT",
    "templates": "id TEXT PRIMARY KEY,room TEXT,revision INTEGER,payload TEXT",
    "wakes": "seq INTEGER PRIMARY KEY AUTOINCREMENT,run_id TEXT,tier TEXT,reason TEXT",
    "messages": "message TEXT PRIMARY KEY,run_id TEXT NOT NULL",
    "scopes": "token_hash TEXT PRIMARY KEY,run_id TEXT,room TEXT,member TEXT,turn_key TEXT,attempt INTEGER",
}


def install(conn):
    conn.execute(PROFILE)
    conn.execute(BOARD_ITEMS)
    for table, columns in {
        "member_profiles": {"aliases": "TEXT NOT NULL DEFAULT '[]'"},
        "board_items": {"run_id": "TEXT", "orchestrator_task_id": "TEXT", "iteration": "INTEGER"},
    }.items():
        existing = {r[1] for r in conn.execute(f"PRAGMA table_info({table})")}
        for name, kind in columns.items():
            if name not in existing:
                conn.execute(f"ALTER TABLE {table} ADD COLUMN {name} {kind}")
    # A legacy ordinary member remains ordinary even if its public ID collides.
    seat = "orchestrator"
    if conn.execute("SELECT 1 FROM member_profiles WHERE id=? AND builtin=0", (seat,)).fetchone():
        seat = "@orchestrator"
    conn.execute(
        "INSERT OR IGNORE INTO member_profiles(id,name,vendor,model,builtin) VALUES(?,?,?,?,1)",
        (seat, "指挥者", "openai", "gpt-6.2-astra"),
    )
    for suffix, ddl in TABLES.items():
        conn.execute(f"CREATE TABLE IF NOT EXISTS orchestrator_{suffix}({ddl})")
    conn.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS orchestrator_board ON board_items(run_id,orchestrator_task_id,iteration)"
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS orchestrator_page ON orchestrator_runs(room,updated_at DESC,id DESC)"
    )
    conn.execute("CREATE INDEX IF NOT EXISTS orchestrator_log_page ON orchestrator_logs(run_id,seq)")
    conn.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS orchestrator_native_thread ON orchestrator_sessions(vendor,native_thread) WHERE native_thread IS NOT NULL"
    )
    conn.execute("CREATE INDEX IF NOT EXISTS orchestrator_due ON orchestrator_timers(fired,due_at)")
