//! HTTP routes for group mentions index, recall retention snapshots, and macOS WCDB 4.x sync.
use crate::{ApiError, ApiResult, ApiRoute, App, Claims};
use axum::{
    extract::{rejection::JsonRejection, Path, Query, State},
    http::{header, StatusCode},
    response::IntoResponse,
    routing::{delete, get, post, put},
    Extension, Json, Router,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path as FsPath, PathBuf},
    sync::{Arc, Mutex, OnceLock, Weak},
};
use wechat_store::{MentionQuery, SummaryJobQuery};
use wechat_wcdb_sync::{
    discover_local_chatlog_config_for, discover_macos_wechat_data_dirs,
    extract_keys_via_frida_macos, is_safe_sticker_url, matches_wechat_account_id,
    AgentMessageSnapshot, WcdbDiffKind, WcdbKeyReadiness, WcdbSyncConfig, WcdbSyncStore,
};

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct RecallSnapshotQuery {
    thread_id: Option<String>,
    limit: Option<usize>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WcdbDiffQuery {
    thread_id: Option<String>,
    kind: Option<String>,
    limit: Option<usize>,
}

/// Optional per-account profile selection for the key readiness check.
#[derive(Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct WcdbKeyReadinessQuery {
    /// Select the configured directory or one discovered for this account.
    native_data_dir: Option<String>,
}

/// Locally supplied image key and optional profile selection.
#[derive(Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SaveWcdbImageKeyRequest {
    /// Locally supplied 16-byte image key for V4 Format 2 media decoding.
    img_key: String,
    /// Optional single-byte XOR key override.
    xor_key: Option<u8>,
    /// Optional target local WeChat profile directory matching the configured or discovered account.
    native_data_dir: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ExtractKeysRequest {
    wechat_app_binary: Option<String>,
    native_data_dir: String,
    output_keys_file: Option<String>,
    timeout_seconds: Option<u64>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ImportChatlogRequest {
    chatlog_account: Option<String>,
    sync_now: Option<bool>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct StickerProxyQuery {
    url: Option<String>,
    thread_id: Option<String>,
    server_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct WcdbMediaQuery {
    kind: Option<String>,
    md5: Option<String>,
    thumb_md5: Option<String>,
    file_name: Option<String>,
    file_size: Option<u64>,
    server_id: Option<String>,
    thread_id: Option<String>,
    data_id: Option<String>,
}

async fn list_mentions(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Query(q): Query<MentionQuery>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    let page = app.core.list_mentions(&a, &q)?;
    Ok(Json(
        serde_json::to_value(page).map_err(anyhow::Error::from)?,
    ))
}

async fn backfill_mentions(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    let core = app.core.clone();
    let acc = a.clone();
    let indexed =
        tokio::task::spawn_blocking(move || core.backfill_mentions_from_profile(&acc, 200))
            .await
            .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))?
            .map_err(ApiError::from)?;
    Ok(Json(json!({ "accountId": a, "indexed": indexed })))
}

async fn list_recalled_snapshots(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Query(q): Query<RecallSnapshotQuery>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    let limit = q.limit.unwrap_or(50);
    let items = app
        .core
        .list_recalled_snapshots(&a, q.thread_id.as_deref(), limit)?;
    Ok(Json(json!({ "items": items })))
}

async fn get_recalled_snapshot(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path((a, thread, server)): Path<(String, String, String)>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    let Some(snapshot) = app.core.recalled_snapshot(&a, &thread, &server)? else {
        return Err(ApiError(StatusCode::NOT_FOUND, "not_found"));
    };
    Ok(Json(
        serde_json::to_value(snapshot).map_err(anyhow::Error::from)?,
    ))
}

async fn wcdb_discover(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    let (dirs, chatlog_config) = tokio::task::spawn_blocking(move || {
        let own = app.core.profile_username(&a).ok().flatten();
        let dirs: Vec<String> = own
            .as_deref()
            .map(str::trim)
            .filter(|o| !o.is_empty())
            .map(|o| {
                discover_macos_wechat_data_dirs()
                    .into_iter()
                    .filter(|p| {
                        p.file_name()
                            .and_then(|n| n.to_str())
                            .is_some_and(|name| matches_wechat_account_id(o, name))
                    })
                    .map(|p| p.display().to_string())
                    .collect()
            })
            .unwrap_or_default();
        (dirs, discover_local_chatlog_config_for(own.as_deref()))
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))?;
    Ok(Json(json!({
        "platform": std::env::consts::OS,
        "dataDirs": dirs,
        "chatlogConfig": chatlog_config,
    })))
}

fn attach_agent_sync_rate(
    core: &wechat_core::Core,
    account: &str,
    status: &mut wechat_wcdb_sync::WcdbSyncStatus,
) -> anyhow::Result<()> {
    let agent_index = core.profile_server_id_index(account).ok().flatten();
    let agent_total = if let Some(agent_index) = agent_index {
        let mirror_index = if WcdbSyncStore::exists_for_account(&core.store.root, account) {
            let mirror = WcdbSyncStore::open_for_account(&core.store.root, account)?;
            Some(mirror.server_id_index()?)
        } else {
            None
        };
        let (matched, native_only, agent_only) =
            wcdb_reconciled_counts(account, &agent_index, mirror_index.as_ref());
        status.matched_count = matched;
        status.native_only_count = native_only;
        status.agent_only_count = agent_only;
        // The watcher can write after the initial status read. Use the same
        // mirror snapshot for the total and its breakdown.
        status.synced_messages = matched + native_only;
        Some(matched + agent_only)
    } else {
        // Keep the per-thread message_diffs counts supplied by the mirror.
        None
    };
    status.agent_total_messages = agent_total;
    status.sync_rate = wechat_wcdb_sync::compute_sync_rate(agent_total, status.native_total_messages);
    Ok(())
}

type WcdbServerIdIndex = BTreeMap<String, BTreeSet<i64>>;

fn wcdb_reconciled_counts(
    account: &str,
    agent: &Arc<WcdbServerIdIndex>,
    mirror: Option<&Arc<WcdbServerIdIndex>>,
) -> (i64, i64, i64) {
    type Counts = (i64, i64, i64);
    type Cache = BTreeMap<String, (Weak<WcdbServerIdIndex>, Option<Weak<WcdbServerIdIndex>>, Counts)>;
    static COUNTS: OnceLock<Mutex<Cache>> = OnceLock::new();

    // The index caches own the maps; this cache only retains the result and
    // their identities, so polling doesn't repeat the set intersection.
    let agent_key = Arc::downgrade(agent);
    let mirror_key = mirror.map(Arc::downgrade);
    let mut cache = COUNTS
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(|err| err.into_inner());
    if let Some((cached_agent, cached_mirror, counts)) = cache.get(account) {
        let same_mirror = match (cached_mirror, &mirror_key) {
            (Some(a), Some(b)) => Weak::ptr_eq(a, b),
            (None, None) => true,
            _ => false,
        };
        if same_mirror && Weak::ptr_eq(cached_agent, &agent_key) {
            return *counts;
        }
    }

    let counts = match mirror {
        Some(mirror) => wechat_wcdb_sync::store::diff_server_id_indexes(agent, mirror),
        None => (0, 0, agent.values().map(|ids| ids.len() as i64).sum()),
    };
    if cache.len() >= 64 && !cache.contains_key(account) {
        cache.pop_first();
    }
    cache.insert(account.to_owned(), (agent_key, mirror_key, counts));
    counts
}

async fn wcdb_status(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    let status = tokio::task::spawn_blocking(move || {
        app.core.store.account(&a)?;
        let own = app.core.profile_username(&a).ok().flatten();
        let mut status = app.wcdb_sync.ensure_auto_configured_from_chatlog(
            app.core.store.clone(),
            &a,
            own,
        )?;
        attach_agent_sync_rate(&app.core, &a, &mut status)?;
        Ok::<_, anyhow::Error>(status)
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))??;
    Ok(Json(
        serde_json::to_value(status).map_err(anyhow::Error::from)?,
    ))
}

async fn wcdb_key_readiness(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Query(q): Query<WcdbKeyReadinessQuery>,
) -> ApiResult<Json<WcdbKeyReadiness>> {
    c.require(Some(&a), "read")?;
    let readiness = tokio::task::spawn_blocking(move || {
        app.core.store.account(&a)?;
        let own = app.core.profile_username(&a).ok().flatten();
        app.wcdb_sync.key_readiness(
            &app.core.store.root,
            &a,
            own.as_deref(),
            q.native_data_dir.as_deref().map(FsPath::new),
        )
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))??;
    Ok(Json(readiness))
}

async fn wcdb_save_image_key(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    body: Result<Json<SaveWcdbImageKeyRequest>, JsonRejection>,
) -> ApiResult<Json<WcdbKeyReadiness>> {
    c.require(Some(&a), "admin")?;
    // Deserialization diagnostics can quote user input. Do not expose them.
    let Json(req) = body.map_err(|err| ApiError(err.status(), "invalid_image_key_request"))?;
    let readiness = tokio::task::spawn_blocking(move || {
        app.core.store.account(&a)?;
        let own = app.core.profile_username(&a).ok().flatten();
        app.wcdb_sync.save_local_image_key(
            &app.core.store.root,
            &a,
            own.as_deref(),
            req.native_data_dir.as_deref().map(FsPath::new),
            &req.img_key,
            req.xor_key,
        )
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))??;
    Ok(Json(readiness))
}

async fn wcdb_import_chatlog(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    body: Option<Json<ImportChatlogRequest>>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    let req = body.map(|b| b.0).unwrap_or_default();
    let sync_now = req.sync_now.unwrap_or(true);
    let (status, own) = {
        let app = app.clone();
        let a = a.clone();
        tokio::task::spawn_blocking(move || {
            app.core.store.account(&a)?;
            let own = app.core.profile_username(&a).ok().flatten();
            let status = app.wcdb_sync.auto_configure_from_chatlog(
                app.core.store.clone(),
                &a,
                req.chatlog_account.as_deref(),
                own.clone(),
            )?;
            Ok::<_, anyhow::Error>((status, own))
        })
        .await
        .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))??
    };
    let run_result = if sync_now {
        let store = app.core.store.clone();
        let sync_mgr = app.wcdb_sync.clone();
        let acc = a.clone();
        tokio::task::spawn_blocking(move || sync_mgr.sync_now(&store, &acc, own.as_deref()))
            .await
            .ok()
            .and_then(|r| r.ok())
    } else {
        None
    };
    let refreshed = tokio::task::spawn_blocking(move || {
        let mut refreshed = app
            .wcdb_sync
            .status(&app.core.store.root, &a)
            .unwrap_or(status);
        attach_agent_sync_rate(&app.core, &a, &mut refreshed)?;
        Ok::<_, anyhow::Error>(refreshed)
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))??;
    Ok(Json(json!({
        "status": refreshed,
        "syncResult": run_result,
    })))
}

