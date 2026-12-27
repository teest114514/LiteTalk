//! Timeline reads and single, account-scoped Moments actions.
//! IDs remain decimal strings at application boundaries. No function retries a write.
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use wechat_protocol::{protobuf as p, AccountState};

const MAX_BODY: usize = 1024 * 1024;
const MAX_OBJECTS: usize = wechat_protocol::moments::MAX_PAGE_OBJECTS;

#[cfg(test)]
#[path = "moments_tests.rs"]
mod tests;

#[path = "moments_media.rs"]
mod media;
pub use media::{
    media_url, MomentCommentEmoji, MomentCommentImage, MomentMedia, MomentMediaSource, MomentShare,
};

#[path = "moments_sync.rs"]
mod sync;
pub use sync::{
    decode_moments_sync, merge_moments_sync_key, moments_sync_request,
    moments_sync_request_with_mode, MomentsSyncAction, MomentsSyncActionGroup, MomentsSyncBatch,
    MomentsSyncCommand, MomentsSyncWireMode, MOMENTS_SYNC_SELECTOR,
};

#[path = "moments_post.rs"]
mod post;
pub use post::{
    cover_post_request, decode_cover_post_response, decode_post_response, post_request,
    validate_share_card, MomentPostIntent, MomentPostLocation, MomentPostPayload,
    MomentPostShareCard, MomentPostVisibility, MomentUploadedImage, MomentUploadedVideo,
    MomentVideoMultiSpec, MAX_MOMENT_POST_IMAGES,
};

#[path = "moments_report.rs"]
mod report;
pub use report::{
    build_moment_platform_report, encode_moment_platform_report_body,
    encode_moment_platform_report_wrapper, MomentPlatformReportInput, MomentPlatformReportKey,
};

#[path = "moments_upload.rs"]
mod upload;
pub use upload::{
    encode_sns_kv, sns_declared_upload_bytes, sns_rsa_wrap, sns_upload_header_selector,
    standard_upload_urls, upload_sns_media_async, SnsCdnFileMode, SnsCdnHeader, SnsCdnKvBody,
    SnsCdnKvEntry, SnsCdnRsaPublicKey, SnsCdnUploadKey, SnsCdnUploadResponse, SnsUploadError,
    SnsUploadReceipt, SnsUploadRequest, SNS_CDN_AES_BLOCK_BYTES, SNS_CDN_CHUNK_BYTES,
    SNS_CDN_HEADER_BYTES,
};

/// Account-owned continuation data. Do not log or reuse across accounts.
#[derive(Clone, Default)]
pub struct TimelineCursor {
    /// Zero for a first page; otherwise a retained timeline boundary.
    pub max_id: u64,
    /// Second local-cache boundary; zero when no older cached window exists.
    pub filter_id: u64,
    /// First-page hash supplied by the same account's last successful read.
    pub md5: String,
    /// Inner timeline continuation bytes.
    pub session: Vec<u8>,
    /// Inner secondary continuation bytes.
    pub secondary_session: Vec<u8>,
}

/// A displayed person, not a contact authorization.
#[derive(Clone, Serialize, Deserialize)]
pub struct MomentPerson {
    /// Account identifier.
    pub username: String,
    /// Server display name, with identifier fallback in the UI.
    pub nickname: String,
}
/// A comment under one specific post.
#[derive(Clone, Serialize, Deserialize)]
pub struct MomentComment {
    /// Signed, full-width deletion identifier; absent IDs are not deletable.
    pub id: Option<i32>,
    /// Full-width keys cross the JSON boundary as decimal strings only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id2: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_comment_id2: Option<String>,
    // Only the fresh authenticated post supplies reply metadata.
    #[serde(skip)]
    pub source: u32,
    #[serde(skip)]
    pub kind: u32,
    /// Author identifier.
    pub username: String,
    /// Author display name.
    pub nickname: String,
    /// Plain comment text.
    pub content: String,
    /// Seconds reported in the comment.
    pub created_at: u32,
    /// Target author username when this comment is a reply.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_username: Option<String>,
    /// Target comment ID when this comment is a reply.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_comment_id: Option<i32>,
    /// Images attached to this comment (`SnsCommentInfo` field 21).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<MomentCommentImage>,
    /// Stickers/emojis attached to this comment (`SnsCommentInfo` field 15).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub emojis: Vec<MomentCommentEmoji>,
}
/// Display location parsed from `<TimelineObject><location .../></TimelineObject>`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct MomentLocation {
    /// City name (when supplied).
    pub city: String,
    /// Point-of-interest or venue name (when supplied).
    pub poi_name: String,
    /// Optional street/detailed address.
    pub poi_address: String,
    /// Finite latitude when valid in `-90.0..=90.0`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latitude: Option<f64>,
    /// Finite longitude when valid in `-180.0..=180.0`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub longitude: Option<f64>,
}

