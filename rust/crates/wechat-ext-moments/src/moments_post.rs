//! Bounded Moments publication (CGI 209) request builders and response decoder.
//!
//! Callers must supply a fresh host-owned platform report (`wc_report`) and a
//! frozen per-intent `client_id` / `created_at`. No function performs network
//! I/O, uploads media, synthesizes missing reports or retries uncertain submits.
use super::{decode_post, ret, MomentPost, MAX_BODY};
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use wechat_protocol::{protobuf as p, AccountState};

const MAX_POST_CONTENT_BYTES: usize = 16 * 1024;
const MAX_REPORT_BYTES: usize = 64 * 1024;
const MAX_URL_BYTES: usize = 2048;
const MAX_MULTI_SPEC_BYTES: usize = 16 * 1024;
const MAX_MEDIA_BYTES: u64 = 64 * 1024 * 1024;
const MAX_DIMENSION: u32 = 32768;
/// Maximum images accepted in one multi-image Moments post.
pub const MAX_MOMENT_POST_IMAGES: usize = 9;

const MAX_AUDIENCE_USERS: usize = 2000;
const MAX_AUDIENCE_TAGS: usize = 200;
const MAX_WITH_USERS: usize = 200;

/// Explicit publication visibility; never defaults silently.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MomentPostVisibility {
    /// Only visible to the publishing account (`Privacy = 1`).
    OnlyMe,
    /// Visible to all friends (`Privacy = 0`).
    Friends,
    /// Visible only to the selected friend usernames and contact label IDs.
    VisibleTo {
        /// Included friend usernames sent in `GroupUser`.
        users: Vec<String>,
        /// Included contact label IDs sent in `GroupContactTagIdList`.
        tag_ids: Vec<u32>,
    },
    /// Hidden from the selected friend usernames and contact label IDs.
    HiddenFrom {
        /// Excluded friend usernames sent in `BlackList`.
        users: Vec<String>,
        /// Excluded contact label IDs sent in `BlackContactTagIdList`.
        tag_ids: Vec<u32>,
    },
}

impl MomentPostVisibility {
    const fn wire_private(&self) -> u32 {
        match self {
            Self::OnlyMe => 1,
            Self::Friends | Self::VisibleTo { .. } | Self::HiddenFrom { .. } => 0,
        }
    }
}

/// Host-verified uploaded image receipt for one Moments post item.
#[derive(Clone)]
pub struct MomentUploadedImage {
    pub url: String,
    pub thumb_url: String,
    pub width: u32,
    pub height: u32,
    pub total_size: u64,
}

/// Host-verified uploaded video receipt for one Moments post item.
#[derive(Clone)]
pub struct MomentUploadedVideo {
    pub url: String,
    pub thumb_url: String,
    pub md5: String,
    pub width: u32,
    pub height: u32,
    pub total_size: u64,
    pub duration_seconds: u32,
}

/// Host-supplied video multi-spec experiment configuration.
#[derive(Clone)]
pub struct MomentVideoMultiSpec {
    pub quality_level: u32,
    pub raw_multi_spec: String,
}

/// Rich share-card payload for non-photo/non-video Moments posts.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum MomentPostShareCard {
    /// Shared web link (`contentStyle = 3`).
    Link {
        /// Card title.
        title: String,
        /// Optional description.
        #[serde(default)]
        description: String,
        /// Target HTTP/HTTPS URL.
        url: String,
        /// Optional thumbnail URL.
        #[serde(default, rename = "thumbUrl")]
        thumb_url: String,
        /// Optional source display name.
        #[serde(default, rename = "sourceName")]
        source_name: String,
    },
    /// Official-account article (`contentStyle = 3`, `contentSubStyle = 1`, `<mmreadershare>`).
    Article {
        /// Article title.
        title: String,
        /// Optional digest.
        #[serde(default)]
        digest: String,
        /// Target HTTP/HTTPS URL.
        url: String,
        /// Optional cover image URL.
        #[serde(default, rename = "coverUrl")]
        cover_url: String,
        /// Optional Official Account username.
        #[serde(default, rename = "sourceUsername")]
        source_username: String,
        /// Optional Official Account display name.
        #[serde(default, rename = "sourceName")]
        source_name: String,
    },
    /// Shared Channels (视频号) video (`contentStyle = 28`, `<finderFeed>`).
    ChannelsVideo {
        /// Channels object ID.
        #[serde(rename = "objectId")]
        object_id: String,
        /// Channels object nonce ID.
        #[serde(rename = "objectNonceId")]
        object_nonce_id: String,
        /// Author nickname.
        #[serde(default)]
        nickname: String,
        /// Author username.
        #[serde(default)]
        username: String,
        /// Author avatar URL.
        #[serde(default)]
        avatar: String,
        /// Video description.
        #[serde(default)]
        desc: String,
        /// Cover image URL.
        #[serde(default, rename = "coverUrl")]
        cover_url: String,
        /// Media URL.
        #[serde(default, rename = "mediaUrl")]
        media_url: String,
    },
    /// Shared Channels (视频号) live stream (`contentStyle = 34`).
    ChannelsLive {
        /// Live ID.
        #[serde(rename = "liveId")]
        live_id: String,
        /// Object ID.
        #[serde(rename = "objectId")]
        object_id: String,
        /// Nonce ID.
        #[serde(rename = "nonceId")]
        nonce_id: String,
        /// Host username.
        #[serde(rename = "finderUsername")]
        finder_username: String,
        /// Host nickname.
        #[serde(default)]
        nickname: String,
        /// Host avatar URL.
        #[serde(default, rename = "headUrl")]
        head_url: String,
        /// Live description.
        #[serde(default)]
        desc: String,
        /// Cover image URL.
        #[serde(default, rename = "coverUrl")]
        cover_url: String,
        /// Emit `<finderLiveInvite>` instead of `<finderLive>` when true.
        #[serde(default, rename = "asInvite")]
        as_invite: bool,
    },
    /// Classic music card (`contentStyle = 4`, `<musicInfo>`).
    Music {
        /// Song title.
        title: String,
        /// Singer name.
        #[serde(default)]
        singer: String,
        /// Web URL.
        #[serde(default, rename = "webUrl")]
        web_url: String,
        /// Audio stream URL.
        #[serde(default, rename = "dataUrl")]
        data_url: String,
        /// Low-bandwidth audio URL.
        #[serde(default, rename = "lowBandUrl")]
        low_band_url: String,
        /// Cover image URL.
        #[serde(default, rename = "coverUrl")]
        cover_url: String,
        /// Source app ID.
        #[serde(default, rename = "appId")]
        app_id: String,
    },
    /// Music share card (`contentStyle = 42`, `<musicShareItem>`).
    MusicShare {
        /// Song title.
        title: String,
        /// Singer name.
        #[serde(default)]
        singer: String,
        /// Album name.
        #[serde(default)]
        album: String,
        /// Web URL.
        #[serde(default, rename = "webUrl")]
        web_url: String,
        /// Audio stream URL.
        #[serde(default, rename = "dataUrl")]
        data_url: String,
        /// Cover image URL.
        #[serde(default, rename = "coverUrl")]
        cover_url: String,
        /// Music ID (`mid`).
        #[serde(default)]
        mid: String,
        /// MV Channels object ID.
        #[serde(default, rename = "mvObjectId")]
        mv_object_id: String,
        /// MV Channels nonce ID.
        #[serde(default, rename = "mvNonceId")]
        mv_nonce_id: String,
        /// Duration.
        #[serde(default)]
        duration: u32,
        /// Source display app ID.
        #[serde(default, rename = "appId")]
        app_id: String,
    },
    /// Ting audio card (`contentStyle = 47`, `<tingListenItem>`).
    TingListen {
        /// Listen ID.
        #[serde(rename = "listenId")]
        listen_id: String,
        /// Serialized `listenItem` payload.
        #[serde(default, rename = "listenItem")]
        listen_item: String,
        /// Item type.
        #[serde(default, rename = "itemType")]
        item_type: u32,
        /// Display title.
        #[serde(default)]
        title: String,
        /// Optional web URL.
        #[serde(default)]
        url: String,
    },
    /// Ting category/playlist card (`contentStyle = 48`, `<tingCategoryItem>`).
    TingCategory {
        /// Category ID.
        #[serde(rename = "categoryId")]
        category_id: String,
        /// Serialized `categoryItem` payload.
        #[serde(default, rename = "categoryItem")]
        category_item: String,
        /// Category type.
        #[serde(default, rename = "itemType")]
        item_type: u32,
        /// Display title.
        #[serde(default)]
        title: String,
        /// Optional web URL.
        #[serde(default)]
        url: String,
    },
    /// Mini Program card (`contentStyle = 30`, `<weappInfo>`).
    MiniProgram {
        /// Card title.
        title: String,
        /// Optional description.
        #[serde(default)]
        description: String,
        /// Fallback web URL.
        #[serde(default)]
        url: String,
        /// Mini Program username (`gh_...@app`).
        #[serde(rename = "appUsername")]
        app_username: String,
        /// Target page path.
        #[serde(default, rename = "pagePath")]
        page_path: String,
        /// Version.
        #[serde(default)]
        version: u32,
        /// Thumbnail URL.
        #[serde(default, rename = "thumbUrl")]
        thumb_url: String,
    },
    /// LiteApp card (`contentStyle = 41`, `<liteApp>`).
    LiteApp {
        /// Card title.
        title: String,
        /// Optional description.
        #[serde(default)]
        description: String,
        /// Fallback web URL.
        #[serde(default)]
        url: String,
        /// LiteApp ID.
        #[serde(rename = "appId")]
        app_id: String,
        /// Target path.
        #[serde(default)]
        path: String,
        /// Query string.
        #[serde(default)]
        query: String,
        /// Thumbnail URL.
        #[serde(default, rename = "thumbUrl")]
        thumb_url: String,
    },
}

