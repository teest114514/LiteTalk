CREATE TABLE IF NOT EXISTS scheduled_summary_deliveries(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    job_id TEXT NOT NULL,
    rule_id TEXT NOT NULL,
    rule_name TEXT NOT NULL,
    recipient_id TEXT NOT NULL,
    status TEXT NOT NULL,
    error TEXT,
    is_test INTEGER NOT NULL DEFAULT 0,
    sent_at INTEGER NOT NULL,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS scheduled_summary_deliveries_job ON scheduled_summary_deliveries(job_id, id DESC);
CREATE INDEX IF NOT EXISTS scheduled_summary_deliveries_sent ON scheduled_summary_deliveries(sent_at DESC, id DESC);

PRAGMA user_version=18;