/// One authenticated timeline object. This does not authenticate its source.
#[derive(Clone, Serialize, Deserialize)]
pub struct MomentPost {
    /// Complete unsigned object ID in decimal, never a JSON floating-point number.
    pub id: String,
    /// Publisher of this exact object.
    pub publisher: String,
    /// Server nickname.
    pub nickname: String,
    /// Object creation seconds.
    pub created_at: u32,
    /// Plain description extracted from bounded XML.
    pub content: String,
    /// Optional location parsed from bounded `<location>` XML.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub location: Option<MomentLocation>,
    /// Number of advertised media items; media URLs are not fetched by this codec.
    pub media_count: usize,
    /// Display metadata only; media locators stay inside the account host.
    pub media: Vec<MomentMedia>,
    /// Bounded XML layout diagnostic, without element text or attributes.
    pub media_issue: Option<String>,
    /// Optional sharing card; its cover is not the shared content itself.
    pub share: Option<MomentShare>,
    /// Like state when supplied by the supported scalar profile.
    pub liked: Option<bool>,
    /// Reported like count.
    pub like_count: Option<u32>,
    /// Reported comment count.
    pub comment_count: Option<u32>,
    /// Returned like entries, which may be a partial list.
    pub likes: Vec<MomentPerson>,
    /// Returned comments. The host must restrict deletion to its own author.
    pub comments: Vec<MomentComment>,
    /// Non-zero when the server reports this object deleted (`SnsObject` field 25).
    #[serde(default)]
    pub delete_flag: u32,
    /// Exact source object for readback/version checks; never expose to the UI.
    #[serde(skip)]
    pub raw: Vec<u8>,
}
/// Next-page state for `mmsnsuserpage`; owned by the caller.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct UserPageCursor {
    pub md5: String,
    pub max_id: u64,
}
/// Verified-return-code user album (`mmsnsuserpage`) response.
pub struct MomentsUserPage {
    pub posts: Vec<MomentPost>,
    pub cursor: UserPageCursor,
    pub total_count: Option<u32>,
    pub ret_tips: Option<String>,
    pub continue_id: Option<u64>,
    pub unchanged: bool,
    /// Non-error terminal/visibility codes (e.g. 203, 207, 2001..2005) indicating no further pages.
    pub reached_end: bool,
    /// True when the server returned a privacy/visibility restriction code (2001, 2003, 2004, 2005).
    pub visibility_restricted: bool,
    /// Independent of whether pagination ends (e.g. 203).
    pub prunes_older: bool,
    /// Lower bound of the ordinary response window, excluding pinned items.
    pub oldest_regular: Option<u64>,
    /// Cover image URL parsed from `SnsUserPageResponse.snsUserInfo.snsBgimgId`.
    pub cover_url: Option<String>,
    /// Background post object ID (`SnsUserPageResponse.snsUserInfo.snsBgobjectId`) when non-zero.
    pub cover_object_id: Option<String>,
}
/// Verified-return-code timeline response, before host cache policy.
pub struct MomentsPage {
    /// Decoded objects in wire order.
    pub posts: Vec<MomentPost>,
    /// Next read components. No automatic next request is submitted.
    pub cursor: TimelineCursor,
    /// Positive first-page unchanged-cache indication, not end of feed.
    pub unchanged: bool,
}

fn scalar32(fields: &[p::Field], n: u32) -> Result<Option<u32>> {
    match p::optional(fields, n)? {
        Some(p::Value::Varint(v)) => Ok(Some(u32::try_from(*v)?)),
        None => Ok(None),
        _ => anyhow::bail!("Invalid Moments scalar"),
    }
}
// Upstream accepts lossy UTF-8 and last-value-wins fields. Identities and
// display text in the iOS projection must have one exact bounded representation.
fn check_text(fields: &[p::Field], n: u32, value: &str, limit: usize) -> Result<()> {
    ensure!(
        value.len() <= limit
            && p::optional_data(fields, n)?.unwrap_or_default() == value.as_bytes(),
        "Invalid Moments text"
    );
    Ok(())
}

