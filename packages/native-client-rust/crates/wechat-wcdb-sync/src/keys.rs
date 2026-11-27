//! macOS WeChat 4.x WCDB key management, verification, and Frida extraction helper.
//!
//! On macOS WeChat 4.1.8+, raw Mach memory scanning for database keys no longer works;
//! database keys are obtained either by importing an existing `all_keys.json` or by
//! hooking `CCKeyDerivationPBKDF` via Frida when WeChat starts and logs in.
use anyhow::{bail, Context, Result};
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha2::Sha512;
use std::{
    collections::BTreeMap,
    fs,
    io::Read,
    path::{Path, PathBuf},
    process::Command,
};
use zeroize::Zeroizing;

/// SQLCipher 4 constants used by macOS WeChat 4.x WCDB databases.
pub const WCDB_PAGE_SIZE: usize = 4096;
pub const WCDB_KDF_ITERATIONS: u32 = 256_000;
const HMAC_SIZE: usize = 64;
const RESERVE_SIZE: usize = 80; // 16-byte IV + 64-byte HMAC-SHA512

#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct KeyExtractResult {
    pub data_dir: String,
    pub keys_file: String,
    pub verified_databases: usize,
    pub method: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(untagged)]
enum RawKeyValue {
    /// `chatlog_alpha-private` object format: `{ "enc_key": "<64-hex>" }`.
    Object {
        #[serde(alias = "key")]
        enc_key: String,
    },
    /// Flat hex string format: `"<64-hex>"`.
    Plain(String),
}

