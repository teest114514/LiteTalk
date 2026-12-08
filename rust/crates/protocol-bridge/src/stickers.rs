use base64::{engine::general_purpose::STANDARD, Engine};
use image::{
    codecs::gif::{GifEncoder, Repeat},
    Delay, Frame, Rgba, RgbaImage,
};
use md5::{Digest, Md5};
use roxmltree::{Document, ParsingOptions};
use serde_json::{json, Value};
use std::{sync::OnceLock, time::Duration};
use wechat_ext_compat::media_ext::validate_ios_sticker_url;
use wechat_protocol::{
    media::{self, MediaDescriptor, MediaQuality, StickerDescriptor, TpMediaDescriptor},
    protobuf,
    transport::{Clock, HttpMethod, HttpRequest, HttpTransport, TransportError},
    wire::{self, AddMessage},
};
use zeroize::Zeroizing;

pub(crate) const MAX_PACKET: usize = 24 * 1024;
pub(crate) const MAX_GIF: usize = 1024 * 1024;
pub(crate) const MAX_DOWNLOAD: usize = 16 * 1024 * 1024;
/// The verified original limit excludes the final AES-PKCS#7 block.
pub(crate) const MAX_WIRE_DOWNLOAD: usize = MAX_DOWNLOAD + 16;
pub(crate) const BUILTIN_COUNT: usize = 3;

/// Tighten the read budget even for preapproved plaintext CDN endpoints.
pub(crate) struct BoundedRead<'a> {
    pub(crate) inner: &'a dyn wechat_protocol::transport::HttpTransport,
    pub(crate) exact_length: usize,
}

impl wechat_protocol::transport::HttpTransport for BoundedRead<'_> {
    fn send<'a>(
        &'a self,
        mut request: wechat_protocol::transport::HttpRequest,
    ) -> wechat_protocol::transport::TransportFuture<
        'a,
        anyhow::Result<wechat_protocol::transport::HttpResponse>,
    > {
        request.max_response_bytes = request.max_response_bytes.min(self.exact_length);
        Box::pin(async move {
            let response = self.inner.send(request).await?;
            if let Some(issue) = ReadError::http_status(response.status) {
                anyhow::bail!(issue);
            }
            Ok(response)
        })
    }
}

pub(crate) fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Md5::digest(bytes))
}

pub(crate) fn valid_image(bytes: &[u8], sending: bool) -> bool {
    let limit = if sending { MAX_GIF } else { MAX_DOWNLOAD };
    if bytes.is_empty()
        || bytes.len() > limit
        || !(bytes.starts_with(b"GIF87a")
            || bytes.starts_with(b"GIF89a")
            || bytes.starts_with(b"\x89PNG\r\n\x1a\n")
            || bytes.starts_with(&[0xff, 0xd8, 0xff])
            || (!sending && bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP"))
            || bytes.starts_with(b"wxgf"))
    {
        return false;
    }
    let Ok(info) = wechat_ext_compat::still_image::inspect_still_image(bytes) else {
        return false;
    };
    if info.content_type == "image/x-wxgf" {
        return (1..=4096).contains(&info.width)
            && (1..=4096).contains(&info.height)
            && u64::from(info.width) * u64::from(info.height) <= 16_000_000;
    }
    matches!(
        info.content_type.as_str(),
        "image/gif" | "image/png" | "image/jpeg" | "image/webp"
    ) && if sending {
        matches!(
            info.content_type.as_str(),
            "image/gif" | "image/png" | "image/jpeg"
        ) && (1..=512).contains(&info.width)
            && (1..=512).contains(&info.height)
            && (1..=60).contains(&info.frames)
            && u64::from(info.width) * u64::from(info.height) * u64::from(info.frames) <= 12_000_000
    } else {
        // The shared inspector already verifies the complete GIF/WebP
        // and bounds the decoded animation. Playback has its own limits.
        (1..=4096).contains(&info.width)
            && (1..=4096).contains(&info.height)
            && u64::from(info.width) * u64::from(info.height) <= 16_000_000
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
#[repr(u8)]
pub(crate) enum ReadError {
    NoSource = 1,
    Download = 2,
    Integrity = 3,
    Format = 4,
    Cancelled = 5,
    AddressNotApproved = 6,
    Expired = 7,
    Busy = 8,
    Timeout = 9,
}

impl std::fmt::Display for ReadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "sticker read: {self:?}")
    }
}

impl std::error::Error for ReadError {}

impl ReadError {
    pub(crate) fn http_status(status: u16) -> Option<Self> {
        match status {
            408 | 504 => Some(Self::Timeout),
            410 => Some(Self::Expired),
            429 | 503 => Some(Self::Busy),
            _ => None,
        }
    }

    pub(crate) fn combine(self, other: Self) -> Self {
        fn rank(value: ReadError) -> u8 {
            match value {
                ReadError::NoSource => 0,
                ReadError::Expired => 1,
                ReadError::AddressNotApproved => 2,
                ReadError::Download => 3,
                ReadError::Busy => 4,
                ReadError::Timeout => 5,
                ReadError::Integrity => 6,
                ReadError::Format => 7,
                ReadError::Cancelled => 8,
            }
        }
        if rank(self) >= rank(other) {
            self
        } else {
            other
        }
    }
}

pub(crate) fn transport_error(error: &anyhow::Error) -> ReadError {
    // Only stable internal error markers reach this decision. Never return
    // the URI, response body, authorization, or packet to Swift.
    for reason in error.chain() {
        if let Some(issue) = reason.downcast_ref::<ReadError>() {
            return *issue;
        }
        match reason.downcast_ref::<TransportError>() {
            Some(TransportError::Timeout) => return ReadError::Timeout,
            Some(TransportError::ResponseTooLarge) => return ReadError::Integrity,
            _ => {}
        }
        if matches!(
            reason.downcast_ref::<crate::native_transport::EndpointError>(),
            Some(crate::native_transport::EndpointError::NotApproved)
        ) {
            return ReadError::AddressNotApproved;
        }
        match reason.to_string().as_str() {
            "media_expired" => return ReadError::Expired,
            "sticker_source_not_allowed" | "sticker_source_dns_not_public" => {
                return ReadError::AddressNotApproved
            }
            "media_integrity_failed"
            | "Advertised media size mismatch"
            | "Advertised media checksum mismatch"
            | "tp_media_size_limit"
            | "sticker_response_too_large"
            | "sticker_content_encoding_refused"
            | "HTTP response body exceeds receive budget"
            | "Invalid HTTP Content-Length header"
            | "Conflicting HTTP Content-Length headers"
            | "media_metadata_invalid"
            | "Sticker preview revoked or exceeds size"
            | "Sticker request revoked or over budget" => return ReadError::Integrity,
            _ => {}
        }
    }
    ReadError::Download
}

/// Fixed diagnostic vocabulary. Raw errors, addresses and response data
/// never cross this boundary even when a transport supplies them as context.
pub(crate) const TRACE_BYTES: usize = 256;
const TRACE_EVENT_BYTES: usize = 8;

#[derive(Clone, Copy)]
#[repr(u8)]
pub(crate) enum TraceStage {
    Request = 1,
    Route,
    Dns,
    ConnectOrTls,
    Tcp,
    Tls,
    Headers,
    Body,
    Integrity,
    Format,
    DnsRefresh,
    Client,
}

#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub(crate) enum TraceCause {
    Started = 1,
    Ok,
    HttpsUpgrade,
    Pinned,
    Retry,
    Timeout,
    Refused,
    Unreachable,
    Reset,
    Certificate,
    Handshake,
    LookupFailed,
    Blocked,
    InvalidHeaders,
    TooLarge,
    ReadFailed,
    Integrity,
    Unsupported,
    Expired,
    Busy,
    Cancelled,
    Other,
    Empty,
    NoSource,
    HttpFallback,
    LengthMismatch,
    DigestMismatch,
    InvalidRepresentation,
    TransferBudget,
}

impl From<ReadError> for TraceCause {
    fn from(error: ReadError) -> Self {
        match error {
            ReadError::NoSource => Self::NoSource,
            ReadError::Download => Self::Other,
            ReadError::Integrity => Self::Integrity,
            ReadError::Format => Self::Unsupported,
            ReadError::Cancelled => Self::Cancelled,
            ReadError::AddressNotApproved => Self::Blocked,
            ReadError::Expired => Self::Expired,
            ReadError::Busy => Self::Busy,
            ReadError::Timeout => Self::Timeout,
        }
    }
}

#[derive(Default)]
struct TraceState {
    next_id: u8,
    entries: Vec<[u8; TRACE_EVENT_BYTES]>,
}

#[derive(Clone, Default)]
pub(crate) struct ReadTrace(std::sync::Arc<std::sync::Mutex<TraceState>>);

impl ReadTrace {
    pub(crate) fn copy_into(&self, output: &mut [u8]) {
        output.fill(0);
        if let Ok(state) = self.0.lock() {
            for (dst, event) in output
                .as_chunks_mut::<TRACE_EVENT_BYTES>()
                .0
                .iter_mut()
                .zip(&state.entries)
            {
                dst.copy_from_slice(event);
            }
        }
    }

    fn begin(&self, source: u8) -> Option<HttpTrace> {
        let mut state = self.0.lock().ok()?;
        state.next_id = state.next_id.checked_add(1)?;
        Some(HttpTrace {
            trace: self.clone(),
            source,
            id: state.next_id,
            began: std::time::Instant::now(),
            saw_headers: std::cell::Cell::new(false),
            saw_failure: std::cell::Cell::new(false),
        })
    }

    pub(crate) fn result(&self, source: u8, stage: TraceStage, cause: TraceCause) {
        if let Ok(mut state) = self.0.lock() {
            // ID 0 is a local decision, not another network request.
            state.push([source, stage as u8, cause as u8, 0, 0, 0, 0, 0]);
        }
    }
}

impl TraceState {
    fn push(&mut self, event: [u8; TRACE_EVENT_BYTES]) {
        if self.entries.len() == TRACE_BYTES / TRACE_EVENT_BYTES {
            self.entries.remove(0);
        }
        self.entries.push(event);
    }
}

struct HttpTrace {
    trace: ReadTrace,
    source: u8,
    id: u8,
    began: std::time::Instant,
    saw_headers: std::cell::Cell<bool>,
    saw_failure: std::cell::Cell<bool>,
}

impl HttpTrace {
    fn note(&self, stage: TraceStage, cause: TraceCause, status: u16) {
        let is_header = matches!(stage, TraceStage::Headers) && status != 0;
        self.saw_headers.set(self.saw_headers.get() || is_header);
        self.saw_failure.set(
            self.saw_failure.get()
                || !matches!(
                    cause,
                    TraceCause::Started
                        | TraceCause::Ok
                        | TraceCause::HttpsUpgrade
                        | TraceCause::Pinned
                        | TraceCause::Retry
                        | TraceCause::HttpFallback
                ),
        );
        let [lo, hi] = status.to_le_bytes();
        let elapsed = self.began.elapsed().as_millis().min(u128::from(u16::MAX)) as u16;
        let [time_lo, time_hi] = elapsed.to_le_bytes();
        if let Ok(mut state) = self.trace.0.lock() {
            state.push([
                self.source,
                stage as u8,
                cause as u8,
                self.id,
                lo,
                hi,
                time_lo,
                time_hi,
            ]);
        }
    }
}