fn signed_id(fields: &[p::Field], n: u32) -> Result<Option<i32>> {
    match p::optional(fields, n)? {
        Some(p::Value::Varint(v)) => Ok(Some(i32::try_from(*v as i64)?).filter(|v| *v != 0)),
        None => Ok(None),
        _ => anyhow::bail!("Invalid Moments comment ID"),
    }
}
fn buffer(bytes: &[u8]) -> Result<Vec<u8>> {
    let data = p::unbuffer(bytes)?;
    // A missing field must not silently clear an existing page session.
    if data.is_empty() {
        p::data(&p::decode(bytes)?, 2)?;
    }
    Ok(data)
}
fn optional_buffer(fields: &[p::Field], n: u32) -> Result<Option<Vec<u8>>> {
    p::optional_data(fields, n)?.map(buffer).transpose()
}
fn ret(fields: &[p::Field]) -> Result<()> {
    let base = p::decode(p::data(fields, 1)?)?;
    let code = i32::try_from(p::scalar(&base, 1)? as i64)?;
    if code != 0 {
        return Err(
            wechat_protocol::ServiceRejected::new(wechat_protocol::Service::Moments, code).into(),
        );
    }
    Ok(())
}
/// Build an account actor's ordinary first/next-page body. The supplied JSON
/// receives structural validation, not validation of platform feature gates.
pub fn timeline_request(
    state: &AccountState,
    cursor: &TimelineCursor,
    ad_json: &str,
) -> Result<Vec<u8>> {
    ensure!(
        ad_json.len() <= 64 * 1024,
        "Invalid Moments feature profile"
    );
    let json: serde_json::Value = serde_json::from_str(ad_json)?;
    ensure!(
        json.is_object() && json.get("snsAdRequestDataType").and_then(|v| v.as_u64()) == Some(1),
        "Invalid Moments feature profile"
    );
    ensure!(
        cursor.max_id != 0 || cursor.filter_id == 0,
        "Invalid Moments first-page boundary"
    );
    ensure!(
        cursor.session.len() <= 64 * 1024
            && cursor.secondary_session.len() <= 64 * 1024
            && cursor.md5.len() <= 4096,
        "Moments request input too large"
    );
    let request = wechat_protocol::moments::TimelineRequest {
        max_id: cursor.max_id,
        min_filter_id: cursor.filter_id,
        first_page_md5: if cursor.max_id == 0 {
            cursor.md5.clone()
        } else {
            String::new()
        },
        session: cursor.session.clone(),
        weishang_session: cursor.secondary_session.clone(),
        network_type: 1,
        ..Default::default()
    };
    let mut body = wechat_protocol::moments::timeline_request(state, &request)?;
    // Upstream deliberately omits the host's feature profile (field 20).
    body.extend(p::bytes(20, &p::buffer(ad_json.as_bytes())));
    ensure!(body.len() <= MAX_BODY, "Moments encoded request too large");
    Ok(body)
}
// Keep the raw iOS fields for the projection, but never advance a cursor past
// a skipped, reordered or inconsistent upstream object.
fn page_posts(
    fields: &[p::Field],
    objects: &[wechat_protocol::moments::SnsObject],
    own: &str,
) -> Result<Vec<MomentPost>> {
    let raw = fields.iter().filter(|f| f.number == 4);
    ensure!(
        objects.len() <= MAX_OBJECTS && raw.clone().count() == objects.len(),
        "Moments object count mismatch"
    );
    raw.zip(objects)
        .map(|(field, object)| {
            let p::Value::Bytes(bytes) = &field.value else {
                anyhow::bail!("Invalid Moments object");
            };
            project_post(bytes, object, own)
        })
        .collect()
}

