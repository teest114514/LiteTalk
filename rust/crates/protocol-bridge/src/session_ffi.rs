//! C boundary for a provisioned, in-process account owner. The application
//! supplies a trusted build-time profile and calls every blocking method on a
//! worker queue. No credential bytes cross this interface.

use crate::{
    checked_bytes,
    foreground_push::{Foreground, NetworkPath, PushError, WakeCallback},
    native_session::{
        ConnectionStep, NativeConnector, NativePairing, NativeSession, PairingCompletion,
        PairingObservation, PairingRenewal, RecallIntent, SessionError,
    },
    native_transport::{
        ApprovedTcp, ChannelsCoverHttp, DEEPSEEK_SUMMARY_HOST, DEEPSEEK_SUMMARY_URL,
    },
    session_vault::{Remembered, VaultError},
    text_send::{MusicCardFields, PersistedText, QuoteOriginal, ShareFields, TextOutcome},
};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    ffi::c_void,
    net::{Ipv4Addr, SocketAddr},
    os::fd::BorrowedFd,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex, OnceLock,
    },
    time::Duration,
};
use wechat_protocol::{AccountState, DeviceProfile, LoginStatus, NativeOptions};

const MAX_PROFILE: usize = 16 * 1024;
const MAX_REQUEST: usize = 64 * 1024;
// Larger input is permitted only for the typed forward command. Inspect the tag
// before allocating per-action fields. Existing actions retain their original caps.
const MAX_FORWARD_REQUEST: usize = 3 * 1024 * 1024;
fn decode_control(bytes: &[u8]) -> Option<Request> {
    if bytes.len() > MAX_FORWARD_REQUEST {
        return None;
    }
    if bytes.len() > MAX_REQUEST {
        #[derive(serde::Deserialize)]
        struct Tag<'a> {
            action: &'a str,
        }
        match serde_json::from_slice::<Tag>(bytes).ok()?.action {
            "send_combined_forward" => (),
            "send_saved_rich_forward" if bytes.len() <= 768 * 1024 => (),
            "send_forward_text" if bytes.len() <= 400 * 1024 => (),
            "send_saved_record_forward" if bytes.len() <= 1024 * 1024 => (),
            "contact_changes" if bytes.len() <= MAX_CONTACT_REQUEST => (),
            "sync_openim_contacts" if bytes.len() <= 896 * 1024 => (),
            "miniprogram_launch" if bytes.len() <= 4 * 1024 * 1024 => (),
            "miniprogram_bridge" if bytes.len() <= 512 * 1024 => (),
            "mobile_feature" if bytes.len() <= 3 * 1024 * 1024 => (),
            _ => return None,
        }
    }
    let request = serde_json::from_slice(bytes).ok()?;
    if let Request::SendSavedRichForward { draft, .. } = &request {
        if !draft.single_rich() {
            return None;
        }
    }
    if let Request::SendSavedRecordForward { draft, .. } = &request {
        if !draft.single_record() {
            return None;
        }
    }
    Some(request)
}

const MAX_CONTACT_REQUEST: usize = 112 * 1024;
const MAX_REPLY: usize = 16 * 1024 * 1024;
// A Mini Program code package now carries the concatenated runtime bundles
// as well as every per-page chunk. 美团外卖 v1076, for example, has a 59 MB
// `app-service.js` and a 27 MB view script; their base64 asset replies exceed
// the ordinary 16 MiB control-message bound. Keep that bound for every other
// action and admit only this narrow, read-only asset reply up to 96 MiB.
const MAX_MINIPROGRAM_ASSET_REPLY: usize = 96 * 1024 * 1024;

#[derive(Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Provisioning {
    account: String,
    label: String,
    short_host: String,
    long_host: String,
    device: DeviceProfile,
    endpoints: Vec<Endpoint>,
    #[serde(default)]
    call_relay_endpoints: Vec<SocketAddr>,
    #[serde(default)]
    channels_cover_hosts: Vec<String>,
    #[serde(default)]
    keyword_webhook_urls: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    keyword_webhook_approval: Option<String>,
    #[serde(default)]
    summary_model_urls: Vec<String>,
}

#[derive(Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
struct Endpoint {
    host: String,
    address: SocketAddr,
}

// These hosts are already accepted by the upstream Channels path. Cover
// reads use a separate image-only client and never inherit playback headers.
const DIRECT_CHANNELS_COVER_HOSTS: &[&str] = &["finder.video.qq.com", "wxapp.tc.qq.com"];
// The upstream sticker parser permits only its numeric /stodownload path.
const DIRECT_STICKER_DOWNLOAD_HOST: &str = "vweixinf.tc.qq.com";
const DIRECT_SHORT_HOST: &str = "short.weixin.qq.com";
const DIRECT_LONG_HOST: &str = "long.weixin.qq.com";
// Reserved for an in-memory QR attempt, never for an installed account.
const DIRECT_DISCOVERY_ACCOUNT: &str = "xiaomei-pending-7c0c1fb91aa54440";

fn direct_hosts() -> Vec<(&'static str, u16)> {
    let mut names = vec![(DIRECT_SHORT_HOST, 80), (DIRECT_LONG_HOST, 80)];
    names.extend(
        wechat_ext_compat::media_ext::AVATAR_HOSTS
            .iter()
            .chain(wechat_protocol::media::STICKER_HOSTS)
            .chain(wechat_protocol::media::TP_MEDIA_HOSTS)
            .chain(["finder.video.qq.com", DIRECT_STICKER_DOWNLOAD_HOST].iter())
            .map(|host| (*host, 443)),
    );
    names
}

fn direct_account(value: &str) -> bool {
    (1..=128).contains(&value.len())
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"_.-".contains(&c))
}

fn direct_ip(host: &str, addr: SocketAddr, port: u16) -> bool {
    if port == 80 && matches!(host, DIRECT_SHORT_HOST | DIRECT_LONG_HOST) {
        // User-requested direct login routes may traverse private networks
        // or VPN Fake-IP DNS; the protocol authenticates the actual service.
        return crate::native_transport::usable_login_address(addr, port);
    }
    crate::native_transport::valid_public_pin(host, addr, port)
}

fn choose_direct_pin(host: &str, port: u16, answers: Vec<SocketAddr>) -> Option<SocketAddr> {
    if !(1..=32).contains(&answers.len()) || answers.iter().any(|a| !direct_ip(host, *a, port)) {
        return None;
    }
    // The OS sorts bootstrap addresses for its current network. Trust that
    // order after socket validation, without classifying login addresses as public.
    // Keep the existing selection policy for other services and media.
    if port == 80 && matches!(host, DIRECT_SHORT_HOST | DIRECT_LONG_HOST) {
        return answers.first().copied();
    }
    answers
        .iter()
        .copied()
        .find(SocketAddr::is_ipv4)
        .or_else(|| answers.first().copied())
}

const DIRECT_DEVICE_TYPE: &str = "UnifiedPCLinux x86_64";

fn direct_profile(account: &str, endpoints: Vec<Endpoint>) -> Option<Provisioning> {
    let options = NativeOptions::default();
    Some(Provisioning {
        account: account.into(),
        label: "XiaoeMei".into(),
        short_host: options.short_host,
        long_host: options.long_host,
        device: DeviceProfile::generate(DIRECT_DEVICE_TYPE.into()).ok()?,
        endpoints,
        call_relay_endpoints: vec![],
        channels_cover_hosts: vec![],
        keyword_webhook_urls: vec![],
        keyword_webhook_approval: None,
        summary_model_urls: vec![],
    })
    .filter(valid_direct_profile)
}

fn valid_direct_profile(profile: &Provisioning) -> bool {
    let hosts = direct_hosts();
    let options = NativeOptions::default();
    let deepseek = profile.summary_model_urls.as_slice() == [DEEPSEEK_SUMMARY_URL];
    let webhook = match (
        profile.keyword_webhook_urls.as_slice(),
        profile.keyword_webhook_approval.as_deref(),
    ) {
        ([], None) => None,
        ([url], Some(approval))
            if approval.len() == 32
                && approval
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)) =>
        {
            let Some(host) = direct_webhook_host(url) else {
                return false;
            };
            Some(host)
        }
        _ => return false,
    };
    direct_account(&profile.account)
        && profile.label == "XiaoeMei"
        && profile.short_host == options.short_host
        && profile.long_host == options.long_host
        && profile.device.device_type == DIRECT_DEVICE_TYPE
        && profile.device.validate().is_ok()
        && profile.call_relay_endpoints.is_empty()
        && profile.channels_cover_hosts.is_empty()
        && (profile.summary_model_urls.is_empty() || deepseek)
        && deepseek
            == profile
                .endpoints
                .iter()
                .any(|item| item.host == DEEPSEEK_SUMMARY_HOST)
        && webhook.as_ref().is_none_or(|host| {
            profile
                .endpoints
                .iter()
                .any(|item| &item.host == host && item.address.port() == 443)
        })
        && profile.endpoints.len()
            <= hosts.len() + usize::from(deepseek) + usize::from(webhook.is_some())
        && [profile.short_host.as_str(), profile.long_host.as_str()]
            .iter()
            .all(|name| {
                profile
                    .endpoints
                    .iter()
                    .any(|item| item.host == *name && item.address.port() == 80)
            })
        && profile.endpoints.iter().enumerate().all(|(index, item)| {
            (hosts.contains(&(item.host.as_str(), item.address.port()))
                || (deepseek && item.host == DEEPSEEK_SUMMARY_HOST && item.address.port() == 443)
                || (Some(&item.host) == webhook.as_ref() && item.address.port() == 443))
                && direct_ip(&item.host, item.address, item.address.port())
                && !profile.endpoints[..index].iter().any(|other| {
                    other.host == item.host && other.address.port() == item.address.port()
                })
        })
}

fn decode_direct(bytes: &[u8]) -> Option<Provisioning> {
    serde_json::from_slice(bytes)
        .ok()
        .filter(valid_direct_profile)
}

fn discovered_profile(seed: &[u8], accepted: &AccountState) -> Option<Vec<u8>> {
    let mut profile = decode_direct(seed)?;
    if profile.account != DIRECT_DISCOVERY_ACCOUNT
        || !direct_account(&accepted.own_username)
        || accepted
            .own_username
            .eq_ignore_ascii_case(DIRECT_DISCOVERY_ACCOUNT)
        || profile.device.device_id != accepted.device.device_id
        || profile.device.device_type != accepted.device.device_type
        || profile.device.client_version != accepted.device.client_version
    {
        return None;
    }
    profile.account.clone_from(&accepted.own_username);
    valid_direct_profile(&profile)
        .then(|| serde_json::to_vec(&profile).ok())
        .flatten()
}

fn direct_bootstrap_transport(profile: &Provisioning) -> Option<ApprovedTcp> {
    ApprovedTcp::new(
        profile
            .endpoints
            .iter()
            .filter(|pin| {
                pin.address.port() == 80
                    && matches!(pin.host.as_str(), DIRECT_SHORT_HOST | DIRECT_LONG_HOST)
            })
            .map(|pin| (pin.host.clone(), pin.address)),
    )
    .ok()
}

async fn probe_pinned_route(tcp: &ApprovedTcp, host: &str, port: u16) -> bool {
    use wechat_protocol::transport::StreamTransport;
    // Success means the TCP handshake succeeded, nothing about the service.
    // Drop the stream immediately, without constructing a protocol request.
    tcp.connect(host, port, Duration::from_secs(3))
        .await
        .is_ok()
}

fn direct_routes_match(vault: &Provisioning, current: &Provisioning) -> bool {
    vault.account == current.account
        && vault.label == current.label
        && vault.short_host == current.short_host
        && vault.long_host == current.long_host
        && vault.device.device_id == current.device.device_id
        && vault.device.device_type == current.device.device_type
        && vault.device.client_version == current.device.client_version
}

fn replace_direct_pins(
    mut existing: Provisioning,
    endpoints: Vec<Endpoint>,
) -> Option<Provisioning> {
    let hosts = direct_hosts();
    if endpoints
        .iter()
        .any(|pin| !hosts.contains(&(pin.host.as_str(), pin.address.port())))
    {
        return None;
    }
    let old = std::mem::replace(&mut existing.endpoints, endpoints);
    // Both login hosts must resolve again. Missing optional media hosts do
    // not erase a previous reviewed public pin during a transient failure.
    // External routes are not resolved or changed by this WeChat refresh.
    for pin in old.into_iter().filter(|pin| pin.address.port() == 443) {
        if !existing
            .endpoints
            .iter()
            .any(|candidate| candidate.host == pin.host)
        {
            existing.endpoints.push(pin);
        }
    }
    existing.endpoints.sort_by(|a, b| a.host.cmp(&b.host));
    Some(existing).filter(valid_direct_profile)
}

#[cfg(test)]
fn set_direct_deepseek(
    mut profile: Provisioning,
    address: Option<SocketAddr>,
) -> Option<Provisioning> {
    if !valid_direct_profile(&profile) {
        return None;
    }
    profile.summary_model_urls.clear();
    profile
        .endpoints
        .retain(|item| item.host != DEEPSEEK_SUMMARY_HOST);
    if let Some(address) = address {
        profile.endpoints.push(Endpoint {
            host: DEEPSEEK_SUMMARY_HOST.into(),
            address,
        });
        profile.summary_model_urls.push(DEEPSEEK_SUMMARY_URL.into());
    }
    profile.endpoints.sort_by(|a, b| a.host.cmp(&b.host));
    Some(profile).filter(valid_direct_profile)
}

fn direct_webhook_host(raw: &str) -> Option<String> {
    if raw.len() > 512 || !raw.is_ascii() || !raw.starts_with("https://") {
        return None;
    }
    let url = wechat_protocol::media::validate_link_thumbnail_url(raw).ok()?;
    let host = url.domain()?;
    if url.as_str() != raw
        || url.query().is_some()
        || url.path() == "/"
        || !host.contains('.')
        || host == DEEPSEEK_SUMMARY_HOST
        || ["qq.com", "wechat.com", "localhost", "local", "internal"]
            .iter()
            .any(|suffix| {
                host == *suffix
                    || host
                        .strip_suffix(*suffix)
                        .is_some_and(|prefix| prefix.ends_with('.'))
            })
        || direct_hosts().iter().any(|(name, _)| *name == host)
        || !host.split('.').all(|part| {
            !part.is_empty()
                && part.len() <= 63
                && !part.starts_with('-')
                && !part.ends_with('-')
                && part
                    .bytes()
                    .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
        })
    {
        return None;
    }
    Some(host.into())
}

#[cfg(test)]
fn set_direct_webhook(
    mut profile: Provisioning,
    target: Option<(&str, SocketAddr)>,
) -> Option<Provisioning> {
    if !valid_direct_profile(&profile) {
        return None;
    }
    if let Some(previous) = profile
        .keyword_webhook_urls
        .first()
        .and_then(|url| direct_webhook_host(url))
    {
        profile.endpoints.retain(|item| item.host != previous);
    }
    profile.keyword_webhook_urls.clear();
    profile.keyword_webhook_approval = None;
    if let Some((url, address)) = target {
        let host = direct_webhook_host(url)?;
        if !direct_ip(&host, address, 443) {
            return None;
        }
        let nonce: [u8; 16] = wechat_protocol::crypto::random().ok()?;
        profile.keyword_webhook_approval =
            Some(nonce.iter().map(|byte| format!("{byte:02x}")).collect());
        profile.keyword_webhook_urls.push(url.into());
        profile.endpoints.push(Endpoint { host, address });
    }
    profile.endpoints.sort_by(|a, b| a.host.cmp(&b.host));
    Some(profile).filter(valid_direct_profile)
}

async fn resolve_direct_pin(host: &str, port: u16) -> Option<SocketAddr> {
    let addresses = tokio::time::timeout(
        Duration::from_secs(4),
        tokio::net::lookup_host((host, port)),
    )
    .await
    .ok()?
    .ok()?
    .take(33)
    .collect();
    choose_direct_pin(host, port, addresses)
}