impl RawKeyValue {
    fn as_str(&self) -> &str {
        match self {
            Self::Object { enc_key } => enc_key.as_str(),
            Self::Plain(s) => s.as_str(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(untagged)]
enum RawKeysFormat {
    /// Structured format with an explicit `databases` map.
    Structured {
        databases: BTreeMap<String, RawKeyValue>,
    },
    /// Top-level map used by `chatlog_alpha-private`'s `all_keys.json`:
    /// `{ "message/message_0.db": { "enc_key": "..." } }` or `{ "message/message_0.db": "..." }`.
    Map(BTreeMap<String, RawKeyValue>),
}

/// Normalize relative DB paths (stripping leading `db_storage/` or `./` and converting `\`).
pub fn normalize_db_key(raw: &str) -> String {
    let s = raw.replace('\\', "/");
    let s = s.trim_start_matches("./");
    let s = s.strip_prefix("db_storage/").unwrap_or(s);
    s.to_owned()
}

fn is_valid_hex_key(s: &str) -> bool {
    let trimmed = s.trim();
    trimmed.len() == 64 && trimmed.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Load a `chatlog_alpha-private`-compatible `all_keys.json` file.
pub fn load_all_keys_json(path: &Path) -> Result<BTreeMap<String, Zeroizing<String>>> {
    let raw = Zeroizing::new(
        fs::read_to_string(path)
            .with_context(|| format!("failed to read keys file: {}", path.display()))?,
    );
    let parsed: RawKeysFormat =
        serde_json::from_str(&raw).context("invalid all_keys.json format")?;
    let map = match parsed {
        RawKeysFormat::Map(m) => m,
        RawKeysFormat::Structured { databases } => databases,
    };
    let mut normalized = BTreeMap::new();
    for (k, v) in map {
        let trimmed = v.as_str().trim().to_lowercase();
        if is_valid_hex_key(&trimmed) {
            normalized.insert(normalize_db_key(&k), Zeroizing::new(trimmed));
        }
    }
    if normalized.is_empty() {
        bail!("all_keys.json contained no valid 64-hex SQLCipher keys");
    }
    Ok(normalized)
}

/// Candidate account discovered from the user's local `~/.chatlog/chatlog.json`.
#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ChatlogAccountCandidate {
    pub account: String,
    pub platform: String,
    pub version: i32,
    pub full_version: String,
    pub data_dir: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keys_file: Option<String>,
    pub has_data_key: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub work_dir: Option<String>,
    pub is_last_account: bool,
}

/// Result of scanning the local machine for a `chatlog` configuration file.
#[derive(Debug, Clone, Default, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ChatlogConfigDiscovery {
    pub found: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_account: Option<String>,
    pub accounts: Vec<ChatlogAccountCandidate>,
}

#[derive(Debug, Deserialize, Default)]
struct RawChatlogConfig {
    #[serde(default)]
    last_account: String,
    #[serde(default)]
    accounts: Vec<RawChatlogAccount>,
}

#[derive(Debug, Deserialize, Default)]
struct RawChatlogAccount {
    #[serde(default)]
    account: String,
    #[serde(default)]
    platform: String,
    #[serde(default)]
    version: i32,
    #[serde(default)]
    full_version: String,
    #[serde(default)]
    data_dir: String,
    #[serde(default)]
    data_key: String,
    #[serde(default)]
    img_key: String,
    #[serde(default)]
    work_dir: String,
    #[serde(default)]
    hook_paused: bool,
    #[serde(default)]
    hook_native_targets: String,
    #[serde(default)]
    hook_keywords: String,
    #[serde(default)]
    hook_keyword_mode: String,
    #[serde(default)]
    hook_effective_at: i64,
    #[serde(default)]
    hook_notify_mode: String,
    #[serde(default)]
    hook_post_url: String,
    #[serde(default)]
    hook_before_count: i32,
    #[serde(default)]
    hook_after_count: i32,
    #[serde(default)]
    hook_forward_all: bool,
    #[serde(default)]
    hook_forward_contacts: String,
    #[serde(default)]
    hook_forward_chatrooms: String,
}

/// Whether a WeChat 4.x account/folder identifier belongs to `own_username`.
/// Matches exact IDs or WeChat 4.x `<wxid>_<4hex>` directory suffixes (in either direction).
pub fn matches_wechat_account_id(own_username: &str, candidate: &str) -> bool {
    let own = own_username.trim();
    let cand = candidate.trim();
    !own.is_empty()
        && !cand.is_empty()
        && (own == cand || has_wcdb_hex_suffix(cand, own) || has_wcdb_hex_suffix(own, cand))
}

fn has_wcdb_hex_suffix(full: &str, base: &str) -> bool {
    full.strip_prefix(base)
        .and_then(|rest| rest.strip_prefix('_'))
        .is_some_and(|suffix| suffix.len() == 4 && suffix.bytes().all(|b| b.is_ascii_hexdigit()))
}

fn chatlog_account_matches_own(own_username: &str, acct: &RawChatlogAccount) -> bool {
    matches_wechat_account_id(own_username, &acct.account)
        || normalize_chatlog_account_dir(&acct.data_dir)
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|name| matches_wechat_account_id(own_username, name))
}

/// Discovered MCP, Keyword Push, Remote Access, and LLM settings from `~/.chatlog/`.
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct ChatlogExtraConfig {
    pub found: bool,
    pub config_dir: Option<String>,
    pub matched_account: Option<String>,
    pub mcp_enabled: Option<bool>,
    pub mcp_writes: Option<bool>,
    pub mcp_token: Option<String>,
    pub mcp_remote_enabled: Option<bool>,
    pub mcp_remote_token: Option<String>,
    pub mcp_remote_origin: Option<String>,
    pub hook_paused: Option<bool>,
    pub hook_native_targets: Option<String>,
    pub hook_keywords: Option<String>,
    pub hook_keyword_mode: Option<String>,
    pub hook_effective_at: Option<i64>,
    pub hook_notify_mode: Option<String>,
    pub hook_post_url: Option<String>,
    pub hook_before_count: Option<i32>,
    pub hook_after_count: Option<i32>,
    pub hook_forward_all: Option<bool>,
    pub hook_forward_contacts: Option<String>,
    pub hook_forward_chatrooms: Option<String>,
    pub deepseek_api_key: Option<String>,
    pub deepseek_model: Option<String>,
}

/// Auto-read MCP settings (`mcp/<sha256(account)>.json`), remote access HTTPS origin
/// (`remote-access/*.json`), keyword push (`hook_*` in `chatlog.json`), and DeepSeek key
/// (if present) from the user's local `~/.chatlog/` directory.
pub fn discover_local_chatlog_extra_config(own_username: Option<&str>) -> ChatlogExtraConfig {
    let Some(config_path) = default_local_chatlog_config_path() else {
        return ChatlogExtraConfig::default();
    };
    discover_chatlog_extra_config_at(&config_path, own_username)
}

pub fn discover_chatlog_extra_config_at(
    config_path: &Path,
    own_username: Option<&str>,
) -> ChatlogExtraConfig {
    use sha2::Digest;
    let mut out = ChatlogExtraConfig::default();
    let Some(own) = own_username.map(str::trim).filter(|s| !s.is_empty()) else {
        return out;
    };
    let Some(config_dir) = config_path.parent() else {
        return out;
    };
    let Ok(raw_text) = fs::read_to_string(config_path) else {
        return out;
    };
    let Ok(cfg) = serde_json::from_str::<RawChatlogConfig>(&raw_text) else {
        return out;
    };
    let Some(acct) = cfg
        .accounts
        .iter()
        .find(|a| chatlog_account_matches_own(own, a))
    else {
        return out;
    };
    out.found = true;
    out.config_dir = Some(config_dir.display().to_string());
    out.matched_account = Some(acct.account.clone());
    out.hook_paused = Some(acct.hook_paused);
    out.hook_native_targets = Some(acct.hook_native_targets.clone());
    out.hook_keywords = Some(acct.hook_keywords.clone());
    out.hook_keyword_mode = Some(if acct.hook_keyword_mode.trim().is_empty() {
        "text".into()
    } else {
        acct.hook_keyword_mode.clone()
    });
    out.hook_effective_at = Some(acct.hook_effective_at);
    out.hook_notify_mode = Some(if acct.hook_notify_mode.trim().is_empty() {
        "post".into()
    } else {
        acct.hook_notify_mode.clone()
    });
    out.hook_post_url = Some(acct.hook_post_url.clone());
    out.hook_before_count = Some(acct.hook_before_count);
    out.hook_after_count = Some(acct.hook_after_count);
    out.hook_forward_all = Some(acct.hook_forward_all);
    out.hook_forward_contacts = Some(acct.hook_forward_contacts.clone());
    out.hook_forward_chatrooms = Some(acct.hook_forward_chatrooms.clone());

    if !acct.account.is_empty() {
        let hash = format!("{:x}", sha2::Sha256::digest(acct.account.as_bytes()));
        let mcp_file = config_dir.join("mcp").join(format!("{hash}.json"));
        if let Ok(mcp_raw) = fs::read_to_string(&mcp_file) {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&mcp_raw) {
                out.mcp_enabled = v.get("enabled").and_then(|x| x.as_bool());
                out.mcp_writes = v.get("writes").and_then(|x| x.as_bool());
                out.mcp_token = v
                    .get("token")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned);
                out.mcp_remote_enabled = v.get("remote_enabled").and_then(|x| x.as_bool());
                out.mcp_remote_token = v
                    .get("remote_token")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned);
                out.mcp_remote_origin = v
                    .get("remote_origin")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned);
            }
        }
    }

    if out.mcp_remote_origin.is_none() {
        for cand in [
            config_dir.join("remote-access").join("config.json"),
            config_dir.join("remote-access.json"),
        ] {
            if let Ok(raw) = fs::read_to_string(&cand) {
                if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                    if let Some(u) = v
                        .get("public_url")
                        .or_else(|| v.get("publicUrl"))
                        .or_else(|| v.get("origin"))
                        .and_then(|x| x.as_str())
                        .map(str::trim)
                        .filter(|s| s.starts_with("https://"))
                    {
                        out.mcp_remote_origin = Some(u.trim_end_matches('/').to_owned());
                        break;
                    }
                }
            }
        }
    }

    for cand in [
        config_dir.join("ai-takeover").join("config.json"),
        config_dir.join("deepseek.json"),
        config_dir.join("models").join("deepseek.json"),
        config_dir.join("ai").join("deepseek.json"),
    ] {
        if let Ok(raw) = fs::read_to_string(&cand) {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                if let Some(k) = v
                    .get("hy_memory_api_key")
                    .or_else(|| v.get("api_key"))
                    .or_else(|| v.get("apiKey"))
                    .or_else(|| v.get("key"))
                    .and_then(|x| x.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    out.deepseek_api_key = Some(k.to_owned());
                    out.deepseek_model = v
                        .get("hy_memory")
                        .and_then(|m| m.get("model"))
                        .or_else(|| v.get("model"))
                        .and_then(|x| x.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned);
                    break;
                }
            }
        }
    }

    out
}