async fn wcdb_configure(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Json(config): Json<WcdbSyncConfig>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "admin")?;
    let status = tokio::task::spawn_blocking(move || {
        app.core.store.account(&a)?;
        let own = app.core.profile_username(&a).ok().flatten();
        let mut status = app
            .wcdb_sync
            .configure(app.core.store.clone(), &a, config, own)?;
        attach_agent_sync_rate(&app.core, &a, &mut status)?;
        Ok::<_, anyhow::Error>(status)
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))??;
    Ok(Json(
        serde_json::to_value(status).map_err(anyhow::Error::from)?,
    ))
}

async fn wcdb_extract_keys(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Json(req): Json<ExtractKeysRequest>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "admin")?;
    app.core.store.account(&a)?;
    let binary = PathBuf::from(
        req.wechat_app_binary
            .unwrap_or_else(|| "/Applications/WeChat.app/Contents/MacOS/WeChat".into()),
    );
    let data_dir = PathBuf::from(req.native_data_dir);
    let output_keys = req.output_keys_file.map(PathBuf::from).unwrap_or_else(|| {
        app.core
            .store
            .root
            .join("accounts")
            .join(&a)
            .join("agent")
            .join("wcdb_all_keys.json")
    });
    let timeout = req.timeout_seconds.unwrap_or(60);
    let res = tokio::task::spawn_blocking(move || {
        extract_keys_via_frida_macos(&binary, &data_dir, &output_keys, timeout)
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))?
    .map_err(ApiError::from)?;
    Ok(Json(
        serde_json::to_value(res).map_err(anyhow::Error::from)?,
    ))
}

async fn wcdb_sync_now(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let store = app.core.store.clone();
    let sync_mgr = app.wcdb_sync.clone();
    let own = app.core.profile_username(&a).ok().flatten();
    let acc = a.clone();
    let res = tokio::task::spawn_blocking(move || sync_mgr.sync_now(&store, &acc, own.as_deref()))
        .await
        .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))?
        .map_err(ApiError::from)?;
    Ok(Json(
        serde_json::to_value(res).map_err(anyhow::Error::from)?,
    ))
}