async fn resolve_direct_endpoints() -> Vec<Endpoint> {
    let mut queries = tokio::task::JoinSet::new();
    for (host, port) in direct_hosts() {
        queries.spawn(async move {
            let address = resolve_direct_pin(host, port).await?;
            Some(Endpoint {
                host: host.into(),
                address,
            })
        });
    }
    let mut endpoints = Vec::new();
    while let Some(result) = queries.join_next().await {
        if let Ok(Some(endpoint)) = result {
            endpoints.push(endpoint);
        }
    }
    endpoints.sort_by(|a, b| a.host.cmp(&b.host));
    endpoints
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct QuoteInput {
    thread: String,
    server_id: String,
    body: String,
    sent_at: u32,
    outgoing: bool,
    group_sender: Option<String>,
    #[serde(default)]
    message_type: Option<u32>,
    #[serde(default)]
    partial_text: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PictureInput {
    operation: String,
    account: String,
    recipient: String,
    confirmed_recipient: String,
    client_id: u32,
    created_at: u32,
    #[serde(default)]
    image_group_id: Option<String>,
    #[serde(default)]
    image_group_count: Option<u32>,
    #[serde(default)]
    quote_server_id: Option<String>,
    #[serde(default)]
    quote_created_at: Option<u32>,
    #[serde(default)]
    quote_body: Option<String>,
    #[serde(default)]
    quote_partial_text: Option<String>,
}

fn resolve_media_quote(
    server_id: Option<&str>,
    created_at: Option<u32>,
    quote_body: Option<&str>,
    quote_partial_text: Option<&str>,
) -> Option<wechat_protocol::media_send::MediaQuote> {
    let raw_id = server_id?.trim();
    let parsed_id = raw_id.parse::<u64>().ok()?;
    let ts = created_at?;
    let mut mq = wechat_protocol::media_send::MediaQuote::new(parsed_id, ts).ok()?;
    if let (Some(full), Some(selected)) = (quote_body, quote_partial_text) {
        if !selected.is_empty() {
            let partial = crate::text_send::build_partial_quote(full, selected)?;
            mq = mq.with_partial_text(partial).ok()?;
        }
    }
    Some(mq)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OriginalPictureInput {
    picture: PictureInput,
    byte_count: u64,
    sha256: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FileSubmissionInput {
    operation: String,
    account: String,
    recipient: String,
    confirmed_recipient: String,
    client_id: u32,
    created_at: u32,
    name: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DiskFileSubmissionInput {
    operation: String,
    account: String,
    recipient: String,
    confirmed_recipient: String,
    client_id: u32,
    created_at: u32,
    name: String,
    byte_count: u64,
    sha256: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FileLookupInput {
    thread: String,
    server_id: String,
    packet: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OriginalPictureDownloadInput {
    thread: String,
    server_id: String,
    packet: String,
    #[serde(default)]
    transcoded: bool,
    #[serde(default)]
    forward_standard: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OriginalPictureLookup {
    account: String,
    image: FileLookupInput,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum PrefetchKind {
    Thumbnail,
    Standard,
    Original,
    VideoPoster,
    Voice,
    Sticker,
    StickerLength,
    StickerThumbnail,
    StickerRecovery,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PrefetchLookup {
    account: String,
    media: FileLookupInput,
    kind: PrefetchKind,
    limit: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BudgetedRead {
    media: FileLookupInput,
    reservation: Option<u64>,
    #[serde(default)]
    preview: bool,
    #[serde(default)]
    recover_length: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct VoiceRead {
    media: FileLookupInput,
    reservation: Option<u64>,
    #[serde(default)]
    encoded: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PictureRead {
    media: FileLookupInput,
    variant: crate::pictures::Variant,
    reservation: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChannelsLookupInput {
    thread: String,
    server_id: String,
    packet: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct VideoLookupInput {
    thread: String,
    server_id: String,
    copy: crate::videos::CopyKind,
    packet: String,
    standard_cap: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct MiniProgramAttrBatchItem {
    #[serde(default)]
    app_id: Option<String>,
    #[serde(default)]
    username: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct VideoSubmissionInput {
    operation: String,
    account: String,
    recipient: String,
    confirmed_recipient: String,
    client_id: u32,
    created_at: u32,
    seconds: u32,
    #[serde(default)]
    image_group_id: Option<String>,
    #[serde(default)]
    image_group_count: Option<u32>,
    #[serde(default)]
    quote_server_id: Option<String>,
    #[serde(default)]
    quote_created_at: Option<u32>,
    #[serde(default)]
    quote_body: Option<String>,
    #[serde(default)]
    quote_partial_text: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OriginalVideoSubmissionInput {
    video: VideoSubmissionInput,
    name: String,
    byte_count: u64,
    sha256: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LanPairingInput {
    local: Ipv4Addr,
    scanner: Ipv4Addr,
}

// Keep the operation policy immutable across resume -> device -> QR.
// An iOS profile supplies the actual device identity, never the UI.
#[derive(Clone, Copy, Default, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "kebab-case")]
enum LoginStrategy {
    #[default]
    Auto,
    SavedDevice,
    Qr,
}

#[derive(Clone, Deserialize, PartialEq, Eq)]
#[serde(default, deny_unknown_fields)]
struct LoginOptions {
    strategy: LoginStrategy,
    allow_qr: bool,
    timeout_seconds: u16,
    computer_name: Option<String>,
}

impl Default for LoginOptions {
    fn default() -> Self {
        Self {
            strategy: LoginStrategy::Auto,
            allow_qr: true,
            timeout_seconds: 300,
            computer_name: None,
        }
    }
}

impl LoginOptions {
    fn permits(&self, action: &Request) -> bool {
        (10..=900).contains(&self.timeout_seconds)
            && self.computer_name.as_ref().is_none_or(|name| {
                !name.trim().is_empty() && name.len() <= 100 && !name.chars().any(char::is_control)
            })
            && match action {
                Request::Resume { .. } => self.strategy == LoginStrategy::Auto,
                Request::BeginSavedDevice { .. } => self.strategy != LoginStrategy::Qr,
                Request::Begin { qr_refreshes, .. } => {
                    self.allow_qr && self.strategy != LoginStrategy::SavedDevice && *qr_refreshes <= 3
                }
                _ => false,
            }
    }
}

fn default_qr_refreshes() -> u8 {
    3
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    CloudFavoriteCatalog {
        generation: u64,
        account: String,
        request: crate::native_session::FavoriteCatalogRequest,
    },
    CloudFavoriteDetail {
        generation: u64,
        account: String,
        id: u32,
        verify_favorite_save: Option<String>,
    },
    CloudFavoriteTagIndex {
        generation: u64,
        account: String,
        targets: Vec<crate::native_session::CloudFavoriteTagIndexTarget>,
    },
    CloudFavoriteWrite {
        generation: u64,
        account: String,
        command: crate::native_session::CloudFavoriteWrite,
    },
    CloudFavoritesPage {
        generation: u64,
        account: String,
        cursor: String,
        #[serde(default)]
        include_quota: bool,
    },
    MomentsFeed {
        generation: u64,
        mode: String,
    },
    MomentsUserPage {
        generation: u64,
        username: String,
        #[serde(default, rename = "maxId")]
        max_id: u64,
        #[serde(default)]
        md5: String,
    },
    MomentNoticesRead {
        generation: u64,
        account: String,
        through: u32,
    },
    MomentsSync {
        generation: u64,
        #[serde(default)]
        key: String,
    },
    MomentsDetail {
        generation: u64,
        post: String,
    },
    MomentRawXml {
        generation: u64,
        post: String,
    },
    MediaGroupInfo {
        generation: u64,
        packets: Vec<String>,
    },
    MomentsRecord {
        generation: u64,
        id: String,
        record: Option<String>,
    },
    MomentsSubmit {
        generation: u64,
        intent: crate::moments::Intent,
    },
    MomentsPublish {
        generation: u64,
        intent: Box<crate::moments::PublishIntent>,
    },
    MomentsForget {
        generation: u64,
        id: String,
    },
    DirectoryTools {
        generation: u64,
        account: String,
        peer: String,
    },
    EditDirectory {
        generation: u64,
        intent: crate::native_session::directory_actions::Intent,
    },
    ContactLabels {
        generation: u64,
    },
    #[serde(rename = "web_a8key")]
    WebA8Key {
        generation: u64,
        url: String,
        #[serde(default)]
        scene: u32,
        #[serde(default)]
        reason: u32,
        #[serde(default)]
        friend_username: Option<String>,
        #[serde(default)]
        referer: Option<String>,
        #[serde(default)]
        cookie_base64: Option<String>,
        #[serde(default)]
        platform: Option<String>,
        #[serde(default)]
        language: Option<String>,
    },
    #[serde(rename = "miniprogram_launch")]
    MiniProgramLaunch {
        generation: u64,
        launch: wechat_ext_miniprogram::MiniProgramLaunchContext,
        #[serde(default)]
        cache_dir: Option<String>,
        #[serde(default)]
        launch_id: Option<String>,
    },
    #[serde(rename = "miniprogram_launch_progress")]
    MiniProgramLaunchProgress {
        generation: u64,
        launch_id: String,
    },
    #[serde(rename = "miniprogram_asset")]
    MiniProgramAsset {
        generation: u64,
        session_id: String,
        path: String,
    },
    #[serde(rename = "miniprogram_bridge")]
    MiniProgramBridge {
        generation: u64,
        session_id: String,
        method: String,
        #[serde(default)]
        params: serde_json::Value,
    },
    #[serde(rename = "miniprogram_usage_list")]
    MiniProgramUsageList {
        generation: u64,
        #[serde(default)]
        history_count: Option<u32>,
        #[serde(default)]
        cache_dir: Option<String>,
    },
    #[serde(rename = "miniprogram_attr_lookup")]
    MiniProgramAttrLookup {
        generation: u64,
        #[serde(default)]
        app_id: Option<String>,
        #[serde(default)]
        username: Option<String>,
        #[serde(default)]
        cache_dir: Option<String>,
    },
    #[serde(rename = "miniprogram_attr_batch")]
    MiniProgramAttrBatch {
        generation: u64,
        #[serde(default)]
        items: Vec<MiniProgramAttrBatchItem>,
        #[serde(default)]
        cache_dir: Option<String>,
    },
    #[serde(rename = "miniprogram_search")]
    MiniProgramSearch {
        generation: u64,
        query: String,
        #[serde(default)]
        offset: u32,
        #[serde(default)]
        search_id: String,
        #[serde(default)]
        session_id: String,
        #[serde(default)]
        cache_dir: Option<String>,
    },
    SendPat {
        generation: u64,
        chat_username: String,
        patted_username: String,
    },
    SendGroupNote {
        generation: u64,
        chat_username: String,
        title: String,
        entries: Vec<(String, String, String)>,
        format: Option<String>,
        extra: Option<String>,
        note_id: Option<String>,
        author: Option<String>,
    },
    SendSavedRichForward {
        generation: u64,
        draft: crate::combine_send::Draft,
    },
    SendForwardText {
        generation: u64,
        draft: crate::combine_send::ForwardText,
    },
    SendSavedRecordForward {
        generation: u64,
        draft: crate::combine_send::Draft,
    },
    SendSavedCardForward {
        generation: u64,
        draft: crate::combine_send::Draft,
    },
    SendCombinedForward {
        generation: u64,
        draft: crate::combine_send::Draft,
    },
    SendContactCard {
        generation: u64,
        recipient: String,
        contact_username: String,
        nickname_hint: Option<crate::native_session::ContactCardNicknameHint>,
        client_id: u32,
        created_at: u32,
    },
    PrepareCardFriend {
        generation: u64,
        peer: String,
        message_id: String,
        packet: String,
    },
    RedPacket {
        generation: u64,
        account: String,
        peer: String,
        message_id: String,
        packet: String,
        payment_key: String,
        command: crate::native_session::RedPacketCommand,
    },
    TransferQuery {
        generation: u64,
        peer: String,
        message_id: String,
        packet: String,
        signing_key: Option<String>,
    },
    TransferAction {
        generation: u64,
        peer: String,
        message_id: String,
        packet: String,
        op: String,
        signing_key: Option<String>,
    },
    LoadForwardedMedia {
        generation: u64,
        peer: String,
        message_id: String,
        packet: String,
        item_path: String,
        thumbnail: bool,
    },
    LoadForwardedAvatar {
        generation: u64,
        url: String,
    },
    Begin {
        login_options: Option<LoginOptions>,
        login_remaining_ms: Option<u32>,
        lan: Option<LanPairingInput>,
        #[serde(default = "default_qr_refreshes")]
        qr_refreshes: u8,
        #[serde(default)]
        reuse_saved: bool,
    },
    BeginSavedDevice {
        login_options: Option<LoginOptions>,
        login_remaining_ms: Option<u32>,
    },
    Poll {},
    Finish {},
    AcceptDiscovered {
        account: String,
    },
    SavedStatus {},
    Remember {},
    Forget {},
    Resume {
        login_options: Option<LoginOptions>,
        login_remaining_ms: Option<u32>,
        #[serde(default)]
        cursor: Vec<u8>,
    },
    RenewRejected { account: String },
    RenewScheduled { account: String },
    Logout {
        account: String,
        operation: String,
    },
    DeclineCall {
        generation: u64,
        account: String,
        id: String,
        caller: String,
        #[serde(default)]
        video: bool,
    },
    AnswerCall {
        generation: u64,
        account: String,
        id: String,
        caller: String,
        #[serde(default)]
        video: bool,
    },
    JoinConference {
        generation: u64,
        account: String,
        id: String,
        group: String,
        caller: String,
        #[serde(default)]
        video: bool,
    },
    CreateConference {
        generation: u64,
        account: String,
        id: String,
        group: String,
        invitees: Vec<String>,
        created_at: u64,
        #[serde(default)]
        video: bool,
    },
    InviteConferenceMembers {
        generation: u64,
        account: String,
        call_id: String,
        id: String,
        group: String,
        invitees: Vec<String>,
        created_at: u64,
    },
    DialVoiceCall {
        generation: u64,
        account: String,
        id: String,
        peer: String,
        confirmed_peer: String,
        created_at: u64,
        #[serde(default)]
        video: bool,
    },
    VoiceCallState {
        generation: u64,
        id: String,
    },
    EndVoiceCall {
        generation: u64,
        id: String,
    },
    Sync {
        cursor: Vec<u8>,
    },
    ForegroundSync {
        generation: u64,
        cursor: Vec<u8>,
        #[serde(default)]
        recover_short: bool,
    },
    PassiveSync {
        generation: u64,
        cursor: Vec<u8>,
    },
    ForegroundHeartbeat {
        generation: u64,
        cursor: Vec<u8>,
    },
    ContactChanges {
        generation: u64,
        contact_cursor: String,
        message_cursor: Vec<u8>,
        continuation: bool,
    },
    ContactChangeLookup {
        generation: u64,
        peer: String,
    },
    StartPush {
        generation: u64,
        cursor: Vec<u8>,
    },
    PushSnapshot {
        generation: u64,
        cursor: Vec<u8>,
    },
    Directory {
        contacts: u32,
        rooms: u32,
        generation: Option<u64>,
    },
    CreateChatroom {
        intent: crate::group_creation::Intent,
    },
    NotifyConversationRead {
        intent: crate::read_sync::Intent,
    },
    OpenThreadPreferences {
        thread: String,
    },
    EditThreadPreference {
        intent: crate::thread_preferences::Intent,
    },
    OpenGroupManagement {
        room: String,
        #[serde(default)]
        check_departure: bool,
    },
    EditGroup {
        intent: crate::group_management::Intent,
    },
    #[serde(rename = "group_qrcode")]
    GroupQrCode {
        generation: u64,
        room: String,
    },
    #[serde(rename = "mobile_feature")]
    MobileFeature {
        generation: u64,
        feature: String,
        #[serde(default)]
        params: Value,
    },
    #[serde(rename = "sync_openim_contacts")]
    SyncOpenImContacts {
        generation: u64,
        #[serde(default)]
        options: crate::native_session::OpenImRead,
        #[serde(default)]
        message_cursor: Vec<u8>,
    },
    SetGroupRemark {
        generation: u64,
        room: String,
        remark: String,
    },
    SetGroupSavedToContacts {
        generation: u64,
        room: String,
        saved: bool,
    },
    OpenContactRemoval {
        peer: String,
    },
    SubmitContactRemoval {
        intent: crate::contact_removal::Intent,
    },
    OpenContactPrivacy {
        peer: String,
    },
    SubmitContactPrivacy {
        intent: crate::contact_privacy::Intent,
    },
    OpenRemark {
        peer: String,
    },
    SubmitRemark {
        intent: crate::contact_remark::Intent,
    },
    Contact {
        peer: String,
    },
    OwnAccountNickname {
        generation: u64,
    },
    ConversationContacts {
        generation: u64,
        peers: Vec<String>,
    },
    DirectoryNames {
        generation: u64,
        peers: Vec<String>,
    },
    Roster {
        room: String,
        generation: Option<u64>,
    },
    GroupAnnouncement {
        room: String,
        generation: u64,
    },
    AvatarPreview {
        generation: u64,
        peer: String,
        #[serde(default)]
        room: Option<String>,
    },
    ChannelsCover {
        generation: u64,
        media: FileLookupInput,
    },
    Image {
        thread: String,
        server_id: String,
        variant: crate::pictures::Variant,
        packet: String,
    },
    DiscoverFriend {
        query: String,
    },
    #[serde(rename = "send_friend_request")]
    SubmitFriend {
        intent: crate::friends::Intent,
    },
    AcceptIncomingFriend {
        intent: crate::friend_inbox::Intent,
    },
    RejectIncomingFriend {
        intent: crate::friend_inbox::RejectIntent,
    },
    ReplyIncomingFriend {
        intent: crate::friend_inbox::ReplyIntent,
    },
    ExpandCard {
        generation: u64,
        thread: String,
        server_id: String,
        packet: String,
    },
    Forwarded {
        thread: String,
        server_id: String,
        packet: String,
    },
    StickerLibrary {
        query: crate::sticker_library::Command,
        generation: Option<u64>,
    },
    Recall {
        intent: RecallIntent,
    },
    RecallPat {
        generation: u64,
        chat_username: String,
        server_id: String,
        client_message_id: String,
        local_id: u32,
        created_at: u32,
    },
    SendShare {
        operation: String,
        account: String,
        recipient: String,
        confirmed_recipient: String,
        client_id: u32,
        created_at: u32,
        card: ShareFields,
    },
    SendMiniProgramCard {
        generation: u64,
        operation: String,
        account: String,
        recipient: String,
        confirmed_recipient: String,
        client_id: u32,
        created_at: u32,
        card: crate::miniprogram_card::MiniProgramCard,
    },
    SendMusicCard {
        operation: String,
        account: String,
        recipient: String,
        confirmed_recipient: String,
        client_id: u32,
        created_at: u32,
        card: MusicCardFields,
    },
    SendText {
        operation: String,
        account: String,
        recipient: String,
        confirmed_recipient: String,
        body: String,
        client_id: u32,
        created_at: u32,
        quote: Option<QuoteInput>,
        #[serde(default)]
        mentions: Vec<String>,
        #[serde(default)]
        mention_everyone: bool,
    },
    ResumeCompletedFile {
        intent: DiskFileSubmissionInput,
    },
    SendTyping {
        generation: u64,
        thread_id: String,
        active: bool,
        #[serde(default)]
        mode: crate::typing::TypingMode,
    },
    TakeTypingPushes {
        generation: u64,
    },
    CallDiagnostics {
        generation: u64,
    },
}

enum SessionState {
    Ready(NativeConnector, String),
    Pairing(NativePairing),
    Discovered(Box<DiscoveredPhone>),
    Active(NativeSession),
    Closed,
}

struct DiscoveredPhone {
    pairing: NativePairing,
    accepted: AccountState,
    profile: Vec<u8>,
}

/// A unique handle. Do not free it while any call or cancel is using it.
pub struct XMNativeSession {
    runtime: tokio::runtime::Runtime,
    state: Mutex<SessionState>,
    login_options: OnceLock<LoginOptions>,
    session_label: Mutex<String>,
    scene: Mutex<SceneParking>,
    allowed: Arc<AtomicBool>,
    vault: Option<Arc<Remembered>>,
    discovery_seed: Option<Vec<u8>>,
    discovery_vault: OnceLock<Arc<Remembered>>,
    installation: Option<[u8; 16]>,
    call_relays: crate::call_voice::RelayRules,
    avatar_allowed: bool,
    direct_cdn: bool,
    channels_covers: ChannelsCoverHttp,
    forwarded_cdn: Mutex<Option<(std::time::Instant, wechat_protocol::media::CdnConfig)>>,
    typing_cache: Mutex<crate::typing::TypingTicketCache>,
    miniprogram_sessions: Mutex<
        Option<
            Arc<
                tokio::sync::Mutex<
                    std::collections::HashMap<String, wechat_ext_miniprogram::MiniProgramSession>,
                >,
            >,
        >,
    >,
    miniprogram_launch_progress: Mutex<
        std::collections::HashMap<String, wechat_ext_miniprogram::LaunchProgressTracker>,
    >,
    migration: Arc<crate::chat_migration::MigrationCoordinator>,
    foreground: Foreground,
}

#[derive(Default)]
struct SceneParking {
    paused: bool,
    read: Option<Arc<AtomicBool>>,
}

struct SceneRead<'a>(&'a Mutex<SceneParking>, Arc<AtomicBool>);

impl Drop for SceneRead<'_> {
    fn drop(&mut self) {
        if let Ok(mut scene) = self.0.lock() {
            scene.read = None;
        }
    }
}

impl XMNativeSession {
    fn provision_refreshed_direct(route: &[u8], vault: &[u8], id: [u8; 16]) -> Option<Self> {
        let active = decode_direct(route)?;
        if active.account == DIRECT_DISCOVERY_ACCOUNT
            || !direct_routes_match(&decode_direct(vault)?, &active)
        {
            return None;
        }
        let mut session = Self::provision_routes(route, None, true)?;
        session.installation = Some(id);
        // Keep the original app-private slot. No credential data is copied
        // or exposed, and the original pins are never used for transport.
        session.vault = Some(Arc::new(Remembered::new(
            vault,
            id,
            session.allowed.clone(),
        )));
        session.call_relays = crate::call_voice::RelayRules::phone_direct();
        Some(session)
    }

    fn provision_discovery(seed: &[u8], id: [u8; 16]) -> Option<Self> {
        let profile = decode_direct(seed)?;
        if profile.account != DIRECT_DISCOVERY_ACCOUNT
            || !profile.summary_model_urls.is_empty()
            || !profile.keyword_webhook_urls.is_empty()
        {
            return None;
        }
        let mut session = Self::provision_routes(seed, None, true)?;
        session.installation = Some(id);
        session.discovery_seed = Some(seed.to_vec());
        session.call_relays = crate::call_voice::RelayRules::phone_direct();
        Some(session)
    }

    fn provision(bytes: &[u8], installation: Option<[u8; 16]>) -> Option<Self> {
        Self::provision_routes(bytes, installation, false)
    }

    fn provision_routes(
        bytes: &[u8],
        installation: Option<[u8; 16]>,
        direct: bool,
    ) -> Option<Self> {
        let profile: Provisioning = serde_json::from_slice(bytes).ok()?;
        if profile.label.is_empty()
            || profile.label.len() > 80
            || profile.label.chars().any(char::is_control)
        {
            return None;
        }
        let options = NativeOptions {
            short_host: profile.short_host,
            long_host: profile.long_host,
            timeout: Duration::from_secs(12),
            receive_budget: 512 * 1024,
        };
        let tcp =
            ApprovedTcp::new(profile.endpoints.into_iter().map(|e| (e.host, e.address))).ok()?;
        let avatar_allowed = tcp.permits_avatar();
        // Direct profiles cannot serialize a caller-selected cover host.
        // Only fixed hosts that already have an exact public pin are used.
        let direct_cover_hosts: Vec<String> = if direct {
            DIRECT_CHANNELS_COVER_HOSTS
                .iter()
                .copied()
                .filter(|host| tcp.permits(host, 443))
                .map(str::to_owned)
                .collect()
        } else {
            Vec::new()
        };
        let cover_hosts = if direct {
            &direct_cover_hosts
        } else {
            &profile.channels_cover_hosts
        };
        let mut channels_covers = tcp
            .channels_covers(cover_hosts, &options.short_host, &options.long_host)
            .ok()?;
        // Direct external pins belong only to their own HTTPS clients, not
        // the account transport used by the existing WeChat protocol.
        let allowed = Arc::new(AtomicBool::new(true));
        let tcp = if direct {
            let account = tcp.without_host(DEEPSEEK_SUMMARY_HOST);
            profile
                .keyword_webhook_urls
                .first()
                .and_then(|url| direct_webhook_host(url))
                .map_or(account.clone(), |host| account.without_host(&host))
                .with_phone_regions(allowed.clone())
        } else {
            tcp
        };
        if direct {
            channels_covers.use_direct_recovery(&tcp);
        }
        let connector =
            NativeConnector::with_approved_tcp(options, tcp, profile.device, profile.account)
                .ok()?;
        let mut session = Self::new(SessionState::Ready(connector, profile.label))?;
        session.allowed = allowed;
        session.call_relays = crate::call_voice::RelayRules::new(profile.call_relay_endpoints)?;
        session.avatar_allowed = avatar_allowed;
        session.direct_cdn = direct;
        session.channels_covers = channels_covers;
        session.installation = installation;
        session.vault =
            installation.map(|id| Arc::new(Remembered::new(bytes, id, session.allowed.clone())));
        Some(session)
    }

    fn new(state: SessionState) -> Option<Self> {
        if tokio::runtime::Handle::try_current().is_ok() {
            return None;
        }
        let initial_label = match &state {
            SessionState::Ready(_, label) if !label.trim().is_empty() => label.clone(),
            _ => "XiaoeMei".to_owned(),
        };
        Some(Self {
            runtime: tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .ok()?,
            state: Mutex::new(state),
            login_options: OnceLock::new(),
            session_label: Mutex::new(initial_label),
            scene: Mutex::default(),
            allowed: Arc::new(AtomicBool::new(true)),
            vault: None,
            discovery_seed: None,
            discovery_vault: OnceLock::new(),
            installation: None,
            call_relays: crate::call_voice::RelayRules::default(),
            avatar_allowed: false,
            direct_cdn: false,
            channels_covers: ChannelsCoverHttp::default(),
            forwarded_cdn: Mutex::new(None),
            typing_cache: Mutex::default(),
            miniprogram_sessions: Mutex::new(None),
            miniprogram_launch_progress: Mutex::new(std::collections::HashMap::new()),
            migration: Arc::new(crate::chat_migration::MigrationCoordinator::default()),
            foreground: Foreground::default(),
        })
    }

    fn is_allowed(&self) -> bool {
        self.allowed.load(Ordering::Acquire)
    }

    fn finish_saved_device(
        &self,
        pairing: &mut NativePairing,
        previous: &AccountState,
    ) -> Result<(NativeSession, String), Value> {
        let vault = self
            .remembered()
            .ok_or_else(|| vault_problem(VaultError::Unavailable))?;
        vault
            .check_device_approval(previous)
            .map_err(vault_problem)?;
        let result = self.runtime.block_on(async {
            tokio::select! {
                biased;
                _ = self.pairing_cancelled() => Err(SessionError::Terminal),
                result = pairing.finish_exchange() => result,
            }
        });
        if !self.is_allowed() {
            return Err(problem("cancelled"));
        }
        let accepted = match result.map_err(session_problem)? {
            Ok(accepted) => accepted,
            Err(failure) => {
                let mut reply = problem(failure.error);
                reply["pairingDiagnosticCode"] = json!(failure.code);
                return Err(reply);
            }
        };
        if !crate::session_vault::same_device(previous, &accepted) {
            return Err(pairing_account_mismatch(self.direct_cdn, &accepted.own_username));
        }
        if accepted.validate().is_err() || accepted.auto_auth_key.is_empty() {
            return Err(problem("login_exchange_unverified"));
        }
        let mut session = pairing
            .bind_verified(
                accepted.clone(),
                &previous.own_username,
                Some(vault.clone()),
            )
            .map_err(session_problem)?;
        let result = session
            .bound_account()
            .map(str::to_owned)
            .map_err(session_problem)
            .and_then(|account| {
                pairing.check_deadline().map_err(session_problem)?;
                vault
                    .replace_after_device_approval(previous, &accepted)
                    .map_err(vault_problem)?;
                Ok(account)
            });
        match result {
            Ok(account) => {
                if self.direct_cdn {
                    session.enable_direct_cdn(self.allowed.clone());
                }
                Ok((session, account))
            }
            Err(reply) => {
                let _ = self.runtime.block_on(session.shutdown());
                Err(reply)
            }
        }
    }

    fn active_label(&self) -> String {
        self.session_label
            .lock()
            .ok()
            .map(|s| s.clone())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "XiaoeMei".to_owned())
    }

    fn remembered(&self) -> Option<&Arc<Remembered>> {
        self.vault.as_ref().or_else(|| self.discovery_vault.get())
    }

    // Admission is checked with the session lock held. A call-only handoff
    // cannot race a new non-call request (including binary media FFI).
    fn lock_operation(&self) -> Option<std::sync::MutexGuard<'_, SessionState>> {
        let scene = self.scene.lock().ok()?;
        let state = self.state.try_lock().ok()?;
        (!scene.paused
            && self.is_allowed()
            && !self.foreground.call_only()
            && !self.foreground.is_passive())
        .then_some(state)
    }

    fn lock_operation_wait(
        &self,
        timeout: Duration,
    ) -> Option<std::sync::MutexGuard<'_, SessionState>> {
        let deadline = std::time::Instant::now() + timeout;
        loop {
            {
                let scene = self.scene.lock().ok()?;
                if scene.paused
                    || !self.is_allowed()
                    || self.foreground.call_only()
                    || self.foreground.is_passive()
                {
                    return None;
                }
                if let Ok(state) = self.state.try_lock() {
                    return Some(state);
                }
            }
            if std::time::Instant::now() >= deadline {
                return None;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
    }

    // Pause only an active idle owner or one with a cancellable read. Never
    // park a mutation whose result could be uncertain, or wait on its lock.
    fn park_scene(&self) -> bool {
        let Ok(mut scene) = self.scene.lock() else {
            return false;
        };
        if !self.is_allowed() || self.foreground.call_only() {
            return false;
        }
        if scene.paused {
            return true;
        }
        match &scene.read {
            Some(read) => read.store(false, Ordering::Release),
            None => match self.state.try_lock() {
                Ok(state) if matches!(&*state, SessionState::Active(_)) => {}
                _ => return false,
            },
        }
        scene.paused = true;
        self.foreground.disable();
        true
    }

    fn resume_scene(&self) -> bool {
        let Ok(mut scene) = self.scene.lock() else {
            return false;
        };
        if !self.is_allowed() || !scene.paused || scene.read.is_some() {
            return false;
        }
        scene.paused = false;
        true
    }

    fn close(&self) {
        let _scene = self.scene.lock().ok();
        self.allowed.store(false, Ordering::Release);
        self.foreground.disable();
        self.migration.cancel();
    }

    async fn pairing_cancelled(&self) {
        while self.is_allowed() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    fn finish_direct_discovery(&self, state: &mut SessionState, seed: &[u8]) -> Value {
        if !matches!(state, SessionState::Pairing(_)) {
            return problem("invalid_state");
        }
        let SessionState::Pairing(mut pairing) = std::mem::replace(state, SessionState::Closed)
        else {
            return problem("invalid_state");
        };
        let result = self.runtime.block_on(async {
            tokio::select! {
                biased;
                _ = self.pairing_cancelled() => Err(SessionError::Terminal),
                result = pairing.finish_exchange() => result,
            }
        });
        if !self.is_allowed() {
            return problem("cancelled");
        }
        let accepted = match result {
            Ok(Ok(accepted)) => accepted,
            Ok(Err(failure)) => {
                let mut result = problem(failure.error);
                result["pairingDiagnosticCode"] = json!(failure.code);
                return result;
            }
            Err(error) => return session_problem(error),
        };
        let Some(profile) = discovered_profile(seed, &accepted) else {
            return problem("account_mismatch");
        };
        let reply = json!({"kind":"discovered", "account":accepted.own_username, "pairedProfile":STANDARD.encode(&profile)});
        *state = SessionState::Discovered(Box::new(DiscoveredPhone {
            pairing,
            accepted,
            profile,
        }));
        reply
    }

    /// Local-only finalization. The app calls it only after rejecting duplicate
    /// catalog identities. No credential write happens during discovery itself.
    fn accept_discovery(&self, state: &mut SessionState, account: &str) -> Value {
        let (Some(id), Some(_)) = (self.installation, &self.discovery_seed) else {
            return problem("invalid_state");
        };
        let SessionState::Discovered(staged) = state else {
            return problem("invalid_state");
        };
        if !direct_account(account) || account != staged.accepted.own_username {
            return problem("account_mismatch");
        }
        let vault = Arc::new(Remembered::new(&staged.profile, id, self.allowed.clone()));
        let mut session = match staged.pairing.bind_verified(
            staged.accepted.clone(),
            account,
            Some(vault.clone()),
        ) {
            Ok(session) => session,
            Err(error) => return session_problem(error),
        };
        if let Err(error) = staged.pairing.check_deadline() {
            *state = SessionState::Closed;
            return session_problem(error);
        }
        if let Err(error) = vault.remember_new(&staged.accepted) {
            return vault_problem(error);
        }
        if self.discovery_vault.set(vault.clone()).is_err() {
            let _ = vault.forget();
            return problem("invalid_state");
        }
        session.enable_direct_cdn(self.allowed.clone());
        *state = SessionState::Active(session);
        json!({"kind":"connected", "account":account})
    }

    fn logout(&self, state: &mut SessionState, account: &str, operation: &str) -> Value {
        if !crate::text_send::non_nil_operation(operation) {
            return problem("invalid_request");
        }
        let SessionState::Active(session) = state else {
            return problem("invalid_state");
        };
        if session.bound_account() != Ok(account) {
            return problem("account_mismatch");
        }
        // The UI has durably inhibited saved login before calling this route.
        // A terminal token consumes the owner, even if secure storage or the
        // service fails. Disable the listener before draining earlier work.
        self.foreground.disable();
        self.foreground.await_stopped();
        let SessionState::Active(session) = std::mem::replace(state, SessionState::Closed) else {
            return problem("invalid_state");
        };
        let pending = session.reserve_logout();
        let fence = self.remembered().map_or(Ok(true), |vault| vault.fence_logout());
        let cleared = matches!(fence, Ok(true));
        let result = match pending {
            Ok(terminal) if fence.is_ok() && self.is_allowed() => {
                let allowed = self.allowed.clone();
                let handed_off = Arc::new(AtomicBool::new(false));
                let guard = handed_off.clone();
                let reply = self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(35),
                        terminal.submit_guarded(move || {
                            anyhow::ensure!(allowed.load(Ordering::Acquire), "Logout scope ended");
                            guard.store(true, Ordering::Release);
                            Ok(())
                        }),
                    )
                    .await
                });
                match reply {
                    Ok(Ok(reply)) if reply.accepted => ("confirmed", Some(reply.service_code)),
                    Ok(Ok(reply)) => ("rejected", Some(reply.service_code)),
                    _ if handed_off.load(Ordering::Acquire) => ("unknown", None),
                    _ => ("not_submitted", None),
                }
            }
            unused_reservation => {
                // Shutdown waits for every account exchange. Release the
                // unused terminal exchange before waiting on that barrier.
                drop(unused_reservation);
                ("not_submitted", None)
            }
        };
        let _ = self.runtime.block_on(session.shutdown());
        json!({"kind":"logout","logout":{
            "account":account, "operation":operation, "outcome":result.0,
            "credentialsCleared":cleared, "serviceCode":result.1
        }})
    }

    fn sync(
        &self,
        state: &mut SessionState,
        cursor: &[u8],
        scope: Option<Arc<AtomicBool>>,
        generation: Option<(u64, Option<u64>)>,
        long_only: bool,
        recover_short: bool,
    ) -> Value {
        let SessionState::Active(session) = state else {
            return problem("invalid_state");
        };
        let current =
            || self.is_allowed() && scope.as_ref().is_none_or(|f| f.load(Ordering::Acquire));
        if let Some(installation) = self.installation {
            session.bind_call_installation(installation);
        }
        let (result, transport) = self.runtime.block_on(async {
            // A scheduled recovery read uses the same account, cursor and
            // foreground permit. Never switch a passive request to short link.
            let batch = if recover_short && !long_only {
                None
            } else if let Some((generation, _)) = generation {
                self.foreground.sync_page(generation, cursor).await
            } else {
                None
            };
            if batch.is_none() && (long_only || self.foreground.is_passive()) {
                return (Err(SessionError::TransportUnavailable), "LONG");
            }
            let transport = if batch.is_some() { "LONG" } else { "SHORT" };
            let metadata =
                generation.and_then(|(generation, started)| started.map(|at| (generation, at)));
            let ringing = metadata
                .and_then(|(generation, _)| self.foreground.launch_call_permit(generation))
                .map(|permit| (permit, self.call_relays.clone()));
            (
                session
                    .sync_json(
                        cursor,
                        self.allowed.clone(),
                        scope.clone(),
                        metadata,
                        batch,
                        ringing,
                    )
                    .await,
                transport,
            )
        });
        match result {
            Ok(data) if current() && data.len() > MAX_REPLY.saturating_sub(128) => {
                json!({"kind":"error","error":"sync_size","syncTransport":transport})
            }
            Ok(data) if current() => match serde_json::from_slice::<Value>(&data) {
                Ok(page) => json!({"kind":"page","page":page,"syncTransport":transport}),
                Err(_) => {
                    json!({"kind":"error","error":"sync_encode","syncTransport":transport})
                }
            },
            _ if !current() => problem("cancelled"),
            Err(error) => {
                let mut response = session_problem(error);
                response["syncTransport"] = json!(transport);
                response
            }
            Ok(_) => problem("cancelled"),
        }
    }

    fn read_result(&self, result: Result<Value, SessionError>, kind: &str) -> Value {
        match result {
            Ok(value) if self.is_allowed() => json!({"kind":kind,(kind):value}),
            Ok(_) => problem("cancelled"),
            Err(error) => session_problem(error),
        }
    }

    fn send_picture(
        &self,
        input: PictureInput,
        jpeg: &[u8],
        original: Option<(crate::file_send::Input<'_>, crate::file_send::Transfer)>,
    ) -> Value {
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return delivery_result(TextOutcome::NotSubmitted);
        }
        let Some(mut state) = self.lock_operation() else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let SessionState::Active(session) = &mut *state else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let intent = PersistedText {
            operation_id: &input.operation,
            account: &input.account,
            recipient: &input.recipient,
            confirmed_recipient: &input.confirmed_recipient,
            content: "图片",
            client_id: input.client_id,
            created_at: input.created_at,
            mentions: &[],
        };
        let media_group = input
            .image_group_id
            .as_deref()
            .zip(input.image_group_count)
            .filter(|(id, count)| !id.is_empty() && *count >= 2);
        let media_quote = resolve_media_quote(
            input.quote_server_id.as_deref(),
            input.quote_created_at,
            input.quote_body.as_deref(),
            input.quote_partial_text.as_deref(),
        );
        delivery_result(self.runtime.block_on(
            session.submit_picture_with_options_and_quote(
                intent,
                jpeg,
                self.allowed.clone(),
                original,
                media_group,
                media_quote,
            ),
        ))
    }

    fn send_file(&self, input: FileSubmissionInput, bytes: &[u8]) -> Value {
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return delivery_result(TextOutcome::NotSubmitted);
        }
        let Some(mut state) = self.lock_operation() else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let SessionState::Active(session) = &mut *state else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let intent = PersistedText {
            operation_id: &input.operation,
            account: &input.account,
            recipient: &input.recipient,
            confirmed_recipient: &input.confirmed_recipient,
            content: "文件",
            client_id: input.client_id,
            created_at: input.created_at,
            mentions: &[],
        };
        delivery_result(self.runtime.block_on(session.submit_file_once(
            intent,
            &input.name,
            bytes,
            self.allowed.clone(),
        )))
    }

    fn send_file_from(
        &self,
        input: DiskFileSubmissionInput,
        source: std::fs::File,
        journal: std::fs::File,
        transfer: crate::file_send::Transfer,
    ) -> Value {
        if tokio::runtime::Handle::try_current().is_ok()
            || !self.is_allowed()
            || !transfer.allowed.load(Ordering::Acquire)
        {
            return delivery_result(TextOutcome::NotSubmitted);
        }
        let Some(mut state) = self.lock_operation() else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let SessionState::Active(session) = &mut *state else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let intent = PersistedText {
            operation_id: &input.operation,
            account: &input.account,
            recipient: &input.recipient,
            confirmed_recipient: &input.confirmed_recipient,
            content: "文件",
            client_id: input.client_id,
            created_at: input.created_at,
            mentions: &[],
        };
        let source_input = crate::file_send::Input {
            name: &input.name,
            length: input.byte_count,
            sha256: &input.sha256,
            source,
            journal,
        };
        let outcome = self.runtime.block_on(session.submit_disk_file_once(
            intent,
            source_input,
            self.allowed.clone(),
            transfer,
        ));
        if matches!(outcome, TextOutcome::NeedsReview)
            && self.is_allowed()
            && session.completed_file_offered(intent, &input.name, input.byte_count, &input.sha256)
        {
            return json!({"kind":"file_upload_ready"});
        }
        delivery_result(outcome)
    }

    fn fetch_file_into(
        &self,
        input: FileLookupInput,
        file: std::fs::File,
        allowed: Arc<AtomicBool>,
    ) -> Value {
        if tokio::runtime::Handle::try_current().is_ok()
            || !self.is_allowed()
            || !allowed.load(Ordering::Acquire)
        {
            return problem("cancelled");
        }
        if input.packet.len() > crate::attachments::MAX_PACKET.div_ceil(3) * 4 {
            return problem("invalid_request");
        }
        let Ok(packet) = STANDARD.decode(input.packet) else {
            return problem("invalid_request");
        };
        let media_session = {
            let Some(state) = self.lock_operation_wait(Duration::from_secs(5)) else {
                return problem("busy");
            };
            let SessionState::Active(session) = &*state else {
                return problem("invalid_state");
            };
            match session.media_view() {
                Ok(view) => view,
                Err(error) => return session_problem(error),
            }
        };
        let outcome = self.runtime.block_on(media_session.download_file_into(
            &input.thread,
            &input.server_id,
            &packet,
            file,
            self.allowed.clone(),
            allowed.clone(),
        ));
        if !self.is_allowed() || !allowed.load(Ordering::Acquire) {
            return problem("cancelled");
        }
        self.read_result(
            outcome.map(|value| json!({"byteCount":value.byte_length,"sha256":value.sha256})),
            "verifiedFile",
        )
    }

    fn fetch_video_into(
        &self,
        input: VideoLookupInput,
        file: std::fs::File,
        allowed: Arc<AtomicBool>,
    ) -> Value {
        if tokio::runtime::Handle::try_current().is_ok()
            || !self.is_allowed()
            || !allowed.load(Ordering::Acquire)
        {
            return problem("cancelled");
        }
        if input.packet.len() > crate::videos::MAX_PACKET.div_ceil(3) * 4 {
            return problem("invalid_request");
        }
        let Ok(packet) = STANDARD.decode(input.packet) else {
            return problem("invalid_request");
        };
        let media_session = {
            let Some(state) = self.lock_operation_wait(Duration::from_secs(5)) else {
                return problem("busy");
            };
            let SessionState::Active(session) = &*state else {
                return problem("invalid_state");
            };
            match session.media_view() {
                Ok(view) => view,
                Err(error) => return session_problem(error),
            }
        };
        let outcome = self.runtime.block_on(media_session.download_video_into(
            (&input.thread, &input.server_id, input.copy, &packet),
            input.standard_cap,
            file,
            self.allowed.clone(),
            allowed.clone(),
        ));
        if !self.is_allowed() || !allowed.load(Ordering::Acquire) {
            return problem("cancelled");
        }
        self.read_result(
            outcome.map(|(receipt, kind)| {
                json!({
                    "file":{"byteCount":receipt.byte_length,"sha256":receipt.sha256},
                    "format":kind
                })
            }),
            "verifiedVideo",
        )
    }

    fn fetch_original_picture_into(
        &self,
        input: OriginalPictureDownloadInput,
        file: std::fs::File,
        allowed: Arc<AtomicBool>,
    ) -> Value {
        if tokio::runtime::Handle::try_current().is_ok()
            || !self.is_allowed()
            || !allowed.load(Ordering::Acquire)
        {
            return problem("cancelled");
        }
        let transcoded = input.transcoded;
        let standard = input.forward_standard;
        if standard && transcoded {
            return problem("invalid_request");
        }
        let input = FileLookupInput {
            thread: input.thread,
            server_id: input.server_id,
            packet: input.packet,
        };
        let Some(packet) = picture_packet(&input) else {
            return problem("invalid_request");
        };
        let media_session = {
            let Some(state) = self.lock_operation_wait(Duration::from_secs(5)) else {
                return problem("busy");
            };
            let SessionState::Active(session) = &*state else {
                return problem("invalid_state");
            };
            match session.media_view() {
                Ok(view) => view,
                Err(error) => return session_problem(error),
            }
        };
        let locator = (
            input.thread.as_str(),
            input.server_id.as_str(),
            packet.as_slice(),
        );
        let outcome = self.runtime.block_on(async {
            if standard {
                media_session
                    .download_forward_standard_into(
                        locator,
                        file,
                        self.allowed.clone(),
                        allowed.clone(),
                    )
                    .await
            } else if transcoded {
                media_session
                    .download_transcoded_picture_into(
                        locator,
                        file,
                        self.allowed.clone(),
                        allowed.clone(),
                    )
                    .await
            } else {
                media_session
                    .download_original_picture_into(
                        locator,
                        file,
                        self.allowed.clone(),
                        allowed.clone(),
                    )
                    .await
            }
        });
        if !self.is_allowed() || !allowed.load(Ordering::Acquire) {
            return problem("cancelled");
        }
        self.read_result(
            outcome.map(|(receipt, format)| {
                json!({
                    "file":{"byteCount": receipt.byte_length, "sha256": receipt.sha256},
                    "format": format
                })
            }),
            if standard {
                "verifiedForwardStandard"
            } else if transcoded {
                "verifiedTranscodedPicture"
            } else {
                "verifiedPicture"
            },
        )
    }

    fn fetch_file(&self, input: FileLookupInput) -> Option<Vec<u8>> {
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return None;
        }
        let mut state = self.lock_operation()?;
        let SessionState::Active(session) = &mut *state else {
            return None;
        };
        if input.packet.len() > crate::attachments::MAX_PACKET.div_ceil(3) * 4 {
            return None;
        }
        let packet = STANDARD.decode(input.packet).ok()?;
        let bytes = self
            .runtime
            .block_on(session.download_file(
                &input.thread,
                &input.server_id,
                &packet,
                self.allowed.clone(),
            ))
            .ok()?;
        self.is_allowed().then_some(bytes)
    }

    fn send_video(&self, input: VideoSubmissionInput, clip: &[u8], poster: &[u8]) -> Value {
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return delivery_result(TextOutcome::NotSubmitted);
        }
        let Some(mut state) = self.lock_operation() else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let SessionState::Active(session) = &mut *state else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let intent = PersistedText {
            operation_id: &input.operation,
            account: &input.account,
            recipient: &input.recipient,
            confirmed_recipient: &input.confirmed_recipient,
            content: "视频",
            client_id: input.client_id,
            created_at: input.created_at,
            mentions: &[],
        };
        let media_group = input
            .image_group_id
            .as_deref()
            .zip(input.image_group_count)
            .filter(|(id, count)| !id.is_empty() && *count >= 2);
        let media_quote = resolve_media_quote(
            input.quote_server_id.as_deref(),
            input.quote_created_at,
            input.quote_body.as_deref(),
            input.quote_partial_text.as_deref(),
        );
        delivery_result(self.runtime.block_on(
            session.submit_video_with_options_and_quote(
                intent,
                clip,
                poster,
                input.seconds,
                self.allowed.clone(),
                None,
                media_group,
                media_quote,
            ),
        ))
    }

    fn send_original_video(
        &self,
        input: OriginalVideoSubmissionInput,
        clip: &[u8],
        poster: &[u8],
        source: std::fs::File,
        journal: std::fs::File,
        transfer: crate::file_send::Transfer,
    ) -> Value {
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return delivery_result(TextOutcome::NotSubmitted);
        }
        let Some(mut state) = self.lock_operation() else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let SessionState::Active(session) = &mut *state else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let video = &input.video;
        let intent = PersistedText {
            operation_id: &video.operation,
            account: &video.account,
            recipient: &video.recipient,
            confirmed_recipient: &video.confirmed_recipient,
            content: "视频",
            client_id: video.client_id,
            created_at: video.created_at,
            mentions: &[],
        };
        let original = crate::file_send::Input {
            name: &input.name,
            length: input.byte_count,
            sha256: &input.sha256,
            source,
            journal,
        };
        let media_group = video
            .image_group_id
            .as_deref()
            .zip(video.image_group_count)
            .filter(|(id, count)| !id.is_empty() && *count >= 2);
        let media_quote = resolve_media_quote(
            video.quote_server_id.as_deref(),
            video.quote_created_at,
            video.quote_body.as_deref(),
            video.quote_partial_text.as_deref(),
        );
        delivery_result(self.runtime.block_on(
            session.submit_video_with_options_and_quote(
                intent,
                clip,
                poster,
                video.seconds,
                self.allowed.clone(),
                Some((original, transfer)),
                media_group,
                media_quote,
            ),
        ))
    }

    fn send_voice(&self, input: PictureInput, pcm: &[u8]) -> Value {
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return delivery_result(TextOutcome::NotSubmitted);
        }
        let Some(mut state) = self.lock_operation() else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let SessionState::Active(session) = &mut *state else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let intent = PersistedText {
            operation_id: &input.operation,
            account: &input.account,
            recipient: &input.recipient,
            confirmed_recipient: &input.confirmed_recipient,
            content: "语音",
            client_id: input.client_id,
            created_at: input.created_at,
            mentions: &[],
        };
        let media_quote = resolve_media_quote(
            input.quote_server_id.as_deref(),
            input.quote_created_at,
            input.quote_body.as_deref(),
            input.quote_partial_text.as_deref(),
        );
        delivery_result(self.runtime.block_on(session.submit_voice_with_quote(
            intent,
            pcm,
            self.allowed.clone(),
            media_quote,
        )))
    }

    fn fetch_voice(
        &self,
        scoped: VoiceRead,
        allowed: Arc<AtomicBool>,
    ) -> Result<Vec<u8>, SessionError> {
        let input = scoped.media;
        if tokio::runtime::Handle::try_current().is_ok()
            || !self.is_allowed()
            || !allowed.load(Ordering::Acquire)
            || input.packet.len() > crate::voices::MAX_PACKET.div_ceil(3) * 4
        {
            return Err(SessionError::Terminal);
        }
        let media_session = {
            let state = self
                .lock_operation_wait(Duration::from_secs(5))
                .ok_or(SessionError::MediaBusy)?;
            let SessionState::Active(session) = &*state else {
                return Err(SessionError::Terminal);
            };
            session.media_view()?
        };
        let packet = STANDARD
            .decode(input.packet)
            .map_err(|_| SessionError::InvalidPage)?;
        let output = self.runtime.block_on(media_session.download_voice(
            &input.thread,
            &input.server_id,
            &packet,
            self.allowed.clone(),
            allowed.clone(),
            crate::voices::DownloadOptions {
                reservation: scoped.reservation,
                preserve_encoded: scoped.encoded,
            },
        ))?;
        (self.is_allowed() && allowed.load(Ordering::Acquire))
            .then_some(output)
            .ok_or(SessionError::Terminal)
    }

    fn send_sticker(&self, input: PictureInput, gif: &[u8]) -> Value {
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return delivery_result(TextOutcome::NotSubmitted);
        }
        let Some(mut state) = self.lock_operation() else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let SessionState::Active(session) = &mut *state else {
            return delivery_result(TextOutcome::NotSubmitted);
        };
        let intent = PersistedText {
            operation_id: &input.operation,
            account: &input.account,
            recipient: &input.recipient,
            confirmed_recipient: &input.confirmed_recipient,
            content: "表情",
            client_id: input.client_id,
            created_at: input.created_at,
            mentions: &[],
        };
        let media_quote = resolve_media_quote(
            input.quote_server_id.as_deref(),
            input.quote_created_at,
            input.quote_body.as_deref(),
            input.quote_partial_text.as_deref(),
        );
        delivery_result(self.runtime.block_on(session.submit_sticker_with_quote(
            intent,
            gif,
            self.allowed.clone(),
            Some(&self.foreground),
            media_quote,
        )))
    }

    fn fetch_sticker(
        &self,
        scoped: BudgetedRead,
        allowed: Arc<AtomicBool>,
        trace: &crate::stickers::ReadTrace,
    ) -> Result<Vec<u8>, crate::stickers::ReadError> {
        use crate::stickers::ReadError;
        let input = scoped.media;
        if tokio::runtime::Handle::try_current().is_ok()
            || !self.is_allowed()
            || !allowed.load(Ordering::Acquire)
        {
            return Err(ReadError::Cancelled);
        }
        if input.packet.len() > crate::stickers::MAX_PACKET.div_ceil(3) * 4 {
            return Err(ReadError::NoSource);
        }
        let media_session = {
            let state = self
                .lock_operation_wait(Duration::from_secs(5))
                .ok_or_else(|| {
                    if self.is_allowed() && allowed.load(Ordering::Acquire) {
                        ReadError::Busy
                    } else {
                        ReadError::Cancelled
                    }
                })?;
            let SessionState::Active(session) = &*state else {
                return Err(ReadError::Cancelled);
            };
            session.media_view().map_err(|_| ReadError::Cancelled)?
        };
        let packet = STANDARD
            .decode(input.packet)
            .map_err(|_| ReadError::NoSource)?;
        let bytes = self.runtime.block_on(media_session.download_sticker(
            &input.thread,
            &input.server_id,
            &packet,
            self.allowed.clone(),
            allowed.clone(),
            scoped.reservation,
            (scoped.preview, scoped.recover_length),
            trace,
        ))?;
        if self.is_allowed() && allowed.load(Ordering::Acquire) {
            Ok(bytes)
        } else {
            Err(ReadError::Cancelled)
        }
    }

    fn fetch_picture(&self, input: PictureRead, allowed: Arc<AtomicBool>) -> Value {
        if tokio::runtime::Handle::try_current().is_ok()
            || !self.is_allowed()
            || !allowed.load(Ordering::Acquire)
        {
            return problem("cancelled");
        }
        let Some(packet) = picture_packet(&input.media) else {
            return problem("invalid_request");
        };
        let media_session = {
            let Some(state) = self.lock_operation_wait(Duration::from_secs(5)) else {
                return problem("busy");
            };
            let SessionState::Active(session) = &*state else {
                return problem("invalid_state");
            };
            match session.media_view() {
                Ok(view) => view,
                Err(error) => return session_problem(error),
            }
        };
        let reply = self.runtime.block_on(media_session.image_preview(
            (
                &input.media.thread,
                &input.media.server_id,
                input.variant,
                &packet,
            ),
            self.allowed.clone(),
            allowed.clone(),
            input.reservation,
        ));
        match reply {
            Ok(value) if self.is_allowed() && allowed.load(Ordering::Acquire) => value.into_reply(),
            Ok(_) => problem("cancelled"),
            Err(error) => session_problem(error),
        }
    }

    fn fetch_channels_into(
        &self,
        input: ChannelsLookupInput,
        file: std::fs::File,
        transfer: &XMFileTransfer,
    ) -> Value {
        let current = || self.is_allowed() && transfer.0.load(Ordering::Acquire);
        if tokio::runtime::Handle::try_current().is_ok() || !current() {
            return problem("cancelled");
        }
        if input.packet.len() > crate::channels_playback::MAX_PACKET.div_ceil(3) * 4 {
            return problem("invalid_request");
        }
        let Ok(packet) = STANDARD.decode(input.packet) else {
            return problem("invalid_request");
        };
        let media_session = {
            let Some(state) = self.lock_operation_wait(Duration::from_secs(5)) else {
                return problem("busy");
            };
            let SessionState::Active(session) = &*state else {
                return problem("invalid_state");
            };
            match session.media_view() {
                Ok(view) => view,
                Err(error) => return session_problem(error),
            }
        };
        let Ok(mut sink) = crate::attachment_sink::AttachmentSink::new(
            file,
            crate::channels_playback::MAX_BYTES as u64,
        ) else {
            return problem("invalid_request");
        };
        let outcome = self.runtime.block_on(async {
            let receipt = media_session
                .download_channels_to_sink(
                    &input.thread,
                    &input.server_id,
                    &packet,
                    &mut sink,
                    self.allowed.clone(),
                    transfer.0.clone(),
                    transfer.1.clone(),
                )
                .await?;
            if !current() {
                sink.discard().await;
                return Err(SessionError::Terminal);
            }
            Ok(receipt)
        });
        self.read_result(
            outcome.map(|(length, sha)| json!({"byteCount":length,"sha256":sha})),
            "verifiedFile",
        )
    }

    fn fetch_video(&self, input: VideoLookupInput) -> Option<Vec<u8>> {
        if tokio::runtime::Handle::try_current().is_ok()
            || !self.is_allowed()
            || input.packet.len() > 32 * 1024
        {
            return None;
        }
        let mut state = self.lock_operation()?;
        let SessionState::Active(session) = &mut *state else {
            return None;
        };
        let packet = STANDARD.decode(input.packet).ok()?;
        let bytes = self
            .runtime
            .block_on(session.download_video(
                &input.thread,
                &input.server_id,
                input.copy,
                &packet,
                self.allowed.clone(),
            ))
            .ok()?;
        self.is_allowed().then_some(bytes)
    }

    fn call_forwarded(&self, request: Request) -> Value {
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return problem("cancelled");
        }
        match request {
            Request::LoadForwardedMedia {
                generation,
                peer,
                message_id,
                packet,
                item_path,
                thumbnail,
            } => {
                let prepared = {
                    let Some(state) = self.lock_operation_wait(Duration::from_secs(5)) else {
                        return problem("busy");
                    };
                    if self.foreground.permit(generation).is_none() {
                        return problem("cancelled");
                    }
                    let SessionState::Active(session) = &*state else {
                        return problem("invalid_state");
                    };
                    match session.prepare_forwarded_media(
                        &peer,
                        &message_id,
                        &packet,
                        &item_path,
                        thumbnail,
                    ) {
                        Ok(res) => res,
                        Err(error) => return session_problem(error),
                    }
                };
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let job = match prepared {
                    Ok(job) => job,
                    Err(err_json) => return err_json,
                };
                let cached_cdn = self.forwarded_cdn.lock().ok().and_then(|guard| {
                    guard.as_ref().and_then(|(at, cfg)| {
                        (at.elapsed() < Duration::from_secs(600)).then(|| cfg.clone())
                    })
                });
                match self
                    .runtime
                    .block_on(job.run(cached_cdn, self.allowed.clone(), scope))
                {
                    Ok((v, fresh_cdn)) => {
                        if let Some(cfg) = fresh_cdn {
                            if let Ok(mut guard) = self.forwarded_cdn.lock() {
                                *guard = Some((std::time::Instant::now(), cfg));
                            }
                        }
                        v
                    }
                    Err(error) => session_problem(error),
                }
            }
            Request::LoadForwardedAvatar { generation, url } => {
                let prepared = {
                    let Some(state) = self.lock_operation_wait(Duration::from_secs(5)) else {
                        return problem("busy");
                    };
                    if self.foreground.permit(generation).is_none() {
                        return problem("cancelled");
                    }
                    let SessionState::Active(session) = &*state else {
                        return problem("invalid_state");
                    };
                    match session.prepare_forwarded_avatar(url) {
                        Ok(job) => job,
                        Err(error) => return session_problem(error),
                    }
                };
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                match self
                    .runtime
                    .block_on(prepared.run(self.allowed.clone(), scope))
                {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::SendTyping {
                generation,
                thread_id,
                active,
                mode,
            } => {
                let reply_json = |status: crate::typing::TypingDeliveryStatus| {
                    json!({
                        "kind": "typing_status",
                        "delivered": status == crate::typing::TypingDeliveryStatus::Sent,
                        "status": status,
                    })
                };
                let Some((scope, _call_scope)) = self.foreground.interactive_permit(generation)
                else {
                    return reply_json(crate::typing::TypingDeliveryStatus::Disconnected);
                };
                let (client, own_username) = {
                    let Some(state) = self.lock_operation_wait(Duration::from_millis(500)) else {
                        return reply_json(crate::typing::TypingDeliveryStatus::Disconnected);
                    };
                    let SessionState::Active(session) = &*state else {
                        return reply_json(crate::typing::TypingDeliveryStatus::Disconnected);
                    };
                    session.typing_client()
                };
                if !crate::typing::is_typing_supported_thread(&thread_id, &own_username) {
                    return reply_json(crate::typing::TypingDeliveryStatus::UnsupportedThread);
                }
                if !self.foreground.is_listening(generation) {
                    return reply_json(crate::typing::TypingDeliveryStatus::Disconnected);
                }
                let dirty = self.foreground.take_typing_ticket_dirty(generation);
                let ticket = {
                    let Ok(mut cache) = self.typing_cache.lock() else {
                        return reply_json(crate::typing::TypingDeliveryStatus::Disconnected);
                    };
                    cache.reset_if_account_changed(&own_username);
                    if dirty {
                        cache.mark_dirty();
                    }
                    if let Some(scene) = cache.sync_scene_needed(&thread_id) {
                        for _ in 0..crate::typing::MAX_TICKET_SYNC_PAGES {
                            if !scope.load(Ordering::Acquire) || !self.is_allowed() {
                                return reply_json(
                                    crate::typing::TypingDeliveryStatus::Disconnected,
                                );
                            }
                            let prev_synckey = cache.synckey();
                            match self.runtime.block_on(async {
                                tokio::time::timeout(
                                    Duration::from_secs(10),
                                    client.sync_typing_tickets(prev_synckey, scene),
                                )
                                .await
                            }) {
                                Ok(Ok(page)) => {
                                    let more = page.continue_flag != 0
                                        && !page.items.is_empty()
                                        && (page.synckey != prev_synckey || page.reset);
                                    cache.apply_page(page);
                                    if !more {
                                        break;
                                    }
                                }
                                _ => {
                                    return reply_json(
                                        crate::typing::TypingDeliveryStatus::Disconnected,
                                    );
                                }
                            }
                        }
                    }
                    match cache.cached_ticket(&thread_id) {
                        Some(ticket) => ticket,
                        None => {
                            return reply_json(
                                crate::typing::TypingDeliveryStatus::TicketUnavailable,
                            );
                        }
                    }
                };
                let status = match self.runtime.block_on(self.foreground.send_typing(
                    generation,
                    mode.wire_status(active),
                    &thread_id,
                    &ticket,
                )) {
                    Some(Ok(())) => crate::typing::TypingDeliveryStatus::Sent,
                    _ => crate::typing::TypingDeliveryStatus::Disconnected,
                };
                reply_json(status)
            }
            Request::TakeTypingPushes { generation } => {
                if self.foreground.interactive_permit(generation).is_none() {
                    return json!({ "kind": "typing_pushes", "typingPushes": [] });
                }
                let pushes = self.foreground.take_typing_pushes(generation);
                json!({ "kind": "typing_pushes", "typingPushes": pushes })
            }
            Request::CallDiagnostics { generation } => {
                if self.foreground.permit(generation).is_none() {
                    return json!({ "kind": "call_diagnostics", "callDropped": {} });
                }
                let Some(state) = self.lock_operation_wait(Duration::from_millis(500)) else {
                    return json!({ "kind": "call_diagnostics", "callDropped": {} });
                };
                let SessionState::Active(session) = &*state else {
                    return json!({ "kind": "call_diagnostics", "callDropped": {} });
                };
                let dropped = session.call_drop_diagnostics();
                json!({ "kind": "call_diagnostics", "callDropped": dropped })
            }
            Request::MiniProgramAsset {
                generation,
                session_id,
                path,
            } => {
                if self.foreground.permit(generation).is_none() || !self.is_allowed() {
                    return problem("cancelled");
                }
                let normalized = path.trim();
                let public_lib = if normalized.starts_with("/__publiclib__/")
                    || normalized.starts_with("__publiclib__/")
                {
                    wechat_ext_miniprogram::read_public_lib_file(normalized)
                } else {
                    None
                };
                if let Some((mime, bytes)) = public_lib {
                    return json!({
                        "kind": "miniprogram_asset",
                        "mime": mime,
                        "bodyBase64": STANDARD.encode(bytes),
                    });
                }
                let sessions_handle = self
                    .miniprogram_sessions
                    .lock()
                    .ok()
                    .and_then(|guard| guard.clone());
                let Some(sessions_arc) = sessions_handle else {
                    return problem("invalid_state");
                };
                let guard = sessions_arc.blocking_lock();
                let Some(session) = guard.get(&session_id) else {
                    return problem("invalid_page");
                };
                if let Some((mime, bytes)) = session.read_asset(&path) {
                    json!({
                        "kind": "miniprogram_asset",
                        "mime": mime,
                        "bodyBase64": STANDARD.encode(bytes),
                    })
                } else {
                    problem("not_found")
                }
            }
            Request::MiniProgramLaunchProgress {
                generation,
                launch_id,
            } => self.read_miniprogram_launch_progress(generation, &launch_id),
            Request::MiniProgramLaunch {
                generation,
                launch,
                cache_dir,
                launch_id,
            } => self.run_miniprogram_launch(generation, launch, cache_dir, launch_id),
            _ => problem("invalid_request"),
        }
    }

    fn read_miniprogram_launch_progress(&self, generation: u64, launch_id: &str) -> Value {
        if self.foreground.permit(generation).is_none() || !self.is_allowed() {
            return problem("cancelled");
        }
        let progress = self
            .miniprogram_launch_progress
            .lock()
            .ok()
            .and_then(|guard| guard.get(launch_id).map(|t| t.snapshot()));
        match progress {
            Some(p) => json!({
                "kind": "miniprogram_launch_progress",
                "progress": p,
            }),
            None => json!({
                "kind": "miniprogram_launch_progress",
            }),
        }
    }

    fn run_miniprogram_launch(
        &self,
        generation: u64,
        launch: wechat_ext_miniprogram::MiniProgramLaunchContext,
        cache_dir: Option<String>,
        launch_id: Option<String>,
    ) -> Value {
        let Some(scope) = self.foreground.permit(generation) else {
            return problem("cancelled");
        };
        let prepared = {
            let Some(state) = self.lock_operation_wait(Duration::from_secs(5)) else {
                return problem("busy");
            };
            if self.foreground.permit(generation).is_none() || !self.is_allowed() {
                return problem("cancelled");
            }
            let SessionState::Active(session) = &*state else {
                return problem("invalid_state");
            };
            match session.prepare_miniprogram_launch(launch, cache_dir, &self.allowed, &scope) {
                Ok(p) => p,
                Err(error) => return session_problem(error),
            }
        };
        self.run_miniprogram_launch_prepared(prepared, launch_id, scope)
    }

    fn run_miniprogram_launch_prepared(
        &self,
        prepared: crate::native_session::PreparedMiniProgramLaunch,
        launch_id: Option<String>,
        scope: Arc<AtomicBool>,
    ) -> Value {
        let sessions_handle = prepared.sessions.clone();
        let account = prepared.account.clone();
        let tracker = wechat_ext_miniprogram::LaunchProgressTracker::new();
        struct ProgressGuard<'a> {
            map: &'a Mutex<
                std::collections::HashMap<String, wechat_ext_miniprogram::LaunchProgressTracker>,
            >,
            key: Option<String>,
        }
        impl Drop for ProgressGuard<'_> {
            fn drop(&mut self) {
                if let Some(key) = self.key.take() {
                    if let Ok(mut guard) = self.map.lock() {
                        guard.remove(&key);
                    }
                }
            }
        }
        let guard_key = launch_id.filter(|id| !id.is_empty() && id.len() <= 128);
        if let Some(ref key) = guard_key {
            if let Ok(mut guard) = self.miniprogram_launch_progress.lock() {
                if guard.len() < 16 {
                    guard.insert(key.clone(), tracker.clone());
                }
            }
        }
        let _progress_guard = ProgressGuard {
            map: &self.miniprogram_launch_progress,
            key: guard_key,
        };
        match self.runtime.block_on(async {
            tokio::time::timeout(
                Duration::from_secs(120),
                crate::native_session::NativeSession::execute_miniprogram_launch(
                    prepared,
                    self.allowed.clone(),
                    scope.clone(),
                    Some(&tracker),
                ),
            )
            .await
        }) {
            Ok(Ok(reply)) if self.is_allowed() && scope.load(Ordering::Acquire) => {
                if let Ok(mut guard) = self.miniprogram_sessions.lock() {
                    *guard = Some(sessions_handle);
                }
                reply
            }
            Ok(Ok(_)) => json!({
                "kind": "miniprogram_launch_error",
                "account": account,
                "error": "小程序启动已取消",
                "logs": tracker.snapshot().logs,
            }),
            Ok(Err(error)) => {
                let mut reply = session_problem(error);
                if let Some(obj) = reply.as_object_mut() {
                    obj.insert("logs".to_string(), json!(tracker.snapshot().logs));
                }
                reply
            }
            Err(_) => json!({
                "kind": "miniprogram_launch_error",
                "account": account,
                "error": "拉取或解包小程序超时（120秒），可复制日志排查原因。",
                "logs": tracker.snapshot().logs,
            }),
        }
    }

    fn call(&self, request: Request) -> Value {
        if tokio::runtime::Handle::try_current().is_ok() || !self.is_allowed() {
            return problem("cancelled");
        }
        let Ok(mut scene) = self.scene.lock() else {
            return problem("cancelled");
        };
        if scene.paused
            || !self.is_allowed()
            || (self.foreground.call_only()
                && !matches!(
                    &request,
                    Request::VoiceCallState { .. } | Request::EndVoiceCall { .. }
                ))
            || (self.foreground.is_passive()
                && !matches!(
                    &request,
                    Request::PassiveSync { .. } | Request::MomentsSync { .. }
                ))
        {
            return problem("cancelled");
        }
        if let Request::MobileFeature {
            feature, params, ..
        } = &request
        {
            if feature.as_str() == "finder_prefix_keystream" {
                let cmd = match crate::mobile_features::decode_mobile_command(feature, params.clone()) {
                    Ok(cmd) => cmd,
                    Err(err) => return session_problem(err),
                };
                if let crate::mobile_features::MobileFeatureCommand::FinderPrefixKeystream {
                    media_url,
                    decode_key,
                } = cmd
                {
                    return match crate::mobile_features::finder_prefix_keystream_info(
                        &media_url,
                        decode_key.as_deref(),
                    ) {
                        Ok(val) => json!({"kind": "mobileFeature", "mobileFeature": val}),
                        Err(crate::mobile_features::MobileFeatureError::Session(err)) => {
                            session_problem(err)
                        }
                        Err(crate::mobile_features::MobileFeatureError::Detail(msg)) => {
                            problem(&msg)
                        }
                    };
                }
            }
            if matches!(
                feature.as_str(),
                "migration_start" | "migration_poll" | "migration_cancel"
            ) {
                let cmd = match crate::mobile_features::decode_mobile_command(feature, params.clone()) {
                    Ok(cmd) => cmd,
                    Err(err) => return session_problem(err),
                };
                match cmd {
                    crate::mobile_features::MobileFeatureCommand::MigrationStart {
                        ticket_id,
                        staging_dir,
                    } => {
                        return match self.migration.start_import(
                            self.runtime.handle(),
                            &ticket_id,
                            std::path::PathBuf::from(staging_dir),
                        ) {
                            Ok(()) => json!({"kind": "mobileFeature", "mobileFeature": {"ok": true}}),
                            Err(err) => problem(&err.to_string()),
                        };
                    }
                    crate::mobile_features::MobileFeatureCommand::MigrationPoll => {
                        let progress = self.migration.poll_and_drain();
                        return json!({"kind": "mobileFeature", "mobileFeature": {"migrationProgress": progress}});
                    }
                    crate::mobile_features::MobileFeatureCommand::MigrationCancel => {
                        self.migration.cancel();
                        return json!({"kind": "mobileFeature", "mobileFeature": {"ok": true}});
                    }
                    _ => {}
                }
            }
        }
        let Ok(mut state) = self.state.try_lock() else {
            return problem("busy");
        };
        // Scoped reads already stop with their foreground permit. Plain sync
        // and roster reads use the read's own one-way permit instead.
        let scene_read = if matches!(&*state, SessionState::Active(_))
            && matches!(
                &request,
                Request::Sync { .. }
                    | Request::ForegroundSync { .. }
                    | Request::PassiveSync { .. }
                    | Request::ForegroundHeartbeat { .. }
                    | Request::StartPush { .. }
                    | Request::PushSnapshot { .. }
                    | Request::ContactChanges { .. }
                    | Request::ContactChangeLookup { .. }
                    | Request::Directory { .. }
                    | Request::CloudFavoritesPage { .. }
                    | Request::RedPacket { .. }
                    | Request::CloudFavoriteCatalog { .. }
                    | Request::CloudFavoriteDetail { .. }
                    | Request::CloudFavoriteTagIndex { .. }
                    | Request::CloudFavoriteWrite { .. }
                    | Request::MomentsFeed { .. }
                    | Request::MomentsUserPage { .. }
                    | Request::MomentsSync { .. }
                    | Request::MomentsDetail { .. }
                    | Request::MomentRawXml { .. }
                    | Request::MediaGroupInfo { .. }
                    | Request::MomentsRecord { .. }
                    | Request::MomentsSubmit { .. }
                    | Request::MomentsPublish { .. }
                    | Request::MomentsForget { .. }
                    | Request::DirectoryTools { .. }
                    | Request::ContactLabels { .. }
                    | Request::WebA8Key { .. }
                    | Request::MiniProgramLaunch { .. }
                    | Request::MiniProgramAsset { .. }
                    | Request::MiniProgramBridge { .. }
                    | Request::MiniProgramUsageList { .. }
                    | Request::MiniProgramAttrLookup { .. }
                    | Request::OwnAccountNickname { .. }
                    | Request::ConversationContacts { .. }
                    | Request::DirectoryNames { .. }
                    | Request::GroupAnnouncement { .. }
                    | Request::Roster { .. }
                    | Request::AvatarPreview { .. }
                    | Request::ChannelsCover { .. }
            ) {
            let permit = Arc::new(AtomicBool::new(true));
            scene.read = Some(permit.clone());
            Some(SceneRead(&self.scene, permit))
        } else {
            None
        };
        drop(scene);

        // Start before vault I/O, even if a missing record immediately
        // redirects this same owner to QR. Never reset on a fallback.
        if let Request::Resume { login_options, login_remaining_ms, .. }
        | Request::BeginSavedDevice { login_options, login_remaining_ms }
        | Request::Begin { login_options, login_remaining_ms, .. } = &request
        {
            let SessionState::Ready(connector, label) = &mut *state else {
                return problem("invalid_state");
            };
            let policy = login_options.clone().unwrap_or_default();
            if !policy.permits(&request)
                || self.login_options.get().is_some_and(|original| *original != policy)
                || (!self.direct_cdn && policy.computer_name.is_some())
            {
                return problem("invalid_configuration");
            }
            let policy = self.login_options.get_or_init(|| policy);
            if let Err(error) = connector.limit_login(policy.timeout_seconds, *login_remaining_ms) {
                *state = SessionState::Closed;
                return session_problem(error);
            }
            if let Some(name) = &policy.computer_name {
                label.clone_from(name);
            }
            if let Ok(mut slot) = self.session_label.lock() {
                if !label.trim().is_empty() {
                    slot.clone_from(label);
                }
            }
        }

        match request {
            Request::Begin { lan, qr_refreshes, reuse_saved, .. } => {
                if !matches!(&*state, SessionState::Ready(_, _)) {
                    return problem("invalid_state");
                }
                let Some(renewal) = PairingRenewal::new(qr_refreshes) else {
                    return problem("invalid_configuration");
                };
                let lan = match lan
                    .map(|scope| {
                        wechat_ext_compat::contact_ops::LanLoginPeer::new(
                            std::net::IpAddr::V4(scope.local),
                            std::net::IpAddr::V4(scope.scanner),
                        )
                    })
                    .transpose()
                {
                    Ok(scope) => scope,
                    Err(_) => return problem("lan_configuration"),
                };
                // Never accept key material from Swift. Recheck this exact vault
                // at exchange time and replace it only after verified approval.
                let previous = if reuse_saved {
                    if self.discovery_seed.is_some() {
                        return problem("invalid_state");
                    }
                    let Some(vault) = self.remembered() else {
                        return vault_problem(VaultError::Unavailable);
                    };
                    match vault.load() {
                        Ok(state) => Some(state),
                        Err(error) => return vault_problem(error),
                    }
                } else {
                    if let Some(vault) = self.remembered() {
                        if let Err(error) = vault.pin_before_qr() {
                            return vault_problem(error);
                        }
                    }
                    None
                };
                let SessionState::Ready(connector, label) =
                    std::mem::replace(&mut *state, SessionState::Closed)
                else {
                    return problem("invalid_state");
                };
                let result = self.runtime.block_on(async {
                    tokio::select! {
                        biased;
                        _ = self.pairing_cancelled() => Err((SessionError::Terminal, "AUTH-QR-CANCELLED".to_string())),
                        result = connector.request_pairing_diagnosed(&label, previous) => result,
                    }
                });
                match result {
                    Ok(mut pairing) if self.is_allowed() => {
                        pairing.restrict_lan_to(lan);
                        pairing.allow_renewal(renewal);
                        match pairing_challenge(&pairing, "challenge") {
                            Ok(result) => {
                                *state = SessionState::Pairing(pairing);
                                result
                            }
                            Err(code) => problem(code),
                        }
                    }
                    Ok(_) => problem("cancelled"),
                    Err((SessionError::Terminal, _)) if !self.is_allowed() => problem("cancelled"),
                    Err((error, diagnostic)) => {
                        let mut reply = session_problem(error);
                        reply["connectionDiagnosticCode"] = json!(diagnostic);
                        reply
                    }
                }
            }
            Request::BeginSavedDevice { .. } => {
                if !self.direct_cdn || self.discovery_seed.is_some() {
                    return problem("invalid_state");
                }
                let SessionState::Ready(connector, label) = &mut *state else {
                    return problem("invalid_state");
                };
                let Some(vault) = self.remembered() else {
                    return vault_problem(VaultError::Unavailable);
                };
                let accepted = match vault.load() {
                    Ok(accepted) => accepted,
                    Err(error) => return vault_problem(error),
                };
                let result = self.runtime.block_on(async {
                    tokio::select! {
                        biased;
                        _ = self.pairing_cancelled() => Err((SessionError::Terminal, ConnectionStep::DeviceRequest)),
                        result = connector.request_saved_device(&accepted, label, self.allowed.clone()) => result,
                    }
                });
                if !self.is_allowed() {
                    *state = SessionState::Closed;
                    return problem("cancelled");
                }
                match result {
                    Ok(pairing) => match device_approval_challenge(&pairing) {
                        Ok(reply) => {
                            *state = SessionState::Pairing(pairing);
                            reply
                        }
                        Err(code) => problem(code),
                    },
                    Err((SessionError::SavedDeviceTrustRejected, step)) => {
                        if let Err(error) = connector.retain_qr_route(&accepted) {
                            return session_problem(error);
                        }
                        match vault.forget_rejected_device(&accepted) {
                            Ok(()) => connection_problem(
                                SessionError::SavedDeviceTrustRejected,
                                step,
                                None,
                            ),
                            Err(error) => vault_problem(error),
                        }
                    }
                    Err((error, step)) => connection_problem(error, step, None),
                }
            }
            Request::Poll {} => {
                let SessionState::Pairing(pairing) = &mut *state else {
                    return problem("invalid_state");
                };
                let result = self.runtime.block_on(async {
                    tokio::select! {
                        biased;
                        _ = self.pairing_cancelled() => Err(SessionError::Terminal),
                        result = pairing.poll(self.allowed.clone()) => result,
                    }
                });
                if !self.is_allowed() {
                    *state = SessionState::Closed;
                    return problem("cancelled");
                }
                match result {
                    Ok(PairingObservation::Renewed) => {
                        match pairing_challenge(pairing, "challenge_renewed") {
                            Ok(reply) => reply,
                            Err(code) => {
                                *state = SessionState::Closed;
                                problem(code)
                            }
                        }
                    }
                    Ok(PairingObservation::RenewalFailed) => {
                        *state = SessionState::Closed;
                        problem("qr_refresh_failed")
                    }
                    Ok(PairingObservation::State(
                        status @ (LoginStatus::Pending
                        | LoginStatus::Scanned
                        | LoginStatus::Approved),
                    )) => {
                        let Some((scan, approve)) = pairing.remaining_seconds() else {
                            *state = SessionState::Closed;
                            return problem("expired");
                        };
                        let (kind, remaining) = pairing_poll_status(
                            pairing.is_device_approval(),
                            status,
                            scan,
                            approve,
                        );
                        // A pending reply can land exactly at the scan
                        // deadline. Let the opted-in client make its one
                        // bounded expiry check; don't show an expired QR.
                        if remaining == 0
                            && !(status == LoginStatus::Pending && pairing.renewals_remaining() > 0)
                        {
                            *state = SessionState::Closed;
                            return problem("expired");
                        }
                        json!({"kind":kind, "pairingSeconds":remaining, "lanState":pairing.lan_state()})
                    }
                    Ok(PairingObservation::State(LoginStatus::Expired)) => {
                        *state = SessionState::Closed;
                        problem("expired")
                    }
                    Ok(_) => {
                        *state = SessionState::Closed;
                        problem("rejected")
                    }
                    Err(error) => {
                        if error != SessionError::TransportUnavailable {
                            *state = SessionState::Closed;
                        }
                        session_problem(error)
                    }
                }
            }
            Request::Finish {} => {
                if let Some(seed) = &self.discovery_seed {
                    return self.finish_direct_discovery(&mut state, seed);
                }
                let SessionState::Pairing(pairing) = &mut *state else {
                    return problem("invalid_state");
                };
                if let Some(previous) = pairing.saved_device().cloned() {
                    let reply = self.finish_saved_device(pairing, &previous);
                    return match reply {
                        Ok((session, account)) => {
                            *state = SessionState::Active(session);
                            json!({"kind":"connected","account":account,"savedLoginUpdated":true})
                        }
                        Err(reply) => {
                            *state = SessionState::Closed;
                            reply
                        }
                    };
                }
                let persistence = self
                    .remembered()
                    .map(|item| item.clone() as Arc<dyn wechat_protocol::AccountPersistence>);
                match self.runtime.block_on(pairing.finish(persistence)) {
                    Ok(PairingCompletion::Bound(mut session)) if self.is_allowed() => {
                        let Ok(account) = session.bound_account() else {
                            let _ = self.runtime.block_on(session.shutdown());
                            *state = SessionState::Closed;
                            return problem("account_mismatch");
                        };
                        let result = json!({"kind":"connected","account":account});
                        if self.direct_cdn {
                            session.enable_direct_cdn(self.allowed.clone());
                        }
                        *state = SessionState::Active(session);
                        result
                    }
                    Ok(PairingCompletion::Bound(session)) => {
                        let _ = self.runtime.block_on(session.shutdown());
                        *state = SessionState::Closed;
                        problem("cancelled")
                    }
                    Ok(PairingCompletion::DifferentAccount(id)) => {
                        *state = SessionState::Closed;
                        if !self.is_allowed() {
                            return problem("cancelled");
                        }
                        pairing_account_mismatch(self.direct_cdn, &id)
                    }
                    Ok(PairingCompletion::ExchangeFailed(failure)) => {
                        *state = SessionState::Closed;
                        if !self.is_allowed() {
                            return problem("cancelled");
                        }
                        let mut result = problem(failure.error);
                        result["pairingDiagnosticCode"] = json!(failure.code);
                        result
                    }
                    Err(error) => {
                        *state = SessionState::Closed;
                        session_problem(error)
                    }
                }
            }
            Request::AcceptDiscovered { account } => self.accept_discovery(&mut state, &account),
            Request::SavedStatus {} => {
                let Some(vault) = self.remembered() else {
                    return vault_problem(VaultError::Unavailable);
                };
                match vault.status() {
                    Ok(()) => json!({"kind":"saved"}),
                    Err(VaultError::Missing) => json!({"kind":"not_saved"}),
                    Err(VaultError::Invalid) if self.direct_cdn => match vault.forget() {
                        Ok(()) => vault_problem(VaultError::Invalid),
                        Err(error) => vault_problem(error),
                    },
                    Err(error) => vault_problem(error),
                }
            }
            Request::Remember {} => {
                let Some(vault) = self.remembered() else {
                    return vault_problem(VaultError::Unavailable);
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match session.remember(vault) {
                    Ok(()) => json!({"kind":"saved"}),
                    Err(error) => vault_problem(error),
                }
            }
            Request::Forget {} => {
                let Some(vault) = self.remembered() else {
                    return vault_problem(VaultError::Unavailable);
                };
                match vault.forget() {
                    Ok(()) => json!({"kind":"not_saved"}),
                    Err(error) => vault_problem(error),
                }
            }
            Request::Resume { cursor, .. } => {
                let Some(vault) = self.remembered() else {
                    return vault_problem(VaultError::Unavailable);
                };
                if !matches!(&*state, SessionState::Ready(_, _)) {
                    return problem("invalid_state");
                }
                let accepted = match vault.load() {
                    Ok(state) => state,
                    Err(VaultError::Invalid) if self.direct_cdn => {
                        return match vault.forget() {
                            Ok(()) => vault_problem(VaultError::Invalid),
                            Err(error) => vault_problem(error),
                        };
                    }
                    Err(error) => return vault_problem(error),
                };
                let SessionState::Ready(mut connector, label) =
                    std::mem::replace(&mut *state, SessionState::Closed)
                else {
                    return problem("invalid_state");
                };
                if let Err(error) = vault.enable_updates() {
                    return vault_problem(error);
                }
                match self.runtime.block_on(connector.resume(
                    accepted,
                    &label,
                    vault.clone(),
                    self.allowed.clone(),
                    &cursor,
                    self.direct_cdn,
                )) {
                    Ok((mut session, session_renewed)) if self.is_allowed() => {
                        let Ok(account) = session.bound_account() else {
                            let _ = self.runtime.block_on(session.shutdown());
                            return problem("account_mismatch");
                        };
                        let result = if session_renewed {
                            json!({"kind":"connected","account":account,"sessionRenewed":true})
                        } else {
                            json!({"kind":"connected","account":account})
                        };
                        if self.direct_cdn {
                            session.enable_direct_cdn(self.allowed.clone());
                        }
                        *state = SessionState::Active(session);
                        result
                    }
                    Ok((session, _)) => {
                        let _ = self.runtime.block_on(session.shutdown());
                        problem("cancelled")
                    }
                    Err((
                        SessionError::ServiceRequiresApproval,
                        step @ ConnectionStep::RestoreRenew,
                    )) if self.direct_cdn => {
                        if !self.is_allowed() {
                            return problem("cancelled");
                        }
                        *state = SessionState::Ready(connector, label);
                        connection_problem(
                            SessionError::ServiceRequiresApproval,
                            step,
                            Some("saved_device_approval_required"),
                        )
                    }
                    Err((SessionError::ServiceRequiresApproval, _)) if !self.direct_cdn => {
                        if let Err(error) = vault.forget() {
                            return vault_problem(error);
                        }
                        problem("approval_required")
                    }
                    Err((error, step)) => {
                        // A temporary failure must leave the exact same route,
                        // device and vault available for a bounded resume.
                        if self.is_allowed() && matches!(error, SessionError::TransportUnavailable)
                        {
                            *state = SessionState::Ready(connector, label);
                        }
                        if self.direct_cdn {
                            connection_problem(error, step, None)
                        } else {
                            session_problem(error)
                        }
                    }
                }
            }
            Request::RenewRejected { account } | Request::RenewScheduled { account } => {
                let SessionState::Active(session) = &*state else { return problem("invalid_state") };
                if !self.direct_cdn || session.bound_account() != Ok(account.as_str()) {
                    return problem("account_mismatch");
                }
                let Some(vault) = self.remembered() else { return problem("vault_missing") };
                let label = self.active_label();
                let result = self.runtime.block_on(async {
                    tokio::select! {
                        biased;
                        _ = self.pairing_cancelled() => "stale",
                        result = session.renew_rejected(vault, &label, self.allowed.clone()) => result,
                    }
                });
                json!({"kind":"renewal","account":account,"renewalResult":result})
            }
            Request::Logout { account, operation } => self.logout(&mut state, &account, &operation),
            Request::AnswerCall {
                generation,
                account,
                id,
                caller,
                video,
            } => {
                use crate::call_voice::Phase;
                if !valid_call_id(&id) || caller.is_empty() || caller.len() > 128 {
                    return problem("invalid_request");
                }
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let phase = self.foreground.launch_call_permit(generation).map_or(
                    Phase::NotSubmitted,
                    |scope| {
                        session.answer_voice(
                            generation,
                            &account,
                            &id,
                            &caller,
                            video,
                            self.allowed.clone(),
                            scope,
                            self.call_relays.clone(),
                        )
                    },
                );
                json!({"kind":"voice_call","voiceCall":{"id":id,"phase":phase}})
            }
            Request::JoinConference {
                generation,
                account,
                id,
                group,
                caller,
                video,
            } => {
                use crate::call_voice::Phase;
                if !valid_call_id(&id) || group.len() > 128 || caller.len() > 128 {
                    return problem("invalid_request");
                }
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let phase = self.foreground.launch_call_permit(generation).map_or(
                    Phase::NotSubmitted,
                    |scope| {
                        session.join_conference(
                            generation,
                            &account,
                            &id,
                            &group,
                            &caller,
                            video,
                            self.allowed.clone(),
                            scope,
                            self.call_relays.clone(),
                        )
                    },
                );
                json!({"kind":"voice_call","voiceCall":{"id":id,"phase":phase}})
            }
            Request::CreateConference {
                generation,
                account,
                id,
                group,
                invitees,
                created_at,
                video,
            } => {
                use crate::call_voice::Phase;
                if !valid_call_id(&id) {
                    return problem("invalid_request");
                }
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let phase = self.foreground.launch_call_permit(generation).map_or(
                    Phase::NotSubmitted,
                    |scope| {
                        session.create_conference(
                            generation,
                            &account,
                            &id,
                            &group,
                            invitees,
                            created_at,
                            video,
                            self.allowed.clone(),
                            scope,
                            self.call_relays.clone(),
                        )
                    },
                );
                json!({"kind":"voice_call","voiceCall":{"id":id,"phase":phase}})
            }
            Request::InviteConferenceMembers {
                generation,
                account,
                call_id,
                id,
                group,
                invitees,
                created_at,
            } => {
                if !valid_call_id(&id) || !valid_call_id(&call_id) {
                    return problem("invalid_request");
                }
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let queued = self.allowed.load(Ordering::Acquire)
                    && self.foreground.permit(generation).is_some()
                    && crate::call_notifications::unix_seconds().is_some_and(|now| {
                        created_at > 0 && created_at <= now && now - created_at <= 15
                    })
                    && session.invite_conference_members(
                        generation, &account, &call_id, id, &group, invitees,
                    );
                json!({"kind": if queued {"conference_invite_queued"} else {"conference_invite_not_submitted"}})
            }
            Request::DialVoiceCall {
                generation,
                account,
                id,
                peer,
                confirmed_peer,
                created_at,
                video,
            } => {
                use crate::call_voice::Phase;
                if !valid_call_id(&id) {
                    return problem("invalid_request");
                }
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                // The foreground account is already QR-authorized. Bind the
                // existing per-installation operation fence even before its
                // first foreground message page.
                if let Some(installation) = self.installation {
                    session.bind_call_installation(installation);
                }
                let result = self.foreground.launch_call_permit(generation).map_or(
                    Err("CALL-FOREGROUND"),
                    |scope| {
                        session.dial_voice(
                            generation,
                            &account,
                            &id,
                            &peer,
                            &confirmed_peer,
                            created_at,
                            video,
                            self.allowed.clone(),
                            scope,
                            self.call_relays.clone(),
                        )
                    },
                );
                let phase = if result.is_ok() {
                    Phase::Connecting
                } else {
                    Phase::NotSubmitted
                };
                json!({"kind":"voice_call","voiceCall":{"id":id,"phase":phase,"diagnostic":result.err()}})
            }
            Request::VoiceCallState { generation, id } => {
                if !valid_call_id(&id) || !self.foreground.may_observe_call(generation, &id) {
                    return problem("cancelled");
                }
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let Some(call) = session.voice_call(&id, generation) else {
                    return if session.prepared_offer_ended(&id, generation) {
                        json!({"kind":"ringing_ended"})
                    } else {
                        problem("invalid_state")
                    };
                };
                json!({"kind":"voice_call","voiceCall":{"id":id,"phase":call.phase(),"diagnostic":call.diagnostic(),
                    "invitationSummary":call.invitation_summary(), "inviteResult":call.invite_result(),
                    "roster":call.roster(), "terminalReceipt":call.terminal_receipt(), "peerOutcome":call.peer_outcome()}})
            }
            Request::EndVoiceCall { generation, id } => {
                if !valid_call_id(&id) {
                    return problem("invalid_request");
                }
                if self.foreground.call_only() && !self.foreground.may_observe_call(generation, &id)
                {
                    return problem("cancelled");
                }
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let Some(call) = session.voice_call(&id, generation) else {
                    return problem("invalid_state");
                };
                call.stop();
                json!({"kind":"voice_call","voiceCall":{"id":id,"phase":call.phase(), "terminalReceipt":call.terminal_receipt()}})
            }
            Request::DeclineCall {
                generation,
                account,
                id,
                caller,
                video,
            } => {
                use crate::call_signaling::DeclineOutcome;
                if id.len() != 64
                    || !id
                        .bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
                    || caller.is_empty()
                    || caller.len() > 128
                {
                    return problem("invalid_request");
                }
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let result = self.foreground.permit(generation).map_or(
                    DeclineOutcome::NotSubmitted,
                    |scope| {
                        session.decline_incoming(
                            &self.runtime,
                            generation,
                            &account,
                            &id,
                            &caller,
                            video,
                            self.allowed.clone(),
                            scope,
                            self.call_relays.uses_restored_phone_session(),
                        )
                    },
                );
                json!({"kind":"decline_call","callDecline":{ "account":account, "id":id, "caller":caller, "outcome":result, "video":video }})
            }
            Request::Sync { cursor } => self.sync(
                &mut state,
                &cursor,
                scene_read.as_ref().map(|read| read.1.clone()),
                None,
                false,
                false,
            ),
            Request::ForegroundSync {
                generation,
                cursor,
                recover_short,
            } => {
                let Some((scope, started_at)) = self.foreground.sync_permit(generation) else {
                    return problem("cancelled");
                };
                self.sync(
                    &mut state,
                    &cursor,
                    Some(scope),
                    Some((generation, started_at)),
                    false,
                    recover_short,
                )
            }
            Request::PassiveSync { generation, cursor } => {
                let Some(scope) = self.foreground.passive_permit(generation) else {
                    return problem("cancelled");
                };
                self.sync(
                    &mut state,
                    &cursor,
                    Some(scope),
                    Some((generation, None)),
                    true,
                    false,
                )
            }
            Request::ForegroundHeartbeat { generation, cursor } => {
                let Some((scope, mut stop, listening)) =
                    self.foreground.heartbeat_scope(generation)
                else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                if listening {
                    return json!({"kind":"heartbeat_not_needed"});
                }
                let result = self.runtime.block_on(async {
                    tokio::select! {
                        biased;
                        _ = stop.changed() => Err(SessionError::Terminal),
                        beat = session.inbox_heartbeat(&cursor, self.allowed.clone(), scope.clone()) => beat,
                    }
                });
                if !self.is_allowed() || !scope.load(Ordering::Acquire) {
                    return problem("cancelled");
                }
                match result {
                    Ok(heartbeat) => json!({"kind":"heartbeat","heartbeat":heartbeat}),
                    Err(error) => session_problem(error),
                }
            }
            Request::ContactChanges {
                generation,
                contact_cursor,
                message_cursor,
                continuation,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let Some(cursor) = crate::contact_changes::cursor(&contact_cursor) else {
                    return problem("invalid_page");
                };
                let Some((scene, notify)) = self.foreground.contact_page(&scope, continuation)
                else {
                    return problem("cancelled");
                };
                let result = self.runtime.block_on(session.contact_changes(
                    &cursor,
                    &message_cursor,
                    scene,
                    notify,
                    self.allowed.clone(),
                    scope.clone(),
                ));
                if result.is_err() && !continuation {
                    self.foreground.retry_contact_page(&scope);
                }
                if !scope.load(Ordering::Acquire) {
                    return problem("cancelled");
                }
                self.read_result(result, "contact_changes")
            }
            Request::ContactChangeLookup { generation, peer } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let result = self.runtime.block_on(session.contact_change_observation(
                    &peer,
                    self.allowed.clone(),
                    scope.clone(),
                ));
                if !scope.load(Ordering::Acquire) {
                    return problem("cancelled");
                }
                self.read_result(result, "contact_observation")
            }
            Request::StartPush { generation, cursor } => {
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let client = match session.push_client() {
                    Ok(client) => client,
                    Err(error) => return session_problem(error),
                };
                match self
                    .foreground
                    .start(generation, cursor, client, self.allowed.clone())
                {
                    Ok(()) => json!({"kind":"push_started"}),
                    Err(error) => push_problem(error),
                }
            }
            Request::PushSnapshot { generation, cursor } => {
                if !matches!(*state, SessionState::Active(_)) {
                    return problem("invalid_state");
                }
                match self.foreground.snapshot(generation, cursor) {
                    Ok(snapshot) => json!({"kind":"push_snapshot","push":snapshot}),
                    Err(error) => push_problem(error),
                }
            }
            Request::Directory {
                contacts,
                rooms,
                generation,
            } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let Some(read) = scene_read.as_ref() else {
                    return problem("cancelled");
                };
                let scene = read.1.clone();
                let scope = match generation {
                    Some(generation) => match self.foreground.permit(generation) {
                        Some(permit) => Some(permit),
                        None => return problem("cancelled"),
                    },
                    None => None,
                };
                let allowed = self.allowed.clone();
                let current = move || {
                    allowed.load(Ordering::Acquire)
                        && scene.load(Ordering::Acquire)
                        && scope
                            .as_ref()
                            .is_none_or(|permit| permit.load(Ordering::Acquire))
                };
                let result =
                    self.runtime
                        .block_on(session.directory_page(contacts, rooms, current.clone()));
                if !current() {
                    return problem("cancelled");
                }
                self.read_result(result, "directory")
            }
            Request::SyncOpenImContacts {
                generation,
                options,
                message_cursor,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                self.runtime
                    .block_on(session.sync_openim_contacts(
                        &message_cursor,
                        options,
                        self.allowed.clone(),
                        scope,
                    ))
                    .unwrap_or_else(session_problem)
            }
            Request::CreateChatroom { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let result = self
                    .runtime
                    .block_on(session.create_chatroom(intent, self.allowed.clone()));
                json!({"kind":"group_creation","groupCreation":result})
            }
            Request::NotifyConversationRead { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let outcome = self
                    .runtime
                    .block_on(session.notify_conversation_read(intent, self.allowed.clone()));
                json!({"kind":"conversation_read","readOutcome":outcome})
            }
            Request::OpenThreadPreferences { thread } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.read_result(
                    self.runtime
                        .block_on(session.open_thread_preferences(&thread, self.allowed.clone())),
                    "threadPreferences",
                )
            }
            Request::EditThreadPreference { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let result = self
                    .runtime
                    .block_on(session.edit_thread_preference(intent, self.allowed.clone()));
                json!({"kind":"thread_preference_outcome","threadPreferenceOutcome":result})
            }
            Request::OpenGroupManagement {
                room,
                check_departure,
            } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.read_result(
                    self.runtime.block_on(session.open_group_management(
                        &room,
                        check_departure,
                        self.allowed.clone(),
                    )),
                    "groupManagement",
                )
            }
            Request::EditGroup { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let result = self
                    .runtime
                    .block_on(session.edit_group(intent, self.allowed.clone()));
                json!({"kind":"group_edit","groupEdit":result})
            }
            Request::GroupQrCode { generation, room } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                self.read_result(
                    self.runtime
                        .block_on(session.group_qrcode(&room, self.allowed.clone(), scope)),
                    "groupQRCode",
                )
            }
            Request::MobileFeature {
                generation,
                feature,
                params,
            } => {
                let cmd = match crate::mobile_features::decode_mobile_command(&feature, params) {
                    Ok(cmd) => cmd,
                    Err(err) => return session_problem(err),
                };
                if matches!(
                    cmd,
                    crate::mobile_features::MobileFeatureCommand::MigrationInspectQr { .. }
                ) {
                    if let crate::mobile_features::MobileFeatureCommand::MigrationInspectQr {
                        raw_uri,
                    } = cmd
                    {
                        let summary = wechat_ext_compat::ecosystem_ext::inspect_migration_qr(&raw_uri);
                        return json!({"kind": "mobileFeature", "mobileFeature": {"migrationQr": summary}});
                    }
                }
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                if let crate::mobile_features::MobileFeatureCommand::MigrationResolveQr { raw_uri } = cmd {
                    return match self.runtime.block_on(session.resolve_migration_qr_guarded(
                        &raw_uri,
                        self.allowed.clone(),
                        scope,
                    )) {
                        Ok(resolved) if self.is_allowed() => {
                            let info = self.migration.store_resolved(resolved);
                            json!({"kind": "mobileFeature", "mobileFeature": {"migrationConnectInfo": info}})
                        }
                        Ok(_) => problem("cancelled"),
                        Err(crate::mobile_features::MobileFeatureError::Session(err)) => {
                            session_problem(err)
                        }
                        Err(crate::mobile_features::MobileFeatureError::Detail(msg)) => {
                            problem(&msg)
                        }
                    };
                }
                if let crate::mobile_features::MobileFeatureCommand::MigrationAcceptMobile {
                    phone_ip,
                    contact_name: _,
                    scene,
                    pc_name,
                    wifi_name,
                    local_ips,
                    staging_dir,
                } = cmd
                {
                    let (listener, addrs) = match self.runtime.block_on(
                        crate::chat_migration::bind_local_migration_listener(&phone_ip, &local_ips),
                    ) {
                        Ok(pair) => pair,
                        Err(err) => return problem(&err.to_string()),
                    };
                    let effective_scene = if scene == 0 { 100 } else { scene };
                    return match self.runtime.block_on(session.create_migration_server_guarded(
                        &addrs,
                        &pc_name,
                        &wifi_name,
                        effective_scene,
                        self.allowed.clone(),
                        scope,
                    )) {
                        Ok(created) if self.is_allowed() => {
                            let ticket = crate::chat_migration::MigrationTicket {
                                id: created.id,
                                key: created.key,
                                hello: zeroize::Zeroizing::new(created.hello),
                                ok: zeroize::Zeroizing::new(created.ok),
                                endpoints: addrs,
                                pc_name,
                                pc_acct_name: created.own_account.clone(),
                                wifi_name,
                                estimated_bytes: 0,
                                encry_flag: created.encry_flag,
                                own_account: created.own_account,
                            };
                            match self.migration.start_server_import(
                                self.runtime.handle(),
                                listener,
                                ticket,
                                std::path::PathBuf::from(staging_dir),
                                &phone_ip,
                                effective_scene,
                            ) {
                                Ok(info) => {
                                    json!({"kind": "mobileFeature", "mobileFeature": {"migrationConnectInfo": info}})
                                }
                                Err(err) => problem(&err.to_string()),
                            }
                        }
                        Ok(_) => problem("cancelled"),
                        Err(crate::mobile_features::MobileFeatureError::Session(err)) => {
                            session_problem(err)
                        }
                        Err(crate::mobile_features::MobileFeatureError::Detail(msg)) => {
                            problem(&msg)
                        }
                    };
                }
                if let crate::mobile_features::MobileFeatureCommand::MigrationNotifyStop {
                    code,
                    server_id,
                } = cmd
                {
                    let effective_code = if code == 20 { 20 } else { 19 };
                    let effective_sid = if server_id.trim().is_empty() {
                        self.migration.active_server_id()
                    } else {
                        Some(server_id)
                    };
                    self.migration.cancel();
                    return match self.runtime.block_on(session.send_migration_stop_notify_guarded(
                        effective_code,
                        effective_sid.as_deref(),
                        self.allowed.clone(),
                        scope,
                    )) {
                        Ok(()) if self.is_allowed() => {
                            json!({"kind": "mobileFeature", "mobileFeature": {"ok": true}})
                        }
                        Ok(_) => problem("cancelled"),
                        Err(crate::mobile_features::MobileFeatureError::Session(err)) => {
                            session_problem(err)
                        }
                        Err(crate::mobile_features::MobileFeatureError::Detail(msg)) => {
                            problem(&msg)
                        }
                    };
                }
                match self.runtime.block_on(session.run_mobile_feature(
                    cmd,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(value) if self.is_allowed() => {
                        json!({"kind": "mobileFeature", "mobileFeature": value})
                    }
                    Ok(_) => problem("cancelled"),
                    Err(crate::mobile_features::MobileFeatureError::Session(err)) => {
                        session_problem(err)
                    }
                    Err(crate::mobile_features::MobileFeatureError::Detail(msg)) => {
                        problem(&msg)
                    }
                }
            }
            Request::SetGroupRemark {
                generation,
                room,
                remark,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.set_group_remark(
                    &room,
                    &remark,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(value) => json!({
                        "kind": "group_remark_set",
                        "accepted": value["accepted"],
                        "groupRemark": value["remark"],
                    }),
                    Err(error) => session_problem(error),
                }
            }
            Request::SetGroupSavedToContacts {
                generation,
                room,
                saved,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.set_group_saved_to_contacts(
                    &room,
                    saved,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(value) => json!({
                        "kind": "group_saved_set",
                        "accepted": value["accepted"],
                        "saved": value["saved"],
                    }),
                    Err(error) => session_problem(error),
                }
            }
            Request::OpenContactRemoval { peer } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.read_result(
                    self.runtime
                        .block_on(session.open_contact_removal(&peer, self.allowed.clone())),
                    "contactRemoval",
                )
            }
            Request::SubmitContactRemoval { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let result = self
                    .runtime
                    .block_on(session.submit_contact_removal(intent, self.allowed.clone()));
                json!({"kind":"removal_outcome","removalOutcome":result})
            }
            Request::OpenContactPrivacy { peer } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.read_result(
                    self.runtime
                        .block_on(session.open_contact_privacy(&peer, self.allowed.clone())),
                    "contactPrivacy",
                )
            }
            Request::SubmitContactPrivacy { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let result = self
                    .runtime
                    .block_on(session.submit_contact_privacy(intent, self.allowed.clone()));
                json!({"kind":"privacy_outcome","privacyOutcome":result})
            }
            Request::OpenRemark { peer } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.read_result(
                    self.runtime
                        .block_on(session.open_remark(&peer, self.allowed.clone())),
                    "remark",
                )
            }
            Request::SubmitRemark { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let result = self
                    .runtime
                    .block_on(session.submit_remark(intent, self.allowed.clone()));
                json!({"kind":"remark_outcome","remarkOutcome":result})
            }
            Request::MomentsRecord {
                generation,
                id,
                record,
            } => {
                if id != "cursor"
                    && (id.len() > 20
                        || id
                            .parse::<u64>()
                            .ok()
                            .filter(|n| *n > 0 && n.to_string() == id)
                            .is_none())
                {
                    return problem("invalid_archive_record");
                }
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let current = || {
                    self.is_allowed()
                        && scope.load(Ordering::Acquire)
                        && scene_read
                            .as_ref()
                            .is_some_and(|r| r.1.load(Ordering::Acquire))
                };
                if !current() {
                    return problem("cancelled");
                }
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let Some(vault) = self.vault.as_ref().or_else(|| self.discovery_vault.get()) else {
                    return problem("storage_unavailable");
                };
                let Ok(key) = vault.moments_key(session.moments_account()) else {
                    return problem("storage_unavailable");
                };
                let aad = format!("moments-record-v1\0{}\0{}", session.moments_account(), id);
                let work = (|| -> anyhow::Result<Value> {
                    if let Some(record) = record {
                        anyhow::ensure!(record.len() <= 1500000, "Record limit");
                        let sealed = STANDARD.decode(record)?;
                        anyhow::ensure!(sealed.len() >= 28, "Invalid archive record");
                        let plain = zeroize::Zeroizing::new(wechat_protocol::crypto::gcm_open(
                            &key,
                            &sealed[..12],
                            aad.as_bytes(),
                            &sealed[12..sealed.len() - 16],
                            &sealed[sealed.len() - 16..],
                        )?);
                        anyhow::ensure!(current(), "Cancelled");
                        let restored = session
                            .restore_moments_record(&id, &plain)
                            .map_err(|_| anyhow::anyhow!("Invalid archive record"))?;
                        Ok(
                            json!({"kind":"moments_restored","account":session.moments_account(),"momentPost":restored}),
                        )
                    } else {
                        let plain = zeroize::Zeroizing::new(
                            session
                                .moments_record(&id)
                                .map_err(|_| anyhow::anyhow!("Invalid archive record"))?,
                        );
                        let iv = wechat_protocol::crypto::random::<12>()?;
                        let (cipher, tag) =
                            wechat_protocol::crypto::gcm_seal(&key, &iv, aad.as_bytes(), &plain)?;
                        let mut sealed = iv.to_vec();
                        sealed.extend(cipher);
                        sealed.extend(tag);
                        Ok(
                            json!({"kind":"moments_record","account":session.moments_account(),"momentsRecord":STANDARD.encode(sealed)}),
                        )
                    }
                })();
                if !current() {
                    return problem("cancelled");
                }
                work.unwrap_or_else(|_| problem("invalid_archive_record"))
            }
            Request::CloudFavoriteCatalog {
                generation,
                account,
                request,
            } => {
                let Some((scope, foreground)) = self.foreground.interactive_permit(generation)
                else {
                    return problem("cancelled");
                };
                let Some(scene) = scene_read.as_ref().map(|r| r.1.clone()) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.cloud_favorite_catalog(
                    &account,
                    request,
                    self.allowed.clone(),
                    scope,
                    foreground,
                    scene,
                )) {
                    Ok(reply) => reply,
                    Err(error) => session_problem(error),
                }
            }
            Request::CloudFavoriteDetail {
                generation,
                account,
                id,
                verify_favorite_save,
            } => {
                if verify_favorite_save.as_ref().is_some_and(|token| {
                    token.len() != 32
                        || !token
                            .bytes()
                            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
                }) {
                    return problem("invalid_request");
                }
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let scene_scope = scene_read
                    .as_ref()
                    .map(|r| r.1.clone())
                    .unwrap_or_else(|| scope.clone());
                match self.runtime.block_on(session.cloud_favorite_detail(
                    &account,
                    id,
                    verify_favorite_save.as_deref(),
                    self.allowed.clone(),
                    scope,
                    scene_scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::CloudFavoriteTagIndex {
                generation,
                account,
                targets,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let scene_scope = scene_read
                    .as_ref()
                    .map(|r| r.1.clone())
                    .unwrap_or_else(|| scope.clone());
                match self.runtime.block_on(session.cloud_favorite_tag_index(
                    &account,
                    targets,
                    self.allowed.clone(),
                    scope,
                    scene_scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::CloudFavoriteWrite {
                generation,
                account,
                command,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let scene_scope = scene_read
                    .as_ref()
                    .map(|r| r.1.clone())
                    .unwrap_or_else(|| scope.clone());
                match self.runtime.block_on(session.cloud_favorite_write(
                    &account,
                    command,
                    self.allowed.clone(),
                    scope,
                    scene_scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::CloudFavoritesPage {
                generation,
                account,
                cursor,
                include_quota,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let scene_scope = scene_read
                    .as_ref()
                    .map(|r| r.1.clone())
                    .unwrap_or_else(|| scope.clone());
                match self.runtime.block_on(session.favorites_cloud_page(
                    &account,
                    &cursor,
                    include_quota,
                    self.allowed.clone(),
                    scope,
                    scene_scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::MomentsFeed { generation, mode } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let scene_scope = scene_read
                    .as_ref()
                    .map(|r| r.1.clone())
                    .unwrap_or_else(|| scope.clone());
                match self.runtime.block_on(session.moments_feed(
                    &mode,
                    self.allowed.clone(),
                    scope,
                    scene_scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::MomentsUserPage {
                generation,
                username,
                max_id,
                md5,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let scene_scope = scene_read
                    .as_ref()
                    .map(|r| r.1.clone())
                    .unwrap_or_else(|| scope.clone());
                match self.runtime.block_on(session.moments_user_page(
                    username,
                    max_id,
                    md5,
                    self.allowed.clone(),
                    scope,
                    scene_scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::MomentNoticesRead {
                generation,
                account,
                through,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.runtime
                    .block_on(session.read_moment_notices(
                        &account,
                        through,
                        self.allowed.clone(),
                        scope,
                    ))
                    .unwrap_or_else(session_problem)
            }
            Request::MomentsSync { generation, key } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let scene_scope = scene_read
                    .as_ref()
                    .map(|r| r.1.clone())
                    .unwrap_or_else(|| scope.clone());
                match self.runtime.block_on(session.moments_sync(
                    key,
                    self.allowed.clone(),
                    scope,
                    scene_scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::SendPat {
                generation,
                chat_username,
                patted_username,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.send_pat(
                    chat_username,
                    patted_username,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::SendGroupNote {
                generation,
                chat_username,
                title,
                entries,
                format,
                extra,
                note_id,
                author,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.send_group_note(
                    chat_username,
                    title,
                    entries,
                    format,
                    extra,
                    note_id,
                    author,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::SendForwardText { generation, draft } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.send_forward_text(
                    draft,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(e) => session_problem(e),
                }
            }
            Request::SendSavedRichForward { generation, draft }
            | Request::SendSavedRecordForward { generation, draft }
            | Request::SendSavedCardForward { generation, draft } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.send_reviewed_forward(
                    draft,
                    true,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::SendCombinedForward { generation, draft } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.send_reviewed_forward(
                    draft,
                    false,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::SendContactCard {
                generation,
                recipient,
                contact_username,
                nickname_hint,
                client_id,
                created_at,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.send_contact_card(
                    recipient,
                    contact_username,
                    nickname_hint,
                    client_id,
                    created_at,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::PrepareCardFriend {
                generation,
                peer,
                message_id,
                packet,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.prepare_card_friend(
                    peer,
                    message_id,
                    packet,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::RedPacket {
                generation,
                account,
                peer,
                message_id,
                packet,
                payment_key,
                command,
            } => {
                let Some((scope, foreground)) = self.foreground.interactive_permit(generation)
                else {
                    return problem("cancelled");
                };
                let Some(scene) = scene_read.as_ref().map(|r| r.1.clone()) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.red_packet_rpc(
                    account,
                    peer,
                    message_id,
                    packet,
                    payment_key,
                    command,
                    [self.allowed.clone(), scope, foreground, scene],
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::TransferQuery {
                generation,
                peer,
                message_id,
                packet,
                signing_key,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.transfer_rpc(
                    "query",
                    peer,
                    message_id,
                    packet,
                    signing_key,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::TransferAction {
                generation,
                peer,
                message_id,
                packet,
                op,
                signing_key,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.transfer_rpc(
                    &op,
                    peer,
                    message_id,
                    packet,
                    signing_key,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::LoadForwardedMedia {
                generation,
                peer,
                message_id,
                packet,
                item_path,
                thumbnail,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.load_forwarded_media(
                    peer,
                    message_id,
                    packet,
                    item_path,
                    thumbnail,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::LoadForwardedAvatar { generation, url } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(session.load_forwarded_avatar(
                    url,
                    self.allowed.clone(),
                    scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::MomentsDetail { generation, post } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let scene_scope = scene_read
                    .as_ref()
                    .map(|r| r.1.clone())
                    .unwrap_or_else(|| scope.clone());
                match self.runtime.block_on(session.moments_detail(
                    post,
                    self.allowed.clone(),
                    scope,
                    scene_scope,
                )) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::MomentRawXml { generation, post } => {
                if self.foreground.permit(generation).is_none() {
                    return problem("cancelled");
                }
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match session.moment_raw_xml(&post) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::MediaGroupInfo {
                generation,
                packets,
            } => {
                if self.foreground.permit(generation).is_none() {
                    return problem("cancelled");
                }
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                session.media_group_info(&packets)
            }
            Request::MomentsSubmit { generation, intent } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let scene_scope = scene_read
                    .as_ref()
                    .map(|r| r.1.clone())
                    .unwrap_or_else(|| scope.clone());
                self.runtime.block_on(session.moments_submit(
                    intent,
                    self.allowed.clone(),
                    scope,
                    scene_scope,
                ))
            }
            Request::MomentsPublish { generation, intent } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let scene_scope = scene_read
                    .as_ref()
                    .map(|r| r.1.clone())
                    .unwrap_or_else(|| scope.clone());
                self.runtime.block_on(session.moments_publish(
                    *intent,
                    &[],
                    self.allowed.clone(),
                    scope,
                    scene_scope,
                    None,
                ))
            }
            Request::MomentsForget { generation, id } => {
                if self.foreground.permit(generation).is_none() {
                    return problem("cancelled");
                }
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                match session.moments_forget(&id) {
                    Ok(v) => v,
                    Err(error) => session_problem(error),
                }
            }
            Request::DirectoryTools {
                generation,
                account,
                peer,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.runtime
                    .block_on(session.open_directory_tools(
                        &account,
                        &peer,
                        self.allowed.clone(),
                        scope,
                    ))
                    .unwrap_or_else(session_problem)
            }
            Request::EditDirectory { generation, intent } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.runtime
                    .block_on(session.edit_directory(intent, self.allowed.clone(), scope))
            }
            Request::ContactLabels { generation } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(8),
                        session.contact_labels(self.allowed.clone(), scope.clone()),
                    )
                    .await
                }) {
                    Ok(Ok(labels)) if self.is_allowed() && scope.load(Ordering::Acquire) => {
                        json!({"kind":"contact_labels","account":session.moments_account(),"labels":labels})
                    }
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("busy"),
                }
            }
            Request::WebA8Key {
                generation,
                url,
                scene,
                reason,
                friend_username,
                referer,
                cookie_base64,
                platform,
                language,
            } => {
                use base64::Engine as _;
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let mut req =
                    wechat_ext_compat::webview_a8key::WebA8KeyRequest::new(url, scene, reason);
                req.friend_username = friend_username.filter(|v| !v.is_empty());
                req.referer = referer.filter(|v| !v.is_empty());
                if let Some(encoded) = cookie_base64.filter(|v| !v.is_empty()) {
                    match base64::engine::general_purpose::STANDARD.decode(encoded) {
                        Ok(bytes) => req.cookie = Some(bytes),
                        Err(_) => return problem("invalid_request"),
                    }
                }
                if let Some(language) = language {
                    req.language = language;
                }
                let platform = platform.unwrap_or_else(|| "ios".to_owned());
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(10),
                        session.resolve_web_a8key(
                            req,
                            platform,
                            self.allowed.clone(),
                            scope.clone(),
                        ),
                    )
                    .await
                }) {
                    Ok(Ok(reply)) if self.is_allowed() && scope.load(Ordering::Acquire) => reply,
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("timeout"),
                }
            }
            Request::MiniProgramLaunch {
                generation,
                launch,
                cache_dir,
                launch_id,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let prepared = match session.prepare_miniprogram_launch(
                    launch,
                    cache_dir,
                    &self.allowed,
                    &scope,
                ) {
                    Ok(p) => p,
                    Err(error) => return session_problem(error),
                };
                drop(state);
                self.run_miniprogram_launch_prepared(prepared, launch_id, scope)
            }
            Request::MiniProgramLaunchProgress {
                generation,
                launch_id,
            } => self.read_miniprogram_launch_progress(generation, &launch_id),
            Request::MiniProgramAsset {
                generation,
                session_id,
                path,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(10),
                        session.miniprogram_asset(&session_id, &path),
                    )
                    .await
                }) {
                    Ok(Ok(reply)) if self.is_allowed() && scope.load(Ordering::Acquire) => reply,
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("timeout"),
                }
            }
            Request::MiniProgramBridge {
                generation,
                session_id,
                method,
                params,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(20),
                        session.miniprogram_bridge(
                            &session_id,
                            &method,
                            &params,
                            self.allowed.clone(),
                            scope.clone(),
                        ),
                    )
                    .await
                }) {
                    Ok(Ok(reply)) if self.is_allowed() && scope.load(Ordering::Acquire) => reply,
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("timeout"),
                }
            }
            Request::MiniProgramUsageList {
                generation,
                history_count,
                cache_dir,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(20),
                        session.miniprogram_usage_list(
                            history_count.unwrap_or(20),
                            cache_dir,
                            self.allowed.clone(),
                            scope.clone(),
                        ),
                    )
                    .await
                }) {
                    Ok(Ok(reply)) if self.is_allowed() && scope.load(Ordering::Acquire) => reply,
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("timeout"),
                }
            }
            Request::MiniProgramAttrLookup {
                generation,
                app_id,
                username,
                cache_dir,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(12),
                        session.miniprogram_attr_lookup(
                            app_id,
                            username,
                            cache_dir,
                            self.allowed.clone(),
                            scope.clone(),
                        ),
                    )
                    .await
                }) {
                    Ok(Ok(reply)) if self.is_allowed() && scope.load(Ordering::Acquire) => reply,
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("timeout"),
                }
            }
            Request::MiniProgramAttrBatch {
                generation,
                items,
                cache_dir,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let pairs = items
                    .into_iter()
                    .map(|item| (item.app_id, item.username))
                    .collect();
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(15),
                        session.miniprogram_attr_batch(
                            pairs,
                            cache_dir,
                            self.allowed.clone(),
                            scope.clone(),
                        ),
                    )
                    .await
                }) {
                    Ok(Ok(reply)) if self.is_allowed() && scope.load(Ordering::Acquire) => reply,
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("timeout"),
                }
            }
            Request::MiniProgramSearch {
                generation,
                query,
                offset,
                search_id,
                session_id,
                cache_dir,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(15),
                        session.miniprogram_search(
                            query,
                            offset,
                            search_id,
                            session_id,
                            cache_dir,
                            self.allowed.clone(),
                            scope.clone(),
                        ),
                    )
                    .await
                }) {
                    Ok(Ok(reply)) if self.is_allowed() && scope.load(Ordering::Acquire) => reply,
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("timeout"),
                }
            }
            Request::OwnAccountNickname { generation } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(4),
                        session.own_account_nickname(self.allowed.clone(), scope.clone()),
                    )
                    .await
                }) {
                    Ok(Ok(card)) if self.is_allowed() && scope.load(Ordering::Acquire) => card,
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("transport_unavailable"),
                }
            }
            Request::ConversationContacts { generation, peers } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(5),
                        session.conversation_contacts(peers, self.allowed.clone(), scope.clone()),
                    )
                    .await
                }) {
                    Ok(Ok(rows)) if self.is_allowed() && scope.load(Ordering::Acquire) => {
                        json!({"kind":"conversation_contacts","conversationContacts":rows})
                    }
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("transport_unavailable"),
                }
            }
            Request::DirectoryNames { generation, peers } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(5),
                        session.directory_names(peers, self.allowed.clone(), scope.clone()),
                    )
                    .await
                }) {
                    Ok(Ok(rows)) if self.is_allowed() && scope.load(Ordering::Acquire) => {
                        json!({"kind":"directory_names","directoryNames":rows})
                    }
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("busy"),
                }
            }
            Request::Contact { peer } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.read_result(
                    self.runtime.block_on(session.contact_card(&peer)),
                    "contact",
                )
            }
            Request::GroupAnnouncement { room, generation } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                match self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(18),
                        session.group_announcement(&room, self.allowed.clone(), scope.clone()),
                    )
                    .await
                }) {
                    Ok(Ok(announcement)) if self.is_allowed() && scope.load(Ordering::Acquire) => {
                        json!({"kind":"group_announcement", "groupAnnouncement":announcement})
                    }
                    Ok(Ok(_)) => problem("cancelled"),
                    Ok(Err(error)) => session_problem(error),
                    Err(_) => problem("transport_unavailable"),
                }
            }
            Request::Roster { room, generation } => {
                let scope = match generation {
                    Some(generation) => match self.foreground.permit(generation) {
                        Some(scope) => Some(scope),
                        None => return problem("cancelled"),
                    },
                    None => None,
                };
                let allow_result = scope.clone();
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let Some(read) = scene_read.as_ref() else {
                    return problem("cancelled");
                };
                let allowed = self.allowed.clone();
                let permit = read.1.clone();
                let result = self.runtime.block_on(session.room_roster(
                    &room,
                    generation.is_some(),
                    move || {
                        allowed.load(Ordering::Acquire)
                            && permit.load(Ordering::Acquire)
                            && scope
                                .as_ref()
                                .is_none_or(|gate| gate.load(Ordering::Acquire))
                    },
                ));
                if !read.1.load(Ordering::Acquire)
                    || allow_result.is_some_and(|gate| !gate.load(Ordering::Acquire))
                {
                    return problem("cancelled");
                }
                self.read_result(result, "roster")
            }
            Request::AvatarPreview {
                generation,
                peer,
                room,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                if !self.avatar_allowed {
                    return problem("not_approved");
                }
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let result = self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(8),
                        session.avatar_preview(
                            &peer,
                            room.as_deref(),
                            generation,
                            self.allowed.clone(),
                            scope.clone(),
                        ),
                    )
                    .await
                });
                match result {
                    Ok(Ok(bytes)) if self.is_allowed() && scope.load(Ordering::Acquire) => {
                        json!({"kind":"avatar_preview","avatar":{"peer":peer,"room":room,"pixels":STANDARD.encode(bytes)}})
                    }
                    Ok(Err(error)) => session_problem(error),
                    Ok(Ok(_)) => problem("cancelled"),
                    Err(_) => problem("media_unavailable"),
                }
            }
            Request::ChannelsCover { generation, media } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                if media.packet.len() > crate::channels_playback::MAX_PACKET.div_ceil(3) * 4 {
                    return problem("invalid_request");
                }
                let Ok(packet) = STANDARD.decode(media.packet) else {
                    return problem("invalid_request");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                let result = self.runtime.block_on(async {
                    tokio::time::timeout(
                        Duration::from_secs(6),
                        session.channels_cover(
                            (&media.thread, &media.server_id, &packet),
                            &self.channels_covers,
                            self.allowed.clone(),
                            scope.clone(),
                        ),
                    )
                    .await
                });
                match result {
                    Ok(Ok(bytes)) if self.is_allowed() && scope.load(Ordering::Acquire) => json!({
                        "kind":"channels_cover", "channelsCover":{"thread":media.thread, "serverId":media.server_id,"pixels":STANDARD.encode(bytes)}
                    }),
                    Ok(Err(error)) => session_problem(error),
                    Ok(Ok(_)) => problem("cancelled"),
                    Err(_) => problem("transport_unavailable"),
                }
            }
            Request::Image {
                thread,
                server_id,
                variant,
                packet,
            } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let Ok(packet) = STANDARD.decode(packet) else {
                    return problem("invalid_request");
                };
                let result = self.runtime.block_on(session.image_preview(
                    (&thread, &server_id, variant, &packet),
                    self.allowed.clone(),
                    Arc::new(AtomicBool::new(true)),
                    None,
                ));
                match result {
                    Ok(preview) if self.is_allowed() => preview.into_reply(),
                    Ok(_) => problem("cancelled"),
                    Err(error) => session_problem(error),
                }
            }
            Request::DiscoverFriend { query } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.read_result(
                    self.runtime
                        .block_on(session.discover_friend(&query, self.allowed.clone())),
                    "discovery",
                )
            }
            Request::SubmitFriend { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let outcome = self
                    .runtime
                    .block_on(session.send_friend_request(intent, self.allowed.clone()));
                if outcome == crate::friends::Outcome::AuthorizationEnded {
                    problem("approval_required")
                } else {
                    json!({"kind":outcome.kind()})
                }
            }
            Request::AcceptIncomingFriend { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let outcome = self
                    .runtime
                    .block_on(session.accept_incoming_friend(intent, self.allowed.clone()));
                if outcome == crate::friends::Outcome::AuthorizationEnded {
                    problem("approval_required")
                } else {
                    json!({"kind":outcome.kind()})
                }
            }
            Request::RejectIncomingFriend { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let outcome = self
                    .runtime
                    .block_on(session.reject_incoming_friend(intent, self.allowed.clone()));
                if outcome == crate::friends::Outcome::AuthorizationEnded {
                    problem("approval_required")
                } else {
                    json!({"kind":outcome.kind()})
                }
            }
            Request::ReplyIncomingFriend { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let outcome = self
                    .runtime
                    .block_on(session.reply_incoming_friend(intent, self.allowed.clone()));
                if outcome == crate::friends::Outcome::AuthorizationEnded {
                    problem("approval_required")
                } else {
                    json!({"kind":outcome.kind()})
                }
            }
            Request::ExpandCard {
                generation,
                thread,
                server_id,
                packet,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return problem("cancelled");
                };
                let SessionState::Active(session) = &*state else {
                    return problem("invalid_state");
                };
                if packet.len() > crate::forwarded_card::MAX_PACKET.div_ceil(3) * 4 {
                    return problem("invalid_request");
                }
                let Ok(packet) = STANDARD.decode(packet) else {
                    return problem("invalid_request");
                };
                self.read_result(
                    self.runtime.block_on(session.expand_big_xml(
                        &thread,
                        &server_id,
                        &packet,
                        self.allowed.clone(),
                        scope,
                    )),
                    "expanded",
                )
            }
            Request::Forwarded {
                thread,
                server_id,
                packet,
            } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let Ok(packet) = STANDARD.decode(packet) else {
                    return problem("invalid_request");
                };
                self.read_result(
                    self.runtime.block_on(session.download_forwarded(
                        &thread,
                        &server_id,
                        &packet,
                        self.allowed.clone(),
                    )),
                    "forwarded",
                )
            }
            Request::StickerLibrary { query, generation } => {
                let scope = match (&query, generation) {
                    (crate::sticker_library::Command::Reconcile {}, Some(g)) => {
                        match self.foreground.permit(g) {
                            Some(scope) => Some(scope),
                            None => return problem("cancelled"),
                        }
                    }
                    (crate::sticker_library::Command::Reconcile {}, None) | (_, Some(_)) => {
                        return problem("invalid_request")
                    }
                    (_, None) => None,
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                self.read_result(
                    self.runtime.block_on(session.sticker_library(
                        query,
                        self.allowed.clone(),
                        scope,
                    )),
                    "library",
                )
            }
            Request::Recall { intent } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let outcome = self
                    .runtime
                    .block_on(session.recall_once(intent, self.allowed.clone()));
                json!({"kind": outcome.kind()})
            }
            Request::RecallPat {
                generation,
                chat_username,
                server_id,
                client_message_id,
                local_id,
                created_at,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return json!({"kind": "not_submitted"});
                };
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let outcome = self.runtime.block_on(session.recall_pat_once(
                    chat_username,
                    server_id,
                    client_message_id,
                    local_id,
                    created_at,
                    self.allowed.clone(),
                    scope,
                ));
                json!({"kind": outcome.kind()})
            }
            Request::SendShare {
                operation,
                account,
                recipient,
                confirmed_recipient,
                client_id,
                created_at,
                card,
            } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let intent = PersistedText {
                    operation_id: &operation,
                    account: &account,
                    recipient: &recipient,
                    confirmed_recipient: &confirmed_recipient,
                    content: &card.title,
                    client_id,
                    created_at,
                    mentions: &[],
                };
                delivery_result(self.runtime.block_on(session.submit_share_once(
                    intent,
                    &card,
                    self.allowed.clone(),
                )))
            }
            Request::SendMiniProgramCard {
                generation,
                operation,
                account,
                recipient,
                confirmed_recipient,
                client_id,
                created_at,
                card,
            } => {
                let Some(scope) = self.foreground.permit(generation) else {
                    return delivery_result(TextOutcome::NotSubmitted);
                };
                let SessionState::Active(session) = &mut *state else {
                    return delivery_result(TextOutcome::NotSubmitted);
                };
                let intent = PersistedText {
                    operation_id: &operation,
                    account: &account,
                    recipient: &recipient,
                    confirmed_recipient: &confirmed_recipient,
                    content: &card.title,
                    client_id,
                    created_at,
                    mentions: &[],
                };
                delivery_result(self.runtime.block_on(session.submit_miniprogram_card_once(
                    intent,
                    &card,
                    self.allowed.clone(),
                    scope,
                )))
            }
            Request::SendMusicCard {
                operation,
                account,
                recipient,
                confirmed_recipient,
                client_id,
                created_at,
                card,
            } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let intent = PersistedText {
                    operation_id: &operation,
                    account: &account,
                    recipient: &recipient,
                    confirmed_recipient: &confirmed_recipient,
                    content: &card.title,
                    client_id,
                    created_at,
                    mentions: &[],
                };
                delivery_result(self.runtime.block_on(session.submit_music_card_once(
                    intent,
                    &card,
                    self.allowed.clone(),
                )))
            }
            Request::ResumeCompletedFile { intent: input } => {
                let SessionState::Active(session) = &mut *state else {
                    return delivery_result(TextOutcome::NotSubmitted);
                };
                let intent = PersistedText {
                    operation_id: &input.operation,
                    account: &input.account,
                    recipient: &input.recipient,
                    confirmed_recipient: &input.confirmed_recipient,
                    content: "文件",
                    client_id: input.client_id,
                    created_at: input.created_at,
                    mentions: &[],
                };
                let outcome = self.runtime.block_on(session.resume_completed_file(
                    intent,
                    &input.name,
                    input.byte_count,
                    &input.sha256,
                    self.allowed.clone(),
                ));
                if matches!(outcome, TextOutcome::NotSubmitted)
                    && self.is_allowed()
                    && session.completed_file_offered(
                        intent,
                        &input.name,
                        input.byte_count,
                        &input.sha256,
                    )
                {
                    return json!({"kind":"file_upload_ready"});
                }
                delivery_result(outcome)
            }
            Request::SendText {
                operation,
                account,
                recipient,
                confirmed_recipient,
                body,
                client_id,
                created_at,
                quote,
                mentions,
                mention_everyone,
            } => {
                let SessionState::Active(session) = &mut *state else {
                    return problem("invalid_state");
                };
                let text = PersistedText {
                    operation_id: &operation,
                    account: &account,
                    recipient: &recipient,
                    confirmed_recipient: &confirmed_recipient,
                    content: &body,
                    client_id,
                    created_at,
                    mentions: &mentions,
                };
                let result = if let Some(original) = &quote {
                    let original = QuoteOriginal {
                        thread: &original.thread,
                        server_id: &original.server_id,
                        body: &original.body,
                        sent_at: original.sent_at,
                        outgoing: original.outgoing,
                        group_sender: original.group_sender.as_deref(),
                        message_type: original.message_type.filter(|&t| t > 0).unwrap_or(1),
                        partial_text: original.partial_text.as_deref(),
                    };
                    if mention_everyone {
                        self.runtime.block_on(session.submit_quote_with_everyone(
                            text,
                            original,
                            true,
                            self.allowed.clone(),
                        ))
                    } else {
                        self.runtime.block_on(session.submit_quote_once(
                            text,
                            original,
                            self.allowed.clone(),
                        ))
                    }
                } else if mention_everyone {
                    self.runtime.block_on(session.submit_text_with_everyone(
                        text,
                        true,
                        self.allowed.clone(),
                    ))
                } else {
                    self.runtime
                        .block_on(session.submit_text_once(text, self.allowed.clone()))
                };
                // A correlated receipt must be returned even if cancellation
                // came after transport handoff. The outbox can still record it.
                delivery_result(result)
            }
            Request::SendTyping { .. }
            | Request::TakeTypingPushes { .. }
            | Request::CallDiagnostics { .. } => {
                problem("invalid_request")
            }
        }
    }
}

