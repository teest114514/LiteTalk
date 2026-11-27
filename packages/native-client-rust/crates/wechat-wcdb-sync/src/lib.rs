//! macOS WeChat 4.x WCDB read-only incremental sync & diff engine.
//!
//! Keeps `agent-wechat`'s databases strictly independent from the native macOS
//! WeChat databases while syncing deltas efficiently into `agent/wcdb_sync.sqlite`
//! and tracking per-message differences (`matched`, `native_only`, `agent_only`,
//! `content_diff`) for color-coded UI rendering.
pub mod image_key;
pub mod keys;
pub mod media;
pub mod parser;
mod readiness;
pub mod store;
pub mod sync;

pub use media::{
    decode_wechat_image, decode_wechat_image_with_key, load_native_media,
    load_native_media_with_img_key, load_native_voice, LoadedNativeMedia,
};
pub use parser::{
    is_safe_sticker_url, parse_native_message, unescape_xml, ForwardRecord, ForwardRecordItem,
    NativeCdnCandidate, NativeMediaInfo, NativeRemoteMedia, ParsedNativeMessage, StickerMeta,
};
pub use readiness::{WcdbDatabaseKeyState, WcdbImageKeyState, WcdbKeyReadiness};

pub use keys::{
    discover_chatlog_extra_config_at, discover_img_key_for_data_dir, discover_local_chatlog_config,
    discover_local_chatlog_config_at, discover_local_chatlog_config_at_for,
    discover_local_chatlog_config_for, discover_local_chatlog_extra_config,
    discover_macos_wechat_data_dirs, extract_keys_via_frida_macos, import_from_chatlog_config_at,
    import_from_local_chatlog, load_all_keys_json, matches_wechat_account_id, save_all_keys_json,
    verify_wcdb_first_page, ChatlogAccountCandidate, ChatlogConfigDiscovery, ChatlogExtraConfig,
    KeyExtractResult,
};
pub use store::{
    MessageSyncDiff, NativeWcdbMessage, ShardCheckpoint, WcdbDiffKind, WcdbMessageCategoryStats,
    WcdbSyncConfig, WcdbSyncStatus, WcdbSyncStore,
};
pub use sync::{
    compute_and_store_thread_diffs, compute_sync_rate, compute_thread_diffs_in_memory,
    load_native_avatar, run_incremental_sync, sync_thread_from_wcdb, AgentMessageSnapshot,
    SyncedMention, WcdbSyncRunResult,
};

use anyhow::{Context, Result};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use wechat_store::Store;

#[derive(Default)]
struct WatcherControl {
    stop: Arc<AtomicBool>,
    #[cfg(target_os = "macos")]
    wake_queue: Mutex<Option<Arc<std::os::fd::OwnedFd>>>,
}

impl WatcherControl {
    fn request_stop(&self) {
        self.stop.store(true, Ordering::Release);
        #[cfg(target_os = "macos")]
        if let Some(queue) = self
            .wake_queue
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
        {
            let _ = vnode::trigger_wake(queue);
        }
    }

    #[cfg(target_os = "macos")]
    fn publish_wake_queue(&self, watcher: &VnodeWatcher) {
        let mut queue = self.wake_queue.lock().unwrap_or_else(|e| e.into_inner());
        if !self.stop.load(Ordering::Acquire) {
            *queue = Some(watcher.queue_handle());
        }
    }

    #[cfg(target_os = "macos")]
    fn clear_wake_queue(&self) {
        *self
            .wake_queue
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
    }
}

#[derive(Default)]
struct WcdbMediaCache {
    entries: BTreeMap<(String, String, String), LoadedNativeMedia>,
    revision: u64,
}

/// Manages per-account background WCDB 4.x WAL watchers and incremental sync loops.
#[derive(Default)]
pub struct WcdbSyncManager {
    running: Mutex<BTreeMap<String, Arc<WatcherControl>>>,
    sync_locks: Mutex<BTreeMap<String, Arc<Mutex<()>>>>,
    avatar_cache: Mutex<BTreeMap<(String, String), (String, Vec<u8>)>>,
    media_cache: Mutex<WcdbMediaCache>,
}

impl WcdbSyncManager {
    pub fn new() -> Self {
        Self::default()
    }

    fn account_lock(&self, account: &str) -> Arc<Mutex<()>> {
        self.sync_locks
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry(account.to_owned())
            .or_default()
            .clone()
    }

    /// Restore enabled watchers for existing accounts without creating new mirrors.
    pub fn resume_enabled_watchers(
        &self,
        store: Arc<Store>,
        own_username_for: impl Fn(&str) -> Option<String>,
    ) {
        let Ok(accounts) = store.accounts() else {
            return;
        };
        for acc in accounts {
            if WcdbSyncStore::exists_for_account(&store.root, &acc.id)
                && self
                    .open_store(&store.root, &acc.id)
                    .and_then(|mirror| mirror.load_config())
                    .is_ok_and(|cfg| cfg.is_some_and(|cfg| cfg.enabled))
                && !self.is_running(&acc.id)
            {
                let own = own_username_for(&acc.id);
                self.start_watcher(store.clone(), acc.id, own);
            }
        }
    }