async fn wcdb_list_diffs(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Query(q): Query<WcdbDiffQuery>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    if !WcdbSyncStore::exists_for_account(&app.core.store.root, &a) {
        return Ok(Json(json!({"items": []})));
    }
    let sync_store = app.wcdb_sync.open_store(&app.core.store.root, &a)?;
    let kind = q.kind.as_deref().map(WcdbDiffKind::parse);
    let items = sync_store.list_diffs(q.thread_id.as_deref(), kind, q.limit.unwrap_or(100))?;
    Ok(Json(json!({ "items": items })))
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ThreadOverlayQuery {
    limit: Option<usize>,
    after_ts: Option<i64>,
    before_ts: Option<i64>,
    before_local_id: Option<i64>,
}

/// On-demand per-conversation sync and persisted diff overlay:
/// When the user opens a conversation, syncs ONLY that conversation's `Msg_<md5>` table
/// using cached SQLCipher keys, then records the differences for the requested page.
/// Supports unlimited backward cursor pagination (`beforeTs` + `beforeLocalId`).
async fn thread_wcdb_overlay(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path((a, thread)): Path<(String, String)>,
    Query(q): Query<ThreadOverlayQuery>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let own = app.core.profile_username(&a).ok().flatten();
    let _ =
        app.wcdb_sync
            .ensure_auto_configured_from_chatlog(app.core.store.clone(), &a, own.clone());

    // On-demand targeted sync only on head load (paging backward reads already-synced SQLite).
    if q.before_ts.is_none() {
        let store = app.core.store.clone();
        let sync_mgr = app.wcdb_sync.clone();
        let acc = a.clone();
        let tid = thread.clone();
        let own_clone = own.clone();
        let _ = tokio::task::spawn_blocking(move || {
            let _ = sync_mgr.sync_thread_now(&store, &acc, &tid, own_clone.as_deref());
        })
        .await;
    }

    let limit = q.limit.unwrap_or(200).clamp(1, 500);
    if !WcdbSyncStore::exists_for_account(&app.core.store.root, &a) {
        let recalled_snapshots = app.core.list_recalled_snapshots(&a, Some(&thread), limit)?;
        return Ok(Json(json!({
            "threadId": thread, "diffs": [], "nativeOnlyMessages": [],
            "recalledSnapshots": recalled_snapshots, "stickersByServerId": {},
            "forwardsByServerId": {}, "hasMoreNative": false, "oldestNativeCursor": null,
        })));
    }
    let sync_store = app.wcdb_sync.open_store(&app.core.store.root, &a)?;
    let (native_messages, has_more_native) = sync_store.native_messages_for_thread_page(
        &thread,
        q.after_ts,
        q.before_ts,
        q.before_local_id,
        limit,
    )?;
    let oldest_native_cursor = native_messages.first().map(|m| {
        json!({
            "beforeTs": m.created_at,
            "beforeLocalId": m.local_id,
        })
    });

    let bounds = native_messages
        .iter()
        .map(|msg| msg.created_at)
        .min()
        .zip(native_messages.iter().map(|msg| msg.created_at).max());
    let targets: Vec<_> = native_messages
        .iter()
        .map(|msg| (thread.clone(), msg.server_id.clone()))
        .collect();
    let snapshots = app
        .core
        .read(&a, {
            let a = a.clone();
            let thread = thread.clone();
            move |core| {
                overlay_agent_snapshots(core, &a, &thread, limit, q.before_ts, bounds, &targets)
            }
        })
        .await?;
    // A mirrored row outside this page (e.g. the other side of a tied cursor)
    // isn't agent-only. Check the mirror before recording that classification.
    let native_ids: std::collections::BTreeSet<_> = native_messages
        .iter()
        .map(|msg| msg.server_id.as_str())
        .collect();
    let mirrored_outside_page = sync_store.mirrored_server_ids(
        &thread,
        snapshots
            .iter()
            .map(|m| m.server_id.as_str())
            .filter(|id| !native_ids.contains(id)),
    )?;
    let agent_snapshots: Vec<_> = snapshots
        .into_iter()
        .filter(|m| !mirrored_outside_page.contains(&m.server_id))
        .collect();
    let diffs = wechat_wcdb_sync::compute_thread_diffs_in_memory(
        &thread,
        &native_messages,
        &agent_snapshots,
    );
    sync_store.upsert_diffs(&diffs)?;
    let recalled_snapshots = app.core.list_recalled_snapshots(&a, Some(&thread), limit)?;

    let mut stickers_by_server_id = serde_json::Map::new();
    let mut forwards_by_server_id = serde_json::Map::new();
    for m in &native_messages {
        if m.sticker_cdn_url.is_some() || m.sticker_thumb_url.is_some() {
            stickers_by_server_id.insert(
                m.server_id.clone(),
                json!({
                    "cdnUrl": m.sticker_cdn_url,
                    "thumbUrl": m.sticker_thumb_url,
                    "width": m.sticker_width,
                    "height": m.sticker_height,
                }),
            );
        }
        if let Some(ref fwd) = m.forward_record {
            if let Ok(val) = serde_json::to_value(fwd) {
                forwards_by_server_id.insert(m.server_id.clone(), val);
            }
        }
    }

    let native_only_ids: std::collections::BTreeSet<&str> = diffs
        .iter()
        .filter(|d| d.kind == WcdbDiffKind::NativeOnly)
        .map(|d| d.server_id.as_str())
        .collect();
    let native_only_messages: Vec<_> = native_messages
        .into_iter()
        .filter(|m| native_only_ids.contains(m.server_id.as_str()))
        .collect();

    Ok(Json(json!({
        "threadId": thread,
        "diffs": diffs,
        "nativeOnlyMessages": native_only_messages,
        "recalledSnapshots": recalled_snapshots,
        "stickersByServerId": stickers_by_server_id,
        "forwardsByServerId": forwards_by_server_id,
        "hasMoreNative": has_more_native,
        "oldestNativeCursor": oldest_native_cursor,
    })))
}

fn overlay_agent_snapshots(
    core: &wechat_core::Core,
    account: &str,
    thread: &str,
    limit: usize,
    before_ts: Option<i64>,
    bounds: Option<(i64, i64)>,
    targets: &[(String, String)],
) -> anyhow::Result<Vec<AgentMessageSnapshot>> {
    let mut snapshots = std::collections::BTreeMap::new();
    let mut cursor = None;
    let mut pages = 0;
    let target_ids: std::collections::BTreeSet<_> =
        targets.iter().map(|(_, id)| id.as_str()).collect();
    let snapshot = |item: &Value| {
        Some(AgentMessageSnapshot {
            thread_id: thread.to_owned(),
            server_id: item["serverId"].as_str()?.to_owned(),
            body: item["body"].as_str().map(str::to_owned),
            is_recalled: item.get("recall").is_some_and(|v| !v.is_null()),
            message_type: item["type"].as_i64().unwrap_or(0) as i32,
        })
    };
    loop {
        let page = match core.messages(
            account,
            thread,
            Some(if pages == 0 { limit.min(200) } else { 200 }),
            cursor,
        ) {
            Ok(page) => page,
            Err(err) if err.to_string() == "profile_keys_missing" => break,
            Err(err) => return Err(err),
        };
        pages += 1;
        let mut crossed_start = false;
        for item in page["items"].as_array().into_iter().flatten() {
            let ts = item["createdAt"]
                .as_str()
                .and_then(|raw| chrono::DateTime::parse_from_rfc3339(raw).ok())
                .map(|ts| ts.timestamp());
            if let Some((min, max)) = bounds {
                if ts.is_some_and(|ts| ts < min.saturating_sub(60)) {
                    crossed_start = true;
                    continue;
                }
                if before_ts.is_some() && ts.is_some_and(|ts| ts > max.saturating_add(60)) {
                    continue;
                }
            } else if before_ts.is_some_and(|before| ts.is_none_or(|ts| ts > before)) {
                continue;
            }
            if let Some(item) = snapshot(item) {
                // The margin is for matching timestamps that differ across profiles,
                // not for classifying messages outside a backward page as agent-only.
                if before_ts.is_none()
                    || target_ids.contains(item.server_id.as_str())
                    || bounds
                        .is_none_or(|(min, max)| ts.is_some_and(|ts| (min..=max).contains(&ts)))
                {
                    snapshots.insert(item.server_id.clone(), item);
                }
            }
        }
        cursor = page["nextCursor"].as_str().map(str::to_owned);
        if crossed_start || cursor.is_none() || bounds.is_none() {
            break;
        }
        if before_ts.is_none() && pages == 5 {
            // Keep head loads bounded. Exact lookups cover old native IDs even if
            // the last scanned profile page is still newer than the native window.
            let reader = core.profile_reader(account)?;
            let own = core.profile_username(account)?;
            let remaining: Vec<_> = targets
                .iter()
                .filter(|(_, id)| !snapshots.contains_key(id))
                .cloned()
                .collect();
            for batch in remaining.chunks(200) {
                reader.visit_messages_by_server_ids::<anyhow::Error>(
                    batch,
                    own.as_deref(),
                    |msg| {
                        let id = wechat_core::message_id(&msg.id)?;
                        if let Some(item) = snapshot(&core.message(account, &id)?) {
                            snapshots.insert(item.server_id.clone(), item);
                        }
                        Ok(())
                    },
                )?;
            }
            break;
        }
    }
    Ok(snapshots.into_values().collect())
}

fn collect_sticker_meta_into(
    st: wechat_wcdb_sync::StickerMeta,
    req: &mut wechat_core::StickerFetchRequest,
) {
    let mut push_plain = |u: Option<String>| {
        if let Some(s) = u.filter(|v| !v.trim().is_empty() && is_safe_sticker_url(v)) {
            if !req.plain_urls.contains(&s) {
                req.plain_urls.push(s);
            }
        }
    };
    push_plain(st.cdn_url);
    push_plain(st.extern_url);
    push_plain(st.thumb_url);
    if req.encrypt_url.is_none() {
        req.encrypt_url = st
            .encrypt_url
            .filter(|v| !v.trim().is_empty() && is_safe_sticker_url(v));
    }
    if req.aes_key_hex.is_none() {
        req.aes_key_hex = st.aes_key;
    }
    if req.tp_url.is_none() {
        req.tp_url = st.tp_url;
    }
    if req.tp_auth_key.is_none() {
        req.tp_auth_key = st.tp_auth_key;
    }
    if req.md5.is_none() {
        req.md5 = st.md5;
    }
}

async fn wcdb_sticker_proxy(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Query(q): Query<StickerProxyQuery>,
) -> ApiResult<impl IntoResponse> {
    c.require(Some(&a), "read")?;
    let raw_url = q
        .url
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let thread_id = q
        .thread_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let server_id = q
        .server_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    if raw_url.is_none() && server_id.is_none() {
        return Err(ApiError(StatusCode::BAD_REQUEST, "invalid_sticker_url"));
    }
    if let Some(ref u) = raw_url {
        if !is_safe_sticker_url(u) {
            return Err(ApiError(StatusCode::BAD_REQUEST, "invalid_sticker_url"));
        }
    }
    let core = app.core.clone();
    let sync_mgr = app.wcdb_sync.clone();
    let acc = a.clone();
    let (mime, bytes) = tokio::task::spawn_blocking(move || {
        let mut req = wechat_core::StickerFetchRequest::default();
        if let Some(ref srv_id) = server_id {
            if let Ok(sync_store) = sync_mgr.open_store(&core.store.root, &acc) {
                if let Ok(Some(nm)) = sync_store.find_native_message(thread_id.as_deref(), srv_id) {
                    if let Some(st) = nm.sticker {
                        collect_sticker_meta_into(st, &mut req);
                    }
                    for u in [nm.sticker_cdn_url, nm.sticker_thumb_url]
                        .into_iter()
                        .flatten()
                    {
                        if is_safe_sticker_url(&u) && !req.plain_urls.contains(&u) {
                            req.plain_urls.push(u);
                        }
                    }
                }
            }
        }
        if let Some(u) = raw_url {
            if !req.plain_urls.contains(&u) {
                req.plain_urls.push(u);
            }
        }
        core.fetch_and_decode_sticker(&acc, &req)
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))?
    .ok_or(ApiError(StatusCode::BAD_GATEWAY, "sticker_fetch_failed"))?;

    Ok((
        [
            (header::CONTENT_TYPE, mime),
            (header::CACHE_CONTROL, "private, max-age=86400"),
        ],
        bytes,
    ))
}

async fn message_sticker_fallback(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path((a, id)): Path<(String, String)>,
) -> ApiResult<impl IntoResponse> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let core = app.core.clone();
    let sync_mgr = app.wcdb_sync.clone();
    let acc = a.clone();
    let msg_id = id.clone();

    let fetched = tokio::task::spawn_blocking(move || -> Option<(&'static str, Vec<u8>)> {
        let mut req = wechat_core::StickerFetchRequest::default();

        // 1. Extract all sticker URLs, encrypturl+aeskey, tpurl+tpauthkey, and md5 from agent-wechat profile DB XML.
        if let Ok(Some((msg_type, peer, server_id, raw_text))) =
            core.raw_message_content(&acc, &msg_id)
        {
            let is_chatroom = peer.as_deref().is_some_and(|p| p.ends_with("@chatroom"));
            let parsed = wechat_wcdb_sync::parse_native_message(
                if msg_type == 49 { 47 } else { msg_type },
                None,
                raw_text.as_deref(),
                None,
                is_chatroom,
            );
            if let Some(st) = parsed.sticker {
                collect_sticker_meta_into(st, &mut req);
            }
            // 2. Also check native WCDB mirror by exact (thread_id, server_id) (no 500-row cap!).
            if let (Some(thread_id), Some(srv_id)) = (peer, server_id) {
                if let Ok(sync_store) = sync_mgr.open_store(&core.store.root, &acc) {
                    if let Ok(Some(nm)) = sync_store.find_native_message(Some(&thread_id), &srv_id)
                    {
                        if let Some(st) = nm.sticker {
                            collect_sticker_meta_into(st, &mut req);
                        }
                        for u in [nm.sticker_cdn_url, nm.sticker_thumb_url]
                            .into_iter()
                            .flatten()
                        {
                            if is_safe_sticker_url(&u) && !req.plain_urls.contains(&u) {
                                req.plain_urls.push(u);
                            }
                        }
                    }
                }
            }
        }

        core.fetch_and_decode_sticker(&acc, &req)
    })
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))?
    .ok_or(ApiError(
        StatusCode::NOT_FOUND,
        "sticker_fallback_unavailable",
    ))?;

    Ok((
        [
            (header::CONTENT_TYPE, fetched.0),
            (header::CACHE_CONTROL, "private, max-age=86400"),
        ],
        fetched.1,
    ))
}