impl Drop for XMNativeSession {
    fn drop(&mut self) {
        self.close();
        if let Ok(state) = self.state.get_mut() {
            match std::mem::replace(state, SessionState::Closed) {
                SessionState::Active(session) => {
                    let _ = self.runtime.block_on(session.shutdown());
                }
                SessionState::Pairing(mut pairing) => pairing.cancel(),
                _ => {}
            }
        }
    }
}

fn delivery_result(result: TextOutcome) -> Value {
    match result {
        TextOutcome::Accepted { server_id } => json!({"kind":"accepted", "serverID":server_id}),
        TextOutcome::Rejected => json!({"kind":"rejected"}),
        TextOutcome::NotSubmitted => json!({"kind":"not_submitted"}),
        TextOutcome::NeedsReview => json!({"kind":"needs_review"}),
    }
}

fn device_approval_challenge(pairing: &NativePairing) -> Result<Value, &'static str> {
    let (_, remaining) = pairing
        .remaining_seconds()
        .filter(|(_, remaining)| (1..=900).contains(remaining))
        .ok_or("expired")?;
    Ok(json!({"kind":"device_approval", "pairingSeconds":remaining}))
}

fn pairing_poll_status(
    saved_device: bool,
    status: LoginStatus,
    scan: u32,
    approve: u32,
) -> (&'static str, u32) {
    match status {
        LoginStatus::Pending if !saved_device => ("waiting", scan),
        LoginStatus::Pending | LoginStatus::Scanned => ("scanned", approve),
        _ => ("approved", approve),
    }
}

