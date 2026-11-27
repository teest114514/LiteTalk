//! Read-only incremental WAL-aware WCDB 4.x reader and message diff engine.
use crate::{
    keys::{load_all_keys_json, normalize_db_key},
    store::{
        MessageSyncDiff, NativeWcdbMessage, ShardCheckpoint, WcdbDiffKind,
        WcdbMessageCategoryStats, WcdbSyncStore,
    },
};
use anyhow::{Context, Result};
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock, Weak},
    time::UNIX_EPOCH,
};
use zeroize::Zeroizing;

const MAX_ROWS_PER_TABLE_TICK: i64 = 2_000;
const RECENT_RESCAN_LIMIT: i64 = 50;

/// In-memory cache of PBKDF2-HMAC-SHA512 derived SQLCipher 4 raw page keys keyed by
/// `(db_path, 16-byte page1 salt, key_hex)` so repeated opens never re-run 256k iterations.
static DERIVED_KEY_CACHE: OnceLock<
    Mutex<BTreeMap<(PathBuf, [u8; 16], String), Zeroizing<String>>>,
> = OnceLock::new();

type KeyMap = BTreeMap<String, Zeroizing<String>>;
type CachedKeys = ((i64, i64), Arc<KeyMap>);
type ThreadShardCache = BTreeMap<(PathBuf, String), (String, String)>;
type ShardCountCache = BTreeMap<PathBuf, (ShardStamp, i64)>;
type ContactMetadata = BTreeMap<String, (Option<i32>, Option<i64>)>;

struct CachedContactMetadata {
    stamp: ShardStamp,
    keys: Weak<KeyMap>,
    peers: Arc<ContactMetadata>,
}

static KEYS_CACHE: OnceLock<Mutex<BTreeMap<PathBuf, CachedKeys>>> = OnceLock::new();
static THREAD_SHARD_CACHE: OnceLock<Mutex<ThreadShardCache>> = OnceLock::new();
static SHARD_COUNT_CACHE: OnceLock<Mutex<ShardCountCache>> = OnceLock::new();
static CONTACT_METADATA_CACHE: OnceLock<Mutex<BTreeMap<PathBuf, CachedContactMetadata>>> =
    OnceLock::new();

fn cached_keys(path: &Path) -> Result<Arc<KeyMap>> {
    let stamp = metadata_stamp(&fs::metadata(path)?);
    let mut cache = KEYS_CACHE
        .get_or_init(Default::default)
        .lock()
        .map_err(|_| anyhow::anyhow!("WCDB keys cache lock poisoned"))?;
    if let Some((saved, keys)) = cache.get(path) {
        if *saved == stamp {
            return Ok(keys.clone());
        }
    }
    let keys = Arc::new(load_all_keys_json(path)?);
    if cache.len() >= 128 {
        cache.clear();
    }
    cache.insert(path.to_owned(), (stamp, keys.clone()));
    Ok(keys)
}

fn thread_shard_cache() -> &'static Mutex<ThreadShardCache> {
    THREAD_SHARD_CACHE.get_or_init(Default::default)
}

fn derived_key_cache() -> &'static Mutex<BTreeMap<(PathBuf, [u8; 16], String), Zeroizing<String>>> {
    DERIVED_KEY_CACHE.get_or_init(|| Mutex::new(BTreeMap::new()))
}

const MAX_REPORTED_CHANGED_THREADS: usize = 64;

#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WcdbSyncRunResult {
    pub shards_scanned: usize,
    pub shards_skipped_unchanged: usize,
    pub messages_synced: usize,
    pub mentions_indexed: usize,
    pub diffs_recorded: usize,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub changed_thread_ids: Vec<String>,
    #[serde(default)]
    pub changed_thread_ids_truncated: bool,
}

#[derive(Debug, Clone)]
pub struct AgentMessageSnapshot {
    pub thread_id: String,
    pub server_id: String,
    pub body: Option<String>,
    pub is_recalled: bool,
    pub message_type: i32,
}

#[derive(Debug, Clone)]
pub struct SyncedMention {
    pub thread_id: String,
    pub server_id: String,
    pub sender_id: Option<String>,
    pub mention_kind: String,
    pub summary: String,
    pub created_at: i64,
}

fn metadata_stamp(metadata: &fs::Metadata) -> (i64, i64) {
    let mtime_ns = metadata
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or(0);
    (mtime_ns, metadata.len() as i64)
}

fn file_stat(path: &Path) -> (i64, i64) {
    fs::metadata(path)
        .map(|m| metadata_stamp(&m))
        .unwrap_or((0, 0))
}