/// Supported Moments post content shapes.
#[derive(Clone)]
pub enum MomentPostPayload {
    PlainText {
        content: String,
    },
    SingleImage {
        image: MomentUploadedImage,
    },
    SingleImageText {
        content: String,
        image: MomentUploadedImage,
    },
    /// Ordered 1..=9 uploaded images without caption (`contentStyle = 1`).
    Images {
        images: Vec<MomentUploadedImage>,
    },
    /// Ordered 1..=9 uploaded images with caption (`contentStyle = 1`).
    ImagesText {
        content: String,
        images: Vec<MomentUploadedImage>,
    },
    SingleVideo {
        video: MomentUploadedVideo,
        multi_spec: Option<MomentVideoMultiSpec>,
    },
    SingleVideoText {
        content: String,
        video: MomentUploadedVideo,
        multi_spec: Option<MomentVideoMultiSpec>,
    },
    /// Rich share card (links, articles, Channels, music, Mini Program, LiteApp).
    ShareCard {
        content: String,
        card: MomentPostShareCard,
    },
}

/// Location metadata attached to a published Moments post (`<location .../>`).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct MomentPostLocation {
    pub city: String,
    pub latitude: f32,
    pub longitude: f32,
    pub poi_name: String,
    pub poi_address: String,
    pub poi_scale: f32,
    pub poi_info_url: String,
    pub poi_classify_id: String,
    pub poi_classify_type: i32,
    pub poi_clickable_status: i32,
    pub country: String,
    pub poi_address_name: String,
}

/// Frozen per-intent Moments publication input owned by the submitting actor.
#[derive(Clone)]
pub struct MomentPostIntent {
    pub created_at: u32,
    pub client_id: String,
    pub visibility: MomentPostVisibility,
    /// Friend usernames notified ("remind who to look") via `WithUserList`.
    pub with_users: Vec<String>,
    /// Optional geographic location / POI displayed on the timeline card.
    pub location: Option<MomentPostLocation>,
    pub wc_report: Vec<u8>,
    pub payload: MomentPostPayload,
}

fn validate_audience_users(users: &[String], own: &str, max: usize) -> Result<Vec<String>> {
    let mut out = Vec::new();
    let mut seen = std::collections::BTreeSet::new();
    for user in users {
        ensure!(
            !user.is_empty()
                && user.len() <= 256
                && user != own
                && !user.chars().any(|c| c.is_whitespace() || c.is_control())
                && !user.ends_with("@chatroom")
                && !user.ends_with("@im.chatroom"),
            "Invalid Moments audience username"
        );
        if seen.insert(user.as_str()) {
            out.push(user.clone());
            ensure!(out.len() <= max, "Too many Moments audience usernames");
        }
    }
    Ok(out)
}

fn validate_tag_ids(tag_ids: &[u32]) -> Result<Vec<u32>> {
    let mut out = Vec::new();
    let mut seen = std::collections::BTreeSet::new();
    for &id in tag_ids {
        ensure!(id != 0, "Invalid Moments audience tag ID");
        if seen.insert(id) {
            out.push(id);
            ensure!(
                out.len() <= MAX_AUDIENCE_TAGS,
                "Too many Moments audience tags"
            );
        }
    }
    Ok(out)
}