fn pairing_challenge(pairing: &NativePairing, kind: &str) -> Result<Value, &'static str> {
    let qr = pairing
        .qr_png()
        .filter(|png| !png.is_empty() && png.len() <= 192 * 1024)
        .ok_or("invalid_challenge")?;
    let (scan, approve) = pairing
        .remaining_seconds()
        .filter(|(scan, approve)| (1..=240).contains(scan) && (*scan..=900).contains(approve))
        .ok_or("expired")?;
    Ok(
        json!({"kind":kind, "qr":qr, "qrScanSeconds":scan, "qrApprovalSeconds":approve,
              "qrRefreshesRemaining":pairing.renewals_remaining()}),
    )
}

fn problem(code: &str) -> Value {
    json!({"kind":"error","error":code})
}

fn connection_problem(error: SessionError, step: ConnectionStep, code: Option<&str>) -> Value {
    let mut reply = code.map_or_else(|| session_problem(error), problem);
    reply["connectionDiagnosticCode"] = json!(step.diagnostic(error));
    reply
}

fn push_problem(error: PushError) -> Value {
    problem(match error {
        PushError::Inactive => "cancelled",
        PushError::Busy => "busy",
        PushError::InvalidCursor => "invalid_page",
        PushError::Unavailable => "push_unavailable",
    })
}