    /// Load a personal or group (`*@chatroom`) avatar from native macOS WeChat 4.x WCDB
    /// (`head_image.db` + `contact.db` fallback) with an in-memory bounded cache.
    pub fn load_avatar(
        &self,
        store: Arc<Store>,
        account: &str,
        own_username: Option<String>,
        username: &str,
    ) -> Result<Option<(String, Vec<u8>)>> {
        let cache_key = (account.to_owned(), username.to_owned());
        if let Ok(cache) = self.avatar_cache.lock() {
            if let Some(hit) = cache.get(&cache_key) {
                return Ok(Some(hit.clone()));
            }
        }
        let _ = self.ensure_auto_configured_from_chatlog(store.clone(), account, own_username);
        if !WcdbSyncStore::exists_for_account(&store.root, account) {
            return Ok(None);
        }
        let sync_store = self.open_store(&store.root, account)?;
        let Some(cfg) = sync_store.load_config()? else {
            return Ok(None);
        };
        let loaded = load_native_avatar(
            Path::new(&cfg.native_data_dir),
            Path::new(&cfg.keys_file),
            username,
        )?;
        if let Some(ref pair) = loaded {
            if let Ok(mut cache) = self.avatar_cache.lock() {
                if cache.len() >= 512 {
                    cache.clear();
                }
                cache.insert(cache_key, pair.clone());
            }
        }
        Ok(loaded)
    }

    /// Load a local native WeChat 4.x media file (`image`, `video`, or `file`) by MD5
    /// (with optional `thumb_md5` and `file_name`+`file_size` fallback) from `hardlink.db` + `.dat` decryption.
    #[allow(clippy::too_many_arguments)]
    pub fn load_media(
        &self,
        store: Arc<Store>,
        account: &str,
        own_username: Option<String>,
        kind: &str,
        md5: Option<&str>,
        thumb_md5: Option<&str>,
        file_name: Option<&str>,
        file_size: Option<u64>,
    ) -> Result<Option<LoadedNativeMedia>> {
        let primary = md5
            .or(thumb_md5)
            .or(file_name)
            .map(|s| s.trim().to_ascii_lowercase())
            .unwrap_or_default();
        if primary.is_empty() {
            return Ok(None);
        }
        let cache_key = (account.to_owned(), kind.to_owned(), primary);
        let revision = if let Ok(cache) = self.media_cache.lock() {
            if let Some(hit) = cache.entries.get(&cache_key) {
                return Ok(Some(hit.clone()));
            }
            Some(cache.revision)
        } else {
            None
        };
        let _ = self.ensure_auto_configured_from_chatlog(store.clone(), account, own_username);
        if !WcdbSyncStore::exists_for_account(&store.root, account) {
            return Ok(None);
        }
        let sync_store = self.open_store(&store.root, account)?;
        let Some(cfg) = sync_store.load_config()? else {
            return Ok(None);
        };
        let data_dir = Path::new(&cfg.native_data_dir);
        let image_key = (kind == "image")
            .then(|| image_key::load_saved_image_key(&store.root, account))
            .flatten()
            .filter(|key| Path::new(&key.data_dir) == data_dir);
        let loaded = load_native_media_with_img_key(
            data_dir,
            Path::new(&cfg.keys_file),
            kind,
            md5,
            thumb_md5,
            file_name,
            file_size,
            image_key.as_ref().map(|key| key.img_key.as_str()),
            image_key.as_ref().and_then(|key| key.xor_key),
        )?;
        if let Some(ref item) = loaded {
            if item.bytes.len() <= 4 * 1024 * 1024 {
                if let Ok(mut cache) = self.media_cache.lock() {
                    // A save may have invalidated the key while this load was decoding.
                    if Some(cache.revision) == revision {
                        if cache.entries.len() >= 64 {
                            cache.entries.clear();
                        }
                        cache.entries.insert(cache_key, item.clone());
                    }
                }
            }
        }
        Ok(loaded)
    }

    /// Load raw native WeChat 4.x voice bytes (`VoiceInfo.voice_data`) by `server_id`.
    pub fn load_voice(
        &self,
        store: Arc<Store>,
        account: &str,
        own_username: Option<String>,
        server_id: &str,
    ) -> Result<Option<Vec<u8>>> {
        let _ = self.ensure_auto_configured_from_chatlog(store.clone(), account, own_username);
        if !WcdbSyncStore::exists_for_account(&store.root, account) {
            return Ok(None);
        }
        let sync_store = self.open_store(&store.root, account)?;
        let Some(cfg) = sync_store.load_config()? else {
            return Ok(None);
        };
        load_native_voice(
            Path::new(&cfg.native_data_dir),
            Path::new(&cfg.keys_file),
            server_id,
        )
    }

    pub fn is_running(&self, account: &str) -> bool {
        self.running
            .lock()
            .ok()
            .and_then(|m| {
                m.get(account)
                    .map(|control| !control.stop.load(Ordering::Acquire))
            })
            .unwrap_or(false)
    }

    pub fn open_store(&self, store_root: &Path, account: &str) -> Result<WcdbSyncStore> {
        WcdbSyncStore::open_for_account(store_root, account)
    }