/// Look up the WeChat 4.x `img_key` (16-byte AES key for V4 Format 2 `.dat` images)
/// from local `~/.chatlog/chatlog.json` matching `native_data_dir`.
pub fn discover_img_key_for_data_dir(native_data_dir: &Path) -> Option<Zeroizing<String>> {
    let config_path = default_local_chatlog_config_path()?;
    discover_img_key_at(&config_path, native_data_dir)
}

fn discover_img_key_at(config_path: &Path, native_data_dir: &Path) -> Option<Zeroizing<String>> {
    let target = normalize_chatlog_account_dir(native_data_dir.to_str()?);
    if target.as_os_str().is_empty() {
        return None;
    }
    let raw_text = Zeroizing::new(fs::read_to_string(config_path).ok()?);
    let cfg: RawChatlogConfig = serde_json::from_str(&raw_text).ok()?;
    let target_name = target.file_name().and_then(|n| n.to_str());
    cfg.accounts.iter().find_map(|acct| {
        let key = acct.img_key.trim();
        let cand = normalize_chatlog_account_dir(&acct.data_dir);
        (key.len() >= 16
            && (cand == target
                || target_name.is_some_and(|name| matches_wechat_account_id(&acct.account, name))))
        .then(|| Zeroizing::new(key.to_owned()))
    })
}

fn normalize_chatlog_account_dir(raw: &str) -> PathBuf {
    let trimmed = raw.trim();
    let p = PathBuf::from(trimmed);
    if p.file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|n| n.eq_ignore_ascii_case("db_storage"))
    {
        if let Some(parent) = p.parent() {
            return parent.to_path_buf();
        }
    }
    p
}

fn find_keys_file_for_chatlog_account(
    account_dir: &Path,
    work_dir: &str,
    config_dir: &Path,
) -> Option<PathBuf> {
    let shared = config_dir.join("all_keys.json");
    let shared_target = fs::canonicalize(&shared).ok();
    let work_keys = Some(work_dir.trim())
        .filter(|w| !w.is_empty())
        .map(|w| Path::new(w).join("all_keys.json"));
    for candidate in [Some(account_dir.join("all_keys.json")), work_keys]
        .into_iter()
        .flatten()
    {
        // An account's work_dir can itself point to the shared Chatlog directory.
        if candidate.is_file()
            && shared_target
                .as_ref()
                .is_none_or(|target| fs::canonicalize(&candidate).is_ok_and(|p| p != *target))
        {
            return Some(candidate);
        }
    }
    (shared.is_file()
        && shared_keys_match_db_storage(&shared, &account_dir.join("db_storage")).unwrap_or(false))
    .then_some(shared)
}

fn shared_keys_match_db_storage(keys_path: &Path, db_storage: &Path) -> std::io::Result<bool> {
    match fs::symlink_metadata(db_storage) {
        Ok(metadata) if metadata.is_dir() => {}
        Ok(_) => return Ok(false),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(true),
        Err(err) => return Err(err),
    }

    let mut dirs = vec![db_storage.to_path_buf()];
    let mut has_db = false;
    let mut keys = None;
    while let Some(dir) = dirs.pop() {
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            let path = entry.path();
            let kind = entry.file_type()?;
            if kind.is_dir() {
                dirs.push(path);
            } else if path.extension().is_some_and(|ext| ext == "db") {
                has_db = true;
                if !kind.is_file() {
                    continue;
                }
                let Some(keys) = keys.get_or_insert_with(|| load_all_keys_json(keys_path).ok())
                else {
                    return Ok(false);
                };
                let rel = path.strip_prefix(db_storage).ok().and_then(Path::to_str);
                if rel
                    .and_then(|rel| keys.get(&normalize_db_key(rel)))
                    .is_some_and(|key| verify_wcdb_first_page(&path, key).unwrap_or(false))
                {
                    return Ok(true);
                }
            }
        }
    }
    Ok(!has_db)
}

/// Locate `$CHATLOG_DIR/chatlog.json` or `$HOME/.chatlog/chatlog.json`.
pub fn default_local_chatlog_config_path() -> Option<PathBuf> {
    if let Ok(dir) = std::env::var("CHATLOG_DIR") {
        let trimmed = dir.trim();
        if !trimmed.is_empty() {
            let p = PathBuf::from(trimmed).join("chatlog.json");
            if p.is_file() {
                return Some(p);
            }
        }
    }
    let home = std::env::var_os("HOME").map(PathBuf::from)?;
    let p = home.join(".chatlog").join("chatlog.json");
    if p.is_file() {
        Some(p)
    } else {
        None
    }
}

