"""Base DDL shared by fresh databases and numbered upgrades."""

PROFILE = """CREATE TABLE IF NOT EXISTS member_profiles(
    id TEXT PRIMARY KEY,name TEXT NOT NULL,vendor TEXT NOT NULL,model TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',instructions TEXT NOT NULL DEFAULT '',color TEXT,
    builtin INTEGER NOT NULL DEFAULT 0,archived INTEGER NOT NULL DEFAULT 0,version INTEGER NOT NULL DEFAULT 1)"""

BOARD_ITEMS = """CREATE TABLE IF NOT EXISTS board_items (
    id TEXT PRIMARY KEY,
    room_id TEXT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'todo',
    owner_id TEXT,
    summary TEXT NOT NULL DEFAULT '',
    priority INTEGER NOT NULL DEFAULT 0,
    artifact_ids_json TEXT NOT NULL DEFAULT '[]',
    updated_by TEXT NOT NULL DEFAULT 'system',
    updated_at TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1
)"""

BINDINGS = """CREATE TABLE IF NOT EXISTS host_bindings(room TEXT NOT NULL, member TEXT NOT NULL, vendor TEXT NOT NULL,
            native TEXT, model TEXT NOT NULL, verified INTEGER NOT NULL DEFAULT 0, last_seen INTEGER DEFAULT 0,
            PRIMARY KEY(room, member), UNIQUE(vendor, native))"""