    pub fn status(&self, store_root: &Path, account: &str) -> Result<WcdbSyncStatus> {
        let running = self.is_running(account);
        if !WcdbSyncStore::exists_for_account(store_root, account) {
            return Ok(WcdbSyncStatus::unconfigured(running));
        }
        let mirror = self.open_store(store_root, account)?;
        let mut status = mirror.status(running)?;
        self.populate_sync_stats(&mirror, &mut status)?;
        Ok(status)
    }

    /// Inspect the supplied keys and local samples without changing sync settings.
    pub fn key_readiness(
        &self,
        store_root: &Path,
        account: &str,
        own_username: Option<&str>,
        requested_data_dir: Option<&Path>,
    ) -> Result<WcdbKeyReadiness> {
        readiness::key_readiness(store_root, account, own_username, requested_data_dir)
    }

    /// Store a locally supplied image key for the selected profile, then check its readiness.
    pub fn save_local_image_key(
        &self,
        store_root: &Path,
        account: &str,
        own_username: Option<&str>,
        requested_data_dir: Option<&Path>,
        img_key: &str,
        xor_key: Option<u8>,
    ) -> Result<WcdbKeyReadiness> {
        let lock = self.account_lock(account);
        let _guard = lock.lock().unwrap_or_else(|err| err.into_inner());
        let config = WcdbSyncStore::read_existing_config(store_root, account)?;
        let data_dir = readiness::resolve_data_dir(
            config.as_ref().map(|cfg| Path::new(&cfg.native_data_dir)),
            own_username,
            requested_data_dir,
        )?
        .context("wcdb_profile_not_configured")?;
        let trimmed = img_key.trim();
        if !(16..=128).contains(&trimmed.len()) {
            anyhow::bail!("invalid_image_key");
        }
        image_key::save_image_key(store_root, account, &data_dir, trimmed, xor_key, "local")?;
        self.invalidate_media_cache(account);
        self.key_readiness(store_root, account, own_username, Some(&data_dir))
    }

    fn invalidate_media_cache(&self, account: &str) {
        let mut cache = self
            .media_cache
            .lock()
            .unwrap_or_else(|err| err.into_inner());
        cache.revision = cache.revision.wrapping_add(1);
        cache
            .entries
            .retain(|(cached_account, _, _), _| cached_account != account);
    }

    fn populate_sync_stats(
        &self,
        mirror: &WcdbSyncStore,
        status: &mut WcdbSyncStatus,
    ) -> Result<()> {
        let counts = mirror.thread_message_counts()?;
        status.category_stats = sync::compute_category_stats(
            &counts,
            status.native_data_dir.as_deref().map(Path::new),
            status.keys_file.as_deref().map(Path::new),
        );
        let native_total_messages = match (
            status.native_data_dir.as_deref(),
            status.keys_file.as_deref(),
        ) {
            (Some(dir), Some(keys)) => sync::count_native_messages(Path::new(dir), Path::new(keys)),
            _ => None,
        };
        status.native_total_messages = native_total_messages;
        Ok(())
    }