/// Discover local `chatlog` configuration. Without an account identity, returns no entries.
pub fn discover_local_chatlog_config() -> ChatlogConfigDiscovery {
    discover_local_chatlog_config_for(None)
}

/// Discover local `chatlog` configuration for the current WeChat account.
pub fn discover_local_chatlog_config_for(own_username: Option<&str>) -> ChatlogConfigDiscovery {
    if own_username.is_none_or(|own| own.trim().is_empty()) {
        return ChatlogConfigDiscovery::default();
    }
    default_local_chatlog_config_path().map_or_else(ChatlogConfigDiscovery::default, |path| {
        discover_local_chatlog_config_at_for(&path, own_username)
    })
}

/// Discover configuration at `config_path`. Without an account identity, returns no entries.
pub fn discover_local_chatlog_config_at(config_path: &Path) -> ChatlogConfigDiscovery {
    discover_local_chatlog_config_at_for(config_path, None)
}

/// Resolve data directories and key files at `config_path` for the current WeChat account only.
pub fn discover_local_chatlog_config_at_for(
    config_path: &Path,
    own_username: Option<&str>,
) -> ChatlogConfigDiscovery {
    let Some(own) = own_username.map(str::trim).filter(|s| !s.is_empty()) else {
        return ChatlogConfigDiscovery::default();
    };
    let Ok(raw_text) = fs::read_to_string(config_path) else {
        return ChatlogConfigDiscovery::default();
    };
    let mut out = ChatlogConfigDiscovery {
        config_path: Some(config_path.display().to_string()),
        ..Default::default()
    };
    let Ok(cfg) = serde_json::from_str::<RawChatlogConfig>(&raw_text) else {
        return out;
    };
    let config_dir = config_path.parent().unwrap_or_else(|| Path::new("."));
    let last = cfg.last_account.trim();
    out.accounts = cfg
        .accounts
        .into_iter()
        .filter(|a| !a.data_dir.trim().is_empty() && chatlog_account_matches_own(own, a))
        .map(|a| {
            let account_dir = normalize_chatlog_account_dir(&a.data_dir);
            let keys_file = find_keys_file_for_chatlog_account(&account_dir, &a.work_dir, config_dir)
                .map(|p| p.display().to_string());
            let has_data_key = is_valid_hex_key(&a.data_key);
            let is_last = !last.is_empty() && last == a.account.trim();
            ChatlogAccountCandidate {
                account: a.account,
                platform: a.platform,
                version: a.version,
                full_version: a.full_version,
                data_dir: account_dir.display().to_string(),
                keys_file,
                has_data_key,
                work_dir: if a.work_dir.trim().is_empty() {
                    None
                } else {
                    Some(a.work_dir.trim().to_owned())
                },
                is_last_account: is_last,
            }
        })
        .collect();
    out.found = !out.accounts.is_empty();
    out.last_account = out
        .accounts
        .iter()
        .any(|a| a.is_last_account)
        .then(|| last.to_owned());
    out
}

/// Import and reuse the user's local `~/.chatlog/chatlog.json` into a `WcdbSyncConfig`.
///
/// Reuses an existing `all_keys.json` directly when present; otherwise validates
/// `data_key` from `chatlog.json` against `db_storage/**/*.db` and materializes a
/// private `wcdb_all_keys.json` under the account's `agent/` directory.
pub fn import_from_local_chatlog(
    store_root: &Path,
    account_id: &str,
    requested_chatlog_account: Option<&str>,
    own_username: Option<&str>,
) -> Result<crate::store::WcdbSyncConfig> {
    let config_path = default_local_chatlog_config_path()
        .context("local chatlog.json not found under $CHATLOG_DIR or ~/.chatlog")?;
    import_from_chatlog_config_at(
        &config_path,
        store_root,
        account_id,
        requested_chatlog_account,
        own_username,
    )
}

pub fn import_from_chatlog_config_at(
    config_path: &Path,
    store_root: &Path,
    account_id: &str,
    requested_chatlog_account: Option<&str>,
    own_username: Option<&str>,
) -> Result<crate::store::WcdbSyncConfig> {
    let Some(own) = own_username.map(str::trim).filter(|s| !s.is_empty()) else {
        bail!("current account username is unknown; chatlog config can only be imported for the same account");
    };
    let raw_text = Zeroizing::new(
        fs::read_to_string(config_path)
            .with_context(|| format!("failed to read {}", config_path.display()))?,
    );
    let cfg: RawChatlogConfig =
        serde_json::from_str(&raw_text).context("failed to parse local chatlog.json")?;
    let config_dir = config_path.parent().unwrap_or_else(|| Path::new("."));

    let candidates: Vec<&RawChatlogAccount> = cfg
        .accounts
        .iter()
        .filter(|a| !a.data_dir.trim().is_empty() && chatlog_account_matches_own(own, a))
        .collect();
    if candidates.is_empty() {
        bail!("no matching chatlog account found for '{}'", own);
    }

    let chosen = if let Some(req) = requested_chatlog_account
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let Some(acct) = candidates
            .iter()
            .copied()
            .find(|a| matches_wechat_account_id(req, &a.account))
        else {
            bail!(
                "requested chatlog account '{}' does not match current account '{}'",
                req,
                own
            );
        };
        acct
    } else {
        let last = cfg.last_account.trim();
        candidates
            .iter()
            .copied()
            .find(|a| !last.is_empty() && a.account.trim() == last)
            .or_else(|| {
                candidates
                    .iter()
                    .copied()
                    .find(|a| a.platform.eq_ignore_ascii_case("darwin"))
            })
            .unwrap_or(candidates[0])
    };

    let account_dir = normalize_chatlog_account_dir(&chosen.data_dir);
    let keys_path = if let Some(existing) = find_keys_file_for_chatlog_account(
        &account_dir,
        &chosen.work_dir,
        config_dir,
    ) {
        existing
    } else if is_valid_hex_key(&chosen.data_key) {
        let key_hex = Zeroizing::new(chosen.data_key.trim().to_lowercase());
        let db_storage = account_dir.join("db_storage");
        let mut matched: BTreeMap<String, Zeroizing<String>> = BTreeMap::new();
        if db_storage.is_dir() {
            collect_dbs_matching_single_key(&db_storage, &db_storage, &key_hex, &mut matched)?;
        }
        if matched.is_empty() {
            matched.insert("message/message_0.db".to_owned(), key_hex);
        }
        let target = store_root
            .join("accounts")
            .join(account_id)
            .join("agent")
            .join("wcdb_all_keys.json");
        save_all_keys_json(&target, &matched)?;
        target
    } else {
        bail!(
            "chatlog account '{}' has neither all_keys.json nor a valid 64-hex data_key",
            chosen.account
        );
    };

    let img_key = chosen.img_key.trim();
    if img_key.len() >= 16 {
        crate::image_key::import_image_key(store_root, account_id, &account_dir, img_key)?;
    }

    Ok(crate::store::WcdbSyncConfig {
        enabled: true,
        native_data_dir: account_dir.display().to_string(),
        keys_file: keys_path.display().to_string(),
        poll_interval_ms: 1000,
    })
}