pub(crate) fn wal_path(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push("-wal");
    PathBuf::from(name)
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct ShardStamp {
    file: (i64, i64),
    wal: (i64, i64),
}

impl ShardStamp {
    fn read(path: &Path) -> Self {
        Self {
            file: file_stat(path),
            wal: file_stat(&wal_path(path)),
        }
    }

    fn matches(self, ck: &ShardCheckpoint) -> bool {
        self.file == (ck.file_mtime, ck.file_size) && self.wal == (ck.wal_mtime, ck.wal_size)
    }

    fn checkpoint(self, rel: &str, table: &str) -> ShardCheckpoint {
        ShardCheckpoint {
            db_relative_path: rel.to_owned(),
            table_name: table.to_owned(),
            max_local_id: 0,
            max_create_time: 0,
            file_mtime: self.file.0,
            file_size: self.file.1,
            wal_mtime: self.wal.0,
            wal_size: self.wal.1,
        }
    }
}

fn sqlite_busy(err: &rusqlite::Error) -> bool {
    matches!(
        err.sqlite_error_code(),
        Some(rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked)
    )
}

fn shard_busy(err: &anyhow::Error) -> bool {
    err.chain().any(|cause| {
        cause
            .downcast_ref::<rusqlite::Error>()
            .is_some_and(sqlite_busy)
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NativePeerKind {
    Group,
    Direct,
    OfficialAccount,
    ServiceAccount,
    Filehelper,
    Other,
}

fn decode_contact_service_type(mut bytes: &[u8]) -> Option<i32> {
    fn varint(bytes: &mut &[u8]) -> Option<u64> {
        let mut value = 0;
        for shift in (0..=63).step_by(7) {
            let (&byte, rest) = bytes.split_first()?;
            *bytes = rest;
            if shift == 63 && byte > 1 {
                return None;
            }
            value |= u64::from(byte & 0x7f) << shift;
            if byte & 0x80 == 0 {
                return Some(value);
            }
        }
        None
    }

    let mut service_type = None;
    while !bytes.is_empty() {
        let tag = varint(&mut bytes)?;
        let field = tag >> 3;
        if !(1..(1 << 29)).contains(&field) {
            return None;
        }
        let skip = match tag & 7 {
            0 => {
                let value = varint(&mut bytes)?;
                if field == 13 {
                    service_type = Some(value as i32);
                }
                continue;
            }
            1 => 8,
            2 => usize::try_from(varint(&mut bytes)?).ok()?,
            5 => 4,
            _ => return None,
        };
        bytes = bytes.get(skip..)?;
    }
    service_type
}

fn load_contact_metadata(native_data_dir: &Path, keys_file: &Path) -> Result<Arc<ContactMetadata>> {
    let path = native_data_dir.join("db_storage/contact/contact.db");
    let stamp = ShardStamp::read(&path);
    let keys = cached_keys(keys_file)?;
    let key = keys
        .get(&normalize_db_key("contact/contact.db"))
        .context("missing native WCDB contact key")?;
    let cache = CONTACT_METADATA_CACHE.get_or_init(Default::default);
    let key_source = Arc::downgrade(&keys);
    if let Ok(cache) = cache.lock() {
        if let Some(entry) = cache.get(&path) {
            // A different key source must successfully open the database before reuse.
            if entry.stamp == stamp && entry.keys.ptr_eq(&key_source) {
                return Ok(entry.peers.clone());
            }
        }
    }

    let mut db = open_wcdb_readonly(&path, key)?;
    let db = db.transaction()?;
    let mut peers = ContactMetadata::new();
    let (columns, extra_buffer): (i64, bool) = db.query_row(
        "SELECT count(*), count(CASE WHEN name = 'extra_buffer' THEN 1 END) > 0 \
         FROM pragma_table_info('contact')",
        [],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    if columns > 0 {
        let extra = if extra_buffer { "extra_buffer" } else { "NULL" };
        let mut stmt = db.prepare(&format!(
            "SELECT username, verify_flag, {extra} FROM contact \
             WHERE username IS NOT NULL AND (verify_flag & 8 != 0 OR username LIKE 'gh_%')"
        ))?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let service_type = row
                .get_ref(2)?
                .as_blob()
                .ok()
                .and_then(decode_contact_service_type);
            peers.insert(row.get(0)?, (service_type, row.get(1)?));
        }
    }
    let has_biz_info = db
        .query_row(
            "SELECT name FROM sqlite_master WHERE type='table' AND name='biz_info'",
            [],
            |row| row.get::<_, String>(0),
        )
        .optional()?
        .is_some();
    if has_biz_info {
        let mut stmt = db.prepare(
            "SELECT username, type FROM biz_info WHERE username IS NOT NULL AND type IS NOT NULL",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            peers.entry(row.get(0)?).or_default().0 = Some(row.get(1)?);
        }
    }
    db.commit()?;

    let peers = Arc::new(peers);
    if let Ok(mut cache) = cache.lock() {
        if cache.len() >= 128 {
            cache.clear();
        }
        cache.insert(
            path,
            CachedContactMetadata {
                stamp,
                keys: key_source,
                peers: peers.clone(),
            },
        );
    }
    Ok(peers)
}

fn classify_thread_kind(
    thread_id: &str,
    biz_type: Option<i32>,
    verify_flag: Option<i64>,
) -> NativePeerKind {
    if thread_id == "filehelper" {
        NativePeerKind::Filehelper
    } else if thread_id.ends_with("@chatroom")
        || thread_id.ends_with("@im.chatroom")
        || thread_id.ends_with("@qy_g")
    {
        NativePeerKind::Group
    } else if matches!(
        thread_id,
        "weixin"
            | "weibo"
            | "fmessage"
            | "floatbottle"
            | "medianote"
            | "qmessage"
            | "tmessage"
            | "masssendapp"
            | "newsapp"
            | "blogapp"
            | "qqmail"
            | "qqsync"
            | "lbsapp"
            | "shakeapp"
            | "brandsessionholder"
            | "brandservicesessionholder"
            | "appbrandcustomerservicemsg"
            | "service_officialaccounts"
            | "notifymessage"
            | "notification_messages"
            | "@placeholder_foldgroup"
            | "@opencustomerservicemsg"
            | "wa_app_kefu_message"
            | "wxzhifu"
            | "gh_22b87fa7cb3c"
            | "gh_43f2581f6fd6"
            | "gh_3dfda90e39d6"
            | "gh_25d9ac85a4bc"
            | "gh_579db1f2cf89"
    ) {
        NativePeerKind::Other
    } else if biz_type == Some(1) {
        NativePeerKind::ServiceAccount
    } else if biz_type.is_some()
        || verify_flag
            .and_then(|v| u32::try_from(v).ok())
            .is_some_and(|f| f & 8 != 0)
        || thread_id.starts_with("gh_")
    {
        NativePeerKind::OfficialAccount
    } else {
        NativePeerKind::Direct
    }
}

/// Classify mirrored message counts, using thread IDs alone if contact metadata is unavailable.
pub fn compute_category_stats(
    counts: &[(String, i64)],
    native_data_dir: Option<&Path>,
    keys_file: Option<&Path>,
) -> WcdbMessageCategoryStats {
    let mut stats = WcdbMessageCategoryStats::default();
    if counts.is_empty() {
        return stats;
    }
    let metadata = native_data_dir
        .zip(keys_file)
        .and_then(|(dir, keys)| load_contact_metadata(dir, keys).ok());
    for (thread_id, count) in counts {
        let (biz_type, verify_flag) = metadata
            .as_ref()
            .and_then(|peers| peers.get(thread_id))
            .copied()
            .unwrap_or_default();
        let category = match classify_thread_kind(thread_id, biz_type, verify_flag) {
            NativePeerKind::Group => &mut stats.group,
            NativePeerKind::Direct => &mut stats.direct,
            NativePeerKind::OfficialAccount => &mut stats.official_account,
            NativePeerKind::ServiceAccount => &mut stats.service_account,
            NativePeerKind::Filehelper => &mut stats.filehelper,
            NativePeerKind::Other => &mut stats.other,
        };
        *category += count;
        stats.total += count;
    }
    stats
}

/// Open a native macOS WeChat 4.x WCDB database strictly read-only with SQLCipher 4.
///
/// Caches the PBKDF2-HMAC-SHA512 derived raw page key per `(db_path, page1_salt, key_hex)`
/// so repeated reads and avatar lookups avoid re-running 256,000 KDF rounds.
pub(crate) fn open_wcdb_readonly(db_path: &Path, key_hex: &str) -> Result<Connection> {
    use std::io::Read;

    let mut header = [0u8; 16];
    {
        let mut f = fs::File::open(db_path)
            .with_context(|| format!("failed to read header of {}", db_path.display()))?;
        f.read_exact(&mut header)
            .with_context(|| format!("database file too short: {}", db_path.display()))?;
    }

    // Plaintext SQLite fallback (e.g. synthetic fixtures or already-decrypted copies).
    if &header == b"SQLite format 3\0" {
        let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let db = Connection::open_with_flags(db_path, flags)?;
        db.busy_timeout(std::time::Duration::from_millis(1500))?;
        db.execute_batch("PRAGMA query_only = ON; PRAGMA temp_store = MEMORY;")?;
        let _: i64 = db.query_row("SELECT count(*) FROM sqlite_master", [], |r| r.get(0))?;
        return Ok(db);
    }

    let trimmed_key = key_hex.trim();
    let cache_key = (db_path.to_path_buf(), header, trimmed_key.to_owned());
    let cached_raw = derived_key_cache()
        .lock()
        .ok()
        .and_then(|m| m.get(&cache_key).cloned());

    let derived_hex = if let Some(hit) = cached_raw {
        hit
    } else {
        let key_bytes = Zeroizing::new(
            hex::decode(trimmed_key).context("invalid hex key for native WCDB database")?,
        );
        if key_bytes.len() != 32 {
            anyhow::bail!("native WCDB key must be 32 bytes (64 hex chars)");
        }
        let mut derived = Zeroizing::new([0u8; 32]);
        pbkdf2::pbkdf2_hmac::<sha2::Sha512>(
            &key_bytes,
            &header,
            crate::keys::WCDB_KDF_ITERATIONS,
            &mut *derived,
        );
        Zeroizing::new(hex::encode(&*derived))
    };

    // Try PBKDF2-derived raw key first, then raw key directly as fallback.
    let candidates = [derived_hex.as_str(), trimmed_key];
    let mut last_err: Option<anyhow::Error> = None;
    for raw_hex in candidates {
        let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let db = match Connection::open_with_flags(db_path, flags) {
            Ok(c) => c,
            Err(e) if sqlite_busy(&e) => return Err(e.into()),
            Err(e) => {
                last_err = Some(e.into());
                continue;
            }
        };
        db.busy_timeout(std::time::Duration::from_millis(1500))?;
        let pragma = Zeroizing::new(format!(
            "PRAGMA key = \"x'{raw_hex}'\";\
             PRAGMA cipher_compatibility = 4;\
             PRAGMA cipher_page_size = 4096;\
             PRAGMA query_only = ON;\
             PRAGMA temp_store = MEMORY;\
             PRAGMA trusted_schema = OFF;"
        ));
        if let Err(e) = db.execute_batch(&pragma) {
            if sqlite_busy(&e) {
                return Err(e.into());
            }
            last_err = Some(e.into());
            continue;
        }
        match db.query_row("SELECT count(*) FROM sqlite_master", [], |r| {
            r.get::<_, i64>(0)
        }) {
            Ok(_) => {
                if let Ok(mut cache) = derived_key_cache().lock() {
                    if cache.len() >= 128 {
                        cache.clear();
                    }
                    cache.insert(cache_key, Zeroizing::new(raw_hex.to_owned()));
                }
                return Ok(db);
            }
            Err(e) if sqlite_busy(&e) => return Err(e.into()),
            Err(e) => {
                last_err = Some(e.into());
            }
        }
    }

    Err(last_err.unwrap_or_else(|| anyhow::anyhow!("failed to decrypt native WCDB database")))
        .with_context(|| {
            format!(
                "failed to open native WCDB read-only: {}",
                db_path.display()
            )
        })
}

fn decode_maybe_zstd(raw: Option<rusqlite::types::Value>) -> Option<String> {
    match raw? {
        rusqlite::types::Value::Text(s) => Some(s),
        rusqlite::types::Value::Blob(bytes) => {
            if bytes.starts_with(&[0x28, 0xb5, 0x2f, 0xfd]) {
                zstd::stream::decode_all(bytes.as_slice())
                    .ok()
                    .and_then(|d| String::from_utf8(d).ok())
            } else {
                String::from_utf8(bytes).ok()
            }
        }
        _ => None,
    }
}

/// Parse `<atuserlist>` from native WCDB `source` XML for group mention indexing.
fn extract_mention_kind(source_xml: Option<&str>, own_username: Option<&str>) -> Option<&'static str> {
    let xml = source_xml?;
    let start = xml.find("<atuserlist>")? + "<atuserlist>".len();
    let end = xml[start..].find("</atuserlist>")? + start;
    let list = xml[start..end].trim();
    if list.is_empty() {
        return None;
    }
    let mut has_direct = false;
    let mut has_all = false;
    for token in list.split(',').map(str::trim).filter(|t| !t.is_empty()) {
        if token == "notify@all" || token == "@all" {
            has_all = true;
        } else if own_username.is_some_and(|own| token == own) {
            has_direct = true;
        }
    }
    if has_direct {
        Some("direct")
    } else if has_all {
        Some("all")
    } else {
        None
    }
}

pub(crate) fn list_message_shards(data_dir: &Path) -> Vec<(String, PathBuf)> {
    let msg_dir = data_dir.join("db_storage").join("message");
    let Ok(entries) = fs::read_dir(&msg_dir) else {
        return Vec::new();
    };
    let mut shards = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !name.starts_with("message_")
            || !name.ends_with(".db")
            || name.contains("fts")
            || name.contains("resource")
            || name.contains("backup")
        {
            continue;
        }
        let rel = normalize_db_key(&format!("message/{name}"));
        shards.push((rel, path));
    }
    shards.sort_by(|a, b| a.0.cmp(&b.0));
    shards
}

/// Count server-backed messages, reusing counts for unchanged database and WAL files.
pub fn count_native_messages(native_data_dir: &Path, keys_file: &Path) -> Option<i64> {
    let shards = list_message_shards(native_data_dir);
    if shards.is_empty() {
        return None;
    }
    let Ok(keys) = cached_keys(keys_file) else {
        return None;
    };
    let cache = SHARD_COUNT_CACHE.get_or_init(Default::default);
    let mut total: i64 = 0;
    let mut counted_any = false;
    for (rel, path) in shards {
        let stamp = ShardStamp::read(&path);
        let previous = cache.lock().ok().and_then(|entry| entry.get(&path).copied());
        if let Some((cached_stamp, cached_count)) = previous {
            if cached_stamp == stamp {
                total += cached_count;
                counted_any = true;
                continue;
            }
        }

        // The read-only opener accepts a missing key only for plaintext SQLite.
        let key_hex = keys.get(&rel).map_or("", |key| key.as_str());
        let count = open_wcdb_readonly(&path, key_hex).and_then(count_shard_messages);
        if let Ok(shard_count) = count {
            if let Ok(mut entry) = cache.lock() {
                if entry.len() >= 512 && !entry.contains_key(&path) {
                    entry.pop_first();
                }
                entry.insert(path, (stamp, shard_count));
            }
            total += shard_count;
            counted_any = true;
        } else if let Some((_, cached_count)) = previous {
            total += cached_count;
            counted_any = true;
        }
    }
    counted_any.then_some(total)
}

fn count_shard_messages(mut db: Connection) -> Result<i64> {
    let snapshot = db.transaction()?;
    let mut tables = snapshot.prepare(
        "SELECT name FROM sqlite_master WHERE type='table' AND lower(name) LIKE 'msg_%'",
    )?;
    let rows = tables.query_map([], |row| row.get::<_, String>(0))?;
    let mut count = 0;
    for row in rows {
        let table = row?;
        // LIKE treats '_' as a wildcard; require the literal message-table prefix.
        if !table
            .get(..4)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("msg_"))
        {
            continue;
        }
        let table_sql = format!("\"{}\"", table.replace('"', "\"\""));
        count += snapshot.query_row(
            &format!("SELECT count(*) FROM {table_sql} WHERE server_id > 0"),
            [],
            |row| row.get::<_, i64>(0),
        )?;
    }
    Ok(count)
}

/// Agreement ratio between project profile message count and native WeChat WCDB message count:
/// `1 - |agent - native| / max(agent, native)` (equals `1.0` when both are `0`).
pub fn compute_sync_rate(
    agent_total_messages: Option<i64>,
    native_total_messages: Option<i64>,
) -> Option<f64> {
    let (Some(agent), Some(native)) = (agent_total_messages, native_total_messages) else {
        return None;
    };
    let agent = agent.max(0);
    let native = native.max(0);
    let denom = agent.max(native);
    if denom == 0 {
        return Some(1.0);
    }
    let diff = (agent - native).abs();
    Some((((denom - diff) as f64) / (denom as f64)).clamp(0.0, 1.0))
}

/// Read `SessionTable(username, last_timestamp)` from `session/session.db` to identify
/// which conversations actually changed since their last checkpoint.
fn read_session_timestamps(
    native_data_dir: &Path,
    keys: &BTreeMap<String, Zeroizing<String>>,
) -> BTreeMap<String, i64> {
    let mut out = BTreeMap::new();
    let rel = normalize_db_key("session/session.db");
    let Some(key_hex) = keys.get(&rel) else {
        return out;
    };
    let path = native_data_dir
        .join("db_storage")
        .join("session")
        .join("session.db");
    if !path.is_file() {
        return out;
    }
    let Ok(db) = open_wcdb_readonly(&path, key_hex) else {
        return out;
    };
    let Ok(mut stmt) =
        db.prepare("SELECT username, last_timestamp FROM SessionTable WHERE last_timestamp > 0")
    else {
        return out;
    };
    let Ok(rows) = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))
    else {
        return out;
    };
    for (user, ts) in rows.flatten() {
        out.insert(user, ts);
    }
    out
}