/// Decode the standard page plus the second iOS session.
pub fn decode_timeline(raw: &[u8], prior: &TimelineCursor, own: &str) -> Result<MomentsPage> {
    ensure!(raw.len() <= MAX_BODY, "Moments page too large");
    let fields = p::decode(raw)?;
    ret(&fields)?;
    let page = wechat_protocol::moments::decode_timeline(raw)?;
    ensure!(
        page.skipped.is_empty() && scalar32(&fields, 3)? == Some(page.objects.len() as u32),
        "Moments object count mismatch"
    );
    let posts = page_posts(&fields, &page.objects, own)?;
    let md5 = page.first_page_md5;
    ensure!(
        scalar32(&fields, 6)?.unwrap_or_default() == page.object_count_for_same_md5
            && p::optional_data(&fields, 2)?.unwrap_or_default() == md5.as_bytes(),
        "Invalid Moments timeline metadata"
    );
    ensure!(
        md5.len() <= 4096 && optional_buffer(&fields, 11)? == page.session,
        "Invalid Moments page metadata"
    );
    let unchanged = prior.max_id == 0
        && posts.is_empty()
        && !prior.md5.is_empty()
        && md5 == prior.md5
        && page.object_count_for_same_md5 != 0;
    let mut cursor = prior.clone();
    if prior.max_id == 0 {
        cursor.md5 = md5;
    }
    if let Some(v) = page.session {
        cursor.session = v;
    }
    if let Some(v) = optional_buffer(&fields, 25)? {
        cursor.secondary_session = v;
    }
    if let Some(post) = posts.last() {
        cursor.max_id = post.id.parse()?;
        cursor.filter_id = 0;
    }
    Ok(MomentsPage {
        posts,
        cursor,
        unchanged,
    })
}
/// Build an account actor's `mmsnsuserpage` (CGI 212) request for self or a contact.
pub fn user_page_request(
    state: &AccountState,
    username: &str,
    cursor: &UserPageCursor,
) -> Result<Vec<u8>> {
    wechat_protocol::ordinary_identity(username)?;
    ensure!(cursor.md5.len() <= 4096, "Moments hash too large");
    wechat_protocol::moments::user_page_request(
        state,
        &wechat_protocol::moments::UserPageRequest {
            username: username.into(),
            max_id: cursor.max_id,
            first_page_md5: if cursor.max_id == 0 {
                cursor.md5.clone()
            } else {
                String::new()
            },
            ..Default::default()
        },
    )
}
/// Decode one `mmsnsuserpage` response.
pub fn decode_user_page(raw: &[u8], prior: &UserPageCursor, own: &str) -> Result<MomentsUserPage> {
    ensure!(raw.len() <= MAX_BODY, "Moments user page too large");
    let fields = p::decode(raw)?;
    use wechat_protocol::moments::{self, UserPageStatus};
    let page = moments::decode_user_page(raw)?;
    ensure!(page.skipped.is_empty(), "Incomplete Moments user page");
    if let Some(declared) = scalar32(&fields, 3)? {
        ensure!(
            declared as usize == page.objects.len(),
            "Moments user page object count mismatch"
        );
    }
    let visibility_restricted = matches!(page.status, UserPageStatus::Limited);
    let prunes_older = page.prunes_older();
    let oldest_regular = page.objects.iter().map(|post| post.id).min();
    let regular_posts = page_posts(&fields, &page.objects, own)?;
    let top_objects: Vec<_> = fields.iter().filter(|f| f.number == 19).collect();
    ensure!(
        top_objects.len() <= MAX_OBJECTS,
        "Too many pinned Moments objects"
    );
    let mut posts = Vec::with_capacity(top_objects.len() + regular_posts.len());
    if prior.max_id == 0 && !top_objects.is_empty() {
        let mut seen_ids = std::collections::HashSet::with_capacity(regular_posts.len());
        for post in &regular_posts {
            seen_ids.insert(post.id.clone());
        }
        for object in top_objects {
            let p::Value::Bytes(bytes) = &object.value else {
                anyhow::bail!("Invalid pinned Moments object");
            };
            let post = decode_post(bytes, own)?;
            if seen_ids.insert(post.id.clone()) {
                posts.push(post);
            }
        }
    }
    let last_regular_id = regular_posts.last().map(|p| p.id.clone());
    posts.extend(regular_posts);
    let md5 = page.first_page_md5;
    ensure!(
        md5.len() <= 4096 && page.ret_tips.len() <= 1024,
        "Invalid Moments album metadata"
    );
    ensure!(
        scalar32(&fields, 5)? == page.object_total_count
            && p::optional_data(&fields, 2)?.unwrap_or_default() == md5.as_bytes()
            && p::optional_data(&fields, 12)?.unwrap_or_default() == page.ret_tips.as_bytes(),
        "Ambiguous Moments album metadata"
    );
    let total_count = page.object_total_count;
    let primary_continue_id = match p::optional(&fields, 11)? {
        Some(p::Value::Varint(v)) if *v == page.continue_id => Some(page.continue_id),
        None => None,
        _ => anyhow::bail!("Invalid Moments continue ID"),
    };
    let secondary_continue_id = match p::optional(&fields, 20)? {
        Some(p::Value::Varint(v)) => Some(*v),
        None => None,
        _ => anyhow::bail!("Invalid Moments secondary continue ID"),
    };
    let continue_id = primary_continue_id
        .filter(|&v| v != 0)
        .or_else(|| secondary_continue_id.filter(|&v| v != 0))
        .or(primary_continue_id);
    // Mobile gap pages may be empty but provide a continuation cursor.
    let reached_end =
        page.status.ends() && !(page.code == 0 && continue_id.is_some_and(|v| v != 0));
    let ret_tips = (!page.ret_tips.is_empty()).then_some(page.ret_tips);
    let unchanged =
        prior.max_id == 0 && posts.is_empty() && !prior.md5.is_empty() && md5 == prior.md5;
    let mut cursor = prior.clone();
    if prior.max_id == 0 {
        cursor.md5 = md5;
    }
    if let Some(id) = last_regular_id {
        cursor.max_id = id.parse()?;
    } else if let Some(cid) = continue_id.filter(|&v| v != 0) {
        cursor.max_id = cid;
    }
    let (cover_url, cover_object_id) = match p::optional_data(&fields, 6)? {
        Some(raw_info) if !raw_info.is_empty() => {
            if let Ok(info_fields) = p::decode(raw_info) {
                let raw_bg = p::optional_data(&info_fields, 2)?
                    .and_then(|b| std::str::from_utf8(b).ok())
                    .map(str::trim)
                    .filter(|s| s.starts_with("http://") || s.starts_with("https://"))
                    .map(|s| {
                        if let Some(rest) = s.strip_prefix("http://mmsns.qpic.cn/") {
                            format!("https://mmsns.qpic.cn/{rest}")
                        } else {
                            s.to_owned()
                        }
                    });
                let obj_id = match p::optional(&info_fields, 3)? {
                    Some(p::Value::Varint(v)) if *v != 0 => Some(v.to_string()),
                    _ => None,
                };
                (raw_bg, obj_id)
            } else {
                (None, None)
            }
        }
        _ => (None, None),
    };
    Ok(MomentsUserPage {
        posts,
        cursor,
        total_count,
        ret_tips,
        continue_id,
        unchanged,
        reached_end,
        visibility_restricted,
        prunes_older,
        oldest_regular,
        cover_url,
        cover_object_id,
    })
}
fn parse_location_element(doc: &roxmltree::Document<'_>) -> Option<MomentLocation> {
    let node = doc
        .descendants()
        .find(|n| n.is_element() && n.has_tag_name("location"))?;
    let clean = |attr: &str, max_bytes: usize| -> Option<String> {
        let raw = node.attribute(attr).unwrap_or("").trim();
        if raw.len() > max_bytes || raw.chars().any(|c| c.is_control()) {
            return None;
        }
        Some(raw.to_owned())
    };
    let city = clean("city", 128)?;
    let poi_name = clean("poiName", 256)?;
    if city.is_empty() && poi_name.is_empty() {
        return None;
    }
    let poi_address = clean("poiAddress", 512).unwrap_or_default();
    let raw_lat = node
        .attribute("latitude")
        .and_then(|v| v.trim().parse::<f64>().ok())
        .filter(|v| v.is_finite());
    let raw_lng = node
        .attribute("longitude")
        .and_then(|v| v.trim().parse::<f64>().ok())
        .filter(|v| v.is_finite());
    let (ordered_lat, ordered_lng) = coordinates_in_order((raw_lat, raw_lng));
    let latitude = ordered_lat.filter(|v| (-90.0..=90.0).contains(v));
    let longitude = ordered_lng.filter(|v| (-180.0..=180.0).contains(v));
    Some(MomentLocation {
        city,
        poi_name,
        poi_address,
        latitude,
        longitude,
    })
}