fn collect_dbs_matching_single_key(
    root: &Path,
    dir: &Path,
    key_hex: &Zeroizing<String>,
    out: &mut BTreeMap<String, Zeroizing<String>>,
) -> Result<()> {
    let Ok(entries) = fs::read_dir(dir) else {
        return Ok(());
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_dbs_matching_single_key(root, &path, key_hex, out)?;
        } else if path.extension().and_then(|e| e.to_str()) == Some("db") {
            if verify_wcdb_first_page(&path, key_hex).unwrap_or(false) {
                if let Ok(rel) = path.strip_prefix(root) {
                    if let Some(rel_str) = rel.to_str() {
                        out.insert(normalize_db_key(rel_str), key_hex.clone());
                    }
                }
            }
        }
    }
    Ok(())
}

/// Persist verified per-database keys atomically with owner-only `0600` permissions.
pub fn save_all_keys_json(path: &Path, keys: &BTreeMap<String, Zeroizing<String>>) -> Result<()> {
    let parent = path.parent().context("keys file needs a parent directory")?;
    wechat_platform::private_dir(parent)?;
    let plain_map: BTreeMap<&str, &str> = keys
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let payload = Zeroizing::new(serde_json::to_vec_pretty(&plain_map)?);
    let mut tmp = wechat_platform::private_tempfile_in(parent, ".wcdb-keys-")?;
    use std::io::Write;
    tmp.write_all(&payload)?;
    tmp.as_file().sync_all()?;
    tmp.persist(path).map_err(|e| e.error)?;
    wechat_platform::sync_dir(parent)?;
    Ok(())
}

/// Verify a 32-byte raw SQLCipher 4 key (64 hex chars) or passphrase against the first
/// 4096-byte page of a WCDB 4.x database without opening SQLite.
pub fn verify_wcdb_first_page(db_path: &Path, key_hex: &str) -> Result<bool> {
    let key_bytes = Zeroizing::new(hex::decode(key_hex.trim())?);
    if key_bytes.len() != 32 {
        return Ok(false);
    }
    let mut file = fs::File::open(db_path)?;
    let mut page = [0u8; WCDB_PAGE_SIZE];
    if file.read_exact(&mut page).is_err() {
        return Ok(false);
    }
    let salt: [u8; 16] = page[..16].try_into().unwrap();
    // Try both: (1) key_bytes as raw SQLCipher encryption key, (2) PBKDF2-derived key.
    if verify_page_hmac(&page, &key_bytes, &salt) {
        return Ok(true);
    }
    let mut derived = Zeroizing::new([0u8; 32]);
    pbkdf2::pbkdf2_hmac::<Sha512>(&key_bytes, &salt, WCDB_KDF_ITERATIONS, &mut *derived);
    Ok(verify_page_hmac(&page, &*derived, &salt))
}

/// Count local databases and verify their mapped keys, without trying keys
/// against databases they are not mapped to.
pub fn inspect_wcdb_keys_coverage(data_dir: &Path, keys_file: Option<&Path>) -> (usize, usize) {
    let keys = keys_file
        .and_then(|path| load_all_keys_json(path).ok())
        .unwrap_or_default();
    inspect_database_coverage(data_dir, &keys)
}

pub(crate) fn inspect_database_coverage(
    data_dir: &Path,
    keys: &BTreeMap<String, Zeroizing<String>>,
) -> (usize, usize) {
    let storage = data_dir.join("db_storage");
    if !fs::symlink_metadata(&storage).is_ok_and(|meta| meta.is_dir()) {
        return (0, 0);
    }
    let mut dirs = vec![storage.clone()];
    let (mut verified, mut total) = (0, 0);
    while let Some(dir) = dirs.pop() {
        let Ok(entries) = fs::read_dir(dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            let path = entry.path();
            if kind.is_dir() {
                dirs.push(path);
            } else if kind.is_file() && path.extension().is_some_and(|ext| ext == "db") {
                total += 1;
                let key = path
                    .strip_prefix(&storage)
                    .ok()
                    .and_then(Path::to_str)
                    .and_then(|rel| keys.get(&normalize_db_key(rel)));
                if key.is_some_and(|key| verify_wcdb_first_page(&path, key).unwrap_or(false)) {
                    verified += 1;
                }
            }
        }
    }
    (verified, total)
}