fn vault_problem(error: VaultError) -> Value {
    problem(match error {
        VaultError::Missing => "vault_missing",
        VaultError::Unavailable => "vault_unavailable",
        VaultError::Invalid => "vault_invalid",
        VaultError::Cancelled => "cancelled",
    })
}

fn pairing_account_mismatch(phone_direct: bool, verified_account: &str) -> Value {
    let mut reply = problem("account_mismatch");
    if phone_direct && direct_account(verified_account) {
        reply["pairedAccountHint"] = json!(verified_account);
    }
    reply
}

fn session_problem(error: SessionError) -> Value {
    problem(match error {
        SessionError::InvalidConfiguration => "invalid_configuration",
        SessionError::Terminal => "invalid_state",
        SessionError::PairingExpired => "expired",
        SessionError::LoginPollFailed => "login_poll_failed",
        SessionError::NotApproved => "not_approved",
        SessionError::AccountMismatch => "account_mismatch",
        SessionError::TransportUnavailable => "transport_unavailable",
        SessionError::ServiceRequiresApproval => "approval_required",
        SessionError::SavedDeviceTrustRejected => "saved_device_trust_rejected",
        SessionError::UnsupportedConfirmation => "unsupported_confirmation",
        SessionError::LanConfirmationFailed => "lan_confirmation_failed",
        SessionError::InvalidPage => "invalid_page",
        SessionError::SyncPage(reason) => reason,
        SessionError::MediaUnavailable => "media_unavailable",
        SessionError::MediaExpired => "media_expired",
        SessionError::MediaIntegrity => "media_integrity",
        SessionError::MediaFormat => "media_format",
        SessionError::MediaTimeout => "media_timeout",
        SessionError::MediaBusy => "busy",
        SessionError::MediaNoSource => "media_no_source",
        SessionError::MediaLimit => "media_limit",
        SessionError::MediaStorage => "media_storage",
        SessionError::StickerLibraryRejected(code) => {
            return json!({"kind":"error","error":"sticker_library_rejected","stickerServiceCode":code});
        }
        SessionError::Rejected => "rejected",
    })
}

#[repr(C)]
pub struct XMNativeReply {
    bytes: *const u8,
    len: usize,
}

fn envelope(value: Value) -> XMNativeReply {
    envelope_with_limit(value, MAX_REPLY)
}

fn envelope_with_limit(value: Value, limit: usize) -> XMNativeReply {
    let mut bytes = serde_json::to_vec(&value).unwrap_or_default();
    if bytes.is_empty() || bytes.len() > limit {
        bytes = br#"{"kind":"error","error":"invalid_reply_size"}"#.to_vec();
    }
    let bytes = bytes.into_boxed_slice();
    let len = bytes.len();
    XMNativeReply {
        bytes: Box::into_raw(bytes).cast::<u8>(),
        len,
    }
}

fn reply_limit_for(request: &Request) -> usize {
    if matches!(request, Request::MiniProgramAsset { .. }) {
        MAX_MINIPROGRAM_ASSET_REPLY
    } else {
        MAX_REPLY
    }
}

/// Resolve only the compiled bootstrap names. This does not start a login,
/// contact a WeChat application endpoint, or access the authorization vault.
/// Call from a worker after an explicit user action.
///
/// # Safety
/// Nonempty input must be readable for len bytes.
#[no_mangle]
pub unsafe extern "C" fn xm_session_prepare_direct_profile(
    input: *const u8,
    len: usize,
) -> XMNativeReply {
    let Some(account) = unsafe { checked_bytes(input, len, 128) }
        .and_then(|b| std::str::from_utf8(b).ok())
        .filter(|s| direct_account(s))
    else {
        return envelope(problem("invalid_account"));
    };
    direct_profile_reply(|endpoints| direct_profile(account, endpoints))
}

/// Resolve only built-in routes for a new unbound phone QR attempt.
#[no_mangle]
pub extern "C" fn xm_session_prepare_direct_discovery() -> XMNativeReply {
    direct_profile_reply(|endpoints| direct_profile(DIRECT_DISCOVERY_ACCOUNT, endpoints))
}

fn direct_profile_reply(
    build: impl FnOnce(Vec<Endpoint>) -> Option<Provisioning>,
) -> XMNativeReply {
    if tokio::runtime::Handle::try_current().is_ok() {
        return envelope(problem("busy"));
    }
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return envelope(problem("transport_unavailable"));
    };
    let resolved = runtime.block_on(resolve_direct_endpoints());
    runtime.shutdown_timeout(Duration::from_millis(50));
    encoded_direct_profile(build(resolved))
}

fn encoded_direct_profile(profile: Option<Provisioning>) -> XMNativeReply {
    let Some(profile) = profile else {
        return envelope(problem("direct_dns_unavailable"));
    };
    let Ok(bytes) = serde_json::to_vec(&profile) else {
        return envelope(problem("invalid_configuration"));
    };
    envelope(json!({"kind":"direct_profile", "profile":STANDARD.encode(bytes)}))
}

/// Re-resolve the same built-in names without replacing the account or device.
///
/// # Safety
/// The input must be readable for len bytes. This blocks on the resolver.
#[no_mangle]
pub unsafe extern "C" fn xm_session_refresh_direct_profile(
    input: *const u8,
    len: usize,
) -> XMNativeReply {
    let Some(current) = unsafe { checked_bytes(input, len, MAX_PROFILE) }.and_then(decode_direct)
    else {
        return envelope(problem("invalid_configuration"));
    };
    direct_profile_reply(|endpoints| replace_direct_pins(current, endpoints))
}

/// Validate the stored bootstrap profile without opening the network or vault.
///
/// # Safety
/// Nonempty input must be readable for len bytes.
#[no_mangle]
pub unsafe extern "C" fn xm_session_is_direct_profile(input: *const u8, len: usize) -> u8 {
    u8::from(
        unsafe { checked_bytes(input, len, MAX_PROFILE) }
            .and_then(decode_direct)
            .is_some(),
    )
}

// Kept in sync with the exported constants in ProtocolBridge.h.
const DIRECT_ROUTE_VALID: u32 = 0x01;
const DIRECT_ROUTE_AVATAR: u32 = 0x02;
const DIRECT_ROUTE_STICKER: u32 = 0x04;
const DIRECT_ROUTE_WECOM: u32 = 0x08;
const DIRECT_ROUTE_CHANNELS_COVER: u32 = 0x10;
const DIRECT_ROUTE_SHORT_IPV6: u32 = 0x20;
const DIRECT_ROUTE_LONG_IPV6: u32 = 0x40;

fn direct_route_coverage(profile: &Provisioning) -> u32 {
    let pinned = |host: &str| {
        profile
            .endpoints
            .iter()
            .any(|entry| entry.host == host && entry.address.port() == 443)
    };
    let has = |hosts: &[&str]| hosts.iter().any(|host| pinned(host));
    let mut result = DIRECT_ROUTE_VALID;
    if has(wechat_ext_compat::media_ext::AVATAR_HOSTS) {
        result |= DIRECT_ROUTE_AVATAR;
    }
    if has(wechat_protocol::media::STICKER_HOSTS) || pinned(DIRECT_STICKER_DOWNLOAD_HOST) {
        result |= DIRECT_ROUTE_STICKER;
    }
    if has(wechat_protocol::media::TP_MEDIA_HOSTS) {
        result |= DIRECT_ROUTE_WECOM;
    }
    if has(DIRECT_CHANNELS_COVER_HOSTS) {
        result |= DIRECT_ROUTE_CHANNELS_COVER;
    }
    let pinned_ipv6 = |host: &str| {
        profile.endpoints.iter().any(|entry| {
            entry.host == host && entry.address.port() == 80 && entry.address.is_ipv6()
        })
    };
    if pinned_ipv6(&profile.short_host) {
        result |= DIRECT_ROUTE_SHORT_IPV6;
    }
    if pinned_ipv6(&profile.long_host) {
        result |= DIRECT_ROUTE_LONG_IPV6;
    }
    result
}

/// Report known route pins from a validated phone profile. This is not
/// a reachability/authentication check and never opens the network or vault.
///
/// # Safety
/// Nonempty input must be readable for len bytes.
#[no_mangle]
pub unsafe extern "C" fn xm_session_direct_route_coverage(input: *const u8, len: usize) -> u32 {
    unsafe { checked_bytes(input, len, MAX_PROFILE) }
        .and_then(decode_direct)
        .as_ref()
        .map_or(0, direct_route_coverage)
}

/// Connect once to each saved direct bootstrap address, then close without
/// sending data. This performs no DNS, login, keychain or profile mutation.
///
/// # Safety
/// Input must be readable for len bytes. Call only from a worker thread.
#[no_mangle]
pub unsafe extern "C" fn xm_session_probe_direct_routes(
    input: *const u8,
    len: usize,
) -> XMNativeReply {
    let Some(tcp) = unsafe { checked_bytes(input, len, MAX_PROFILE) }
        .and_then(decode_direct)
        .as_ref()
        .and_then(direct_bootstrap_transport)
    else {
        return envelope(problem("invalid_configuration"));
    };
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return envelope(problem("transport_unavailable"));
    };
    let (short, long) = runtime.block_on(async {
        tokio::join!(
            probe_pinned_route(&tcp, DIRECT_SHORT_HOST, 80),
            probe_pinned_route(&tcp, DIRECT_LONG_HOST, 80),
        )
    });
    envelope(json!({"kind":"direct_route_probe", "short":short, "long":long}))
}

/// Check the shared identity without DNS, credentials or transport activity.
///
/// # Safety
/// Inputs must be readable for their declared lengths.
#[no_mangle]
pub unsafe extern "C" fn xm_session_direct_profiles_match(
    route: *const u8,
    route_len: usize,
    vault: *const u8,
    vault_len: usize,
) -> u8 {
    let route = unsafe { checked_bytes(route, route_len, MAX_PROFILE) }.and_then(decode_direct);
    let vault = unsafe { checked_bytes(vault, vault_len, MAX_PROFILE) }.and_then(decode_direct);
    u8::from(
        route
            .zip(vault)
            .is_some_and(|(route, vault)| direct_routes_match(&vault, &route)),
    )
}

/// Construct an owner with freshly resolved pins and the original vault binding.
/// Neither the network nor Keychain is accessed during this operation.
///
/// # Safety
/// Inputs must be readable for their declared lengths.
#[no_mangle]
pub unsafe extern "C" fn xm_session_new_with_direct_route(
    route: *const u8,
    route_len: usize,
    vault: *const u8,
    vault_len: usize,
    installation: *const u8,
    installation_len: usize,
) -> *mut XMNativeSession {
    let Some(id) = (unsafe { checked_bytes(installation, installation_len, 16) })
        .and_then(|bytes| <[u8; 16]>::try_from(bytes).ok())
        .filter(|id| *id != [0; 16])
    else {
        return std::ptr::null_mut();
    };
    let route = unsafe { checked_bytes(route, route_len, MAX_PROFILE) };
    let vault = unsafe { checked_bytes(vault, vault_len, MAX_PROFILE) };
    route
        .zip(vault)
        .and_then(|(route, vault)| XMNativeSession::provision_refreshed_direct(route, vault, id))
        .map_or(std::ptr::null_mut(), |session| {
            Box::into_raw(Box::new(session))
        })
}

/// Construct a fresh phone pairing owner, with no credential slot until
/// the accepted WeChat identity has been verified and locally admitted.
///
/// # Safety
/// Inputs must be readable for the declared lengths.
#[no_mangle]
pub unsafe extern "C" fn xm_session_new_for_direct_discovery(
    input: *const u8,
    len: usize,
    installation: *const u8,
    installation_len: usize,
) -> *mut XMNativeSession {
    let Some(id) = (unsafe { checked_bytes(installation, installation_len, 16) })
        .and_then(|bytes| <[u8; 16]>::try_from(bytes).ok())
        .filter(|id| *id != [0; 16])
    else {
        return std::ptr::null_mut();
    };
    unsafe { checked_bytes(input, len, MAX_PROFILE) }
        .and_then(|seed| XMNativeSession::provision_discovery(seed, id))
        .map_or(std::ptr::null_mut(), |session| {
            Box::into_raw(Box::new(session))
        })
}

/// Construct one session with a trusted profile. Does not connect.
///
/// # Safety
/// Nonempty input must be readable for len bytes.
#[no_mangle]
pub unsafe extern "C" fn xm_session_new(input: *const u8, len: usize) -> *mut XMNativeSession {
    unsafe { checked_bytes(input, len, MAX_PROFILE) }
        .and_then(|profile| XMNativeSession::provision(profile, None))
        .map_or(std::ptr::null_mut(), |session| {
            Box::into_raw(Box::new(session))
        })
}

/// Construct without connecting. The installation identifier selects an
/// app-private vault and is not an authentication token or endpoint.
///
/// # Safety
/// Inputs must be readable for their declared lengths.
#[no_mangle]
pub unsafe extern "C" fn xm_session_new_with_installation(
    input: *const u8,
    len: usize,
    installation: *const u8,
    installation_len: usize,
) -> *mut XMNativeSession {
    let Some(installation) = (unsafe { checked_bytes(installation, installation_len, 16) })
        .and_then(|bytes| <[u8; 16]>::try_from(bytes).ok())
        .filter(|id| *id != [0; 16])
    else {
        return std::ptr::null_mut();
    };
    unsafe { checked_bytes(input, len, MAX_PROFILE) }
        .and_then(|profile| XMNativeSession::provision(profile, Some(installation)))
        .map_or(std::ptr::null_mut(), |session| {
            Box::into_raw(Box::new(session))
        })
}

/// One bounded blocking operation; do not call it on the main thread.
/// The caller owns the reply and must free it exactly once.
///
/// # Safety
/// A non-null handle must be live for the call, and input must be readable
/// for len bytes when nonempty. Do not alter or free the handle concurrently.
#[no_mangle]
pub unsafe extern "C" fn xm_session_call(
    handle: *const XMNativeSession,
    input: *const u8,
    len: usize,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let Some(request) =
        (unsafe { checked_bytes(input, len, MAX_FORWARD_REQUEST) }).and_then(decode_control)
    else {
        return envelope(problem("invalid_request"));
    };
    let limit = reply_limit_for(&request);
    envelope_with_limit(handle.call(request), limit)
}

/// Concurrent forwarded-media / forwarded-avatar download entry point.
/// Releases the session lock before performing network I/O so multiple
/// forwarded items load in parallel.
///
/// # Safety
/// Same contract as `xm_session_call`.
#[no_mangle]
pub unsafe extern "C" fn xm_session_call_forwarded(
    handle: *const XMNativeSession,
    input: *const u8,
    len: usize,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let Some(request) = (unsafe { checked_bytes(input, len, MAX_FORWARD_REQUEST) })
        .and_then(decode_control)
    else {
        return envelope(problem("invalid_request"));
    };
    let limit = reply_limit_for(&request);
    envelope_with_limit(handle.call_forwarded(request), limit)
}

fn valid_call_id(id: &str) -> bool {
    id.len() == 64
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Take the exact established call's PCM handle once. No transport or
/// credential data escapes. The caller owns the handle until callbacks stop.
#[no_mangle]
pub unsafe extern "C" fn xm_session_take_call_audio(
    handle: *const XMNativeSession,
    generation: u64,
    id: *const u8,
    len: usize,
) -> *mut crate::call_audio::XMCallAudioPort {
    take_call_port(
        handle,
        generation,
        id,
        len,
        crate::call_voice::VoiceCall::take_audio,
    )
}

/// Same lifetime and exact foreground binding as the call audio port.
#[no_mangle]
pub unsafe extern "C" fn xm_session_take_call_video(
    handle: *const XMNativeSession,
    generation: u64,
    id: *const u8,
    len: usize,
) -> *mut crate::call_video::XMCallVideoPort {
    take_call_port(
        handle,
        generation,
        id,
        len,
        crate::call_voice::VoiceCall::take_video,
    )
}

/// Access the receive-only video roster for this exact established call.
#[no_mangle]
pub unsafe extern "C" fn xm_session_take_conference_video(
    handle: *const XMNativeSession,
    generation: u64,
    id: *const u8,
    len: usize,
) -> *mut crate::call_voice::conference_video::XMConferenceVideo {
    take_call_port(
        handle,
        generation,
        id,
        len,
        crate::call_voice::VoiceCall::take_conference_video,
    )
}

unsafe fn take_call_port<T>(
    handle: *const XMNativeSession,
    generation: u64,
    id: *const u8,
    len: usize,
    take: impl FnOnce(&crate::call_voice::VoiceCall) -> Option<Box<T>>,
) -> *mut T {
    let Some(handle) = handle.as_ref().filter(|handle| handle.is_allowed()) else {
        return std::ptr::null_mut();
    };
    let Some(id) = checked_bytes(id, len, 64)
        .and_then(|bytes| std::str::from_utf8(bytes).ok())
        .filter(|id| valid_call_id(id))
    else {
        return std::ptr::null_mut();
    };
    let Some(scope) = handle.foreground.permit(generation) else {
        return std::ptr::null_mut();
    };
    let Ok(state) = handle.state.try_lock() else {
        return std::ptr::null_mut();
    };
    let SessionState::Active(session) = &*state else {
        return std::ptr::null_mut();
    };
    if !handle.is_allowed() || !scope.load(Ordering::Acquire) {
        return std::ptr::null_mut();
    }
    session
        .voice_call(id, generation)
        .and_then(take)
        .map_or(std::ptr::null_mut(), Box::into_raw)
}

/// Upload and send one confirmed JPEG without enlarging the JSON request budget.
/// # Safety
/// Keep the handle live throughout. Each nonempty input must point to a readable
/// buffer of its declared length. The returned reply must be freed exactly once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_send_picture(
    handle: *const XMNativeSession,
    input: *const u8,
    len: usize,
    jpeg: *const u8,
    jpeg_len: usize,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let input = unsafe { checked_bytes(input, len, 4096) }
        .and_then(|bytes| serde_json::from_slice::<PictureInput>(bytes).ok());
    let jpeg = unsafe { checked_bytes(jpeg, jpeg_len, crate::pictures::MAX_UPLOAD_JPEG) };
    match (input, jpeg) {
        (Some(input), Some(jpeg)) => envelope(handle.send_picture(input, jpeg, None)),
        _ => envelope(delivery_result(TextOutcome::NotSubmitted)),
    }
}

/// Pass a file selected by the user, separately from its bounded metadata.
/// # Safety
/// The handle and both input buffers must remain readable through the call.
/// The caller owns and must free the reply.
#[no_mangle]
pub unsafe extern "C" fn xm_session_send_file(
    handle: *const XMNativeSession,
    input: *const u8,
    len: usize,
    file: *const u8,
    file_len: usize,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let input = unsafe { checked_bytes(input, len, 4096) }
        .and_then(|bytes| serde_json::from_slice::<FileSubmissionInput>(bytes).ok());
    let contents = unsafe { checked_bytes(file, file_len, crate::attachments::MAX_BYTES) };
    match (input, contents) {
        (Some(input), Some(contents)) => envelope(handle.send_file(input, contents)),
        _ => envelope(delivery_result(TextOutcome::NotSubmitted)),
    }
}

/// Raw verified bytes on success. A null result has no data or partial file.
/// # Safety
/// Keep the handle and control buffer live through the call, and free any
/// result using xm_session_reply_free.
#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_file(
    handle: *const XMNativeSession,
    input: *const u8,
    len: usize,
) -> XMNativeReply {
    let bytes = (|| {
        let handle = unsafe { handle.as_ref() }?;
        let control = unsafe { checked_bytes(input, len, MAX_REQUEST) }?;
        handle.fetch_file(serde_json::from_slice::<FileLookupInput>(control).ok()?)
    })();
    raw_reply(bytes, crate::attachments::MAX_BYTES)
}

fn raw_reply(bytes: Option<Vec<u8>>, limit: usize) -> XMNativeReply {
    let Some(bytes) = bytes.filter(|b| !b.is_empty() && b.len() <= limit) else {
        return XMNativeReply {
            bytes: std::ptr::null(),
            len: 0,
        };
    };
    let bytes = bytes.into_boxed_slice();
    let len = bytes.len();
    XMNativeReply {
        bytes: Box::into_raw(bytes).cast::<u8>(),
        len,
    }
}

/// Submit a movie and its poster, both selected/prepared by the app.
/// # Safety
/// The caller keeps the handle and each nonempty input readable during the
/// entire call, then frees the returned reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_send_video(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    movie: *const u8,
    movie_len: usize,
    poster: *const u8,
    poster_len: usize,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let control = unsafe { checked_bytes(control, len, 4096) }
        .and_then(|bytes| serde_json::from_slice::<VideoSubmissionInput>(bytes).ok());
    let movie = unsafe { checked_bytes(movie, movie_len, crate::videos::MAX_BYTES) };
    let poster = unsafe { checked_bytes(poster, poster_len, crate::videos::MAX_THUMB) };
    match (control, movie, poster) {
        (Some(input), Some(movie), Some(poster)) => {
            envelope(handle.send_video(input, movie, poster))
        }
        _ => envelope(delivery_result(TextOutcome::NotSubmitted)),
    }
}

/// Cancellation capability for a single streaming attachment transfer.
pub struct XMFileTransfer(Arc<AtomicBool>, Arc<AtomicU64>);

/// Send a confirmed JPEG original from a held private FD with bounded display JPEG.
///
/// # Safety
/// Keep both descriptors, buffers and the transfer alive for the call. The
/// source and empty journal must not have competing writers. Free the reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_send_original_picture(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    jpeg: *const u8,
    jpeg_len: usize,
    source: i32,
    journal: i32,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let stopped = || envelope(delivery_result(TextOutcome::NotSubmitted));
    let (Some(handle), Some(transfer)) = (unsafe { handle.as_ref() }, unsafe { transfer.as_ref() })
    else {
        return stopped();
    };
    if source < 0
        || journal < 0
        || source == journal
        || !handle.is_allowed()
        || !transfer.0.load(Ordering::Acquire)
    {
        return stopped();
    }
    let Some(input) = (unsafe { checked_bytes(control, len, 4096) })
        .and_then(|bytes| serde_json::from_slice::<OriginalPictureInput>(bytes).ok())
    else {
        return stopped();
    };
    let Some(jpeg) = (unsafe { checked_bytes(jpeg, jpeg_len, crate::pictures::MAX_UPLOAD_JPEG) })
    else {
        return stopped();
    };
    let (Ok(source), Ok(journal)) = (
        unsafe { BorrowedFd::borrow_raw(source) }.try_clone_to_owned(),
        unsafe { BorrowedFd::borrow_raw(journal) }.try_clone_to_owned(),
    ) else {
        return stopped();
    };
    let original = crate::file_send::Input {
        name: "photo.jpg",
        length: input.byte_count,
        sha256: &input.sha256,
        source: source.into(),
        journal: journal.into(),
    };
    envelope(handle.send_picture(
        input.picture,
        jpeg,
        Some((
            original,
            crate::file_send::Transfer {
                allowed: transfer.0.clone(),
                packed_progress: transfer.1.clone(),
            },
        )),
    ))
}

/// Send a bounded playback copy and poster alongside a private original FD.
/// The original and empty protected journal may not have competing writers.
///
/// # Safety
/// Keep all buffers, the transfer and held descriptors live for the call.
/// Close caller-owned descriptors and free the reply once.
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn xm_session_send_original_video(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    movie: *const u8,
    movie_len: usize,
    poster: *const u8,
    poster_len: usize,
    source: i32,
    journal: i32,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let stopped = || envelope(delivery_result(TextOutcome::NotSubmitted));
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return stopped();
    };
    let Some(transfer) = (unsafe { transfer.as_ref() }) else {
        return stopped();
    };
    if source < 0
        || journal < 0
        || source == journal
        || !handle.is_allowed()
        || !transfer.0.load(Ordering::Acquire)
    {
        return stopped();
    }
    let Some(input) = (unsafe { checked_bytes(control, len, 4096) })
        .and_then(|bytes| serde_json::from_slice::<OriginalVideoSubmissionInput>(bytes).ok())
    else {
        return stopped();
    };
    let Some(clip) = (unsafe { checked_bytes(movie, movie_len, crate::videos::MAX_BYTES) }) else {
        return stopped();
    };
    let Some(poster) = (unsafe { checked_bytes(poster, poster_len, crate::videos::MAX_THUMB) })
    else {
        return stopped();
    };
    let (Ok(source), Ok(journal)) = (
        unsafe { BorrowedFd::borrow_raw(source) }.try_clone_to_owned(),
        unsafe { BorrowedFd::borrow_raw(journal) }.try_clone_to_owned(),
    ) else {
        return stopped();
    };
    envelope(handle.send_original_video(
        input,
        clip,
        poster,
        source.into(),
        journal.into(),
        crate::file_send::Transfer {
            allowed: transfer.0.clone(),
            packed_progress: transfer.1.clone(),
        },
    ))
}

/// Create a transfer capability. Free it after any transfer or cancel calls finish.
#[no_mangle]
pub extern "C" fn xm_file_transfer_new() -> *mut XMFileTransfer {
    Box::into_raw(Box::new(XMFileTransfer(
        Arc::new(AtomicBool::new(true)),
        Arc::new(AtomicU64::new(0)),
    )))
}

/// Stop this transfer at its next scope checkpoint without cancelling the account.
/// # Safety
/// A non-null pointer must come from xm_file_transfer_new and remain live.
#[no_mangle]
pub unsafe extern "C" fn xm_file_transfer_cancel(transfer: *const XMFileTransfer) {
    if let Some(transfer) = unsafe { transfer.as_ref() } {
        transfer.0.store(false, Ordering::Release);
    }
}

/// Snapshot a transfer's stage (high byte) and byte progress (low 56 bits).
/// # Safety
/// A non-null pointer must come from xm_file_transfer_new and remain live.
#[no_mangle]
pub unsafe extern "C" fn xm_file_transfer_progress(transfer: *const XMFileTransfer) -> u64 {
    unsafe { transfer.as_ref() }.map_or(0, |value| value.1.load(Ordering::Acquire))
}

/// Release the transfer capability once.
/// # Safety
/// The pointer must be null or an unreleased transfer, with no concurrent access.
#[no_mangle]
pub unsafe extern "C" fn xm_file_transfer_free(transfer: *mut XMFileTransfer) {
    if !transfer.is_null() {
        drop(unsafe { Box::from_raw(transfer) });
    }
}

/// Send one confirmed file read from a private descriptor. Transient transfer
/// material and the reservation are fsynced to the private journal descriptor.
/// # Safety
/// Pointers and descriptors must remain live during the call. Source must be
/// private and immutable; journal must be empty and private with no other writer.
/// The caller closes the original descriptors, purges the staging directory,
/// and frees the returned reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_send_file_from_fd(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    source_fd: i32,
    journal_fd: i32,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let not_submitted = || envelope(delivery_result(TextOutcome::NotSubmitted));
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return not_submitted();
    };
    let Some(transfer) = (unsafe { transfer.as_ref() }) else {
        return not_submitted();
    };
    if source_fd < 0
        || journal_fd < 0
        || source_fd == journal_fd
        || !transfer.0.load(Ordering::Acquire)
    {
        return not_submitted();
    }
    let Some(input) = (unsafe { checked_bytes(control, len, MAX_REQUEST) })
        .and_then(|bytes| serde_json::from_slice::<DiskFileSubmissionInput>(bytes).ok())
    else {
        return not_submitted();
    };
    let (Ok(source), Ok(journal)) = (
        unsafe { BorrowedFd::borrow_raw(source_fd) }.try_clone_to_owned(),
        unsafe { BorrowedFd::borrow_raw(journal_fd) }.try_clone_to_owned(),
    ) else {
        return not_submitted();
    };
    envelope(handle.send_file_from(
        input,
        std::fs::File::from(source),
        std::fs::File::from(journal),
        crate::file_send::Transfer {
            allowed: transfer.0.clone(),
            packed_progress: transfer.1.clone(),
        },
    ))
}

/// Stream one attachment into a new private descriptor, returning only a
/// verified length and digest. The caller retains and must close the descriptor,
/// and discards the temporary file on any non-verified result.
/// # Safety
/// Pointers must stay live for the call; fd must be an open descriptor for the
/// caller's private empty file, with no competing writer. Free the reply once.
/// A favorite has a single reviewed, ordered file manifest. Borrow only for
/// this call and duplicate each handle before starting asynchronous I/O.
#[no_mangle]
pub unsafe extern "C" fn xm_session_favorite_upload(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    fds: *const i32,
    count: usize,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let Some((owner, transfer)) = (unsafe { handle.as_ref().zip(transfer.as_ref()) }) else {
        return envelope(problem("invalid_handle"));
    };
    let Some(request) = (unsafe { checked_bytes(control, len, 1024 * 1024) }).and_then(|raw| {
        serde_json::from_slice::<crate::native_session::favorite_notes::Request>(raw).ok()
    }) else {
        return envelope(problem("invalid_request"));
    };
    let unsent = || {
        envelope(
            json!({"kind":"cloud_favorite_write","account":request.account,
        "cloudFavoriteWrite":{"outcome":"not_submitted"}}),
        )
    };
    if !owner.is_allowed()
        || !transfer.0.load(Ordering::Acquire)
        || tokio::runtime::Handle::try_current().is_ok()
        || count > wechat_protocol::favorites::NOTE_MEDIA_LIMIT * 2
        || (count > 0 && fds.is_null())
    {
        return unsent();
    }
    let Some((feed, foreground)) = owner.foreground.interactive_permit(request.generation) else {
        return unsent();
    };
    let mut files = Vec::with_capacity(count);
    let mut seen = std::collections::HashSet::new();
    for i in 0..count {
        let fd = unsafe { *fds.add(i) };
        if fd < 0 || !seen.insert(fd) {
            return unsent();
        }
        let Ok(owned) = (unsafe { BorrowedFd::borrow_raw(fd) }).try_clone_to_owned() else {
            return unsent();
        };
        files.push(std::fs::File::from(owned));
    }
    let view = {
        let Some(mut state) = owner.lock_operation_wait(Duration::from_secs(3)) else {
            return unsent();
        };
        let SessionState::Active(session) = &mut *state else {
            return unsent();
        };
        let Ok(view) = session.favorite_upload_view(&request, count) else {
            return unsent();
        };
        view
    };
    let allowed = owner.allowed.clone();
    let cancel = transfer.0.clone();
    let valid = move || {
        allowed.load(Ordering::Acquire)
            && cancel.load(Ordering::Acquire)
            && feed.load(Ordering::Acquire)
            && foreground.load(Ordering::Acquire)
    };
    envelope(
        owner
            .runtime
            .block_on(view.upload_favorite(request, files, valid)),
    )
}

#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_favorite_into(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    fd: i32,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Input {
        generation: u64,
        account: String,
        selection: crate::native_session::favorite_assets::Selection,
    }
    let Some((owner, transfer)) = (unsafe { handle.as_ref().zip(transfer.as_ref()) }) else {
        return envelope(problem("invalid_handle"));
    };
    let Some(request) = (unsafe { checked_bytes(control, len, 4096) })
        .and_then(|raw| serde_json::from_slice::<Input>(raw).ok())
    else {
        return envelope(problem("invalid_request"));
    };
    if fd < 0
        || !owner.is_allowed()
        || !transfer.0.load(Ordering::Acquire)
        || tokio::runtime::Handle::try_current().is_ok()
    {
        return envelope(problem("cancelled"));
    }
    let Some((feed, foreground)) = owner.foreground.interactive_permit(request.generation) else {
        return envelope(problem("cancelled"));
    };
    let Ok(owned) = (unsafe { BorrowedFd::borrow_raw(fd) }).try_clone_to_owned() else {
        return envelope(problem("invalid_request"));
    };
    let view = {
        let Some(state) = owner.lock_operation_wait(Duration::from_secs(3)) else {
            return envelope(problem("busy"));
        };
        let SessionState::Active(session) = &*state else {
            return envelope(problem("invalid_state"));
        };
        match session.media_view() {
            Ok(view) => view,
            Err(e) => return envelope(session_problem(e)),
        }
    };
    let allowed = owner.allowed.clone();
    let cancel = transfer.0.clone();
    let valid = move || {
        allowed.load(Ordering::Acquire)
            && cancel.load(Ordering::Acquire)
            && feed.load(Ordering::Acquire)
            && foreground.load(Ordering::Acquire)
    };
    let result = crate::native_transport::with_media_downlink(&transfer.1, || {
        owner.runtime.block_on(async {
            tokio::time::timeout(
                Duration::from_secs(240),
                view.download_favorite_asset(
                    &request.account,
                    request.selection,
                    owned.into(),
                    transfer.1.clone(),
                    &owner.channels_covers,
                    valid.clone(),
                ),
            )
            .await
        })
    });
    envelope(match result {
        Ok(Ok(receipt)) if valid() => {
            json!({"kind":"verifiedFile", "verifiedFile": receipt, "account":request.account})
        }
        Ok(Err(error)) if valid() => {
            problem(crate::native_session::favorite_assets::failure(&error))
        }
        _ => problem("media_unavailable"),
    })
}