/// Some Moments posts written by the official client exchange latitude and
/// longitude. Only swap them when latitude is impossible and the pair forms a
/// valid coordinate the other way round.
fn coordinates_in_order(saved: (Option<f64>, Option<f64>)) -> (Option<f64>, Option<f64>) {
    let (Some(lat), Some(lng)) = saved else {
        return saved;
    };
    if lat.abs() > 90.0 && lat.abs() <= 180.0 && lng.abs() <= 90.0 {
        (Some(lng), Some(lat))
    } else {
        saved
    }
}

/// Decode a post, including bounded plain text and separately typed comments.
pub fn decode_post(raw: &[u8], own: &str) -> Result<MomentPost> {
    ensure!(raw.len() <= MAX_BODY, "Moments object too large");
    let object = wechat_protocol::moments::SnsObject::decode(raw)?;
    project_post(raw, &object, own)
}

fn project_post(
    raw: &[u8],
    object: &wechat_protocol::moments::SnsObject,
    own: &str,
) -> Result<MomentPost> {
    ensure!(raw.len() <= MAX_BODY, "Moments object too large");
    let fields = p::decode(raw)?;
    ensure!(
        p::scalar(&fields, 1)? == object.id && object.id != 0,
        "Moments object identity mismatch"
    );
    check_text(&fields, 2, &object.username, 256)?;
    check_text(&fields, 3, &object.nickname, 1024)?;
    wechat_protocol::ordinary_identity(&object.username)?;
    let publisher = object.username.clone();
    let nickname = object.nickname.clone();
    let id = object.id;
    scalar32(&fields, 4)?;
    scalar32(&fields, 25)?;
    let mut content = String::new();
    let mut location = None;
    let mut media_count = 0;
    let mut media = Vec::new();
    let mut media_issue = None;
    let mut share = None;
    if let Some(buffer) = p::optional_data(&fields, 5)? {
        let envelope = p::decode(buffer)?;
        let xml = object.object_desc.as_slice();
        ensure!(
            p::scalar(&envelope, 1)? == xml.len() as u64 && p::data(&envelope, 2)? == xml,
            "Moments buffer mismatch"
        );
        ensure!(xml.len() <= 256 * 1024, "Moments description too large");
        if !xml.is_empty() {
            let doc = roxmltree::Document::parse(std::str::from_utf8(xml)?)?;
            if let Some(author) = doc
                .descendants()
                .find(|n| n.has_tag_name("username"))
                .and_then(|n| n.text())
            {
                ensure!(author == publisher, "Moments publisher mismatch");
            }
            content = doc
                .descendants()
                .find(|n| n.has_tag_name("contentDesc"))
                .and_then(|n| n.text())
                .unwrap_or("")
                .to_owned();
            ensure!(content.len() <= 64 * 1024, "Moments description too large");
            location = parse_location_element(&doc);
            media_count = doc
                .descendants()
                .filter(|n| n.has_tag_name("media"))
                .count()
                .min(128);
            media = media::parse(&doc);
            share = media::share(&doc);
            if media_count > 0 && media.is_empty() {
                media_issue = Some(media::layout(&doc));
            }
        }
    }
    ensure!(
        object.comments.len() + object.likes.len() <= 4096,
        "Too many Moments interactions"
    );
    let mut comments = Vec::with_capacity(object.comments.len());
    let mut likes = Vec::with_capacity(object.likes.len());
    let mut like_items = object.likes.iter();
    let mut comment_items = object.comments.iter();
    for field in fields.iter().filter(|f| matches!(f.number, 9 | 12)) {
        let p::Value::Bytes(bytes) = &field.value else {
            anyhow::bail!("Invalid Moments interaction");
        };
        let entry = if field.number == 9 {
            like_items.next()
        } else {
            comment_items.next()
        }
        .ok_or_else(|| anyhow::anyhow!("Missing Moments interaction"))?;
        let item = p::decode(bytes)?;
        check_text(&item, 1, &entry.username, 256)?;
        check_text(&item, 2, &entry.nickname, 1024)?;
        wechat_protocol::ordinary_identity(&entry.username)?;
        let username = entry.username.clone();
        let nickname = entry.nickname.clone();
        if field.number == 9 {
            likes.push(MomentPerson { username, nickname });
            continue;
        }
        scalar32(&item, 13)?;
        if entry.delete_flag != 0 {
            continue;
        }
        check_text(&item, 5, &entry.content, 16 * 1024)?;
        check_text(&item, 9, &entry.reply_username, 256)?;
        scalar32(&item, 6)?;
        // Upstream decodes the values; reject ambiguous or truncated wire representations.
        scalar32(&item, 3)?;
        scalar32(&item, 4)?;
        let wide = |number, value: u64| -> Result<Option<String>> {
            match p::optional(&item, number)? {
                None => Ok(None),
                Some(p::Value::Varint(v)) if *v == value => {
                    Ok((value != 0).then(|| value.to_string()))
                }
                _ => anyhow::bail!("Invalid Moments wide comment ID"),
            }
        };
        let id = signed_id(&item, 7)?;
        let reply_comment_id = signed_id(&item, 8)?;
        let reply_username =
            (!entry.reply_username.is_empty()).then(|| entry.reply_username.clone());
        // Pair the upstream entries with their exact raw bytes, in wire
        // order. The raw records bind cache keys and mobile-only aliases.
        let attachments = |number| {
            item.iter()
                .filter_map(move |field| match &field.value {
                    p::Value::Bytes(raw) if field.number == number => Some(raw.as_slice()),
                    _ => None,
                })
                .take(16)
                .enumerate()
        };
        let emojis = attachments(15)
            .zip(&entry.emojis)
            .filter_map(|((index, raw), info)| {
                media::parse_comment_emoji(index as u32, raw, info).ok()
            })
            .collect();
        let images = attachments(21)
            .zip(&entry.images)
            .filter_map(|((index, raw), info)| {
                media::parse_comment_image(index as u32, raw, info).ok()
            })
            .collect();
        comments.push(MomentComment {
            id,
            id2: wide(12, entry.comment_id2)?,
            reply_comment_id2: wide(11, entry.reply_comment_id2)?,
            kind: entry.kind,
            source: entry.source,
            username,
            nickname,
            content: entry.content.clone(),
            created_at: entry.create_time,
            reply_username,
            reply_comment_id,
            images,
            emojis,
        });
    }
    let supplied_liked = scalar32(&fields, 6)?.map(|value| value != 0);
    let own_in_list = likes.iter().any(|v| v.username == own);
    let liked = match (supplied_liked, own_in_list) {
        // Conflicting snapshots must not authorize a toggle.
        (Some(false), true) => None,
        (None, true) => Some(true),
        (flag, _) => flag,
    };
    Ok(MomentPost {
        id: id.to_string(),
        publisher,
        nickname,
        created_at: object.create_time,
        content,
        location,
        media_count,
        media,
        media_issue,
        share,
        liked,
        like_count: scalar32(&fields, 7)?,
        comment_count: scalar32(&fields, 10)?,
        likes,
        comments,
        delete_flag: object.delete_flag,
        raw: raw.to_vec(),
    })
}
/// Build a read of one object; no mutation.
pub use wechat_protocol::moments::object_detail_request as detail_request;
/// Decode an object reply, returning `Ok(None)` when the server returns `Ret == 0`
/// with an absent, empty, or zero-ID object (indicating the post was deleted).
pub fn decode_detail_or_deleted(raw: &[u8], id: u64, own: &str) -> Result<Option<MomentPost>> {
    ensure!(raw.len() <= MAX_BODY, "Moments detail too large");
    let fields = p::decode(raw)?;
    ret(&fields)?;
    let bytes = p::optional_data(&fields, 2)?.unwrap_or_default();
    match wechat_protocol::moments::decode_object_detail(raw, id)? {
        Some(object) => project_post(bytes, &object, own).map(Some),
        None => {
            if !bytes.is_empty() {
                ensure!(
                    p::scalar(&p::decode(bytes)?, 1)? == 0,
                    "Invalid deletion marker"
                );
            }
            Ok(None)
        }
    }
}