pub(crate) type StickerReadFence = std::sync::Arc<dyn Fn() -> bool + Send + Sync>;

tokio::task_local! {
    static ACTIVE_HTTP_TRACE: HttpTrace;
    pub(crate) static STICKER_READ_SCOPE: StickerReadFence;
    static HTTP_CHECKS_IDENTITY: bool;
}

/// Both the message-bound session and the particular download plan must
/// authorize plaintext. Unverified thumbnails never enter this path.
pub(crate) fn legacy_http_scope() -> Option<StickerReadFence> {
    if !HTTP_CHECKS_IDENTITY.try_with(|flag| *flag).unwrap_or(false) {
        return None;
    }
    STICKER_READ_SCOPE
        .try_with(Clone::clone)
        .ok()
        .filter(|current| current())
}

pub(crate) async fn with_legacy_http_scope<F, T>(
    fence: StickerReadFence,
    checks_identity: bool,
    fut: F,
) -> T
where
    F: std::future::Future<Output = T>,
{
    STICKER_READ_SCOPE
        .scope(fence, HTTP_CHECKS_IDENTITY.scope(checks_identity, fut))
        .await
}

/// Only active inside the bounded sticker request future; never a process log.
pub(crate) fn trace_phase(stage: TraceStage, cause: TraceCause, status: u16) {
    let _ = ACTIVE_HTTP_TRACE.try_with(|trace| trace.note(stage, cause, status));
}

pub(crate) struct TraceHttp<'a> {
    pub(crate) inner: &'a dyn HttpTransport,
    pub(crate) trace: Option<&'a ReadTrace>,
    // 1: plain sticker, 2: encrypted sticker, 3: enterprise, 4: HTTP preview,
    // 5: native CDN preview. The record format is private to the iOS bridge.
    pub(crate) route: u8,
}

impl HttpTransport for TraceHttp<'_> {
    fn send<'a>(
        &'a self,
        request: HttpRequest,
    ) -> wechat_protocol::transport::TransportFuture<
        'a,
        anyhow::Result<wechat_protocol::transport::HttpResponse>,
    > {
        Box::pin(async move {
            let Some(trace) = self.trace.and_then(|trace| trace.begin(self.route)) else {
                return self.inner.send(request).await;
            };
            ACTIVE_HTTP_TRACE
                .scope(trace, async {
                    trace_phase(TraceStage::Request, TraceCause::Started, 0);
                    let result = self.inner.send(request).await;
                    let _ = ACTIVE_HTTP_TRACE.try_with(|trace| match &result {
                        Ok(reply) if !trace.saw_headers.get() => {
                            trace.note(TraceStage::Headers, TraceCause::Ok, reply.status)
                        }
                        Err(error) if !trace.saw_failure.get() => {
                            if error.chain().any(|cause| {
                                matches!(
                                    cause.downcast_ref::<TransportError>(),
                                    Some(TransportError::ResponseTooLarge)
                                )
                            }) {
                                trace.note(TraceStage::Body, TraceCause::TooLarge, 0);
                            } else {
                                trace.note(TraceStage::Request, transport_error(error).into(), 0);
                            }
                        }
                        _ => {}
                    });
                    result
                })
                .await
        })
    }
}

pub(crate) enum OriginalPlan {
    Http {
        descriptor: StickerDescriptor,
        key: Option<Zeroizing<Vec<u8>>>,
        encrypted: bool,
    },
    Enterprise(TpMediaDescriptor),
}

impl OriginalPlan {
    fn wire_budget(&self) -> usize {
        let n = self.length() as usize;
        if matches!(self, Self::Enterprise(_) | Self::Http { key: Some(_), .. }) {
            (n / 16 + 1) * 16
        } else {
            n
        }
    }

    fn length(&self) -> u64 {
        match self {
            Self::Http { descriptor, .. } => descriptor.expected_bytes,
            Self::Enterprise(value) => value.expected_bytes.unwrap_or_default(),
        }
    }

    fn identity(&self) -> &str {
        match self {
            Self::Http { descriptor, .. } => &descriptor.expected_md5,
            Self::Enterprise(value) => value.expected_md5.as_deref().unwrap_or_default(),
        }
    }

    async fn download(
        &self,
        transport: &dyn HttpTransport,
        clock: &dyn Clock,
        current: impl Fn() -> bool,
    ) -> Result<Vec<u8>, ReadError> {
        if !current() {
            return Err(ReadError::Cancelled);
        }
        let bytes = match self {
            Self::Http {
                descriptor, key, ..
            } => {
                if let Some(expiry) = descriptor.expires_at {
                    if expiry <= u64::from(clock.unix_time_secs().map_err(|_| ReadError::Download)?)
                    {
                        return Err(ReadError::Expired);
                    }
                }
                let raw = fetch_http(
                    &descriptor.url,
                    self.wire_budget(),
                    transport,
                    &current,
                    true,
                )
                .await?;
                // The encrypted URL may currently serve plaintext. It is
                // only usable if it already proves the exact original.
                if self.matches_identity(&raw) {
                    raw
                } else if let Some(key) = key {
                    // The desktop accepts CBC and ECB. The phone requires
                    // the decrypted exact length and MD5 before using it.
                    let decoded = wechat_protocol::crypto::cbc_decrypt(&raw, key.as_slice())
                        .ok()
                        .filter(|bytes| self.matches_identity(bytes))
                        .or_else(|| {
                            media::decrypt_cdn(&raw, key.as_slice())
                                .ok()
                                .filter(|bytes| self.matches_identity(bytes))
                        });
                    decoded.ok_or(ReadError::Integrity)?
                } else {
                    return Err(ReadError::Integrity);
                }
            }
            Self::Enterprise(value) => {
                let cap = self.wire_budget();
                let bounded = BoundedRead {
                    inner: transport,
                    exact_length: cap,
                };
                let received =
                    media::fetch_tp_media_async(value, &bounded, clock, |position, total| {
                        anyhow::ensure!(
                            current()
                                && position <= cap as u64
                                && total.is_some_and(|total| total <= cap as u64),
                            "Sticker request revoked or over budget"
                        );
                        Ok(())
                    })
                    .await
                    .map_err(|error| transport_error(&error))?;
                if received.substituted_filetype.is_some()
                    || received.requested_quality != value.quality
                {
                    return Err(ReadError::Integrity);
                }
                received.bytes
            }
        };
        if !current() {
            return Err(ReadError::Cancelled);
        }
        if !self.matches_identity(&bytes) {
            return Err(ReadError::Integrity);
        }
        if !valid_image(&bytes, false)
            && !(bytes.len() <= MAX_DOWNLOAD
                && bytes.starts_with(b"wxgf")
                && wechat_ext_compat::wxgf_ext::wxgf_hevc_still(&bytes).is_ok())
        {
            return Err(ReadError::Format);
        }
        Ok(bytes)
    }

    fn matches_identity(&self, bytes: &[u8]) -> bool {
        bytes.len() as u64 == self.length() && digest(bytes) == self.identity()
    }
}

async fn fetch_http(
    url: &str,
    cap: usize,
    http: &dyn HttpTransport,
    current: impl Fn() -> bool,
    checks_identity: bool,
) -> Result<Vec<u8>, ReadError> {
    if !current() {
        return Err(ReadError::Cancelled);
    }
    let url = validate_ios_sticker_url(url).map_err(|_| ReadError::AddressNotApproved)?;
    let response = HTTP_CHECKS_IDENTITY
        .scope(checks_identity, async {
            http.send(HttpRequest {
                method: HttpMethod::Get,
                url,
                headers: vec![("Accept-Encoding".into(), "identity".into())],
                body: Vec::new(),
                timeout: Duration::from_secs(12),
                max_response_bytes: cap,
            })
            .await
        })
        .await
        .map_err(|error| transport_error(&error))?;
    if !current() {
        return Err(ReadError::Cancelled);
    }
    if let Some(issue) = ReadError::http_status(response.status) {
        return Err(issue);
    }
    if response.status != 200 {
        return Err(ReadError::Download);
    }
    let length_matches = response
        .header_values("content-length")
        .into_iter()
        .all(|value| {
            let value = value.trim();
            !value.is_empty()
                && value.len() <= 20
                && value.bytes().all(|b| b.is_ascii_digit())
                && value.parse::<u64>().ok() == Some(response.body.len() as u64)
        });
    if response.body.len() > cap
        || !length_matches
        || !response
            .header_values("content-encoding")
            .into_iter()
            .all(|value| value.trim().eq_ignore_ascii_case("identity"))
    {
        return Err(ReadError::Integrity);
    }
    if response.body.is_empty() {
        return Err(ReadError::Download);
    }
    Ok(response.body)
}

#[derive(Default)]
pub(crate) struct Originals(Vec<OriginalPlan>);

impl Originals {
    fn add_original_candidate(
        &mut self,
        url: &str,
        length: u64,
        digest: &str,
        expires_at: Option<u64>,
        key: Option<Zeroizing<Vec<u8>>>,
        encrypted: bool,
    ) {
        if self.0.iter().any(|candidate| matches!(candidate,
            OriginalPlan::Http { descriptor, encrypted: prior, .. } if descriptor.url == url && *prior == encrypted)) {
            return;
        }
        self.0.push(OriginalPlan::Http {
            descriptor: StickerDescriptor {
                url: url.into(),
                expected_bytes: length,
                expected_md5: digest.into(),
                expires_at,
            },
            key,
            encrypted,
        });
    }

    pub(crate) fn identity(&self) -> &str {
        self.0.first().map_or("", OriginalPlan::identity)
    }
    pub(crate) fn expected_length(&self) -> u64 {
        self.0.first().map_or(0, OriginalPlan::length)
    }

    pub(crate) fn reservation(&self) -> u64 {
        self.bounded_reservation(u64::MAX)
    }

    pub(crate) fn bounded_reservation(&self, limit: u64) -> u64 {
        // Reserve complete attempts, including padding, in priority order.
        // Do not reject an eligible sticker just because not all alternatives fit.
        self.0.iter().fold(0, |reserved, plan| {
            let wire = plan.wire_budget() as u64;
            if wire <= limit - reserved {
                reserved + wire
            } else {
                reserved
            }
        })
    }

    pub(crate) async fn download(
        &self,
        http: &dyn HttpTransport,
        clock: &dyn Clock,
        current: impl Fn() -> bool,
    ) -> Result<Vec<u8>, ReadError> {
        self.download_traced(http, clock, current, None).await
    }

    pub(crate) async fn download_traced(
        &self,
        http: &dyn HttpTransport,
        clock: &dyn Clock,
        current: impl Fn() -> bool,
        trace: Option<&ReadTrace>,
    ) -> Result<Vec<u8>, ReadError> {
        self.download_budgeted(http, clock, current, trace, None)
            .await
    }

