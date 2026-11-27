//! Independent per-account SQLite store (`agent/wcdb_sync.sqlite`) for macOS
//! WeChat 4.x incremental sync state, mirrored messages, and diff records.
//!
//! This database is completely separate from both the native macOS WeChat WCDB
//! files (which are only ever opened read-only) and `agent-wechat`'s own profile.
use anyhow::{bail, Result};
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
};

#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WcdbSyncConfig {
    pub enabled: bool,
    pub native_data_dir: String,
    pub keys_file: String,
    #[ts(type = "number")]
    pub poll_interval_ms: u64,
}

#[derive(
    Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema,
)]
#[serde(rename_all = "camelCase")]
pub struct WcdbMessageCategoryStats {
    #[ts(type = "number")]
    pub total: i64,
    #[ts(type = "number")]
    pub group: i64,
    #[ts(type = "number")]
    pub direct: i64,
    #[ts(type = "number")]
    pub official_account: i64,
    #[ts(type = "number")]
    pub service_account: i64,
    #[ts(type = "number")]
    pub filehelper: i64,
    #[ts(type = "number")]
    pub other: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WcdbSyncStatus {
    pub configured: bool,
    pub enabled: bool,
    pub running: bool,
    pub native_data_dir: Option<String>,
    pub keys_file: Option<String>,
    #[ts(type = "number")]
    pub poll_interval_ms: u64,
    #[ts(type = "number")]
    pub synced_messages: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub native_total_messages: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub agent_total_messages: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub sync_rate: Option<f64>,
    #[serde(default)]
    pub category_stats: WcdbMessageCategoryStats,
    #[ts(type = "number")]
    pub native_only_count: i64,
    #[ts(type = "number")]
    pub agent_only_count: i64,
    #[ts(type = "number")]
    pub content_diff_count: i64,
    #[ts(type = "number")]
    pub matched_count: i64,
    pub last_sync_at: Option<String>,
    pub last_error: Option<String>,
}

impl WcdbSyncStatus {
    pub(crate) fn unconfigured(running: bool) -> Self {
        Self {
            configured: false,
            enabled: false,
            running,
            native_data_dir: None,
            keys_file: None,
            poll_interval_ms: 1000,
            synced_messages: 0,
            native_total_messages: None,
            agent_total_messages: None,
            sync_rate: None,
            category_stats: WcdbMessageCategoryStats::default(),
            native_only_count: 0,
            agent_only_count: 0,
            content_diff_count: 0,
            matched_count: 0,
            last_sync_at: None,
            last_error: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ShardCheckpoint {
    pub db_relative_path: String,
    pub table_name: String,
    pub max_local_id: i64,
    pub max_create_time: i64,
    pub file_mtime: i64,
    pub file_size: i64,
    pub wal_mtime: i64,
    pub wal_size: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct NativeWcdbMessage {
    pub thread_id: String,
    pub server_id: String,
    #[ts(type = "number")]
    pub local_id: i64,
    pub db_shard: String,
    pub table_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub sender_id: Option<String>,
    #[serde(rename = "type")]
    pub message_type: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub app_message_type: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub body: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub sticker_cdn_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub sticker_thumb_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub sticker_width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub sticker_height: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub sticker: Option<crate::parser::StickerMeta>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub forward_record: Option<crate::parser::ForwardRecord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub media: Option<crate::parser::NativeMediaInfo>,
    pub is_recalled: bool,
    #[ts(type = "number")]
    pub created_at: i64,
    pub synced_at: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct NativeMediaMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sticker: Option<crate::parser::StickerMeta>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    forward_record: Option<crate::parser::ForwardRecord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    media: Option<crate::parser::NativeMediaInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    cdn_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    thumb_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    height: Option<u32>,
}

#[derive(
    Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema,
)]
#[serde(rename_all = "snake_case")]
pub enum WcdbDiffKind {
    /// Present in both native macOS WCDB and agent-wechat with matching content/state.
    Matched,
    /// Present only in native macOS WCDB (e.g. historical messages before protocol login).
    NativeOnly,
    /// Present only in agent-wechat (e.g. deleted locally in native WeChat or not yet synced).
    AgentOnly,
    /// Present in both, but body or recall state differs.
    ContentDiff,
}

impl WcdbDiffKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Matched => "matched",
            Self::NativeOnly => "native_only",
            Self::AgentOnly => "agent_only",
            Self::ContentDiff => "content_diff",
        }
    }
    pub fn parse(raw: &str) -> Self {
        match raw {
            "native_only" => Self::NativeOnly,
            "agent_only" => Self::AgentOnly,
            "content_diff" => Self::ContentDiff,
            _ => Self::Matched,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct MessageSyncDiff {
    pub thread_id: String,
    pub server_id: String,
    pub kind: WcdbDiffKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub native_body: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub agent_body: Option<String>,
    pub native_recalled: bool,
    pub agent_recalled: bool,
    pub updated_at: String,
}

pub struct WcdbSyncStore {
    path: PathBuf,
}

type ServerIdIndex = BTreeMap<String, BTreeSet<i64>>;

static INITIALIZED_STORES: OnceLock<Mutex<BTreeSet<PathBuf>>> = OnceLock::new();

const MESSAGE_COLUMNS: &str = "thread_id,server_id,local_id,db_shard,table_name,sender_id,\
    message_type,app_message_type,body,media_meta,is_recalled,created_at,synced_at";

const SCHEMA_SQL: &str = r#"
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;

CREATE TABLE IF NOT EXISTS sync_config (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    enabled INTEGER NOT NULL DEFAULT 0,
    native_data_dir TEXT NOT NULL,
    keys_file TEXT NOT NULL,
    poll_interval_ms INTEGER NOT NULL DEFAULT 1000,
    last_sync_at TEXT,
    last_error TEXT
);

CREATE TABLE IF NOT EXISTS sync_checkpoints (
    db_relative_path TEXT NOT NULL,
    table_name TEXT NOT NULL,
    max_local_id INTEGER NOT NULL DEFAULT 0,
    max_create_time INTEGER NOT NULL DEFAULT 0,
    file_mtime INTEGER NOT NULL DEFAULT 0,
    file_size INTEGER NOT NULL DEFAULT 0,
    wal_mtime INTEGER NOT NULL DEFAULT 0,
    wal_size INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL,
    PRIMARY KEY (db_relative_path, table_name)
);

CREATE TABLE IF NOT EXISTS native_messages (
    thread_id TEXT NOT NULL,
    server_id TEXT NOT NULL,
    local_id INTEGER NOT NULL,
    db_shard TEXT NOT NULL,
    table_name TEXT NOT NULL,
    sender_id TEXT,
    message_type INTEGER NOT NULL,
    app_message_type INTEGER,
    body TEXT,
    media_meta TEXT,
    is_recalled INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    synced_at TEXT NOT NULL,
    PRIMARY KEY (thread_id, server_id)
);
CREATE INDEX IF NOT EXISTS native_messages_thread_time
    ON native_messages(thread_id, created_at DESC, local_id DESC);
CREATE INDEX IF NOT EXISTS native_messages_server_id ON native_messages(server_id);

CREATE VIRTUAL TABLE IF NOT EXISTS native_messages_fts USING fts5(
    body,
    sender_id,
    content='native_messages',
    content_rowid='rowid',
    tokenize='trigram'
);

CREATE TRIGGER IF NOT EXISTS native_messages_fts_ai AFTER INSERT ON native_messages BEGIN
    INSERT INTO native_messages_fts(rowid, body, sender_id)
    VALUES (new.rowid, COALESCE(new.body, ''), COALESCE(new.sender_id, ''));
END;

CREATE TRIGGER IF NOT EXISTS native_messages_fts_ad AFTER DELETE ON native_messages BEGIN
    INSERT INTO native_messages_fts(native_messages_fts, rowid, body, sender_id)
    VALUES ('delete', old.rowid, COALESCE(old.body, ''), COALESCE(old.sender_id, ''));
END;

CREATE TRIGGER IF NOT EXISTS native_messages_fts_au AFTER UPDATE ON native_messages BEGIN
    INSERT INTO native_messages_fts(native_messages_fts, rowid, body, sender_id)
    VALUES ('delete', old.rowid, COALESCE(old.body, ''), COALESCE(old.sender_id, ''));
    INSERT INTO native_messages_fts(rowid, body, sender_id)
    VALUES (new.rowid, COALESCE(new.body, ''), COALESCE(new.sender_id, ''));
END;

CREATE TABLE IF NOT EXISTS message_diffs (
    thread_id TEXT NOT NULL,
    server_id TEXT NOT NULL,
    diff_kind TEXT NOT NULL CHECK (diff_kind IN ('matched', 'native_only', 'agent_only', 'content_diff')),
    reason TEXT,
    native_body TEXT,
    agent_body TEXT,
    native_recalled INTEGER NOT NULL DEFAULT 0,
    agent_recalled INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL,
    PRIMARY KEY (thread_id, server_id)
);
CREATE INDEX IF NOT EXISTS message_diffs_thread_kind
    ON message_diffs(thread_id, diff_kind);
"#;

impl WcdbSyncStore {
    fn account_path(store_root: &Path, account_id: &str) -> PathBuf {
        store_root
            .join("accounts")
            .join(account_id)
            .join("agent/wcdb_sync.sqlite")
    }

    /// Whether the account already has a mirror, without creating it.
    pub fn exists_for_account(store_root: &Path, account_id: &str) -> bool {
        Self::account_path(store_root, account_id).is_file()
    }

    pub fn open_for_account(store_root: &Path, account_id: &str) -> Result<Self> {
        let path = std::path::absolute(Self::account_path(store_root, account_id))?;
        let mut initialized = INITIALIZED_STORES
            .get_or_init(|| Mutex::new(BTreeSet::new()))
            .lock()
            .map_err(|_| anyhow::anyhow!("WCDB schema initialization lock poisoned"))?;
        let exists = path.try_exists()?;
        if exists && initialized.contains(&path) {
            return Ok(Self { path });
        }
        initialized.remove(&path);
        wechat_platform::private_dir(path.parent().expect("store path has a parent"))?;
        if !exists {
            match wechat_platform::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path)
            {
                Ok(_) => {}
                Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(err) => return Err(err.into()),
            }
        }
        let store = Self { path };
        store.with_conn(|db| {
            db.execute_batch(SCHEMA_SQL)?;
            let has_media_meta: bool = db
                .prepare("PRAGMA table_info(native_messages)")?
                .query_map([], |r| r.get::<_, String>(1))?
                .collect::<rusqlite::Result<Vec<_>>>()?
                .iter()
                .any(|col| col == "media_meta");
            if !has_media_meta {
                db.execute_batch("ALTER TABLE native_messages ADD COLUMN media_meta TEXT;")?;
            }
            let user_version: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0))?;
            if user_version < 7 {
                db.execute_batch(
                    "DELETE FROM sync_checkpoints;
                     PRAGMA user_version = 7;",
                )?;
            }
            if user_version < 8 {
                db.execute_batch(
                    "INSERT INTO native_messages_fts(native_messages_fts) VALUES('rebuild');
                     PRAGMA user_version = 8;",
                )?;
            }
            Ok(())
        })?;
        initialized.insert(store.path.clone());
        Ok(store)
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    fn with_conn<T>(&self, f: impl FnOnce(&mut Connection) -> Result<T>) -> Result<T> {
        let mut db = Connection::open_with_flags(
            &self.path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        db.busy_timeout(std::time::Duration::from_secs(2))?;
        f(&mut db)
    }

    pub fn save_config(&self, config: &WcdbSyncConfig) -> Result<()> {
        if config.native_data_dir.is_empty() || config.keys_file.is_empty() {
            bail!("native_data_dir and keys_file are required");
        }
        let interval = config.poll_interval_ms.clamp(250, 60_000) as i64;
        self.with_conn(|db| {
            db.execute(
                "INSERT INTO sync_config(id, enabled, native_data_dir, keys_file, poll_interval_ms) \
                 VALUES(1, ?1, ?2, ?3, ?4) \
                 ON CONFLICT(id) DO UPDATE SET \
                    enabled=excluded.enabled, \
                    native_data_dir=excluded.native_data_dir, \
                    keys_file=excluded.keys_file, \
                    poll_interval_ms=excluded.poll_interval_ms",
                params![
                    i32::from(config.enabled),
                    config.native_data_dir,
                    config.keys_file,
                    interval
                ],
            )?;
            Ok(())
        })
    }

    pub fn load_config(&self) -> Result<Option<WcdbSyncConfig>> {
        self.with_conn(|db| Self::query_config(db))
    }

    pub(crate) fn read_existing_config(
        store_root: &Path,
        account_id: &str,
    ) -> Result<Option<WcdbSyncConfig>> {
        if !Self::exists_for_account(store_root, account_id) {
            return Ok(None);
        }
        let db = Connection::open_with_flags(
            Self::account_path(store_root, account_id),
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        db.busy_timeout(std::time::Duration::from_secs(2))?;
        Self::query_config(&db)
    }

    fn query_config(db: &Connection) -> Result<Option<WcdbSyncConfig>> {
        Ok(db.query_row(
                    "SELECT enabled, native_data_dir, keys_file, poll_interval_ms FROM sync_config WHERE id = 1",
                    [],
                    |r| {
                        Ok(WcdbSyncConfig {
                            enabled: r.get::<_, i32>(0)? != 0,
                            native_data_dir: r.get(1)?,
                            keys_file: r.get(2)?,
                            poll_interval_ms: r.get::<_, i64>(3)?.max(250) as u64,
                        })
                    },
                )
                .optional()?)
    }

    pub fn record_sync_outcome(&self, error: Option<&str>) -> Result<()> {
        let now = chrono::Utc::now().to_rfc3339();
        self.with_conn(|db| {
            db.execute(
                "UPDATE sync_config SET last_sync_at = ?1, last_error = ?2 WHERE id = 1",
                params![now, error],
            )?;
            Ok(())
        })
    }

    pub fn status(&self, running: bool) -> Result<WcdbSyncStatus> {
        self.with_conn(|db| {
            let cfg: Option<(bool, String, String, u64, Option<String>, Option<String>)> = db
                .query_row(
                    "SELECT enabled, native_data_dir, keys_file, poll_interval_ms, last_sync_at, last_error \
                     FROM sync_config WHERE id = 1",
                    [],
                    |r| {
                        Ok((
                            r.get::<_, i32>(0)? != 0,
                            r.get(1)?,
                            r.get(2)?,
                            r.get::<_, i64>(3)?.max(250) as u64,
                            r.get(4)?,
                            r.get(5)?,
                        ))
                    },
                )
                .optional()?;
            let synced_messages: i64 =
                db.query_row("SELECT count(*) FROM native_messages", [], |r| r.get(0))?;
            let count_kind = |kind: &str| -> rusqlite::Result<i64> {
                db.query_row(
                    "SELECT count(*) FROM message_diffs WHERE diff_kind = ?1",
                    [kind],
                    |r| r.get(0),
                )
            };
            let native_only_count = count_kind("native_only")?;
            let agent_only_count = count_kind("agent_only")?;
            let content_diff_count = count_kind("content_diff")?;
            let matched_count = count_kind("matched")?;

            Ok(match cfg {
                Some((enabled, dir, keys, interval, last_sync_at, last_error)) => WcdbSyncStatus {
                    configured: true,
                    enabled,
                    running,
                    native_data_dir: Some(dir),
                    keys_file: Some(keys),
                    poll_interval_ms: interval,
                    synced_messages,
                    native_total_messages: None,
                    agent_total_messages: None,
                    sync_rate: None,
                    category_stats: WcdbMessageCategoryStats::default(),
                    native_only_count,
                    agent_only_count,
                    content_diff_count,
                    matched_count,
                    last_sync_at,
                    last_error,
                },
                None => WcdbSyncStatus {
                    synced_messages,
                    native_only_count,
                    agent_only_count,
                    content_diff_count,
                    matched_count,
                    ..WcdbSyncStatus::unconfigured(running)
                },
            })
        })
    }

    /// Server-backed message IDs by lowercase table name, cached by path, row count,
    /// maximum row ID and maximum sync timestamp.
    pub fn server_id_index(&self) -> Result<Arc<ServerIdIndex>> {
        type Fingerprint = (i64, i64, String);
        type IndexCache = BTreeMap<PathBuf, (Fingerprint, Arc<ServerIdIndex>)>;
        static INDEXES: OnceLock<Mutex<IndexCache>> = OnceLock::new();

        self.with_conn(|db| {
            // Keep the fingerprint and any rebuilt index on the same SQLite snapshot.
            let tx = db.transaction()?;
            let fingerprint: Fingerprint = tx.query_row(
                "SELECT count(*), COALESCE(max(rowid), 0), COALESCE(max(synced_at), '') FROM native_messages",
                [],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )?;
            let mut indexes = INDEXES
                .get_or_init(Default::default)
                .lock()
                .map_err(|_| anyhow::anyhow!("WCDB server ID index lock poisoned"))?;
            if let Some((cached_fingerprint, index)) = indexes.get(&self.path) {
                if *cached_fingerprint == fingerprint {
                    return Ok(Arc::clone(index));
                }
            }

            let mut stmt = tx.prepare("SELECT lower(table_name), server_id FROM native_messages")?;
            let rows = stmt.query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            })?;
            let mut index = ServerIdIndex::new();
            for row in rows {
                let (table, id) = row?;
                if let Ok(id) = id.parse::<i64>() {
                    if id > 0 {
                        index.entry(table).or_default().insert(id);
                    }
                }
            }

            let index = Arc::new(index);
            if indexes.len() >= 64 && !indexes.contains_key(&self.path) {
                indexes.pop_first();
            }
            indexes.insert(self.path.clone(), (fingerprint, Arc::clone(&index)));
            Ok(index)
        })
    }

    /// Count mirrored native messages per conversation.
    pub fn thread_message_counts(&self) -> Result<Vec<(String, i64)>> {
        self.with_conn(|db| {
            let mut stmt =
                db.prepare("SELECT thread_id, count(*) FROM native_messages GROUP BY thread_id")?;
            let rows = stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
    }

    /// Locate a conversation's shard using its table checkpoint or mirrored rows.
    pub fn find_shard_for_thread(
        &self,
        thread_id: &str,
        table_name_lower: &str,
    ) -> Result<Option<(String, String)>> {
        self.with_conn(|db| {
            let checkpoint = db
                .query_row(
                    "SELECT db_relative_path, table_name FROM sync_checkpoints
                 WHERE lower(table_name) = ?1 LIMIT 1",
                    [table_name_lower],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            if checkpoint.is_some() {
                return Ok(checkpoint);
            }
            Ok(db
                .query_row(
                    "SELECT db_shard, table_name FROM native_messages WHERE thread_id = ?1 LIMIT 1",
                    [thread_id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?)
        })
    }

    /// Find messages for which every literal term matches the body or sender.
    pub fn search_native_messages(
        &self,
        thread_id: Option<&str>,
        query: &str,
        limit: usize,
    ) -> Result<Vec<NativeWcdbMessage>> {
        let terms: Vec<_> = query.split_whitespace().collect();
        if terms.is_empty() {
            return Ok(Vec::new());
        }
        let fts_query = terms
            .iter()
            .filter(|term| term.chars().count() >= 3)
            .map(|term| format!("\"{}\"", term.replace('"', "\"\"")))
            .collect::<Vec<_>>()
            .join(" AND ");
        let terms: Vec<_> = terms.into_iter().map(str::to_lowercase).collect();
        let limit = limit.clamp(1, 200) as i64;
        self.with_conn(|db| {
            db.create_scalar_function(
                "wcdb_matches_terms",
                2,
                rusqlite::functions::FunctionFlags::SQLITE_UTF8
                    | rusqlite::functions::FunctionFlags::SQLITE_DETERMINISTIC,
                move |ctx| {
                    let body = ctx
                        .get::<Option<String>>(0)?
                        .unwrap_or_default()
                        .to_lowercase();
                    let sender = ctx
                        .get::<Option<String>>(1)?
                        .unwrap_or_default()
                        .to_lowercase();
                    Ok(terms
                        .iter()
                        .all(|term| body.contains(term) || sender.contains(term)))
                },
            )?;
            if !fts_query.is_empty() {
                let sql = format!(
                    "SELECT {MESSAGE_COLUMNS} FROM native_messages AS m
                     WHERE m.rowid IN (
                         SELECT rowid FROM native_messages_fts WHERE native_messages_fts MATCH ?1
                     )
                       AND (?2 IS NULL OR m.thread_id = ?2)
                       AND wcdb_matches_terms(m.body, m.sender_id)
                     ORDER BY m.created_at DESC, m.local_id DESC LIMIT ?3"
                );
                return query_native_messages(db, &sql, params![fts_query, thread_id, limit]);
            }
            let scope = if thread_id.is_some() {
                "thread_id = ?1 AND "
            } else {
                "?1 IS NULL AND "
            };
            let sql = format!(
                "SELECT {MESSAGE_COLUMNS} FROM native_messages
                 WHERE {scope}wcdb_matches_terms(body, sender_id)
                 ORDER BY created_at DESC, local_id DESC LIMIT ?2"
            );
            query_native_messages(db, &sql, params![thread_id, limit])
        })
    }

    /// Read mirrored messages in the half-open time window, oldest first.
    pub fn native_messages_in_window(
        &self,
        thread_id: &str,
        start_ts: i64,
        end_ts: i64,
        limit: usize,
    ) -> Result<Vec<NativeWcdbMessage>> {
        self.with_conn(|db| {
            let sql = format!(
                "SELECT {MESSAGE_COLUMNS} FROM native_messages
                 WHERE thread_id = ?1 AND created_at >= ?2 AND created_at < ?3
                 ORDER BY created_at ASC, local_id ASC LIMIT ?4"
            );
            query_native_messages(
                db,
                &sql,
                params![
                    thread_id,
                    start_ts,
                    end_ts,
                    i64::try_from(limit).unwrap_or(i64::MAX)
                ],
            )
        })
    }

    pub fn get_checkpoint(
        &self,
        db_relative_path: &str,
        table_name: &str,
    ) -> Result<Option<ShardCheckpoint>> {
        self.with_conn(|db| {
            Ok(db
                .query_row(
                    "SELECT db_relative_path,table_name,max_local_id,max_create_time,\
                            file_mtime,file_size,wal_mtime,wal_size \
                     FROM sync_checkpoints WHERE db_relative_path=?1 AND table_name=?2",
                    params![db_relative_path, table_name],
                    |r| {
                        Ok(ShardCheckpoint {
                            db_relative_path: r.get(0)?,
                            table_name: r.get(1)?,
                            max_local_id: r.get(2)?,
                            max_create_time: r.get(3)?,
                            file_mtime: r.get(4)?,
                            file_size: r.get(5)?,
                            wal_mtime: r.get(6)?,
                            wal_size: r.get(7)?,
                        })
                    },
                )
                .optional()?)
        })
    }

    pub fn shard_file_unchanged(
        &self,
        db_relative_path: &str,
        file_mtime: i64,
        file_size: i64,
        wal_mtime: i64,
        wal_size: i64,
    ) -> Result<bool> {
        self.with_conn(|db| {
            let row: Option<(i64, i64, i64, i64)> = db
                .query_row(
                    "SELECT file_mtime, file_size, wal_mtime, wal_size \
                     FROM sync_checkpoints WHERE db_relative_path = ?1 AND table_name = '__shard__' LIMIT 1",
                    [db_relative_path],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .optional()?;
            Ok(row == Some((file_mtime, file_size, wal_mtime, wal_size)))
        })
    }

    pub fn load_shard_checkpoints(
        &self,
        db_relative_path: &str,
    ) -> Result<BTreeMap<String, ShardCheckpoint>> {
        self.with_conn(|db| {
            let mut stmt = db.prepare(
                "SELECT db_relative_path,table_name,max_local_id,max_create_time,\
                        file_mtime,file_size,wal_mtime,wal_size \
                 FROM sync_checkpoints WHERE db_relative_path=?1",
            )?;
            let rows = stmt.query_map([db_relative_path], |r| {
                Ok(ShardCheckpoint {
                    db_relative_path: r.get(0)?,
                    table_name: r.get(1)?,
                    max_local_id: r.get(2)?,
                    max_create_time: r.get(3)?,
                    file_mtime: r.get(4)?,
                    file_size: r.get(5)?,
                    wal_mtime: r.get(6)?,
                    wal_size: r.get(7)?,
                })
            })?;
            let mut map = BTreeMap::new();
            for ck in rows.flatten() {
                map.insert(ck.table_name.clone(), ck);
            }
            Ok(map)
        })
    }

    /// Upsert a batch of messages and multiple table checkpoints in a single SQLite
    /// connection and transaction (avoids per-table connection open/commit overhead).
    pub fn upsert_shard_batch(
        &self,
        messages: &[NativeWcdbMessage],
        checkpoints: &[ShardCheckpoint],
    ) -> Result<usize> {
        if messages.is_empty() && checkpoints.is_empty() {
            return Ok(0);
        }
        let now = chrono::Utc::now().to_rfc3339();
        self.with_conn(|db| {
            let tx = db.transaction()?;
            let mut upserted = 0usize;
            if !messages.is_empty() {
                let mut stmt = tx.prepare_cached(
                    "INSERT INTO native_messages(\
                        thread_id,server_id,local_id,db_shard,table_name,sender_id,\
                        message_type,app_message_type,body,media_meta,is_recalled,created_at,synced_at\
                     ) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13) \
                     ON CONFLICT(thread_id, server_id) DO UPDATE SET \
                        local_id=excluded.local_id, \
                        sender_id=COALESCE(excluded.sender_id, native_messages.sender_id), \
                        message_type=excluded.message_type, \
                        app_message_type=excluded.app_message_type, \
                        body=excluded.body, \
                        media_meta=COALESCE(excluded.media_meta, native_messages.media_meta), \
                        is_recalled=excluded.is_recalled, \
                        synced_at=excluded.synced_at",
                )?;
                for msg in messages {
                    let sticker = msg.sticker.clone().or_else(|| {
                        if msg.sticker_cdn_url.is_some() || msg.sticker_thumb_url.is_some() {
                            Some(crate::parser::StickerMeta {
                                cdn_url: msg.sticker_cdn_url.clone(),
                                thumb_url: msg.sticker_thumb_url.clone(),
                                width: msg.sticker_width,
                                height: msg.sticker_height,
                                ..Default::default()
                            })
                        } else {
                            None
                        }
                    });
                    let media_meta = if sticker.is_some()
                        || msg.forward_record.is_some()
                        || msg.media.is_some()
                    {
                        serde_json::to_string(&NativeMediaMeta {
                            sticker,
                            forward_record: msg.forward_record.clone(),
                            media: msg.media.clone(),
                            ..Default::default()
                        })
                        .ok()
                    } else {
                        None
                    };
                    stmt.execute(params![
                        msg.thread_id,
                        msg.server_id,
                        msg.local_id,
                        msg.db_shard,
                        msg.table_name,
                        msg.sender_id,
                        msg.message_type,
                        msg.app_message_type,
                        msg.body,
                        media_meta,
                        i32::from(msg.is_recalled),
                        msg.created_at,
                        msg.synced_at,
                    ])?;
                    upserted += 1;
                }
            }
            if !checkpoints.is_empty() {
                let mut ck_stmt = tx.prepare_cached(
                    "INSERT INTO sync_checkpoints(\
                        db_relative_path,table_name,max_local_id,max_create_time,\
                        file_mtime,file_size,wal_mtime,wal_size,updated_at\
                     ) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9) \
                     ON CONFLICT(db_relative_path, table_name) DO UPDATE SET \
                        max_local_id=MAX(sync_checkpoints.max_local_id, excluded.max_local_id), \
                        max_create_time=MAX(sync_checkpoints.max_create_time, excluded.max_create_time), \
                        file_mtime=excluded.file_mtime, \
                        file_size=excluded.file_size, \
                        wal_mtime=excluded.wal_mtime, \
                        wal_size=excluded.wal_size, \
                        updated_at=excluded.updated_at",
                )?;
                for checkpoint in checkpoints {
                    ck_stmt.execute(params![
                        checkpoint.db_relative_path,
                        checkpoint.table_name,
                        checkpoint.max_local_id,
                        checkpoint.max_create_time,
                        checkpoint.file_mtime,
                        checkpoint.file_size,
                        checkpoint.wal_mtime,
                        checkpoint.wal_size,
                        now,
                    ])?;
                }
            }
            tx.commit()?;
            Ok(upserted)
        })
    }

    pub fn upsert_messages_and_checkpoint(
        &self,
        messages: &[NativeWcdbMessage],
        checkpoint: &ShardCheckpoint,
    ) -> Result<usize> {
        self.upsert_shard_batch(messages, std::slice::from_ref(checkpoint))
    }

    pub fn upsert_diffs(&self, diffs: &[MessageSyncDiff]) -> Result<()> {
        if diffs.is_empty() {
            return Ok(());
        }
        self.with_conn(|db| {
            let tx = db.transaction()?;
            {
                let mut stmt = tx.prepare_cached(
                    "INSERT INTO message_diffs(\
                        thread_id,server_id,diff_kind,reason,native_body,agent_body,\
                        native_recalled,agent_recalled,updated_at\
                     ) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9) \
                     ON CONFLICT(thread_id, server_id) DO UPDATE SET \
                        diff_kind=excluded.diff_kind, \
                        reason=excluded.reason, \
                        native_body=excluded.native_body, \
                        agent_body=excluded.agent_body, \
                        native_recalled=excluded.native_recalled, \
                        agent_recalled=excluded.agent_recalled, \
                        updated_at=excluded.updated_at",
                )?;
                for d in diffs {
                    stmt.execute(params![
                        d.thread_id,
                        d.server_id,
                        d.kind.as_str(),
                        d.reason,
                        d.native_body,
                        d.agent_body,
                        i32::from(d.native_recalled),
                        i32::from(d.agent_recalled),
                        d.updated_at,
                    ])?;
                }
            }
            tx.commit()?;
            Ok(())
        })
    }

    pub fn native_messages_for_thread(
        &self,
        thread_id: &str,
        limit: usize,
    ) -> Result<Vec<NativeWcdbMessage>> {
        self.native_messages_for_thread_window(thread_id, None, None, limit)
    }

    pub fn native_messages_for_thread_window(
        &self,
        thread_id: &str,
        after_ts: Option<i64>,
        before_ts: Option<i64>,
        limit: usize,
    ) -> Result<Vec<NativeWcdbMessage>> {
        let (items, _) = self.native_messages_for_thread_page(
            thread_id, after_ts, before_ts, None, limit,
        )?;
        Ok(items)
    }

    /// Cursor-paginated query for native WCDB messages in a thread (`has_more` via `limit + 1`).
    /// Supports unlimited backward scrolling using `(before_ts, before_local_id)`.
    pub fn native_messages_for_thread_page(
        &self,
        thread_id: &str,
        after_ts: Option<i64>,
        before_ts: Option<i64>,
        before_local_id: Option<i64>,
        limit: usize,
    ) -> Result<(Vec<NativeWcdbMessage>, bool)> {
        let page_size = limit.clamp(1, 500);
        self.with_conn(|db| {
            let mut conditions = vec!["thread_id = ?1".to_owned()];
            let mut values: Vec<rusqlite::types::Value> = vec![thread_id.to_owned().into()];
            if let Some(after) = after_ts {
                conditions.push(format!("created_at >= ?{}", values.len() + 1));
                values.push(after.into());
            }
            match (before_ts, before_local_id) {
                (Some(before), Some(local_id)) => {
                    let ts_idx = values.len() + 1;
                    let lid_idx = values.len() + 2;
                    conditions.push(format!(
                        "(created_at < ?{ts_idx} OR (created_at = ?{ts_idx} AND local_id < ?{lid_idx}))"
                    ));
                    values.push(before.into());
                    values.push(local_id.into());
                }
                (Some(before), None) => {
                    conditions.push(format!("created_at <= ?{}", values.len() + 1));
                    values.push(before.into());
                }
                _ => {}
            }
            let limit_idx = values.len() + 1;
            values.push(((page_size + 1) as i64).into());
            let sql = format!(
                "SELECT {MESSAGE_COLUMNS} FROM native_messages WHERE {}
                 ORDER BY created_at DESC, local_id DESC LIMIT ?{limit_idx}",
                conditions.join(" AND ")
            );
            let mut items = query_native_messages(db, &sql, rusqlite::params_from_iter(values.iter()))?;
            let has_more = items.len() > page_size;
            if has_more {
                items.truncate(page_size);
            }
            items.reverse();
            Ok((items, has_more))
        })
    }

    /// Return which of the candidate server IDs are already mirrored in this thread.
    pub fn mirrored_server_ids(
        &self,
        thread_id: &str,
        candidates: impl IntoIterator<Item = impl AsRef<str>>,
    ) -> Result<BTreeSet<String>> {
        self.with_conn(|db| {
            let mut stmt = db.prepare(
                "SELECT server_id FROM native_messages WHERE thread_id = ?1 AND server_id = ?2",
            )?;
            let mut found = BTreeSet::new();
            for id in candidates {
                if let Some(id) = stmt
                    .query_row(params![thread_id, id.as_ref()], |row| row.get(0))
                    .optional()?
                {
                    found.insert(id);
                }
            }
            Ok(found)
        })
    }

    pub fn diffs_for_targets(
        &self,
        targets: &[(String, String)],
    ) -> Result<BTreeMap<(String, String), MessageSyncDiff>> {
        if targets.is_empty() {
            return Ok(Default::default());
        }
        self.with_conn(|db| {
            let mut out = BTreeMap::new();
            let mut stmt = db.prepare(
                "SELECT thread_id,server_id,diff_kind,reason,native_body,agent_body,\
                        native_recalled,agent_recalled,updated_at \
                 FROM message_diffs WHERE thread_id=?1 AND server_id=?2",
            )?;
            for (thread, server) in targets {
                if let Some(diff) = stmt
                    .query_row(params![thread, server], row_to_diff)
                    .optional()?
                {
                    out.insert((thread.clone(), server.clone()), diff);
                }
            }
            Ok(out)
        })
    }

    pub fn list_diffs(
        &self,
        thread_id: Option<&str>,
        kind: Option<WcdbDiffKind>,
        limit: usize,
    ) -> Result<Vec<MessageSyncDiff>> {
        let limit = limit.clamp(1, 200) as i64;
        self.with_conn(|db| {
            let mut conditions = Vec::new();
            let mut values: Vec<rusqlite::types::Value> = Vec::new();
            if let Some(t) = thread_id {
                conditions.push(format!("thread_id = ?{}", values.len() + 1));
                values.push(t.to_owned().into());
            }
            if let Some(k) = kind {
                conditions.push(format!("diff_kind = ?{}", values.len() + 1));
                values.push(k.as_str().to_owned().into());
            }
            let where_clause = if conditions.is_empty() {
                String::new()
            } else {
                format!("WHERE {}", conditions.join(" AND "))
            };
            let limit_idx = values.len() + 1;
            values.push(limit.into());
            let sql = format!(
                "SELECT thread_id,server_id,diff_kind,reason,native_body,agent_body,\
                        native_recalled,agent_recalled,updated_at \
                 FROM message_diffs {where_clause} ORDER BY updated_at DESC LIMIT ?{limit_idx}"
            );
            let mut stmt = db.prepare(&sql)?;
            let rows = stmt.query_map(rusqlite::params_from_iter(values.iter()), row_to_diff)?;
            Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
        })
    }
}

impl WcdbSyncStore {
    /// Look up a single mirrored native WCDB message by `server_id` (and optional `thread_id`),
    /// used to retrieve stored remote CDN/TP/voice download descriptors without exposing keys in URLs.
    pub fn find_native_message(
        &self,
        thread_id: Option<&str>,
        server_id: &str,
    ) -> Result<Option<NativeWcdbMessage>> {
        self.with_conn(|db| {
            let row = if let Some(tid) = thread_id.filter(|s| !s.trim().is_empty()) {
                db.query_row(
                    "SELECT thread_id,server_id,local_id,db_shard,table_name,sender_id,
                            message_type,app_message_type,body,media_meta,is_recalled,created_at,synced_at 
                     FROM native_messages WHERE thread_id=?1 AND server_id=?2 LIMIT 1",
                    params![tid, server_id],
                    row_to_native_message,
                )
                .optional()?
            } else {
                db.query_row(
                    "SELECT thread_id,server_id,local_id,db_shard,table_name,sender_id,
                            message_type,app_message_type,body,media_meta,is_recalled,created_at,synced_at 
                     FROM native_messages WHERE server_id=?1 LIMIT 1",
                    params![server_id],
                    row_to_native_message,
                )
                .optional()?
            };
            Ok(row)
        })
    }
}

/// Count (matched, native-only, agent-only) server IDs, matching only within each table.
pub fn diff_server_id_indexes(
    agent: &BTreeMap<String, BTreeSet<i64>>,
    mirror: &BTreeMap<String, BTreeSet<i64>>,
) -> (i64, i64, i64) {
    let matched = agent
        .iter()
        .filter_map(|(table, ids)| mirror.get(table).map(|other| ids.intersection(other).count()))
        .sum::<usize>() as i64;
    let native_total = mirror.values().map(|ids| ids.len() as i64).sum::<i64>();
    let agent_total = agent.values().map(|ids| ids.len() as i64).sum::<i64>();
    (matched, native_total - matched, agent_total - matched)
}

fn query_native_messages(
    db: &Connection,
    sql: &str,
    params: impl rusqlite::Params,
) -> Result<Vec<NativeWcdbMessage>> {
    let mut stmt = db.prepare(sql)?;
    let mut items = stmt
        .query_map(params, row_to_native_message)?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for msg in &mut items {
        let needs_parse = msg.message_type != 1
            && msg
                .body
                .as_deref()
                .is_some_and(|b| b.trim_start().starts_with('<') || b.contains(":\n<"));
        if needs_parse {
            let parsed = crate::parser::parse_native_message(
                msg.message_type,
                msg.app_message_type,
                msg.body.as_deref(),
                msg.sender_id.as_deref(),
                msg.thread_id.ends_with("@chatroom"),
            );
            if let Some(sender) = parsed.sender_override {
                msg.sender_id = Some(sender);
            }
            msg.app_message_type = parsed.app_message_type.or(msg.app_message_type);
            msg.is_recalled = msg.is_recalled || parsed.is_recalled;
            if let Some(st) = parsed.sticker {
                msg.sticker_cdn_url = msg.sticker_cdn_url.clone().or(st.cdn_url.clone());
                msg.sticker_thumb_url = msg.sticker_thumb_url.clone().or(st.thumb_url.clone());
                msg.sticker_width = msg.sticker_width.or(st.width);
                msg.sticker_height = msg.sticker_height.or(st.height);
                if msg.sticker.is_none() {
                    msg.sticker = Some(st);
                }
            }
            if msg.forward_record.is_none() {
                msg.forward_record = parsed.forward_record;
            }
            if msg.media.is_none() {
                msg.media = parsed.media;
            }
            msg.body = Some(parsed.body);
        }
    }
    Ok(items)
}

fn row_to_native_message(r: &rusqlite::Row<'_>) -> rusqlite::Result<NativeWcdbMessage> {
    let media_meta_raw: Option<String> = r.get(9)?;
    let meta = media_meta_raw
        .as_deref()
        .and_then(|s| serde_json::from_str::<NativeMediaMeta>(s).ok());
    let sticker_cdn_url = meta.as_ref().and_then(|m| {
        m.sticker
            .as_ref()
            .and_then(|s| s.cdn_url.clone())
            .or_else(|| m.cdn_url.clone())
    });
    let sticker_thumb_url = meta.as_ref().and_then(|m| {
        m.sticker
            .as_ref()
            .and_then(|s| s.thumb_url.clone())
            .or_else(|| m.thumb_url.clone())
    });
    let sticker_width = meta
        .as_ref()
        .and_then(|m| m.sticker.as_ref().and_then(|s| s.width).or(m.width));
    let sticker_height = meta
        .as_ref()
        .and_then(|m| m.sticker.as_ref().and_then(|s| s.height).or(m.height));
    let sticker = meta.as_ref().and_then(|m| m.sticker.clone());
    let forward_record = meta.as_ref().and_then(|m| m.forward_record.clone());
    let media = meta.and_then(|m| m.media);
    Ok(NativeWcdbMessage {
        thread_id: r.get(0)?,
        server_id: r.get(1)?,
        local_id: r.get(2)?,
        db_shard: r.get(3)?,
        table_name: r.get(4)?,
        sender_id: r.get(5)?,
        message_type: r.get(6)?,
        app_message_type: r.get(7)?,
        body: r.get(8)?,
        sticker_cdn_url,
        sticker_thumb_url,
        sticker_width,
        sticker_height,
        sticker,
        forward_record,
        media,
        is_recalled: r.get::<_, i32>(10)? != 0,
        created_at: r.get(11)?,
        synced_at: r.get(12)?,
    })
}

fn row_to_diff(r: &rusqlite::Row<'_>) -> rusqlite::Result<MessageSyncDiff> {
    let kind_raw: String = r.get(2)?;
    Ok(MessageSyncDiff {
        thread_id: r.get(0)?,
        server_id: r.get(1)?,
        kind: WcdbDiffKind::parse(&kind_raw),
        reason: r.get(3)?,
        native_body: r.get(4)?,
        agent_body: r.get(5)?,
        native_recalled: r.get::<_, i32>(6)? != 0,
        agent_recalled: r.get::<_, i32>(7)? != 0,
        updated_at: r.get(8)?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wcdb_server_id_index_reconciles_by_table_and_invalidates_after_insert() {
        let tmp = tempfile::tempdir().unwrap();
        let store = WcdbSyncStore::open_for_account(tmp.path(), "one").unwrap();
        let row = |thread, table, id: &str| -> NativeWcdbMessage {
            serde_json::from_value(serde_json::json!({
                "threadId": thread, "tableName": table, "serverId": id,
                "localId": 1, "dbShard": "message/message_0.db", "type": 1,
                "isRecalled": false, "createdAt": 1, "syncedAt": "1970-01-01T00:00:01Z"
            }))
            .unwrap()
        };
        store
            .upsert_shard_batch(
                &[
                    row("one", "Msg_A", "11"),
                    row("one", "Msg_A", "22"),
                    row("two", "Msg_B", "33"),
                    row("two", "Msg_B", "0"),
                    row("two", "Msg_B", "invalid"),
                ],
                &[],
            )
            .unwrap();
        let agent = BTreeMap::from([("msg_a".into(), BTreeSet::from([11, 33]))]);
        let first = store.server_id_index().unwrap();
        assert_eq!(
            *first,
            BTreeMap::from([
                ("msg_a".into(), BTreeSet::from([11, 22])),
                ("msg_b".into(), BTreeSet::from([33])),
            ])
        );
        assert!(Arc::ptr_eq(&first, &store.server_id_index().unwrap()));
        assert_eq!(diff_server_id_indexes(&agent, &first), (1, 2, 1));

        store
            .upsert_shard_batch(&[row("one", "Msg_A", "33")], &[])
            .unwrap();
        let second = store.server_id_index().unwrap();
        assert!(!Arc::ptr_eq(&first, &second));
        assert_eq!(diff_server_id_indexes(&agent, &second), (2, 2, 0));
    }

    #[test]
    fn wcdb_schema_initializes_once_and_again_after_deletion() {
        let tmp = tempfile::tempdir().unwrap();
        assert!(!WcdbSyncStore::exists_for_account(tmp.path(), "one"));
        let store = WcdbSyncStore::open_for_account(tmp.path(), "one").unwrap();
        store
            .with_conn(|db| {
                db.execute_batch("PRAGMA user_version = 6; DROP INDEX native_messages_server_id;")?;
                Ok(())
            })
            .unwrap();
        let reopened = WcdbSyncStore::open_for_account(tmp.path(), "one").unwrap();
        let schema = |store: &WcdbSyncStore| {
            store
                .with_conn(|db| {
                    let version =
                        db.query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))?;
                    let has_index = db.query_row(
                "SELECT count(*) FROM sqlite_master WHERE name = 'native_messages_server_id'",
                [], |row| row.get::<_, i64>(0),
            )?;
                    Ok((version, has_index))
                })
                .unwrap()
        };
        assert_eq!(schema(&reopened), (6, 0));
        std::fs::remove_file(store.path()).unwrap();
        let recreated = WcdbSyncStore::open_for_account(tmp.path(), "one").unwrap();
        assert_eq!(schema(&recreated), (8, 1));
    }

    #[test]
    fn fts5_trigram_search_matches_cjk_english_updates_and_short_fallback() {
        let tmp = tempfile::tempdir().unwrap();
        let path = WcdbSyncStore::account_path(tmp.path(), "legacy");
        wechat_platform::private_dir(path.parent().unwrap()).unwrap();
        let db = Connection::open(&path).unwrap();
        db.execute_batch(SCHEMA_SQL).unwrap();
        db.execute_batch(
            "DROP TRIGGER native_messages_fts_ai;
             DROP TRIGGER native_messages_fts_ad;
             DROP TRIGGER native_messages_fts_au;
             DROP TABLE native_messages_fts;
             PRAGMA user_version = 7;",
        )
        .unwrap();
        drop(db);

        let checkpoint = ShardCheckpoint {
            db_relative_path: "message/message_0.db".into(),
            table_name: "Msg_cjk".into(),
            max_local_id: 1,
            max_create_time: 10,
            file_mtime: 20,
            file_size: 30,
            wal_mtime: 40,
            wal_size: 50,
        };
        let mut cjk = NativeWcdbMessage {
            thread_id: "peer".into(),
            server_id: "1".into(),
            local_id: 1,
            db_shard: checkpoint.db_relative_path.clone(),
            table_name: checkpoint.table_name.clone(),
            sender_id: None,
            message_type: 1,
            app_message_type: None,
            body: Some("明天的项目进度评审会议".into()),
            sticker_cdn_url: None,
            sticker_thumb_url: None,
            sticker_width: None,
            sticker_height: None,
            sticker: None,
            forward_record: None,
            media: None,
            is_recalled: false,
            created_at: checkpoint.max_create_time,
            synced_at: "2026-11-27T00:00:00Z".into(),
        };
        let legacy = WcdbSyncStore { path };
        legacy
            .upsert_messages_and_checkpoint(std::slice::from_ref(&cjk), &checkpoint)
            .unwrap();

        let store = WcdbSyncStore::open_for_account(tmp.path(), "legacy").unwrap();
        store
            .with_conn(|db| {
                let version = db.query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))?;
                assert_eq!(version, 8);
                Ok(())
            })
            .unwrap();
        let retained = store
            .get_checkpoint(&checkpoint.db_relative_path, &checkpoint.table_name)
            .unwrap()
            .unwrap();
        assert_eq!(retained.max_local_id, checkpoint.max_local_id);
        assert_eq!(retained.max_create_time, checkpoint.max_create_time);
        assert_eq!(retained.file_mtime, checkpoint.file_mtime);
        assert_eq!(retained.file_size, checkpoint.file_size);
        assert_eq!(retained.wal_mtime, checkpoint.wal_mtime);
        assert_eq!(retained.wal_size, checkpoint.wal_size);

        let index_count = |query: &str| {
            store
                .with_conn(|db| {
                    Ok(db.query_row(
                        "SELECT count(*) FROM native_messages_fts WHERE native_messages_fts MATCH ?1",
                        [query],
                        |row| row.get::<_, i64>(0),
                    )?)
                })
                .unwrap()
        };
        assert_eq!(index_count("\"项目进度\""), 1);

        let english = NativeWcdbMessage {
            thread_id: "other".into(),
            server_id: "2".into(),
            local_id: 2,
            sender_id: Some("wxid_alice_123".into()),
            body: Some("http://127.0.0.1:6174/v1/status".into()),
            ..cjk.clone()
        };
        let quoted = NativeWcdbMessage {
            server_id: "3".into(),
            local_id: 3,
            body: Some("say \"hello\" world".into()),
            ..english.clone()
        };
        store.upsert_shard_batch(&[english, quoted], &[]).unwrap();

        let hits = |thread, query| {
            store
                .search_native_messages(thread, query, 10)
                .unwrap()
                .into_iter()
                .map(|msg| msg.local_id)
                .collect::<Vec<_>>()
        };
        for query in ["项目进度", "项目进度 明天", "项目进度 会", "会议"] {
            assert_eq!(hits(None, query), [1], "{query}");
        }
        assert!(hits(None, "项目进度 2").is_empty());
        assert_eq!(hits(Some("peer"), "项目进度"), [1]);
        assert!(hits(Some("other"), "项目进度").is_empty());
        assert_eq!(hits(None, "127.0.0.1:6174/v1/STATUS ALICE_123"), [2]);
        assert_eq!(hits(None, "say \"hello\" world"), [3]);

        cjk.body = Some("项目计划已更新".into());
        store
            .upsert_shard_batch(std::slice::from_ref(&cjk), &[])
            .unwrap();
        assert_eq!(index_count("\"项目进度\""), 0);
        assert!(hits(None, "项目进度").is_empty());
        assert_eq!(hits(None, "项目计划"), [1]);

        store
            .with_conn(|db| {
                db.execute("DELETE FROM native_messages WHERE thread_id = 'peer'", [])?;
                Ok(())
            })
            .unwrap();
        assert_eq!(index_count("\"项目计划\""), 0);
    }
}
