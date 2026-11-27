//! macOS WeChat 4.x WCDB read-only incremental sync & diff engine.
//!
//! Keeps `agent-wechat`'s databases strictly independent from the native macOS
//! WeChat databases while syncing deltas efficiently into `agent/wcdb_sync.sqlite`
//! and tracking per-message differences (`matched`, `native_only`, `agent_only`,
//! `content_diff`) for color-coded UI rendering.
pub mod keys;
pub mod media;
pub mod parser;
pub mod store;
pub mod sync;

pub use media::{decode_wechat_image, load_native_media, load_native_voice, LoadedNativeMedia};
pub use parser::{
    is_safe_sticker_url, parse_native_message, unescape_xml, ForwardRecord, ForwardRecordItem,
    NativeCdnCandidate, NativeMediaInfo, NativeRemoteMedia, ParsedNativeMessage, StickerMeta,
};

pub use keys::{
    discover_chatlog_extra_config_at, discover_img_key_for_data_dir,
    discover_local_chatlog_config, discover_local_chatlog_config_at,
    discover_local_chatlog_extra_config, discover_macos_wechat_data_dirs,
    extract_keys_via_frida_macos, import_from_chatlog_config_at, import_from_local_chatlog,
    load_all_keys_json, save_all_keys_json, verify_wcdb_first_page, ChatlogAccountCandidate,
    ChatlogConfigDiscovery, ChatlogExtraConfig, KeyExtractResult,
};
pub use store::{
    MessageSyncDiff, NativeWcdbMessage, ShardCheckpoint, WcdbDiffKind, WcdbSyncConfig,
    WcdbSyncStatus, WcdbSyncStore,
};
pub use sync::{
    compute_and_store_thread_diffs, compute_thread_diffs_in_memory, load_native_avatar,
    run_incremental_sync, sync_thread_from_wcdb, AgentMessageSnapshot, SyncedMention,
    WcdbSyncRunResult,
};

use anyhow::Result;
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

/// Manages per-account background WCDB 4.x WAL watchers and incremental sync loops.
#[derive(Default)]
pub struct WcdbSyncManager {
    running: Mutex<BTreeMap<String, Arc<AtomicBool>>>,
    sync_locks: Mutex<BTreeMap<String, Arc<Mutex<()>>>>,
    avatar_cache: Mutex<BTreeMap<(String, String), (String, Vec<u8>)>>,
    media_cache: Mutex<BTreeMap<(String, String, String), LoadedNativeMedia>>,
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
        if let Ok(cache) = self.media_cache.lock() {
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
        let loaded = load_native_media(
            Path::new(&cfg.native_data_dir),
            Path::new(&cfg.keys_file),
            kind,
            md5,
            thumb_md5,
            file_name,
            file_size,
        )?;
        if let Some(ref item) = loaded {
            if item.bytes.len() <= 4 * 1024 * 1024 {
                if let Ok(mut cache) = self.media_cache.lock() {
                    if cache.len() >= 64 {
                        cache.clear();
                    }
                    cache.insert(cache_key, item.clone());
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
            .and_then(|m| m.get(account).map(|flag| !flag.load(Ordering::Acquire)))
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
        self.open_store(store_root, account)?.status(running)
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
        self.stop_watcher(account);
        if config.enabled {
            self.start_watcher(store, account.to_owned(), own_username);
        }
        sync_store.status(self.is_running(account))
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
        let stop = Arc::new(AtomicBool::new(false));
        {
            let Ok(mut map) = self.running.lock() else {
                return;
            };
            if map
                .get(&account)
                .is_some_and(|flag| !flag.load(Ordering::Acquire))
            {
                return;
            }
            map.insert(account.clone(), stop.clone());
        }
        let stop_on_exit = StopOnExit(stop.clone());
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
                let Ok((interval, watch_state)) = tokio::task::spawn_blocking(move || {
                    let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());
                    let work = || -> Result<Option<Duration>> {
                        if stop_tick.load(Ordering::Acquire) {
                            return Ok(None);
                        }
                        let mirror = WcdbSyncStore::open_for_account(&store.root, &acc)?;
                        let Some(cfg) = mirror.load_config()?.filter(|cfg| cfg.enabled) else {
                            return Ok(None);
                        };
                        #[cfg(target_os = "macos")]
                        {
                            let native = Path::new(&cfg.native_data_dir);
                            if vnode.is_none() {
                                vnode = VnodeWatcher::new(native).ok();
                            }
                            if let Some(watch) = &mut vnode {
                                if watch.refresh(native).is_err() {
                                    vnode = None;
                                }
                            }
                        }
                        let _ = sync_account(&store, &acc, own.as_deref(), &mirror, &cfg);
                        #[cfg(target_os = "macos")]
                        if let Some(watch) = &mut vnode {
                            if watch.refresh(Path::new(&cfg.native_data_dir)).is_err() {
                                vnode = None;
                            }
                        }
                        Ok(Some(Duration::from_millis(
                            cfg.poll_interval_ms.clamp(250, 60_000),
                        )))
                    };
                    #[cfg(target_os = "macos")]
                    let mut work = work;
                    let interval = work().unwrap_or(Some(Duration::from_secs(2)));
                    #[cfg(target_os = "macos")]
                    let watch_state = vnode;
                    #[cfg(not(target_os = "macos"))]
                    let watch_state = ();
                    (interval, watch_state)
                })
                .await
                else {
                    break;
                };
                let Some(interval) = interval else { break };
                #[cfg(target_os = "macos")]
                if let Some(mut watch) = watch_state {
                    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
                    loop {
                        if stop.load(Ordering::Acquire) {
                            return;
                        }
                        let remaining =
                            deadline.saturating_duration_since(tokio::time::Instant::now());
                        if remaining.is_zero() {
                            watcher = Some(watch);
                            break;
                        }
                        let Ok((next_watch, wake)) = tokio::task::spawn_blocking(move || {
                            let wake = watch.wait_slice(remaining.min(Duration::from_secs(1)));
                            (watch, wake)
                        })
                        .await
                        else {
                            return;
                        };
                        watch = next_watch;
                        match wake {
                            Ok(true) => {
                                watcher = Some(watch);
                                break;
                            }
                            Ok(false) => {}
                            Err(_) => {
                                sleep_until_tick(interval, &stop).await;
                                break;
                            }
                        }
                    }
                    continue;
                }
                #[cfg(not(target_os = "macos"))]
                let () = watch_state;
                sleep_until_tick(interval, &stop).await;
            }
        });
    }

    pub fn stop_watcher(&self, account: &str) {
        if let Ok(mut map) = self.running.lock() {
            if let Some(flag) = map.remove(account) {
                flag.store(true, Ordering::Release);
            }
        }
    }

    pub fn shutdown_all(&self) {
        if let Ok(mut map) = self.running.lock() {
            for (_, flag) in std::mem::take(&mut *map) {
                flag.store(true, Ordering::Release);
            }
        }
    }
}