    pub fn configure(
        &self,
        store: Arc<Store>,
        account: &str,
        config: WcdbSyncConfig,
        own_username: Option<String>,
    ) -> Result<WcdbSyncStatus> {
        let lock = self.account_lock(account);
        let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());
        let sync_store = self.open_store(&store.root, account)?;
        sync_store.save_config(&config)?;
        self.invalidate_media_cache(account);
        self.stop_watcher(account);
        if config.enabled {
            self.start_watcher(store, account.to_owned(), own_username);
        }
        let mut status = sync_store.status(self.is_running(account))?;
        self.populate_sync_stats(&sync_store, &mut status)?;
        Ok(status)
    }

    /// Import configuration from the local `~/.chatlog/chatlog.json` and enable real-time sync.
    pub fn auto_configure_from_chatlog(
        &self,
        store: Arc<Store>,
        account: &str,
        chatlog_account: Option<&str>,
        own_username: Option<String>,
    ) -> Result<WcdbSyncStatus> {
        let cfg = import_from_local_chatlog(
            &store.root,
            account,
            chatlog_account,
            own_username.as_deref(),
        )?;
        self.configure(store, account, cfg, own_username)
    }

    /// If the account has never been configured yet, automatically reuse local `~/.chatlog/chatlog.json`.
    /// Respects any explicit saved configuration (including disabled) once configured.
    pub fn ensure_auto_configured_from_chatlog(
        &self,
        store: Arc<Store>,
        account: &str,
        own_username: Option<String>,
    ) -> Result<WcdbSyncStatus> {
        let mut current = self.status(&store.root, account)?;
        if current.configured {
            if current.enabled && !current.running {
                let lock = self.account_lock(account);
                let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());
                let mirror = self.open_store(&store.root, account)?;
                current = mirror.status(self.is_running(account))?;
                self.populate_sync_stats(&mirror, &mut current)?;
                if current.enabled && !current.running {
                    self.start_watcher(store, account.to_owned(), own_username);
                    current.running = self.is_running(account);
                }
            }
            return Ok(current);
        }
        match self.auto_configure_from_chatlog(store, account, None, own_username) {
            Ok(status) => Ok(status),
            Err(_) => Ok(current),
        }
    }

    /// On-demand targeted sync for a single opened conversation (`Msg_<md5(thread_id)>`).
    /// Only reads the single conversation table using cached PBKDF2 raw keys.
    pub fn sync_thread_now(
        &self,
        store: &Store,
        account: &str,
        thread_id: &str,
        own_username: Option<&str>,
    ) -> Result<usize> {
        let lock = self.account_lock(account);
        let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());
        if !WcdbSyncStore::exists_for_account(&store.root, account) {
            return Ok(0);
        }
        let sync_store = self.open_store(&store.root, account)?;
        let Some(cfg) = sync_store.load_config()? else {
            return Ok(0);
        };
        sync::sync_thread_batches(
            &sync_store,
            Path::new(&cfg.native_data_dir),
            Path::new(&cfg.keys_file),
            thread_id,
            own_username,
            &mut |mentions| {
                index_mentions(store, account, mentions);
            },
        )
    }

    pub fn sync_now(
        &self,
        store: &Store,
        account: &str,
        own_username: Option<&str>,
    ) -> Result<WcdbSyncRunResult> {
        let lock = self.account_lock(account);
        let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());
        let sync_store = self.open_store(&store.root, account)?;
        let Some(cfg) = sync_store.load_config()? else {
            anyhow::bail!("wcdb_sync_not_configured");
        };
        sync_account(store, account, own_username, &sync_store, &cfg)
    }

    pub fn start_watcher(&self, store: Arc<Store>, account: String, own_username: Option<String>) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let lock = self.account_lock(&account);
        let control = Arc::new(WatcherControl::default());
        {
            let Ok(mut map) = self.running.lock() else {
                return;
            };
            if map
                .get(&account)
                .is_some_and(|control| !control.stop.load(Ordering::Acquire))
            {
                return;
            }
            map.insert(account.clone(), control.clone());
        }
        let stop = control.stop.clone();
        let stop_on_exit = StopOnExit(control.clone());
        handle.spawn(async move {
            let _stop_on_exit = stop_on_exit;
            #[cfg(target_os = "macos")]
            let mut watcher = None;
            while !stop.load(Ordering::Acquire) {
                let store = store.clone();
                let acc = account.clone();
                let own = own_username.clone();
                let lock = lock.clone();
                let stop_tick = stop.clone();
                #[cfg(target_os = "macos")]
                let mut vnode = watcher.take();
                #[cfg(target_os = "macos")]
                let control_tick = control.clone();
                let Ok((work_result, watch_state)) = tokio::task::spawn_blocking(move || {
                    let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());
                    let work = || -> Result<(Option<Duration>, bool)> {
                        if stop_tick.load(Ordering::Acquire) {
                            return Ok((None, false));
                        }
                        let mirror = WcdbSyncStore::open_for_account(&store.root, &acc)?;
                        let Some(cfg) = mirror.load_config()?.filter(|cfg| cfg.enabled) else {
                            return Ok((None, false));
                        };
                        #[cfg(target_os = "macos")]
                        {
                            let native = Path::new(&cfg.native_data_dir);
                            if vnode.is_none() {
                                vnode = VnodeWatcher::new(native).ok();
                                if let Some(watch) = &vnode {
                                    control_tick.publish_wake_queue(watch);
                                }
                            }
                            if let Some(watch) = &mut vnode {
                                if watch.refresh(native).is_err() {
                                    control_tick.clear_wake_queue();
                                    vnode = None;
                                }
                            }
                        }
                        let needs_retry =
                            sync_account(&store, &acc, own.as_deref(), &mirror, &cfg).is_err();
                        #[cfg(target_os = "macos")]
                        if let Some(watch) = &mut vnode {
                            if watch.refresh(Path::new(&cfg.native_data_dir)).is_err() {
                                control_tick.clear_wake_queue();
                                vnode = None;
                            }
                        }
                        Ok((
                            Some(Duration::from_millis(cfg.poll_interval_ms.clamp(250, 60_000))),
                            needs_retry,
                        ))
                    };
                    #[cfg(target_os = "macos")]
                    let mut work = work;
                    let work_result = work().unwrap_or_else(|_| {
                        #[cfg(target_os = "macos")]
                        {
                            control_tick.clear_wake_queue();
                            vnode = None;
                        }
                        (Some(Duration::from_secs(2)), false)
                    });
                    #[cfg(target_os = "macos")]
                    let watch_state = vnode;
                    #[cfg(not(target_os = "macos"))]
                    let watch_state = ();
                    (work_result, watch_state)
                })
                .await
                else {
                    break;
                };
                #[cfg(target_os = "macos")]
                {
                    let (interval, needs_retry) = work_result;
                    if interval.is_none() || stop.load(Ordering::Acquire) {
                        break;
                    }
                    if let Some(watch) = watch_state {
                        let wait_timeout = needs_retry.then_some(Duration::from_secs(2));
                        let Ok((watch, wake)) = tokio::task::spawn_blocking(move || {
                            let wake = watch.wait_for_change(wait_timeout);
                            (watch, wake)
                        })
                        .await
                        else {
                            return;
                        };
                        if stop.load(Ordering::Acquire) {
                            return;
                        }
                        match wake {
                            // With a stop signal ruled out, this was a change or a retry timeout.
                            Ok(_) => watcher = Some(watch),
                            Err(_) => {
                                control.clear_wake_queue();
                                drop(watch);
                                sleep_until_tick(Duration::from_secs(2), &stop).await;
                            }
                        }
                    } else {
                        sleep_until_tick(Duration::from_secs(5), &stop).await;
                    }
                }
                #[cfg(not(target_os = "macos"))]
                {
                    let () = watch_state;
                    let (Some(interval), _) = work_result else {
                        break;
                    };
                    sleep_until_tick(interval, &stop).await;
                }
            }
        });
    }

    pub fn stop_watcher(&self, account: &str) {
        if let Ok(mut map) = self.running.lock() {
            if let Some(control) = map.remove(account) {
                control.request_stop();
            }
        }
    }

    pub fn shutdown_all(&self) {
        if let Ok(mut map) = self.running.lock() {
            for (_, control) in std::mem::take(&mut *map) {
                control.request_stop();
            }
        }
    }
}