    pub(crate) async fn download_budgeted(
        &self,
        http: &dyn HttpTransport,
        clock: &dyn Clock,
        current: impl Fn() -> bool,
        trace: Option<&ReadTrace>,
        budget: Option<u64>,
    ) -> Result<Vec<u8>, ReadError> {
        let mut remaining = budget.unwrap_or_else(|| self.reservation());
        let mut problem = ReadError::NoSource;
        for plan in &self.0 {
            if !current() {
                return Err(ReadError::Cancelled);
            }
            let Some(after) = remaining.checked_sub(plan.wire_budget() as u64) else {
                continue;
            };
            remaining = after;
            let route = match plan {
                OriginalPlan::Http {
                    encrypted: false, ..
                } => 1,
                OriginalPlan::Http {
                    encrypted: true, ..
                } => 2,
                OriginalPlan::Enterprise(_) => 3,
            };
            let http = TraceHttp {
                inner: http,
                trace,
                route,
            };
            match plan.download(&http, clock, &current).await {
                Ok(bytes) => return Ok(bytes),
                Err(ReadError::Cancelled) => return Err(ReadError::Cancelled),
                Err(error) => {
                    if let Some(trace) = trace {
                        let stage = match error {
                            ReadError::Integrity => Some(TraceStage::Integrity),
                            ReadError::Format => Some(TraceStage::Format),
                            ReadError::Expired => Some(TraceStage::Route),
                            _ => None,
                        };
                        if let Some(stage) = stage {
                            trace.result(route, stage, error.into());
                        }
                    }
                    problem = problem.combine(error);
                }
            }
        }
        if current() {
            Err(problem)
        } else {
            Err(ReadError::Cancelled)
        }
    }
}

enum PreviewHttp {
    Thumbnail {
        url: String,
        key: Option<Zeroizing<Vec<u8>>>,
    },
    // Old carriers may announce the digest but no length. Even with
    // a matching digest, this route never supplies the original API.
    BoundedStill {
        url: String,
        digest: String,
        key: Option<Zeroizing<Vec<u8>>>,
        expires_at: Option<u64>,
        encrypted: bool,
    },
}

impl PreviewHttp {
    fn url(&self) -> &str {
        match self {
            Self::Thumbnail { url, .. } | Self::BoundedStill { url, .. } => url,
        }
    }

    fn verified(&self) -> bool {
        matches!(self, Self::BoundedStill { .. })
    }

    fn encrypted(&self) -> bool {
        matches!(
            self,
            Self::BoundedStill {
                encrypted: true,
                ..
            }
        )
    }

    fn budget(&self) -> usize {
        HTTP_THUMBNAIL_LIMIT
            + if matches!(
                self,
                Self::BoundedStill { key: Some(_), .. } | Self::Thumbnail { key: Some(_), .. }
            ) {
                16
            } else {
                0
            }
    }
}

pub(crate) struct Thumbnails {
    pub(crate) cdn: Option<MediaDescriptor>,
    http: Vec<PreviewHttp>,
    tp: Option<TpMediaDescriptor>,
    require_verified: bool,
}

const HTTP_THUMBNAIL_LIMIT: usize = 512 * 1024;

impl Thumbnails {
    pub(crate) fn cdn_budget(&self) -> Option<u64> {
        self.cdn.as_ref().map(|desc| {
            let size = desc.expected_bytes.unwrap_or(HTTP_THUMBNAIL_LIMIT as u64);
            (size / 16 + 1) * 16
        })
    }

    pub(crate) fn reservation(&self) -> u64 {
        self.bounded_reservation(u64::MAX)
    }

    pub(crate) fn bounded_reservation(&self, limit: u64) -> u64 {
        self.cdn_budget()
            .into_iter()
            .chain(self.http.iter().map(|route| route.budget() as u64))
            .chain(self.tp.as_ref().map(|_| HTTP_THUMBNAIL_LIMIT as u64 + 16))
            .fold(0, |reserved, bytes| {
                if bytes <= limit - reserved {
                    reserved + bytes
                } else {
                    reserved
                }
            })
    }

    pub(crate) async fn fallback_preview(
        &self,
        transport: &dyn HttpTransport,
        clock: &dyn Clock,
        current: impl Fn() -> bool,
        trace: Option<&ReadTrace>,
        mut failure: ReadError,
        mut budget: u64,
    ) -> Result<Vec<u8>, ReadError> {
        for route in &self.http {
            if !current() {
                return Err(ReadError::Cancelled);
            }
            if (self.require_verified || failure == ReadError::Integrity) && !route.verified() {
                continue;
            }
            let Some(remaining) = budget.checked_sub(route.budget() as u64) else {
                continue;
            };
            budget = remaining;
            let source = if route.encrypted() { 6 } else { 4 };
            let http = TraceHttp {
                inner: transport,
                trace,
                route: source,
            };
            let candidate = async {
                if let PreviewHttp::BoundedStill {
                    expires_at: Some(expiry),
                    ..
                } = route
                {
                    if *expiry
                        <= u64::from(clock.unix_time_secs().map_err(|_| ReadError::Download)?)
                    {
                        return Err(ReadError::Expired);
                    }
                }
                let raw = fetch_http(
                    route.url(),
                    route.budget(),
                    &http,
                    &current,
                    route.verified(),
                )
                .await?;
                let bytes = match route {
                    PreviewHttp::Thumbnail { key, .. } => {
                        // Some CDN thumbnails are AES-wrapped. Only emit a
                        // sanitized still; this cannot satisfy an original.
                        if let Ok(still) = still_preview(&raw) {
                            return Ok(still);
                        }
                        let Some(key) = key else {
                            return Err(ReadError::Format);
                        };
                        let decode = |data: Vec<u8>| still_preview(&data).ok();
                        return wechat_protocol::crypto::cbc_decrypt(&raw, key.as_slice())
                            .ok()
                            .and_then(decode)
                            .or_else(|| {
                                media::decrypt_cdn(&raw, key.as_slice())
                                    .ok()
                                    .and_then(decode)
                            })
                            .ok_or(ReadError::Format);
                    }
                    PreviewHttp::BoundedStill {
                        digest: expected,
                        key,
                        ..
                    } => {
                        let matches = |bytes: &[u8]| {
                            (1..=HTTP_THUMBNAIL_LIMIT).contains(&bytes.len())
                                && digest(bytes) == *expected
                        };
                        if matches(&raw) {
                            raw
                        } else if let Some(key) = key {
                            wechat_protocol::crypto::cbc_decrypt(&raw, key.as_slice())
                                .ok()
                                .filter(|bytes| matches(bytes))
                                .or_else(|| {
                                    media::decrypt_cdn(&raw, key.as_slice())
                                        .ok()
                                        .filter(|bytes| matches(bytes))
                                })
                                .ok_or(ReadError::Integrity)?
                        } else {
                            return Err(ReadError::Integrity);
                        }
                    }
                };
                still_preview(&bytes)
            }
            .await;
            match candidate {
                Ok(bytes) if current() => return Ok(bytes),
                Ok(_) | Err(ReadError::Cancelled) => return Err(ReadError::Cancelled),
                Err(issue) => failure = failure.combine(issue),
            }
        }
        if let Some(descriptor) = &self.tp {
            if !current() {
                return Err(ReadError::Cancelled);
            }
            if budget < HTTP_THUMBNAIL_LIMIT as u64 + 16 {
                return Err(failure);
            }
            let route = TraceHttp {
                inner: transport,
                trace,
                route: 7,
            };
            let cap = HTTP_THUMBNAIL_LIMIT + 16;
            let http = BoundedRead {
                inner: &route,
                exact_length: cap,
            };
            let result =
                media::fetch_tp_media_async(descriptor, &http, clock, |position, total| {
                    anyhow::ensure!(current(), ReadError::Cancelled);
                    anyhow::ensure!(
                        position <= cap as u64 && total.is_none_or(|n| n <= cap as u64),
                        "Sticker preview revoked or exceeds size"
                    );
                    Ok(())
                })
                .await
                .map_err(|error| transport_error(&error))
                .and_then(|media| {
                    if !current() {
                        return Err(ReadError::Cancelled);
                    }
                    if media.requested_quality != MediaQuality::Thumbnail
                        || media.substituted_filetype.is_some()
                        || !(1..=HTTP_THUMBNAIL_LIMIT).contains(&media.bytes.len())
                        || !descriptor
                            .expected_md5
                            .as_ref()
                            .is_some_and(|md5| md5.eq_ignore_ascii_case(&media.md5))
                    {
                        return Err(ReadError::Integrity);
                    }
                    still_preview(&media.bytes)
                });
            return result.map_err(|error| error.combine(failure));
        }
        if current() {
            Err(failure)
        } else {
            Err(ReadError::Cancelled)
        }
    }
}

pub(crate) fn still_preview(bytes: &[u8]) -> Result<Vec<u8>, ReadError> {
    if bytes.is_empty() || bytes.len() > MAX_DOWNLOAD {
        return Err(ReadError::Integrity);
    }
    crate::pictures::first_preview(bytes).ok_or(ReadError::Format)
}

#[derive(Default)]
struct Offer {
    digest: Option<String>,
    original: Originals,
    thumbnail: Option<MediaDescriptor>,
    thumbnail_http: Vec<PreviewHttp>,
    thumbnail_tp: Option<TpMediaDescriptor>,
    rejected_address: bool,
}

fn offer(message: &AddMessage, account: &str) -> Option<Offer> {
    if !matches!(message.message_type, 47 | 49)
        || (message.from != account && message.to != account)
    {
        return None;
    }
    let text = message.content_text.as_deref()?;
    if text.len() > MAX_PACKET {
        return None;
    }
    let input = crate::message_projection::group_sender(message, account)
        .and_then(|sender| text.strip_prefix(sender)?.strip_prefix(":\n"))
        .unwrap_or(text);
    match message.message_type {
        47 => offer_from_xml(input),
        49 => shared_offer(input),
        _ => None,
    }
}

fn unique_child<'a, 'i>(
    parent: roxmltree::Node<'a, 'i>,
    tag: &str,
) -> Option<roxmltree::Node<'a, 'i>> {
    let mut matches = parent
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == tag);
    let node = matches.next()?;
    (matches.next().is_none() && node.tag_name().namespace().is_none()).then_some(node)
}

fn aes_key(value: &str) -> Option<Vec<u8>> {
    if value.len() != 32 || !value.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    (0..32)
        .step_by(2)
        .map(|i| u8::from_str_radix(&value[i..i + 2], 16).ok())
        .collect()
}

fn optional_field<'a, 'i>(node: roxmltree::Node<'a, 'i>, tag: &str) -> Option<Option<&'a str>> {
    let mut matches = node
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == tag);
    let Some(first) = matches.next() else {
        return Some(None);
    };
    if matches.next().is_some() || first.tag_name().namespace().is_some() {
        return None;
    }
    let mut values = first.children();
    let Some(value) = values.next() else {
        return Some(None);
    };
    let value = value.text()?.trim();
    values
        .next()
        .is_none()
        .then_some((!value.is_empty()).then_some(value))
}