struct StopOnExit(Arc<AtomicBool>);

impl Drop for StopOnExit {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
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

    /// Closing the watched fds unregisters their filters; the queue is also owned here.
    pub(super) struct VnodeWatcher {
        queue: OwnedFd,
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
            Ok(Self {
                queue,
                files: BTreeMap::new(),
            })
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

        fn wait(&self, slice: Duration) -> io::Result<bool> {
            let timeout = libc::timespec {
                tv_sec: slice.as_secs() as libc::time_t,
                tv_nsec: slice.subsec_nanos().into(),
            };
            let mut event = std::mem::MaybeUninit::<libc::kevent>::uninit();
            // SAFETY: event points to space for one result; initialized only on a positive return.
            let count = unsafe {
                libc::kevent(
                    self.queue.as_raw_fd(),
                    std::ptr::null(),
                    0,
                    event.as_mut_ptr(),
                    1,
                    &timeout,
                )
            };
            if count < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::Interrupted {
                    return Ok(false);
                }
                return Err(err);
            }
            if count == 0 {
                return Ok(false);
            }
            let event = unsafe { event.assume_init() };
            if event.flags & libc::EV_ERROR != 0 {
                return Err(io::Error::from_raw_os_error(event.data as i32));
            }
            Ok(true)
        }

        pub(super) fn wait_slice(&self, slice: Duration) -> io::Result<bool> {
            // Include debounce in the same one-second wake slice.
            if !self.wait(slice.min(Duration::from_millis(700)))? {
                return Ok(false);
            }
            let deadline = Instant::now() + Duration::from_millis(300);
            loop {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    return Ok(true);
                }
                self.wait(remaining)?;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
        assert!(watcher.wait_slice(Duration::from_secs(1)).unwrap());
        watcher.refresh(tmp.path()).unwrap();
        let mut writer = fs::OpenOptions::new().append(true).open(wal).unwrap();
        writer.write_all(b" additional data").unwrap();
        assert!(watcher.wait_slice(Duration::from_secs(1)).unwrap());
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

        let discovered = discover_local_chatlog_config_at(&cfg_path);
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