/// Sync one message table, releasing its read cursor before each mirror commit.
#[allow(clippy::too_many_arguments)]
fn sync_single_table(
    db: &Connection,
    sync_store: &WcdbSyncStore,
    rel: &str,
    table: &str,
    thread_id: &str,
    rowid_to_user: &BTreeMap<i64, String>,
    own_username: Option<&str>,
    prev_checkpoint: Option<&ShardCheckpoint>,
    stamp: ShardStamp,
    now: &str,
    total_synced: &mut usize,
    on_mentions: &mut impl FnMut(Vec<SyncedMention>),
) -> Result<()> {
    let last_local_id = prev_checkpoint.map_or(0, |c| c.max_local_id);
    let mut scan_cursor = last_local_id;
    let mut pending_row = false;
    // Partial progress must not certify the table as unchanged if a later batch fails.
    let mut checkpoint = ShardStamp {
        file: (-1, -1),
        wal: (-1, -1),
    }
    .checkpoint(rel, table);
    checkpoint.max_local_id = last_local_id;
    checkpoint.max_create_time = prev_checkpoint.map_or(0, |c| c.max_create_time);
    let mut messages = Vec::new();
    let mut mentions = Vec::new();

    let parse_and_push = |local_id: i64,
                          server_id: i64,
                          local_type: i64,
                          sender_rowid: i64,
                          create_time: i64,
                          content_val: Option<rusqlite::types::Value>,
                          source_val: Option<rusqlite::types::Value>,
                          seen: &mut BTreeSet<String>,
                          msgs: &mut Vec<NativeWcdbMessage>,
                          mentions: &mut Vec<SyncedMention>| {
        if server_id <= 0 {
            return false;
        }
        let server_id_str = (server_id as u64).to_string();
        if !seen.insert(server_id_str.clone()) {
            return true;
        }
        let raw_body = decode_maybe_zstd(content_val);
        let source_xml = decode_maybe_zstd(source_val);
        let base_type = (local_type & 0xFFFF_FFFF) as i32;
        let sub_type = (local_type >> 32) as i32;
        let initial_sub_type = (base_type == 49 && sub_type > 0).then_some(sub_type);
        let initial_sender = rowid_to_user.get(&sender_rowid).cloned();
        let parsed = crate::parser::parse_native_message(
            base_type,
            initial_sub_type,
            raw_body.as_deref(),
            initial_sender.as_deref(),
            thread_id.ends_with("@chatroom"),
        );
        let sender_id = parsed.sender_override.or(initial_sender);
        let app_message_type = parsed.app_message_type;
        let is_recalled = parsed.is_recalled;
        let body = Some(parsed.body);

        if thread_id.ends_with("@chatroom") && !is_recalled && sender_id.as_deref() != own_username
        {
            if let Some(kind) = extract_mention_kind(source_xml.as_deref(), own_username) {
                mentions.push(SyncedMention {
                    thread_id: thread_id.to_owned(),
                    server_id: server_id_str.clone(),
                    sender_id: sender_id.clone(),
                    mention_kind: kind.to_owned(),
                    summary: body.clone().unwrap_or_default(),
                    created_at: create_time,
                });
            }
        }

        let sticker = parsed.sticker;
        msgs.push(NativeWcdbMessage {
            thread_id: thread_id.to_owned(),
            server_id: server_id_str,
            local_id,
            db_shard: rel.to_owned(),
            table_name: table.to_owned(),
            sender_id,
            message_type: base_type,
            app_message_type,
            body,
            sticker_cdn_url: sticker.as_ref().and_then(|s| s.cdn_url.clone()),
            sticker_thumb_url: sticker.as_ref().and_then(|s| s.thumb_url.clone()),
            sticker_width: sticker.as_ref().and_then(|s| s.width),
            sticker_height: sticker.as_ref().and_then(|s| s.height),
            sticker,
            forward_record: parsed.forward_record,
            media: parsed.media,
            is_recalled,
            created_at: create_time,
            synced_at: now.to_owned(),
        });
        true
    };

    let table_sql = format!("\"{}\"", table.replace('"', "\"\""));
    let columns =
        "local_id, server_id, local_type, real_sender_id, create_time, message_content, source";
    let decode = |r: &rusqlite::Row<'_>| -> rusqlite::Result<_> {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, Option<i64>>(1)?.unwrap_or(0),
            r.get::<_, i64>(2)?,
            r.get::<_, Option<i64>>(3)?.unwrap_or(0),
            r.get::<_, i64>(4)?,
            r.get::<_, Option<rusqlite::types::Value>>(5)?,
            r.get::<_, Option<rusqlite::types::Value>>(6)?,
        ))
    };

    let mut stmt = db.prepare(&format!(
        "SELECT {columns} FROM {table_sql} WHERE local_id > ?1
         ORDER BY local_id ASC LIMIT {MAX_ROWS_PER_TABLE_TICK}"
    ))?;
    loop {
        let mut fetched = 0;
        let mut seen = BTreeSet::new();
        {
            let mut rows = stmt.query_map([scan_cursor], decode)?;
            for row in rows.by_ref() {
                let (local_id, server_id, kind, sender, time, body, source) = row?;
                fetched += 1;
                scan_cursor = local_id;
                checkpoint.max_create_time = checkpoint.max_create_time.max(time);
                if !parse_and_push(
                    local_id,
                    server_id,
                    kind,
                    sender,
                    time,
                    body,
                    source,
                    &mut seen,
                    &mut messages,
                    &mut mentions,
                ) {
                    // Don't advance the durable cursor over a row awaiting a server ID.
                    pending_row = true;
                } else if !pending_row {
                    checkpoint.max_local_id = local_id;
                }
            }
        }
        if fetched < MAX_ROWS_PER_TABLE_TICK {
            break;
        }
        *total_synced += sync_store.upsert_messages_and_checkpoint(&messages, &checkpoint)?;
        messages.clear();
        on_mentions(std::mem::take(&mut mentions));
    }

    // Re-read already mirrored recent rows for in-place changes (such as recalls).
    if last_local_id > 0 {
        let mut recent = db.prepare(&format!(
            "SELECT {columns} FROM (SELECT {columns} FROM {table_sql}
             ORDER BY local_id DESC LIMIT {RECENT_RESCAN_LIMIT}) WHERE local_id <= ?1"
        ))?;
        let mut seen = BTreeSet::new();
        if messages.len() as i64 + RECENT_RESCAN_LIMIT > MAX_ROWS_PER_TABLE_TICK {
            *total_synced += sync_store.upsert_messages_and_checkpoint(&messages, &checkpoint)?;
            messages.clear();
            on_mentions(std::mem::take(&mut mentions));
        }
        for row in recent.query_map([last_local_id], decode)? {
            let (local_id, server_id, kind, sender, time, body, source) = row?;
            checkpoint.max_create_time = checkpoint.max_create_time.max(time);
            parse_and_push(
                local_id,
                server_id,
                kind,
                sender,
                time,
                body,
                source,
                &mut seen,
                &mut messages,
                &mut mentions,
            );
        }
    }
    // Publish the observed file stamp atomically with the final batch.
    (checkpoint.file_mtime, checkpoint.file_size) = stamp.file;
    (checkpoint.wal_mtime, checkpoint.wal_size) = stamp.wal;
    *total_synced += sync_store.upsert_messages_and_checkpoint(&messages, &checkpoint)?;
    on_mentions(mentions);
    Ok(())
}