fn find_forward_item_remote<'a>(
    items: &'a [wechat_wcdb_sync::ForwardRecordItem],
    data_id: Option<&str>,
    md5: Option<&str>,
    thumb_md5: Option<&str>,
) -> Option<&'a wechat_wcdb_sync::NativeRemoteMedia> {
    for item in items {
        let id_match = data_id
            .filter(|s| !s.is_empty())
            .is_some_and(|id| item.data_id.as_deref() == Some(id));
        let md5_match = md5.filter(|s| !s.is_empty()).is_some_and(|m| {
            item.md5
                .as_deref()
                .is_some_and(|v| v.eq_ignore_ascii_case(m))
        });
        let thumb_match = thumb_md5.filter(|s| !s.is_empty()).is_some_and(|m| {
            item.thumb_md5
                .as_deref()
                .is_some_and(|v| v.eq_ignore_ascii_case(m))
        });
        if (id_match || md5_match || thumb_match) && item.remote.is_some() {
            return item.remote.as_ref();
        }
        if let Some(nested) = find_forward_item_remote(&item.children, data_id, md5, thumb_md5) {
            return Some(nested);
        }
    }
    None
}

async fn wcdb_media(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Query(q): Query<WcdbMediaQuery>,
) -> ApiResult<impl IntoResponse> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let kind = q.kind.unwrap_or_else(|| "image".to_owned());
    if !matches!(kind.as_str(), "image" | "video" | "file" | "voice") {
        return Err(ApiError(StatusCode::BAD_REQUEST, "invalid_media_kind"));
    }
    if kind == "voice" && q.server_id.as_deref().unwrap_or("").trim().is_empty() {
        return Err(ApiError(StatusCode::BAD_REQUEST, "missing_server_id"));
    }
    if kind != "voice"
        && q.md5.as_deref().unwrap_or("").trim().is_empty()
        && q.thumb_md5.as_deref().unwrap_or("").trim().is_empty()
        && q.file_name.as_deref().unwrap_or("").trim().is_empty()
        && q.server_id.as_deref().unwrap_or("").trim().is_empty()
    {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "missing_media_identifier",
        ));
    }

    let core = app.core.clone();
    let store = app.core.store.clone();
    let sync_mgr = app.wcdb_sync.clone();
    let own = app.core.profile_username(&a).ok().flatten();
    let acc = a.clone();
    let md5 = q.md5;
    let thumb_md5 = q.thumb_md5;
    let file_name = q.file_name;
    let file_size = q.file_size;
    let server_id = q.server_id;
    let thread_id = q.thread_id;
    let data_id = q.data_id;

    let outcome = tokio::task::spawn_blocking(
        move || -> Result<(String, Vec<u8>), (StatusCode, &'static str)> {
            // 1. Try local macOS native WCDB disk cache first (fast, works even for expired media).
            if kind == "voice" {
                let sid = server_id.as_deref().unwrap_or("");
                if let Ok(Some(raw)) = sync_mgr.load_voice(store.clone(), &acc, own.clone(), sid) {
                    if wechat_protocol::silk::is_silk(&raw) {
                        if let Ok(pcm) = wechat_protocol::silk::decode(&raw) {
                            if let Ok(wav) = wechat_protocol::silk::wav(&pcm) {
                                return Ok(("audio/wav".to_owned(), wav));
                            }
                        }
                    }
                    let mime = if raw.starts_with(b"RIFF") {
                        "audio/wav"
                    } else if raw.starts_with(b"ID3")
                        || (raw.len() >= 2 && raw[0] == 0xFF && (raw[1] & 0xE0) == 0xE0)
                    {
                        "audio/mpeg"
                    } else if raw.starts_with(b"OggS") {
                        "audio/ogg"
                    } else {
                        "application/octet-stream"
                    };
                    return Ok((mime.to_owned(), raw));
                }
            } else if let Ok(Some(loaded)) = sync_mgr.load_media(
                store.clone(),
                &acc,
                own.clone(),
                &kind,
                md5.as_deref(),
                thumb_md5.as_deref(),
                file_name.as_deref(),
                file_size,
            ) {
                return Ok((loaded.mime, loaded.bytes));
            }

            // 2. Fallback: download via active wechat-protocol CDN / TP / Voice RPC session
            // using stored XML metadata in wcdb_sync.sqlite, and persist to local disk cache.
            let Some(sid) = server_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                return Err((StatusCode::NOT_FOUND, "media_not_found"));
            };
            let Ok(sync_store) = sync_mgr.open_store(&store.root, &acc) else {
                return Err((StatusCode::NOT_FOUND, "media_not_found"));
            };
            let Ok(Some(nm)) = sync_store.find_native_message(thread_id.as_deref(), sid) else {
                return Err((StatusCode::NOT_FOUND, "media_not_found"));
            };
            let remote = if data_id.as_deref().is_some_and(|s| !s.is_empty()) {
                nm.forward_record
                    .as_ref()
                    .and_then(|fwd| {
                        find_forward_item_remote(
                            &fwd.items,
                            data_id.as_deref(),
                            md5.as_deref(),
                            thumb_md5.as_deref(),
                        )
                    })
                    .cloned()
            } else {
                nm.media
                    .as_ref()
                    .and_then(|m| m.remote.clone())
                    .or_else(|| {
                        nm.forward_record.as_ref().and_then(|fwd| {
                            find_forward_item_remote(
                                &fwd.items,
                                None,
                                md5.as_deref(),
                                thumb_md5.as_deref(),
                            )
                            .cloned()
                        })
                    })
            };
            let Some(remote) = remote else {
                return Err((StatusCode::NOT_FOUND, "media_not_found"));
            };
            let cache_key = if let Some(m) = md5.as_deref().filter(|s| !s.is_empty()) {
                format!("{kind}_{m}")
            } else if let Some(did) = data_id.as_deref().filter(|s| !s.is_empty()) {
                format!("{kind}_{sid}_{did}")
            } else {
                format!("{kind}_{sid}")
            };
            let req = wechat_core::WcdbRemoteMediaRequest {
                kind: kind.clone(),
                cache_key,
                server_id: Some(sid.to_owned()),
                file_name: file_name.clone(),
                cdn_url: remote.cdn_url,
                cdn_fallback_url: remote.cdn_fallback_url,
                aes_key_hex: remote.aes_key,
                fallback_aes_key_hex: remote.fallback_aes_key,
                tp_url: remote.tp_url,
                tp_auth_key: remote.tp_auth_key,
                file_type: remote.file_type,
                expected_bytes: remote.expected_bytes.or(file_size),
                voice_format: remote.voice_format,
                candidates: remote
                    .candidates
                    .into_iter()
                    .map(|c| wechat_core::WcdbRemoteCdnCandidate {
                        file_id: c.file_id,
                        aes_key_hex: c.aes_key,
                        file_type: c.file_type,
                        expected_bytes: c.expected_bytes,
                    })
                    .collect(),
            };
            match core.download_wcdb_remote_media(&acc, &req) {
                Ok(res) => Ok((res.mime, res.bytes)),
                Err(err) => {
                    let msg = err.to_string();
                    eprintln!("[wcdb_media] remote download failed kind={kind} sid={sid}: {msg}");
                    if msg.contains("media_expired") {
                        Err((StatusCode::GONE, "media_expired"))
                    } else if msg.contains("auth_required") {
                        Err((StatusCode::UNAUTHORIZED, "auth_required"))
                    } else {
                        Err((StatusCode::NOT_FOUND, "media_not_found"))
                    }
                }
            }
        },
    )
    .await
    .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))?;

    let (mime, bytes) = outcome.map_err(|(status, code)| ApiError(status, code))?;
    Ok((
        [
            (header::CONTENT_TYPE, mime),
            (header::CACHE_CONTROL, "private, max-age=86400".to_owned()),
        ],
        bytes,
    ))
}

// ── Keyword Message Push & Scheduled Summary HTTP Routes ────────────────────

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct LimitQuery {
    limit: Option<usize>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct SummaryLlmUpdateRequest {
    provider: Option<String>,
    base_url: Option<String>,
    model: Option<String>,
    api_key: Option<String>,
}

#[derive(Deserialize, Default, schemars::JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SummaryRunRequest {
    /// Mark this run as a preview.
    preview: Option<bool>,
    /// Submit the resulting summary now; requires send scope.
    send_now: Option<bool>,
    /// Override the configured recipient IDs when non-empty.
    recipients: Option<Vec<String>>,
    /// Record any submissions as test attempts.
    is_test: Option<bool>,
}