fn verify_page_hmac(page: &[u8; WCDB_PAGE_SIZE], enc_key: &[u8], salt: &[u8; 16]) -> bool {
    let hmac_salt = salt.map(|b| b ^ 0x3a);
    let mut hmac_key = Zeroizing::new([0u8; 32]);
    pbkdf2::pbkdf2_hmac::<Sha512>(enc_key, &hmac_salt, 2, &mut *hmac_key);
    let Ok(mut mac) = Hmac::<Sha512>::new_from_slice(&*hmac_key) else {
        return false;
    };
    let hmac_offset = WCDB_PAGE_SIZE - HMAC_SIZE;
    // SQLCipher 4 authenticates bytes [16 .. page_size - reserve_size + 16] (payload + IV)
    // followed by 4-byte little-endian page number (1 for page 1).
    let mac_end = WCDB_PAGE_SIZE - RESERVE_SIZE + 16;
    mac.update(&page[16..mac_end]);
    mac.update(&1u32.to_le_bytes());
    mac.verify_slice(&page[hmac_offset..]).is_ok()
}

/// Discover macOS WeChat 4.x account directories under the standard container path:
/// `~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/*`
#[cfg(target_os = "macos")]
pub fn discover_macos_wechat_data_dirs() -> Vec<PathBuf> {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return Vec::new();
    };
    let root = home.join("Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files");
    let Ok(entries) = fs::read_dir(&root) else {
        return Vec::new();
    };
    let mut dirs = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() && path.join("db_storage").is_dir() {
            dirs.push(path);
        }
    }
    dirs.sort();
    dirs
}

#[cfg(not(target_os = "macos"))]
pub fn discover_macos_wechat_data_dirs() -> Vec<PathBuf> {
    Vec::new()
}

/// Embedded Frida JavaScript hook mirroring `chatlog_alpha-private`'s macOS
/// `CCKeyDerivationPBKDF` key capture for WeChat 4.1.8+.
pub const MACOS_FRIDA_KEY_SCRIPT: &str = r#"
'use strict';
const fn = Module.findExportByName('libcommonCrypto.dylib', 'CCKeyDerivationPBKDF')
  || Module.findExportByName(null, 'CCKeyDerivationPBKDF');
if (fn) {
  Interceptor.attach(fn, {
    onEnter(args) {
      this.passPtr = args[1];
      this.passLen = args[2].toInt32();
      this.saltPtr = args[3];
      this.saltLen = args[4].toInt32();
      this.rounds = args[6].toInt32();
      this.outPtr = args[7];
      this.outLen = args[8].toInt32();
    },
    onLeave(retval) {
      if (retval.toInt32() !== 0) return;
      if (this.rounds === 256000 && this.outLen === 32 && this.saltLen === 16) {
        const keyHex = Array.from(new Uint8Array(this.outPtr.readByteArray(32)))
          .map(b => b.toString(16).padStart(2, '0')).join('');
        const saltHex = Array.from(new Uint8Array(this.saltPtr.readByteArray(16)))
          .map(b => b.toString(16).padStart(2, '0')).join('');
        console.log('WCDB_KEY:' + saltHex + ':' + keyHex);
      }
    }
  });
}
"#;

/// Run macOS Frida key extraction against WeChat.app and match captured keys against
/// every `.db` file under `data_dir/db_storage`, writing verified keys to `output_keys_path`.
#[cfg(target_os = "macos")]
pub fn extract_keys_via_frida_macos(
    wechat_app_binary: &Path,
    data_dir: &Path,
    output_keys_path: &Path,
    timeout_secs: u64,
) -> Result<KeyExtractResult> {
    let frida_bin = ["frida", "/opt/homebrew/bin/frida", "/usr/local/bin/frida"]
        .into_iter()
        .find(|cand| {
            Command::new(cand)
                .arg("--version")
                .output()
                .is_ok_and(|o| o.status.success())
        })
        .context("frida CLI not found; install with `pip3 install frida-tools` or import an existing all_keys.json")?;

    let script_dir = output_keys_path
        .parent()
        .context("output keys path needs a parent directory")?;
    wechat_platform::private_dir(script_dir)?;
    let script_file = script_dir.join(".wcdb-frida-extract.js");
    fs::write(&script_file, MACOS_FRIDA_KEY_SCRIPT)?;

    let output = Command::new(frida_bin)
        .args([
            "-f",
            wechat_app_binary
                .to_str()
                .context("WeChat binary path must be UTF-8")?,
            "-l",
            script_file
                .to_str()
                .context("Frida script path must be UTF-8")?,
            "--no-pause",
            "-q",
            "-t",
            &timeout_secs.clamp(10, 180).to_string(),
        ])
        .output()
        .context("failed to launch frida for WCDB key extraction")?;
    let _ = fs::remove_file(&script_file);

    let stdout = String::from_utf8_lossy(&output.stdout);
    let mut salt_to_key: BTreeMap<String, Zeroizing<String>> = BTreeMap::new();
    for line in stdout.lines() {
        if let Some(rest) = line.strip_prefix("WCDB_KEY:") {
            if let Some((salt_hex, key_hex)) = rest.split_once(':') {
                if salt_hex.len() == 32 && key_hex.len() == 64 {
                    salt_to_key.insert(salt_hex.to_lowercase(), Zeroizing::new(key_hex.to_lowercase()));
                }
            }
        }
    }
    if salt_to_key.is_empty() {
        bail!("no WCDB keys captured from Frida session; ensure WeChat logged in within the timeout");
    }

    let db_storage = data_dir.join("db_storage");
    let mut verified_keys: BTreeMap<String, Zeroizing<String>> = BTreeMap::new();
    collect_and_match_db_keys(&db_storage, &db_storage, &salt_to_key, &mut verified_keys)?;
    if verified_keys.is_empty() {
        bail!("captured keys did not match any database under db_storage");
    }
    save_all_keys_json(output_keys_path, &verified_keys)?;
    Ok(KeyExtractResult {
        data_dir: data_dir.display().to_string(),
        keys_file: output_keys_path.display().to_string(),
        verified_databases: verified_keys.len(),
        method: "frida_cckeyderivationpbkdf".into(),
    })
}