fn load_shard_names(db: &Connection) -> Result<BTreeMap<i64, String>> {
    let present = db
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='Name2Id' COLLATE NOCASE",
            [],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    if !present {
        return Ok(BTreeMap::new());
    }
    let mut stmt =
        db.prepare("SELECT rowid, user_name FROM Name2Id WHERE user_name IS NOT NULL")?;
    let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

fn known_shard_path(native_data_dir: &Path, rel: &str) -> Option<PathBuf> {
    let name = rel.strip_prefix("message/")?;
    if !name.starts_with("message_") || !name.ends_with(".db") || name.contains(['/', '\\']) {
        return None;
    }
    Some(native_data_dir.join("db_storage").join(rel))
}

/// Sync one conversation, returning its upserts and any newly observed mentions.
pub fn sync_thread_from_wcdb(
    sync_store: &WcdbSyncStore,
    native_data_dir: &Path,
    keys_file: &Path,
    thread_id: &str,
    own_username: Option<&str>,
) -> Result<(usize, Vec<SyncedMention>)> {
    let mut mentions = Vec::new();
    let count = sync_thread_batches(
        sync_store,
        native_data_dir,
        keys_file,
        thread_id,
        own_username,
        &mut |batch| mentions.extend(batch),
    )?;
    Ok((count, mentions))
}

pub(crate) fn sync_thread_batches(
    sync_store: &WcdbSyncStore,
    native_data_dir: &Path,
    keys_file: &Path,
    thread_id: &str,
    own_username: Option<&str>,
    on_mentions: &mut impl FnMut(Vec<SyncedMention>),
) -> Result<usize> {
    let cache_key = (native_data_dir.to_owned(), thread_id.to_owned());
    let target_table_lower = format!("msg_{:032x}", md5_hex(thread_id.as_bytes()));
    let cached = thread_shard_cache()
        .lock()
        .ok()
        .and_then(|m| m.get(&cache_key).cloned());
    let preferred = match cached {
        Some(hit) => Some(hit),
        None => sync_store.find_shard_for_thread(thread_id, &target_table_lower)?,
    };
    let update_cache = |value: Option<(String, String)>| {
        if let Ok(mut cache) = thread_shard_cache().lock() {
            if let Some(value) = value {
                cache.insert(cache_key.clone(), value);
            } else {
                cache.remove(&cache_key);
            }
        }
    };
    let now = chrono::Utc::now().to_rfc3339();
    let mut total_synced = 0;
    let mut keys = None;
    let mut scan =
        |rel: &str, path: &Path, stamp: ShardStamp| -> Result<Option<String>> {
            if keys.is_none() {
                keys = Some(cached_keys(keys_file)?);
            }
            let Some(key_hex) = keys.as_ref().and_then(|keys| keys.get(rel)) else {
                return Ok(None);
            };
            let db = open_wcdb_readonly(path, key_hex)?;
            let table: Option<String> = db.query_row(
            "SELECT name FROM sqlite_master WHERE type='table' AND lower(name) = ?1 LIMIT 1",
            [&target_table_lower],
            |r| r.get(0),
        ).optional()?;
            if let Some(ref table) = table {
                let prev = sync_store.get_checkpoint(rel, table)?;
                sync_single_table(
                    &db,
                    sync_store,
                    rel,
                    table,
                    thread_id,
                    &load_shard_names(&db)?,
                    own_username,
                    prev.as_ref(),
                    stamp,
                    &now,
                    &mut total_synced,
                    on_mentions,
                )?;
            }
            Ok(table)
        };

    if let Some((rel, table)) = &preferred {
        if let Some(path) = known_shard_path(native_data_dir, rel).filter(|p| p.is_file()) {
            let stamp = ShardStamp::read(&path);
            if sync_store
                .get_checkpoint(rel, table)?
                .is_some_and(|ck| stamp.matches(&ck))
            {
                update_cache(Some((rel.clone(), table.clone())));
                return Ok(0);
            }
            // If this shard is busy, retry it on the next request instead of scanning others.
            if let Some(exact_table) = scan(rel, &path, stamp)? {
                update_cache(Some((rel.clone(), exact_table)));
                return Ok(total_synced);
            }
        }
        update_cache(None);
    }
    let mut first_error = None;
    for (rel, path) in list_message_shards(native_data_dir) {
        if preferred
            .as_ref()
            .is_some_and(|(previous, _)| previous == &rel)
        {
            continue;
        }
        match scan(&rel, &path, ShardStamp::read(&path)) {
            Ok(Some(table)) => {
                update_cache(Some((rel, table)));
                return Ok(total_synced);
            }
            Ok(None) => {}
            Err(err) => {
                first_error.get_or_insert(err);
            }
        }
    }
    first_error.map_or(Ok(total_synced), Err)
}

/// Run one incremental pass, returning upserts and any newly observed mentions.
pub fn run_incremental_sync(
    sync_store: &WcdbSyncStore,
    native_data_dir: &Path,
    keys_file: &Path,
    own_username: Option<&str>,
) -> Result<(WcdbSyncRunResult, Vec<SyncedMention>)> {
    let mut mentions = Vec::new();
    let result = run_incremental_batches(
        sync_store,
        native_data_dir,
        keys_file,
        own_username,
        &mut |batch| mentions.extend(batch),
    )?;
    Ok((result, mentions))
}

pub(crate) fn run_incremental_batches(
    sync_store: &WcdbSyncStore,
    native_data_dir: &Path,
    keys_file: &Path,
    own_username: Option<&str>,
    on_mentions: &mut impl FnMut(Vec<SyncedMention>),
) -> Result<WcdbSyncRunResult> {
    let mut result = WcdbSyncRunResult {
        shards_scanned: 0,
        shards_skipped_unchanged: 0,
        messages_synced: 0,
        mentions_indexed: 0,
        diffs_recorded: 0,
        changed_thread_ids: Vec::new(),
        changed_thread_ids_truncated: false,
    };
    let mut changed = Vec::new();
    for (rel, path) in list_message_shards(native_data_dir) {
        let stamp = ShardStamp::read(&path);
        if sync_store.shard_file_unchanged(
            &rel,
            stamp.file.0,
            stamp.file.1,
            stamp.wal.0,
            stamp.wal.1,
        )? {
            result.shards_skipped_unchanged += 1;
        } else {
            changed.push((rel, path, stamp));
        }
    }
    if changed.is_empty() {
        return Ok(result);
    }

    let keys = cached_keys(keys_file)?;
    let session_timestamps = read_session_timestamps(native_data_dir, &keys);
    let now = chrono::Utc::now().to_rfc3339();
    let mut changed_threads = BTreeSet::new();
    for (rel, path, stamp) in changed {
        let Some(key_hex) = keys.get(&rel) else {
            continue;
        };
        let mut scan_shard = || -> Result<()> {
            let db = open_wcdb_readonly(&path, key_hex)?;
            result.shards_scanned += 1;
            let checkpoints = sync_store.load_shard_checkpoints(&rel)?;
            let names = load_shard_names(&db)?;
            let peers: BTreeMap<_, _> = names
                .values()
                .map(|peer| {
                    (
                        format!("msg_{:032x}", md5_hex(peer.as_bytes())),
                        peer.as_str(),
                    )
                })
                .collect();
            let mut tables = {
                let mut stmt = db.prepare(
                    "SELECT name FROM sqlite_master WHERE type='table' AND lower(name) GLOB 'msg_*'",
                )?;
                let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };
            let peer_for = |table: &str| peers.get(&table.to_ascii_lowercase()).copied();
            // Use the session table only as a priority hint: timestamps do not prove
            // another table lacks a new row or an in-place recall in this WAL generation.
            tables.sort_by_cached_key(|table| {
                std::cmp::Reverse(
                    peer_for(table)
                        .and_then(|peer| session_timestamps.get(peer))
                        .copied(),
                )
            });
            for table in tables {
                let prev = checkpoints.get(&table);
                if prev.is_some_and(|ck| stamp.matches(ck)) {
                    continue;
                }
                let thread_id = peer_for(&table).unwrap_or(&table);
                let mut table_synced = 0;
                let outcome = sync_single_table(
                    &db,
                    sync_store,
                    &rel,
                    &table,
                    thread_id,
                    &names,
                    own_username,
                    prev,
                    stamp,
                    &now,
                    &mut table_synced,
                    on_mentions,
                );
                // Earlier batches may have committed before a busy shard is deferred.
                if table_synced > 0 {
                    result.messages_synced += table_synced;
                    changed_threads.insert(thread_id.to_owned());
                }
                outcome?;
            }
            sync_store.upsert_messages_and_checkpoint(&[], &stamp.checkpoint(&rel, "__shard__"))?;
            Ok(())
        };
        match scan_shard() {
            Err(err) if shard_busy(&err) => continue,
            outcome => outcome?,
        }
    }

    result.changed_thread_ids_truncated = changed_threads.len() > MAX_REPORTED_CHANGED_THREADS;
    result.changed_thread_ids = changed_threads
        .into_iter()
        .take(MAX_REPORTED_CHANGED_THREADS)
        .collect();
    Ok(result)
}

/// Compute per-message differences without accessing either database.
pub fn compute_thread_diffs_in_memory(
    thread_id: &str,
    native_list: &[NativeWcdbMessage],
    agent_messages: &[AgentMessageSnapshot],
) -> Vec<MessageSyncDiff> {
    let native_map: BTreeMap<&str, &NativeWcdbMessage> = native_list
        .iter()
        .map(|m| (m.server_id.as_str(), m))
        .collect();
    let agent_map: BTreeMap<&str, &AgentMessageSnapshot> = agent_messages
        .iter()
        .map(|m| (m.server_id.as_str(), m))
        .collect();

    let now = chrono::Utc::now().to_rfc3339();
    let mut diffs = Vec::new();

    for (server_id, agent) in &agent_map {
        let diff = match native_map.get(server_id) {
            None => MessageSyncDiff {
                thread_id: thread_id.to_owned(),
                server_id: (*server_id).to_owned(),
                kind: WcdbDiffKind::AgentOnly,
                reason: Some("missing_in_native_wcdb".into()),
                native_body: None,
                agent_body: agent.body.clone(),
                native_recalled: false,
                agent_recalled: agent.is_recalled,
                updated_at: now.clone(),
            },
            Some(native) => classify_pair(thread_id, server_id, native, agent, &now),
        };
        diffs.push(diff);
    }

    for (server_id, native) in &native_map {
        if !agent_map.contains_key(server_id) {
            diffs.push(MessageSyncDiff {
                thread_id: thread_id.to_owned(),
                server_id: (*server_id).to_owned(),
                kind: WcdbDiffKind::NativeOnly,
                reason: Some("only_in_native_wcdb".into()),
                native_body: native.body.clone(),
                agent_body: None,
                native_recalled: native.is_recalled,
                agent_recalled: false,
                updated_at: now.clone(),
            });
        }
    }

    diffs
}

/// Compare native WCDB messages against `agent-wechat`'s profile messages for a thread
/// and persist per-message diff classifications (`matched`, `native_only`, `agent_only`, `content_diff`).
pub fn compute_and_store_thread_diffs(
    sync_store: &WcdbSyncStore,
    thread_id: &str,
    agent_messages: &[AgentMessageSnapshot],
) -> Result<Vec<MessageSyncDiff>> {
    let native_list = sync_store.native_messages_for_thread(thread_id, 500)?;
    let diffs = compute_thread_diffs_in_memory(thread_id, &native_list, agent_messages);
    sync_store.upsert_diffs(&diffs)?;
    Ok(diffs)
}

fn classify_pair(
    thread_id: &str,
    server_id: &str,
    native: &NativeWcdbMessage,
    agent: &AgentMessageSnapshot,
    now: &str,
) -> MessageSyncDiff {
    if native.is_recalled != agent.is_recalled {
        let reason = if native.is_recalled {
            "native_recalled_agent_retained"
        } else {
            "agent_recalled_native_retained"
        };
        return MessageSyncDiff {
            thread_id: thread_id.to_owned(),
            server_id: server_id.to_owned(),
            kind: WcdbDiffKind::ContentDiff,
            reason: Some(reason.into()),
            native_body: native.body.clone(),
            agent_body: agent.body.clone(),
            native_recalled: native.is_recalled,
            agent_recalled: agent.is_recalled,
            updated_at: now.to_owned(),
        };
    }

    // Non-text media messages (images, stickers, voice, video, files) have different placeholder
    // summaries between native WCDB and agent-wechat; if both sides have the same server_id and
    // neither is recalled, treat them as matched.
    if native.message_type == 1 {
        let n_body = native.body.as_deref().unwrap_or("").trim();
        let a_body = agent.body.as_deref().unwrap_or("").trim();
        if n_body != a_body && !n_body.is_empty() && !a_body.is_empty() {
            return MessageSyncDiff {
                thread_id: thread_id.to_owned(),
                server_id: server_id.to_owned(),
                kind: WcdbDiffKind::ContentDiff,
                reason: Some("body_mismatch".into()),
                native_body: native.body.clone(),
                agent_body: agent.body.clone(),
                native_recalled: native.is_recalled,
                agent_recalled: agent.is_recalled,
                updated_at: now.to_owned(),
            };
        }
    }

    MessageSyncDiff {
        thread_id: thread_id.to_owned(),
        server_id: server_id.to_owned(),
        kind: WcdbDiffKind::Matched,
        reason: None,
        native_body: native.body.clone(),
        agent_body: agent.body.clone(),
        native_recalled: native.is_recalled,
        agent_recalled: agent.is_recalled,
        updated_at: now.to_owned(),
    }
}

/// Minimal inline MD5 (RFC 1321) helper for mapping `Msg_<md5>` tables without adding extra deps.
fn md5_hex(data: &[u8]) -> u128 {
    // Use OpenSSL MD5 or simple pure-Rust RFC 1321.
    const S: [u32; 64] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ];
    const K: [u32; 64] = [
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
        0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
        0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
        0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
        0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
        0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
        0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
    ];
    let mut msg = data.to_vec();
    let bit_len = (data.len() as u64).wrapping_mul(8);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_le_bytes());

    let (mut a0, mut b0, mut c0, mut d0) = (0x67452301u32, 0xefcdab89u32, 0x98badcfeu32, 0x10325476u32);
    for chunk in msg.chunks_exact(64) {
        let mut m = [0u32; 16];
        for (i, w) in m.iter_mut().enumerate() {
            *w = u32::from_le_bytes(chunk[i * 4..i * 4 + 4].try_into().unwrap());
        }
        let (mut a, mut b, mut c, mut d) = (a0, b0, c0, d0);
        for i in 0..64 {
            let (f, g) = match i {
                0..=15 => ((b & c) | ((!b) & d), i),
                16..=31 => ((d & b) | ((!d) & c), (5 * i + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (b | (!d)), (7 * i) % 16),
            };
            let f = f.wrapping_add(a).wrapping_add(K[i]).wrapping_add(m[g]);
            a = d;
            d = c;
            c = b;
            b = b.wrapping_add(f.rotate_left(S[i]));
        }
        a0 = a0.wrapping_add(a);
        b0 = b0.wrapping_add(b);
        c0 = c0.wrapping_add(c);
        d0 = d0.wrapping_add(d);
    }
    let mut out = [0u8; 16];
    out[0..4].copy_from_slice(&a0.to_le_bytes());
    out[4..8].copy_from_slice(&b0.to_le_bytes());
    out[8..12].copy_from_slice(&c0.to_le_bytes());
    out[12..16].copy_from_slice(&d0.to_le_bytes());
    u128::from_be_bytes(out)
}