#[derive(Deserialize, Default, schemars::JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SummarySendRequest {
    /// Override the configured recipient IDs when non-empty.
    recipients: Option<Vec<String>>,
    /// Record these submissions as test attempts.
    is_test: Option<bool>,
}

#[derive(Deserialize, Default, schemars::JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SummaryLlmTestRequest {
    /// Override the saved API base URL.
    base_url: Option<String>,
    /// Override the saved model.
    model: Option<String>,
    /// Override the saved API key without storing it.
    api_key: Option<String>,
}

#[derive(Deserialize, Default, schemars::JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SummaryClearQuery {
    /// Only delete jobs for this rule.
    rule_id: Option<String>,
    /// Only delete jobs with this delivery status; sent includes submitted and partial.
    delivery_status: Option<String>,
}

async fn get_keyword_push_config(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let cfg = app.core.store.load_keyword_push_config(&a)?;
    let own = app.core.profile_username(&a).ok().flatten();
    let extra = wechat_wcdb_sync::discover_local_chatlog_extra_config(own.as_deref());
    Ok(Json(json!({
        "config": cfg,
        "chatlogDetected": extra.found,
        "chatlogHasHook": extra.hook_keywords.as_deref().is_some_and(|s| !s.is_empty())
            || extra.hook_post_url.as_deref().is_some_and(|s| !s.is_empty())
            || extra.hook_native_targets.as_deref().is_some_and(|s| !s.is_empty()),
    })))
}

async fn put_keyword_push_config(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Json(mut cfg): Json<wechat_store::KeywordPushConfig>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    if cfg.effective_at <= 0 && !cfg.paused {
        cfg.effective_at = wechat_store::unix_seconds();
    }
    app.core.store.save_keyword_push_config(&a, &cfg)?;
    let saved = app.core.store.load_keyword_push_config(&a)?;
    Ok(Json(json!({ "config": saved })))
}

async fn import_keyword_push_from_chatlog(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let own = app.core.profile_username(&a).ok().flatten();
    let extra = wechat_wcdb_sync::discover_local_chatlog_extra_config(own.as_deref());
    if !extra.found {
        return Err(ApiError(StatusCode::NOT_FOUND, "chatlog_config_not_found"));
    }
    let cfg = wechat_store::KeywordPushConfig {
        paused: extra.hook_paused.unwrap_or(true),
        keywords: extra.hook_keywords.unwrap_or_default(),
        keyword_mode: extra.hook_keyword_mode.unwrap_or_else(|| "text".into()),
        notify_mode: extra.hook_notify_mode.unwrap_or_else(|| "post".into()),
        native_targets: extra.hook_native_targets.unwrap_or_default(),
        post_url: extra.hook_post_url.unwrap_or_default(),
        before_count: extra.hook_before_count.unwrap_or(0),
        after_count: extra.hook_after_count.unwrap_or(0),
        forward_all: extra.hook_forward_all.unwrap_or(false),
        forward_contacts: extra.hook_forward_contacts.unwrap_or_default(),
        forward_chatrooms: extra.hook_forward_chatrooms.unwrap_or_default(),
        effective_at: extra
            .hook_effective_at
            .filter(|&t| t > 0)
            .unwrap_or_else(wechat_store::unix_seconds),
        updated_at: chrono::Utc::now().to_rfc3339(),
    };
    app.core.store.save_keyword_push_config(&a, &cfg)?;
    let saved = app.core.store.load_keyword_push_config(&a)?;
    Ok(Json(json!({
        "imported": true,
        "matchedAccount": extra.matched_account,
        "config": saved,
    })))
}

async fn test_keyword_push(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let res = app.core.test_keyword_push(&a).await?;
    Ok(Json(res))
}

async fn list_keyword_push_logs(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Query(q): Query<LimitQuery>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let items = app
        .core
        .store
        .list_keyword_push_logs(&a, q.limit.unwrap_or(50))?;
    Ok(Json(json!({ "items": items })))
}

async fn get_scheduled_summaries(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Query(q): Query<LimitQuery>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let llm = app.core.store.load_summary_llm_config(&a)?;
    let rules = app.core.store.list_summary_rules(&a)?;
    let jobs = app
        .core
        .store
        .list_summary_jobs(&a, q.limit.unwrap_or(30))?;
    let own = app.core.profile_username(&a).ok().flatten();
    let extra = wechat_wcdb_sync::discover_local_chatlog_extra_config(own.as_deref());
    Ok(Json(json!({
        "llm": {
            "provider": llm.provider,
            "baseUrl": llm.base_url,
            "model": llm.model,
            "apiKeySet": !llm.api_key.trim().is_empty(),
            "updatedAt": llm.updated_at,
        },
        "rules": rules,
        "jobs": jobs,
        "chatlogDetected": extra.found,
        "chatlogHasDeepseekKey": extra.deepseek_api_key.is_some(),
    })))
}

async fn put_summary_llm_config(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Json(req): Json<SummaryLlmUpdateRequest>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let mut cfg = app.core.store.load_summary_llm_config(&a)?;
    if let Some(p) = req.provider.filter(|s| !s.trim().is_empty()) {
        cfg.provider = p.trim().to_owned();
    }
    if let Some(u) = req.base_url.filter(|s| !s.trim().is_empty()) {
        if u.trim().trim_end_matches('/') != cfg.base_url.trim().trim_end_matches('/') {
            c.require(Some(&a), "admin")?;
        }
        cfg.base_url = u.trim().to_owned();
    }
    if let Some(m) = req.model.filter(|s| !s.trim().is_empty()) {
        cfg.model = m.trim().to_owned();
    }
    if let Some(k) = req.api_key {
        let trimmed = k.trim();
        if !trimmed.is_empty() {
            cfg.api_key = trimmed.to_owned();
        }
    }
    app.core.store.save_summary_llm_config(&a, &cfg)?;
    Ok(Json(json!({
        "llm": {
            "provider": cfg.provider,
            "baseUrl": cfg.base_url,
            "model": cfg.model,
            "apiKeySet": !cfg.api_key.trim().is_empty(),
        }
    })))
}

async fn test_summary_llm(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    body: Option<Json<SummaryLlmTestRequest>>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let input = body.map(|body| body.0).unwrap_or_default();
    if let Some(base) = input
        .base_url
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let saved = app.core.store.load_summary_llm_config(&a)?;
        if base.trim_end_matches('/') != saved.base_url.trim().trim_end_matches('/') {
            c.require(Some(&a), "admin")?;
        }
    }
    Ok(Json(
        app.core
            .test_summary_llm(
                &a,
                input.base_url.as_deref(),
                input.model.as_deref(),
                input.api_key.as_deref(),
            )
            .await?,
    ))
}

async fn upsert_summary_rule(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Json(mut rule): Json<wechat_store::ScheduledSummaryRule>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    if rule.auto_send {
        c.require(Some(&a), "send")?;
    }
    app.core.store.account(&a)?;
    if rule.id.trim().is_empty() {
        rule.id = format!("rule_{}", uuid::Uuid::new_v4().simple());
    }
    if rule.timezone.trim().is_empty() {
        rule.timezone = "Asia/Shanghai".into();
    }
    if rule.enabled {
        rule.next_at =
            wechat_core::Core::compute_next_summary_at(&rule, wechat_store::unix_seconds());
    }
    app.core.store.upsert_summary_rule(&a, &rule)?;
    let rules = app.core.store.list_summary_rules(&a)?;
    Ok(Json(json!({ "rule": rule, "rules": rules })))
}

async fn delete_summary_rule(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path((a, id)): Path<(String, String)>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let deleted = app.core.store.delete_summary_rule(&a, &id)?;
    Ok(Json(json!({ "deleted": deleted })))
}

async fn run_summary_rule(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path((a, id)): Path<(String, String)>,
    body: Option<Json<SummaryRunRequest>>,
) -> ApiResult<Json<Value>> {
    let req = body.map(|b| b.0).unwrap_or_default();
    let send_now = req.send_now.unwrap_or(false);
    c.require(Some(&a), if send_now { "send" } else { "read" })?;
    app.core.store.account(&a)?;
    let preview = req.preview.unwrap_or(!send_now);
    let job = app
        .core
        .run_scheduled_summary_job_with_options(
            &a,
            &id,
            preview,
            send_now,
            req.recipients,
            req.is_test.unwrap_or(false),
        )
        .await?;
    Ok(Json(json!({ "job": job })))
}

async fn send_summary_job(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path((a, id)): Path<(String, String)>,
    body: Option<Json<SummarySendRequest>>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "send")?;
    app.core.store.account(&a)?;
    let req = body.map(|b| b.0).unwrap_or_default();
    let job = app
        .core
        .send_summary_job_to_recipients_with_options(
            &a,
            &id,
            req.recipients,
            req.is_test.unwrap_or(false),
        )
        .await?;
    Ok(Json(json!({ "job": job })))
}

async fn list_summary_jobs(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Query(q): Query<SummaryJobQuery>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let items = app
        .core
        .store
        .list_summary_jobs_filtered(&a, &q)
        .map_err(summary_history_error)?;
    Ok(Json(json!({ "items": items })))
}