/// # Safety
/// The session, control, writable staging descriptor and transfer live until return.
#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_file_into(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    fd: i32,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let Some(transfer) = (unsafe { transfer.as_ref() }) else {
        return envelope(problem("invalid_request"));
    };
    let Some(request) = (unsafe { checked_bytes(control, len, MAX_REQUEST) })
        .and_then(|bytes| serde_json::from_slice::<FileLookupInput>(bytes).ok())
    else {
        return envelope(problem("invalid_request"));
    };
    if fd < 0 || !transfer.0.load(Ordering::Acquire) {
        return envelope(problem("cancelled"));
    }
    let Ok(owned) = (unsafe { BorrowedFd::borrow_raw(fd) }).try_clone_to_owned() else {
        return envelope(problem("invalid_request"));
    };
    envelope(crate::native_transport::with_media_downlink(
        &transfer.1,
        || handle.fetch_file_into(request, std::fs::File::from(owned), transfer.0.clone()),
    ))
}

/// Stream one selected video into an empty readable private descriptor.
///
/// # Safety
/// All inputs must stay live; the caller closes its FD and discards partial
/// data on all failures. No other reader or writer may access it during transfer.
#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_video_into(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    fd: i32,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let Some(transfer) = (unsafe { transfer.as_ref() }) else {
        return envelope(problem("invalid_request"));
    };
    let Some(request) = (unsafe { checked_bytes(control, len, MAX_REQUEST) })
        .and_then(|bytes| serde_json::from_slice::<VideoLookupInput>(bytes).ok())
    else {
        return envelope(problem("invalid_request"));
    };
    if fd < 0 || !transfer.0.load(Ordering::Acquire) {
        return envelope(problem("cancelled"));
    }
    let Ok(owned) = (unsafe { BorrowedFd::borrow_raw(fd) }).try_clone_to_owned() else {
        return envelope(problem("invalid_request"));
    };
    envelope(crate::native_transport::with_media_downlink(
        &transfer.1,
        || handle.fetch_video_into(request, std::fs::File::from(owned), transfer.0.clone()),
    ))
}

fn picture_packet(input: &FileLookupInput) -> Option<Vec<u8>> {
    if input.packet.is_empty() || input.packet.len() > crate::pictures::MAX_PACKET.div_ceil(3) * 4 {
        return None;
    }
    STANDARD.decode(&input.packet).ok()
}

/// Check a saved media record and its sender before starting a separate forward.
///
/// # Safety
/// The JSON buffer must remain readable for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn xm_forward_source_eligible(control: *const u8, len: usize) -> u8 {
    u8::from(
        unsafe { checked_bytes(control, len, MAX_REQUEST) }
            .and_then(|b| serde_json::from_slice::<crate::forward_media::Lookup>(b).ok())
            .is_some_and(|lookup| lookup.eligible()),
    )
}

/// Read an export offer from a stored, message-bound packet without networking.
/// Zero means unavailable; UINT64_MAX means available without an announced size.
///
/// # Safety
/// The control buffer must stay live for the call.
#[no_mangle]
pub unsafe extern "C" fn xm_original_picture_offer(control: *const u8, len: usize) -> u64 {
    let Some(input) = (unsafe { checked_bytes(control, len, MAX_REQUEST) })
        .and_then(|bytes| serde_json::from_slice::<OriginalPictureLookup>(bytes).ok())
    else {
        return 0;
    };
    let Some(packet) = picture_packet(&input.image) else {
        return 0;
    };
    crate::pictures::original_plan(
        &packet,
        &input.account,
        &input.image.thread,
        &input.image.server_id,
    )
    .map(|plan| plan.expected_bytes().unwrap_or(u64::MAX))
    .unwrap_or(0)
}

/// Return a nonzero reservation for this authenticated message variant, with
/// no network access. Small unknown thumbnail and voice offers are capped.
///
/// # Safety
/// Keep the JSON buffer readable for the call.
#[no_mangle]
pub unsafe extern "C" fn xm_media_prefetch_reservation(control: *const u8, len: usize) -> u64 {
    let Some(input) = (unsafe { checked_bytes(control, len, MAX_REQUEST) })
        .and_then(|bytes| serde_json::from_slice::<PrefetchLookup>(bytes).ok())
    else {
        return 0;
    };
    let Some(bytes) = picture_packet(&input.media) else {
        return 0;
    };
    let (account, thread, id) = (
        input.account.as_str(),
        input.media.thread.as_str(),
        input.media.server_id.as_str(),
    );
    match input.kind {
        PrefetchKind::Thumbnail
        | PrefetchKind::Standard
        | PrefetchKind::Original
        | PrefetchKind::VideoPoster => {
            let variant = match input.kind {
                PrefetchKind::Thumbnail => crate::pictures::Variant::Thumbnail,
                PrefetchKind::Standard => crate::pictures::Variant::Standard,
                PrefetchKind::Original => crate::pictures::Variant::Original,
                _ => crate::pictures::Variant::VideoPoster,
            };
            crate::pictures::plan_for(&bytes, account, thread, id, variant)
                .and_then(|plan| crate::pictures::preview_reservation(&plan, variant))
        }
        PrefetchKind::Voice => crate::voices::offered(&bytes, account, thread, id)
            .and_then(|offer| offer.prefetch_reservation()),
        PrefetchKind::Sticker => {
            crate::stickers::original_for(&bytes, account, thread, id).map(|offer| {
                match input.limit {
                    Some(limit) => offer.bounded_reservation(limit),
                    None => offer.reservation(),
                }
            })
        }
        PrefetchKind::StickerLength => crate::stickers::original_for(&bytes, account, thread, id)
            .map(|offer| offer.expected_length()),
        PrefetchKind::StickerThumbnail => {
            crate::stickers::thumbnails_for(&bytes, account, thread, id).map(|offer| {
                input.limit.map_or_else(
                    || offer.reservation(),
                    |limit| offer.bounded_reservation(limit),
                )
            })
        }
        PrefetchKind::StickerRecovery => {
            crate::stickers::scoped_thumbnails(&bytes, account, thread, id, true)
                .map(|offer| offer.reservation())
        }
    }
    .unwrap_or(0)
}

/// Fetch a bounded, cancellable picture preview; no source bytes cross to UI.
///
/// # Safety
/// Keep pointers and the transfer alive for the call; free the reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_picture_preview(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let result = (|| {
        let handle = unsafe { handle.as_ref() }?;
        let transfer = unsafe { transfer.as_ref() }?;
        let input = unsafe { checked_bytes(control, len, MAX_REQUEST) }?;
        let input = serde_json::from_slice::<PictureRead>(input).ok()?;
        Some(crate::native_transport::with_media_downlink(
            &transfer.1,
            || handle.fetch_picture(input, transfer.0.clone()),
        ))
    })();
    envelope(result.unwrap_or_else(|| problem("invalid_request")))
}

/// Stream the original from the account's message into an empty readable FD.
///
/// # Safety
/// All inputs must stay live. No competing reader or writer may touch the
/// descriptor during the call. Discard partial data and free the reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_original_picture_into(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    fd: i32,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let Some(transfer) = (unsafe { transfer.as_ref() }) else {
        return envelope(problem("invalid_request"));
    };
    let Some(input) = (unsafe { checked_bytes(control, len, MAX_REQUEST) })
        .and_then(|bytes| serde_json::from_slice::<OriginalPictureDownloadInput>(bytes).ok())
    else {
        return envelope(problem("invalid_request"));
    };
    if fd < 0 || !handle.is_allowed() || !transfer.0.load(Ordering::Acquire) {
        return envelope(problem("cancelled"));
    }
    let Ok(owned) = (unsafe { BorrowedFd::borrow_raw(fd) }).try_clone_to_owned() else {
        return envelope(problem("invalid_request"));
    };
    envelope(crate::native_transport::with_media_downlink(
        &transfer.1,
        || handle.fetch_original_picture_into(input, owned.into(), transfer.0.clone()),
    ))
}

/// Write a verified Channels MP4 to an empty private descriptor. No URL or playback credential is returned.
/// # Safety
/// All inputs must stay live. No other reader or writer may access the descriptor during transfer.
/// The caller discards it on failure and frees the returned receipt exactly once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_channels_into(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    fd: i32,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let Some(transfer) = (unsafe { transfer.as_ref() }) else {
        return envelope(problem("invalid_request"));
    };
    let Some(request) = (unsafe { checked_bytes(control, len, MAX_REQUEST) })
        .and_then(|bytes| serde_json::from_slice::<ChannelsLookupInput>(bytes).ok())
    else {
        return envelope(problem("invalid_request"));
    };
    if fd < 0 || !transfer.0.load(Ordering::Acquire) {
        return envelope(problem("cancelled"));
    }
    let Ok(owned) = (unsafe { BorrowedFd::borrow_raw(fd) }).try_clone_to_owned() else {
        return envelope(problem("invalid_request"));
    };
    envelope(handle.fetch_channels_into(request, owned.into(), transfer))
}

/// Returns a verified movie or a null reply. Never returns partial bytes.
/// # Safety
/// Keep the handle and control readable and free the returned reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_video(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
) -> XMNativeReply {
    let bytes = (|| {
        let handle = unsafe { handle.as_ref() }?;
        let control = unsafe { checked_bytes(control, len, MAX_REQUEST) }?;
        handle.fetch_video(serde_json::from_slice::<VideoLookupInput>(control).ok()?)
    })();
    raw_reply(bytes, crate::videos::MAX_BYTES)
}

/// Submit recorded mono 16 kHz signed 16-bit little-endian PCM using Rust SILK.
/// # Safety
/// Keep pointers readable during the call; free the returned reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_send_voice(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    pcm: *const u8,
    pcm_len: usize,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let control = unsafe { checked_bytes(control, len, 4096) }
        .and_then(|bytes| serde_json::from_slice::<PictureInput>(bytes).ok());
    let pcm = unsafe { checked_bytes(pcm, pcm_len, crate::voices::MAX_PCM) };
    match (control, pcm) {
        (Some(input), Some(pcm)) => envelope(handle.send_voice(input, pcm)),
        _ => envelope(delivery_result(TextOutcome::NotSubmitted)),
    }
}

/// Raw verified WAVE bytes on success, or a null reply.
/// # Safety
/// Keep pointers readable during the call; free the returned reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_voice(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    transfer: *const XMFileTransfer,
) -> XMNativeReply {
    let output = (|| {
        let handle = unsafe { handle.as_ref() }?;
        let transfer = unsafe { transfer.as_ref() }?;
        let control = unsafe { checked_bytes(control, len, MAX_REQUEST) }?;
        let input = serde_json::from_slice::<VoiceRead>(control).ok()?;
        Some(crate::native_transport::with_media_downlink(
            &transfer.1,
            || handle.fetch_voice(input, transfer.0.clone()),
        ))
    })();
    match output {
        Some(Ok(bytes)) => raw_reply(Some(bytes), crate::voices::MAX_WAV),
        Some(Err(error)) => envelope(session_problem(error)),
        None => raw_reply(None, crate::voices::MAX_WAV),
    }
}

/// Header detection only; the upstream decoder still validates packet framing.
/// # Safety
/// The caller must keep the prefix readable for this call.
#[no_mangle]
pub unsafe extern "C" fn xm_is_silk_prefix(input: *const u8, len: usize) -> u8 {
    u8::from(unsafe { checked_bytes(input, len, 10) }.is_some_and(wechat_protocol::silk::is_silk))
}

/// Wrap local 16 kHz mono little-endian PCM, including multi-part recordings.
/// # Safety
/// Keep input readable for the call; free the returned reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_voice_pcm_wav(input: *const u8, len: usize) -> XMNativeReply {
    let wav = unsafe { checked_bytes(input, len, crate::voices::MAX_WAV - 44) }
        .and_then(crate::voices::wrap_pcm);
    raw_reply(wav, crate::voices::MAX_WAV)
}

#[cfg(test)]
#[test]
fn voice_pcm_bridge_checks_samples_and_silk_prefixes() {
    let pcm = [1, 0, 255, 255];
    let reply = unsafe { xm_voice_pcm_wav(pcm.as_ptr(), pcm.len()) };
    assert_eq!(reply.len, 48);
    let bytes = unsafe { std::slice::from_raw_parts(reply.bytes, reply.len) };
    assert_eq!(bytes, wechat_protocol::silk::wav(&[1, -1]).unwrap());
    unsafe { xm_session_reply_free(reply) };
    assert_eq!(unsafe { xm_voice_pcm_wav(pcm.as_ptr(), 3) }.len, 0);
    for prefix in [b"#!SILK_V3".as_slice(), b"\x02#!SILK_V3", b"RIFF"] {
        assert_eq!(
            unsafe { xm_is_silk_prefix(prefix.as_ptr(), prefix.len()) },
            u8::from(wechat_protocol::silk::is_silk(prefix))
        );
    }
}

/// Decode a locally chosen SILK file without opening a network session.
/// # Safety
/// Keep the input buffer live during the call; free the reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_decode_imported_silk(input: *const u8, len: usize) -> XMNativeReply {
    let wav = (unsafe { checked_bytes(input, len, crate::voices::MAX_ENCODED) })
        .and_then(crate::voices::to_wav);
    raw_reply(wav, crate::voices::MAX_WAV)
}

/// Submit a validated original GIF with the sticker protocol, not image send.
/// # Safety
/// Keep pointers readable during the call; free the returned reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_send_sticker(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    gif: *const u8,
    gif_len: usize,
) -> XMNativeReply {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    let control = unsafe { checked_bytes(control, len, 4096) }
        .and_then(|bytes| serde_json::from_slice::<PictureInput>(bytes).ok());
    let gif = unsafe { checked_bytes(gif, gif_len, crate::stickers::MAX_SEND_BYTES) };
    match (control, gif) {
        (Some(input), Some(gif)) => envelope(handle.send_sticker(input, gif)),
        _ => envelope(delivery_result(TextOutcome::NotSubmitted)),
    }
}

/// Return verified original bytes or a separate bounded preview. The
/// status is a fixed local diagnostic, never raw server or transport detail.
/// # Safety
/// Keep input readable, status writable and non-null trace storage writable for 256 bytes; free the reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_fetch_sticker(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    transfer: *const XMFileTransfer,
    status: *mut u8,
    trace_out: *mut u8,
    trace_len: usize,
) -> XMNativeReply {
    use crate::stickers::{ReadError, ReadTrace};
    let trace = ReadTrace::default();
    let result = (|| {
        let handle = unsafe { handle.as_ref() }.ok_or(ReadError::Cancelled)?;
        let transfer = unsafe { transfer.as_ref() }.ok_or(ReadError::Cancelled)?;
        let control =
            unsafe { checked_bytes(control, len, MAX_REQUEST) }.ok_or(ReadError::NoSource)?;
        let input =
            serde_json::from_slice::<BudgetedRead>(control).map_err(|_| ReadError::NoSource)?;
        crate::native_transport::with_media_downlink(&transfer.1, || {
            handle.fetch_sticker(input, transfer.0.clone(), &trace)
        })
    })();
    if !trace_out.is_null() && trace_len == crate::stickers::TRACE_BYTES {
        trace.copy_into(unsafe { std::slice::from_raw_parts_mut(trace_out, trace_len) });
    }
    let result = result.and_then(|bytes| {
        if (1..=crate::stickers::MAX_DOWNLOAD).contains(&bytes.len()) {
            Ok(bytes)
        } else {
            Err(ReadError::Integrity)
        }
    });
    if let Some(out) = unsafe { status.as_mut() } {
        *out = result.as_ref().err().map_or(0, |error| *error as u8);
    }
    raw_reply(result.ok(), crate::stickers::MAX_DOWNLOAD)
}

/// Local draft check. Use the same limits as chat send and Saved, without a session.
/// # Safety
/// Keep the declared input readable for this call.
#[no_mangle]
pub unsafe extern "C" fn xm_sticker_can_send(input: *const u8, len: usize) -> u8 {
    u8::from(
        unsafe { checked_bytes(input, len, crate::stickers::MAX_SEND_BYTES) }
            .is_some_and(|bytes| crate::stickers::valid_image(bytes, true)),
    )
}

/// Decode a bounded still from already verified sticker bytes; never
/// substitute the converted bytes for the caller's original.
/// # Safety
/// Keep input readable for the call and free the owned reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_sticker_still_preview(input: *const u8, len: usize) -> XMNativeReply {
    let still = unsafe { checked_bytes(input, len, crate::stickers::MAX_DOWNLOAD) }
        .and_then(|bytes| crate::stickers::still_preview(bytes).ok());
    raw_reply(still, crate::stickers::MAX_DOWNLOAD)
}

/// Read a verified media original from a known Saved item or added pack.
/// # Safety
/// Keep the control and handle live through the call, status writable and non-null trace storage writable for 256 bytes; free the reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_library_sticker(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    status: *mut u8,
    trace_out: *mut u8,
    trace_len: usize,
) -> XMNativeReply {
    use crate::stickers::{ReadError, ReadTrace};
    let trace = ReadTrace::default();
    let result = (|| {
        let handle = unsafe { handle.as_ref() }.ok_or(ReadError::Cancelled)?;
        if !handle.is_allowed() || tokio::runtime::Handle::try_current().is_ok() {
            return Err(ReadError::Cancelled);
        }
        let control =
            unsafe { checked_bytes(control, len, MAX_REQUEST) }.ok_or(ReadError::NoSource)?;
        let asset = serde_json::from_slice::<crate::sticker_library::Asset>(control)
            .map_err(|_| ReadError::NoSource)?;
        let prepared = {
            let state = handle
                .lock_operation_wait(Duration::from_secs(15))
                .ok_or(ReadError::Busy)?;
            let SessionState::Active(session) = &*state else {
                return Err(ReadError::Cancelled);
            };
            session
                .prepare_library_asset(asset)
                .map_err(|_| ReadError::NoSource)?
        };
        handle
            .runtime
            .block_on(prepared.run_traced(|| handle.is_allowed(), Some(&trace)))
    })();
    if !trace_out.is_null() && trace_len == crate::stickers::TRACE_BYTES {
        trace.copy_into(unsafe { std::slice::from_raw_parts_mut(trace_out, trace_len) });
    }
    let result = result.and_then(|bytes| {
        if (1..=crate::stickers::MAX_DOWNLOAD).contains(&bytes.len()) {
            Ok(bytes)
        } else {
            Err(ReadError::Integrity)
        }
    });
    if let Some(out) = unsafe { status.as_mut() } {
        *out = result.as_ref().err().map_or(0, |error| *error as u8);
    }
    raw_reply(result.ok(), crate::stickers::MAX_DOWNLOAD)
}

/// Acquire and verify a scoped pack archive, or resume a retained locator.
/// # Safety
/// Keep the handle and control readable, and free the returned reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_download_sticker_pack(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
) -> XMNativeReply {
    let media = (|| {
        let owner = unsafe { handle.as_ref() }?;
        if !owner.is_allowed() || tokio::runtime::Handle::try_current().is_ok() {
            return None;
        }
        let data = unsafe { checked_bytes(control, len, 4096) }?;
        let request = serde_json::from_slice(data).ok()?;
        let mut state = owner.lock_operation()?;
        let SessionState::Active(session) = &mut *state else {
            return None;
        };
        let media = owner
            .runtime
            .block_on(session.sticker_pack_archive(request, owner.allowed.clone()))
            .ok()?;
        owner.is_allowed().then_some(media)
    })();
    raw_reply(media, crate::pack_archive::MAX_WIRE)
}

/// Transform a user-selected still or GIF locally. There is no session or I/O.
/// # Safety
/// Keep both declared buffers readable and free the reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_make_sticker(
    control: *const u8,
    len: usize,
    source: *const u8,
    source_len: usize,
) -> XMNativeReply {
    let output = (|| {
        let options = serde_json::from_slice(unsafe { checked_bytes(control, len, 4096) }?).ok()?;
        let bytes = unsafe { checked_bytes(source, source_len, crate::sticker_maker::MAX_SOURCE) }?;
        crate::sticker_maker::prepare(bytes, options).ok()
    })();
    raw_reply(output, crate::stickers::MAX_GIF)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PreparedSave {
    operation: String,
    id: String,
}

/// Upload an explicit prepared GIF for Saved; this never sends it to a chat.
/// # Safety
/// Keep the handle and declared buffers live during the call; free the reply once.
#[no_mangle]
pub unsafe extern "C" fn xm_session_save_prepared_sticker(
    handle: *const XMNativeSession,
    control: *const u8,
    len: usize,
    gif: *const u8,
    gif_len: usize,
) -> XMNativeReply {
    let Some(owner) = (unsafe { handle.as_ref() }) else {
        return envelope(problem("invalid_handle"));
    };
    if !owner.is_allowed() || tokio::runtime::Handle::try_current().is_ok() {
        return envelope(problem("cancelled"));
    }
    let input = unsafe { checked_bytes(control, len, 4096) }
        .and_then(|bytes| serde_json::from_slice::<PreparedSave>(bytes).ok());
    let contents = unsafe { checked_bytes(gif, gif_len, crate::stickers::MAX_GIF) };
    let (Some(input), Some(contents)) = (input, contents) else {
        return envelope(problem("invalid_request"));
    };
    let Some(mut state) = owner.lock_operation() else {
        return envelope(problem("busy"));
    };
    let SessionState::Active(session) = &mut *state else {
        return envelope(problem("invalid_state"));
    };
    envelope(owner.read_result(
        owner.runtime.block_on(session.save_prepared_sticker(
            &input.operation,
            &input.id,
            contents,
            owner.allowed.clone(),
        )),
        "library",
    ))
}

/// Revoke a session. Safe alongside a call; does not free it.
///
/// # Safety
/// Non-null handle must remain live until this returns.
#[no_mangle]
pub unsafe extern "C" fn xm_session_cancel(handle: *const XMNativeSession) {
    if let Some(handle) = unsafe { handle.as_ref() } {
        handle.close();
    }
}

/// Enable or revoke the foreground scope without doing network I/O. The
/// generation is required for every automatically scheduled inbox request.
///
/// # Safety
/// The non-null handle must remain live until this returns.
#[no_mangle]
pub unsafe extern "C" fn xm_session_push_foreground(
    handle: *const XMNativeSession,
    active: u8,
) -> u64 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    match active {
        1 => match handle.scene.lock() {
            Ok(scene) if !scene.paused && handle.is_allowed() => {
                handle.foreground.enable().unwrap_or(0)
            }
            _ => 0,
        },
        0 => {
            handle.foreground.disable();
            0
        }
        _ => 0,
    }
}

/// Subscribe a foreground generation to local wake signals. Passing a null
/// callback removes only one matching context.
///
/// # Safety
/// Keep the handle live for the call, and the callback/context live until
/// removal or scope revocation returns. The callback must not reenter the bridge.
#[no_mangle]
pub unsafe extern "C" fn xm_session_set_push_wake(
    handle: *const XMNativeSession,
    generation: u64,
    callback: Option<WakeCallback>,
    context: *mut c_void,
) -> u8 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    u8::from(
        (callback.is_none() || handle.is_allowed())
            && handle
                .foreground
                .set_wake(generation, callback, context as usize),
    )
}

/// Keep the already-live phone socket through a normal scene transition.
/// No socket is opened and no background execution is requested.
///
/// # Safety
/// The handle must remain live until this returns.
#[no_mangle]
pub unsafe extern "C" fn xm_session_enter_passive_push(
    handle: *const XMNativeSession,
    generation: u64,
) -> u8 {
    unsafe { xm_session_enter_passive_push_ex(handle, generation, 0) }
}

/// Keep the already-live phone socket through a scene transition, optionally
/// permitting push-socket reconnects when background audio keep-alive is active.
///
/// # Safety
/// The handle must remain live until this returns.
#[no_mangle]
pub unsafe extern "C" fn xm_session_enter_passive_push_ex(
    handle: *const XMNativeSession,
    generation: u64,
    allow_reconnect: u8,
) -> u8 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    u8::from(handle.scene.lock().is_ok_and(|scene| {
        !scene.paused
            && handle.is_allowed()
            && handle.direct_cdn
            && handle
                .foreground
                .enter_passive_with_reconnect(generation, allow_reconnect != 0)
    }))
}

/// Resume the existing phone socket only if its passive generation is still live.
///
/// # Safety
/// The handle must remain live until this returns.
#[no_mangle]
pub unsafe extern "C" fn xm_session_resume_passive_push(
    handle: *const XMNativeSession,
    generation: u64,
) -> u8 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    u8::from(handle.scene.lock().is_ok_and(|scene| {
        !scene.paused
            && handle.is_allowed()
            && handle.direct_cdn
            && handle.foreground.resume_passive(generation)
    }))
}

/// Publish the foreground system path to the current direct connection.
///
/// # Safety
/// The handle must remain live until this returns.
#[no_mangle]
pub unsafe extern "C" fn xm_session_set_push_network_path(
    handle: *const XMNativeSession,
    generation: u64,
    path: u8,
) -> u8 {
    let (Some(handle), Some(path)) = (unsafe { handle.as_ref() }, NetworkPath::from_ffi(path))
    else {
        return 0;
    };
    u8::from(handle.scene.lock().is_ok_and(|scene| {
        !scene.paused
            && handle.is_allowed()
            && handle.direct_cdn
            && handle.foreground.set_network_path(generation, path)
    }))
}

/// Consume coalesced local events without updating the committed cursor.
///
/// # Safety
/// Keep the handle live until this returns.
#[no_mangle]
pub unsafe extern "C" fn xm_session_take_push_events(
    handle: *const XMNativeSession,
    generation: u64,
) -> u64 {
    (unsafe { handle.as_ref() })
        .filter(|owner| owner.is_allowed())
        .and_then(|owner| owner.foreground.take_events(generation).ok())
        .map_or(0, |snapshot| snapshot.event_bits())
}

/// Supply a committed cursor to heartbeat without acknowledging any hints.
///
/// # Safety
/// Keep the handle live, and make a nonempty buffer readable until return.
#[no_mangle]
pub unsafe extern "C" fn xm_session_update_push_cursor(
    handle: *const XMNativeSession,
    generation: u64,
    cursor: *const u8,
    len: usize,
) -> u8 {
    let Some(handle) = (unsafe { handle.as_ref() }).filter(|owner| owner.is_allowed()) else {
        return 0;
    };
    let bytes = if len == 0 {
        &[]
    } else {
        let Some(bytes) = (unsafe { checked_bytes(cursor, len, crate::MAX_CURSOR) }) else {
            return 0;
        };
        bytes
    };
    u8::from(
        handle
            .foreground
            .set_cursor(generation, bytes.to_vec())
            .is_ok(),
    )
}

/// Park or reopen the same in-memory owner without network I/O.
///
/// # Safety
/// The non-null handle must remain live until this returns.
#[no_mangle]
pub unsafe extern "C" fn xm_session_set_scene_parked(
    handle: *const XMNativeSession,
    parked: u8,
) -> u8 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    match parked {
        1 => u8::from(handle.park_scene()),
        0 => u8::from(handle.resume_scene()),
        _ => 0,
    }
}

/// Preserve only the already-admitted video call. A busy account operation
/// cannot outlive the handoff, so the UI falls back to normal teardown if busy.
///
/// # Safety
/// Keep the handle live and the declared ID buffer readable until return.
#[no_mangle]
pub unsafe extern "C" fn xm_session_suspend_for_call_pip(
    handle: *const XMNativeSession,
    generation: u64,
    id: *const u8,
    len: usize,
) -> u8 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    let Some(id) = (unsafe { checked_bytes(id, len, 64) })
        .and_then(|bytes| std::str::from_utf8(bytes).ok())
        .filter(|id| valid_call_id(id))
    else {
        return 0;
    };
    let Ok(state) = handle.state.try_lock() else {
        return 0;
    };
    let SessionState::Active(session) = &*state else {
        return 0;
    };
    u8::from(
        handle.is_allowed()
            && session
                .voice_call(id, generation)
                .is_some_and(|call| call.can_enter_background_media())
            && handle
                .foreground
                .suspend_for_picture_in_picture(generation, id),
    )
}

/// After cancelling the handle, wait for its revoked notification worker.
/// Must run on a worker thread, not the UI thread.
///
/// # Safety
/// The non-null handle must remain live until this returns.
#[no_mangle]
pub unsafe extern "C" fn xm_session_drain_push(handle: *const XMNativeSession) {
    if let Some(handle) = (unsafe { handle.as_ref() }).filter(|owner| !owner.is_allowed()) {
        handle.foreground.await_stopped();
    }
}

/// Free an owned reply exactly once.
///
/// # Safety
/// Pass an unchanged owned reply returned by this ABI, including null replies.
#[no_mangle]
pub unsafe extern "C" fn xm_session_reply_free(reply: XMNativeReply) {
    if reply.bytes.is_null() {
        return;
    }
    let slice = std::ptr::slice_from_raw_parts_mut(reply.bytes.cast_mut(), reply.len);
    drop(unsafe { Box::from_raw(slice) });
}