fn sniff_image_mime(bytes: &[u8]) -> &'static str {
    if bytes.starts_with(&[0x89, b'P', b'N', b'G']) {
        "image/png"
    } else if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        "image/gif"
    } else if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        "image/webp"
    } else {
        "image/jpeg"
    }
}

fn is_safe_avatar_url(raw: &str) -> bool {
    let s = raw.trim();
    if s.is_empty() || s.len() > 4096 || s.contains('#') || s.contains('@') {
        return false;
    }
    let rest = if let Some(r) = s.strip_prefix("https://") {
        r
    } else if let Some(r) = s.strip_prefix("http://") {
        r
    } else {
        return false;
    };
    let host = rest
        .split('/')
        .next()
        .unwrap_or("")
        .split(':')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    host.ends_with(".qlogo.cn")
        || host.ends_with(".qpic.cn")
        || host.ends_with(".tc.qq.com")
        || host == "wx.qlogo.cn"
}

/// Load a user or group (`*@chatroom`) avatar from native macOS WeChat 4.x WCDB,
/// modeled after `chatlog_alpha-private`'s `Social.Avatar` & `Social.AvatarURLs`:
/// 1. Check encrypted `head_image/head_image.db` (`image_buffer` blob).
/// 2. Fall back to `contact/contact.db` (`big_head_url` / `small_head_url`) fetched via curl.
pub fn load_native_avatar(
    native_data_dir: &Path,
    keys_file: &Path,
    username: &str,
) -> Result<Option<(String, Vec<u8>)>> {
    use rusqlite::OptionalExtension;
    let username = username.trim();
    if username.is_empty() {
        return Ok(None);
    }
    let keys = cached_keys(keys_file)?;

    // 1. Local encrypted head_image/head_image.db (works for both users and @chatroom groups).
    let head_key_name = normalize_db_key("head_image/head_image.db");
    let head_db_path = native_data_dir
        .join("db_storage")
        .join("head_image")
        .join("head_image.db");
    if head_db_path.is_file() {
        if let Some(key_hex) = keys.get(&head_key_name) {
            if let Ok(db) = open_wcdb_readonly(&head_db_path, key_hex) {
                let blob: Option<Vec<u8>> = db
                    .query_row(
                        "SELECT image_buffer FROM head_image \
                         WHERE username = ?1 AND LENGTH(image_buffer) BETWEEN 1 AND 2097152 LIMIT 1",
                        [username],
                        |r| r.get(0),
                    )
                    .optional()
                    .ok()
                    .flatten();
                if let Some(bytes) = blob.filter(|b| !b.is_empty()) {
                    let mime = sniff_image_mime(&bytes).to_owned();
                    return Ok(Some((mime, bytes)));
                }
            }
        }
    }

    // 2. Fallback to contact/contact.db URLs (big_head_url / small_head_url).
    let contact_key_name = normalize_db_key("contact/contact.db");
    let contact_db_path = native_data_dir
        .join("db_storage")
        .join("contact")
        .join("contact.db");
    if contact_db_path.is_file() {
        if let Some(key_hex) = keys.get(&contact_key_name) {
            if let Ok(db) = open_wcdb_readonly(&contact_db_path, key_hex) {
                let urls: Option<(Option<String>, Option<String>)> = db
                    .query_row(
                        "SELECT big_head_url, small_head_url FROM contact \
                         WHERE username = ?1 AND delete_flag = 0 LIMIT 1",
                        [username],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .optional()
                    .ok()
                    .flatten();
                if let Some((big_url, small_url)) = urls {
                    for candidate in [small_url, big_url].into_iter().flatten() {
                        let url = candidate.trim();
                        if !is_safe_avatar_url(url) {
                            continue;
                        }
                        let Ok(out) = std::process::Command::new("/usr/bin/curl")
                            .args([
                                "-fsSL",
                                "-A",
                                "Mozilla/5.0",
                                "--max-time",
                                "10",
                                "--max-filesize",
                                "2097152",
                                "--",
                                url,
                            ])
                            .output()
                        else {
                            continue;
                        };
                        if out.status.success() && !out.stdout.is_empty() {
                            let mime = sniff_image_mime(&out.stdout).to_owned();
                            return Ok(Some((mime, out.stdout)));
                        }
                    }
                }
            }
        }
    }

    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn count_native_messages_counts_server_rows_and_refreshes_when_shard_changes() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("db_storage/message");
        fs::create_dir_all(&dir).unwrap();
        let keys = tmp.path().join("keys.json");
        fs::write(
            &keys,
            serde_json::json!({ "contact/contact.db": "a".repeat(64) }).to_string(),
        )
        .unwrap();
        let db = Connection::open(dir.join("message_0.db")).unwrap();
        db.execute_batch(
            "PRAGMA journal_mode=WAL;
             PRAGMA wal_autocheckpoint=0;
             CREATE TABLE Msg_one(server_id INTEGER);
             CREATE TABLE Msg_two(server_id INTEGER);
             INSERT INTO Msg_one VALUES (1), (0);
             INSERT INTO Msg_two VALUES (2), (3);",
        )
        .unwrap();

        let native_total = count_native_messages(tmp.path(), &keys);
        assert_eq!(native_total, Some(3));
        db.execute("INSERT INTO Msg_two VALUES (4), (5)", [])
            .unwrap();
        assert_eq!(count_native_messages(tmp.path(), &keys), Some(5));
    }

    #[test]
    fn sync_rate_compares_project_and_native_message_counts() {
        assert!((compute_sync_rate(Some(2), Some(3)).unwrap() - 2.0 / 3.0).abs() < 1e-9);
        assert!((compute_sync_rate(Some(5), Some(3)).unwrap() - 3.0 / 5.0).abs() < 1e-9);
        assert_eq!(compute_sync_rate(Some(3), Some(3)), Some(1.0));
        assert_eq!(compute_sync_rate(Some(0), Some(0)), Some(1.0));
        assert_eq!(compute_sync_rate(None, Some(3)), None);
        assert_eq!(compute_sync_rate(Some(3), None), None);
    }

    #[test]
    fn classifies_native_threads_in_precedence_order() {
        use NativePeerKind::*;
        for (id, biz_type, verify_flag, expected) in [
            ("filehelper", Some(1), Some(8), Filehelper),
            ("gh_group@chatroom", Some(1), Some(8), Group),
            ("room@im.chatroom", None, None, Group),
            ("room@qy_g", None, None, Group),
            ("weixin", Some(1), Some(8), Other),
            ("gh_22b87fa7cb3c", Some(0), Some(8), Other),
            ("gh_service", Some(1), Some(8), ServiceAccount),
            ("enterprise", Some(5), None, OfficialAccount),
            ("verified", None, Some(8), OfficialAccount),
            ("gh_unknown", None, None, OfficialAccount),
            ("wxid_person", None, Some(-1), Direct),
            ("person@openim", None, None, Direct),
            ("person@qy_u", None, None, Direct),
        ] {
            assert_eq!(
                classify_thread_kind(id, biz_type, verify_flag),
                expected,
                "{id}"
            );
        }
    }

    #[test]
    fn contact_service_type_decodes_only_valid_top_level_varints() {
        assert_eq!(decode_contact_service_type(&[0x68, 0]), Some(0));
        assert_eq!(
            decode_contact_service_type(&[
                0x08, 42, 0x09, 0, 0, 0, 0, 0, 0, 0, 0, 0x12, 2, 0x68, 0, 0x1d, 0, 0, 0, 0, 0x68,
                1,
            ]),
            Some(1)
        );
        for bytes in [
            &[0x12, 2, 0x68, 1][..],
            &[0x68, 0x80],
            &[0x68, 1, 0x12, 2, 0],
            &[0x68, 1, 0x0b],
            &[
                0x68, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 2,
            ],
        ] {
            assert_eq!(decode_contact_service_type(bytes), None, "{bytes:?}");
        }
    }

    fn contact_fixture() -> (tempfile::TempDir, Connection, PathBuf) {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("db_storage/contact");
        fs::create_dir_all(&dir).unwrap();
        let db = Connection::open(dir.join("contact.db")).unwrap();
        let keys = tmp.path().join("keys.json");
        fs::write(
            &keys,
            serde_json::json!({ "contact/contact.db": "a".repeat(64) }).to_string(),
        )
        .unwrap();
        (tmp, db, keys)
    }

    #[test]
    fn category_stats_uses_native_contacts_and_falls_back_without_them() {
        let (tmp, db, keys) = contact_fixture();
        db.execute_batch(
            "CREATE TABLE contact(username TEXT, verify_flag INTEGER, extra_buffer BLOB);
             INSERT INTO contact VALUES
                ('gh_extra_official', 0, X'6800'), ('gh_extra_service', 8, X'6801'),
                ('gh_biz_official', 8, X'6801'), ('gh_biz_service', 8, X'6800'),
                ('verified', 8, X'6880');
             CREATE TABLE biz_info(username TEXT, type INTEGER);
             INSERT INTO biz_info VALUES ('gh_biz_official', 0), ('gh_biz_service', 1);",
        )
        .unwrap();
        let counts = [
            ("room@chatroom", 3),
            ("wxid_person", 5),
            ("gh_extra_official", 7),
            ("gh_extra_service", 11),
            ("gh_biz_official", 13),
            ("gh_biz_service", 17),
            ("verified", 19),
            ("filehelper", 23),
            ("weixin", 29),
            ("gh_no_metadata", 31),
        ]
        .map(|(id, count)| (id.to_owned(), count));
        let stats = compute_category_stats(&counts, Some(tmp.path()), Some(&keys));
        assert_eq!(
            stats,
            WcdbMessageCategoryStats {
                total: counts.iter().map(|(_, count)| count).sum(),
                group: 3,
                direct: 5,
                official_account: 70,
                service_account: 28,
                filehelper: 23,
                other: 29,
            }
        );
        let fallback =
            compute_category_stats(&counts, Some(&tmp.path().join("missing")), Some(&keys));
        assert_eq!(
            fallback,
            WcdbMessageCategoryStats {
                direct: 24,
                official_account: 79,
                service_account: 0,
                ..stats
            }
        );
    }

    #[test]
    fn category_metadata_cache_refreshes_on_wal_update_without_extra_buffer() {
        let (tmp, db, keys) = contact_fixture();
        db.execute_batch(
            "PRAGMA journal_mode=WAL;
             PRAGMA wal_autocheckpoint=0;
             CREATE TABLE contact(username TEXT, verify_flag INTEGER);
             INSERT INTO contact VALUES ('verified', 8);
             CREATE TABLE biz_info(username TEXT, type INTEGER);
             INSERT INTO biz_info VALUES ('gh_business', 0);",
        )
        .unwrap();
        let counts = [("verified".into(), 1), ("gh_business".into(), 2)];
        let stats = || compute_category_stats(&counts, Some(tmp.path()), Some(&keys));
        assert_eq!(stats().official_account, 3);
        db.execute("UPDATE biz_info SET type = 1", []).unwrap();
        let updated = stats();
        assert_eq!(updated.official_account, 1);
        assert_eq!(updated.service_account, 2);
    }

    fn fixture(rows: i64) -> (tempfile::TempDir, PathBuf, PathBuf, WcdbSyncStore, String) {
        let tmp = tempfile::tempdir().unwrap();
        let mirror = WcdbSyncStore::open_for_account(tmp.path(), "sync").unwrap();
        let dir = tmp.path().join("db_storage/message");
        fs::create_dir_all(&dir).unwrap();
        let shard = dir.join("message_0.db");
        let table = format!("Msg_{:032x}", md5_hex(b"peer"));
        let db = Connection::open(&shard).unwrap();
        db.execute_batch(&format!(
            "CREATE TABLE Name2Id(user_name TEXT);
             INSERT INTO Name2Id VALUES('peer');
             CREATE TABLE {table}(local_id INTEGER PRIMARY KEY, server_id INTEGER,
               local_type INTEGER, real_sender_id INTEGER, create_time INTEGER,
               message_content TEXT, source TEXT);
             WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < {rows})
             INSERT INTO {table} SELECT i, 10000+i, 1, 1, i, 'GrÜn 100%', NULL FROM n;"
        ))
        .unwrap();
        drop(db);
        let keys = tmp.path().join("keys.json");
        fs::write(
            &keys,
            serde_json::json!({
                "message/message_0.db": "a".repeat(64), "message/message_1.db": "b".repeat(64)
            })
            .to_string(),
        )
        .unwrap();
        (tmp, shard, keys, mirror, table)
    }

    #[test]
    fn wcdb_cold_sync_commits_chunks_and_idle_does_not_open_keys_or_session() {
        let (tmp, _, keys, mirror, table) = fixture(4101);
        let (result, mentions) = run_incremental_sync(&mirror, tmp.path(), &keys, None).unwrap();
        assert_eq!(result.shards_scanned, 1);
        assert_eq!(result.messages_synced, 4101);
        assert_eq!(result.changed_thread_ids, ["peer"]);
        assert!(!result.changed_thread_ids_truncated);
        assert!(mentions.is_empty());
        assert_eq!(mirror.status(false).unwrap().synced_messages, 4101);
        assert_eq!(
            mirror
                .get_checkpoint("message/message_0.db", &table)
                .unwrap()
                .unwrap()
                .max_local_id,
            4101
        );
        fs::remove_file(&keys).unwrap();
        let (result, _) = run_incremental_sync(&mirror, tmp.path(), &keys, None).unwrap();
        assert_eq!(
            (
                result.shards_scanned,
                result.shards_skipped_unchanged,
                result.messages_synced
            ),
            (0, 1, 0)
        );
        assert!(result.changed_thread_ids.is_empty());
        assert!(!result.changed_thread_ids_truncated);
    }

    #[test]
    fn wcdb_reports_at_most_64_distinct_changed_threads() {
        let (tmp, shard, keys, mirror, _) = fixture(3);
        fs::copy(&shard, shard.with_file_name("message_1.db")).unwrap();
        let mut db = Connection::open(&shard).unwrap();
        let tx = db.transaction().unwrap();
        let mut peers = vec!["peer".to_owned()];
        for i in 0..MAX_REPORTED_CHANGED_THREADS {
            let peer = format!("thread_{i:02}");
            tx.execute("INSERT INTO Name2Id VALUES(?1)", [&peer])
                .unwrap();
            let sender = tx.last_insert_rowid();
            let table = format!("Msg_{:032x}", md5_hex(peer.as_bytes()));
            tx.execute_batch(&format!(
                "CREATE TABLE {table}(local_id INTEGER PRIMARY KEY, server_id INTEGER,
                 local_type INTEGER, real_sender_id INTEGER, create_time INTEGER,
                 message_content TEXT, source TEXT);
                 INSERT INTO {table} VALUES(1, 1, 1, {sender}, 1, 'message', NULL);"
            ))
            .unwrap();
            peers.push(peer);
        }
        tx.commit().unwrap();

        let (result, _) = run_incremental_sync(&mirror, tmp.path(), &keys, None).unwrap();
        assert_eq!(result.messages_synced, 6 + MAX_REPORTED_CHANGED_THREADS);
        assert_eq!(result.changed_thread_ids, peers[..MAX_REPORTED_CHANGED_THREADS]);
        assert!(result.changed_thread_ids_truncated);
    }

    #[test]
    fn wcdb_busy_shard_is_retried_and_does_not_block_other_shards() {
        let (tmp, shard, keys, mirror, _) = fixture(3);
        fs::copy(&shard, shard.with_file_name("message_1.db")).unwrap();
        let writer = Connection::open(&shard).unwrap();
        writer.execute_batch("BEGIN EXCLUSIVE").unwrap();
        let (result, _) = run_incremental_sync(&mirror, tmp.path(), &keys, None).unwrap();
        assert_eq!(result.shards_scanned, 1);
        assert!(mirror
            .get_checkpoint("message/message_0.db", "__shard__")
            .unwrap()
            .is_none());
        assert!(mirror
            .get_checkpoint("message/message_1.db", "__shard__")
            .unwrap()
            .is_some());
        writer.execute_batch("ROLLBACK").unwrap();
        let (retry, _) = run_incremental_sync(&mirror, tmp.path(), &keys, None).unwrap();
        assert_eq!(
            (retry.shards_scanned, retry.shards_skipped_unchanged),
            (1, 1)
        );
        assert!(mirror
            .get_checkpoint("message/message_0.db", "__shard__")
            .unwrap()
            .is_some());
    }

    #[test]
    fn wcdb_targeted_sync_caches_shard_and_uses_unchanged_checkpoint() {
        let (tmp, shard, keys, mirror, table) = fixture(3);
        let count = sync_thread_from_wcdb(&mirror, tmp.path(), &keys, "peer", None)
            .unwrap()
            .0;
        assert_eq!(count, 3);
        assert_eq!(
            thread_shard_cache()
                .lock()
                .unwrap()
                .get(&(tmp.path().to_owned(), "peer".into())),
            Some(&("message/message_0.db".into(), table.clone()))
        );
        fs::remove_file(&keys).unwrap();
        assert_eq!(
            sync_thread_from_wcdb(&mirror, tmp.path(), &keys, "peer", None)
                .unwrap()
                .0,
            0
        );
        Connection::open(shard)
            .unwrap()
            .execute_batch(&format!("DROP TABLE {table}"))
            .unwrap();
        assert!(sync_thread_from_wcdb(&mirror, tmp.path(), &keys, "peer", None).is_err());
    }

    #[test]
    fn wcdb_search_and_window_use_literal_terms_and_requested_order() {
        let (tmp, _, keys, mirror, _) = fixture(3);
        run_incremental_sync(&mirror, tmp.path(), &keys, None).unwrap();
        let hits = mirror
            .search_native_messages(None, " GRÜN PEER 100% ", 2)
            .unwrap();
        assert_eq!(hits.iter().map(|m| m.local_id).collect::<Vec<_>>(), [3, 2]);
        for (thread, query) in [(None, " 	 "), (None, "missing"), (Some("other"), "grün")] {
            assert!(mirror
                .search_native_messages(thread, query, 10)
                .unwrap()
                .is_empty());
        }
        let window = mirror.native_messages_in_window("peer", 1, 3, 10).unwrap();
        assert_eq!(
            window.iter().map(|m| m.local_id).collect::<Vec<_>>(),
            [1, 2]
        );
    }
}