struct StopOnExit(Arc<WatcherControl>);

impl Drop for StopOnExit {
    fn drop(&mut self) {
        // A cancelled async task may still own a blocking kevent through its worker.
        self.0.request_stop();
        #[cfg(target_os = "macos")]
        self.0.clear_wake_queue();
    }
}

async fn sleep_until_tick(interval: Duration, stop: &AtomicBool) {
    let deadline = tokio::time::Instant::now() + interval;
    while !stop.load(Ordering::Acquire) {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            break;
        }
        tokio::time::sleep(remaining.min(Duration::from_secs(1))).await;
    }
}

fn index_mentions(store: &Store, account: &str, mentions: Vec<SyncedMention>) -> usize {
    mentions
        .into_iter()
        .filter(|m| {
            store
                .upsert_mention_record(
                    account,
                    &m.thread_id,
                    &m.server_id,
                    None,
                    m.sender_id.as_deref(),
                    &m.mention_kind,
                    &m.summary,
                    m.created_at,
                    "wcdb",
                )
                .unwrap_or(false)
        })
        .count()
}

fn sync_account(
    store: &Store,
    account: &str,
    own_username: Option<&str>,
    mirror: &WcdbSyncStore,
    cfg: &WcdbSyncConfig,
) -> Result<WcdbSyncRunResult> {
    let mut indexed = 0;
    match sync::run_incremental_batches(
        mirror,
        Path::new(&cfg.native_data_dir),
        Path::new(&cfg.keys_file),
        own_username,
        &mut |mentions| {
            indexed += index_mentions(store, account, mentions);
        },
    ) {
        Ok(mut res) => {
            res.mentions_indexed = indexed;
            if res.shards_scanned > 0 {
                let _ = mirror.record_sync_outcome(None);
            }
            if res.messages_synced > 0 {
                let _ = store.append_event(
                    account,
                    "wcdb.synced",
                    &serde_json::json!({
                        "messagesSynced": res.messages_synced,
                        "mentionsIndexed": indexed,
                        "shardsScanned": res.shards_scanned,
                        "threadIds": res.changed_thread_ids,
                        "threadIdsTruncated": res.changed_thread_ids_truncated,
                    }),
                );
            }
            Ok(res)
        }
        Err(err) => {
            let _ = mirror.record_sync_outcome(Some(&err.to_string()));
            Err(err)
        }
    }
}

#[cfg(target_os = "macos")]
use vnode::VnodeWatcher;

#[cfg(target_os = "macos")]
mod vnode {
    use super::*;
    use std::{
        ffi::CString,
        fs, io,
        os::{
            fd::{AsRawFd, FromRawFd, OwnedFd},
            unix::{ffi::OsStrExt, fs::MetadataExt},
        },
        time::Instant,
    };

    type FileIdentity = (u64, u64);
    const WAKE_IDENT: libc::uintptr_t = 1;