/// An accepted write may omit the object. Trigger only a readback, never a resubmit.
pub(crate) fn decode_comment_reply(raw: &[u8], id: u64, own: &str) -> Result<Option<MomentPost>> {
    ensure!(raw.len() <= MAX_BODY, "Moments comment reply too large");
    let fields = p::decode(raw)?;
    ret(&fields)?;
    let Some(object) = wechat_protocol::moments::decode_comment(raw, id)? else {
        return Ok(None);
    };
    Ok(p::data(&fields, 2)
        .and_then(|bytes| project_post(bytes, &object, own))
        .ok())
}
/// Decode an object reply and require the complete intended target ID.
pub fn decode_detail(raw: &[u8], id: u64, own: &str) -> Result<MomentPost> {
    decode_detail_or_deleted(raw, id, own)?
        .ok_or_else(|| anyhow::anyhow!("Moments object deleted or missing"))
}
pub use wechat_protocol::moments::ReplyTarget as MomentReplyTarget;

impl MomentComment {
    /// Use only after matching the selected identity against the fresh server post.
    pub fn reply_target(&self) -> Result<MomentReplyTarget> {
        let comment_id2 = self
            .id2
            .as_deref()
            .map(str::parse::<u64>)
            .transpose()?
            .unwrap_or(0);
        ensure!(
            self.id.unwrap_or(0) != 0 || comment_id2 != 0,
            "Missing Moments reply ID"
        );
        Ok(MomentReplyTarget {
            comment_id: self.id.unwrap_or(0),
            comment_id2,
            username: self.username.clone(),
            nickname: if self.nickname.trim().is_empty() {
                self.username.clone()
            } else {
                self.nickname.clone()
            },
            kind: if self.kind == 0 { 2 } else { self.kind },
            source: self.source,
            create_time: self.created_at,
        })
    }
}
/// Frozen action data owned by the submitting account actor.
pub struct MomentAction<'a> {
    /// Full post ID.
    pub object_id: u64,
    /// Publisher obtained from that exact post.
    pub publisher: &'a str,
    /// Authenticated sender display name, not an arbitrary contact remark.
    pub own_display_name: &'a str,
    /// Empty for like; nonempty ordinary text for comment.
    pub content: &'a str,
    /// Exactly 1 (like) or 2 (ordinary comment).
    pub action_type: u32,
    /// Frozen creation seconds.
    pub created_at: u32,
    /// Reserved preincrement sequence; not a promise of server deduplication.
    pub sequence: u64,
    /// Optional reply target (only valid when `action_type == 2`).
    pub reply_to: Option<MomentReplyTarget>,
}
/// Build a single like, plain comment, or reply to an existing comment.
pub fn action_request(state: &AccountState, action: &MomentAction<'_>) -> Result<Vec<u8>> {
    ensure!(
        action.object_id != 0 && action.created_at != 0,
        "Missing Moments action identity"
    );
    wechat_protocol::ordinary_identity(action.publisher)?;
    wechat_protocol::ordinary_identity(&state.own_username)?;
    ensure!(
        !action.own_display_name.is_empty() && action.own_display_name.len() <= 1024,
        "Missing Moments sender display name"
    );
    ensure!(
        (action.action_type == 1 && action.content.is_empty() && action.reply_to.is_none())
            || (action.action_type == 2
                && !action.content.trim().is_empty()
                && action.content.len() <= 2000),
        "Invalid Moments action"
    );
    use wechat_protocol::moments::{
        comment_client_id, comment_request, CommentKind, CommentRequest,
    };
    let reply = action.reply_to.clone();
    if let Some(target) = &reply {
        wechat_protocol::ordinary_identity(&target.username)?;
        ensure!(
            !target.nickname.is_empty()
                && target.nickname.len() <= 1024
                && (target.comment_id != 0 || target.comment_id2 != 0),
            "Invalid Moments reply target"
        );
    }
    let client_id = comment_client_id(
        action.object_id,
        action.created_at,
        action.sequence,
        reply.as_ref().map(|value| value.comment_id),
    );
    comment_request(
        state,
        &CommentRequest {
            id: action.object_id,
            author: action.publisher.into(),
            own_nickname: action.own_display_name.into(),
            create_time: action.created_at,
            kind: if action.action_type == 1 {
                CommentKind::Like
            } else {
                CommentKind::Comment
            },
            content: action.content.into(),
            reply,
            client_id,
        },
    )
}