fn encode_packed_u32(values: &[u32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(values.len() * 2);
    for &value in values {
        out.extend_from_slice(&p::varint(u64::from(value)));
    }
    out
}

/// Build one CGI 209 (`/cgi-bin/micromsg-bin/mmsnspost`) request body.
/// Requires a fresh non-empty `wc_report` and frozen 32-char lowercase hex `client_id`.
pub fn post_request(state: &AccountState, intent: &MomentPostIntent) -> Result<Vec<u8>> {
    wechat_protocol::ordinary_identity(&state.own_username)?;
    ensure!(intent.created_at != 0, "Missing Moments post timestamp");
    ensure!(
        intent.client_id.len() == 32
            && intent
                .client_id
                .bytes()
                .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')),
        "Invalid Moments post client ID"
    );
    ensure!(
        !intent.wc_report.is_empty() && intent.wc_report.len() <= MAX_REPORT_BYTES,
        "Missing or oversized Moments platform report"
    );

    let with_users =
        validate_audience_users(&intent.with_users, &state.own_username, MAX_WITH_USERS)?;
    if matches!(intent.visibility, MomentPostVisibility::OnlyMe) {
        ensure!(
            with_users.is_empty(),
            "OnlyMe Moments post cannot remind other users"
        );
    }
    let (group_users, group_tags, black_users, black_tags) = match &intent.visibility {
        MomentPostVisibility::OnlyMe | MomentPostVisibility::Friends => {
            (Vec::new(), Vec::new(), Vec::new(), Vec::new())
        }
        MomentPostVisibility::VisibleTo { users, tag_ids } => {
            let users = validate_audience_users(users, &state.own_username, MAX_AUDIENCE_USERS)?;
            let tags = validate_tag_ids(tag_ids)?;
            ensure!(
                !users.is_empty() || !tags.is_empty(),
                "VisibleTo Moments post requires at least one contact or tag"
            );
            (users, tags, Vec::new(), Vec::new())
        }
        MomentPostVisibility::HiddenFrom { users, tag_ids } => {
            let users = validate_audience_users(users, &state.own_username, MAX_AUDIENCE_USERS)?;
            let tags = validate_tag_ids(tag_ids)?;
            ensure!(
                !users.is_empty() || !tags.is_empty(),
                "HiddenFrom Moments post requires at least one contact or tag"
            );
            (Vec::new(), Vec::new(), users, tags)
        }
    };

    let xml = build_post_xml(&state.own_username, intent)?;
    let wc_ext = p::message(&[p::bytes(3, &p::buffer(&intent.wc_report))])?;
    let base = wechat_protocol::wire::base_request(&state.device, state.uin, 0)?;

    let mut fields = vec![
        p::bytes(1, &base),
        p::bytes(2, &p::buffer(xml.as_bytes())),
        p::uint(3, with_users.len() as u64),
    ];
    for user in &with_users {
        fields.push(p::bytes(4, &p::bytes(1, user.as_bytes())));
    }
    fields.extend([
        p::uint(5, u64::from(intent.visibility.wire_private())),
        p::uint(6, 0),
        p::bytes(7, intent.client_id.as_bytes()),
        p::uint(9, 0),
        p::uint(13, black_users.len() as u64),
    ]);
    for user in &black_users {
        fields.push(p::bytes(14, &p::bytes(1, user.as_bytes())));
    }
    fields.push(p::uint(16, group_users.len() as u64));
    for user in &group_users {
        fields.push(p::bytes(17, &p::bytes(1, user.as_bytes())));
    }
    fields.push(p::bytes(28, &p::buffer(&wc_ext)));
    fields.push(p::uint(36, black_tags.len() as u64));
    if !black_tags.is_empty() {
        fields.push(p::bytes(37, &encode_packed_u32(&black_tags)));
    }
    fields.push(p::uint(38, group_tags.len() as u64));
    if !group_tags.is_empty() {
        fields.push(p::bytes(39, &encode_packed_u32(&group_tags)));
    }

    let body = p::message(&fields)?;
    ensure!(body.len() <= MAX_BODY, "Moments post request too large");
    Ok(body)
}

/// Decode one CGI 209 response, requiring explicit `ret == 0` and a returned
/// `SnsObject` whose publisher matches the submitting account.
pub fn decode_post_response(raw: &[u8], own: &str) -> Result<MomentPost> {
    ensure!(raw.len() <= MAX_BODY, "Moments post reply too large");
    wechat_protocol::ordinary_identity(own)?;
    let fields = p::decode(raw)?;
    ret(&fields)?;
    let post = decode_post(p::data(&fields, 2)?, own)?;
    ensure!(
        post.publisher == own,
        "Moments post reply publisher mismatch"
    );
    Ok(post)
}

fn validate_content(text: &str) -> Result<()> {
    ensure!(
        !text.trim().is_empty() && text.len() <= MAX_POST_CONTENT_BYTES,
        "Invalid Moments post text"
    );
    ensure!(
        text.chars().all(|c| matches!(c, '\t' | '\n' | '\r')
            || (!c.is_control() && c != '\u{FFFE}' && c != '\u{FFFF}')),
        "Invalid XML character in Moments post text"
    );
    Ok(())
}

fn validate_locator(url: &str) -> Result<()> {
    ensure!(
        !url.is_empty() && url.len() <= MAX_URL_BYTES,
        "Invalid Moments media locator length"
    );
    ensure!(
        url.is_ascii()
            && (url.starts_with("http://") || url.starts_with("https://"))
            && !url
                .bytes()
                .any(|b| b.is_ascii_control() || b == b' ' || b == b'\\' || b == b'#'),
        "Invalid Moments media locator syntax"
    );
    let rest = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"))
        .unwrap_or("");
    let authority = rest.split('/').next().unwrap_or("");
    ensure!(
        !authority.is_empty() && !authority.contains('@'),
        "Invalid Moments media locator authority"
    );
    Ok(())
}

fn validate_dimensions(width: u32, height: u32, total_size: u64) -> Result<()> {
    ensure!(
        (1..=MAX_DIMENSION).contains(&width) && (1..=MAX_DIMENSION).contains(&height),
        "Invalid Moments media dimensions"
    );
    ensure!(
        (1..=MAX_MEDIA_BYTES).contains(&total_size),
        "Invalid Moments media size"
    );
    Ok(())
}

fn xml_escape(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            '\r' => out.push_str("&#xD;"),
            _ => out.push(ch),
        }
    }
    out
}

fn standard_base64(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = u32::from(chunk[0]);
        let b1 = if chunk.len() > 1 {
            u32::from(chunk[1])
        } else {
            0
        };
        let b2 = if chunk.len() > 2 {
            u32::from(chunk[2])
        } else {
            0
        };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 63) as usize] as char);
        out.push(TABLE[((triple >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((triple >> 6) & 63) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(triple & 63) as usize] as char
        } else {
            '='
        });
    }
    out
}