async fn delete_summary_job(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path((a, id)): Path<(String, String)>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "admin")?;
    app.core.store.account(&a)?;
    let deleted = app.core.store.delete_summary_job(&a, &id)?;
    Ok(Json(json!({ "deleted": deleted })))
}

async fn clear_summary_jobs(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    Query(q): Query<SummaryClearQuery>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "admin")?;
    app.core.store.account(&a)?;
    let count = app
        .core
        .store
        .clear_summary_jobs(&a, q.rule_id.as_deref(), q.delivery_status.as_deref())
        .map_err(summary_history_error)?;
    Ok(Json(json!({ "deletedCount": count })))
}

fn summary_history_error(error: anyhow::Error) -> ApiError {
    match error.to_string().as_str() {
        "invalid_summary_delivery_status" => {
            ApiError(StatusCode::BAD_REQUEST, "invalid_summary_delivery_status")
        }
        "empty_summary_history_filter" => {
            ApiError(StatusCode::BAD_REQUEST, "empty_summary_history_filter")
        }
        _ => error.into(),
    }
}

async fn import_summary_from_chatlog(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let own = app.core.profile_username(&a).ok().flatten();
    let extra = wechat_wcdb_sync::discover_local_chatlog_extra_config(own.as_deref());
    if !extra.found {
        return Err(ApiError(StatusCode::NOT_FOUND, "chatlog_config_not_found"));
    }
    let mut imported_key = false;
    if let Some(key) = extra.deepseek_api_key {
        let mut cfg = app.core.store.load_summary_llm_config(&a)?;
        cfg.provider = "deepseek".into();
        cfg.base_url = "https://api.deepseek.com".into();
        cfg.model = extra
            .deepseek_model
            .filter(|m| !m.trim().is_empty())
            .unwrap_or_else(|| "deepseek-chat".into());
        cfg.api_key = key;
        app.core.store.save_summary_llm_config(&a, &cfg)?;
        imported_key = true;
    }
    Ok(Json(json!({
        "imported": true,
        "importedApiKey": imported_key,
        "matchedAccount": extra.matched_account,
    })))
}

pub(crate) fn routes() -> Router<App> {
    Router::new()
        .api_route("/v1/accounts/{a}/mentions", get(list_mentions))
        .api_route(
            "/v1/accounts/{a}/mentions/backfill",
            post(backfill_mentions),
        )
        .api_route(
            "/v1/accounts/{a}/recalls/snapshots",
            get(list_recalled_snapshots),
        )
        .api_route(
            "/v1/accounts/{a}/recalls/snapshots/{thread}/{server}",
            get(get_recalled_snapshot),
        )
        .api_route("/v1/accounts/{a}/wcdb-sync/discover", get(wcdb_discover))
        .api_route("/v1/accounts/{a}/wcdb-sync/status", get(wcdb_status))
        .api_route(
            "/v1/accounts/{a}/wcdb-sync/keys/status",
            get(wcdb_key_readiness),
        )
        .api_route(
            "/v1/accounts/{a}/wcdb-sync/keys/image",
            put(wcdb_save_image_key),
        )
        .api_route("/v1/accounts/{a}/wcdb-sync/config", put(wcdb_configure))
        .api_route(
            "/v1/accounts/{a}/wcdb-sync/import-chatlog",
            post(wcdb_import_chatlog),
        )
        .api_route(
            "/v1/accounts/{a}/wcdb-sync/extract-keys",
            post(wcdb_extract_keys),
        )
        .api_route("/v1/accounts/{a}/wcdb-sync/run", post(wcdb_sync_now))
        .api_route("/v1/accounts/{a}/wcdb-sync/diffs", get(wcdb_list_diffs))
        .api_route(
            "/v1/accounts/{a}/wcdb-sync/sticker",
            get(wcdb_sticker_proxy),
        )
        .api_route("/v1/accounts/{a}/wcdb-sync/media", get(wcdb_media))
        .api_route(
            "/v1/accounts/{a}/messages/{id}/sticker-fallback",
            get(message_sticker_fallback),
        )
        .api_route(
            "/v1/accounts/{a}/threads/{thread}/wcdb-overlay",
            get(thread_wcdb_overlay),
        )
        .api_route(
            "/v1/accounts/{a}/keyword-push/config",
            get(get_keyword_push_config).put(put_keyword_push_config),
        )
        .api_route(
            "/v1/accounts/{a}/keyword-push/import-chatlog",
            post(import_keyword_push_from_chatlog),
        )
        .api_route(
            "/v1/accounts/{a}/keyword-push/test",
            post(test_keyword_push),
        )
        .api_route(
            "/v1/accounts/{a}/keyword-push/logs",
            get(list_keyword_push_logs),
        )
        .api_route(
            "/v1/accounts/{a}/scheduled-summaries",
            get(get_scheduled_summaries),
        )
        .api_route(
            "/v1/accounts/{a}/scheduled-summaries/llm",
            put(put_summary_llm_config),
        )
        .api_route(
            "/v1/accounts/{a}/scheduled-summaries/llm/test",
            post(test_summary_llm),
        )
        .api_route(
            "/v1/accounts/{a}/scheduled-summaries/rules",
            put(upsert_summary_rule).post(upsert_summary_rule),
        )
        .api_route(
            "/v1/accounts/{a}/scheduled-summaries/rules/{id}",
            axum::routing::delete(delete_summary_rule),
        )
        .api_route(
            "/v1/accounts/{a}/scheduled-summaries/rules/{id}/run",
            post(run_summary_rule),
        )
        .api_route(
            "/v1/accounts/{a}/scheduled-summaries/jobs",
            get(list_summary_jobs).delete(clear_summary_jobs),
        )
        .api_route(
            "/v1/accounts/{a}/scheduled-summaries/jobs/{id}",
            delete(delete_summary_job),
        )
        .api_route(
            "/v1/accounts/{a}/scheduled-summaries/jobs/{id}/send",
            post(send_summary_job),
        )
        .api_route(
            "/v1/accounts/{a}/scheduled-summaries/import-chatlog",
            post(import_summary_from_chatlog),
        )
}

#[cfg(test)]
mod wcdb_overlay_tests {
    use super::*;
    use crate::wcdb_test_support::{fixture, get, TOKEN};
    use axum::{body::Body, http::Request};
    use http_body_util::BodyExt;
    use sha2::{Digest, Sha256};
    use tower::ServiceExt;

    fn assert_global_counts(body: &Value) {
        assert_eq!(body["matchedCount"], 1);
        assert_eq!(body["nativeOnlyCount"], 1);
        assert_eq!(body["agentOnlyCount"], 1);
        assert_eq!(body["syncedMessages"], 2);
        assert_eq!(body["agentTotalMessages"], 2);
    }

    #[tokio::test]
    async fn wcdb_key_status_checks_supplied_keys_without_returning_them() {
        let (tmp, core, app) = fixture(false);
        let db_secret = "ab".repeat(32);
        let img_secret = "synthetic-key-01";
        let db_storage = tmp.path().join("db_storage/message");
        std::fs::create_dir_all(&db_storage).unwrap();
        std::fs::write(db_storage.join("one.db"), b"incomplete").unwrap();
        std::fs::write(
            tmp.path().join("keys.json"),
            json!({ "message/one.db": db_secret }).to_string(),
        )
        .unwrap();
        wechat_wcdb_sync::image_key::save_image_key(
            &core.store.root,
            "one",
            tmp.path(),
            img_secret,
            None,
            img_secret,
        )
        .unwrap();

        let body = get(&app, "/v1/accounts/one/wcdb-sync/keys/status").await;
        assert_eq!(body["databaseKey"]["present"], true);
        assert_eq!(body["databaseKey"]["verifiedDatabases"], 0);
        assert_eq!(body["databaseKey"]["totalDatabases"], 1);
        assert_eq!(body["imageKey"]["present"], true);
        assert_eq!(body["imageKey"]["verified"], false);
        assert_eq!(body["imageKey"]["method"], "local");
        assert_eq!(body["imageKey"]["templateAvailable"], false);
        assert!(!body.to_string().contains(&db_secret));
        assert!(!body.to_string().contains(img_secret));

        core.store.create_account("unconfigured").unwrap();
        let body = get(&app, "/v1/accounts/unconfigured/wcdb-sync/keys/status").await;
        assert!(body["dataDir"].is_null());
        assert!(!WcdbSyncStore::exists_for_account(
            &core.store.root,
            "unconfigured"
        ));
    }