/// Optional sticker metadata when posting a Moments emoji/sticker comment.
pub struct MomentCommentEmojiInput<'a> {
    pub md5: &'a str,
    pub desc: &'a str,
    pub width: i32,
    pub height: i32,
    pub size: i32,
}

/// Build an `SnsCommentRequest` carrying an attached `SnsEmojiInfo` sticker.
pub fn emoji_comment_request(
    state: &AccountState,
    action: &MomentAction<'_>,
    emoji: &MomentCommentEmojiInput<'_>,
) -> Result<Vec<u8>> {
    ensure!(action.action_type == 2, "Emoji comment requires comment action_type");
    ensure!(!emoji.md5.trim().is_empty() && emoji.md5.len() <= 128, "Invalid emoji md5");
    ensure!(
        action.object_id != 0 && action.created_at != 0,
        "Missing Moments action identity"
    );
    wechat_protocol::ordinary_identity(action.publisher)?;
    wechat_protocol::ordinary_identity(&state.own_username)?;
    ensure!(
        !action.own_display_name.is_empty() && action.own_display_name.len() <= 1024,
        "Missing Moments sender display name"
    );
    let reply = action.reply_to.as_ref();
    let create_time = reply.map_or(action.created_at, |r| r.create_time);
    let client_id = wechat_protocol::moments::comment_client_id(
        action.object_id,
        action.created_at,
        action.sequence,
        reply.map(|v| v.comment_id),
    );
    let content = if action.content.trim().is_empty() {
        if emoji.desc.trim().is_empty() {
            "[表情]"
        } else {
            emoji.desc.trim()
        }
    } else {
        action.content.trim()
    };
    let mut emoji_fields = vec![p::bytes(1, emoji.md5.trim().as_bytes())];
    if emoji.width > 0 {
        emoji_fields.push(p::int32(3, emoji.width));
    }
    if emoji.height > 0 {
        emoji_fields.push(p::int32(4, emoji.height));
    }
    if emoji.size > 0 {
        emoji_fields.push(p::int32(5, emoji.size));
    }
    if !emoji.desc.trim().is_empty() {
        emoji_fields.push(p::bytes(6, emoji.desc.trim().as_bytes()));
    }
    let emoji_msg = p::message(&emoji_fields)?;

    let mut action_fields = vec![
        p::bytes(1, state.own_username.as_bytes()),
        p::bytes(2, action.publisher.as_bytes()),
        p::bytes(3, action.own_display_name.as_bytes()),
        p::bytes(4, action.publisher.as_bytes()),
        p::uint(5, 2),
        p::uint(6, 0),
        p::uint(7, u64::from(create_time)),
        p::bytes(8, content.as_bytes()),
    ];
    if let Some(r) = reply {
        action_fields.push(p::int32(9, r.comment_id));
        action_fields.push(p::uint(12, r.comment_id2));
    }
    action_fields.push(p::bytes(17, &emoji_msg));
    action_fields.push(p::uint(18, 1));
    action_fields.push(p::int32(23, 2));

    let mut group = vec![p::uint(1, action.object_id), p::bytes(3, &p::message(&action_fields)?)];
    if let Some(r) = reply {
        group.push(p::bytes(
            4,
            &p::message(&[
                p::bytes(1, r.username.as_bytes()),
                p::bytes(3, r.nickname.as_bytes()),
                p::uint(5, u64::from(r.kind)),
                p::uint(6, u64::from(r.source)),
            ])?,
        ));
    }
    p::message(&[
        p::bytes(1, &wechat_protocol::wire::base_request(&state.device, state.uin, 0)?),
        p::bytes(2, &p::message(&group)?),
        p::bytes(3, client_id.as_bytes()),
    ])
}
/// Build deletion of one explicitly selected own post, not an unlike or a
/// comment deletion. The caller must obtain the selected object through an
/// authenticated fresh read and recheck user confirmation/account scope before
/// submission. Raw identity and displayed identity must agree; cached display
/// names or mutable UI flags do not establish ownership. This function does no I/O.
pub fn delete_own_post_request(state: &AccountState, selected: &MomentPost) -> Result<Vec<u8>> {
    wechat_protocol::ordinary_identity(&state.own_username)?;
    let original = decode_post(&selected.raw, &state.own_username)?;
    ensure!(
        original.id == selected.id
            && original.publisher == selected.publisher
            && original.publisher == state.own_username,
        "Moments post is not owned by this account"
    );
    let id = original.id.parse::<u64>()?;
    wechat_protocol::moments::object_op_request(
        state,
        id,
        wechat_protocol::moments::ObjectOp::Delete,
    )
}