#[cfg(not(target_os = "macos"))]
pub fn extract_keys_via_frida_macos(
    _wechat_app_binary: &Path,
    _data_dir: &Path,
    _output_keys_path: &Path,
    _timeout_secs: u64,
) -> Result<KeyExtractResult> {
    bail!("macOS Frida WCDB key extraction is only supported on macOS");
}

#[cfg(target_os = "macos")]
fn collect_and_match_db_keys(
    root: &Path,
    dir: &Path,
    salt_to_key: &BTreeMap<String, Zeroizing<String>>,
    out: &mut BTreeMap<String, Zeroizing<String>>,
) -> Result<()> {
    let Ok(entries) = fs::read_dir(dir) else {
        return Ok(());
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_and_match_db_keys(root, &path, salt_to_key, out)?;
        } else if path.extension().and_then(|e| e.to_str()) == Some("db") {
            let mut file = match fs::File::open(&path) {
                Ok(f) => f,
                Err(_) => continue,
            };
            let mut salt = [0u8; 16];
            if file.read_exact(&mut salt).is_err() {
                continue;
            }
            let salt_hex = hex::encode(salt);
            if let Some(key_hex) = salt_to_key.get(&salt_hex) {
                if verify_wcdb_first_page(&path, key_hex).unwrap_or(false) {
                    if let Ok(rel) = path.strip_prefix(root) {
                        if let Some(rel_str) = rel.to_str() {
                            out.insert(normalize_db_key(rel_str), key_hex.clone());
                        }
                    }
                }
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use sha2::{Digest, Sha256};

    #[test]
    fn wechat_account_ids_match_exactly_or_by_one_hex_suffix() {
        assert!(matches_wechat_account_id(" wxid_abc ", "wxid_abc"));
        assert!(matches_wechat_account_id("wxid_abc", "wxid_abc_0aF9"));
        assert!(matches_wechat_account_id("wxid_abc_0aF9", "wxid_abc"));
        assert!(!matches_wechat_account_id("wxid_abc_1234", "wxid_abc_5678"));
        assert!(!matches_wechat_account_id("wxid_abc", "wxid_other_1234"));
        assert!(!matches_wechat_account_id("wxid_abc", "wxid_abcdef"));
        assert!(!matches_wechat_account_id("wxid_abc", "wxid_abc_g123"));
        assert!(!matches_wechat_account_id("", "wxid_abc"));
        assert!(!matches_wechat_account_id("wxid_abc", " "));
        assert!(!matches_wechat_account_id("", ""));
    }

    #[test]
    fn chatlog_account_matches_normalized_data_dir_basename_only() {
        let account = RawChatlogAccount {
            account: "local-label".into(),
            data_dir: "/wxid_other/wxid_a_1111/db_storage/".into(),
            ..Default::default()
        };
        assert!(chatlog_account_matches_own("wxid_a", &account));
        assert!(!chatlog_account_matches_own("wxid_other", &account));
    }

    #[test]
    fn chatlog_reads_and_imports_only_the_current_account() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        let cfg = root.join("chatlog.json");
        let a = root.join("wxid_a_1111");
        let b = root.join("wxid_b_2222");
        let a_keys = a.join("all_keys.json");
        let data_keys = json!({"message/message_0.db": "a".repeat(64)}).to_string();
        for dir in [&a, &b] {
            fs::create_dir(dir).unwrap();
            fs::write(dir.join("all_keys.json"), &data_keys).unwrap();
        }
        fs::write(
            &cfg,
            json!({
                "last_account": "wxid_b_2222",
                "accounts": [
                    {
                        "account": "wxid_b_2222", "platform": "darwin", "data_dir": b,
                        "hook_keywords": "beta", "img_key": "bbbbbbbbbbbbbbbb"
                    },
                    {
                        "account": "wxid_a_1111", "platform": "darwin",
                        "data_dir": a.join("db_storage"),
                        "hook_keywords": "alpha", "img_key": "aaaaaaaaaaaaaaaa"
                    }
                ]
            })
            .to_string(),
        )
        .unwrap();
        let mcp = root.join("mcp");
        fs::create_dir(&mcp).unwrap();
        for (account, token) in [("wxid_a_1111", "fixture-a"), ("wxid_b_2222", "fixture-b")] {
            let hash = format!("{:x}", Sha256::digest(account.as_bytes()));
            fs::write(
                mcp.join(format!("{hash}.json")),
                json!({"enabled": true, "token": token}).to_string(),
            )
            .unwrap();
        }
        fs::write(
            root.join("remote-access.json"),
            json!({"public_url": "https://example.invalid/"}).to_string(),
        )
        .unwrap();
        fs::write(
            root.join("deepseek.json"),
            json!({"api_key": "fixture-deepseek", "model": "fixture-model"}).to_string(),
        )
        .unwrap();

        let discovery = discover_local_chatlog_config_at_for(&cfg, Some("wxid_a"));
        assert!(discovery.found);
        assert_eq!(discovery.accounts.len(), 1);
        assert_eq!(discovery.accounts[0].account, "wxid_a_1111");
        assert!(!discovery.accounts[0].is_last_account);
        assert!(discovery.last_account.is_none());
        let discovery = discover_local_chatlog_config_at_for(&cfg, Some("wxid_b"));
        assert_eq!(discovery.last_account.as_deref(), Some("wxid_b_2222"));
        assert!(discovery.accounts[0].is_last_account);

        let import = |req, own| import_from_chatlog_config_at(&cfg, root, "agent", req, own);
        for req in [None, Some(" wxid_a "), Some("  ")] {
            let imported = import(req, Some("wxid_a")).unwrap();
            assert_eq!(Path::new(&imported.native_data_dir), a);
            assert_eq!(Path::new(&imported.keys_file), a_keys);
        }
        let image_key = crate::image_key::load_saved_image_key(root, "agent").unwrap();
        assert_eq!(image_key.img_key.as_str(), "aaaaaaaaaaaaaaaa");
        assert_eq!(Path::new(&image_key.data_dir), a);
        assert_eq!(
            import(Some("wxid_b_2222"), Some("wxid_a"))
                .unwrap_err()
                .to_string(),
            "requested chatlog account 'wxid_b_2222' does not match current account 'wxid_a'"
        );
        assert_eq!(
            import(None, Some("wxid_c")).unwrap_err().to_string(),
            "no matching chatlog account found for 'wxid_c'"
        );
        for own in [None, Some(" ")] {
            assert_eq!(
                import(None, own).unwrap_err().to_string(),
                "current account username is unknown; chatlog config can only be imported for the same account"
            );
        }

        let extras = discover_chatlog_extra_config_at(&cfg, Some("wxid_a"));
        assert!(extras.found);
        assert_eq!(extras.matched_account.as_deref(), Some("wxid_a_1111"));
        assert_eq!(extras.hook_keywords.as_deref(), Some("alpha"));
        assert_eq!(extras.mcp_token.as_deref(), Some("fixture-a"));
        assert_eq!(
            extras.mcp_remote_origin.as_deref(),
            Some("https://example.invalid")
        );
        assert_eq!(extras.deepseek_api_key.as_deref(), Some("fixture-deepseek"));
        for own in [Some("wxid_c"), None, Some(" ")] {
            let discovery = discover_local_chatlog_config_at_for(&cfg, own);
            assert!(!discovery.found);
            assert!(discovery.accounts.is_empty());
            assert!(discovery.last_account.is_none());
            assert_eq!(
                discovery.config_path.as_deref(),
                (own == Some("wxid_c")).then(|| cfg.to_str().unwrap())
            );
            assert_eq!(
                serde_json::to_value(discover_chatlog_extra_config_at(&cfg, own)).unwrap(),
                serde_json::to_value(ChatlogExtraConfig::default()).unwrap()
            );
        }

        let img_key = |dir: &Path| discover_img_key_at(&cfg, dir).map(|key| key.to_string());
        assert_eq!(img_key(&a).as_deref(), Some("aaaaaaaaaaaaaaaa"));
        assert_eq!(
            img_key(&root.join("moved/wxid_b")).as_deref(),
            Some("bbbbbbbbbbbbbbbb")
        );
        assert!(img_key(&a.join("wxid_c_3333")).is_none());
        assert!(img_key(&root.join("wxid_c_3333")).is_none());
    }

    #[test]
    fn shared_chatlog_keys_need_a_matching_database_unless_the_account_has_none() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        let account = root.join("wxid_a_1111");
        let message = account.join("db_storage/message");
        fs::create_dir_all(&message).unwrap();
        let shared = root.join("all_keys.json");
        let matching = "a".repeat(64);
        let wrong = "b".repeat(64);
        let write_keys = |path: &Path, db: &str, key: &str| {
            fs::write(path, json!({db: key}).to_string()).unwrap();
        };
        let find = |work_dir: &str| find_keys_file_for_chatlog_account(&account, work_dir, root);
        write_keys(&shared, "message/message_0.db", &wrong);
        assert_eq!(find(""), Some(shared.clone()));

        let db = message.join("message_0.db");
        {
            let conn = rusqlite::Connection::open(&db).unwrap();
            conn.execute_batch(&format!(
                r#"PRAGMA key = "x'{matching}'"; CREATE TABLE fixture (id INTEGER);"#
            ))
            .unwrap();
        }
        assert!(find("").is_none());
        assert!(find(root.to_str().unwrap()).is_none());

        write_keys(&shared, "../message/message_0.db", &matching);
        assert!(find("").is_none());
        write_keys(&shared, "db_storage/message/message_0.db", &matching);
        assert_eq!(find(""), Some(shared));

        let work = root.join("work");
        fs::create_dir(&work).unwrap();
        let work_keys = work.join("all_keys.json");
        write_keys(&work_keys, "message/message_0.db", &wrong);
        assert_eq!(find(work.to_str().unwrap()), Some(work_keys));
        let account_keys = account.join("all_keys.json");
        write_keys(&account_keys, "message/message_0.db", &wrong);
        assert_eq!(find(work.to_str().unwrap()), Some(account_keys));
    }

    #[test]
    fn reports_coverage_of_mapped_keys_without_following_database_links() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("db_storage/message");
        fs::create_dir_all(&dir).unwrap();
        let key = "ab".repeat(32);
        let db = dir.join("one.db");
        {
            let conn = rusqlite::Connection::open(&db).unwrap();
            conn.execute_batch(&format!(
                r#"PRAGMA key = "x'{key}'"; CREATE TABLE fixture (id INTEGER);"#
            ))
            .unwrap();
        }
        fs::write(dir.join("two.db"), b"incomplete").unwrap();
        fs::write(dir.join("one.db-wal"), b"not a database").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(&db, dir.join("linked.db")).unwrap();

        let keys_file = tmp.path().join("agent/wcdb_all_keys.json");
        save_all_keys_json(
            &keys_file,
            &BTreeMap::from([
                ("message/one.db".to_owned(), Zeroizing::new(key.clone())),
                ("message/two.db".to_owned(), Zeroizing::new(key)),
            ]),
        )
        .unwrap();
        assert_eq!(
            inspect_wcdb_keys_coverage(tmp.path(), Some(&keys_file)),
            (1, 2)
        );
        assert_eq!(inspect_wcdb_keys_coverage(tmp.path(), None), (0, 2));
    }
}