fn validate_xml_attr(value: &str, max_bytes: usize, label: &str) -> Result<()> {
    ensure!(value.len() <= max_bytes, "{label} exceeds budget");
    ensure!(
        value
            .chars()
            .all(|c| !c.is_control() && c != '\u{FFFE}' && c != '\u{FFFF}'),
        "Invalid XML character in {label}"
    );
    Ok(())
}

fn format_scale(scale: f32) -> String {
    if scale == 0.0 {
        "0".into()
    } else {
        format!("{scale}")
    }
}

/// Six-decimal coordinate from the shortest decimal form of the `f32`, so
/// 39.9042_f32 prints `39.904200` rather than the widened `39.904201`.
fn format_coord(value: f32) -> String {
    let shortest: f64 = value.to_string().parse().unwrap_or(f64::from(value));
    format!("{shortest:.6}")
}

fn location_xml(loc: &MomentPostLocation) -> Result<String> {
    ensure!(
        loc.latitude.is_finite() && (-90.0..=90.0).contains(&loc.latitude),
        "Invalid Moments location latitude"
    );
    ensure!(
        loc.longitude.is_finite() && (-180.0..=180.0).contains(&loc.longitude),
        "Invalid Moments location longitude"
    );
    ensure!(
        loc.poi_scale.is_finite() && loc.poi_scale >= 0.0,
        "Invalid Moments location scale"
    );
    ensure!(
        !loc.city.trim().is_empty() || !loc.poi_name.trim().is_empty(),
        "Moments location requires city or POI name"
    );
    validate_xml_attr(&loc.city, 128, "Moments city")?;
    validate_xml_attr(&loc.poi_name, 256, "Moments POI name")?;
    validate_xml_attr(&loc.poi_address, 512, "Moments POI address")?;
    validate_xml_attr(&loc.poi_info_url, 512, "Moments POI info URL")?;
    validate_xml_attr(&loc.poi_classify_id, 256, "Moments POI classify ID")?;
    validate_xml_attr(&loc.country, 128, "Moments country")?;
    validate_xml_attr(&loc.poi_address_name, 256, "Moments POI address name")?;

    let mut out = String::with_capacity(256);
    out.push_str("<location");
    if !loc.city.is_empty() {
        out.push_str(" city=\"");
        out.push_str(&xml_escape(&loc.city));
        out.push('"');
    }
    out.push_str(&format!(
        " latitude=\"{}\" longitude=\"{}\"",
        format_coord(loc.latitude),
        format_coord(loc.longitude)
    ));
    if !loc.poi_name.is_empty() {
        out.push_str(" poiName=\"");
        out.push_str(&xml_escape(&loc.poi_name));
        out.push('"');
    }
    if !loc.poi_address.is_empty() {
        out.push_str(" poiAddress=\"");
        out.push_str(&xml_escape(&loc.poi_address));
        out.push('"');
    }
    out.push_str(" poiScale=\"");
    out.push_str(&format_scale(loc.poi_scale));
    out.push('"');
    if !loc.poi_info_url.is_empty() {
        out.push_str(" poiInfoUrl=\"");
        out.push_str(&xml_escape(&loc.poi_info_url));
        out.push('"');
    }
    if !loc.poi_classify_id.is_empty() {
        out.push_str(" poiClassifyId=\"");
        out.push_str(&xml_escape(&loc.poi_classify_id));
        out.push('"');
    }
    out.push_str(&format!(
        " poiClassifyType=\"{}\" poiClickableStatus=\"{}\"",
        loc.poi_classify_type, loc.poi_clickable_status
    ));
    if !loc.country.is_empty() {
        out.push_str(" country=\"");
        out.push_str(&xml_escape(&loc.country));
        out.push('"');
    }
    if !loc.poi_address_name.is_empty() {
        out.push_str(" poiAddressName=\"");
        out.push_str(&xml_escape(&loc.poi_address_name));
        out.push('"');
    }
    out.push_str("/>");
    Ok(out)
}

fn check_share_text(value: &str, max_bytes: usize, label: &str) -> Result<()> {
    ensure!(value.len() <= max_bytes, "{label} exceeds budget");
    ensure!(
        value.chars().all(|c| {
            matches!(c, '\t' | '\n' | '\r')
                || (!c.is_control() && c != '\u{FFFE}' && c != '\u{FFFF}')
        }),
        "Invalid XML character in {label}"
    );
    Ok(())
}

fn check_http_url(value: &str, label: &str) -> Result<()> {
    check_share_text(value, MAX_URL_BYTES, label)?;
    ensure!(
        !value.chars().any(char::is_whitespace),
        "{label} must not contain whitespace"
    );
    let parsed = url::Url::parse(value)?;
    ensure!(
        matches!(parsed.scheme(), "http" | "https") && parsed.host_str().is_some(),
        "{label} must use http or https scheme"
    );
    Ok(())
}

fn check_optional_http_url(value: &str, label: &str) -> Result<()> {
    if !value.is_empty() {
        check_http_url(value, label)?;
    }
    Ok(())
}