    #[tokio::test]
    async fn wcdb_key_status_rejects_unapproved_paths_and_other_accounts() {
        let (_tmp, core, app) = fixture(false);
        core.store.create_account("other").unwrap();
        let token = "synthetic-read-for-other-account";
        let hash = format!("{:x}", Sha256::digest(token));
        core.store
            .issue_token(
                "read other",
                &hash,
                &["other".into()],
                &["read".into()],
                None,
            )
            .unwrap();
        let path = "/v1/accounts/one/wcdb-sync/keys/status?nativeDataDir=%2Funrelated";
        for (token, expected) in [
            (token, StatusCode::FORBIDDEN),
            (TOKEN, StatusCode::BAD_REQUEST),
        ] {
            let response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .uri(path)
                        .header("authorization", format!("Bearer {token}"))
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), expected);
        }
    }

    #[tokio::test]
    async fn wcdb_save_image_key_is_admin_only_private_and_verified() {
        let (tmp, core, app) = fixture(false);
        let read_token = "synthetic-wcdb-read";
        core.store
            .issue_token(
                "read one",
                &format!("{:x}", Sha256::digest(read_token)),
                &["one".into()],
                &["read".into()],
                None,
            )
            .unwrap();
        core.store.create_account("unconfigured").unwrap();
        let secret = "synthetic-key-01";
        // V4 Format 2 header, a PKCS#7-padded AES-128-ECB JPEG prefix
        // (ffd8ffe00010 followed by ten 42 bytes), and the XOR'd JPEG end marker.
        let mut sample = vec![7, 8, 0x56, 0x32, 8, 7, 16, 0, 0, 0, 2, 0, 0, 0, 0];
        sample.extend_from_slice(&[
            0x25, 0x4a, 0x06, 0x28, 0x89, 0x1f, 0x0f, 0x2c, 0x05, 0xdf, 0x9f, 0xb0, 0x92, 0xcd,
            0x13, 0x9b, 0x30, 0x55, 0xee, 0x38, 0x25, 0x8b, 0xb1, 0x4d, 0xe4, 0x61, 0x50, 0xe7,
            0x37, 0x9c, 0xb8, 0xbf,
        ]);
        sample.extend_from_slice(&[0xff ^ 0x5a, 0xd9 ^ 0x5a]);
        std::fs::write(tmp.path().join("fixture_t.dat"), sample).unwrap();
        let key_file = core
            .store
            .root
            .join("accounts/one/agent/wcdb_image_key.json");
        let put = |account: &str, token: &str, input: Value| {
            app.clone().oneshot(
                Request::builder()
                    .method("PUT")
                    .uri(format!("/v1/accounts/{account}/wcdb-sync/keys/image"))
                    .header("authorization", format!("Bearer {token}"))
                    .header("content-type", "application/json")
                    .body(Body::from(input.to_string()))
                    .unwrap(),
            )
        };
        for (account, token, input, status, code) in [
            (
                "one",
                read_token,
                json!({"imgKey": secret}),
                StatusCode::FORBIDDEN,
                "forbidden",
            ),
            (
                "one",
                TOKEN,
                json!({"imgKey": secret, "nativeDataDir": "/unrelated"}),
                StatusCode::BAD_REQUEST,
                "wcdb_source_not_allowed",
            ),
            (
                "unconfigured",
                TOKEN,
                json!({"imgKey": secret}),
                StatusCode::CONFLICT,
                "wcdb_profile_not_configured",
            ),
            (
                "one",
                TOKEN,
                json!({"imgKey": "short"}),
                StatusCode::BAD_REQUEST,
                "invalid_image_key",
            ),
            (
                "one",
                TOKEN,
                json!({"imgKey": "é".repeat(65)}),
                StatusCode::BAD_REQUEST,
                "invalid_image_key",
            ),
            (
                "one",
                TOKEN,
                json!({"imgKey": secret, (secret): true}),
                StatusCode::UNPROCESSABLE_ENTITY,
                "invalid_image_key_request",
            ),
        ] {
            let response = put(account, token, input).await.unwrap();
            assert_eq!(response.status(), status);
            let bytes = response.into_body().collect().await.unwrap().to_bytes();
            let body: Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(body, json!({"error": {"code": code}}));
        }
        assert!(!key_file.exists());

        let response = put(
            "one",
            TOKEN,
            json!({
                "imgKey": format!("  {secret}  "),
                "xorKey": 90,
                "nativeDataDir": tmp.path(),
            }),
        )
        .await
        .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let bytes = response.into_body().collect().await.unwrap().to_bytes();
        let body: Value = serde_json::from_slice(&bytes).unwrap();
        let readiness: WcdbKeyReadiness = serde_json::from_value(body.clone()).unwrap();
        assert!(readiness.image_key.present);
        assert!(readiness.image_key.template_available);
        assert!(readiness.image_key.verified);
        assert_eq!(readiness.image_key.method.as_deref(), Some("local"));
        assert!(readiness.image_key.updated_at.is_some());
        assert!(body["imageKey"].get("imgKey").is_none());
        assert!(body["imageKey"].get("xorKey").is_none());
        assert!(!String::from_utf8_lossy(&bytes).contains(secret));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&key_file).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        let saved = wechat_wcdb_sync::image_key::load_saved_image_key(&core.store.root, "one")
            .expect("private image key");
        assert!(saved.img_key.as_str() == secret);
        assert_eq!(saved.xor_key, Some(90));
    }

    #[tokio::test]
    async fn wcdb_configure_starts_watcher_and_returns_category_stats() {
        let (tmp, _core, app) = fixture(true);
        // Neither status nor configure should need a conversation overlay first.
        let initial = get(&app, "/v1/accounts/one/wcdb-sync/status").await;
        assert_global_counts(&initial);
        // The project and mirror each have two rows; the separate native shard is empty.
        let native_dir = tmp.path().join("synthetic");
        let keys_file = tmp.path().join("synthetic-keys.json");
        let password = [42; 32];
        wechat_profile::initialize_profile(&native_dir, &password).unwrap();
        let password_hex = "2a".repeat(password.len());
        std::fs::write(
            &keys_file,
            json!({ "message/message_0.db": password_hex }).to_string(),
        )
        .unwrap();
        let response = app
            .oneshot(
                Request::builder()
                    .method("PUT")
                    .uri("/v1/accounts/one/wcdb-sync/config")
                    .header("authorization", format!("Bearer {TOKEN}"))
                    .header("content-type", "application/json")
                    .body(Body::from(
                        json!({
                            "enabled": true,
                            "nativeDataDir": native_dir,
                            "keysFile": keys_file,
                            "pollIntervalMs": 1000,
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        let status = response.status();
        let body: Value =
            serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["running"], true);
        assert_eq!(body["categoryStats"]["total"], 2);
        assert_eq!(body["categoryStats"]["direct"], 2);
        assert_global_counts(&body);
        assert_eq!(body["nativeTotalMessages"], 0);
        assert_eq!(body["syncRate"], 0.0);
    }

    #[tokio::test]
    async fn wcdb_status_uses_saved_diffs_without_profile_keys() {
        let (_tmp, core, app) = fixture(false);
        let mirror = WcdbSyncStore::open_for_account(&core.store.root, "one").unwrap();
        let diffs = [
            ("11", WcdbDiffKind::ContentDiff),
            ("22", WcdbDiffKind::NativeOnly),
        ]
        .map(|(id, kind)| wechat_wcdb_sync::store::MessageSyncDiff {
            thread_id: "sample-peer".into(),
            server_id: id.into(),
            kind,
            reason: None,
            native_body: None,
            agent_body: None,
            native_recalled: false,
            agent_recalled: false,
            updated_at: "1970-01-01T00:10:00Z".into(),
        });
        mirror.upsert_diffs(&diffs).unwrap();

        let status = get(&app, "/v1/accounts/one/wcdb-sync/status").await;
        assert!(status["agentTotalMessages"].is_null());
        assert_eq!(status["contentDiffCount"], 1);
        assert_eq!(status["nativeOnlyCount"], 1);
        assert_eq!(status["agentOnlyCount"], 0);
        assert_eq!(status["matchedCount"], 0);
    }

    #[tokio::test]
    async fn wcdb_head_overlay_includes_newer_agent_row_until_native_catches_up() {
        let (_tmp, core, app) = fixture(true);
        let overlay = "/v1/accounts/one/threads/sample-peer/wcdb-overlay";

        // The fixture's agent row 33 is at 500, over 60s after the native head at 101.
        let head = get(&app, overlay).await;
        assert!(head["diffs"]
            .as_array()
            .unwrap()
            .iter()
            .any(|diff| diff["serverId"] == "33" && diff["kind"] == "agent_only"));

        let older = get(&app, &format!("{overlay}?beforeTs=150")).await;
        assert!(older["diffs"]
            .as_array()
            .unwrap()
            .iter()
            .all(|diff| diff["serverId"] != "33"));

        let mirror = WcdbSyncStore::open_for_account(&core.store.root, "one").unwrap();
        let mut row = mirror
            .find_native_message(Some("sample-peer"), "11")
            .unwrap()
            .unwrap();
        row.server_id = "33".into();
        row.local_id = 33;
        row.created_at = 500;
        row.body = Some("newer profile row".into());
        mirror.upsert_shard_batch(&[row], &[]).unwrap();

        let head = get(&app, overlay).await;
        assert!(head["diffs"]
            .as_array()
            .unwrap()
            .iter()
            .any(|diff| diff["serverId"] == "33" && diff["kind"] == "matched"));
    }

    #[tokio::test]
    async fn wcdb_backward_overlay_matches_historical_agent_rows_and_persists_diffs() {
        let (_tmp, _core, app) = fixture(true);
        let base = "/v1/accounts/one";
        let overlay = format!("{base}/threads/sample-peer/wcdb-overlay");
        // The latest profile row is newer than this page, which holds the shared older row.
        let page = get(
            &app,
            &format!("{overlay}?beforeTs=101&beforeLocalId=22&limit=1"),
        )
        .await;
        assert_eq!(page["diffs"][0]["serverId"], "11");
        assert_eq!(page["diffs"][0]["kind"], "matched");
        assert_eq!(page["nativeOnlyMessages"].as_array().unwrap().len(), 0);
        let page = get(&app, &format!("{overlay}?beforeTs=150&limit=2")).await;
        assert_eq!(page["nativeOnlyMessages"][0]["serverId"], "22");
        let status = get(&app, &format!("{base}/wcdb-sync/status")).await;
        assert_eq!(status["matchedCount"], 1);
        assert_eq!(status["nativeOnlyCount"], 1);
        assert_eq!(status["categoryStats"]["total"], 2);
        assert_eq!(status["categoryStats"]["direct"], 2);
        let diffs = get(&app, &format!("{base}/wcdb-sync/diffs?kind=native_only")).await;
        assert_eq!(diffs["items"].as_array().unwrap().len(), 1);
        assert_eq!(diffs["items"][0]["serverId"], "22");
    }
}

#[cfg(test)]
mod summary_tests {
    use super::*;
    use axum::{body::Body, http::Request};
    use http_body_util::BodyExt;
    use sha2::{Digest, Sha256};
    use std::sync::Arc;
    use tower::ServiceExt;
    use wechat_store::{ScheduledSummaryJob, Store};

    const OWNER: &str = "synthetic-owner-for-summary-api-tests";
    const READER: &str = "synthetic-reader-for-summary-api-tests";
    const BASE: &str = "/v1/accounts/one/scheduled-summaries";

    fn fixture() -> (tempfile::TempDir, Arc<Store>, Router) {
        let temp = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&temp.path().join("data")).unwrap());
        store.create_account("one").unwrap();
        store
            .issue_token(
                "read",
                &format!("{:x}", Sha256::digest(READER.as_bytes())),
                &["one".into()],
                &["read".into()],
                None,
            )
            .unwrap();
        let app = crate::router(wechat_core::Core::new(store.clone(), None).unwrap(), OWNER);
        (temp, store, app)
    }

    async fn request(
        app: &Router,
        method: &str,
        path: &str,
        token: &str,
        body: Option<Value>,
    ) -> (StatusCode, Value) {
        let mut request = Request::builder()
            .method(method)
            .uri(format!("{BASE}{path}"))
            .header(header::AUTHORIZATION, format!("Bearer {token}"));
        let body = match body {
            Some(value) => {
                request = request.header(header::CONTENT_TYPE, "application/json");
                Body::from(value.to_string())
            }
            None => Body::empty(),
        };
        let response = app
            .clone()
            .oneshot(request.body(body).unwrap())
            .await
            .unwrap();
        let status = response.status();
        let body =
            serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        (status, body)
    }

    #[tokio::test]
    async fn summary_rule_methods_and_send_scope() {
        let (_tmp, _store, app) = fixture();
        let mut rule = json!({
            "id":"synthetic-rule","name":"Legacy","enabled":false,"timezone":"Asia/Shanghai",
            "schedule":"daily","timeHhmm":"08:00","weekday":1,"hours":24,"windowKind":"hours",
            "autoSend":false,"sources":[],"recipients":[],"focus":"","combined":true,"nextAt":0,"updatedAt":""
        });
        let (status, _) = request(&app, "POST", "/rules", OWNER, Some(rule.clone())).await;
        assert_eq!(status, StatusCode::OK);
        rule["name"] = json!("Updated");
        let (status, body) = request(&app, "PUT", "/rules", OWNER, Some(rule.clone())).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["rule"]["name"], "Updated");
        assert_eq!(body["rules"].as_array().unwrap().len(), 1);

        let (status, _) = request(
            &app,
            "POST",
            "/rules/synthetic-rule/run",
            READER,
            Some(json!({"sendNow":true,"recipients":["different"],"isTest":true})),
        )
        .await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        let (status, _) = request(&app, "POST", "/jobs/job/send", READER, None).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        rule["autoSend"] = json!(true);
        let (status, _) = request(&app, "PUT", "/rules", READER, Some(rule)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn summary_history_filters_deletes_and_clears_retained_attempts() {
        let (_tmp, store, app) = fixture();
        for (id, rule_id, status, time) in [
            ("one", "daily", "submitted", 1),
            ("two", "daily", "partial", 2),
            ("three", "weekly", "failed", 3),
        ] {
            store
                .save_summary_job(
                    "one",
                    &ScheduledSummaryJob {
                        id: id.into(),
                        rule_id: rule_id.into(),
                        rule_name: "Status".into(),
                        window_start: 0,
                        window_end: time,
                        state: "completed".into(),
                        preview: false,
                        summary_text: "Progress report".into(),
                        summary_json: None,
                        message_count: 1,
                        delivery_status: status.into(),
                        error: None,
                        created_at: time,
                        updated_at: String::new(),
                        deliveries: Vec::new(),
                    },
                )
                .unwrap();
            store
                .record_summary_delivery(
                    "one",
                    id,
                    rule_id,
                    "Status",
                    "Synthetic Recipient",
                    "submitted",
                    None,
                    false,
                    time,
                )
                .unwrap();
        }
        let (status, body) = request(
            &app,
            "GET",
            "/jobs?ruleId=daily&deliveryStatus=sent&query=synthetic%20RECIPIENT&limit=1",
            READER,
            None,
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["items"].as_array().unwrap().len(), 1);
        assert_eq!(body["items"][0]["id"], "two");
        assert_eq!(
            body["items"][0]["deliveries"][0]["recipientId"],
            "Synthetic Recipient"
        );

        assert_eq!(
            request(&app, "DELETE", "/jobs/one", READER, None).await.0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            request(&app, "DELETE", "/jobs?deliveryStatus=", OWNER, None)
                .await
                .0,
            StatusCode::BAD_REQUEST
        );
        assert_eq!(
            request(&app, "DELETE", "/jobs/one", OWNER, None).await.1["deleted"],
            true
        );
        assert_eq!(
            request(&app, "DELETE", "/jobs/one", OWNER, None).await.1["deleted"],
            false
        );
        assert_eq!(
            request(
                &app,
                "DELETE",
                "/jobs?ruleId=daily&deliveryStatus=sent",
                OWNER,
                None
            )
            .await
            .1["deletedCount"],
            1
        );
        let remaining = request(&app, "GET", "/jobs", READER, None).await.1;
        assert_eq!(remaining["items"].as_array().unwrap().len(), 1);
        assert_eq!(remaining["items"][0]["id"], "three");
        assert!(store
            .list_summary_deliveries_for_jobs("one", &["one".into(), "two".into()])
            .unwrap()
            .is_empty());
    }

    #[tokio::test]
    async fn summary_llm_probe_validates_options_and_reports_http_results() {
        let (_tmp, _store, app) = fixture();
        let (status, body) = request(&app, "POST", "/llm/test", READER, None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["ok"], false);
        assert_eq!(body["error"], "missing_llm_api_key");
        let (_, body) = request(
            &app,
            "POST",
            "/llm/test",
            OWNER,
            Some(json!({"baseUrl":"ftp://localhost"})),
        )
        .await;
        assert_eq!(body["error"], "invalid_llm_base_url");

        let server = Router::new().route(
            "/v1/chat/completions",
            post(
                |headers: axum::http::HeaderMap, Json(input): Json<Value>| async move {
                    if headers
                        .get(header::AUTHORIZATION)
                        .and_then(|v| v.to_str().ok())
                        != Some("Bearer synthetic-key")
                    {
                        return (StatusCode::UNAUTHORIZED, Json(json!({})));
                    }
                    assert_eq!(input["model"], "synthetic-model");
                    assert_eq!(
                        input["messages"],
                        json!([{"role":"user","content":"请仅回复OK"}])
                    );
                    assert_eq!(input["max_tokens"], 16);
                    (
                        StatusCode::OK,
                        Json(json!({"choices":[{"message":{"content":"OK"}}]})),
                    )
                },
            ),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let worker = tokio::spawn(async move {
            axum::serve(listener, server).await.unwrap();
        });
        let mut config = json!({"baseUrl":format!("http://{address}/v1/"),"model":"synthetic-model","apiKey":"synthetic-key"});
        assert_eq!(
            request(&app, "POST", "/llm/test", READER, Some(config.clone()))
                .await
                .0,
            StatusCode::FORBIDDEN
        );
        let (_, result) = request(&app, "POST", "/llm/test", OWNER, Some(config.clone())).await;
        assert_eq!(result["ok"], true, "{result}");
        assert_eq!(
            result["endpoint"],
            format!("http://{address}/v1/chat/completions")
        );
        assert_eq!(result["replyPreview"], "OK");
        config["apiKey"] = json!("bad-key");
        let (_, result) = request(&app, "POST", "/llm/test", OWNER, Some(config)).await;
        assert_eq!(result["ok"], false);
        assert_eq!(result["error"], "llm_http_status_401");
        worker.abort();
    }
}
