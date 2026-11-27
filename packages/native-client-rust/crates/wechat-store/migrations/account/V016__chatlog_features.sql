-- Local recall content retention snapshots and group mention records.
-- Snapshots preserve original message content before recall projection clears
-- the official profile row, without altering existing recall compliance routes.
CREATE TABLE IF NOT EXISTS recalled_snapshots(
    thread_id TEXT NOT NULL,
    server_id TEXT NOT NULL,
    message_id TEXT,
    sender_id TEXT,
    message_type INTEGER NOT NULL,
    app_message_type INTEGER,
    original_body TEXT,
    original_quote_json TEXT,
    original_link_json TEXT,
    media_summary_json TEXT,
    created_at INTEGER,
    captured_at TEXT NOT NULL,
    PRIMARY KEY(thread_id, server_id)
);
CREATE INDEX IF NOT EXISTS recalled_snapshots_captured ON recalled_snapshots(captured_at DESC);

CREATE TABLE IF NOT EXISTS mention_records(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    thread_id TEXT NOT NULL,
    server_id TEXT NOT NULL,
    message_id TEXT,
    sender_id TEXT,
    mention_kind TEXT NOT NULL CHECK(mention_kind IN ('direct', 'all')),
    summary TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    source TEXT NOT NULL DEFAULT 'agent',
    indexed_at TEXT NOT NULL,
    UNIQUE(thread_id, server_id)
);
CREATE INDEX IF NOT EXISTS mention_records_order ON mention_records(created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS mention_records_kind ON mention_records(mention_kind, created_at DESC, id DESC);

PRAGMA user_version=16;