/// Validate a rich share card before building `<TimelineObject>` XML or submitting.
pub fn validate_share_card(card: &MomentPostShareCard) -> Result<()> {
    match card {
        MomentPostShareCard::Link {
            title,
            description,
            url,
            thumb_url,
            source_name,
        } => {
            ensure!(!title.trim().is_empty(), "Missing link title");
            check_share_text(title, 4096, "link.title")?;
            check_share_text(description, 4096, "link.description")?;
            check_share_text(source_name, 1024, "link.sourceName")?;
            check_http_url(url, "link.url")?;
            check_optional_http_url(thumb_url, "link.thumbUrl")?;
        }
        MomentPostShareCard::Article {
            title,
            digest,
            url,
            cover_url,
            source_username,
            source_name,
        } => {
            ensure!(!title.trim().is_empty(), "Missing article title");
            check_share_text(title, 4096, "article.title")?;
            check_share_text(digest, 4096, "article.digest")?;
            check_share_text(source_username, 256, "article.sourceUsername")?;
            check_share_text(source_name, 1024, "article.sourceName")?;
            check_http_url(url, "article.url")?;
            check_optional_http_url(cover_url, "article.coverUrl")?;
        }
        MomentPostShareCard::ChannelsVideo {
            object_id,
            object_nonce_id,
            nickname,
            username,
            avatar,
            desc,
            cover_url,
            media_url,
        } => {
            ensure!(!object_id.trim().is_empty(), "Missing finderFeed.objectId");
            ensure!(
                !object_nonce_id.trim().is_empty(),
                "Missing finderFeed.objectNonceId"
            );
            check_share_text(object_id, 256, "finderFeed.objectId")?;
            check_share_text(object_nonce_id, 256, "finderFeed.objectNonceId")?;
            check_share_text(nickname, 1024, "finderFeed.nickname")?;
            check_share_text(username, 256, "finderFeed.username")?;
            check_share_text(desc, 4096, "finderFeed.desc")?;
            check_optional_http_url(avatar, "finderFeed.avatar")?;
            check_optional_http_url(cover_url, "finderFeed.coverUrl")?;
            check_optional_http_url(media_url, "finderFeed.mediaUrl")?;
        }
        MomentPostShareCard::ChannelsLive {
            live_id,
            object_id,
            nonce_id,
            finder_username,
            nickname,
            head_url,
            desc,
            cover_url,
            ..
        } => {
            ensure!(!live_id.trim().is_empty(), "Missing finderLive.liveId");
            ensure!(!object_id.trim().is_empty(), "Missing finderLive.objectId");
            check_share_text(live_id, 256, "finderLive.liveId")?;
            check_share_text(object_id, 256, "finderLive.objectId")?;
            check_share_text(nonce_id, 256, "finderLive.nonceId")?;
            check_share_text(finder_username, 256, "finderLive.finderUsername")?;
            check_share_text(nickname, 1024, "finderLive.nickname")?;
            check_share_text(desc, 4096, "finderLive.desc")?;
            check_optional_http_url(head_url, "finderLive.headUrl")?;
            check_optional_http_url(cover_url, "finderLive.coverUrl")?;
        }
        MomentPostShareCard::Music {
            title,
            singer,
            web_url,
            data_url,
            low_band_url,
            cover_url,
            app_id,
        } => {
            ensure!(!title.trim().is_empty(), "Missing music title");
            check_share_text(title, 4096, "music.title")?;
            check_share_text(singer, 1024, "music.singer")?;
            check_share_text(app_id, 256, "music.appId")?;
            check_optional_http_url(web_url, "music.webUrl")?;
            check_optional_http_url(data_url, "music.dataUrl")?;
            check_optional_http_url(low_band_url, "music.lowBandUrl")?;
            check_optional_http_url(cover_url, "music.coverUrl")?;
            ensure!(
                !data_url.is_empty() || !web_url.is_empty(),
                "Music post requires dataUrl or webUrl"
            );
        }
        MomentPostShareCard::MusicShare {
            title,
            singer,
            album,
            web_url,
            data_url,
            cover_url,
            mid,
            mv_object_id,
            mv_nonce_id,
            app_id,
            ..
        } => {
            ensure!(!title.trim().is_empty(), "Missing musicShare title");
            check_share_text(title, 4096, "musicShare.title")?;
            check_share_text(singer, 1024, "musicShare.singer")?;
            check_share_text(album, 1024, "musicShare.album")?;
            check_share_text(mid, 256, "musicShare.mid")?;
            check_share_text(mv_object_id, 256, "musicShare.mvObjectId")?;
            check_share_text(mv_nonce_id, 256, "musicShare.mvNonceId")?;
            check_share_text(app_id, 256, "musicShare.appId")?;
            check_optional_http_url(web_url, "musicShare.webUrl")?;
            check_optional_http_url(data_url, "musicShare.dataUrl")?;
            check_optional_http_url(cover_url, "musicShare.coverUrl")?;
            ensure!(
                !mv_object_id.is_empty() || !mid.is_empty() || !web_url.is_empty(),
                "MusicShare post requires mvObjectId, mid, or webUrl"
            );
        }
        MomentPostShareCard::TingListen {
            listen_id,
            listen_item,
            title,
            url,
            ..
        } => {
            ensure!(
                !listen_id.trim().is_empty() || !listen_item.trim().is_empty(),
                "TingListen post requires listenId or listenItem"
            );
            check_share_text(listen_id, 512, "tingListen.listenId")?;
            check_share_text(listen_item, 16384, "tingListen.listenItem")?;
            check_share_text(title, 4096, "tingListen.title")?;
            check_optional_http_url(url, "tingListen.url")?;
        }
        MomentPostShareCard::TingCategory {
            category_id,
            category_item,
            title,
            url,
            ..
        } => {
            ensure!(
                !category_id.trim().is_empty() || !category_item.trim().is_empty(),
                "TingCategory post requires categoryId or categoryItem"
            );
            check_share_text(category_id, 512, "tingCategory.categoryId")?;
            check_share_text(category_item, 16384, "tingCategory.categoryItem")?;
            check_share_text(title, 4096, "tingCategory.title")?;
            check_optional_http_url(url, "tingCategory.url")?;
        }
        MomentPostShareCard::MiniProgram {
            title,
            description,
            url,
            app_username,
            page_path,
            thumb_url,
            ..
        } => {
            ensure!(!title.trim().is_empty(), "Missing miniProgram title");
            ensure!(
                !app_username.trim().is_empty(),
                "Missing miniProgram.appUsername"
            );
            check_share_text(title, 4096, "miniProgram.title")?;
            check_share_text(description, 4096, "miniProgram.description")?;
            check_share_text(app_username, 256, "miniProgram.appUsername")?;
            check_share_text(page_path, 2048, "miniProgram.pagePath")?;
            check_optional_http_url(url, "miniProgram.url")?;
            check_optional_http_url(thumb_url, "miniProgram.thumbUrl")?;
        }
        MomentPostShareCard::LiteApp {
            title,
            description,
            url,
            app_id,
            path,
            query,
            thumb_url,
        } => {
            ensure!(!title.trim().is_empty(), "Missing liteApp title");
            ensure!(!app_id.trim().is_empty(), "Missing liteApp.appId");
            check_share_text(title, 4096, "liteApp.title")?;
            check_share_text(description, 4096, "liteApp.description")?;
            check_share_text(app_id, 256, "liteApp.appId")?;
            check_share_text(path, 2048, "liteApp.path")?;
            check_share_text(query, 2048, "liteApp.query")?;
            check_optional_http_url(url, "liteApp.url")?;
            check_optional_http_url(thumb_url, "liteApp.thumbUrl")?;
        }
    }
    Ok(())
}

fn tag_if(out: &mut String, tag: &str, value: &str) {
    if !value.is_empty() {
        out.push('<');
        out.push_str(tag);
        out.push('>');
        out.push_str(&xml_escape(value));
        out.push_str("</");
        out.push_str(tag);
        out.push('>');
    }
}

fn tag_or_empty(out: &mut String, tag: &str, value: &str) {
    out.push('<');
    out.push_str(tag);
    if value.is_empty() {
        out.push_str("/>");
    } else {
        out.push('>');
        out.push_str(&xml_escape(value));
        out.push_str("</");
        out.push_str(tag);
        out.push('>');
    }
}