fn shared_thumbnail(attach: roxmltree::Node<'_, '_>) -> Option<MediaDescriptor> {
    let id = optional_field(attach, "cdnthumburl")??;
    if id.len() > 8192
        || !id.is_ascii()
        || id.contains("://")
        || id
            .bytes()
            .any(|b| b.is_ascii_whitespace() || b.is_ascii_control())
    {
        return None;
    }
    let aes_key = aes_key(optional_field(attach, "cdnthumbaeskey")??)?;
    let expected_bytes = match optional_field(attach, "cdnthumblength")? {
        Some(value) => {
            let bytes = value.parse::<u64>().ok()?;
            if bytes > MAX_DOWNLOAD as u64 {
                return None;
            }
            (bytes > 0).then_some(bytes)
        }
        None => None,
    };
    let expected_md5 = optional_field(attach, "cdnthumbmd5")?;
    if expected_md5.is_some_and(|s| s.len() != 32 || !s.bytes().all(|b| b.is_ascii_hexdigit())) {
        return None;
    }
    Some(MediaDescriptor {
        file_id: id.into(),
        aes_key,
        quality: MediaQuality::Thumbnail,
        expected_bytes,
        expected_md5: expected_md5.map(str::to_ascii_lowercase),
        strict_size: true,
        expires_at: None,
    })
}

/// URL thumbnails do not carry the original's MD5. Keep them display-only
/// and require the existing pinned TLS route, never plaintext HTTP.
fn safe_thumbnail_url(value: &str) -> Option<String> {
    let mut url = validate_ios_sticker_url(value).ok()?;
    if url.scheme() == "http" {
        url.set_scheme("https").ok()?;
    }
    validate_ios_sticker_url(url.as_str())
        .ok()
        .map(|url| url.to_string())
}

