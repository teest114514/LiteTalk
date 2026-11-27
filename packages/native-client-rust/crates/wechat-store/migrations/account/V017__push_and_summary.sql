-- Per-account local & remote MCP settings, keyword push rules/logs,
-- and scheduled chat summary LLM config, rules, and job history.

CREATE TABLE IF NOT EXISTS mcp_settings(
    singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
    enabled INTEGER NOT NULL DEFAULT 1,
    writes_enabled INTEGER NOT NULL DEFAULT 0,
    local_token TEXT NOT NULL DEFAULT '',
    remote_enabled INTEGER NOT NULL DEFAULT 0,
    remote_token TEXT NOT NULL DEFAULT '',
    remote_origin TEXT NOT NULL DEFAULT '',
    imported_from_chatlog INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS keyword_push_config(
    singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
    paused INTEGER NOT NULL DEFAULT 1,
    keywords TEXT NOT NULL DEFAULT '',
    keyword_mode TEXT NOT NULL DEFAULT 'text',
    notify_mode TEXT NOT NULL DEFAULT 'post',
    native_targets TEXT NOT NULL DEFAULT '',
    post_url TEXT NOT NULL DEFAULT '',
    before_count INTEGER NOT NULL DEFAULT 0,
    after_count INTEGER NOT NULL DEFAULT 0,
    forward_all INTEGER NOT NULL DEFAULT 0,
    forward_contacts TEXT NOT NULL DEFAULT '',
    forward_chatrooms TEXT NOT NULL DEFAULT '',
    effective_at INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS keyword_push_logs(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    event_key TEXT NOT NULL UNIQUE,
    thread_id TEXT NOT NULL,
    server_id TEXT NOT NULL,
    sender_id TEXT,
    matched_keyword TEXT NOT NULL DEFAULT '',
    channel TEXT NOT NULL,
    target TEXT NOT NULL,
    body_preview TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL,
    error TEXT,
    created_at INTEGER NOT NULL,
    updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS keyword_push_logs_created ON keyword_push_logs(created_at DESC, id DESC);

CREATE TABLE IF NOT EXISTS summary_llm_config(
    singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
    provider TEXT NOT NULL DEFAULT 'deepseek',
    base_url TEXT NOT NULL DEFAULT 'https://api.deepseek.com',
    model TEXT NOT NULL DEFAULT 'deepseek-chat',
    api_key TEXT NOT NULL DEFAULT '',
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS scheduled_summary_rules(
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 0,
    timezone TEXT NOT NULL DEFAULT 'Asia/Shanghai',
    schedule TEXT NOT NULL DEFAULT 'daily',
    time_hhmm TEXT NOT NULL DEFAULT '21:00',
    weekday INTEGER NOT NULL DEFAULT 1,
    hours INTEGER NOT NULL DEFAULT 24,
    window_kind TEXT NOT NULL DEFAULT 'previous_cycle',
    custom_start TEXT,
    custom_end TEXT,
    auto_send INTEGER NOT NULL DEFAULT 0,
    sources_json TEXT NOT NULL DEFAULT '[]',
    recipients_json TEXT NOT NULL DEFAULT '[]',
    focus TEXT NOT NULL DEFAULT '',
    combined INTEGER NOT NULL DEFAULT 1,
    next_at INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS scheduled_summary_jobs(
    id TEXT PRIMARY KEY,
    rule_id TEXT NOT NULL,
    rule_name TEXT NOT NULL,
    window_start INTEGER NOT NULL,
    window_end INTEGER NOT NULL,
    state TEXT NOT NULL,
    preview INTEGER NOT NULL DEFAULT 1,
    summary_text TEXT NOT NULL DEFAULT '',
    summary_json TEXT,
    message_count INTEGER NOT NULL DEFAULT 0,
    delivery_status TEXT NOT NULL DEFAULT 'none',
    error TEXT,
    created_at INTEGER NOT NULL,
    updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS scheduled_summary_jobs_created ON scheduled_summary_jobs(created_at DESC);

PRAGMA user_version=17;