fn is_mp_article_url(raw: &str) -> bool {
    let trimmed = raw.trim();
    let lower = trimmed.to_ascii_lowercase();
    let Some(rest) = lower
        .strip_prefix("https://")
        .or_else(|| lower.strip_prefix("http://"))
    else {
        return false;
    };
    let host_port = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = host_port.split(':').next().unwrap_or("");
    host == "mp.weixin.qq.com"
}

fn thumb_media_xml(url: &str) -> String {
    if url.is_empty() {
        String::new()
    } else {
        let esc = xml_escape(url);
        format!(
            "<media><id>0</id><type>2</type><title/><description/><private>0</private><userData/><subType>0</subType><url type=\"1\">{esc}</url><thumb type=\"1\">{esc}</thumb></media>"
        )
    }
}

fn audio_media_xml(
    title: &str,
    singer: &str,
    data_url: &str,
    low_url: &str,
    cover_url: &str,
) -> String {
    if data_url.is_empty() && cover_url.is_empty() {
        return String::new();
    }
    let mut out = String::from("<media><id>0</id><type>3</type>");
    tag_or_empty(&mut out, "title", title);
    tag_or_empty(&mut out, "description", singer);
    out.push_str("<private>0</private><userData/><subType>0</subType>");
    if !data_url.is_empty() {
        out.push_str("<url type=\"1\">");
        out.push_str(&xml_escape(data_url));
        out.push_str("</url>");
    }
    if !low_url.is_empty() {
        out.push_str("<lowBandUrl type=\"1\">");
        out.push_str(&xml_escape(low_url));
        out.push_str("</lowBandUrl>");
    }
    if !cover_url.is_empty() {
        out.push_str("<thumb type=\"1\">");
        out.push_str(&xml_escape(cover_url));
        out.push_str("</thumb>");
    }
    out.push_str("</media>");
    out
}

fn build_share_card_xml(card: &MomentPostShareCard) -> Result<ShareCardXmlParts> {
    validate_share_card(card)?;
    let mut parts = ShareCardXmlParts::default();
    match card {
        MomentPostShareCard::Link {
            title,
            description,
            url,
            thumb_url,
            source_name,
        } => {
            parts.content_style = 3;
            parts.source_nickname = source_name.clone();
            parts.title = title.clone();
            parts.description = description.clone();
            parts.content_url = url.clone();
            parts.media_xml = thumb_media_xml(thumb_url);
        }
        MomentPostShareCard::Article {
            title,
            digest,
            url,
            cover_url,
            source_username,
            source_name,
        } => {
            parts.content_style = 3;
            parts.source_username = source_username.clone();
            parts.source_nickname = source_name.clone();
            parts.title = title.clone();
            parts.description = digest.clone();
            parts.content_url = url.clone();
            parts.media_xml = thumb_media_xml(cover_url);
            if is_mp_article_url(url) {
                let mut rs = String::from(
                    "<mmreadershare><itemshowtype>0</itemshowtype><nativepage>0</nativepage>",
                );
                tag_if(&mut rs, "digest", digest);
                tag_if(&mut rs, "cover", cover_url);
                rs.push_str("<duration>0</duration><width>0</width><height>0</height><funcflag>0</funcflag>");
                tag_or_empty(&mut rs, "cover_pic_image_url", cover_url);
                rs.push_str("<cover_pic_image_local_path/><piccount>0</piccount><cover_pic_width>0</cover_pic_width><cover_pic_height>0</cover_pic_height><ispaysubscribe>0</ispaysubscribe></mmreadershare>");
                parts.content_extra_xml = rs;
            }
        }
        MomentPostShareCard::ChannelsVideo {
            object_id,
            object_nonce_id,
            nickname,
            username,
            avatar,
            desc,
            cover_url,
            media_url,
        } => {
            parts.content_style = 28;
            parts.title = desc.clone();
            let has_media = !cover_url.is_empty() || !media_url.is_empty();
            let mut ff = String::from("<finderFeed>");
            tag_if(&mut ff, "objectId", object_id);
            tag_if(&mut ff, "objectNonceId", object_nonce_id);
            ff.push_str("<feedType>4</feedType>");
            tag_if(&mut ff, "nickname", nickname);
            tag_if(&mut ff, "avatar", avatar);
            tag_if(&mut ff, "desc", desc);
            tag_if(&mut ff, "mediaCount", if has_media { "1" } else { "0" });
            tag_if(&mut ff, "username", username);
            if has_media {
                ff.push_str("<mediaList><media><mediaType>4</mediaType>");
                tag_if(&mut ff, "url", media_url);
                tag_if(&mut ff, "coverUrl", cover_url);
                ff.push_str("</media></mediaList>");
            } else {
                ff.push_str("<mediaList/>");
            }
            ff.push_str("</finderFeed>");
            parts.content_extra_xml = ff;
        }
        MomentPostShareCard::ChannelsLive {
            live_id,
            object_id,
            nonce_id,
            finder_username,
            nickname,
            head_url,
            desc,
            cover_url,
            as_invite,
        } => {
            parts.content_style = 34;
            parts.title = desc.clone();
            let tag = if *as_invite {
                "finderLiveInvite"
            } else {
                "finderLive"
            };
            let mut fl = format!("<{tag}>");
            tag_if(&mut fl, "finderLiveID", live_id);
            tag_if(&mut fl, "finderUsername", finder_username);
            tag_if(&mut fl, "finderObjectID", object_id);
            tag_if(&mut fl, "finderNonceID", nonce_id);
            tag_if(&mut fl, "coverUrl", cover_url);
            tag_if(&mut fl, "nickname", nickname);
            tag_if(&mut fl, "headUrl", head_url);
            tag_if(&mut fl, "desc", desc);
            if !cover_url.is_empty() {
                fl.push_str("<media>");
                tag_if(&mut fl, "coverUrl", cover_url);
                fl.push_str("</media>");
            }
            fl.push_str(&format!("</{tag}>"));
            parts.content_extra_xml = fl;
        }
        MomentPostShareCard::Music {
            title,
            singer,
            web_url,
            data_url,
            low_band_url,
            cover_url,
            app_id,
        } => {
            parts.content_style = 4;
            parts.title = title.clone();
            parts.description = singer.clone();
            parts.content_url = web_url.clone();
            parts.media_xml = audio_media_xml(title, singer, data_url, low_band_url, cover_url);
            let mut mi = String::from("<musicInfo>");
            tag_if(&mut mi, "title", title);
            tag_if(&mut mi, "singer", singer);
            tag_if(&mut mi, "webUrl", web_url);
            tag_if(&mut mi, "dataUrl", data_url);
            tag_if(&mut mi, "lowBandUrl", low_band_url);
            tag_if(&mut mi, "appId", app_id);
            tag_if(&mut mi, "nsCoverImg", cover_url);
            tag_if(&mut mi, "nsCoverImgHD", cover_url);
            mi.push_str("</musicInfo>");
            parts.timeline_extra_xml = mi;
        }
        MomentPostShareCard::MusicShare {
            title,
            singer,
            album,
            web_url,
            data_url,
            cover_url,
            mid,
            mv_object_id,
            mv_nonce_id,
            duration,
            app_id,
        } => {
            parts.content_style = 42;
            parts.title = title.clone();
            parts.description = singer.clone();
            parts.content_url = web_url.clone();
            parts.media_xml = audio_media_xml(title, singer, data_url, "", cover_url);
            let mut ms = String::from("<musicShareItem>");
            tag_if(&mut ms, "mvObjectId", mv_object_id);
            tag_if(&mut ms, "mvNonceId", mv_nonce_id);
            tag_if(&mut ms, "mvCoverUrl", cover_url);
            tag_if(&mut ms, "mvSingerName", singer);
            tag_if(&mut ms, "mvAlbumName", album);
            if *duration > 0 {
                ms.push_str(&format!("<musicDuration>{duration}</musicDuration>"));
            }
            tag_if(&mut ms, "mid", mid);
            tag_if(&mut ms, "appIdForSourceDisplay", app_id);
            ms.push_str("</musicShareItem>");
            parts.content_extra_xml = ms;
        }
        MomentPostShareCard::TingListen {
            listen_id,
            listen_item,
            item_type,
            title,
            url,
        } => {
            parts.content_style = 47;
            parts.title = title.clone();
            parts.content_url = url.clone();
            let mut tl = format!("<tingListenItem><type>{item_type}</type>");
            tag_if(&mut tl, "listenId", listen_id);
            tag_if(&mut tl, "listenItem", listen_item);
            tl.push_str("</tingListenItem>");
            parts.content_extra_xml = tl;
        }
        MomentPostShareCard::TingCategory {
            category_id,
            category_item,
            item_type,
            title,
            url,
        } => {
            parts.content_style = 48;
            parts.title = title.clone();
            parts.content_url = url.clone();
            let mut tc = format!("<tingCategoryItem><type>{item_type}</type>");
            tag_if(&mut tc, "categoryId", category_id);
            tag_if(&mut tc, "categoryItem", category_item);
            tc.push_str("</tingCategoryItem>");
            parts.content_extra_xml = tc;
        }
        MomentPostShareCard::MiniProgram {
            title,
            description,
            url,
            app_username,
            page_path,
            version,
            thumb_url,
        } => {
            parts.content_style = 30;
            parts.title = title.clone();
            parts.description = description.clone();
            parts.content_url = url.clone();
            parts.media_xml = thumb_media_xml(thumb_url);
            let mut wp = String::from("<weappInfo>");
            tag_if(&mut wp, "appUserName", app_username);
            tag_if(&mut wp, "pagePath", page_path);
            wp.push_str(&format!("<version>{version}</version>"));
            wp.push_str("</weappInfo>");
            parts.timeline_extra_xml = wp;
        }
        MomentPostShareCard::LiteApp {
            title,
            description,
            url,
            app_id,
            path,
            query,
            thumb_url,
        } => {
            parts.content_style = 41;
            parts.title = title.clone();
            parts.description = description.clone();
            parts.content_url = url.clone();
            parts.media_xml = thumb_media_xml(thumb_url);
            let mut la = String::from("<liteApp>");
            la.push_str("<appId>");
            la.push_str(&xml_escape(app_id));
            la.push_str("</appId><path>");
            la.push_str(&xml_escape(path));
            la.push_str("</path><query>");
            la.push_str(&xml_escape(query));
            la.push_str("</query>");
            tag_if(&mut la, "thumburl", thumb_url);
            la.push_str("</liteApp>");
            parts.timeline_extra_xml = la;
        }
    }
    Ok(parts)
}

