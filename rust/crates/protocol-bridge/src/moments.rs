//! Foreground, account-owned timeline snapshots and one-shot user intents.
//! Local retained history is an explicit app feature, separate from server state.
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use wechat_ext_moments::{MomentPost, MomentsPage, TimelineCursor};

const MAX_POSTS: usize = 500;
const MAX_RAW_BYTES: usize = 8 * 1024 * 1024;
// Leave room for the native reply envelope below its 2 MiB FFI limit.
const MAX_VIEW_BYTES: usize = 1536 * 1024;

#[cfg(test)]
#[path = "moments_tests.rs"]
mod tests;

/// The app integrates no optional advertising libraries. No union identifier
/// or library version is borrowed from another device. Server admission of
/// this app-owned feature profile still requires live acceptance testing.
pub(crate) const AD_REQUEST_JSON: &str = r#"{"snsAdRequestDataType":1}"#;
static ACTION_SEQUENCE: AtomicU64 = AtomicU64::new(0);

pub(crate) fn reserve_sequence() -> Option<u64> {
    next_sequence(&ACTION_SEQUENCE)
}
fn next_sequence(counter: &AtomicU64) -> Option<u64> {
    let mut old = counter.load(Ordering::Relaxed);
    loop {
        let next = old.checked_add(1)?;
        match counter.compare_exchange_weak(old, next, Ordering::Relaxed, Ordering::Relaxed) {
            Ok(_) => return Some(old),
            Err(value) => old = value,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum ReadMode {
    Refresh,
    ForceRefresh,
    More,
}
impl ReadMode {
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "refresh" => Some(Self::Refresh),
            "force_refresh" => Some(Self::ForceRefresh),
            "more" => Some(Self::More),
            _ => None,
        }
    }
}
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum PageError {
    Invalid,
    Limit,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Intent {
    pub account: String,
    pub operation: String,
    pub post: String,
    pub version: String,
    pub kind: String,
    #[serde(default)]
    pub content: String,
    pub comment: Option<i32>,
    #[serde(default)]
    pub reply_comment_id: Option<i32>,
    #[serde(default)]
    pub reply_username: Option<String>,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(crate) struct PublishCdnRsaKey {
    pub version: String,
    pub modulus_hex: String,
    pub exponent_hex: String,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(crate) struct PublishVideoMultiSpec {
    pub quality_level: u32,
    pub raw_multi_spec: String,
}

#[derive(Clone, Default, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(crate) struct PublishPlatformContext {
    #[serde(default)]
    pub os_version: Option<String>,
    #[serde(default)]
    pub os_build: Option<String>,
    #[serde(default)]
    pub hw_model: Option<String>,
    #[serde(default)]
    pub hw_machine: Option<String>,
    #[serde(default)]
    pub hw_ncpu: Option<u32>,
    #[serde(default)]
    pub host_name: Option<String>,
    #[serde(default)]
    pub language: Option<String>,
    #[serde(default)]
    pub country: Option<String>,
    #[serde(default)]
    pub bundle_id: Option<String>,
    #[serde(default)]
    pub bundle_name: Option<String>,
    #[serde(default)]
    pub bundle_version: Option<String>,
    #[serde(default)]
    pub app_support_path: Option<String>,
    #[serde(default)]
    pub ethernet_mac: Option<String>,
    #[serde(default)]
    pub first_install_time: Option<u64>,
    #[serde(default)]
    pub boot_time_sec: Option<u64>,
    #[serde(default)]
    pub kernel_sysname: Option<String>,
    #[serde(default)]
    pub kernel_nodename: Option<String>,
    #[serde(default)]
    pub kernel_release: Option<String>,
    #[serde(default)]
    pub kernel_version: Option<String>,
    #[serde(default)]
    pub kernel_machine: Option<String>,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(crate) struct PublishLocation {
    #[serde(default)]
    pub city: String,
    #[serde(default)]
    pub poi_name: String,
    #[serde(default)]
    pub poi_address: String,
    #[serde(default)]
    pub country: String,
    #[serde(default)]
    pub poi_address_name: String,
    pub latitude: f32,
    pub longitude: f32,
    #[serde(default)]
    pub poi_scale: f32,
    #[serde(default)]
    pub poi_info_url: String,
    #[serde(default)]
    pub poi_classify_id: String,
    #[serde(default)]
    pub poi_classify_type: i32,
    #[serde(default)]
    pub poi_clickable_status: i32,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(crate) struct PublishIntent {
    pub account: String,
    pub operation: String,
    pub client_id: String,
    pub visibility: String,
    #[serde(default)]
    pub visible_users: Vec<String>,
    #[serde(default)]
    pub visible_tag_ids: Vec<u32>,
    #[serde(default)]
    pub hidden_users: Vec<String>,
    #[serde(default)]
    pub hidden_tag_ids: Vec<u32>,
    #[serde(default)]
    pub remind_users: Vec<String>,
    #[serde(default)]
    pub location: Option<PublishLocation>,
    #[serde(default)]
    pub content: String,
    #[serde(default = "default_media_kind")]
    pub media_kind: String,
    #[serde(default)]
    pub share_card: Option<wechat_ext_moments::MomentPostShareCard>,
    #[serde(default)]
    pub video_duration_seconds: u32,
    #[serde(default)]
    pub wc_report_base64: Option<String>,
    #[serde(default)]
    pub cdn_rsa_key: Option<PublishCdnRsaKey>,
    #[serde(default)]
    pub video_multi_spec: Option<PublishVideoMultiSpec>,
    #[serde(default)]
    pub platform_context: Option<PublishPlatformContext>,
    #[serde(default)]
    pub upload_scene: Option<u32>,
    #[serde(default)]
    pub upload_file_type: Option<u32>,
    #[serde(default)]
    pub header_selector: Option<u16>,
    #[serde(default)]
    pub file_encrypted: bool,
}

fn default_media_kind() -> String {
    "none".into()
}

pub(crate) fn hex_32_lower(value: &str) -> bool {
    value.len() == 32
        && value
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

pub(crate) fn decode_hex_bytes(hex: &str, max_bytes: usize) -> Option<Vec<u8>> {
    if hex.is_empty()
        || !hex.len().is_multiple_of(2)
        || hex.len() / 2 > max_bytes
        || !hex.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return None;
    }
    let mut out = Vec::with_capacity(hex.len() / 2);
    for i in (0..hex.len()).step_by(2) {
        out.push(u8::from_str_radix(&hex[i..i + 2], 16).ok()?);
    }
    Some(out)
}
#[derive(Clone, Default)]
pub(crate) struct State {
    pub posts: BTreeMap<u64, MomentPost>,
    pub user_posts: BTreeMap<u64, MomentPost>,
    pub cursor: TimelineCursor,
    pub visited: HashSet<u64>,
    pub attempts: HashSet<String>,
    pub can_load_more: bool,
    pub limited: bool,
    pub restored_cursor: bool,
    /// Legacy delete acknowledgements kept for backward compatibility during archive restore.
    pub delete_accepted: HashSet<u64>,
    /// Posts deleted remotely (either via DeleteFlag != 0, detail error, or refresh-window absence).
    pub remote_deleted: HashSet<u64>,
    pub sync_wire_mode: Option<wechat_ext_moments::MomentsSyncWireMode>,
}
impl State {
    pub fn request_cursor(&self, mode: ReadMode) -> Option<TimelineCursor> {
        let mut cursor = self.cursor.clone();
        match mode {
            ReadMode::Refresh => {
                cursor.max_id = 0;
                cursor.filter_id = 0;
                if self.posts.is_empty() {
                    cursor.md5.clear();
                }
            }
            ReadMode::ForceRefresh => {
                cursor.max_id = 0;
                cursor.filter_id = 0;
                cursor.md5.clear();
            }
            ReadMode::More
                if self.can_load_more && cursor.max_id != 0 && self.posts.len() < MAX_POSTS => {}
            _ => return None,
        }
        Some(cursor)
    }

    /// Commit a complete read atomically. Invalid/oversized pages keep the
    /// previous feed and continuation data, and stop further paging.
    pub fn apply_page(&mut self, mode: ReadMode, page: MomentsPage) -> Result<(), PageError> {
        if page.unchanged {
            if mode != ReadMode::Refresh
                || self.posts.is_empty()
                || !page.posts.is_empty()
                || self.cursor.md5.is_empty()
                || page.cursor.md5 != self.cursor.md5
            {
                return Err(PageError::Invalid);
            }
            if self.restored_cursor {
                self.can_load_more = self.cursor.max_id != 0 && self.posts.len() < MAX_POSTS;
                self.restored_cursor = false;
            }
            self.cursor.session = page.cursor.session;
            self.cursor.secondary_session = page.cursor.secondary_session;
            return Ok(());
        }
        if mode == ReadMode::More
            && (!self.can_load_more
                || (!page.posts.is_empty()
                    && (page.cursor.max_id == 0
                        || page.cursor.max_id == self.cursor.max_id
                        || self.visited.contains(&page.cursor.max_id))))
        {
            self.can_load_more = false;
            return Err(PageError::Invalid);
        }
        if page.posts.len() > MAX_POSTS {
            self.can_load_more = false;
            self.limited = true;
            return Err(PageError::Limit);
        }
        let mut candidate = self.clone();
        let is_refresh = matches!(mode, ReadMode::Refresh | ReadMode::ForceRefresh);
        if is_refresh {
            candidate.visited.clear();
            candidate.restored_cursor = false;
            if !page.posts.is_empty() {
                let fresh_ids: HashSet<u64> = page
                    .posts
                    .iter()
                    .filter_map(|p| p.id.parse::<u64>().ok())
                    .collect();
                if let Some(&min_id) = fresh_ids.iter().min() {
                    for &existing_id in self.posts.keys() {
                        if existing_id > min_id && !fresh_ids.contains(&existing_id) {
                            candidate.remote_deleted.insert(existing_id);
                        }
                    }
                }
            } else if mode == ReadMode::ForceRefresh && !page.unchanged {
                for &existing_id in self.posts.keys() {
                    candidate.remote_deleted.insert(existing_id);
                }
            }
        } else if mode == ReadMode::More && !page.posts.is_empty() {
            let upper_bound = self.cursor.max_id;
            let fresh_ids: HashSet<u64> = page
                .posts
                .iter()
                .filter_map(|p| p.id.parse::<u64>().ok())
                .collect();
            if let Some(&min_id) = fresh_ids.iter().min() {
                for &existing_id in self.posts.keys() {
                    if existing_id > min_id
                        && existing_id < upper_bound
                        && !fresh_ids.contains(&existing_id)
                    {
                        candidate.remote_deleted.insert(existing_id);
                    }
                }
            }
        }
        candidate.can_load_more = !page.posts.is_empty();
        for post in page.posts {
            let deleted_flag = post.delete_flag != 0;
            let parsed_id = post.id.parse::<u64>().ok();
            if !candidate.insert(post) {
                return Err(PageError::Invalid);
            }
            if let Some(id) = parsed_id {
                if deleted_flag {
                    candidate.remote_deleted.insert(id);
                } else {
                    candidate.remote_deleted.remove(&id);
                }
            }
        }
        // This is only a bounded active window. Evicted rows remain in the
        // independently persisted retained-history collection, never tombstoned.
        if is_refresh {
            while candidate.posts.len() > MAX_POSTS {
                if let Some((id, _)) = candidate.posts.pop_first() {
                    candidate.delete_accepted.remove(&id);
                    candidate.remote_deleted.remove(&id);
                }
            }
        }
        candidate.cursor = page.cursor;
        if candidate.cursor.max_id != 0 {
            candidate.visited.insert(candidate.cursor.max_id);
        }
        candidate.can_load_more &= candidate.posts.len() < MAX_POSTS;
        candidate.limited = candidate.posts.len() >= MAX_POSTS;
        if !candidate.fits() {
            self.can_load_more = false;
            self.limited = true;
            return Err(PageError::Limit);
        }
        *self = candidate;
        Ok(())
    }

    fn fits(&self) -> bool {
        self.posts.len() <= MAX_POSTS
            && self.posts.values().map(|p| p.raw.len()).sum::<usize>() <= MAX_RAW_BYTES
            && serde_json::to_vec(&self.view("")).is_ok_and(|v| v.len() <= MAX_VIEW_BYTES)
    }

    pub fn get_post(&self, id: u64) -> Option<&MomentPost> {
        self.posts.get(&id).or_else(|| self.user_posts.get(&id))
    }
    pub fn put_user_post(&mut self, post: MomentPost) {
        let Ok(id) = post.id.parse::<u64>() else {
            return;
        };
        if id == 0 || id.to_string() != post.id {
            return;
        }
        if self.posts.contains_key(&id) {
            let _ = self.update_post(post.clone());
        }
        self.user_posts.insert(id, post);
        while self.user_posts.len() > MAX_POSTS {
            self.user_posts.pop_first();
        }
    }
    pub fn view_post(&self, post: &MomentPost) -> Value {
        let mut view = serde_json::to_value(post).unwrap_or(Value::Null);
        let parsed = post.id.parse::<u64>().ok();
        view["version"] = json!(Self::version(post));
        view["delete_accepted"] =
            json!(parsed.is_some_and(|id| self.delete_accepted.contains(&id)));
        view["remote_deleted"] = json!(
            post.delete_flag != 0 || parsed.is_some_and(|id| self.remote_deleted.contains(&id))
        );
        view
    }
    pub fn update_post(&mut self, post: MomentPost) -> bool {
        let mut candidate = self.clone();
        let inserted_id = post.id.parse::<u64>().ok();
        if let Some(id) = inserted_id {
            if candidate.user_posts.contains_key(&id) {
                candidate.user_posts.insert(id, post.clone());
            }
            if !candidate.posts.contains_key(&id) && candidate.user_posts.contains_key(&id) {
                candidate.user_posts.insert(id, post);
                *self = candidate;
                return true;
            }
        }
        if !candidate.insert(post) {
            return false;
        }
        while !candidate.fits() && candidate.posts.len() > 1 {
            let evict_id = candidate
                .posts
                .keys()
                .copied()
                .find(|k| Some(*k) != inserted_id);
            let Some(id) = evict_id else { break };
            candidate.posts.remove(&id);
            candidate.delete_accepted.remove(&id);
            candidate.remote_deleted.remove(&id);
        }
        if !candidate.fits() {
            return false;
        }
        *self = candidate;
        true
    }
    pub fn version(post: &MomentPost) -> String {
        format!("{:x}", Sha256::digest(&post.raw))
    }
    /// Keep the last owned content while disabling further mutations after ACK.
    pub fn mark_delete_accepted(&mut self, id: u64, own: &str) -> bool {
        if self.posts.get(&id).is_none_or(|p| p.publisher != own) {
            return false;
        }
        self.delete_accepted.insert(id);
        true
    }
    /// Mark a post as deleted remotely so its content is retained read-only.
    pub fn mark_remote_deleted(&mut self, id: u64) -> bool {
        if !self.posts.contains_key(&id) && !self.user_posts.contains_key(&id) {
            return false;
        }
        self.remote_deleted.insert(id);
        true
    }
    /// Cross-check a `mmsnsuserpage` response against cached posts for `username`.
    /// Returns `true` if `self.posts` (main feed) changed.
    pub fn apply_user_page_deletion_check(
        &mut self,
        username: &str,
        max_id: u64,
        page: &wechat_ext_moments::MomentsUserPage,
        own: &str,
    ) -> bool {
        if page.unchanged {
            return false;
        }
        let mut feed_changed = false;
        let mut fresh_ids = HashSet::new();
        for post in &page.posts {
            if let Ok(id) = post.id.parse::<u64>() {
                fresh_ids.insert(id);
                if post.delete_flag != 0 {
                    if post.publisher == own {
                        if self.posts.contains_key(&id) {
                            feed_changed = true;
                        }
                        self.remove_post(id);
                    } else {
                        self.put_user_post(post.clone());
                        if self.posts.contains_key(&id) && !self.remote_deleted.contains(&id) {
                            feed_changed = true;
                        }
                        self.mark_remote_deleted(id);
                    }
                } else {
                    self.put_user_post(post.clone());
                    if self.remote_deleted.remove(&id) && self.posts.contains_key(&id) {
                        feed_changed = true;
                    }
                }
            }
        }
        if !page.visibility_restricted {
            let cached_ids: Vec<u64> = self
                .posts
                .iter()
                .chain(self.user_posts.iter())
                .filter(|(_, p)| p.publisher == username)
                .map(|(id, _)| *id)
                .collect();
            let min_id = fresh_ids.iter().min().copied();
            for id in cached_ids {
                if fresh_ids.contains(&id) {
                    continue;
                }
                let in_window = if max_id == 0 && page.reached_end {
                    true
                } else if max_id == 0 {
                    min_id.is_some_and(|m| id > m)
                } else {
                    min_id.is_some_and(|m| id > m && id < max_id)
                };
                if in_window {
                    if username == own {
                        if self.posts.contains_key(&id) {
                            feed_changed = true;
                        }
                        self.remove_post(id);
                    } else {
                        if self.posts.contains_key(&id) && !self.remote_deleted.contains(&id) {
                            feed_changed = true;
                        }
                        self.mark_remote_deleted(id);
                    }
                }
            }
        }
        feed_changed
    }
    /// Retained remotely-deleted posts for `username` (only for non-self publishers).
    pub fn user_deleted_views(&self, username: &str, own: &str) -> Vec<Value> {
        if username == own {
            return Vec::new();
        }
        let mut by_id = BTreeMap::new();
        for (&id, post) in self.user_posts.iter().chain(self.posts.iter()) {
            if post.publisher == username
                && (post.delete_flag != 0 || self.remote_deleted.contains(&id))
            {
                by_id.insert(id, post);
            }
        }
        by_id.values().rev().map(|p| self.view_post(p)).collect()
    }
    /// Remove a post from the active in-memory snapshot.
    pub fn remove_post(&mut self, id: u64) {
        self.posts.remove(&id);
        self.user_posts.remove(&id);
        self.delete_accepted.remove(&id);
        self.remote_deleted.remove(&id);
    }
    pub fn view(&self, account: &str) -> Value {
        let posts: Vec<_> = self
            .posts
            .values()
            .rev()
            .map(|post| self.view_post(post))
            .collect();
        json!({"account":account,"posts":posts,"canLoadMore":self.can_load_more,"limited":self.limited})
    }
    pub fn insert(&mut self, post: MomentPost) -> bool {
        if let Ok(id) = post.id.parse::<u64>() {
            if id != 0 && id.to_string() == post.id {
                if self.delete_accepted.contains(&id)
                    && self
                        .posts
                        .get(&id)
                        .is_some_and(|old| old.publisher != post.publisher)
                {
                    return false;
                }
                self.posts.insert(id, post);
                return true;
            }
        }
        false
    }
    pub fn accepts(&self, intent: &Intent, own: &str) -> bool {
        let Ok(id) = intent.post.parse::<u64>() else {
            return false;
        };
        intent.account == own
            && id != 0
            && id.to_string() == intent.post
            && operation_id(&intent.operation)
            && !self.attempts.contains(&intent.operation)
            && self.attempts.len() < 1024
            && !self.delete_accepted.contains(&id)
            && !self.remote_deleted.contains(&id)
            && self
                .get_post(id)
                .is_some_and(|p| p.delete_flag == 0 && Self::version(p) == intent.version)
            && match intent.kind.as_str() {
                "like" | "unlike" => {
                    intent.content.is_empty()
                        && intent.comment.is_none()
                        && intent.reply_comment_id.is_none()
                        && intent.reply_username.is_none()
                }
                "comment" => {
                    !intent.content.trim().is_empty()
                        && intent.content.len() <= 2000
                        && intent.comment.is_none()
                        && match (intent.reply_comment_id, intent.reply_username.as_deref()) {
                            (None, None) => true,
                            (Some(cid), Some(user)) => cid != 0 && !user.trim().is_empty(),
                            _ => false,
                        }
                }
                "delete_comment" => {
                    intent.content.is_empty()
                        && intent.comment.is_some_and(|v| v != 0)
                        && intent.reply_comment_id.is_none()
                        && intent.reply_username.is_none()
                }
                "delete_post" => {
                    intent.content.is_empty()
                        && intent.comment.is_none()
                        && intent.reply_comment_id.is_none()
                        && intent.reply_username.is_none()
                        && self.get_post(id).is_some_and(|p| p.publisher == own)
                }
                _ => false,
            }
    }

    pub fn accepts_publish(
        &self,
        intent: &PublishIntent,
        media_count: usize,
        own: &str,
    ) -> Result<(), &'static str> {
        if intent.account != own
            || !operation_id(&intent.operation)
            || !hex_32_lower(&intent.client_id)
            || self.attempts.contains(&intent.operation)
            || self.attempts.len() >= 1024
        {
            return Err("stale_or_invalid_intent");
        }
        if !matches!(
            intent.visibility.as_str(),
            "only_me" | "friends" | "visible_to" | "hidden_from"
        ) {
            return Err("invalid_visibility");
        }
        if intent.visibility == "visible_to"
            && intent.visible_users.is_empty()
            && intent.visible_tag_ids.is_empty()
        {
            return Err("invalid_visibility");
        }
        if intent.visibility == "hidden_from"
            && intent.hidden_users.is_empty()
            && intent.hidden_tag_ids.is_empty()
        {
            return Err("invalid_visibility");
        }
        if intent.visibility == "only_me" && !intent.remind_users.is_empty() {
            return Err("invalid_visibility");
        }
        if intent.visible_users.len() > 2000
            || intent.hidden_users.len() > 2000
            || intent.visible_tag_ids.len() > 200
            || intent.hidden_tag_ids.len() > 200
            || intent.remind_users.len() > 200
        {
            return Err("invalid_visibility");
        }
        if let Some(loc) = intent.location.as_ref() {
            let valid_xml_str = |s: &str, max_len: usize| {
                s.len() <= max_len
                    && !s
                        .chars()
                        .any(|c| c.is_control() || c == '\u{FFFE}' || c == '\u{FFFF}')
            };
            if !loc.latitude.is_finite()
                || !(-90.0..=90.0).contains(&loc.latitude)
                || !loc.longitude.is_finite()
                || !(-180.0..=180.0).contains(&loc.longitude)
                || !loc.poi_scale.is_finite()
                || loc.poi_scale < 0.0
                || (loc.city.trim().is_empty() && loc.poi_name.trim().is_empty())
                || !valid_xml_str(&loc.city, 128)
                || !valid_xml_str(&loc.poi_name, 256)
                || !valid_xml_str(&loc.poi_address, 512)
                || !valid_xml_str(&loc.poi_info_url, 512)
                || !valid_xml_str(&loc.poi_classify_id, 256)
                || !valid_xml_str(&loc.country, 128)
                || !valid_xml_str(&loc.poi_address_name, 256)
            {
                return Err("invalid_location");
            }
        }
        if intent.content.len() > 16 * 1024
            || !intent.content.chars().all(|c| {
                matches!(c, '\t' | '\n' | '\r')
                    || (!c.is_control() && c != '\u{FFFE}' && c != '\u{FFFF}')
            })
        {
            return Err("invalid_content");
        }
        let has_text = !intent.content.trim().is_empty();
        match intent.media_kind.as_str() {
            "none" => {
                if media_count != 0 || !has_text {
                    return Err("invalid_media_payload");
                }
            }
            "images" => {
                if media_count == 0 || media_count > wechat_ext_moments::MAX_MOMENT_POST_IMAGES {
                    return Err("invalid_media_payload");
                }
            }
            "video" => {
                // [movie_mp4, poster_jpeg]
                if media_count != 2 || intent.video_duration_seconds > 86400 {
                    return Err("invalid_media_payload");
                }
            }
            "share_card" => {
                if media_count != 0 {
                    return Err("invalid_media_payload");
                }
                let Some(card) = intent.share_card.as_ref() else {
                    return Err("invalid_share_card");
                };
                if wechat_ext_moments::validate_share_card(card).is_err() {
                    return Err("invalid_share_card");
                }
            }
            "mixed" => return Err("unsupported_mixed_media"),
            _ => return Err("invalid_media_payload"),
        }
        Ok(())
    }
}

fn operation_id(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(i, b)| {
            if [8, 13, 18, 23].contains(&i) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit() && !b.is_ascii_uppercase()
            }
        })
}

/// Fresh detail, not a cached UI flag, authorizes a state-changing request.
pub(crate) fn write_preflight(
    intent: &Intent,
    fresh: &MomentPost,
    own: &str,
) -> Result<(), &'static str> {
    if fresh.id != intent.post {
        return Err("target_changed");
    }
    match intent.kind.as_str() {
        "delete_post" if fresh.publisher != own => Err("post_not_owned"),
        "delete_post" if !intent.content.is_empty() || intent.comment.is_some() => {
            Err("invalid_action")
        }
        "delete_post" => Ok(()),
        "like" if fresh.liked != Some(false) => Err("like_state_changed"),
        "unlike" if fresh.liked != Some(true) => Err("like_state_changed"),
        "delete_comment" => {
            let mut matches = fresh.comments.iter().filter(|c| c.id == intent.comment);
            match (matches.next(), matches.next()) {
                (Some(comment), None)
                    if (comment.username == own || fresh.publisher == own)
                        && comment.id.is_some() =>
                {
                    Ok(())
                }
                _ => Err("comment_not_owned_or_missing"),
            }
        }
        "comment" => {
            if let (Some(reply_id), Some(reply_user)) =
                (intent.reply_comment_id, intent.reply_username.as_deref())
            {
                if !fresh
                    .comments
                    .iter()
                    .any(|c| c.id == Some(reply_id) && c.username == reply_user)
                {
                    return Err("reply_target_missing");
                }
            }
            Ok(())
        }
        "like" | "unlike" => Ok(()),
        _ => Err("invalid_action"),
    }
}

/// An acknowledgement alone is not proof the returned view reflects the write.
pub(crate) fn reconciled(
    intent: &Intent,
    before: &MomentPost,
    after: &MomentPost,
    own: &str,
) -> bool {
    if after.id != before.id || after.publisher != before.publisher || after.id != intent.post {
        return false;
    }
    match intent.kind.as_str() {
        "like" => after.liked == Some(true),
        "unlike" => after.liked == Some(false),
        "comment" => {
            after
                .comments
                .iter()
                .filter(|c| {
                    c.username == own
                        && c.content == intent.content
                        && c.id.is_some()
                        && !before.comments.iter().any(|old| old.id == c.id)
                })
                .count()
                == 1
        }
        "delete_comment" => {
            after.comment_count == Some(after.comments.len() as u32)
                && !after.comments.iter().any(|c| c.id == intent.comment)
        }
        _ => false,
    }
}