    fn change_user_event(queue: &OwnedFd, flags: u16, fflags: u32) -> io::Result<()> {
        let event = libc::kevent {
            ident: WAKE_IDENT,
            filter: libc::EVFILT_USER,
            flags,
            fflags,
            data: 0,
            udata: std::ptr::null_mut(),
        };
        loop {
            // SAFETY: event is an initialized single-entry change list; no output buffer.
            if unsafe {
                libc::kevent(
                    queue.as_raw_fd(),
                    &event,
                    1,
                    std::ptr::null_mut(),
                    0,
                    std::ptr::null(),
                )
            } >= 0
            {
                return Ok(());
            }
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                return Err(err);
            }
        }
    }

    pub(super) fn trigger_wake(queue: &OwnedFd) -> io::Result<()> {
        change_user_event(queue, 0, libc::NOTE_TRIGGER)
    }

    /// Closing the watched fds unregisters their filters; the queue is also owned here.
    pub(super) struct VnodeWatcher {
        queue: Arc<OwnedFd>,
        files: BTreeMap<PathBuf, (FileIdentity, OwnedFd)>,
    }

    impl VnodeWatcher {
        pub(super) fn new(native: &Path) -> io::Result<Self> {
            fs::metadata(native.join("db_storage"))?;
            // SAFETY: kqueue returns a fresh descriptor on success.
            let fd = unsafe { libc::kqueue() };
            if fd < 0 {
                return Err(io::Error::last_os_error());
            }
            let queue = unsafe { OwnedFd::from_raw_fd(fd) };
            // SAFETY: queue owns a valid descriptor.
            if unsafe { libc::fcntl(queue.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
                return Err(io::Error::last_os_error());
            }
            change_user_event(&queue, libc::EV_ADD | libc::EV_CLEAR, 0)?;
            Ok(Self {
                queue: Arc::new(queue),
                files: BTreeMap::new(),
            })
        }

        pub(super) fn queue_handle(&self) -> Arc<OwnedFd> {
            self.queue.clone()
        }

        pub(super) fn refresh(&mut self, native: &Path) -> io::Result<()> {
            let storage = native.join("db_storage");
            let session = storage.join("session");
            let session_db = session.join("session.db");
            let mut paths = vec![
                storage.clone(),
                storage.join("message"),
                session,
                sync::wal_path(&session_db),
                session_db,
            ];
            for (_, shard) in sync::list_message_shards(native) {
                paths.push(sync::wal_path(&shard));
                paths.push(shard);
            }
            let wanted: BTreeMap<_, _> = paths
                .into_iter()
                .filter_map(|path| {
                    let meta = fs::metadata(&path).ok()?;
                    Some((path, (meta.dev(), meta.ino())))
                })
                .collect();
            if !wanted.contains_key(&storage) {
                return Err(io::Error::new(
                    io::ErrorKind::NotFound,
                    "missing WCDB storage",
                ));
            }
            self.files
                .retain(|path, (identity, _)| wanted.get(path) == Some(identity));
            for (path, identity) in wanted {
                if self.files.contains_key(&path) {
                    continue;
                }
                let c_path = CString::new(path.as_os_str().as_bytes())?;
                // SAFETY: the path is a live, NUL-terminated string.
                let fd = unsafe { libc::open(c_path.as_ptr(), libc::O_EVTONLY | libc::O_CLOEXEC) };
                if fd < 0 {
                    let err = io::Error::last_os_error();
                    if err.kind() == io::ErrorKind::NotFound {
                        continue; // WAL may have been removed after enumeration.
                    }
                    return Err(err);
                }
                // SAFETY: open returned a fresh descriptor.
                let owned = unsafe { OwnedFd::from_raw_fd(fd) };
                let event = libc::kevent {
                    ident: fd as libc::uintptr_t,
                    filter: libc::EVFILT_VNODE,
                    flags: libc::EV_ADD | libc::EV_CLEAR,
                    fflags: libc::NOTE_WRITE
                        | libc::NOTE_EXTEND
                        | libc::NOTE_ATTRIB
                        | libc::NOTE_RENAME
                        | libc::NOTE_DELETE
                        | libc::NOTE_LINK,
                    data: 0,
                    udata: std::ptr::null_mut(),
                };
                // SAFETY: event is an initialized single-entry change list; no output buffer.
                if unsafe {
                    libc::kevent(
                        self.queue.as_raw_fd(),
                        &event,
                        1,
                        std::ptr::null_mut(),
                        0,
                        std::ptr::null(),
                    )
                } < 0
                {
                    return Err(io::Error::last_os_error());
                }
                self.files.insert(path, (identity, owned));
            }
            Ok(())
        }

        fn wait_raw(&self, timeout: Option<Duration>) -> io::Result<Option<i16>> {
            let deadline = timeout.map(|duration| Instant::now() + duration);
            loop {
                let ts = deadline.map(|deadline| {
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    libc::timespec {
                        tv_sec: remaining.as_secs() as libc::time_t,
                        tv_nsec: remaining.subsec_nanos().into(),
                    }
                });
                let timeout_ptr = ts.as_ref().map_or(std::ptr::null(), |t| t as *const _);
                let mut event = std::mem::MaybeUninit::<libc::kevent>::uninit();
                // SAFETY: event holds one result; timeout_ptr is null or points to a live timespec.
                let count = unsafe {
                    libc::kevent(
                        self.queue.as_raw_fd(),
                        std::ptr::null(),
                        0,
                        event.as_mut_ptr(),
                        1,
                        timeout_ptr,
                    )
                };
                if count < 0 {
                    let err = io::Error::last_os_error();
                    if err.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(err);
                }
                if count == 0 {
                    return Ok(None);
                }
                // SAFETY: a positive count means kevent initialized its one output slot.
                let event = unsafe { event.assume_init() };
                if event.flags & libc::EV_ERROR != 0 {
                    return Err(io::Error::from_raw_os_error(event.data as i32));
                }
                return Ok(Some(event.filter));
            }
        }

        pub(super) fn wait_for_change(&self, timeout: Option<Duration>) -> io::Result<bool> {
            if self.wait_raw(timeout)? != Some(libc::EVFILT_VNODE) {
                return Ok(false);
            }
            let deadline = Instant::now() + Duration::from_millis(300);
            loop {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    return Ok(true);
                }
                match self.wait_raw(Some(remaining))? {
                    Some(libc::EVFILT_USER) => return Ok(false),
                    None => return Ok(true),
                    Some(_) => {}
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saving_an_image_key_invalidates_only_the_selected_accounts_media() {
        let tmp = tempfile::tempdir().unwrap();
        let store = Store::open(&tmp.path().join("data")).unwrap();
        store.create_account("one").unwrap();
        let manager = WcdbSyncManager::new();
        let dir = tmp.path().join("profile");
        std::fs::create_dir(&dir).unwrap();
        manager
            .open_store(&store.root, "one")
            .unwrap()
            .save_config(&WcdbSyncConfig {
                enabled: false,
                native_data_dir: dir.display().to_string(),
                keys_file: dir.join("keys.json").display().to_string(),
                poll_interval_ms: 1000,
            })
            .unwrap();
        let entry = |account: &str| (account.to_owned(), "image".to_owned(), "fixture".to_owned());
        {
            let mut cache = manager.media_cache.lock().unwrap();
            for account in ["one", "two"] {
                cache.entries.insert(
                    entry(account),
                    LoadedNativeMedia {
                        mime: "image/jpeg".to_owned(),
                        bytes: vec![1],
                        file_name: None,
                    },
                );
            }
        }
        let readiness = manager
            .save_local_image_key(&store.root, "one", None, None, "synthetic-key-01", None)
            .unwrap();
        assert!(readiness.image_key.present);
        let cache = manager.media_cache.lock().unwrap();
        assert!(!cache.entries.contains_key(&entry("one")));
        assert!(cache.entries.contains_key(&entry("two")));
        assert_eq!(cache.revision, 1);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn wcdb_vnode_watch_reacts_to_new_shard_and_wal_write() {
        use std::{fs, io::Write};
        let tmp = tempfile::tempdir().unwrap();
        let message = tmp.path().join("db_storage/message");
        fs::create_dir_all(&message).unwrap();
        let mut watcher = VnodeWatcher::new(tmp.path()).unwrap();
        watcher.refresh(tmp.path()).unwrap();
        let shard = message.join("message_0.db");
        let wal = sync::wal_path(&shard);
        fs::write(&shard, b"fixture").unwrap();
        fs::write(&wal, b"initial").unwrap();
        assert!(watcher
            .wait_for_change(Some(Duration::from_secs(1)))
            .unwrap());
        watcher.refresh(tmp.path()).unwrap();
        let mut writer = fs::OpenOptions::new().append(true).open(wal).unwrap();
        writer.write_all(b" additional data").unwrap();
        assert!(watcher
            .wait_for_change(Some(Duration::from_secs(1)))
            .unwrap());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn wcdb_vnode_watch_unblocks_immediately_on_user_wake() {
        use std::{fs, sync::mpsc, thread, time::Instant};

        let tmp = tempfile::tempdir().unwrap();
        fs::create_dir(tmp.path().join("db_storage")).unwrap();
        let watcher = VnodeWatcher::new(tmp.path()).unwrap();
        let queue = watcher.queue_handle();
        let (ready_tx, ready_rx) = mpsc::channel();
        let (result_tx, result_rx) = mpsc::channel();
        let waiter = thread::spawn(move || {
            ready_tx.send(()).unwrap();
            let result = watcher.wait_for_change(None);
            result_tx.send((Instant::now(), result)).unwrap();
        });

        ready_rx.recv().unwrap();
        let started = Instant::now();
        vnode::trigger_wake(&queue).unwrap();
        let limit = Duration::from_millis(500);
        let (finished, result) = result_rx.recv_timeout(limit).unwrap();
        assert!(!result.unwrap());
        assert!(finished.duration_since(started) < limit);
        waiter.join().unwrap();
    }

    #[tokio::test]
    async fn wcdb_saved_enabled_config_resumes_through_ensure_and_bootstrap() {
        let tmp = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&tmp.path().join("data")).unwrap());
        for account in ["enabled", "disabled", "missing"] {
            store.create_account(account).unwrap();
        }
        for (account, enabled) in [("enabled", true), ("disabled", false)] {
            WcdbSyncStore::open_for_account(&store.root, account)
                .unwrap()
                .save_config(&WcdbSyncConfig {
                    enabled,
                    native_data_dir: tmp.path().join("synthetic").display().to_string(),
                    keys_file: tmp.path().join("synthetic-keys.json").display().to_string(),
                    poll_interval_ms: 250,
                })
                .unwrap();
        }
        let manager = WcdbSyncManager::new();
        assert!(
            manager
                .ensure_auto_configured_from_chatlog(store.clone(), "enabled", None)
                .unwrap()
                .running
        );
        assert!(
            !manager
                .ensure_auto_configured_from_chatlog(store.clone(), "disabled", None)
                .unwrap()
                .running
        );
        manager.shutdown_all();
        manager.resume_enabled_watchers(store.clone(), |_| None);
        assert!(manager.is_running("enabled"));
        assert!(!manager.is_running("disabled"));
        assert!(!manager.is_running("missing"));
        assert!(!WcdbSyncStore::exists_for_account(&store.root, "missing"));
        manager.shutdown_all();
    }

    #[test]
    fn diff_engine_classifies_matched_native_only_agent_only_and_content_diff() {
        let tmp = tempfile::tempdir().unwrap();
        let sync_store = WcdbSyncStore::open_for_account(tmp.path(), "acc1").unwrap();
        let ck = ShardCheckpoint {
            db_relative_path: "message/message_0.db".into(),
            table_name: "Msg_test".into(),
            max_local_id: 3,
            max_create_time: 300,
            file_mtime: 1,
            file_size: 100,
            wal_mtime: 1,
            wal_size: 50,
        };
        let native_msgs = vec![
            NativeWcdbMessage {
                thread_id: "peer_a".into(),
                server_id: "1".into(),
                local_id: 1,
                db_shard: "message/message_0.db".into(),
                table_name: "Msg_test".into(),
                sender_id: Some("peer_a".into()),
                message_type: 1,
                app_message_type: None,
                body: Some("hello".into()),
                sticker_cdn_url: None,
                sticker_thumb_url: None,
                sticker_width: None,
                sticker_height: None,
                sticker: None,
                forward_record: None,
                media: None,
                is_recalled: false,
                created_at: 100,
                synced_at: "2026-11-26T00:00:00Z".into(),
            },
            NativeWcdbMessage {
                thread_id: "peer_a".into(),
                server_id: "2".into(),
                local_id: 2,
                db_shard: "message/message_0.db".into(),
                table_name: "Msg_test".into(),
                sender_id: Some("peer_a".into()),
                message_type: 1,
                app_message_type: None,
                body: Some("native only history".into()),
                sticker_cdn_url: None,
                sticker_thumb_url: None,
                sticker_width: None,
                sticker_height: None,
                sticker: None,
                forward_record: None,
                media: None,
                is_recalled: false,
                created_at: 200,
                synced_at: "2026-11-26T00:00:00Z".into(),
            },
            NativeWcdbMessage {
                thread_id: "peer_a".into(),
                server_id: "3".into(),
                local_id: 3,
                db_shard: "message/message_0.db".into(),
                table_name: "Msg_test".into(),
                sender_id: Some("peer_a".into()),
                message_type: 10000,
                app_message_type: None,
                body: Some("recalled".into()),
                sticker_cdn_url: None,
                sticker_thumb_url: None,
                sticker_width: None,
                sticker_height: None,
                sticker: None,
                forward_record: None,
                media: None,
                is_recalled: true,
                created_at: 300,
                synced_at: "2026-11-26T00:00:00Z".into(),
            },
        ];
        sync_store
            .upsert_messages_and_checkpoint(&native_msgs, &ck)
            .unwrap();

        let agent_msgs = vec![
            AgentMessageSnapshot {
                thread_id: "peer_a".into(),
                server_id: "1".into(),
                body: Some("hello".into()),
                is_recalled: false,
                message_type: 1,
            },
            AgentMessageSnapshot {
                thread_id: "peer_a".into(),
                server_id: "3".into(),
                body: Some("original text before recall".into()),
                is_recalled: false,
                message_type: 1,
            },
            AgentMessageSnapshot {
                thread_id: "peer_a".into(),
                server_id: "4".into(),
                body: Some("agent only msg".into()),
                is_recalled: false,
                message_type: 1,
            },
        ];

        let diffs = compute_and_store_thread_diffs(&sync_store, "peer_a", &agent_msgs).unwrap();
        let by_id: BTreeMap<_, _> = diffs.into_iter().map(|d| (d.server_id.clone(), d)).collect();
        assert_eq!(by_id["1"].kind, WcdbDiffKind::Matched);
        assert_eq!(by_id["2"].kind, WcdbDiffKind::NativeOnly);
        assert_eq!(by_id["3"].kind, WcdbDiffKind::ContentDiff);
        assert_eq!(
            by_id["3"].reason.as_deref(),
            Some("native_recalled_agent_retained")
        );
        assert_eq!(by_id["4"].kind, WcdbDiffKind::AgentOnly);
    }

    #[test]
    fn loads_chatlog_enc_key_format_and_imports_local_chatlog_json() {
        let tmp = tempfile::tempdir().unwrap();
        let data_dir = tmp.path().join("xwechat_files/wxid_demo_1234");
        std::fs::create_dir_all(data_dir.join("db_storage")).unwrap();
        let hex_key = "a".repeat(64);
        let keys_path = data_dir.join("all_keys.json");
        std::fs::write(
            &keys_path,
            format!(r#"{{"message/message_0.db": {{"enc_key": "{hex_key}"}}}}"#),
        )
        .unwrap();

        let loaded = load_all_keys_json(&keys_path).unwrap();
        assert_eq!(loaded["message/message_0.db"].as_str(), hex_key);

        let chatlog_dir = tmp.path().join(".chatlog");
        std::fs::create_dir_all(&chatlog_dir).unwrap();
        let cfg_path = chatlog_dir.join("chatlog.json");
        std::fs::write(
            &cfg_path,
            serde_json::json!({
                "last_account": "wxid_demo",
                "accounts": [{
                    "account": "wxid_demo",
                    "platform": "darwin",
                    "version": 4,
                    "full_version": "4.1.8",
                    "data_dir": data_dir.join("db_storage").display().to_string(),
                    "data_key": hex_key
                }]
            })
            .to_string(),
        )
        .unwrap();

        let discovered = discover_local_chatlog_config_at_for(&cfg_path, Some("wxid_demo"));
        assert!(discovered.found);
        assert_eq!(discovered.accounts.len(), 1);
        assert_eq!(
            discovered.accounts[0].keys_file.as_deref(),
            Some(keys_path.to_str().unwrap())
        );

        let imported = import_from_chatlog_config_at(
            &cfg_path,
            tmp.path(),
            "acc1",
            None,
            Some("wxid_demo"),
        )
        .unwrap();
        assert!(imported.enabled);
        assert_eq!(imported.native_data_dir, data_dir.display().to_string());
        assert_eq!(imported.keys_file, keys_path.display().to_string());
    }
}