#[derive(Default)]
struct ShareCardXmlParts {
    content_style: u32,
    content_sub_style: u32,
    source_username: String,
    source_nickname: String,
    title: String,
    description: String,
    content_url: String,
    media_xml: String,
    content_extra_xml: String,
    timeline_extra_xml: String,
}

fn build_post_xml(username: &str, intent: &MomentPostIntent) -> Result<String> {
    if let MomentPostPayload::ShareCard { content, card } = &intent.payload {
        if !content.trim().is_empty() {
            validate_content(content)?;
        }
        let parts = build_share_card_xml(card)?;
        let location_element = intent
            .location
            .as_ref()
            .map(location_xml)
            .transpose()?
            .unwrap_or_default();
        let mut xml = String::with_capacity(512 + content.len() + location_element.len());
        xml.push_str("<TimelineObject><id>0</id>");
        xml.push_str("<username>");
        xml.push_str(&xml_escape(username));
        xml.push_str("</username><createTime>");
        xml.push_str(&intent.created_at.to_string());
        xml.push_str("</createTime><contentDesc>");
        xml.push_str(&xml_escape(content));
        xml.push_str("</contentDesc><contentDescShowType>0</contentDescShowType><contentDescScene>0</contentDescScene><private>");
        xml.push_str(&intent.visibility.wire_private().to_string());
        xml.push_str("</private>");
        tag_or_empty(&mut xml, "sourceUserName", &parts.source_username);
        tag_or_empty(&mut xml, "sourceNickName", &parts.source_nickname);
        xml.push_str("<publicPhotoAccountUserName/><publicPhotoAccountNickName/>");
        xml.push_str("<sightFolded>0</sightFolded><showFlag>0</showFlag>");
        xml.push_str(&location_element);
        xml.push_str("<ContentObject><contentStyle>");
        xml.push_str(&parts.content_style.to_string());
        xml.push_str("</contentStyle>");
        if parts.content_sub_style != 0 {
            xml.push_str("<contentSubStyle>");
            xml.push_str(&parts.content_sub_style.to_string());
            xml.push_str("</contentSubStyle>");
        }
        tag_or_empty(&mut xml, "title", &parts.title);
        tag_or_empty(&mut xml, "description", &parts.description);
        tag_if(&mut xml, "contentUrl", &parts.content_url);
        if parts.media_xml.is_empty() {
            xml.push_str("<mediaList/>");
        } else {
            xml.push_str("<mediaList>");
            xml.push_str(&parts.media_xml);
            xml.push_str("</mediaList>");
        }
        xml.push_str(&parts.content_extra_xml);
        xml.push_str("</ContentObject>");
        xml.push_str(&parts.timeline_extra_xml);
        xml.push_str("</TimelineObject>");
        return Ok(xml);
    }

    let (content_desc, content_style, media_xml, experiments_xml) = match &intent.payload {
        MomentPostPayload::PlainText { content } => {
            validate_content(content)?;
            (xml_escape(content), 2u32, String::new(), String::new())
        }
        MomentPostPayload::SingleImage { image } => {
            validate_locator(&image.url)?;
            validate_locator(&image.thumb_url)?;
            validate_dimensions(image.width, image.height, image.total_size)?;
            (String::new(), 1, image_media_xml(image), String::new())
        }
        MomentPostPayload::SingleImageText { content, image } => {
            validate_content(content)?;
            validate_locator(&image.url)?;
            validate_locator(&image.thumb_url)?;
            validate_dimensions(image.width, image.height, image.total_size)?;
            (
                xml_escape(content),
                1,
                image_media_xml(image),
                String::new(),
            )
        }
        MomentPostPayload::Images { images } => {
            let media = images_media_xml(images)?;
            (String::new(), 1, media, String::new())
        }
        MomentPostPayload::ImagesText { content, images } => {
            validate_content(content)?;
            let media = images_media_xml(images)?;
            (xml_escape(content), 1, media, String::new())
        }
        MomentPostPayload::SingleVideo { video, multi_spec } => {
            let (media, exp) = video_media_and_experiments_xml(video, multi_spec.as_ref())?;
            (String::new(), 15, media, exp)
        }
        MomentPostPayload::SingleVideoText {
            content,
            video,
            multi_spec,
        } => {
            validate_content(content)?;
            let (media, exp) = video_media_and_experiments_xml(video, multi_spec.as_ref())?;
            (xml_escape(content), 15, media, exp)
        }
        MomentPostPayload::ShareCard { .. } => unreachable!(),
    };

    let location_element = intent
        .location
        .as_ref()
        .map(location_xml)
        .transpose()?
        .unwrap_or_default();

    let mut xml = String::with_capacity(
        512 + content_desc.len() + location_element.len() + media_xml.len() + experiments_xml.len(),
    );
    xml.push_str("<TimelineObject>");
    xml.push_str("<id>0</id>");
    xml.push_str("<username>");
    xml.push_str(&xml_escape(username));
    xml.push_str("</username>");
    xml.push_str("<createTime>");
    xml.push_str(&intent.created_at.to_string());
    xml.push_str("</createTime>");
    xml.push_str("<contentDesc>");
    xml.push_str(&content_desc);
    xml.push_str("</contentDesc>");
    xml.push_str("<contentDescShowType>0</contentDescShowType>");
    xml.push_str("<contentDescScene>0</contentDescScene>");
    xml.push_str("<private>");
    xml.push_str(&intent.visibility.wire_private().to_string());
    xml.push_str("</private>");
    xml.push_str("<sourceUserName/><sourceNickName/><publicPhotoAccountUserName/><publicPhotoAccountNickName/>");
    xml.push_str("<sightFolded>0</sightFolded><showFlag>0</showFlag>");
    xml.push_str(&location_element);
    xml.push_str("<ContentObject>");
    xml.push_str("<contentStyle>");
    xml.push_str(&content_style.to_string());
    xml.push_str("</contentStyle>");
    xml.push_str("<title/><description/>");
    if media_xml.is_empty() {
        xml.push_str("<mediaList/>");
    } else {
        xml.push_str("<mediaList>");
        xml.push_str(&media_xml);
        xml.push_str("</mediaList>");
    }
    xml.push_str(&experiments_xml);
    xml.push_str("</ContentObject></TimelineObject>");
    Ok(xml)
}