/// Free an idle, uniquely held session.
///
/// # Safety
/// Non-null handle must be the original pointer, with no concurrent calls or
/// cancellations. It may not be used after this call.
#[no_mangle]
pub unsafe extern "C" fn xm_session_free(handle: *mut XMNativeSession) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_group_qrcode_action() {
        let req =
            decode_control(br#"{"action":"group_qrcode","generation":1,"room":"123@chatroom"}"#);
        assert!(matches!(
            req,
            Some(Request::GroupQrCode { generation: 1, ref room }) if room == "123@chatroom"
        ));
    }

    #[test]
    fn decodes_mobile_feature_actions() {
        for (payload, expected) in [
            (r#"{"action":"mobile_feature","generation":1,"feature":"personal_qrcode","params":{"style":0}}"#, "personal_qrcode"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"translate_text","params":{"text":"hello","target_lang":"zh_CN"}}"#, "translate_text"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"send_location","params":{"recipient":"wxid_a","latitude":31.2,"longitude":121.4,"name":"Test"}}"#, "send_location"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"mod_pat_suffix","params":{"suffix":"的头"}}"#, "mod_pat_suffix"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"get_online_info","params":{}}"#, "get_online_info"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"global_web_search","params":{"query":"swift","category":"articles"}}"#, "global_web_search"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"text_status_icons","params":{}}"#, "text_status_icons"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"ting_action","params":{"op":"discover"}}"#, "ting_action"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"finder_action","params":{"op":"search","query":"test"}}"#, "finder_action"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"finder_prefix_keystream","params":{"media_url":"https://finder.video.qq.com/a.mp4","decode_key":"123"}}"#, "finder_prefix_keystream"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"migration_inspect_qr","params":{"raw_uri":"weixin://dl/chatmigrate?ip=192.168.1.2&port=9900"}}"#, "migration_inspect_qr"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"get_own_profile","params":{}}"#, "get_own_profile"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"ext_device_action","params":{"op":"lock","device_type":14,"uuid":"u1"}}"#, "ext_device_action"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"biz_menu_click","params":{"biz_username":"gh_test","button_id":1,"key":"k1"}}"#, "biz_menu_click"),
            (r#"{"action":"mobile_feature","generation":1,"feature":"werun_like","params":{"username":"wxid_f","rank_id":"r1","like":true}}"#, "werun_like"),
        ] {
            let req = decode_control(payload.as_bytes());
            assert!(
                matches!(req, Some(Request::MobileFeature { ref feature, .. }) if feature == expected),
                "failed to decode {expected}"
            );
            if let Some(Request::MobileFeature { feature, params, .. }) = req {
                assert!(crate::mobile_features::decode_mobile_command(&feature, params).is_ok());
            }
        }
        let big_b64 = "A".repeat(100_000);
        let big_req = format!(
            r#"{{"action":"mobile_feature","generation":1,"feature":"upload_hd_head_img","params":{{"jpeg_base64":"{big_b64}"}}}}"#
        );
        assert!(matches!(
            decode_control(big_req.as_bytes()),
            Some(Request::MobileFeature { ref feature, .. }) if feature == "upload_hd_head_img"
        ));
    }

    #[test]
    fn decodes_web_a8key_action() {
        let req = decode_control(
            br#"{"action":"web_a8key","generation":1,"url":"https://mp.weixin.qq.com/s/abc","scene":1,"reason":0,"platform":"ios","friend_username":"wxid_a","cookie_base64":"AQID"}"#,
        );
        assert!(matches!(
            req,
            Some(Request::WebA8Key { generation: 1, scene: 1, ref url, .. })
                if url == "https://mp.weixin.qq.com/s/abc"
        ));
    }

    #[test]
    fn sync_recovery_is_opt_in_and_foreground_only() {
        let control = |action: &str, recover| {
            let mut value = json!({"action":action,"generation":7,"cursor":[1,2]});
            if recover {
                value["recover_short"] = json!(true);
            }
            decode_control(value.to_string().as_bytes())
        };
        for enabled in [false, true] {
            assert!(matches!(
                control("foreground_sync", enabled),
                Some(Request::ForegroundSync { generation: 7, cursor, recover_short })
                    if cursor == [1, 2] && recover_short == enabled
            ));
        }
        assert!(control("passive_sync", true).is_none());
        assert!(control("passive_sync", false).is_some());
        assert_eq!(session_problem(SessionError::SyncPage("sync_add"))["error"], "sync_add");
    }

    #[test]
    fn miniprogram_card_requires_typed_foreground_fields() {
        let value = serde_json::json!({
            "action": "send_mini_program_card", "generation": 2,
            "operation": "offline_fixture", "account": "self", "recipient": "peer",
            "confirmed_recipient": "peer", "client_id": 40, "created_at": 1,
            "card": { "session_id":"mp_1","app_id":"wx123","username":"gh_unit@app",
                "version":12,"title":"sample","description":"","path":"pages/home","thumb_url":"" }
        });
        assert!(matches!(
            decode_control(value.to_string().as_bytes()),
            Some(Request::SendMiniProgramCard { generation: 2, ref card, .. })
                if card.app_id == "wx123" && card.session_id == "mp_1"
        ));
        for field in ["generation", "confirmed_recipient", "account"] {
            let mut invalid = value.clone();
            invalid.as_object_mut().unwrap().remove(field);
            assert!(decode_control(invalid.to_string().as_bytes()).is_none());
        }
        let mut invalid = value;
        invalid["card"]["xml"] = serde_json::json!("raw");
        assert!(decode_control(invalid.to_string().as_bytes()).is_none());
    }

    #[test]
    fn decodes_miniprogram_actions() {
        let launch_req = decode_control(
            br#"{"action":"miniprogram_launch","generation":2,"launch":{"appId":"wx123","scene":1007,"pagePath":"pages/index/index"}}"#,
        );
        assert!(matches!(
            launch_req,
            Some(Request::MiniProgramLaunch { generation: 2, ref launch, cache_dir: None, launch_id: None })
                if launch.app_id == "wx123" && launch.scene == 1007
        ));

        let asset_req = decode_control(
            br#"{"action":"miniprogram_asset","generation":2,"session_id":"mp_1","path":"/__boot__.html"}"#,
        );
        assert!(matches!(
            asset_req,
            Some(Request::MiniProgramAsset { generation: 2, ref session_id, ref path })
                if session_id == "mp_1" && path == "/__boot__.html"
        ));

        let bridge_req = decode_control(
            br#"{"action":"miniprogram_bridge","generation":2,"session_id":"mp_1","method":"login","params":{}}"#,
        );
        assert!(matches!(
            bridge_req,
            Some(Request::MiniProgramBridge { generation: 2, ref method, .. }) if method == "login"
        ));

        let usage_req = decode_control(
            br#"{"action":"miniprogram_usage_list","generation":2,"history_count":20,"cache_dir":"/tmp/mp"}"#,
        );
        assert!(matches!(
            usage_req,
            Some(Request::MiniProgramUsageList {
                generation: 2,
                history_count: Some(20),
                cache_dir: Some(ref dir),
            }) if dir == "/tmp/mp"
        ));

        let attr_req = decode_control(
            br#"{"action":"miniprogram_attr_lookup","generation":2,"app_id":"wx123","cache_dir":"/tmp/mp"}"#,
        );
        assert!(matches!(
            attr_req,
            Some(Request::MiniProgramAttrLookup {
                generation: 2,
                app_id: Some(ref aid),
                username: None,
                cache_dir: Some(ref dir),
            }) if aid == "wx123" && dir == "/tmp/mp"
        ));

        let batch_req = decode_control(
            br#"{"action":"miniprogram_attr_batch","generation":2,"items":[{"app_id":"wx123","username":"gh_123@app"}],"cache_dir":"/tmp/mp"}"#,
        );
        assert!(matches!(
            batch_req,
            Some(Request::MiniProgramAttrBatch {
                generation: 2,
                ref items,
                cache_dir: Some(ref dir),
            }) if items.len() == 1 && items[0].app_id.as_deref() == Some("wx123") && dir == "/tmp/mp"
        ));

        let search_req = decode_control(
            br#"{"action":"miniprogram_search","generation":2,"query":"coffee","offset":10,"search_id":"sid","session_id":"sess","cache_dir":"/tmp/mp"}"#,
        );
        assert!(matches!(
            search_req,
            Some(Request::MiniProgramSearch {
                generation: 2,
                ref query,
                offset: 10,
                ref search_id,
                ref session_id,
                cache_dir: Some(ref dir),
            }) if query == "coffee" && search_id == "sid" && session_id == "sess" && dir == "/tmp/mp"
        ));
    }

    #[test]
    fn decodes_send_typing_action() {
        let default_mode = decode_control(
            br#"{"action":"send_typing","generation":3,"thread_id":"wxid_peer","active":true}"#,
        )
        .expect("send_typing default mode");
        assert!(matches!(
            default_mode,
            Request::SendTyping {
                generation: 3,
                ref thread_id,
                active: true,
                mode: crate::typing::TypingMode::Typing,
            } if thread_id == "wxid_peer"
        ));

        let recording = decode_control(
            br#"{"action":"send_typing","generation":3,"thread_id":"wxid_peer","active":false,"mode":"recording"}"#,
        )
        .expect("send_typing recording mode");
        assert!(matches!(
            recording,
            Request::SendTyping {
                generation: 3,
                ref thread_id,
                active: false,
                mode: crate::typing::TypingMode::Recording,
            } if thread_id == "wxid_peer"
        ));

        assert!(decode_control(
            br#"{"action":"send_typing","generation":3,"thread_id":"wxid_peer","active":true,"extra":1}"#,
        )
        .is_none());

        let take = decode_control(br#"{"action":"take_typing_pushes","generation":3}"#)
            .expect("take_typing_pushes");
        assert!(matches!(
            take,
            Request::TakeTypingPushes { generation: 3 }
        ));

        let call_diag = decode_control(br#"{"action":"call_diagnostics","generation":3}"#)
            .expect("call_diagnostics");
        assert!(matches!(
            call_diag,
            Request::CallDiagnostics { generation: 3 }
        ));
    }

    #[test]
    fn large_reply_envelope_is_scoped_to_miniprogram_asset() {
        let asset = decode_control(
            br#"{"action":"miniprogram_asset","generation":2,"session_id":"mp_1","path":"/app-service.js"}"#,
        )
        .expect("asset request");
        assert_eq!(reply_limit_for(&asset), MAX_MINIPROGRAM_ASSET_REPLY);
        assert!(MAX_MINIPROGRAM_ASSET_REPLY > MAX_REPLY);

        let bridge = decode_control(
            br#"{"action":"miniprogram_bridge","generation":2,"session_id":"mp_1","method":"login","params":{}}"#,
        )
        .expect("bridge request");
        assert_eq!(reply_limit_for(&bridge), MAX_REPLY);
    }

    #[test]
    fn large_asset_envelope_accepts_over_16_mib_and_default_still_rejects() {
        let accepted = envelope_with_limit(
            json!({
                "kind": "miniprogram_asset",
                "bodyBase64": "A".repeat(MAX_REPLY + 16),
            }),
            MAX_MINIPROGRAM_ASSET_REPLY,
        );
        assert!(accepted.len > MAX_REPLY);
        assert!(!accepted.bytes.is_null());
        let value: Value = serde_json::from_slice(unsafe {
            std::slice::from_raw_parts(accepted.bytes, accepted.len)
        })
        .unwrap();
        assert_eq!(value["kind"], "miniprogram_asset");
        unsafe { xm_session_reply_free(accepted) };

        let rejected = envelope(json!({
            "kind": "miniprogram_asset",
            "bodyBase64": "A".repeat(MAX_REPLY + 16),
        }));
        let text = std::str::from_utf8(unsafe {
            std::slice::from_raw_parts(rejected.bytes, rejected.len)
        })
        .unwrap();
        assert!(text.contains("invalid_reply_size"));
        unsafe { xm_session_reply_free(rejected) };
    }

    #[test]
    fn decodes_sync_openim_contacts_action() {
        let req = decode_control(
            br#"{"action":"sync_openim_contacts","generation":7,"message_cursor":[1,2,3]}"#,
        );
        assert!(matches!(
            req,
            Some(Request::SyncOpenImContacts {
                generation: 7,
                message_cursor, ..
            }) if message_cursor == vec![1, 2, 3]
        ));
    }

    #[test]
    fn large_control_limits_are_specific_to_the_forward_action() {
        let draft = serde_json::json!({
            "account":"a","source":"s","recipient":"r","title":"title","operation":"id","created_at":1,"items":[]
        });
        fn padded(v: serde_json::Value, n: usize) -> Vec<u8> {
            let mut out = serde_json::to_vec(&v).unwrap();
            out.resize(n, b' ');
            out
        }
        let forward =
            serde_json::json!({"action":"send_combined_forward","generation":1,"draft":draft});
        assert!(matches!(
            decode_control(&padded(forward.clone(), MAX_CONTACT_REQUEST + 1)),
            Some(Request::SendCombinedForward { .. })
        ));
        assert!(decode_control(&padded(forward, MAX_FORWARD_REQUEST + 1)).is_none());
        let mut one =
            serde_json::json!({"action":"send_saved_record_forward","generation":1,"draft":draft});
        one["draft"]["items"] = serde_json::json!([{"id":"42","sender":"s","time":1,"name":"S","time_label":"now","text":"history","card":{"record":{"xml":"x","title":"t","transcript":"x"}}}]);
        assert!(matches!(
            decode_control(&padded(one.clone(), MAX_REQUEST + 1)),
            Some(Request::SendSavedRecordForward { .. })
        ));
        assert!(decode_control(&padded(one.clone(), 1024 * 1024 + 1)).is_none());
        one["draft"]["items"][0]["card"] =
            serde_json::json!({"web":{"url":"https://example.com","title":"web"}});
        assert!(decode_control(&padded(one.clone(), MAX_REQUEST + 1)).is_none());
        one["action"] = serde_json::json!("send_saved_card_forward");
        assert!(decode_control(&padded(one.clone(), MAX_REQUEST + 1)).is_none());
        one["action"] = serde_json::json!("send_saved_rich_forward");
        assert!(decode_control(&padded(one.clone(), MAX_REQUEST + 1)).is_none());
        one["draft"]["items"][0]["card"] = serde_json::json!({"rich":{"kind":3,"fields":{"url":"https://example.com"},"identity":{},"separate":true}});
        assert!(matches!(
            decode_control(&padded(one.clone(), MAX_REQUEST + 1)),
            Some(Request::SendSavedRichForward { .. })
        ));
        assert!(decode_control(&padded(one, 768 * 1024 + 1)).is_none());
        let text = serde_json::json!({"action":"send_forward_text","generation":1,"draft":{"account":"self","source":"a","recipient":"b","confirmed_recipient":"b","client_id":47,"created_at":1,"operation":"op","body":"hi","part":0,"count":1,"source_id":"44"}});
        assert!(matches!(
            decode_control(&padded(text.clone(), MAX_REQUEST + 1)),
            Some(Request::SendForwardText { .. })
        ));
        assert!(decode_control(&padded(text, 400 * 1024 + 1)).is_none());
        let ordinary = serde_json::json!({"action":"send_text","account":"self","recipient":"b","confirmed_recipient":"b","client_id":47,"created_at":1,"operation":"op","body":"hi","mentions":[]});
        assert!(decode_control(&padded(ordinary, MAX_REQUEST + 1)).is_none());
        let contacts = serde_json::json!({"action":"contact_changes","generation":1,"contact_cursor":"","message_cursor":[],"continuation":false});
        assert!(matches!(
            decode_control(&padded(contacts.clone(), MAX_CONTACT_REQUEST)),
            Some(Request::ContactChanges { .. })
        ));
        assert!(decode_control(&padded(contacts, MAX_CONTACT_REQUEST + 1)).is_none());
        assert!(decode_control(&padded(serde_json::json!({"action":"send_pat","generation":1,"chat_username":"s","patted_username":"p"}), MAX_REQUEST+1)).is_none());
    }

    #[test]
    fn cloud_catalog_routes_are_typed_and_scoped() {
        let mut input = json!({"action":"cloud_favorite_catalog","generation":1,"account":"fixture",
            "request":{"item":{"id":14,"sequence":8},"edit":{"operation":"ab".repeat(16),"revision":"12".repeat(32),
                "change":{"kind":"bind","id":1}}}});
        assert!(matches!(
            serde_json::from_value::<Request>(input.clone()),
            Ok(Request::CloudFavoriteCatalog { .. })
        ));
        input["request"]["edit"]["change"]["name"] = json!("wrong-field");
        assert!(serde_json::from_value::<Request>(input.clone()).is_err());
        input["request"] = json!({"item":{"id":14}});
        assert!(serde_json::from_value::<Request>(input.clone()).is_err());
        input["request"] = json!({});
        assert!(serde_json::from_value::<Request>(input.clone()).is_ok());
        input.as_object_mut().unwrap().remove("account");
        assert!(serde_json::from_value::<Request>(input).is_err());
    }

    #[test]
    fn favorites_rejects_retired_routes_and_write_fields() {
        for action in [
            "cloud_favorite_note_body",
            "cloud_favorite_chat_record",
            "cloud_favorite_upload_profile",
        ] {
            assert!(serde_json::from_value::<Request>(
                serde_json::json!({"action":action,"account":"fixture","generation":1})
            )
            .is_err());
        }
        let legacy = serde_json::json!({"action":"cloud_favorite_write","account":"fixture","generation":1,
            "command":{"kind":"save_note","operation":"0123456789abcdef0123456789abcdef","paragraphs":["text"]}});
        assert!(serde_json::from_value::<Request>(legacy).is_err());
    }

    #[test]
    fn sticker_library_ffi_failure_exposes_only_numeric_diagnostic() {
        assert_eq!(
            session_problem(SessionError::StickerLibraryRejected(-17)),
            json!({"kind":"error","error":"sticker_library_rejected","stickerServiceCode":-17}),
        );
        assert!(session_problem(SessionError::Terminal)
            .get("stickerServiceCode")
            .is_none());
    }

    #[test]
    fn pairing_mismatch_returns_only_a_valid_hint_for_local_direct_setup() {
        assert_eq!(
            pairing_account_mismatch(false, "wxid_fixture"),
            problem("account_mismatch")
        );
        assert_eq!(
            pairing_account_mismatch(true, "not a canonical ID"),
            problem("account_mismatch")
        );
        assert_eq!(
            pairing_account_mismatch(true, ""),
            problem("account_mismatch")
        );
        let reply = pairing_account_mismatch(true, "wxid_fixture");
        assert_eq!(reply["error"], "account_mismatch");
        assert_eq!(reply["pairedAccountHint"], "wxid_fixture");
        assert!(reply.get("account").is_none());
    }

    #[test]
    fn pairing_renewal_defaults_to_auto_and_invalid_budget_does_not_consume_connector() {
        let old: Request = serde_json::from_str(r#"{"action":"begin"}"#).unwrap();
        assert!(matches!(
            old,
            Request::Begin {
                login_options: None,
                login_remaining_ms: None,
                lan: None,
                qr_refreshes: 3,
                reuse_saved: false
            }
        ));
        let manual: Request =
            serde_json::from_str(r#"{"action":"begin","qr_refreshes":0}"#).unwrap();
        assert!(matches!(
            manual,
            Request::Begin {
                login_options: None,
                login_remaining_ms: None,
                lan: None,
                qr_refreshes: 0,
                reuse_saved: false
            }
        ));
        let candidate: Request =
            serde_json::from_str(r#"{"action":"begin","qr_refreshes":4}"#).unwrap();
        let options = NativeOptions::default();
        let endpoints = ApprovedTcp::new([
            (options.short_host.clone(), "192.0.2.1:80".parse().unwrap()),
            (options.long_host.clone(), "192.0.2.2:80".parse().unwrap()),
        ])
        .unwrap();
        let device = DeviceProfile::generate("synthetic-only".into()).unwrap();
        let connector =
            NativeConnector::with_approved_tcp(options, endpoints, device, "fixture".into())
                .unwrap();
        let owner = XMNativeSession::new(SessionState::Ready(connector, "fixture".into())).unwrap();
        // No connection occurs: validation precedes consumption of Ready.
        assert_eq!(owner.call(candidate), problem("invalid_configuration"));
        let reuse: Request = serde_json::from_str(
            r#"{"action":"begin","qr_refreshes":3,"reuse_saved":true}"#,
        )
        .unwrap();
        assert_eq!(owner.call(reuse), problem("vault_unavailable"));
        assert!(serde_json::from_str::<Request>(
            r#"{"action":"begin","reuse_saved":true,"key_info":[1]}"#
        )
        .is_err());
        assert!(matches!(
            &*owner.state.lock().unwrap(),
            SessionState::Ready(_, _)
        ));
    }

    #[test]
    fn pairing_strategy_and_timeout_match_core_before_network() {
        use LoginStrategy::*;
        let action = |name| serde_json::from_value::<Request>(json!({"action":name})).unwrap();
        for (strategy, allow_qr, restore, saved, qr) in [
            (Auto, true, true, true, true),
            (Auto, false, true, true, false),
            (SavedDevice, true, false, true, false),
            (SavedDevice, false, false, true, false),
            (Qr, true, false, false, true),
            (Qr, false, false, false, false),
        ] {
            let policy = LoginOptions { strategy, allow_qr, ..Default::default() };
            assert_eq!(policy.permits(&action("resume")), restore);
            assert_eq!(policy.permits(&action("begin_saved_device")), saved);
            assert_eq!(policy.permits(&action("begin")), qr);
        }
        let mut policy = LoginOptions::default();
        assert_eq!(policy.timeout_seconds, 300);
        for seconds in [0, 9, 10, 300, 900, 901] {
            policy.timeout_seconds = seconds;
            assert_eq!(policy.permits(&action("begin")), (10..=900).contains(&seconds));
        }
        policy.timeout_seconds = 900;
        for (name, valid) in [("a".repeat(100), true), ("名".repeat(34), false),
                              (" ".into(), false), ("bad\nname".into(), false)] {
            policy.computer_name = Some(name);
            assert_eq!(policy.permits(&action("begin")), valid);
        }
    }

    #[test]
    fn pairing_cannot_enable_qr_or_extend_timeout_during_a_login() {
        let options = NativeOptions::default();
        let pins = ApprovedTcp::new([
            (options.short_host.clone(), "192.0.2.1:80".parse().unwrap()),
            (options.long_host.clone(), "192.0.2.2:80".parse().unwrap()),
        ]).unwrap();
        let connector = NativeConnector::with_approved_tcp(
            options, pins, DeviceProfile::generate("synthetic-only".into()).unwrap(), "fixture".into()
        ).unwrap();
        let owner = XMNativeSession::new(SessionState::Ready(connector, "test".into())).unwrap();
        let request = |action, allow, seconds| serde_json::from_value::<Request>(json!({
            "action": action,
            "login_options": {"strategy":"auto","allow_qr":allow,"timeout_seconds":seconds}
        })).unwrap();
        assert_eq!(owner.call(request("resume", false, 10)), problem("vault_unavailable"));
        for invalid in [request("begin", false, 10), request("begin", true, 10), request("resume", false, 900)] {
            assert_eq!(owner.call(invalid), problem("invalid_configuration"));
        }
    }

    #[test]
    fn pairing_login_deadline_applies_before_vault_access_on_every_entry() {
        for action in ["resume", "begin_saved_device", "begin"] {
            let options = NativeOptions::default();
            let pins = ApprovedTcp::new([
                (options.short_host.clone(), "192.0.2.1:80".parse().unwrap()),
                (options.long_host.clone(), "192.0.2.2:80".parse().unwrap()),
            ])
            .unwrap();
            let connector = NativeConnector::with_approved_tcp(
                options,
                pins,
                DeviceProfile::generate("synthetic-only".into()).unwrap(),
                "fixture".into(),
            )
            .unwrap();
            let owner = XMNativeSession::new(SessionState::Ready(connector, "test".into())).unwrap();
            let expired = json!({"action": action, "login_remaining_ms": 0});
            assert_eq!(owner.call(serde_json::from_value(expired).unwrap()), problem("expired"));
            assert!(matches!(&*owner.state.lock().unwrap(), SessionState::Closed));
            let invalid = json!({"action": action, "login_remaining_ms": -1});
            assert!(serde_json::from_value::<Request>(invalid).is_err());
        }
    }

    #[test]
    fn mobile_pairing_watcher_stops_an_in_flight_read_without_network() {
        let owner = XMNativeSession::new(SessionState::Closed).unwrap();
        owner.runtime.block_on(async {
            let retire = async {
                tokio::time::sleep(Duration::from_millis(20)).await;
                owner.close();
                std::future::pending::<()>().await;
            };
            let ended = tokio::time::timeout(Duration::from_millis(500), async {
                tokio::select! {
                    _ = owner.pairing_cancelled() => true,
                    _ = retire => false,
                }
            })
            .await
            .unwrap();
            assert!(ended && !owner.is_allowed());
        });
    }

    #[test]
    fn direct_route_probe_uses_only_the_two_bootstrap_pins_and_sends_no_bytes() {
        use std::net::{IpAddr, Ipv6Addr};
        use tokio::io::AsyncReadExt;
        let pin = |host: &str, address: &str| Endpoint {
            host: host.into(),
            address: address.parse().unwrap(),
        };
        let mut profile = direct_profile(
            "wxid_fixture",
            vec![
                pin(DIRECT_SHORT_HOST, "8.8.8.8:80"),
                pin(DIRECT_LONG_HOST, "[2606:4700:4700::1111]:80"),
                pin("finder.video.qq.com", "1.0.0.1:443"),
            ],
        )
        .unwrap();
        let bootstrap = direct_bootstrap_transport(&profile).unwrap();
        assert!(
            bootstrap.permits(DIRECT_SHORT_HOST, 80) && bootstrap.permits(DIRECT_LONG_HOST, 80)
        );
        assert!(!bootstrap.permits(DIRECT_SHORT_HOST, 443));
        assert!(!bootstrap.permits("finder.video.qq.com", 443));

        profile.endpoints[0].address = "0.0.0.0:80".parse().unwrap();
        let invalid = serde_json::to_vec(&profile).unwrap();
        let reply = unsafe { xm_session_probe_direct_routes(invalid.as_ptr(), invalid.len()) };
        let body = unsafe { std::slice::from_raw_parts(reply.bytes, reply.len) };
        assert_eq!(
            serde_json::from_slice::<Value>(body).unwrap()["error"],
            "invalid_configuration"
        );
        unsafe {
            xm_session_reply_free(reply);
        }

        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        runtime.block_on(async {
            for ip in [
                IpAddr::V4(Ipv4Addr::LOCALHOST),
                IpAddr::V6(Ipv6Addr::LOCALHOST),
            ] {
                let listener = tokio::net::TcpListener::bind(SocketAddr::new(ip, 0))
                    .await
                    .unwrap();
                let addr = listener.local_addr().unwrap();
                let tcp = ApprovedTcp::new([(DIRECT_SHORT_HOST.into(), addr)]).unwrap();
                assert!(!probe_pinned_route(&tcp, DIRECT_LONG_HOST, addr.port()).await);
                assert!(probe_pinned_route(&tcp, DIRECT_SHORT_HOST, addr.port()).await);
                let (mut server, _) =
                    tokio::time::timeout(Duration::from_secs(1), listener.accept())
                        .await
                        .unwrap()
                        .unwrap();
                let n = tokio::time::timeout(Duration::from_secs(1), server.read(&mut [0; 1]))
                    .await
                    .unwrap()
                    .unwrap();
                assert_eq!(n, 0, "probe socket must close with no payload");
            }
        });
    }

    #[test]
    fn direct_discovery_publishes_only_verified_account_with_the_qr_device() {
        let seed = direct_profile(
            DIRECT_DISCOVERY_ACCOUNT,
            vec![
                Endpoint {
                    host: DIRECT_SHORT_HOST.into(),
                    address: "8.8.8.8:80".parse().unwrap(),
                },
                Endpoint {
                    host: DIRECT_LONG_HOST.into(),
                    address: "1.1.1.1:80".parse().unwrap(),
                },
            ],
        )
        .unwrap();
        let bytes = serde_json::to_vec(&seed).unwrap();
        let pending = XMNativeSession::provision_discovery(&bytes, [4; 16]).unwrap();
        assert!(pending.remembered().is_none());
        assert!(XMNativeSession::provision_refreshed_direct(&bytes, &bytes, [4; 16]).is_none());
        assert_eq!(
            pending.call(Request::AcceptDiscovered {
                account: "wxid_fixture".into()
            }),
            problem("invalid_state")
        );
        assert_eq!(pending.call(Request::Finish {}), problem("invalid_state"));
        assert_eq!(
            pending.call(Request::SavedStatus {}),
            problem("vault_unavailable")
        );

        let mut verified = crate::session_vault::tests::accepted();
        verified.own_username = "wxid_verified".into();
        assert!(discovered_profile(&bytes, &verified).is_none());
        verified.device = seed.device.clone();
        let final_bytes = discovered_profile(&bytes, &verified).unwrap();
        let mut final_profile = decode_direct(&final_bytes).unwrap();
        assert_eq!(final_profile.account, "wxid_verified");
        assert!(XMNativeSession::provision_discovery(&final_bytes, [4; 16]).is_none());
        assert!(
            XMNativeSession::provision_refreshed_direct(&final_bytes, &final_bytes, [4; 16])
                .is_some()
        );
        final_profile.account = DIRECT_DISCOVERY_ACCOUNT.into();
        assert_eq!(serde_json::to_vec(&final_profile).unwrap(), bytes);
        for invalid in ["", "someone@example.test", DIRECT_DISCOVERY_ACCOUNT] {
            verified.own_username = invalid.into();
            assert!(discovered_profile(&bytes, &verified).is_none());
        }
    }

    #[test]
    fn phone_direct_profile_accepts_system_login_routes_without_public_ip_filter() {
        let seed = |host: &str, addr: &str| Endpoint {
            host: host.into(),
            address: addr.parse().unwrap(),
        };
        let endpoint = |host, port, addresses: &[&str]| {
            choose_direct_pin(
                host,
                port,
                addresses.iter().map(|v| v.parse().unwrap()).collect(),
            )
        };
        let v6 = "[2606:4700:4700::1111]:80";
        let v4 = "8.8.8.8:80";
        for host in [DIRECT_SHORT_HOST, DIRECT_LONG_HOST] {
            assert_eq!(endpoint(host, 80, &[v6, v4]), Some(v6.parse().unwrap()));
            assert_eq!(endpoint(host, 80, &[v4, v6]), Some(v4.parse().unwrap()));
            assert_eq!(endpoint(host, 80, &[v6]), Some(v6.parse().unwrap()));
            for address in [
                "127.0.0.1:80",
                "10.0.0.1:80",
                "100.64.0.1:80",
                "198.18.0.1:80",
                "192.0.2.1:80",
                "[::ffff:8.8.8.8]:80",
                "[fe80::1%1]:80",
            ] {
                assert_eq!(
                    endpoint(host, 80, &[address]),
                    Some(address.parse().unwrap())
                );
                assert_eq!(
                    endpoint(host, 80, &[address, v6]),
                    Some(address.parse().unwrap())
                );
            }
            for mixed in [
                "0.0.0.0:80",
                "224.0.0.1:80",
                "255.255.255.255:80",
                "[::]:80",
                "8.8.8.8:443",
            ] {
                assert!(endpoint(host, 80, &[v6, mixed]).is_none());
                assert!(endpoint(host, 80, &[mixed, v6]).is_none());
            }
            assert!(endpoint(host, 80, &[]).is_none());
            assert!(endpoint(host, 80, &[v4; 33]).is_none());
        }
        assert_eq!(
            endpoint(
                DEEPSEEK_SUMMARY_HOST,
                443,
                &["[2606:4700:4700::1111]:443", "8.8.8.8:443"]
            ),
            Some("8.8.8.8:443".parse().unwrap())
        );
        let endpoints = vec![
            seed("short.weixin.qq.com", "8.8.8.8:80"),
            seed("long.weixin.qq.com", "1.1.1.1:80"),
            seed("finder.video.qq.com", "1.0.0.1:443"),
        ];
        let mut profile = direct_profile("wxid_fixture", endpoints).unwrap();
        let approved = serde_json::to_vec(&profile).unwrap();
        assert_eq!(
            unsafe { xm_session_is_direct_profile(approved.as_ptr(), approved.len()) },
            1
        );
        // This constructs the same existing Rust owner offline; it never calls Begin.
        assert!(XMNativeSession::provision(&approved, None).is_some());
        profile.endpoints.pop();
        profile.endpoints.push(seed("example.test", "8.8.8.8:443"));
        assert!(
            !valid_direct_profile(&profile),
            "never allow a third-party destination"
        );
        profile.endpoints.pop();
        profile
            .endpoints
            .push(seed("short.weixin.qq.com", "8.8.4.4:80"));
        assert!(
            !valid_direct_profile(&profile),
            "never accept duplicate pins"
        );
        profile.endpoints.pop();
        profile.endpoints.pop();
        assert!(
            !valid_direct_profile(&profile),
            "both bootstrap roles are mandatory"
        );
        for invalid in [
            "",
            " account",
            "display name",
            "https://example.test",
            "wxid\0x",
        ] {
            assert!(!direct_account(invalid));
            let error =
                unsafe { xm_session_prepare_direct_profile(invalid.as_ptr(), invalid.len()) };
            let bytes = unsafe { std::slice::from_raw_parts(error.bytes, error.len) };
            assert_eq!(
                serde_json::from_slice::<Value>(bytes).unwrap()["error"],
                "invalid_account"
            );
            unsafe { xm_session_reply_free(error) };
        }
    }

    #[test]
    fn direct_webhook_requires_a_public_exact_url_and_fresh_consent() {
        const FIRST: &str = "https://hooks.example.com/inbox";
        const SECOND: &str = "https://notify.example.com/events";
        assert_eq!(
            direct_webhook_host(FIRST).as_deref(),
            Some("hooks.example.com")
        );
        for url in [
            "http://hooks.example.com/inbox",
            "https://hooks.example.com/",
            "https://hooks.example.com:443/inbox",
            "https://hooks.example.com/inbox?secret=x",
            "https://hooks.example.com/inbox#anchor",
            "https://user@hooks.example.com/inbox",
            "https://127.0.0.1/inbox",
            "https://8.8.8.8/inbox",
            "https://hooks.localhost/inbox",
            "https://my-hook.local/inbox",
            "https://finder.video.qq.com/inbox",
            "https://api.deepseek.com/inbox",
            "https://HOoks.example.com/inbox",
        ] {
            assert!(direct_webhook_host(url).is_none(), "{url}");
        }
        let pins = || {
            vec![
                Endpoint {
                    host: "short.weixin.qq.com".into(),
                    address: "8.8.8.8:80".parse().unwrap(),
                },
                Endpoint {
                    host: "long.weixin.qq.com".into(),
                    address: "1.1.1.1:80".parse().unwrap(),
                },
            ]
        };
        let original = direct_profile("wxid_fixture", pins()).unwrap();
        let baseline = serde_json::to_vec(&original).unwrap();
        let public = "8.8.4.4:443".parse().unwrap();
        let local = "192.168.1.3:443".parse().unwrap();
        assert!(
            set_direct_webhook(decode_direct(&baseline).unwrap(), Some((FIRST, local))).is_none()
        );
        assert!(choose_direct_pin("hooks.example.com", 443, vec![public, local]).is_none());
        let first =
            set_direct_webhook(decode_direct(&baseline).unwrap(), Some((FIRST, public))).unwrap();
        let first_bytes = serde_json::to_vec(&first).unwrap();
        let first_approval = first.keyword_webhook_approval.as_ref().unwrap();
        assert_eq!(first_approval.len(), 32);
        let refresh = replace_direct_pins(decode_direct(&first_bytes).unwrap(), pins()).unwrap();
        assert_eq!(
            refresh.keyword_webhook_approval.as_ref(),
            Some(first_approval)
        );
        let same = set_direct_webhook(decode_direct(&first_bytes).unwrap(), Some((FIRST, public)))
            .unwrap();
        assert_ne!(same.keyword_webhook_approval.as_ref(), Some(first_approval));
        let second =
            set_direct_webhook(decode_direct(&first_bytes).unwrap(), Some((SECOND, public)))
                .unwrap();
        assert_eq!(second.keyword_webhook_urls, [SECOND]);
        assert!(second
            .endpoints
            .iter()
            .all(|pin| pin.host != "hooks.example.com"));
        assert!(direct_routes_match(&original, &second));
        let routed =
            XMNativeSession::provision_refreshed_direct(&first_bytes, &baseline, [7; 16]).unwrap();
        let legacy =
            XMNativeSession::provision_refreshed_direct(&baseline, &baseline, [7; 16]).unwrap();
        assert!(legacy
            .vault
            .as_ref()
            .unwrap()
            .same_test_slot(routed.vault.as_ref().unwrap()));
        let removed = set_direct_webhook(second, None).unwrap();
        assert!(
            removed.keyword_webhook_urls.is_empty() && removed.keyword_webhook_approval.is_none()
        );
        assert!(removed
            .endpoints
            .iter()
            .all(|pin| pin.host != "notify.example.com"));
    }

    #[test]
    fn direct_deepseek_requires_exact_opt_in_and_keeps_the_wechat_vault() {
        let pin = |host: &str, address: &str| Endpoint {
            host: host.into(),
            address: address.parse().unwrap(),
        };
        let seed = || {
            vec![
                pin("short.weixin.qq.com", "8.8.8.8:80"),
                pin("long.weixin.qq.com", "1.1.1.1:80"),
            ]
        };
        let original = direct_profile("wxid_fixture", seed()).unwrap();
        let baseline = serde_json::to_vec(&original).unwrap();
        assert!(original.summary_model_urls.is_empty());
        assert!(!direct_hosts()
            .iter()
            .any(|(host, _)| *host == DEEPSEEK_SUMMARY_HOST));
        let mut unapproved = decode_direct(&baseline).unwrap();
        unapproved
            .endpoints
            .push(pin(DEEPSEEK_SUMMARY_HOST, "8.8.4.4:443"));
        assert!(!valid_direct_profile(&unapproved));
        for invalid in ["10.0.0.6:443", "8.8.4.4:80", "127.0.0.1:443"] {
            assert!(set_direct_deepseek(
                decode_direct(&baseline).unwrap(),
                Some(invalid.parse().unwrap())
            )
            .is_none());
        }
        let enabled = set_direct_deepseek(
            decode_direct(&baseline).unwrap(),
            Some("8.8.4.4:443".parse().unwrap()),
        )
        .unwrap();
        assert!(direct_routes_match(&original, &enabled));
        assert_eq!(enabled.summary_model_urls, [DEEPSEEK_SUMMARY_URL]);
        let json = serde_json::to_vec(&enabled).unwrap();
        let routed =
            XMNativeSession::provision_refreshed_direct(&json, &baseline, [7; 16]).unwrap();
        let legacy =
            XMNativeSession::provision_refreshed_direct(&baseline, &baseline, [7; 16]).unwrap();
        assert!(legacy
            .vault
            .as_ref()
            .unwrap()
            .same_test_slot(routed.vault.as_ref().unwrap()));
        let mut wrong_path = decode_direct(&json).unwrap();
        wrong_path.summary_model_urls =
            ["https://api.deepseek.com/v2/chat/completions".into()].to_vec();
        assert!(!valid_direct_profile(&wrong_path));
        let mut no_pin = decode_direct(&json).unwrap();
        no_pin
            .endpoints
            .retain(|rule| rule.host != DEEPSEEK_SUMMARY_HOST);
        assert!(!valid_direct_profile(&no_pin));
        let refresh = replace_direct_pins(decode_direct(&json).unwrap(), seed()).unwrap();
        assert!(refresh
            .endpoints
            .iter()
            .any(|rule| rule.host == DEEPSEEK_SUMMARY_HOST));
        let result = set_direct_deepseek(decode_direct(&json).unwrap(), None).unwrap();
        assert!(
            result.summary_model_urls.is_empty()
                && result
                    .endpoints
                    .iter()
                    .all(|rule| rule.host != DEEPSEEK_SUMMARY_HOST)
        );
        assert!(direct_routes_match(&original, &result));
    }

    #[test]
    fn retired_automation_actions_are_not_bridge_requests() {
        for action in ["keyword_webhook", "summary_model"] {
            assert!(matches!(
                serde_json::from_value::<Request>(json!({"action": action})),
                Err(error) if error.to_string().contains("unknown variant")
            ));
        }
    }

    #[test]
    fn phone_direct_route_coverage_uses_only_validated_pins() {
        let pin = |host: &str, address: &str| Endpoint {
            host: host.into(),
            address: address.parse().unwrap(),
        };
        let basic = || {
            vec![
                pin("short.weixin.qq.com", "1.1.1.1:80"),
                pin("long.weixin.qq.com", "8.8.8.8:80"),
            ]
        };
        let coverage = |profile: &Provisioning| {
            let bytes = serde_json::to_vec(profile).unwrap();
            unsafe { xm_session_direct_route_coverage(bytes.as_ptr(), bytes.len()) }
        };
        let original = direct_profile("wxid_fixture", basic()).unwrap();
        assert_eq!(coverage(&original), 0x01);
        for (mask, host) in [(0x20, DIRECT_SHORT_HOST), (0x40, DIRECT_LONG_HOST)] {
            let mut pins = basic();
            pins.iter_mut()
                .find(|pin| pin.host == host)
                .unwrap()
                .address = "[2606:4700:4700::1111]:80".parse().unwrap();
            pins.push(pin("finder.video.qq.com", "[2606:4700:4700::1001]:443"));
            let dual_stack = direct_profile("wxid_fixture", pins).unwrap();
            assert_eq!(coverage(&dual_stack), 0x11 | mask);
        }

        // The built-in groups can share a host and can be added independently.
        let cases = [
            ("wx.qlogo.cn", 0x03),
            (DIRECT_STICKER_DOWNLOAD_HOST, 0x05),
            ("wwfile.work.weixin.qq.com", 0x09),
            ("finder.video.qq.com", 0x11),
            ("wxapp.tc.qq.com", 0x15),
        ];
        for (host, expected) in cases {
            let mut endpoints = basic();
            endpoints.push(pin(host, "9.9.9.9:443"));
            let fresh = direct_profile("wxid_fixture", endpoints).unwrap();
            assert_eq!(coverage(&fresh), expected, "{host}");
        }
        let mut refreshed_pins = basic();
        refreshed_pins.extend(cases.into_iter().map(|(host, _)| pin(host, "9.9.9.9:443")));
        let old_bytes = serde_json::to_vec(&original).unwrap();
        let mut refreshed =
            replace_direct_pins(decode_direct(&old_bytes).unwrap(), refreshed_pins).unwrap();
        assert_eq!(coverage(&refreshed), 0x1f);
        assert!(direct_routes_match(&original, &refreshed));
        assert_eq!(coverage(&original), 0x01, "vault binding remains unchanged");

        // Private, duplicate and unrecognized pins do not produce partial UI results.
        refreshed
            .endpoints
            .push(pin("finder.video.qq.com", "1.1.1.1:443"));
        assert_eq!(coverage(&refreshed), 0);
        refreshed.endpoints.pop();
        refreshed
            .endpoints
            .push(pin("media.example.invalid", "1.1.1.1:443"));
        assert_eq!(coverage(&refreshed), 0);
        refreshed.endpoints.pop();
        refreshed
            .endpoints
            .iter_mut()
            .find(|entry| entry.host == "finder.video.qq.com")
            .unwrap()
            .address = "127.0.0.1:443".parse().unwrap();
        assert_eq!(coverage(&refreshed), 0);

        let external = set_direct_webhook(
            original,
            Some((
                "https://hooks.example.com/inbox",
                "8.8.4.4:443".parse().unwrap(),
            )),
        )
        .unwrap();
        assert_eq!(
            coverage(&external),
            0x01,
            "external destinations are not media coverage"
        );
    }

    #[test]
    fn phone_direct_cover_routes_only_use_the_built_in_public_pins() {
        let pin = |host: &str, address: &str| Endpoint {
            host: host.into(),
            address: address.parse().unwrap(),
        };
        let mut profile = direct_profile(
            "wxid_fixture",
            vec![
                pin("short.weixin.qq.com", "1.1.1.1:80"),
                pin("long.weixin.qq.com", "8.8.8.8:80"),
                pin("finder.video.qq.com", "1.1.1.1:443"),
                pin("wxapp.tc.qq.com", "8.8.8.8:443"),
                pin(DIRECT_STICKER_DOWNLOAD_HOST, "9.9.9.9:443"),
            ],
        )
        .unwrap();
        let bytes = serde_json::to_vec(&profile).unwrap();
        let owner = XMNativeSession::provision_refreshed_direct(&bytes, &bytes, [1; 16]).unwrap();
        assert!(owner
            .channels_covers
            .permits("https://finder.video.qq.com/fixture.jpg"));
        assert!(owner
            .channels_covers
            .permits("https://wxapp.tc.qq.com/251/20304/stodownload?v=1"));
        for refused in [
            "https://vweixinf.tc.qq.com/251/20304/stodownload",
            "https://short.weixin.qq.com/fixture.jpg",
            "https://wxapp.tc.qq.com.invalid/fixture.jpg",
            "http://wxapp.tc.qq.com/fixture.jpg",
        ] {
            assert!(!owner.channels_covers.permits(refused), "{refused}");
        }
        let integrator = XMNativeSession::provision(&bytes, None).unwrap();
        assert!(!integrator
            .channels_covers
            .permits("https://finder.video.qq.com/fixture.jpg"));

        // Existing setups with no optional pins cannot silently resolve one.
        profile.endpoints.retain(|rule| rule.address.port() == 80);
        let old = serde_json::to_vec(&profile).unwrap();
        let owner = XMNativeSession::provision_refreshed_direct(&old, &old, [1; 16]).unwrap();
        assert!(!owner
            .channels_covers
            .permits("https://finder.video.qq.com/fixture.jpg"));
        profile.channels_cover_hosts.push("outside.example".into());
        assert!(!valid_direct_profile(&profile));
    }

    #[test]
    fn phone_direct_refresh_changes_pins_without_rebinding_the_vault() {
        let pin = |host: &str, address: &str| Endpoint {
            host: host.into(),
            address: address.parse().unwrap(),
        };
        let old = direct_profile(
            "wxid_route_fixture",
            vec![
                pin("short.weixin.qq.com", "8.8.8.8:80"),
                pin("long.weixin.qq.com", "8.8.4.4:80"),
                pin("finder.video.qq.com", "1.0.0.1:443"),
            ],
        )
        .unwrap();
        let anchor = serde_json::to_vec(&old).unwrap();
        let incoming = || {
            vec![
                pin(DIRECT_SHORT_HOST, "[2606:4700:4700::1111]:80"),
                pin(DIRECT_LONG_HOST, "[2606:4700:4700::1001]:80"),
            ]
        };
        assert!(
            replace_direct_pins(
                decode_direct(&anchor).unwrap(),
                vec![pin("long.weixin.qq.com", "9.9.9.9:80"),]
            )
            .is_none(),
            "a mandatory DNS refresh cannot fall back to stale addresses"
        );
        assert!(replace_direct_pins(
            decode_direct(&anchor).unwrap(),
            vec![
                pin("short.weixin.qq.com", "0.0.0.0:80"),
                pin("long.weixin.qq.com", "9.9.9.9:80"),
            ]
        )
        .is_none());
        let mut updated = replace_direct_pins(decode_direct(&anchor).unwrap(), incoming()).unwrap();
        assert!(direct_routes_match(&old, &updated));
        assert_eq!(direct_route_coverage(&updated), 0x71);
        assert!(updated
            .endpoints
            .iter()
            .any(|p| p.host == "finder.video.qq.com"));
        let route = serde_json::to_vec(&updated).unwrap();
        assert_ne!(route, anchor);
        let original_owner = XMNativeSession::provision(&anchor, Some([7; 16])).unwrap();
        let refreshed_owner =
            XMNativeSession::provision_refreshed_direct(&route, &anchor, [7; 16]).unwrap();
        assert!(!original_owner.direct_cdn && refreshed_owner.direct_cdn);
        let unrelated_owner =
            XMNativeSession::provision_refreshed_direct(&route, &anchor, [8; 16]).unwrap();
        let legacy_slot = original_owner.vault.as_ref().unwrap();
        assert!(legacy_slot.same_test_slot(refreshed_owner.vault.as_ref().unwrap()));
        assert!(!legacy_slot.same_test_slot(unrelated_owner.vault.as_ref().unwrap()));
        updated.account = "wxid_different".into();
        let swapped = serde_json::to_vec(&updated).unwrap();
        assert!(XMNativeSession::provision_refreshed_direct(&swapped, &anchor, [7; 16]).is_none());
        updated.account = old.account.clone();
        updated.device.device_id[0] ^= 1;
        let swapped = serde_json::to_vec(&updated).unwrap();
        assert!(XMNativeSession::provision_refreshed_direct(&swapped, &anchor, [7; 16]).is_none());
    }

    fn invoke(handle: *const XMNativeSession, json: &[u8]) -> Value {
        let reply = unsafe { xm_session_call(handle, json.as_ptr(), json.len()) };
        let result =
            serde_json::from_slice(unsafe { std::slice::from_raw_parts(reply.bytes, reply.len) })
                .unwrap();
        unsafe { xm_session_reply_free(reply) };
        result
    }

    #[test]
    fn imported_silk_ffi_decodes_locally_and_refuses_invalid_input() {
        let source = crate::voices::demo_silk().unwrap();
        let reply = unsafe { xm_decode_imported_silk(source.as_ptr(), source.len()) };
        let expected = crate::voices::to_wav(source).unwrap();
        assert_eq!(reply.len, expected.len());
        assert!(!reply.bytes.is_null());
        assert_eq!(
            unsafe { std::slice::from_raw_parts(reply.bytes, reply.len) },
            expected
        );
        unsafe { xm_session_reply_free(reply) };
        for invalid in [b"not-audio".as_slice(), &source[..10]] {
            let rejected = unsafe { xm_decode_imported_silk(invalid.as_ptr(), invalid.len()) };
            assert!(rejected.bytes.is_null() && rejected.len == 0);
            unsafe { xm_session_reply_free(rejected) };
        }
    }

    #[test]
    fn failed_raw_media_reply_is_safe_to_free_for_both_types() {
        let file = unsafe { xm_session_fetch_file(std::ptr::null(), std::ptr::null(), 0) };
        let video = unsafe { xm_session_fetch_video(std::ptr::null(), std::ptr::null(), 0) };
        let voice = unsafe {
            xm_session_fetch_voice(std::ptr::null(), std::ptr::null(), 0, std::ptr::null())
        };
        let sticker = unsafe {
            xm_session_fetch_sticker(
                std::ptr::null(),
                std::ptr::null(),
                0,
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                0,
            )
        };
        for reply in [file, video, voice, sticker] {
            assert!(reply.bytes.is_null());
            assert_eq!(reply.len, 0);
            unsafe { xm_session_reply_free(reply) };
        }
    }

    #[test]
    fn prefetch_reservation_comes_from_the_bound_media_not_the_caller() {
        let lookup_with_limit = |xml: &str, ty, kind: &str, peer: &str, limit: Option<u64>| {
            let packet = crate::fixture_message_kind("peer", "account", xml, 17, 100, ty);
            let data = serde_json::to_vec(&json!({
                "account":"account", "kind":kind, "limit":limit, "media":{
                    "thread":peer, "server_id":"17", "packet":STANDARD.encode(packet)
                }
            }))
            .unwrap();
            unsafe { xm_media_prefetch_reservation(data.as_ptr(), data.len()) }
        };
        let lookup =
            |xml: &str, ty, kind: &str, peer: &str| lookup_with_limit(xml, ty, kind, peer, None);
        let photo = "<msg><img cdnmidimgurl='fixture' length='360' cdnthumburl='small' aeskey='000102030405060708090a0b0c0d0e0f' cdnthumbaeskey='000102030405060708090a0b0c0d0e0f'/></msg>";
        assert_eq!(lookup(photo, 3, "standard", "peer"), 360);
        assert_eq!(lookup(photo, 3, "thumbnail", "peer"), 512 * 1024);
        assert_eq!(lookup(photo, 3, "thumbnail", "other"), 0);
        let voice = "<msg><voicemsg endflag='1' voiceurl='fixture' aeskey='000102030405060708090a0b0c0d0e0f'/></msg>";
        assert_eq!(lookup(voice, 34, "voice", "peer"), 512 * 1024);
        assert_eq!(
            lookup(
                &voice.replace("endflag='1'", "endflag='0'"),
                34,
                "voice",
                "peer"
            ),
            0
        );
        let sticker = "<msg><emoji len='123' md5='0123456789abcdef0123456789abcdef' cdnurl='https://wxapp.tc.qq.com/fixture'/></msg>";
        assert_eq!(lookup(sticker, 47, "sticker", "peer"), 123);
        assert_eq!(lookup(sticker, 47, "voice", "peer"), 0);
        let alternate = sticker.replace(
            "/fixture'/",
            "/fixture' externurl='https://wxapp.tc.qq.com/spare'/",
        );
        assert_eq!(lookup(&alternate, 47, "sticker", "peer"), 246);
        assert_eq!(
            lookup_with_limit(&alternate, 47, "sticker", "peer", Some(160)),
            123
        );
        assert_eq!(
            lookup_with_limit(&alternate, 47, "sticker", "peer", Some(122)),
            0
        );
        assert_eq!(
            lookup_with_limit(&alternate, 47, "sticker", "other", Some(160)),
            0
        );
        assert_eq!(lookup(&alternate, 47, "sticker_length", "peer"), 123);
        let video = "<msg><videomsg cdnvideourl='fixture' length='12000000' aeskey='000102030405060708090a0b0c0d0e0f' cdnthumburl='poster' cdnthumblength='350' cdnthumbaeskey='000102030405060708090a0b0c0d0e0f'/></msg>";
        assert_eq!(lookup(video, 43, "video_poster", "peer"), 350);
        assert_eq!(lookup(video, 62, "video_poster", "peer"), 350);
        assert_eq!(lookup(video, 43, "video_poster", "other"), 0);
        assert_eq!(lookup(video, 43, "thumbnail", "peer"), 0);
        assert_eq!(
            lookup(
                &video.replace("cdnthumblength='350'", "cdnthumblength='524289'"),
                43,
                "video_poster",
                "peer"
            ),
            0
        );
        assert_eq!(
            lookup(
                &video.replace("poster'", "https://example.invalid/poster'"),
                43,
                "video_poster",
                "peer"
            ),
            0
        );
        assert_eq!(
            lookup(
                &video.replace("cdnthumblength='350'", ""),
                43,
                "video_poster",
                "peer"
            ),
            512 * 1024
        );
        let original = "<msg><img cdnbigimgurl='fixture' hdlength='360' aeskey='000102030405060708090a0b0c0d0e0f'/></msg>";
        assert_eq!(lookup(original, 3, "original", "peer"), 360);
        assert_eq!(
            lookup(
                &original.replace("hdlength='360'", ""),
                3,
                "original",
                "peer"
            ),
            0
        );
    }

    #[test]
    fn malformed_and_unprovisioned_calls_fail_without_opening_any_transport() {
        let bad = br#"{"account":"unprovisioned"}"#;
        assert!(unsafe { xm_session_new(bad.as_ptr(), bad.len()) }.is_null());
        assert_eq!(
            invoke(std::ptr::null(), br#"{"action":"begin"}"#)["error"],
            "invalid_handle"
        );
        let session = Box::into_raw(Box::new(
            XMNativeSession::new(SessionState::Closed).unwrap(),
        ));
        assert_eq!(
            invoke(session, br#"{"action":"sync","cursor":[]}"#)["error"],
            "invalid_state"
        );
        assert_eq!(
            invoke(session, br#"{"action":"poll","other":true}"#)["error"],
            "invalid_request"
        );
        unsafe { xm_session_cancel(session) };
        assert_eq!(
            invoke(session, br#"{"action":"begin"}"#)["error"],
            "cancelled"
        );
        unsafe { xm_session_free(session) };
    }

    #[test]
    fn picture_in_picture_bridge_denies_unadmitted_calls_and_non_call_operations() {
        let owner = XMNativeSession::new(SessionState::Closed).unwrap();
        let generation = owner.foreground.enable().unwrap();
        let id = "a".repeat(64);
        let other = "b".repeat(64);
        assert_eq!(
            unsafe { xm_session_suspend_for_call_pip(&owner, generation, id.as_ptr(), id.len()) },
            0
        );
        assert!(owner.lock_operation().is_some());
        assert!(owner
            .foreground
            .suspend_for_picture_in_picture(generation, &id));
        assert!(
            owner.lock_operation().is_none(),
            "binary media admission must also be closed"
        );
        let invoke = |input: Value| owner.call(serde_json::from_value(input).unwrap());
        assert_eq!(
            invoke(json!({"action":"foreground_sync","generation":generation,"cursor":[]})),
            problem("cancelled")
        );
        assert_eq!(
            invoke(json!({"action":"voice_call_state","generation":generation,"id":other})),
            problem("cancelled")
        );
        assert_eq!(
            invoke(json!({"action":"end_voice_call","generation":generation,"id":other})),
            problem("cancelled")
        );
        assert_eq!(
            invoke(json!({"action":"voice_call_state","generation":generation,"id":id})),
            problem("invalid_state")
        );
        assert_eq!(owner.foreground.enable(), Some(generation));
        assert!(owner.lock_operation().is_some());
    }

    #[test]
    fn parked_scene_preserves_owner_but_revokes_read_and_push_admission() {
        let saved = crate::session_vault::tests::accepted();
        let account = saved.own_username.clone();
        let options = NativeOptions::default();
        let tcp = ApprovedTcp::new([
            (options.short_host.clone(), "192.0.2.1:80".parse().unwrap()),
            (options.long_host.clone(), "192.0.2.2:80".parse().unwrap()),
        ])
        .unwrap();
        let native = NativeSession::bind(saved, options, tcp.protocol(), &account).unwrap();
        let owner = XMNativeSession::new(SessionState::Active(native)).unwrap();
        let generation = unsafe { xm_session_push_foreground(&owner, 1) };
        let old_push = owner.foreground.permit(generation).unwrap();
        {
            let busy = owner.lock_operation().unwrap();
            assert!(!owner.park_scene(), "do not park an admitted mutation");
            drop(busy);
        }
        {
            let active = owner.state.lock().unwrap();
            let permit = Arc::new(AtomicBool::new(true));
            owner.scene.lock().unwrap().read = Some(permit.clone());
            let read = SceneRead(&owner.scene, permit);
            assert_eq!(unsafe { xm_session_set_scene_parked(&owner, 1) }, 1);
            assert!(owner.park_scene(), "duplicate scene callback is harmless");
            assert!(!read.1.load(Ordering::Acquire));
            assert!(!old_push.load(Ordering::Acquire));
            assert!(
                !owner.resume_scene(),
                "wait for the cancelled read to drain"
            );
            drop(read);
            drop(active);
        }
        assert!(owner.lock_operation().is_none());
        assert_eq!(
            owner.call(Request::Sync { cursor: vec![] }),
            problem("cancelled")
        );
        assert_eq!(
            owner.call(Request::Directory {
                contacts: 0,
                rooms: 0,
                generation: Some(generation)
            }),
            problem("cancelled")
        );
        assert_eq!(unsafe { xm_session_push_foreground(&owner, 1) }, 0);
        assert_eq!(unsafe { xm_session_set_scene_parked(&owner, 0) }, 1);
        assert!(!owner.resume_scene());
        assert!(
            matches!(&*owner.lock_operation().unwrap(), SessionState::Active(session)
            if session.bound_account() == Ok(account.as_str()))
        );
        let new_generation = unsafe { xm_session_push_foreground(&owner, 1) };
        assert_ne!(new_generation, generation);
        assert!(owner.foreground.permit(generation).is_none());
        assert_eq!(
            owner.call(Request::Directory {
                contacts: 0,
                rooms: 0,
                generation: Some(generation)
            }),
            problem("cancelled")
        );
        assert!(owner.park_scene());
        owner.close();
        assert!(!owner.resume_scene(), "retired owners cannot reopen");
    }

    #[test]
    fn foreground_push_ffi_needs_an_active_account_and_rejects_revoked_generations() {
        unsafe extern "C" fn unexpected(_: *mut c_void) {
            std::process::abort(); // No worker is admitted by this fixture.
        }
        let mut context = 0u8;
        let context = (&mut context as *mut u8).cast::<c_void>();
        let handle = Box::into_raw(Box::new(
            XMNativeSession::new(SessionState::Closed).unwrap(),
        ));
        let generation = unsafe { xm_session_push_foreground(handle, 1) };
        assert_ne!(generation, 0);
        assert_eq!(
            unsafe { xm_session_set_push_wake(handle, generation + 1, Some(unexpected), context) },
            0
        );
        assert_eq!(
            unsafe { xm_session_enter_passive_push(handle, generation) },
            0
        );
        assert_eq!(
            unsafe { xm_session_resume_passive_push(handle, generation) },
            0
        );
        assert_eq!(
            unsafe { xm_session_set_push_network_path(handle, generation + 1, 1) },
            0
        );
        assert_eq!(
            unsafe { xm_session_set_push_network_path(handle, generation, 3) },
            0
        );
        assert_eq!(
            unsafe { xm_session_set_push_wake(handle, generation, Some(unexpected), context) },
            1
        );
        assert_eq!(
            unsafe { xm_session_take_push_events(handle, generation) },
            0
        );
        assert_eq!(
            unsafe { xm_session_update_push_cursor(handle, generation, std::ptr::null(), 0) },
            0
        );
        let call = |action: &str, epoch| {
            let body = serde_json::to_vec(&json!({"action":action,"generation":epoch,"cursor":[]}))
                .unwrap();
            invoke(handle, &body)
        };
        let announcement = |epoch| {
            let body = serde_json::to_vec(&json!({"action":"group_announcement","generation":epoch,"room":"fixture@chatroom"}))
                .unwrap();
            invoke(handle, &body)
        };
        assert_eq!(announcement(generation), problem("invalid_state"));
        assert_eq!(call("start_push", generation), problem("invalid_state"));
        assert_eq!(
            call("foreground_heartbeat", generation),
            problem("invalid_state")
        );
        assert_eq!(call("passive_sync", generation), problem("cancelled"));
        assert_eq!(
            call("foreground_sync", generation),
            problem("invalid_state")
        );
        assert_eq!(unsafe { xm_session_push_foreground(handle, 0) }, 0);
        assert_eq!(call("foreground_sync", generation), problem("cancelled"));
        assert_eq!(
            call("foreground_heartbeat", generation),
            problem("cancelled")
        );
        assert_eq!(announcement(generation), problem("cancelled"));
        let latest = unsafe { xm_session_push_foreground(handle, 1) };
        assert_ne!(latest, generation);
        assert_eq!(
            unsafe { xm_session_take_push_events(handle, generation) },
            0
        );
        assert_eq!(
            unsafe { xm_session_set_push_wake(handle, generation, Some(unexpected), context) },
            0
        );
        assert_eq!(call("foreground_sync", generation), problem("cancelled"));
        unsafe { xm_session_cancel(handle) };
        assert_eq!(unsafe { xm_session_push_foreground(handle, 1) }, 0);
        assert_eq!(call("foreground_sync", latest), problem("cancelled"));
        assert_eq!(call("foreground_heartbeat", latest), problem("cancelled"));
        unsafe {
            xm_session_drain_push(handle);
            xm_session_free(handle);
        }
    }

    #[test]
    fn terminal_logout_fences_retained_credentials_before_transport_and_consumes_owner_once() {
        use crate::session_vault::{
            tests::{accepted, Memory},
            Backend,
        };
        use std::sync::atomic::AtomicUsize;
        use wechat_protocol::transport::{
            AsyncByteStream, HttpRequest, HttpResponse, HttpTransport, ProtocolTransport,
            StreamTransport, SystemClock, TransportError, TransportFuture,
        };
        use zeroize::Zeroizing;

        struct VaultProbe {
            memory: Memory,
            rotated: AtomicBool,
            fail_fence: bool,
        }
        impl Backend for VaultProbe {
            fn status(&self, slot: &[u8; 64]) -> Result<(), VaultError> {
                self.memory.status(slot)
            }
            fn read(&self, slot: &[u8; 64]) -> Result<Zeroizing<Vec<u8>>, VaultError> {
                self.memory.read(slot)
            }
            fn write(&self, slot: &[u8; 64], patch: &[u8]) -> Result<(), VaultError> {
                if self.memory.status(slot).is_ok() {
                    if self.fail_fence { return Err(VaultError::Unavailable); }
                    self.rotated.store(true, Ordering::Release);
                }
                self.memory.write(slot, patch)
            }
            fn delete(&self, _: &[u8; 64]) -> Result<(), VaultError> {
                panic!("logout is not forget")
            }
        }
        struct Closed {
            vault: Arc<VaultProbe>,
            starts: AtomicUsize,
        }
        impl StreamTransport for Closed {
            fn connect<'a>(
                &'a self,
                _: &'a str,
                _: u16,
                _: Duration,
            ) -> TransportFuture<'a, anyhow::Result<Box<dyn AsyncByteStream>>> {
                assert!(self.vault.rotated.load(Ordering::Acquire));
                self.starts.fetch_add(1, Ordering::Relaxed);
                Box::pin(async { Err(TransportError::Disconnected.into()) })
            }
        }
        impl HttpTransport for Closed {
            fn send(&self, _: HttpRequest) -> TransportFuture<'_, anyhow::Result<HttpResponse>> {
                panic!("do not submit logout on a closed transport fixture")
            }
        }

        let id = "80000000-1111-4222-8333-444444444444";
        for fail_fence in [false, true] {
            let backend = Arc::new(VaultProbe {
                memory: Memory::default(),
                rotated: AtomicBool::new(false),
                fail_fence,
            });
            let closed = Arc::new(Closed {
                vault: backend.clone(),
                starts: AtomicUsize::new(0),
            });
            let wire = ProtocolTransport::new(
                closed.clone(),
                closed.clone(),
                Arc::new(SystemClock::new()),
            );
            let row = accepted();
            let profile = row.own_username.clone();
            let native =
                NativeSession::bind(row.clone(), NativeOptions::default(), wire, &profile).unwrap();
            let mut handle = XMNativeSession::new(SessionState::Active(native)).unwrap();
            let vault = Arc::new(Remembered::with_backend(
                b"logout-fixture",
                [1; 16],
                handle.allowed.clone(),
                backend,
            ));
            vault.remember(&row).unwrap();
            handle.vault = Some(vault.clone());
            let send = |account: &str, key: &str| {
                handle.call(Request::Logout {
                    account: account.into(),
                    operation: key.into(),
                })
            };
            assert_eq!(send(&profile, "invalid"), problem("invalid_request"));
            assert_eq!(send("foreign", id), problem("account_mismatch"));
            assert!(vault.status().is_ok());
            assert_eq!(closed.starts.load(Ordering::Relaxed), 0);

            assert_eq!(
                send(&profile, id),
                json!({"kind":"logout","logout":{
                    "account":profile,"operation":id,"outcome":"not_submitted",
                    "credentialsCleared":false,"serviceCode":null
                }})
            );
            assert_eq!(send(&profile, id), problem("invalid_state"));
            assert_eq!(
                handle.call(Request::Sync { cursor: vec![] }),
                problem("invalid_state")
            );
            assert_eq!(
                closed.starts.load(Ordering::Relaxed),
                usize::from(!fail_fence)
            );
            assert!(vault.status().is_ok());
        }
    }

    #[test]
    fn saved_device_approval_uses_only_the_existing_direct_vault_and_falls_back_on_typed_rejection()
    {
        use crate::session_vault::tests::{accepted, Memory};
        use std::sync::atomic::AtomicUsize;
        use wechat_protocol::transport::{
            AsyncByteStream, HttpRequest, HttpResponse, HttpTransport, ProtocolTransport,
            StreamTransport, SystemClock, TransportError, TransportFuture,
        };
        use wechat_protocol::{Service, ServiceRejected};

        #[derive(Clone, Copy)]
        enum Failure {
            Revoked,
            OtherService,
            Offline,
            DnsAddress,
        }
        struct Rejected(AtomicUsize, Failure);
        impl StreamTransport for Rejected {
            fn connect<'a>(
                &'a self,
                _: &'a str,
                _: u16,
                _: Duration,
            ) -> TransportFuture<'a, anyhow::Result<Box<dyn AsyncByteStream>>> {
                if !matches!(self.1, Failure::DnsAddress) {
                    self.0.fetch_add(1, Ordering::Relaxed);
                }
                Box::pin(async move {
                    Err(match self.1 {
                        Failure::Revoked => {
                            ServiceRejected::new(Service::SavedDeviceLogin, -2017).into()
                        }
                        Failure::OtherService => {
                            ServiceRejected::new(Service::LoginPoll, -2017).into()
                        }
                        Failure::Offline => TransportError::Disconnected.into(),
                        Failure::DnsAddress => {
                            anyhow::Error::new(crate::native_transport::EndpointError::NotApproved)
                                .context(crate::native_transport::PhoneRegionBlock::DnsAddress)
                        }
                    })
                })
            }
        }
        impl HttpTransport for Rejected {
            fn send(&self, _: HttpRequest) -> TransportFuture<'_, anyhow::Result<HttpResponse>> {
                panic!("closed socket fixture must not proceed to HTTP")
            }
        }

        for (direct, wrong_device, failure, expected, sent, kept) in [
            (false, false, Failure::Revoked, "invalid_state", 0, true),
            (true, true, Failure::Revoked, "account_mismatch", 0, true),
            (
                true,
                false,
                Failure::Offline,
                "transport_unavailable",
                1,
                true,
            ),
            (true, false, Failure::OtherService, "rejected", 1, true),
            (true, false, Failure::DnsAddress, "rejected", 0, true),
            (
                true,
                false,
                Failure::Revoked,
                "saved_device_trust_rejected",
                1,
                false,
            ),
        ] {
            let socket = Arc::new(Rejected(AtomicUsize::new(0), failure));
            let transport = ProtocolTransport::new(
                socket.clone(),
                socket.clone(),
                Arc::new(SystemClock::new()),
            );
            let mut saved = accepted();
            if matches!(failure, Failure::OtherService) {
                // An alternate route must not cause a second device request.
                saved.long_host = "sglong.wechat.com".into();
                saved.short_host = "sgshort.wechat.com".into();
            }
            let mut device = saved.device.clone();
            if wrong_device {
                device.device_id[0] ^= 1;
            }
            let connector = NativeConnector::new(
                NativeOptions::default(),
                transport,
                device,
                saved.own_username.clone(),
            )
            .unwrap();
            let mut owner =
                XMNativeSession::new(SessionState::Ready(connector, "Test".into())).unwrap();
            let vault = Arc::new(Remembered::with_backend(
                b"device-approval-fixture",
                [1; 16],
                owner.allowed.clone(),
                Arc::new(Memory::default()),
            ));
            owner.vault = Some(vault.clone());
            owner.direct_cdn = direct;
            if direct {
                assert_eq!(
                    owner.call(Request::BeginSavedDevice { login_options: None, login_remaining_ms: None }),
                    problem("vault_missing")
                );
            }
            vault.remember(&saved).unwrap();
            let reply = owner.call(Request::BeginSavedDevice { login_options: None, login_remaining_ms: None });
            assert_eq!(reply["error"], expected);
            if direct {
                let diagnostic = match (wrong_device, failure) {
                    (true, _) => "AUTH-DEVICE-STATE-IDENTITY",
                    (_, Failure::Offline) => "AUTH-DEVICE-REQUEST-NETWORK",
                    (_, Failure::OtherService) => "AUTH-DEVICE-REQUEST-REPLY",
                    (_, Failure::DnsAddress) => "AUTH-DEVICE-ROUTE-DNS-ADDRESS",
                    (_, Failure::Revoked) => "AUTH-DEVICE-TRUST-REJECTED",
                };
                assert_eq!(reply["connectionDiagnosticCode"], diagnostic);
            }
            assert_eq!(socket.0.load(Ordering::Relaxed), sent);
            assert_eq!(vault.status().is_ok(), kept);
        }
        assert_eq!(
            pairing_poll_status(false, LoginStatus::Pending, 20, 90),
            ("waiting", 20)
        );
        assert_eq!(
            pairing_poll_status(true, LoginStatus::Pending, 0, 90),
            ("scanned", 90)
        );
        assert_eq!(
            pairing_poll_status(true, LoginStatus::Approved, 0, 44),
            ("approved", 44)
        );
    }

    fn test_pairing(deadline: std::time::Instant, status: &str) -> NativePairing {
        let now = wechat_protocol::wire::unix_time().unwrap();
        let attempt: wechat_protocol::LoginAttempt = serde_json::from_value(json!({
            "schema": 1,
            "device": wechat_protocol::DeviceProfile::generate("synthetic".into()).unwrap(),
            "computer_name": "Test",
            "qr_png": [1, 2, 3, 4],
            "width": 120,
            "height": 120,
            "created_at": now,
            "expires_at": now.saturating_add(240),
            "identifier": vec![1u8; 20],
            "notify_key": vec![2u8; 16],
            "cookie": [],
            "key_version": 1,
            "long_host": "long.weixin.qq.com",
            "short_host": "short.weixin.qq.com",
            "status": status,
            "key_info": [],
            "credential3": null,
            "credential4": null,
            "lan_upload_attempted": false
        }))
        .unwrap();
        let options = NativeOptions::default();
        let endpoints = ApprovedTcp::new([
            (options.short_host.clone(), "192.0.2.1:80".parse().unwrap()),
            (options.long_host.clone(), "192.0.2.2:80".parse().unwrap()),
        ])
        .unwrap();
        let transport = endpoints.protocol();
        let client =
            wechat_protocol::NativeClient::with_transport(options.clone(), transport.clone())
                .unwrap();
        NativePairing::for_test(client, transport, options, attempt, deadline)
    }

    #[test]
    fn renew_scheduled_deserializes_and_active_label_falls_back_cleanly() {
        let req: Request = serde_json::from_str(r#"{"action":"renew_scheduled","account":"wxid_test"}"#).unwrap();
        assert!(matches!(req, Request::RenewScheduled { account } if account == "wxid_test"));
        let session = XMNativeSession::new(SessionState::Closed).unwrap();
        assert_eq!(session.active_label(), "XiaoeMei");
        *session.session_label.lock().unwrap() = "iPhone 16 Pro".into();
        assert_eq!(session.active_label(), "iPhone 16 Pro");
        *session.session_label.lock().unwrap() = "   ".into();
        assert_eq!(session.active_label(), "XiaoeMei");

        let saved = crate::session_vault::tests::accepted();
        let options = NativeOptions::default();
        let endpoints = ApprovedTcp::new([
            (options.short_host.clone(), "192.0.2.1:80".parse().unwrap()),
            (options.long_host.clone(), "192.0.2.2:80".parse().unwrap()),
        ])
        .unwrap();
        let connector = NativeConnector::new(
            options,
            endpoints.protocol(),
            saved.device.clone(),
            saved.own_username.clone(),
        )
        .unwrap();
        let ready = XMNativeSession::new(SessionState::Ready(connector, "CustomMac".into())).unwrap();
        assert_eq!(ready.active_label(), "CustomMac");
    }

    #[test]
    fn pairing_remaining_time_caps_both_stages_and_rejects_expired_approval() {
        use std::time::Instant;
        let pairing = test_pairing(Instant::now() + Duration::from_secs(60), "pending");
        for kind in ["challenge", "challenge_renewed"] {
            let reply = pairing_challenge(&pairing, kind).unwrap();
            assert_eq!(reply["kind"], kind);
            let scan = reply["qrScanSeconds"].as_u64().unwrap();
            assert!((1..=60).contains(&scan));
            assert_eq!(reply["qrApprovalSeconds"], scan);
        }
        let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
        let mut expired = test_pairing(Instant::now(), "pending");
        expired.allow_renewal(PairingRenewal::new(3).unwrap());
        assert_eq!(pairing_challenge(&expired, "challenge").unwrap_err(), "expired");
        assert!(matches!(
            rt.block_on(expired.poll(Arc::new(AtomicBool::new(true)))),
            Err(SessionError::PairingExpired)
        ));
        assert!(expired.qr_png().is_none());
        let mut approved = test_pairing(Instant::now(), "approved");
        assert!(matches!(
            rt.block_on(approved.finish_exchange()),
            Err(SessionError::PairingExpired)
        ));
        assert!(approved.qr_png().is_none());
        assert_eq!(session_problem(SessionError::PairingExpired)["error"], "expired");
    }

    #[test]
    fn device_vault_ffi_restores_only_on_request_and_never_exposes_credentials() {
        use crate::session_vault::tests::{accepted, Memory};
        use std::sync::atomic::AtomicUsize;
        use wechat_protocol::transport::{
            AsyncByteStream, HttpRequest, HttpResponse, HttpTransport, ProtocolTransport,
            StreamTransport, SystemClock, TransportError, TransportFuture,
        };

        struct Closed(AtomicUsize, bool);
        impl StreamTransport for Closed {
            fn connect<'a>(
                &'a self,
                _: &'a str,
                _: u16,
                _: Duration,
            ) -> TransportFuture<'a, anyhow::Result<Box<dyn AsyncByteStream>>> {
                self.0.fetch_add(1, Ordering::Relaxed);
                Box::pin(async move {
                    if self.1 {
                        return Err(wechat_protocol::ServiceRejected::new(
                            wechat_protocol::Service::AccountAuthentication,
                            wechat_protocol::ServiceRejected::SESSION_REJECTED,
                        )
                        .into());
                    }
                    Err(TransportError::Disconnected.into())
                })
            }
        }
        impl HttpTransport for Closed {
            fn send(&self, _: HttpRequest) -> TransportFuture<'_, anyhow::Result<HttpResponse>> {
                panic!("closed socket fixture must not proceed to HTTP")
            }
        }

        for (wrong_device, try_resume, corrupt, rejected) in [
            (true, true, false, false),
            (false, false, false, false),
            (false, true, false, false),
            (false, true, true, false),
            (false, true, false, true),
        ] {
            let closed = Arc::new(Closed(AtomicUsize::new(0), rejected));
            let transport = ProtocolTransport::new(
                closed.clone(),
                closed.clone(),
                Arc::new(SystemClock::new()),
            );
            let state = accepted();
            let mut device = state.device.clone();
            if wrong_device {
                device.device_id[0] = b'q';
            }
            let connector = NativeConnector::new(
                NativeOptions::default(),
                transport,
                device,
                state.own_username.clone(),
            )
            .unwrap();
            let mut owner =
                XMNativeSession::new(SessionState::Ready(connector, "Test".into())).unwrap();
            let backend = Arc::new(Memory::default());
            let seed = Remembered::with_backend(
                b"provisioning-fixture",
                [1; 16],
                Arc::new(AtomicBool::new(true)),
                backend.clone(),
            );
            let real = Arc::new(Remembered::with_backend(
                b"provisioning-fixture",
                [1; 16],
                owner.allowed.clone(),
                backend.clone(),
            ));
            owner.vault = Some(real.clone());
            owner.direct_cdn = true;
            assert_eq!(
                owner.call(Request::SavedStatus {}),
                json!({"kind":"not_saved"})
            );
            assert_eq!(
                owner.call(Request::Resume { cursor: vec![], login_options: None, login_remaining_ms: None }),
                problem("vault_missing")
            );
            assert_eq!(owner.call(Request::Remember {}), problem("invalid_state"));
            seed.remember(&state).unwrap();
            if corrupt {
                backend.corrupt_record();
            }
            assert_eq!(owner.call(Request::SavedStatus {}), json!({"kind":"saved"}));
            assert_eq!(
                owner.call(Request::Sync { cursor: vec![] }),
                problem("invalid_state")
            );
            assert_eq!(closed.0.load(Ordering::Relaxed), 0);
            if try_resume {
                let reply = owner.call(Request::Resume { cursor: vec![], login_options: None, login_remaining_ms: None });
                let (code, diagnostic) = if corrupt {
                    ("vault_invalid", None)
                } else if wrong_device {
                    ("account_mismatch", Some("AUTH-RESTORE-STATE-IDENTITY"))
                } else if rejected {
                    (
                        "saved_device_approval_required",
                        Some("AUTH-RESTORE-RENEW-APPROVAL"),
                    )
                } else {
                    (
                        "transport_unavailable",
                        Some("AUTH-RESTORE-HEARTBEAT-NETWORK"),
                    )
                };
                assert_eq!(reply["error"], code);
                assert_eq!(reply["connectionDiagnosticCode"], json!(diagnostic));
                assert_eq!(
                    owner.call(Request::Resume { cursor: vec![], login_options: None, login_remaining_ms: None })["error"],
                    if corrupt {
                        "vault_missing"
                    } else if wrong_device {
                        "invalid_state"
                    } else {
                        code
                    }
                );
                assert_eq!(
                    owner.call(Request::Sync { cursor: vec![] }),
                    problem("invalid_state")
                );
            }
            assert_eq!(
                closed.0.load(Ordering::Relaxed),
                if !wrong_device && try_resume && !corrupt {
                    if rejected {
                        4
                    } else {
                        2
                    }
                } else {
                    0
                }
            );
            assert_eq!(real.status().is_ok(), !corrupt);
            assert_eq!(owner.call(Request::Forget {}), json!({"kind":"not_saved"}));
            assert_eq!(
                owner.call(Request::SavedStatus {}),
                json!({"kind":"not_saved"})
            );
            owner.close();
            assert_eq!(
                owner.call(Request::Resume { cursor: vec![], login_options: None, login_remaining_ms: None }),
                problem("cancelled")
            );
        }
    }
}

#[test]
fn resolve_media_quote_validates_optional_partial_text() {
    let base = resolve_media_quote(Some("12345"), Some(1_700_000_000), None, None)
        .expect("base media quote");
    assert_eq!(base.server_id(), 12345);
    assert_eq!(base.created_at(), 1_700_000_000);
    assert!(base.partial_text().is_none());

    let partial = resolve_media_quote(
        Some("12345"),
        Some(1_700_000_000),
        Some("hello world from wechat"),
        Some("world"),
    )
    .expect("partial media quote");
    assert_eq!(
        partial
            .partial_text()
            .and_then(|p| p.resolve("hello world from wechat"))
            .map(|r| r.text),
        Some("world")
    );

    assert!(resolve_media_quote(
        Some("12345"),
        Some(1_700_000_000),
        Some("hello world"),
        Some("not present"),
    )
    .is_none());
    assert!(resolve_media_quote(
        Some("12345"),
        Some(1_700_000_000),
        Some("hello world"),
        Some("hello world"),
    )
    .is_none());
}

#[path = "session_ffi_miniprogram.rs"]
mod miniprogram_ffi;

#[path = "session_ffi_moments.rs"]
mod moments_media_ffi;

#[path = "session_ffi_video.rs"]
mod video_stream_ffi;