pub fn operation_request(state: &AccountState, id: u64, comment: Option<i32>) -> Result<Vec<u8>> {
    use wechat_protocol::moments::ObjectOp;
    ensure!(
        id != 0 && comment != Some(0),
        "Missing Moments operation identity"
    );
    let op = match comment {
        Some(comment_id) => ObjectOp::DeleteComment { comment_id },
        None => ObjectOp::Unlike,
    };
    wechat_protocol::moments::object_op_request(state, id, op)
}
/// Verify a one-operation response, including valid explicit zero-result acknowledgements.
pub fn decode_operation(raw: &[u8]) -> Result<()> {
    ensure!(raw.len() <= MAX_BODY, "Moments operation reply too large");
    let fields = p::decode(raw)?;
    wechat_protocol::moments::decode_object_op(raw)?;
    let declared =
        scalar32(&fields, 2)?.ok_or_else(|| anyhow::anyhow!("Missing Moments result count"))?;
    let mut values = Vec::new();
    for f in fields.iter().filter(|f| f.number == 3) {
        match &f.value {
            p::Value::Varint(v) => values.push(i32::try_from(*v as i64)?),
            p::Value::Bytes(bytes) => {
                let mut at = 0;
                while at < bytes.len() {
                    ensure!(values.len() < 64, "Too many Moments results");
                    values.push(i32::try_from(p::read_varint(bytes, &mut at)? as i64)?);
                }
            }
            _ => anyhow::bail!("Invalid Moments result"),
        }
    }
    ensure!(
        declared as usize == values.len() && values.len() <= 1,
        "Moments operation rejected"
    );
    if let Some(&code) = values.iter().find(|&&v| v != 0) {
        return Err(
            wechat_protocol::ServiceRejected::new(wechat_protocol::Service::Moments, code).into(),
        );
    }
    Ok(())
}

/// Extract the `<TimelineObject>` XML from raw `SnsObject` bytes (`field 5`).
pub fn extract_raw_timeline_xml(raw_object_bytes: &[u8]) -> Option<String> {
    if raw_object_bytes.is_empty() || raw_object_bytes.len() > MAX_BODY {
        return None;
    }
    let fields = p::decode(raw_object_bytes).ok()?;
    let xml_bytes = optional_buffer(&fields, 5).ok()??;
    if xml_bytes.is_empty() || xml_bytes.len() > 64 * 1024 {
        return None;
    }
    let text = std::str::from_utf8(&xml_bytes).ok()?.trim();
    if text.is_empty() || text.contains('\0') {
        return None;
    }
    Some(text.to_owned())
}