fn image_media_xml(image: &MomentUploadedImage) -> String {
    format!(
        "<media><id>0</id><type>2</type><title/><description/><private>0</private><userData/><subType>0</subType><videoSize width=\"{w}\" height=\"{h}\"/><url type=\"1\">{url}</url><thumb type=\"1\">{thumb}</thumb><size width=\"{w}\" height=\"{h}\" totalSize=\"{size}\"/></media>",
        w = image.width,
        h = image.height,
        url = xml_escape(&image.url),
        thumb = xml_escape(&image.thumb_url),
        size = image.total_size,
    )
}

fn images_media_xml(images: &[MomentUploadedImage]) -> Result<String> {
    ensure!(
        !images.is_empty() && images.len() <= MAX_MOMENT_POST_IMAGES,
        "Invalid Moments image count"
    );
    let mut out = String::with_capacity(images.len() * 256);
    for image in images {
        validate_locator(&image.url)?;
        validate_locator(&image.thumb_url)?;
        validate_dimensions(image.width, image.height, image.total_size)?;
        out.push_str(&image_media_xml(image));
    }
    Ok(out)
}

fn video_media_and_experiments_xml(
    video: &MomentUploadedVideo,
    multi_spec: Option<&MomentVideoMultiSpec>,
) -> Result<(String, String)> {
    validate_locator(&video.url)?;
    validate_locator(&video.thumb_url)?;
    validate_dimensions(video.width, video.height, video.total_size)?;
    ensure!(
        video.md5.len() == 32 && video.md5.bytes().all(|b| b.is_ascii_hexdigit()),
        "Invalid Moments video MD5"
    );
    let media = format!(
        "<media><id>0</id><type>6</type><title/><description/><private>0</private><userData/><subType>0</subType><videoSize width=\"{w}\" height=\"{h}\"/><url type=\"1\" md5=\"{md5}\">{url}</url><thumb type=\"1\">{thumb}</thumb><size width=\"{w}\" height=\"{h}\" totalSize=\"{size}\"/><videoDuration>{dur}</videoDuration></media>",
        w = video.width,
        h = video.height,
        md5 = xml_escape(&video.md5),
        url = xml_escape(&video.url),
        thumb = xml_escape(&video.thumb_url),
        size = video.total_size,
        dur = video.duration_seconds,
    );
    let experiments = if let Some(spec) = multi_spec {
        ensure!(
            spec.quality_level > 0
                && !spec.raw_multi_spec.is_empty()
                && spec.raw_multi_spec.len() <= MAX_MULTI_SPEC_BYTES,
            "Invalid Moments video multi-spec config"
        );
        let encoded_spec = standard_base64(spec.raw_multi_spec.as_bytes());
        format!(
            "<snsExperiments><experiment><id>clicfg_sns_video_improve_quality_multi</id><value>{q}</value></experiment><experiment><id>clicfg_sns_video_multi_spec</id><value>{spec}</value></experiment></snsExperiments>",
            q = spec.quality_level,
            spec = encoded_spec,
        )
    } else {
        String::new()
    };
    Ok((media, experiments))
}