fn shared_offer(input: &str) -> Option<Offer> {
    if input.len() > MAX_PACKET {
        return None;
    }
    let doc = Document::parse_with_options(
        input,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 256,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    if root.tag_name().namespace().is_some()
        || doc
            .descendants()
            .any(|n| n.ancestors().take(33).count() > 32)
    {
        return None;
    }
    let app = match root.tag_name().name() {
        "msg" => unique_child(root, "appmsg")?,
        "appmsg" => root,
        _ => return None,
    };
    let text = |parent, name| {
        let mut values = unique_child(parent, name)?.children();
        let value = values.next()?.text()?.trim();
        (values.next().is_none() && !value.is_empty()).then_some(value)
    };
    if text(app, "type")?.parse::<i32>().ok()? != 8 {
        return None;
    }
    let mut attaches = app
        .children()
        .filter(|node| node.is_element() && node.tag_name().name() == "appattach");
    let attach = attaches.next();
    if attaches.next().is_some() || attach.is_some_and(|node| node.tag_name().namespace().is_some())
    {
        return None;
    }
    let digest_field = attach
        .map(|node| optional_field(node, "emoticonmd5"))
        .unwrap_or(Some(None));
    let digest = digest_field.flatten().and_then(checked_digest);
    let digest_consistent = digest_field.is_some_and(|field| field.is_none() || digest.is_some());
    let length = attach
        .map(|node| optional_field(node, "totallen"))
        .unwrap_or(Some(None))
        .and_then(|value| checked_length(value));
    let mut rejected_address = false;
    let packed_url = (|| {
        let attach = attach?;
        let expected_md5 = digest.as_deref()?;
        let bytes = STANDARD.decode(text(attach, "emojiinfo")?).ok()?;
        let fields = protobuf::decode(&bytes).ok()?;
        let identity = std::str::from_utf8(protobuf::data(&fields, 1).ok()?).ok()?;
        if !identity.eq_ignore_ascii_case(expected_md5) {
            return None;
        }
        let url = std::str::from_utf8(protobuf::data(&fields, 2).ok()?).ok()?;
        if validate_ios_sticker_url(url).is_err() {
            rejected_address = true;
            return None;
        }
        Some(url.to_owned())
    })();
    let mut offer = Offer {
        digest: digest.clone(),
        thumbnail: attach.and_then(shared_thumbnail),
        rejected_address,
        ..Offer::default()
    };
    if let (Some(url), Some(digest), Some(length)) = (packed_url, digest.as_ref(), length) {
        if let Some(length) = length {
            offer.original.0.push(OriginalPlan::Http {
                descriptor: StickerDescriptor {
                    url,
                    expected_bytes: length,
                    expected_md5: digest.clone(),
                    expires_at: None,
                },
                key: None,
                encrypted: false,
            });
        } else if let Ok(url) = validate_ios_sticker_url(&url) {
            offer.thumbnail_http.push(PreviewHttp::BoundedStill {
                url: url.into(),
                digest: digest.clone(),
                key: None,
                expires_at: None,
                encrypted: false,
            });
        }
    }
    if let Some(url) = text(app, "thumburl") {
        if let Some(url) = safe_thumbnail_url(url) {
            let thumb_md5 = attach
                .map(|node| optional_field(node, "cdnthumbmd5"))
                .unwrap_or(Some(None));
            match thumb_md5 {
                Some(Some(value)) => {
                    // The alternate URL can only substitute for this thumbnail
                    // if it proves its own advertised thumbnail digest.
                    if let Some(digest) = checked_digest(value) {
                        let key = attach
                            .and_then(|node| optional_field(node, "cdnthumbaeskey"))
                            .flatten()
                            .and_then(aes_key)
                            .map(Zeroizing::new);
                        offer.thumbnail_http.insert(
                            0,
                            PreviewHttp::BoundedStill {
                                url,
                                digest,
                                key,
                                expires_at: None,
                                encrypted: false,
                            },
                        );
                    }
                }
                Some(None) => offer
                    .thumbnail_http
                    .insert(0, PreviewHttp::Thumbnail { url, key: None }),
                None => {} // Duplicate or malformed evidence must not be discarded.
            }
        } else {
            offer.rejected_address = true;
        }
    }
    // The desktop's 49/8 fallback also sees an emoji element. Limit it
    // here to an unambiguous direct child in the same authenticated card,
    // never to forwarded records, unrelated nodes or quoted raw payloads.
    let scoped_parents = [Some(app), (root != app).then_some(root)];
    let mut elements = scoped_parents
        .into_iter()
        .flatten()
        .flat_map(|parent| parent.children())
        .filter(|child| child.is_element() && child.tag_name().name() == "emoji");
    let emoji = elements
        .next()
        .filter(|node| node.tag_name().namespace().is_none());
    let emoji = if elements.next().is_none() {
        emoji
    } else {
        None
    };
    if let Some(node) = emoji {
        let field = node.attribute("md5").filter(|value| !value.is_empty());
        let local_digest = field.and_then(checked_digest);
        let local_length = checked_length(node.attribute("len"));
        // Conflicting metadata must not redirect a verified original or
        // source thumbnail to a different sticker.
        let agrees = field.is_none()
            || local_digest.is_some()
                && digest
                    .as_ref()
                    .is_none_or(|expected| Some(expected) == local_digest.as_ref());
        let same_size = match (length.flatten(), local_length.flatten()) {
            (Some(a), Some(b)) => a == b,
            _ => true,
        };
        if digest_consistent && agrees && same_size && length.is_some() && local_length.is_some() {
            let fallback = emoji_offer(node, digest.as_deref(), length.flatten());
            offer.rejected_address |= fallback.rejected_address;
            if offer.digest.is_none() {
                offer.digest = fallback.digest;
            }
            for route in fallback.original.0 {
                if let OriginalPlan::Http {
                    descriptor: candidate,
                    key: fallback_key,
                    ..
                } = &route
                {
                    let duplicate = offer.original.0.iter_mut().find_map(|old| match old {
                        OriginalPlan::Http {
                            descriptor, key, ..
                        } if descriptor.url == candidate.url
                            && descriptor.expected_md5 == candidate.expected_md5
                            && descriptor.expected_bytes == candidate.expected_bytes =>
                        {
                            Some((descriptor, key))
                        }
                        _ => None,
                    });
                    if let Some((descriptor, key)) = duplicate {
                        // EmojiInfo may supply only a URL; the matching
                        // scoped emoji element provides its AES key.
                        if key.is_none() {
                            *key = fallback_key.clone();
                        }
                        descriptor.expires_at = [descriptor.expires_at, candidate.expires_at]
                            .into_iter()
                            .flatten()
                            .min();
                        continue;
                    }
                }
                offer.original.0.push(route);
            }
            for route in fallback.thumbnail_http {
                // An unverified legacy role must not mask a verified route.
                if !offer
                    .thumbnail_http
                    .iter()
                    .any(|old| old.url() == route.url() && old.verified() == route.verified())
                {
                    offer.thumbnail_http.push(route);
                }
            }
            offer.thumbnail_tp = fallback.thumbnail_tp;
        }
    }
    // Like desktop, try the explicit thumbnail URL as a last source. It
    // only supplies an original if the message's exact size and MD5 match.
    // Keep its separate display-only path for ordinary thumbnails.
    if let (Some(url), Some(digest), Some(Some(length))) = (
        text(app, "thumburl").and_then(|url| validate_ios_sticker_url(url).ok()),
        digest,
        length,
    ) {
        offer
            .original
            .add_original_candidate(url.as_str(), length, &digest, None, None, false);
    }
    Some(offer)
}

fn checked_digest(value: &str) -> Option<String> {
    (value.len() == 32 && value.bytes().all(|b| b.is_ascii_hexdigit()))
        .then(|| value.to_ascii_lowercase())
}

fn checked_length(value: Option<&str>) -> Option<Option<u64>> {
    let Some(value) = value.filter(|s| !s.is_empty()) else {
        return Some(None);
    };
    if !value.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let n = value.parse::<u64>().ok()?;
    (n <= MAX_DOWNLOAD as u64).then_some((n != 0).then_some(n))
}

fn offer_from_xml(input: &str) -> Option<Offer> {
    if input.len() > MAX_PACKET {
        return None;
    }
    let doc = Document::parse_with_options(
        input,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 96,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    if root.tag_name().namespace().is_some() || !root.has_tag_name("msg") {
        return None;
    }
    Some(emoji_offer(unique_child(root, "emoji")?, None, None))
}

fn emoji_offer(
    n: roxmltree::Node<'_, '_>,
    card_digest: Option<&str>,
    card_length: Option<u64>,
) -> Offer {
    let digest = n
        .attribute("md5")
        .filter(|value| !value.is_empty())
        .map(checked_digest)
        .unwrap_or_else(|| card_digest.map(str::to_owned));
    let mut offer = Offer {
        digest: digest.clone(),
        ..Offer::default()
    };
    let key = n.attribute("aeskey").and_then(aes_key).map(Zeroizing::new);
    if let Some(url) = n.attribute("thumburl").filter(|url| !url.is_empty()) {
        if let Some(url) = safe_thumbnail_url(url) {
            offer.thumbnail_http.push(PreviewHttp::Thumbnail {
                url,
                key: key.clone(),
            });
        } else {
            offer.rejected_address = true;
        }
    }
    let Some(length) = checked_length(n.attribute("len")) else {
        return offer;
    };
    let length = length.or(card_length);
    let expires_at = match n.attribute("expiretime") {
        None | Some("") => None,
        Some(value) => match value.parse::<u64>() {
            Ok(value) => Some(value),
            Err(_) => return offer,
        },
    }
    .filter(|&n| n > 0);
    let Some(expected_md5) = digest else {
        return offer;
    };
    let mut seen = std::collections::HashSet::new();
    for (field, encrypted) in [
        ("cdnurl", false),
        ("externurl", false),
        ("encrypturl", true),
    ] {
        let Some(url) = n.attribute(field).filter(|url| !url.is_empty()) else {
            continue;
        };
        let Ok(approved) = validate_ios_sticker_url(url) else {
            offer.rejected_address = true;
            continue;
        };
        if !seen.insert(approved.clone()) {
            continue;
        }
        if let Some(length) = length {
            offer.original.0.push(OriginalPlan::Http {
                descriptor: StickerDescriptor {
                    url: url.into(),
                    expected_bytes: length,
                    expected_md5: expected_md5.clone(),
                    expires_at,
                },
                key: key.clone(),
                encrypted,
            });
        } else if !offer
            .thumbnail_http
            .iter()
            .any(|route| route.verified() && route.url() == approved.as_str())
        {
            offer.thumbnail_http.push(PreviewHttp::BoundedStill {
                url: approved.into(),
                digest: expected_md5.clone(),
                key: key.clone(),
                expires_at,
                encrypted,
            });
        }
    }
    if let (Some(url), Some(auth_key), Some(key)) =
        (n.attribute("tpurl"), n.attribute("tpauthkey"), key.as_ref())
    {
        if media::validate_tp_media_url(url).is_ok()
            && media::validate_tp_auth_key(auth_key).is_ok()
        {
            let candidate = TpMediaDescriptor {
                url: url.into(),
                auth_key: auth_key.into(),
                aes_key: key.to_vec(),
                quality: MediaQuality::Thumbnail,
                expected_bytes: length,
                expected_md5: Some(expected_md5.clone()),
                strict_size: length.is_some(),
                expires_at,
            };
            if length.is_some() {
                offer.original.0.push(OriginalPlan::Enterprise(candidate));
            } else {
                offer.thumbnail_tp = Some(candidate);
            }
        }
    }
    if let (Some(length), Some(url)) = (
        length,
        n.attribute("thumburl")
            .and_then(|url| validate_ios_sticker_url(url).ok()),
    ) {
        offer.original.add_original_candidate(
            url.as_str(),
            length,
            &expected_md5,
            expires_at,
            key,
            false,
        );
    }
    offer
}

pub(crate) fn embedded_offer(packet: &[u8], content: &str, kind: u32) -> Option<Value> {
    let item = match kind {
        47 => offer_from_xml(content),
        49 => shared_offer(content),
        _ => None,
    }?;
    let (value, supported) = project_offer(packet, item);
    supported.then_some(value)
}

pub(crate) fn project(message: &AddMessage, account: &str) -> (Value, bool) {
    project_offer(&message.raw, offer(message, account).unwrap_or_default())
}

pub(crate) fn project_shared(message: &AddMessage, account: &str) -> Option<(Value, bool)> {
    (message.message_type == 49).then_some(())?;
    Some(project_offer(&message.raw, offer(message, account)?))
}

fn project_offer(packet: &[u8], item: Offer) -> (Value, bool) {
    let bound = !packet.is_empty() && packet.len() <= MAX_PACKET;
    let original = bound && !item.original.0.is_empty();
    let thumbnail = bound
        && (item.thumbnail.is_some()
            || !item.thumbnail_http.is_empty()
            || item.thumbnail_tp.is_some());
    let mut row =
        json!({"digest":item.digest,"protectedPacket":original.then(|| STANDARD.encode(packet))});
    if thumbnail {
        row["hasThumbnail"] = json!(true);
        if !original {
            row["thumbnailOnlyPacket"] = json!(STANDARD.encode(packet));
        }
    }
    if bound && !original && !thumbnail && item.rejected_address {
        row["hasBlockedAddress"] = json!(true);
    }
    (row, original || thumbnail)
}

fn scoped_offer(packet: &[u8], account: &str, thread: &str, id: &str) -> Option<Offer> {
    if packet.is_empty() || packet.len() > MAX_PACKET {
        return None;
    }
    let msg = wire::decode_add_message(packet, account).ok()?;
    if msg.peer != thread || msg.server_message_id.as_deref() != Some(id) {
        return None;
    }
    if let Some(offer) = offer(&msg, account) {
        return Some(offer);
    }
    if msg.message_type != 49 {
        return None;
    }
    for (kind, parse) in [
        (47, offer_from_xml as fn(&str) -> Option<Offer>),
        (49, shared_offer),
    ] {
        if let Some(content) = crate::message_projection::quoted_media_content(&msg, account, kind)
        {
            return parse(&content);
        }
    }
    None
}

pub(crate) fn original_for(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
) -> Option<Originals> {
    let original = scoped_offer(packet, account, thread, id)?.original;
    (!original.0.is_empty()).then_some(original)
}

pub(crate) fn thumbnails_for(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
) -> Option<Thumbnails> {
    scoped_thumbnails(packet, account, thread, id, false)
}

pub(crate) fn scoped_thumbnails(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
    recover_length: bool,
) -> Option<Thumbnails> {
    let mut offer = scoped_offer(packet, account, thread, id)?;
    if recover_length {
        // Manual recovery after original verification fails: a bounded
        // response with the exact message digest may supply a display still
        // even when the message's advertised length is stale. Keep this out
        // of original download, export, Saved, and the automatic queue.
        for plan in offer.original.0 {
            let OriginalPlan::Http {
                descriptor,
                key,
                encrypted,
            } = plan
            else {
                continue;
            };
            if offer.thumbnail_http.iter().any(|p| {
                matches!(p, PreviewHttp::BoundedStill { url, .. }
                if url == &descriptor.url)
            }) {
                continue;
            }
            offer.thumbnail_http.push(PreviewHttp::BoundedStill {
                url: descriptor.url,
                digest: descriptor.expected_md5,
                key,
                expires_at: descriptor.expires_at,
                encrypted,
            });
        }
    }
    let require_verified = recover_length
        || offer
            .thumbnail
            .as_ref()
            .is_some_and(|d| d.expected_md5.is_some())
        || offer.thumbnail_tp.is_some()
        || offer.thumbnail_http.iter().any(PreviewHttp::verified);
    if require_verified {
        offer.thumbnail_http.retain(PreviewHttp::verified);
    }
    // Same order as the desktop's portable fallback: regular URL sources,
    // followed by encrypted URLs and finally Enterprise WeChat.
    offer.thumbnail_http.sort_by_key(PreviewHttp::encrypted);
    (offer.thumbnail.is_some() || !offer.thumbnail_http.is_empty() || offer.thumbnail_tp.is_some())
        .then_some(Thumbnails {
            cdn: offer.thumbnail,
            http: offer.thumbnail_http,
            tp: offer.thumbnail_tp,
            require_verified,
        })
}

pub(crate) fn thumbnail_for(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
) -> Option<MediaDescriptor> {
    scoped_offer(packet, account, thread, id)?.thumbnail
}

#[cfg(test)]
pub(crate) fn descriptor_for(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
) -> Option<StickerDescriptor> {
    match original_for(packet, account, thread, id)?
        .0
        .into_iter()
        .next()?
    {
        OriginalPlan::Http { descriptor, .. } => Some(descriptor),
        OriginalPlan::Enterprise(_) => None,
    }
}

/// Small original animation assets shared by the composer and offline demo.
pub(crate) fn builtin(index: usize) -> Option<&'static [u8]> {
    type Library = [Option<Vec<u8>>; BUILTIN_COUNT];
    static ITEMS: OnceLock<Library> = OnceLock::new();
    ITEMS
        .get_or_init(|| std::array::from_fn(draw))
        .get(index)?
        .as_deref()
}

fn draw(index: usize) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    {
        let mut writer = GifEncoder::new_with_speed(&mut out, 12);
        writer.set_repeat(Repeat::Infinite).ok()?;
        let palette = [
            [[249, 236, 216], [234, 139, 80], [70, 51, 43]],
            [[225, 244, 239], [60, 166, 136], [29, 76, 68]],
            [[238, 233, 249], [145, 113, 218], [62, 48, 105]],
        ];
        let [background, accent, ink] = palette[index];
        for frame in 0..8 {
            let bounce = [0., 2., 3., 2., 0., -1., -2., -1.][frame];
            let pixels = RgbaImage::from_fn(112, 112, |x, y| {
                let x = x as f32 - 56.;
                let y = y as f32 - 54. + bounce;
                let shape = match index {
                    0 => {
                        let a = x / 35.;
                        let b = -y / 35.;
                        (a * a + b * b - 0.7).powi(3) - a * a * b.powi(3) < 0.
                    }
                    1 => x * x + y * y < 38. * 38.,
                    _ => (x.abs() * 0.85 + y.abs()) < 42. || (y.abs() < 7. && x.abs() < 45.),
                };
                let eyes = (x.abs() - 12.).abs() < 2.6 && (y + 2.).abs() < 3.;
                let smile = x.abs() < 10. && (y - (11. + (1. - x * x / 100.) * 4.)).abs() < 1.3;
                let rgb = if shape && (eyes || smile) {
                    ink
                } else if shape {
                    accent
                } else {
                    background
                };
                Rgba([rgb[0], rgb[1], rgb[2], 255])
            });
            writer
                .encode_frame(Frame::from_parts(
                    pixels,
                    0,
                    0,
                    Delay::from_numer_denom_ms(110, 1),
                ))
                .ok()?;
        }
    }
    valid_image(&out, true).then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stock_animations_are_valid_and_distinct() {
        let a = builtin(0).unwrap();
        let b = builtin(1).unwrap();
        assert_ne!(digest(a), digest(b));
        assert_eq!(
            wechat_ext_compat::still_image::inspect_still_image(a)
                .unwrap()
                .frames,
            8
        );
        assert!(builtin(3).is_none());
        assert!(!valid_image(&a[..a.len() - 1], true));
    }

    #[test]
    fn app_message_adaptation_shared_sticker_binds_original_and_embedded_source() {
        let account = "self";
        let digest = "0123456789abcdef0123456789abcdef";
        let url = "https://wxapp.tc.qq.com/shared-fixture";
        let make = |identity: &str, url: &str, size: u64| {
            let data = [
                protobuf::bytes(1, identity.as_bytes()),
                protobuf::bytes(2, url.as_bytes()),
            ]
            .concat();
            format!("<msg><appmsg><type>8</type><appattach><totallen>{size}</totallen><emoticonmd5>{digest}</emoticonmd5><emojiinfo>{}</emojiinfo></appattach></appmsg></msg>", STANDARD.encode(data))
        };
        let good = make(digest, url, 32);
        let packet = |xml: &str| crate::fixture_message_kind("peer", account, xml, 51, 1, 49);
        let direct = packet(&good);
        let desc = descriptor_for(&direct, account, "peer", "51").unwrap();
        assert_eq!(desc.expected_bytes, 32);
        assert_eq!(desc.expected_md5, digest);
        assert_eq!(desc.url, url);
        let row = wire::decode_add_message(&direct, account).unwrap();
        let (card, supported) = project_shared(&row, account).unwrap();
        assert!(supported);
        assert_eq!(card["digest"], digest);
        assert_eq!(card["protectedPacket"], STANDARD.encode(&direct));
        assert!(descriptor_for(&direct, account, "wrong", "51").is_none());
        assert!(descriptor_for(&direct, account, "peer", "52").is_none());
        assert!(descriptor_for(&direct, "wrong", "peer", "51").is_none());

        let escaped = good
            .replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;");
        let quote = format!("<msg><appmsg><type>57</type><title>quoted</title><refermsg><type>49</type><svrid>50</svrid><fromusr>peer</fromusr><content>{escaped}</content></refermsg></appmsg></msg>");
        let outer = packet(&quote);
        let row = wire::decode_add_message(&outer, account).unwrap();
        let embedded = crate::message_projection::quote(&row, account)
            .unwrap()
            .excerpt
            .unwrap();
        assert_eq!(embedded["kind"], "sticker");
        assert_eq!(embedded["sticker"]["digest"], digest);
        assert_eq!(
            descriptor_for(&outer, account, "peer", "51").unwrap().url,
            url
        );
        assert!(descriptor_for(&outer, account, "peer", "50").is_none());

        for bad in [
            make("bad", url, 32),
            make(digest, "https://example.invalid/video", 32),
            make(digest, url, MAX_DOWNLOAD as u64 + 1),
            good.replace("<type>8</type>", "<type>8</type><type>8</type>"),
        ] {
            let packet = packet(&bad);
            assert!(descriptor_for(&packet, account, "peer", "51").is_none());
        }
    }

    #[test]
    fn received_sticker_accepts_desktop_formats_outside_gif_send_limits() {
        let gif = |width, frames| {
            let mut bytes = Vec::new();
            {
                let mut encoder = GifEncoder::new(&mut bytes);
                for _ in 0..frames {
                    encoder
                        .encode_frame(Frame::new(RgbaImage::from_pixel(
                            width,
                            8,
                            Rgba([23, 42, 70, 255]),
                        )))
                        .unwrap();
                }
            }
            bytes
        };
        for sample in [gif(640, 2), gif(8, 61), gif(8, 121)] {
            assert!(valid_image(&sample, false));
            assert!(!valid_image(&sample, true));
            let still = still_preview(&sample).unwrap();
            assert_eq!(
                wechat_ext_compat::still_image::inspect_still_image(&still)
                    .unwrap()
                    .frames,
                1
            );
            assert!(!valid_image(&sample[..sample.len() - 1], false));
            assert!(still_preview(&sample[..sample.len() - 1]).is_err());
        }
    }

    #[test]
    fn sticker_display_preserves_webp_and_checks_thumb_and_tp_evidence() {
        let webp = include_bytes!("../../../../Fixtures/two-frame.webp");
        assert!(valid_image(webp, false));
        assert!(
            !valid_image(webp, true),
            "display support must not broaden GIF sending"
        );
        assert!(!valid_image(&webp[..webp.len() - 3], false));

        let make = |xml: &str, kind| crate::fixture_message_kind("peer", "self", xml, 700, 1, kind);
        let fields = "<cdnthumburl>sticker-thumb-fixture</cdnthumburl><cdnthumbaeskey>01010101010101010101010101010101</cdnthumbaeskey><cdnthumblength>96</cdnthumblength>";
        let xml =
            format!("<msg><appmsg><type>8</type><appattach>{fields}</appattach></appmsg></msg>");
        let packet = make(&xml, 49);
        let card = wire::decode_add_message(&packet, "self").unwrap();
        let (value, supported) = project_shared(&card, "self").unwrap();
        assert!(supported);
        assert_eq!(value["hasThumbnail"], true);
        assert_eq!(value["thumbnailOnlyPacket"], STANDARD.encode(&packet));
        assert!(
            value["protectedPacket"].is_null()
                && original_for(&packet, "self", "peer", "700").is_none()
        );
        let thumb = thumbnail_for(&packet, "self", "peer", "700").unwrap();
        assert_eq!(thumb.file_id, "sticker-thumb-fixture");
        assert_eq!(thumb.expected_bytes, Some(96));
        assert!(thumbnail_for(&packet, "self", "elsewhere", "700").is_none());
        let mode = crate::pictures::Variant::Thumbnail;
        let route = crate::pictures::plan_for(&packet, "self", "peer", "700", mode).unwrap();
        assert_eq!(crate::pictures::preview_reservation(&route, mode), Some(96));
        assert!(crate::pictures::original_plan(&packet, "self", "peer", "700").is_none());
        for malformed in [
            xml.replace("sticker-thumb-fixture", "https://127.0.0.1/private"),
            xml.replace(">96<", ">99999999<"),
            xml.replace(
                "</cdnthumblength>",
                "</cdnthumblength><cdnthumblength>96</cdnthumblength>",
            ),
        ] {
            assert!(thumbnail_for(&make(&malformed, 49), "self", "peer", "700").is_none());
        }

        let digest = "0123456789abcdef0123456789abcdef";
        let xml = format!("<msg><emoji len='48' md5='{digest}' tpurl='https://wwfile.work.weixin.qq.com/fixture' tpauthkey='fixture-auth' aeskey='02020202020202020202020202020202'/></msg>");
        let tp = make(&xml, 47);
        let plan = original_for(&tp, "self", "peer", "700").unwrap();
        assert!(matches!(plan.0.as_slice(), [OriginalPlan::Enterprise(_)]));
        assert_eq!(plan.reservation(), 64);
        assert_eq!(plan.identity(), digest);
        let blocked = make(&xml.replace("wwfile.work.weixin.qq.com", "localhost"), 47);
        assert!(original_for(&blocked, "self", "peer", "700").is_none());
    }

    #[test]
    fn sticker_legacy_http_requires_both_identity_check_and_current_session() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        assert!(legacy_http_scope().is_none());
        rt.block_on(async {
            HTTP_CHECKS_IDENTITY
                .scope(true, async {
                    assert!(legacy_http_scope().is_none());
                })
                .await;
            let owner = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(true));
            let fence = owner.clone();
            STICKER_READ_SCOPE
                .scope(
                    std::sync::Arc::new(move || fence.load(std::sync::atomic::Ordering::Acquire)),
                    async {
                        HTTP_CHECKS_IDENTITY
                            .scope(false, async {
                                assert!(legacy_http_scope().is_none());
                            })
                            .await;
                        HTTP_CHECKS_IDENTITY
                            .scope(true, async {
                                let lease = legacy_http_scope().unwrap();
                                owner.store(false, std::sync::atomic::Ordering::Release);
                                assert!(!lease() && legacy_http_scope().is_none());
                            })
                            .await;
                    },
                )
                .await;
        });
    }

    #[test]
    fn sticker_trace_keeps_response_status_when_body_fails() {
        use wechat_protocol::transport::{HttpResponse, TransportFuture};
        struct TruncatedResponse;
        impl HttpTransport for TruncatedResponse {
            fn send(&self, _: HttpRequest) -> TransportFuture<'_, anyhow::Result<HttpResponse>> {
                Box::pin(async {
                    trace_phase(TraceStage::Dns, TraceCause::Ok, 0);
                    trace_phase(TraceStage::Headers, TraceCause::Ok, 200);
                    trace_phase(TraceStage::Body, TraceCause::ReadFailed, 0);
                    Err(TransportError::Disconnected.into())
                })
            }
        }
        let trace = ReadTrace::default();
        let http = TraceHttp {
            inner: &TruncatedResponse,
            trace: Some(&trace),
            route: 1,
        };
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        assert!(rt
            .block_on(http.send(HttpRequest {
                method: HttpMethod::Get,
                url: "https://wxapp.tc.qq.com/test".parse().unwrap(),
                headers: Vec::new(),
                body: Vec::new(),
                timeout: Duration::from_secs(1),
                max_response_bytes: 32,
            }))
            .is_err());
        let mut copied = [0; TRACE_BYTES];
        trace.copy_into(&mut copied);
        assert_eq!(
            &copied[16..22],
            &[
                1,
                TraceStage::Headers as u8,
                TraceCause::Ok as u8,
                1,
                200,
                0
            ]
        );
        assert_eq!(
            &copied[24..30],
            &[
                1,
                TraceStage::Body as u8,
                TraceCause::ReadFailed as u8,
                1,
                0,
                0
            ]
        );
        assert!(copied[32..].iter().all(|&byte| byte == 0));
    }

    #[test]
    fn sticker_fallback_tries_alternates_only_inside_scope_and_preserves_diagnostic() {
        use std::sync::{
            atomic::{AtomicBool, Ordering},
            Mutex,
        };
        use wechat_protocol::transport::{HttpResponse, SystemClock, TransportFuture};

        struct Offline {
            picture: Vec<u8>,
            encrypted: Vec<u8>,
            hit: Mutex<Vec<String>>,
        }
        impl HttpTransport for Offline {
            fn send<'a>(
                &'a self,
                request: HttpRequest,
            ) -> TransportFuture<'a, anyhow::Result<HttpResponse>> {
                assert_eq!(request.url.host_str(), Some("wxapp.tc.qq.com"));
                assert_eq!(
                    request.headers,
                    vec![("Accept-Encoding".into(), "identity".into())]
                );
                let path = request.url.path().to_string();
                self.hit.lock().unwrap().push(path.clone());
                let (status, bytes) = match path.as_str() {
                    "/missing" => (404, Vec::new()),
                    "/expired" => (410, Vec::new()),
                    "/server-timeout" => (504, Vec::new()),
                    "/busy" => (503, Vec::new()),
                    "/limited" => (429, Vec::new()),
                    "/transport-timeout" => {
                        return Box::pin(async { Err(TransportError::Timeout.into()) })
                    }
                    "/preview" | "/plain" => (200, self.picture.clone()),
                    "/ciphertext" => (200, self.encrypted.clone()),
                    "/bad-digest" => (200, vec![0; self.picture.len()]),
                    "/unsupported" => (200, b"verified non-image".to_vec()),
                    other => panic!("unexpected path {other}"),
                };
                if bytes.len() > request.max_response_bytes {
                    return Box::pin(async { Err(TransportError::ResponseTooLarge.into()) });
                }
                Box::pin(async move {
                    Ok(HttpResponse {
                        status,
                        headers: vec![],
                        body: bytes,
                    })
                })
            }
        }

        let picture = builtin(0).unwrap();
        let key = [6u8; 16];
        let http = Offline {
            picture: picture.to_vec(),
            encrypted: wechat_protocol::crypto::cbc_encrypt(picture, &key).unwrap(),
            hit: Mutex::new(Vec::new()),
        };
        let clock = SystemClock::new();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let make = |length, md5: &str, fields: &str| {
            let xml = format!("<msg><emoji len='{length}' md5='{md5}' {fields}/></msg>");
            crate::fixture_message_kind("peer", "own", &xml, 51, 1, 47)
        };
        let good_hash = digest(picture);
        let with_fallback = make(
            picture.len(),
            &good_hash,
            "cdnurl='https://wxapp.tc.qq.com/missing' externurl='https://wxapp.tc.qq.com/plain'",
        );
        let originals = original_for(&with_fallback, "own", "peer", "51").unwrap();
        let one = picture.len() as u64;
        assert_eq!(originals.reservation(), 2 * one);
        assert_eq!(originals.bounded_reservation(one - 1), 0);
        assert_eq!(originals.bounded_reservation(one + one / 2), one);
        assert_eq!(originals.bounded_reservation(2 * one), 2 * one);
        assert_eq!(
            rt.block_on(originals.download_budgeted(&http, &clock, || true, None, Some(one),)),
            Err(ReadError::Download)
        );
        assert_eq!(std::mem::take(&mut *http.hit.lock().unwrap()), ["/missing"]);
        let trace = ReadTrace::default();
        assert_eq!(
            rt.block_on(originals.download_traced(&http, &clock, || true, Some(&trace)))
                .unwrap(),
            picture
        );
        assert_eq!(*http.hit.lock().unwrap(), ["/missing", "/plain"]);
        let mut copied = [255; TRACE_BYTES];
        trace.copy_into(&mut copied);
        assert_eq!(
            &copied[8..14],
            &[
                1,
                TraceStage::Headers as u8,
                TraceCause::Ok as u8,
                1,
                148,
                1
            ]
        );
        assert_eq!(
            &copied[24..30],
            &[
                1,
                TraceStage::Headers as u8,
                TraceCause::Ok as u8,
                2,
                200,
                0
            ]
        );
        assert!(copied[32..].iter().all(|&byte| byte == 0));
        assert!(original_for(&with_fallback, "other", "peer", "51").is_none());
        assert!(original_for(&with_fallback, "own", "other", "51").is_none());

        let encrypted = make(picture.len(), &good_hash,
            "cdnurl='https://wxapp.tc.qq.com/bad-digest' encrypturl='https://wxapp.tc.qq.com/ciphertext' aeskey='06060606060606060606060606060606'");
        let route = original_for(&encrypted, "own", "peer", "51").unwrap();
        assert_eq!(
            rt.block_on(route.download(&http, &clock, || true)).unwrap(),
            picture
        );
        // The upstream viewer accepts a plaintext response even when its
        // URL came from the encrypturl field. iOS still verifies exact identity.
        for field in [
            "encrypturl='https://wxapp.tc.qq.com/plain'",
            "encrypturl='https://wxapp.tc.qq.com/plain' aeskey='06060606060606060606060606060606'",
        ] {
            let packet = make(picture.len(), &good_hash, field);
            let plan = original_for(&packet, "own", "peer", "51").unwrap();
            assert_eq!(
                rt.block_on(plan.download(&http, &clock, || true)).unwrap(),
                picture
            );
            let wrong = make(picture.len(), &"0".repeat(32), field);
            let plan = original_for(&wrong, "own", "peer", "51").unwrap();
            assert_eq!(
                rt.block_on(plan.download(&http, &clock, || true)),
                Err(ReadError::Integrity)
            );
        }
        for (length, digest, accepted) in [
            (picture.len() - 1, good_hash.clone(), true),
            (picture.len() + 1, good_hash.clone(), true),
            (picture.len() + 1, "0".repeat(32), false),
        ] {
            let packet = make(length, &digest, "cdnurl='https://wxapp.tc.qq.com/plain'");
            let originals = original_for(&packet, "own", "peer", "51").unwrap();
            assert_eq!(
                rt.block_on(originals.download(&http, &clock, || true)),
                Err(ReadError::Integrity)
            );
            assert!(
                thumbnails_for(&packet, "own", "peer", "51").is_none(),
                "no speculative fallback"
            );
            assert!(scoped_thumbnails(&packet, "own", "peer", "52", true).is_none());
            let display = scoped_thumbnails(&packet, "own", "peer", "51", true).unwrap();
            assert_eq!(display.reservation(), HTTP_THUMBNAIL_LIMIT as u64);
            let shown = rt.block_on(display.fallback_preview(
                &http,
                &clock,
                || true,
                None,
                ReadError::NoSource,
                u64::MAX,
            ));
            if accepted {
                let shown = shown.unwrap();
                assert_ne!(shown, picture);
                assert_eq!(
                    wechat_ext_compat::still_image::inspect_still_image(&shown)
                        .unwrap()
                        .frames,
                    1
                );
            } else {
                assert_eq!(shown, Err(ReadError::Integrity));
            }
        }
        let encrypted_url = "https://wxapp.tc.qq.com/ciphertext";
        let info = STANDARD.encode(
            [
                protobuf::bytes(1, good_hash.as_bytes()),
                protobuf::bytes(2, encrypted_url.as_bytes()),
            ]
            .concat(),
        );
        let xml = format!("<msg><appmsg><type>8</type><appattach><emoticonmd5>{good_hash}</emoticonmd5><totallen>{0}</totallen><emojiinfo>{info}</emojiinfo></appattach><emoji md5='{good_hash}' len='{0}' encrypturl='{encrypted_url}' aeskey='06060606060606060606060606060606'/></appmsg></msg>", picture.len());
        let packet = crate::fixture_message_kind("peer", "own", &xml, 51, 1, 49);
        let merged = original_for(&packet, "own", "peer", "51").unwrap();
        assert_eq!(
            merged.0.len(),
            1,
            "same scoped route must not be downloaded twice"
        );
        assert_eq!(
            rt.block_on(merged.download(&http, &clock, || true))
                .unwrap(),
            picture
        );

        let revoked = AtomicBool::new(false);
        assert_eq!(
            rt.block_on(route.download(&http, &clock, || revoked.load(Ordering::Relaxed))),
            Err(ReadError::Cancelled)
        );
        let unsupported = b"verified non-image";
        for (file, length, md5, issue) in [
            (
                "missing",
                picture.len(),
                good_hash.clone(),
                ReadError::Download,
            ),
            (
                "expired",
                picture.len(),
                good_hash.clone(),
                ReadError::Expired,
            ),
            (
                "server-timeout",
                picture.len(),
                good_hash.clone(),
                ReadError::Timeout,
            ),
            (
                "transport-timeout",
                picture.len(),
                good_hash.clone(),
                ReadError::Timeout,
            ),
            ("busy", picture.len(), good_hash.clone(), ReadError::Busy),
            ("limited", picture.len(), good_hash.clone(), ReadError::Busy),
            ("plain", picture.len(), "0".repeat(32), ReadError::Integrity),
            (
                "unsupported",
                unsupported.len(),
                digest(unsupported),
                ReadError::Format,
            ),
        ] {
            let xml = format!("cdnurl='https://wxapp.tc.qq.com/{file}'");
            let raw = make(length, &md5, &xml);
            let route = original_for(&raw, "own", "peer", "51").unwrap();
            assert_eq!(
                rt.block_on(route.download(&http, &clock, || true)),
                Err(issue)
            );
        }

        let thumb_fallback = make(
            picture.len(),
            &good_hash,
            "cdnurl='https://wxapp.tc.qq.com/busy' thumburl='https://wxapp.tc.qq.com/preview'",
        );
        let original = original_for(&thumb_fallback, "own", "peer", "51").unwrap();
        assert_eq!(original.reservation(), 2 * picture.len() as u64);
        assert_eq!(
            rt.block_on(original.download(&http, &clock, || true))
                .unwrap(),
            picture
        );
        let wrong_identity = make(
            picture.len(),
            &"f".repeat(32),
            "thumburl='https://wxapp.tc.qq.com/preview'",
        );
        let candidate = original_for(&wrong_identity, "own", "peer", "51").unwrap();
        assert_eq!(
            rt.block_on(candidate.download(&http, &clock, || true)),
            Err(ReadError::Integrity)
        );
        let shared = crate::fixture_message_kind("peer", "own",
            &format!("<msg><appmsg><type>8</type><thumburl>https://wxapp.tc.qq.com/preview</thumburl><appattach><emoticonmd5>{good_hash}</emoticonmd5><totallen>{}</totallen></appattach></appmsg></msg>", picture.len()),
            51, 1, 49);
        let candidate = original_for(&shared, "own", "peer", "51").unwrap();
        assert_eq!(
            rt.block_on(candidate.download(&http, &clock, || true))
                .unwrap(),
            picture
        );
        let thumb_only = make(
            0,
            "",
            "thumburl='https://wxapp.tc.qq.com/preview' externurl='https://127.0.0.1/internal'",
        );
        assert!(original_for(&thumb_only, "own", "peer", "51").is_none());
        let display = thumbnails_for(&thumb_only, "own", "peer", "51").unwrap();
        assert_eq!(display.reservation(), HTTP_THUMBNAIL_LIMIT as u64);
        let still = rt
            .block_on(display.fallback_preview(
                &http,
                &clock,
                || true,
                None,
                ReadError::NoSource,
                u64::MAX,
            ))
            .unwrap();
        assert!(still.starts_with(b"\x89PNG") || still.starts_with(&[0xff, 0xd8, 0xff]));
        assert_ne!(still, picture);
        assert!(thumbnails_for(&thumb_only, "own", "peer", "52").is_none());
        let encrypted_thumb = make(0, "",
            "thumburl='https://wxapp.tc.qq.com/ciphertext' aeskey='06060606060606060606060606060606'");
        assert!(original_for(&encrypted_thumb, "own", "peer", "51").is_none());
        let display = thumbnails_for(&encrypted_thumb, "own", "peer", "51").unwrap();
        assert_eq!(display.reservation(), HTTP_THUMBNAIL_LIMIT as u64 + 16);
        assert_eq!(
            rt.block_on(display.fallback_preview(
                &http,
                &clock,
                || true,
                None,
                ReadError::NoSource,
                u64::MAX
            ))
            .unwrap(),
            still
        );
        let rejected = make(
            picture.len(),
            &good_hash,
            "cdnurl='https://127.0.0.1/internal' thumburl='https://wxapp.tc.qq.com:444/preview'",
        );
        assert!(
            original_for(&rejected, "own", "peer", "51").is_none()
                && thumbnails_for(&rejected, "own", "peer", "51").is_none()
        );
        let legacy = thumbnails_for(
            &make(0, "", "thumburl='http://wxapp.tc.qq.com/preview'"),
            "own",
            "peer",
            "51",
        )
        .unwrap();
        assert_eq!(legacy.http[0].url(), "https://wxapp.tc.qq.com/preview");
        let legacy = make(0, &good_hash, "cdnurl='http://wxapp.tc.qq.com/original'");
        assert!(original_for(&legacy, "own", "peer", "51").is_none());
        let legacy = thumbnails_for(&legacy, "own", "peer", "51").unwrap();
        assert_eq!(legacy.http[0].url(), "http://wxapp.tc.qq.com/original");
    }

    #[test]
    fn sticker_preview_switches_to_verified_http_then_encrypted_then_tp() {
        use std::sync::Mutex;
        use wechat_protocol::{
            media::PreparedUpload,
            transport::{HttpResponse, SystemClock, TransportFuture},
        };

        struct Replies {
            hits: Mutex<Vec<String>>,
            gif: Vec<u8>,
            encrypted: Vec<u8>,
        }

        impl HttpTransport for Replies {
            fn send<'a>(
                &'a self,
                req: HttpRequest,
            ) -> TransportFuture<'a, anyhow::Result<HttpResponse>> {
                Box::pin(async move {
                    let path = req.url.path();
                    self.hits.lock().unwrap().push(path.into());
                    let bytes = match path {
                        "/verified-alt" => self.gif.clone(),
                        "/plain-mismatch" => vec![0; 16],
                        "/cipher-mismatch" => vec![0; 32],
                        "/cgi-bin/download" => {
                            assert_eq!(req.url.host_str(), Some("wwfile.work.weixin.qq.com"));
                            assert!(req
                                .headers
                                .iter()
                                .any(|(key, _)| key.eq_ignore_ascii_case("authkey")));
                            self.encrypted.clone()
                        }
                        other => panic!("unexpected preview route {other}"),
                    };
                    assert!(bytes.len() <= req.max_response_bytes);
                    Ok(HttpResponse {
                        status: 200,
                        headers: vec![],
                        body: bytes,
                    })
                })
            }
        }

        let gif = builtin(0).unwrap();
        let checksum = digest(gif);
        let encrypted = PreparedUpload::with_material(
            gif,
            MediaQuality::File,
            "fixture.gif",
            "fixture-peer",
            &[0x31; 16],
            "0123456789abcdef0123456789abcdef",
        )
        .unwrap();
        let http = Replies {
            hits: Mutex::new(vec![]),
            gif: gif.to_vec(),
            encrypted: encrypted.encrypted.clone(),
        };
        let clock = SystemClock::new();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let fixture = |xml: &str, ty| crate::fixture_message_kind("peer", "own", xml, 51, 1, ty);
        let make_card = |checksum: &str| {
            format!(
            "<msg><appmsg><type>8</type><thumburl>https://wxapp.tc.qq.com/verified-alt</thumburl><appattach><cdnthumburl>preview-id</cdnthumburl><cdnthumbaeskey>31313131313131313131313131313131</cdnthumbaeskey>{checksum}</appattach></appmsg></msg>"
        )
        };
        let good = fixture(
            &make_card(&format!("<cdnthumbmd5>{checksum}</cdnthumbmd5>")),
            49,
        );
        let plan = thumbnails_for(&good, "own", "peer", "51").unwrap();
        assert!(plan.cdn.is_some());
        assert!(original_for(&good, "own", "peer", "51").is_none());
        let still = rt
            .block_on(plan.fallback_preview(
                &http,
                &clock,
                || true,
                None,
                ReadError::Integrity,
                u64::MAX,
            ))
            .unwrap();
        assert_ne!(still, gif);
        assert_eq!(
            std::mem::take(&mut *http.hits.lock().unwrap()),
            ["/verified-alt"]
        );

        let no_digest = fixture(&make_card(""), 49);
        let plan = thumbnails_for(&no_digest, "own", "peer", "51").unwrap();
        assert_eq!(
            rt.block_on(plan.fallback_preview(
                &http,
                &clock,
                || true,
                None,
                ReadError::Integrity,
                u64::MAX
            )),
            Err(ReadError::Integrity)
        );
        assert!(
            http.hits.lock().unwrap().is_empty(),
            "never use an unsigned alternative after verification failure"
        );
        let invalid_digest = fixture(&make_card("<cdnthumbmd5>invalid</cdnthumbmd5>"), 49);
        assert!(thumbnails_for(&invalid_digest, "own", "peer", "51").is_none());

        let emoji = |sum: &str| {
            format!(
            "<msg><emoji md5='{sum}' thumburl='https://wxapp.tc.qq.com/plain-mismatch' cdnurl='https://wxapp.tc.qq.com/plain-mismatch' encrypturl='https://wxapp.tc.qq.com/cipher-mismatch' aeskey='31313131313131313131313131313131' tpurl='https://wwfile.work.weixin.qq.com/cgi-bin/download?f=fixture' tpauthkey='3044020100043d'/></msg>"
        )
        };
        let packet = fixture(&emoji(&checksum), 47);
        let row = wire::decode_add_message(&packet, "own").unwrap();
        let (projected, supported) = project(&row, "own");
        assert!(
            supported
                && projected["hasThumbnail"] == true
                && projected["protectedPacket"].is_null()
        );
        assert!(original_for(&packet, "own", "peer", "51").is_none());
        assert!(thumbnails_for(&packet, "own", "other", "51").is_none());
        let plan = thumbnails_for(&packet, "own", "peer", "51").unwrap();
        let cost = HTTP_THUMBNAIL_LIMIT as u64 + 16;
        assert_eq!(plan.reservation(), 3 * cost);
        assert_eq!(plan.bounded_reservation(cost - 1), 0);
        assert_eq!(plan.bounded_reservation(2 * cost + 123), 2 * cost);
        assert_eq!(
            rt.block_on(plan.fallback_preview(
                &http,
                &clock,
                || true,
                None,
                ReadError::Integrity,
                2 * cost
            )),
            Err(ReadError::Integrity)
        );
        assert_eq!(
            std::mem::take(&mut *http.hits.lock().unwrap()),
            ["/plain-mismatch", "/cipher-mismatch"],
            "do not attempt the enterprise fallback if the preview budget is exhausted"
        );
        let preview = rt.block_on(plan.fallback_preview(
            &http,
            &clock,
            || true,
            None,
            ReadError::Integrity,
            u64::MAX,
        ));
        assert_eq!(preview.unwrap(), still);
        assert_eq!(
            std::mem::take(&mut *http.hits.lock().unwrap()),
            ["/plain-mismatch", "/cipher-mismatch", "/cgi-bin/download"]
        );
        let wrong = fixture(&emoji(&"0".repeat(32)), 47);
        let plan = thumbnails_for(&wrong, "own", "peer", "51").unwrap();
        assert_eq!(
            rt.block_on(plan.fallback_preview(
                &http,
                &clock,
                || true,
                None,
                ReadError::Integrity,
                u64::MAX
            )),
            Err(ReadError::Integrity)
        );
    }

    #[test]
    fn sticker_shared_emoji_uses_only_unambiguous_matching_evidence() {
        let digest = "0123456789abcdef0123456789abcdef";
        let emoji =
            format!("<emoji md5='{digest}' len='64' externurl='https://wxapp.tc.qq.com/share'/>");
        let app = |fields: &str| format!("<appmsg><type>8</type>{fields}</appmsg>");
        let packet = |xml: &str| crate::fixture_message_kind("peer", "own", xml, 82, 1, 49);
        let usable = [
            format!("<msg>{}{emoji}</msg>", app("")),
            format!("<msg>{}</msg>", app(&emoji)),
            format!("<msg>{}</msg>", app(&format!("<appattach><totallen>64</totallen><emoticonmd5>{digest}</emoticonmd5></appattach><emoji externurl='https://wxapp.tc.qq.com/share'/>"))),
        ];
        for xml in usable {
            let packet = packet(&xml);
            let original = original_for(&packet, "own", "peer", "82").unwrap();
            assert_eq!(original.identity(), digest);
            assert_eq!(original.expected_length(), 64);
            let row = wire::decode_add_message(&packet, "own").unwrap();
            assert!(project_shared(&row, "own").unwrap().1);
            assert!(original_for(&packet, "own", "wrong-thread", "82").is_none());
        }
        let ambiguous = [
            format!("<msg>{emoji}{emoji}{}</msg>", app(&emoji)),
            format!("<msg>{}</msg>", app(&format!("<recorditem>{emoji}</recorditem>"))),
            format!("<msg>{emoji}{}</msg>", app("<appattach><totallen>63</totallen></appattach>")),
            format!("<msg>{emoji}{}</msg>", app("<appattach><emoticonmd5>ffffffffffffffffffffffffffffffff</emoticonmd5></appattach>")),
            format!("<msg>{emoji}{}</msg>", app("<appattach><emoticonmd5>bad</emoticonmd5></appattach>")),
            format!("<msg><appmsg><type>5</type>{emoji}</appmsg></msg>"),
        ];
        for xml in ambiguous {
            assert!(original_for(&packet(&xml), "own", "peer", "82").is_none());
        }

        let empty_length = format!("<msg>{}</msg>", app(&emoji.replace("len='64'", "len=''")));
        assert!(original_for(&packet(&empty_length), "own", "peer", "82").is_none());
        assert!(thumbnails_for(&packet(&empty_length), "own", "peer", "82").is_some());
        let unknown = emoji.replace("len='64'", "len='0'");
        let xml = format!("<msg>{}</msg>", app(&unknown));
        let raw = packet(&xml);
        assert!(original_for(&raw, "own", "peer", "82").is_none());
        let thumb = thumbnails_for(&raw, "own", "peer", "82").unwrap();
        assert_eq!(thumb.reservation(), HTTP_THUMBNAIL_LIMIT as u64);
        let rejected = xml.replace("wxapp.tc.qq.com", "example.invalid");
        let rejected_raw = packet(&rejected);
        let row = wire::decode_add_message(&rejected_raw, "own").unwrap();
        let (shown, ok) = project_shared(&row, "own").unwrap();
        assert!(!ok && shown["hasBlockedAddress"] == true && shown["protectedPacket"].is_null());
        assert!(thumbnails_for(&rejected_raw, "own", "peer", "82").is_none());
        assert!(!shown.to_string().contains("example.invalid"));
        assert_eq!(
            transport_error(&crate::native_transport::EndpointError::NotApproved.into()),
            ReadError::AddressNotApproved
        );
        assert_eq!(
            ReadError::AddressNotApproved.combine(ReadError::Integrity),
            ReadError::Integrity
        );
    }

    #[test]
    fn source_is_scoped_and_arbitrary_hosts_are_never_accepted() {
        let msg = |url| {
            crate::fixture_message_kind("peer","own",
          &format!("<msg><emoji len='32' md5='0123456789abcdef0123456789abcdef' cdnurl='{url}'/></msg>"), 12, 1, 47)
        };
        let raw = msg("https://wxapp.tc.qq.com/signed");
        assert!(descriptor_for(&raw, "own", "peer", "12").is_some());
        assert!(descriptor_for(&raw, "other", "peer", "12").is_none());
        assert!(descriptor_for(&raw, "own", "wrong", "12").is_none());
        assert!(descriptor_for(&raw, "own", "peer", "13").is_none());
        let denied = msg("https://localhost/signed");
        assert!(descriptor_for(&denied, "own", "peer", "12").is_none());
        let (card, supported) = project(&wire::decode_add_message(&denied, "own").unwrap(), "own");
        assert!(!supported);
        assert!(card["protectedPacket"].is_null());
    }
}
