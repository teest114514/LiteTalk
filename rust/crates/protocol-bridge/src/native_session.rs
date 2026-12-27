//! Single-owner native session adapter. Connecting anything requires an
//! explicitly supplied authorized transport. The app ships no live endpoint
//! configuration. Credential bytes are never returned through the app bridge.

use crate::guarded_client::NativeClientGuardedExt;
use crate::{
    attachments, call_notifications, directory,
    native_transport::{bind_cdn, ApprovedTcp, BoundCdn, CdnFence, EndpointError},
    pictures, project_batch_with_calls, stickers,
    text_send::{
        classify_quote, classify_send, mention_source, MusicCardFields, PersistedText,
        QuoteOriginal, ShareFields, TextOutcome,
    },
    videos, voices, MAX_CURSOR,
};
use std::{
    collections::HashSet,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc,
    },
};
use wechat_ext_compat::contact_ops::{LanLoginPeer, LoginCompletionStage};
use wechat_ext_rpc::ExtensionRpcSession;
use wechat_protocol::{
    is_session_rejected, login_lan_error_reason,
    transport::{ProtocolTransport, TransportError},
    wire, AccountPersistence, AccountState, DeviceProfile, LoginAttempt, LoginStatus,
    MessageRecall, NativeClient, NativeOptions, NativeRequestNotSubmitted, Service,
    ServiceRejected,
};

pub(crate) struct PreparedMiniProgramLaunch {
    pub(crate) rpc: Arc<ExtensionRpcSession>,
    pub(crate) account: String,
    pub(crate) lease: wechat_protocol::AccountLease,
    pub(crate) disk_cache: Option<wechat_ext_miniprogram::MiniProgramDiskCache>,
    pub(crate) sessions: Arc<
        tokio::sync::Mutex<
            std::collections::HashMap<String, wechat_ext_miniprogram::MiniProgramSession>,
        >,
    >,
    pub(crate) launch: wechat_ext_miniprogram::MiniProgramLaunchContext,
}

pub(crate) fn encode_image_send_with_group(
    state: &AccountState,
    destination: &str,
    client_id: &str,
    upload: &wechat_protocol::media::UploadedImage,
    ext_common_info_xml: Option<&str>,
) -> anyhow::Result<Vec<u8>> {
    let mut req =
        wechat_protocol::media_send::image_send_request(state, destination, client_id, upload)?;
    if let Some(ext_xml) = ext_common_info_xml.filter(|s| !s.is_empty()) {
        // UploadMsgImgRequest field 56 (0x38, string) verified in WeChat 4.2.1
        let tail = wechat_protocol::protobuf::message(&[wechat_protocol::protobuf::bytes(
            56,
            ext_xml.as_bytes(),
        )])?;
        req.extend_from_slice(&tail);
    }
    Ok(req)
}

pub(crate) fn encode_video_send_with_group(
    state: &AccountState,
    destination: &str,
    client_id: &str,
    upload: &wechat_protocol::media::UploadedVideo,
    seconds: u32,
    ext_common_info_xml: Option<&str>,
) -> anyhow::Result<Vec<u8>> {
    let mut req = wechat_protocol::media_send::video_send_request(
        state,
        destination,
        client_id,
        upload,
        seconds,
    )?;
    if let Some(ext_xml) = ext_common_info_xml.filter(|s| !s.is_empty()) {
        // UploadVideoRequest field 58 (0x3a, string) verified in WeChat 4.2.1
        let tail = wechat_protocol::protobuf::message(&[wechat_protocol::protobuf::bytes(
            58,
            ext_xml.as_bytes(),
        )])?;
        req.extend_from_slice(&tail);
    }
    Ok(req)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SessionError {
    InvalidConfiguration,
    Terminal,
    PairingExpired,
    LoginPollFailed,
    NotApproved,
    AccountMismatch,
    TransportUnavailable,
    ServiceRequiresApproval,
    SavedDeviceTrustRejected,
    UnsupportedConfirmation,
    LanConfirmationFailed,
    InvalidPage,
    SyncPage(&'static str),
    MediaUnavailable,
    MediaExpired,
    MediaIntegrity,
    MediaFormat,
    MediaTimeout,
    MediaBusy,
    MediaNoSource,
    MediaLimit,
    MediaStorage,
    StickerLibraryRejected(i32),
    Rejected,
}

/// Static labels for the login orchestration only; no account state or host
/// names are exposed to callers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ConnectionStep {
    RestoreState,
    RestoreRoute(Option<crate::native_transport::PhoneRegionBlock>),
    RestoreHeartbeat,
    RestoreRenew,
    DeviceState,
    DeviceRoute(Option<crate::native_transport::PhoneRegionBlock>),
    DeviceRequest,
}

impl ConnectionStep {
    fn classify_route(error: anyhow::Error, device: bool) -> (SessionError, Self) {
        let block = error
            .downcast_ref::<crate::native_transport::PhoneRegionBlock>()
            .copied();
        let step = if device {
            Self::DeviceRoute(block)
        } else {
            Self::RestoreRoute(block)
        };
        (classify(error), step)
    }

    pub(crate) fn diagnostic(self, failure: SessionError) -> String {
        let step = match self {
            Self::RestoreState => "RESTORE-STATE",
            Self::RestoreRoute(Some(block)) => {
                return format!("AUTH-RESTORE-ROUTE-{}", block.diagnostic())
            }
            Self::RestoreRoute(None) => "RESTORE-ROUTE",
            Self::RestoreHeartbeat => "RESTORE-HEARTBEAT",
            Self::RestoreRenew => "RESTORE-RENEW",
            Self::DeviceState => "DEVICE-STATE",
            Self::DeviceRoute(Some(block)) => {
                return format!("AUTH-DEVICE-ROUTE-{}", block.diagnostic())
            }
            Self::DeviceRoute(None) => "DEVICE-ROUTE",
            Self::DeviceRequest => "DEVICE-REQUEST",
        };
        let reason = match failure {
            SessionError::TransportUnavailable => "NETWORK",
            SessionError::ServiceRequiresApproval => "APPROVAL",
            SessionError::SavedDeviceTrustRejected => return "AUTH-DEVICE-TRUST-REJECTED".into(),
            SessionError::AccountMismatch => "IDENTITY",
            SessionError::Terminal => "CANCELLED",
            _ => "REPLY",
        };
        format!("AUTH-{step}-{reason}")
    }
}

fn is_transient_transport_error(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| {
        if let Some(transport) = cause.downcast_ref::<TransportError>() {
            return matches!(
                transport,
                TransportError::Disconnected
                    | TransportError::Interrupted
                    | TransportError::Timeout
            );
        }
        if let Some(io) = cause.downcast_ref::<std::io::Error>() {
            return matches!(
                io.kind(),
                std::io::ErrorKind::TimedOut
                    | std::io::ErrorKind::WouldBlock
                    | std::io::ErrorKind::ConnectionReset
                    | std::io::ErrorKind::ConnectionAborted
                    | std::io::ErrorKind::ConnectionRefused
                    | std::io::ErrorKind::UnexpectedEof
                    | std::io::ErrorKind::BrokenPipe
                    | std::io::ErrorKind::NotConnected
            );
        }
        let message = cause.to_string();
        matches!(
            message.as_str(),
            "MMTLS deadline exceeded"
                | "MMTLS connection closed"
                | "Server returned MMTLS alert"
                | "Empty transport stream read"
                | "Unexpected MMTLS header"
                | "Invalid shortlink header"
                | "Invalid shortlink sequence"
                | "Shortlink Finished failed"
        ) || message
            .strip_prefix("Native shortlink HTTP status ")
            .and_then(|s| s.parse::<u16>().ok())
            .is_some_and(|status| matches!(status, 408 | 429 | 500 | 502 | 503 | 504))
    })
}

// The upstream predicate is scoped to polling an already-issued challenge.
fn classify_login_poll(error: anyhow::Error) -> SessionError {
    if login_lan_error_reason(&error).is_none()
        && ServiceRejected::find(&error).is_none()
        && wechat_ext_rpc::ExtensionServiceRejected::find(&error).is_none()
        && !wechat_ext_rpc::is_session_rejected_any(&error)
        && wechat_protocol::is_retryable_login_poll_error(&error)
    {
        return SessionError::TransportUnavailable;
    }
    match classify(error) {
        // Only the protocol poll predicate permits a retry, not a generic
        // transport-looking message on an unrelated terminal failure.
        SessionError::TransportUnavailable | SessionError::Rejected => SessionError::LoginPollFailed,
        other => other,
    }
}

pub(crate) fn classify(error: anyhow::Error) -> SessionError {
    classify_error(&error)
}

fn classify_error(error: &anyhow::Error) -> SessionError {
    if let Some(reason) = login_lan_error_reason(error) {
        return if reason == "unsupported_transport" {
            SessionError::UnsupportedConfirmation
        } else {
            SessionError::LanConfirmationFailed
        };
    }
    if wechat_ext_rpc::is_session_rejected_any(error) {
        return SessionError::ServiceRequiresApproval;
    }
    if is_transient_transport_error(error) {
        return SessionError::TransportUnavailable;
    }
    SessionError::Rejected
}

fn qr_begin_diagnostic(error: &anyhow::Error, failure: SessionError) -> String {
    if let Some(rejected) = ServiceRejected::find(error) {
        return format!("AUTH-QR-WX-{}", rejected.code);
    }
    for cause in error.chain() {
        let message = cause.to_string();
        if let Some(status) = message
            .strip_prefix("Native shortlink HTTP status ")
            .and_then(|s| s.parse::<u16>().ok())
        {
            return format!("AUTH-QR-HTTP-{status}");
        }
        if cause
            .downcast_ref::<crate::native_transport::EndpointError>()
            .is_some()
        {
            return "AUTH-QR-ROUTE".into();
        }
    }
    match failure {
        SessionError::TransportUnavailable => "AUTH-QR-NETWORK".into(),
        SessionError::Terminal => "AUTH-QR-CANCELLED".into(),
        _ => "AUTH-QR-REPLY".into(),
    }
}

fn payment_rpc_error_detail(error: &anyhow::Error) -> String {
    if let Some(rejected) = ServiceRejected::find(error) {
        return format!("service_code_{}", rejected.code);
    }
    if error
        .chain()
        .any(|cause| cause.to_string().contains("Unsupported native route"))
    {
        return "unsupported_route".into();
    }
    if let Some(transport) = error.downcast_ref::<TransportError>() {
        return match transport {
            TransportError::Timeout => "transport_timeout".into(),
            TransportError::Disconnected | TransportError::Interrupted => {
                "transport_unavailable".into()
            }
            _ => "transport_error".into(),
        };
    }
    let summary = error
        .to_string()
        .lines()
        .next()
        .unwrap_or("rpc_failed")
        .trim()
        .to_owned();
    if summary.is_empty() {
        "rpc_failed".into()
    } else {
        summary.chars().take(120).collect()
    }
}

fn classify_sticker_library(error: anyhow::Error) -> SessionError {
    if let Some(rejected) = ServiceRejected::find(&error) {
        if rejected.code != 0 {
            return SessionError::StickerLibraryRejected(rejected.code);
        }
    }
    match classify(error) {
        SessionError::Rejected => SessionError::MediaUnavailable,
        other => other,
    }
}

// Translate only known, fixed local classifications; never send server error
// bodies, hosts or media locators across the UI boundary.
fn classify_media_error(error: anyhow::Error) -> SessionError {
    if is_session_rejected(&error) {
        return SessionError::ServiceRequiresApproval;
    }
    if error.is::<EndpointError>() {
        return SessionError::NotApproved;
    }
    if error.is::<wechat_protocol::media::VideoRepresentationMismatch>() {
        return SessionError::MediaIntegrity;
    }
    if let Some(error) = error.downcast_ref::<TransportError>() {
        return match error {
            TransportError::Timeout => SessionError::MediaTimeout,
            TransportError::Disconnected | TransportError::Interrupted => {
                SessionError::TransportUnavailable
            }
            TransportError::ResponseTooLarge => SessionError::MediaLimit,
            TransportError::DestinationNotAllowed => SessionError::NotApproved,
            _ => SessionError::MediaUnavailable,
        };
    }
    for cause in error.chain() {
        if cause
            .downcast_ref::<std::io::Error>()
            .is_some_and(|error| error.kind() == std::io::ErrorKind::StorageFull)
        {
            return SessionError::MediaStorage;
        }
        let label = cause.to_string();
        match label.as_str() {
            "media_expired" => return SessionError::MediaExpired,
            "media_integrity_failed"
            | "Attachment integrity check failed"
            | "Advertised media size mismatch"
            | "Advertised media checksum mismatch"
            | "CDN source checksum mismatch"
            | "CDN video response checksum mismatch"
            | "CDN video response size mismatch"
            | "Unverified JPEG derivative"
            | "CDN representation changed during transfer"
            | "Invalid JPEG derivative digest"
            | "CDN JPEG digest changed during transfer"
            | "Invalid JPEG derivative size"
            | "TP media checksum mismatch"
            | "TP media size mismatch" => return SessionError::MediaIntegrity,
            _ => {}
        }
        if let Some(code) = label
            .strip_prefix("CDN HTTP status ")
            .and_then(|v| v.parse::<u16>().ok())
        {
            return match code {
                408 => SessionError::MediaTimeout,
                429 | 503 => SessionError::MediaBusy,
                404 => SessionError::MediaNoSource,
                410 => SessionError::MediaExpired,
                500..=599 => SessionError::TransportUnavailable,
                _ => SessionError::MediaUnavailable,
            };
        }
    }
    SessionError::MediaUnavailable
}

fn classify_saved_device_start(error: anyhow::Error) -> SessionError {
    if is_session_rejected(&error)
        || ServiceRejected::find(&error)
            == Some(&ServiceRejected::new(Service::SavedDeviceLogin, -2017))
    {
        SessionError::SavedDeviceTrustRejected
    } else {
        classify(error)
    }
}

// Same authorization boundary as wechat-core: ordinary cookie rotation
// is not proof of renewal and cannot reopen an already rejected service.
fn verify_renewal(before: &AccountState, after: &AccountState) -> Result<(), SessionError> {
    if !crate::session_vault::same_device(before, after) {
        return Err(SessionError::AccountMismatch);
    }
    if before.session_key == after.session_key
        && before.request_key == after.request_key
        && before.response_key == after.response_key
        && before.auto_auth_key == after.auto_auth_key
        && before.long_host == after.long_host
        && before.short_host == after.short_host
    {
        return Err(SessionError::ServiceRequiresApproval);
    }
    Ok(())
}

/// Publish a restored session only after this preflight has finished.
async fn prepare_restored_connection(
    cursor: &[u8],
    call_policy_missing: bool,
    step: &std::cell::Cell<ConnectionStep>,
    mut heartbeat: impl AsyncFnMut(&[u8]) -> Result<(), SessionError>,
    renew: impl AsyncFnOnce() -> Result<(), SessionError>,
) -> Result<(), (SessionError, ConnectionStep)> {
    let verified = match heartbeat(cursor).await {
        Ok(()) if !call_policy_missing => return Ok(()),
        // The iOS vault omits raw auth policy needed for the first call.
        Ok(()) => true,
        Err(SessionError::ServiceRequiresApproval) => false,
        Err(error) => return Err((error, ConnectionStep::RestoreHeartbeat)),
    };
    step.set(ConnectionStep::RestoreRenew);
    match renew().await {
        Ok(()) => Ok(()),
        Err(error) if verified && !matches!(
            error,
            SessionError::Terminal | SessionError::AccountMismatch | SessionError::PairingExpired
        ) => {
            // If policy refresh lost its reply, recheck the previously valid
            // connection before publishing a chat-only session.
            step.set(ConnectionStep::RestoreHeartbeat);
            heartbeat(cursor).await.map_err(|error| {
                let step = if error == SessionError::ServiceRequiresApproval {
                    ConnectionStep::RestoreRenew
                } else {
                    ConnectionStep::RestoreHeartbeat
                };
                (error, step)
            })
        }
        Err(error) => Err((error, ConnectionStep::RestoreRenew)),
    }
}

fn valid_account(account: &str) -> bool {
    !account.is_empty()
        && account.len() <= 256
        && account == account.trim()
        && !account.chars().any(char::is_control)
}

/// Constructible only with an explicit device configuration and a caller-owned
/// authorized transport. Creating a connector performs no I/O.
pub struct NativeConnector {
    // A Ready connector survives resume retries and automatic fallbacks.
    login_deadline: Option<PairingDeadline>,
    fallback_uin: Option<u32>,
    options: NativeOptions,
    transport: ProtocolTransport,
    approved_tcp: Option<ApprovedTcp>,
    device: DeviceProfile,
    expected_account: String,
}

impl NativeConnector {
    pub fn new(
        options: NativeOptions,
        transport: ProtocolTransport,
        device: DeviceProfile,
        expected_account: String,
    ) -> Result<Self, SessionError> {
        if !valid_account(&expected_account)
            || device.validate().is_err()
            || NativeClient::with_transport(options.clone(), transport.clone()).is_err()
        {
            return Err(SessionError::InvalidConfiguration);
        }
        Ok(Self {
            options,
            transport,
            approved_tcp: None,
            login_deadline: None,
            fallback_uin: None,
            device,
            expected_account,
        })
    }

    /// Use the TCP adapter only if both upstream bootstrap destinations are
    /// explicitly covered. Any subsequent service endpoint must also be
    /// approved by the same policy at connection time.
    pub fn with_approved_tcp(
        options: NativeOptions,
        endpoints: ApprovedTcp,
        device: DeviceProfile,
        expected_account: String,
    ) -> Result<Self, SessionError> {
        const NATIVE_PORT: u16 = 80;
        if !endpoints.permits(&options.short_host, NATIVE_PORT)
            || !endpoints.permits(&options.long_host, NATIVE_PORT)
        {
            return Err(SessionError::InvalidConfiguration);
        }
        let mut connector = Self::new(
            options,
            endpoints.clone().protocol(),
            device,
            expected_account,
        )?;
        connector.approved_tcp = Some(endpoints);
        Ok(connector)
    }

    fn login_deadline(&mut self) -> PairingDeadline {
        *self.login_deadline.get_or_insert_with(PairingDeadline::start)
    }

    /// Account for preparation and sleep on the phone. The caller can only
    /// shorten the native budget, never restart it by omitting or raising it.
    pub(crate) fn limit_login(&mut self, seconds: u16, remaining_ms: Option<u32>) -> Result<(), SessionError> {
        if !(10..=900).contains(&seconds) {
            return Err(SessionError::InvalidConfiguration);
        }
        let deadline = self.login_deadline.get_or_insert_with(|| PairingDeadline::after(seconds));
        if let Some(ms) = remaining_ms {
            let limit = std::time::Instant::now() + std::time::Duration::from_millis(ms.into());
            deadline.0 = deadline.0.min(limit);
        }
        deadline.check()
    }

    /// Make one request for a private user-approved QR challenge. This
    /// initial request is never retried on failure.
    pub async fn request_pairing(self, label: &str) -> Result<NativePairing, SessionError> {
        self.request_pairing_diagnosed(label, None)
            .await
            .map_err(|(error, _)| error)
    }

    pub(crate) async fn request_pairing_diagnosed(
        mut self,
        label: &str,
        previous: Option<AccountState>,
    ) -> Result<NativePairing, (SessionError, String)> {
        let deadline = self.login_deadline();
        deadline
            .run(self.begin_qr(label, previous, deadline))
            .await
            .map_err(|error| (error, "AUTH-QR-EXPIRED".to_string()))?
    }

    async fn begin_qr(
        self,
        label: &str,
        previous: Option<AccountState>,
        deadline: PairingDeadline,
    ) -> Result<NativePairing, (SessionError, String)> {
        let (options, key_info) = self
            .qr_context(previous.as_ref())
            .await
            .map_err(|error| (error, "AUTH-QR-IDENTITY".to_string()))?;
        let client = NativeClient::with_transport(options.clone(), self.transport.clone())
            .map_err(|_| {
                (
                    SessionError::InvalidConfiguration,
                    "AUTH-QR-CONFIG".to_string(),
                )
            })?;
        deadline.check().map_err(|error| (error, "AUTH-QR-EXPIRED".to_string()))?;
        let attempt = client
            .start_profile_qr_login_async(self.device, label, key_info)
            .await
            .map_err(|error| {
                let failure = classify_error(&error);
                let diagnostic = qr_begin_diagnostic(&error, failure);
                (failure, diagnostic)
            })?;
        Ok(NativePairing {
            deadline,
            client,
            options,
            transport: self.transport,
            expected_account: self.expected_account,
            attempt: Some(attempt),
            saved_device: previous,
            fallback_uin: self.fallback_uin,
            lan_peer: None,
            renewal: PairingRenewal::default(),
        })
    }

    // Only the installation's validated vault state may supply QR context.
    // A fresh QR still uses the upstream empty-key path.
    async fn qr_context<'a>(
        &self,
        previous: Option<&'a AccountState>,
    ) -> Result<(NativeOptions, &'a [u8]), SessionError> {
        let mut options = self.options.clone();
        let Some(state) = previous else {
            return Ok((options, &[]));
        };
        if !self.matches_saved_device(state) {
            return Err(SessionError::AccountMismatch);
        }
        // Choose the pair before issuing the one QR request. A missing route
        // keeps both bootstrap hosts, never a mix or a second login attempt.
        if let Some(tcp) = &self.approved_tcp {
            let (long, short) = (&state.long_host, &state.short_host);
            if wechat_protocol::mmtls::validate_host(long).is_ok()
                && wechat_protocol::mmtls::validate_host(short).is_ok()
                && tcp.prepare_authenticated_region(long, short).await.is_ok()
                && tcp.permits(long, 80)
                && tcp.permits(short, 80)
            {
                options.long_host.clone_from(long);
                options.short_host.clone_from(short);
            } else if !tcp.permits(&options.long_host, 80) || !tcp.permits(&options.short_host, 80) {
                return Err(SessionError::Terminal);
            }
        }
        Ok((options, &state.key_info))
    }

    fn matches_saved_device(&self, accepted: &AccountState) -> bool {
        accepted.own_username == self.expected_account
            && accepted.device.device_id == self.device.device_id
            && accepted.device.device_type == self.device.device_type
            && accepted.device.client_version == self.device.client_version
    }

    /// Never carry a rejected cookie, key_info or renewal key into the QR
    /// request. The same owner can retain only identity and approved routing.
    pub(crate) fn retain_qr_route(&mut self, state: &AccountState) -> Result<(), SessionError> {
        if !self.matches_saved_device(state) {
            return Err(SessionError::AccountMismatch);
        }
        self.fallback_uin = Some(state.uin);
        if let Some(tcp) = &self.approved_tcp {
            if wechat_protocol::mmtls::validate_host(&state.long_host).is_ok()
                && wechat_protocol::mmtls::validate_host(&state.short_host).is_ok()
                && tcp.permits(&state.long_host, 80)
                && tcp.permits(&state.short_host, 80)
            {
                self.options.long_host.clone_from(&state.long_host);
                self.options.short_host.clone_from(&state.short_host);
            }
        }
        Ok(())
    }

    pub(crate) async fn request_saved_device(
        &mut self,
        accepted: &AccountState,
        label: &str,
        allowed: Arc<AtomicBool>,
    ) -> Result<NativePairing, (SessionError, ConnectionStep)> {
        let deadline = self.login_deadline();
        deadline
            .run(self.begin_saved_device(accepted, label, allowed, deadline))
            .await
            .map_err(|error| (error, ConnectionStep::DeviceRequest))?
    }

    async fn begin_saved_device(
        &self,
        accepted: &AccountState,
        label: &str,
        allowed: Arc<AtomicBool>,
        deadline: PairingDeadline,
    ) -> Result<NativePairing, (SessionError, ConnectionStep)> {
        if !self.matches_saved_device(accepted) {
            return Err((SessionError::AccountMismatch, ConnectionStep::DeviceState));
        }
        if !allowed.load(Ordering::Acquire) {
            return Err((SessionError::Terminal, ConnectionStep::DeviceState));
        }
        if let Some(tcp) = &self.approved_tcp {
            tcp.prepare_authenticated_region(&accepted.long_host, &accepted.short_host)
                .await
                .map_err(|error| ConnectionStep::classify_route(error, true))?;
        }
        if !allowed.load(Ordering::Acquire) {
            return Err((SessionError::Terminal, ConnectionStep::DeviceState));
        }
        let client = NativeClient::with_transport(self.options.clone(), self.transport.clone())
            .map_err(|_| {
                (
                    SessionError::InvalidConfiguration,
                    ConnectionStep::DeviceState,
                )
            })?;
        deadline.check().map_err(|e| (e, ConnectionStep::DeviceRequest))?;
        // A vault record is an AccountState, not a second desktop profile.
        // Never repeat a rejected request using the same credentials.
        let attempt = client
            .start_saved_device_login_async(accepted, label)
            .await
            .map_err(|error| {
                if let Some(block) = error
                    .downcast_ref::<crate::native_transport::PhoneRegionBlock>()
                    .copied()
                {
                    (classify(error), ConnectionStep::DeviceRoute(Some(block)))
                } else {
                    (classify_saved_device_start(error), ConnectionStep::DeviceRequest)
                }
            })?;
        if !attempt.qr_png.is_empty() {
            return Err((SessionError::Rejected, ConnectionStep::DeviceRequest));
        }
        Ok(NativePairing {
            deadline,
            client,
            options: self.options.clone(),
            transport: self.transport.clone(),
            expected_account: self.expected_account.clone(),
            attempt: Some(attempt),
            saved_device: Some(accepted.clone()),
            fallback_uin: None,
            lan_peer: None,
            renewal: PairingRenewal::default(),
        })
    }

    pub(crate) async fn resume(
        &mut self,
        accepted: AccountState,
        label: &str,
        persistence: Arc<dyn AccountPersistence>,
        allowed: Arc<AtomicBool>,
        cursor: &[u8],
        phone_direct: bool,
    ) -> Result<(NativeSession, bool), (SessionError, ConnectionStep)> {
        if cursor.len() > MAX_CURSOR || (!cursor.is_empty() && wire::decode_cursor(cursor).is_err()) {
            return Err((SessionError::InvalidPage, ConnectionStep::RestoreState));
        }
        if !self.matches_saved_device(&accepted) {
            return Err((SessionError::AccountMismatch, ConnectionStep::RestoreState));
        }
        if !allowed.load(Ordering::Acquire) {
            return Err((SessionError::Terminal, ConnectionStep::RestoreState));
        }
        let deadline = self.login_deadline();
        // These names came from the Keychain record for this exact account
        // and device, not from editable profile fields or an HTTP redirect.
        if let Some(tcp) = &self.approved_tcp {
            deadline
                .run(tcp.prepare_authenticated_region(&accepted.long_host, &accepted.short_host))
                .await
                .map_err(|e| (e, ConnectionStep::RestoreState))?
                .map_err(|error| ConnectionStep::classify_route(error, false))?;
        }
        deadline.check().map_err(|e| (e, ConnectionStep::RestoreState))?;
        if !allowed.load(Ordering::Acquire) {
            return Err((SessionError::Terminal, ConnectionStep::RestoreState));
        }
        let call_policy_missing = phone_direct
            && crate::call_voice::phone_call_policy_missing(&accepted.auth_snapshot);
        let session = NativeSession::bind_with_persistence(
            accepted,
            self.options.clone(),
            self.transport.clone(),
            &self.expected_account,
            Some(persistence),
        )
        .map_err(|error| (error, ConnectionStep::RestoreState))?;
        let step = std::cell::Cell::new(ConnectionStep::RestoreHeartbeat);
        let renewed_during_restore = std::cell::Cell::new(false);
        // Transport still enforces each request's own timeout.
        let checked = tokio::time::timeout_at(
            deadline.0.into(),
            prepare_restored_connection(
                cursor,
                call_policy_missing,
                &step,
                async |cursor| {
                    session
                        .inbox_heartbeat(cursor, allowed.clone(), allowed.clone())
                        .await
                        .map(|_| ())
                },
                async || {
                    let permit = allowed.clone();
                    let previous = session.client.export_account_state().map_err(classify)?;
                    session
                        .client
                        .renew_session_guarded(label, move || {
                            anyhow::ensure!(
                                permit.load(Ordering::Acquire) && deadline.check().is_ok(),
                                "Account restore cancelled"
                            );
                            Ok(())
                        })
                        .await
                        .map_err(classify)?;
                    let renewed = session.client.export_account_state().map_err(classify)?;
                    verify_renewal(&previous, &renewed)?;
                    renewed_during_restore.set(true);
                    Ok(())
                },
            ),
        )
        .await;
        let result = match checked {
            _ if deadline.check().is_err() => Err((SessionError::PairingExpired, step.get())),
            Ok(Ok(())) if allowed.load(Ordering::Acquire) => session
                .ensure_identity()
                .map_err(|error| (error, ConnectionStep::RestoreState)),
            Ok(Ok(())) => Err((SessionError::Terminal, ConnectionStep::RestoreState)),
            Ok(Err(error)) => Err(error),
            Err(_) => Err((SessionError::TransportUnavailable, step.get())),
        };
        if let Err(error) = result {
            let _ = session.shutdown().await;
            return Err(error);
        }
        Ok((session, renewed_during_restore.get()))
    }
}

/// A single monotonic budget from restore through approval, including fallbacks.
#[derive(Clone, Copy)]
struct PairingDeadline(std::time::Instant);

impl PairingDeadline {
    fn start() -> Self {
        Self::after(300)
    }

    fn after(seconds: u16) -> Self {
        Self(std::time::Instant::now() + std::time::Duration::from_secs(seconds.into()))
    }

    fn check(self) -> Result<(), SessionError> {
        if std::time::Instant::now() >= self.0 {
            return Err(SessionError::PairingExpired);
        }
        Ok(())
    }

    async fn run<F: std::future::Future>(self, work: F) -> Result<F::Output, SessionError> {
        self.check()?;
        let reply = tokio::time::timeout_at(self.0.into(), work)
            .await
            .map_err(|_| SessionError::PairingExpired)?;
        // A ready future may win the timer race even after a slow final poll.
        self.check()?;
        Ok(reply)
    }
}

pub struct NativePairing {
    deadline: PairingDeadline,
    client: NativeClient,
    options: NativeOptions,
    transport: ProtocolTransport,
    expected_account: String,
    attempt: Option<LoginAttempt>,
    saved_device: Option<AccountState>,
    fallback_uin: Option<u32>,
    lan_peer: Option<LanLoginPeer>,
    renewal: PairingRenewal,
}

/// Only an accepted and cryptographically checked QR can produce a hint.
/// An identity mismatch never constructs an account owner.
pub(crate) enum PairingCompletion {
    Bound(NativeSession),
    DifferentAccount(String),
    ExchangeFailed(PairingDiagnostic),
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct PairingDiagnostic {
    pub(crate) error: &'static str,
    pub(crate) code: String,
}

impl PairingDiagnostic {
    /// Only fixed labels and verified numeric service codes cross the bridge.
    /// In particular never format the source error (which may hold a URL).
    pub(crate) fn from_exchange(error: &anyhow::Error) -> Self {
        use LoginCompletionStage as Stage;
        let stage = error.downcast_ref::<Stage>().copied();
        let label = match stage {
            Some(Stage::Challenge) => "CHALLENGE",
            Some(Stage::Request) => "REQUEST",
            Some(Stage::Exchange) => "EXCHANGE",
            Some(Stage::RedirectMap) => "REDIRECT",
            Some(Stage::RedirectExchange) => "REGION",
            Some(Stage::Response) => "REPLY",
            Some(Stage::Account) => "ACCOUNT",
            None => "UNKNOWN",
        };
        if let Some(code) = ServiceRejected::find(error) {
            return Self {
                error: "login_service_error",
                code: format!("AUTH-WX-{}", code.code),
            };
        }
        if error.downcast_ref::<EndpointError>() == Some(&EndpointError::NotApproved) {
            return Self {
                error: if stage == Some(Stage::RedirectExchange) {
                    "login_region_unapproved"
                } else {
                    "login_route_unapproved"
                },
                code: format!("AUTH-ROUTE-{label}"),
            };
        }
        let transport = error.downcast_ref::<TransportError>();
        if matches!(
            transport,
            Some(
                TransportError::Timeout
                    | TransportError::Disconnected
                    | TransportError::Interrupted
            )
        ) {
            return Self {
                error: "transport_unavailable",
                code: format!("AUTH-NET-{label}"),
            };
        }
        Self {
            error: if stage == Some(Stage::Challenge) {
                "login_challenge_invalid"
            } else {
                "login_exchange_unverified"
            },
            code: format!("AUTH-{label}"),
        }
    }
}

#[derive(Default)]
pub(crate) struct PairingRenewal {
    remaining: u8,
}

impl PairingRenewal {
    pub(crate) fn new(remaining: u8) -> Option<Self> {
        (remaining <= 3).then_some(Self { remaining })
    }

    fn observe(&mut self, result: Result<LoginStatus, SessionError>) -> bool {
        match result {
            // Keep the issued challenge on a failed read. Only a later,
            // definite Expired status can spend the remaining QR budget.
            Ok(LoginStatus::Pending) | Err(SessionError::TransportUnavailable) => {}
            Ok(LoginStatus::Expired) if self.remaining > 0 => {
                self.remaining -= 1;
                return true;
            }
            _ => self.remaining = 0, // once scanned, rejected or terminal, never rotate
        }
        false
    }
}

pub(crate) enum PairingObservation {
    State(LoginStatus),
    Renewed,
    RenewalFailed,
}

impl NativePairing {
    #[cfg(test)]
    pub(crate) fn for_test(
        client: NativeClient,
        transport: ProtocolTransport,
        options: NativeOptions,
        attempt: LoginAttempt,
        deadline: std::time::Instant,
    ) -> Self {
        Self {
            deadline: PairingDeadline(deadline),
            client,
            options,
            transport,
            expected_account: String::new(),
            attempt: Some(attempt),
            saved_device: None,
            fallback_uin: None,
            lan_peer: None,
            renewal: PairingRenewal::default(),
        }
    }

    pub(crate) fn saved_device(&self) -> Option<&AccountState> {
        self.saved_device.as_ref()
    }

    pub(crate) fn is_device_approval(&self) -> bool {
        self.saved_device.is_some()
            && self.attempt.as_ref().is_some_and(|attempt| attempt.qr_png.is_empty())
    }

    pub(crate) fn allow_renewal(&mut self, renewal: PairingRenewal) {
        self.renewal = renewal;
    }

    pub(crate) fn renewals_remaining(&self) -> u8 {
        self.renewal.remaining
    }

    pub(crate) fn restrict_lan_to(&mut self, peer: Option<LanLoginPeer>) {
        self.lan_peer = peer;
        if peer.is_some() {
            if let Ok(c) = NativeClient::with_transport(
                self.options.clone(),
                self.transport.clone().with_lan_login(),
            ) {
                self.client = c;
            }
        }
    }

    pub(crate) fn lan_state(&self) -> Option<&'static str> {
        self.attempt.as_ref()?.lan_login_state()
    }

    pub(crate) fn remaining_seconds(&self) -> Option<(u32, u32)> {
        let attempt = self.attempt.as_ref()?;
        let now = wire::unix_time().ok()?;
        let approval = attempt.created_at.saturating_add(900);
        let qr = attempt.expires_at.min(approval);
        let left = self.deadline.0.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() {
            return None;
        }
        let budget = left.as_secs() as u32 + u32::from(left.subsec_nanos() != 0);
        Some((qr.saturating_sub(now).min(budget), approval.saturating_sub(now).min(budget)))
    }

    /// Borrow the private challenge. Do not log or persist this image.
    pub fn qr_png(&self) -> Option<&[u8]> {
        self.attempt
            .as_ref()
            .filter(|attempt| attempt.width <= 1024 && attempt.height <= 1024)
            .map(|attempt| attempt.qr_png.as_slice())
    }

    /// Poll the upstream state; a terminal reply destroys challenge secrets.
    pub(crate) async fn poll(
        &mut self,
        allowed: Arc<AtomicBool>,
    ) -> Result<PairingObservation, SessionError> {
        let result = self.deadline.run(self.poll_once(allowed)).await.and_then(|r| r);
        if matches!(result, Err(SessionError::PairingExpired)) {
            self.cancel();
        }
        result
    }

    async fn poll_once(
        &mut self,
        allowed: Arc<AtomicBool>,
    ) -> Result<PairingObservation, SessionError> {
        let attempt = self.attempt.as_mut().ok_or(SessionError::Terminal)?;
        if matches!(attempt.status, LoginStatus::Scanned | LoginStatus::Approved) {
            self.renewal.remaining = 0;
        }
        if attempt.status == LoginStatus::Approved {
            return Ok(PairingObservation::State(LoginStatus::Approved));
        }
        let result = match self.lan_peer {
            #[cfg(not(target_os = "ios"))]
            Some(_) => return Err(SessionError::LanConfirmationFailed),
            #[cfg(target_os = "ios")]
            Some(peer) => {
                let (std::net::IpAddr::V4(local), std::net::IpAddr::V4(scanner)) =
                    (peer.local, peer.scanner) else { return Err(SessionError::LanConfirmationFailed) };
                let permit = allowed.clone();
                wechat_protocol::IOS_LOGIN_PAIR.scope((local, scanner), self.client
                    .poll_login_guarded_async(
                        attempt,
                        self.deadline.0.min(
                            std::time::Instant::now() + std::time::Duration::from_secs(120),
                        ),
                        move || !permit.load(Ordering::Acquire),
                    ))
                    .await
            }
            None => self.client.poll_login_async(attempt).await,
        }
        .map_err(classify_login_poll);
        self.deadline.check()?;
        if self.renewal.observe(result) && !attempt.qr_png.is_empty() {
            let expired = self.attempt.take().ok_or(SessionError::Terminal)?;
            if !allowed.load(Ordering::Acquire) {
                return Err(SessionError::Terminal);
            }
            // Reuse the upstream installation key, device, and approved
            // transport rather than making a fresh unrelated login.
            return match self.client.refresh_qr_login_async(&expired).await {
                Ok(next) if allowed.load(Ordering::Acquire) => {
                    self.attempt = Some(next);
                    Ok(PairingObservation::Renewed)
                }
                Ok(_) => Err(SessionError::Terminal),
                Err(_) => Ok(PairingObservation::RenewalFailed),
            };
        }
        match result {
            Ok(LoginStatus::Pending | LoginStatus::Scanned | LoginStatus::Approved)
            | Err(SessionError::TransportUnavailable) => {}
            _ => {
                self.attempt.take();
            }
        }
        result.map(PairingObservation::State)
    }

    /// Cancel locally without trying another challenge or sending anything.
    pub fn cancel(&mut self) {
        self.attempt.take();
    }

    /// Consume the challenge before the credential exchange. Even if the
    /// future fails or is cancelled, that challenge cannot be submitted again.
    pub(crate) async fn finish(
        &mut self,
        persistence: Option<Arc<dyn AccountPersistence>>,
    ) -> Result<PairingCompletion, SessionError> {
        let accepted = match self.finish_exchange().await? {
            Ok(state) => state,
            Err(error) => return Ok(PairingCompletion::ExchangeFailed(error)),
        };
        if self.fallback_uin.is_some_and(|uin| uin != accepted.uin) {
            return Err(SessionError::AccountMismatch);
        }
        if accepted.own_username != self.expected_account {
            return Ok(PairingCompletion::DifferentAccount(
                accepted.own_username.clone(),
            ));
        }
        self.bind_verified(accepted, &self.expected_account, persistence)
            .map(PairingCompletion::Bound)
    }

    pub(crate) async fn finish_exchange(
        &mut self,
    ) -> Result<Result<AccountState, PairingDiagnostic>, SessionError> {
        let ready = self.attempt.as_ref().ok_or(SessionError::Terminal)?;
        if ready.status != LoginStatus::Approved {
            return Err(SessionError::NotApproved);
        }
        let mut attempt = self.attempt.take().ok_or(SessionError::Terminal)?;
        Ok(self
            .deadline
            .run(self.client.complete_login_async(&mut attempt))
            .await?
            .map_err(|error| PairingDiagnostic::from_exchange(&error)))
    }

    pub(crate) fn check_deadline(&self) -> Result<(), SessionError> {
        self.deadline.check()
    }

    pub(crate) fn bind_verified(
        &self,
        accepted: AccountState,
        account: &str,
        persistence: Option<Arc<dyn AccountPersistence>>,
    ) -> Result<NativeSession, SessionError> {
        self.check_deadline()?;
        NativeSession::bind_with_persistence(
            accepted,
            self.options.clone(),
            self.transport.clone(),
            account,
            persistence,
        )
    }
}

struct DiscardFileBytes;

/// The upstream transport supplies full HTTP bodies. Shrink that buffer even
/// when a server ignores Range, leaving room for the CDN envelope. The
/// download itself and the decoded result must still match the plaintext cap.
struct PrefetchHttp<'a> {
    inner: &'a dyn wechat_protocol::transport::HttpTransport,
    max_body: usize,
}

impl<'a> PrefetchHttp<'a> {
    fn new(inner: &'a dyn wechat_protocol::transport::HttpTransport, limit: u64) -> Self {
        Self {
            inner,
            max_body: limit as usize + 16 * 1024,
        }
    }
}

impl wechat_protocol::transport::HttpTransport for PrefetchHttp<'_> {
    fn send<'a>(
        &'a self,
        mut request: wechat_protocol::transport::HttpRequest,
    ) -> wechat_protocol::transport::TransportFuture<
        'a,
        anyhow::Result<wechat_protocol::transport::HttpResponse>,
    > {
        request.max_response_bytes = request.max_response_bytes.min(self.max_body);
        self.inner.send(request)
    }
}

async fn download_sticker_cdn_preview(
    cdn: &BoundCdn,
    descriptor: &wechat_protocol::media::MediaDescriptor,
    clock: &dyn wechat_protocol::transport::Clock,
    current: impl Fn() -> bool,
    trace: &stickers::ReadTrace,
) -> Result<Vec<u8>, stickers::ReadError> {
    use stickers::ReadError;
    if !current() {
        return Err(ReadError::Cancelled);
    }
    let cap = descriptor.expected_bytes.unwrap_or(512 * 1024);
    let wire_cap = (cap / 16 + 1) * 16;
    let transport = stickers::TraceHttp {
        inner: cdn.http.as_ref(),
        trace: Some(trace),
        route: 5,
    };
    // The HTTP body wraps filedata in length-prefixed CDN fields. Reserve
    // bounded space for those fields separately from the ciphertext cap.
    let http = PrefetchHttp::new(&transport, wire_cap);
    // For this derived view only, an advertised length can include padding.
    // Accept that mismatch only when the exact thumbnail digest still agrees.
    // Keep both wire and decrypted payload caps unchanged.
    let mut preview = descriptor.clone();
    if preview.expected_md5.is_some() {
        preview.strict_size = false;
    }
    let result = cdn
        .download_with_progress_async(&preview, &http, clock, |position, total| {
            anyhow::ensure!(current(), ReadError::Cancelled);
            anyhow::ensure!(
                position <= wire_cap && total.is_none_or(|n| n <= wire_cap),
                "Sticker preview revoked or exceeds size"
            );
            Ok(())
        })
        .await;
    if !current() {
        return Err(ReadError::Cancelled);
    }
    use stickers::{TraceCause, TraceStage};
    let reject = |cause| {
        trace.result(5, TraceStage::Integrity, cause);
        ReadError::Integrity
    };
    let media = result.map_err(|error| {
        let issue = stickers::transport_error(&error);
        if issue == ReadError::Integrity {
            let cause = error
                .chain()
                .find_map(|reason| match reason.to_string().as_str() {
                    "Advertised media size mismatch" => Some(TraceCause::LengthMismatch),
                    "Advertised media checksum mismatch" => Some(TraceCause::DigestMismatch),
                    "Sticker preview revoked or exceeds size" => Some(TraceCause::TransferBudget),
                    _ => None,
                })
                .unwrap_or(TraceCause::Integrity);
            trace.result(5, TraceStage::Integrity, cause);
        }
        issue
    })?;
    // The CDN uses zero when it did not select a different variant.
    if media.requested_quality != descriptor.quality
        || media
            .substituted_filetype
            .is_some_and(|n| n != 0 && n != descriptor.quality.filetype())
    {
        return Err(reject(TraceCause::InvalidRepresentation));
    }
    if media.bytes.len() as u64 > cap {
        return Err(reject(TraceCause::TransferBudget));
    }
    let digest = descriptor.expected_md5.as_ref();
    if digest.is_some_and(|md5| !md5.eq_ignore_ascii_case(&media.md5)) {
        return Err(reject(TraceCause::DigestMismatch));
    }
    if let Some(advertised) = descriptor.expected_bytes {
        let actual = media.bytes.len() as u64;
        // Do not accept arbitrary stale lengths. Only accept the actual
        // length or its precise AES-ECB/PKCS#7 wire length with digest proof.
        if advertised != actual && !(digest.is_some() && advertised == (actual / 16 + 1) * 16) {
            return Err(reject(TraceCause::LengthMismatch));
        }
    }
    stickers::still_preview(&media.bytes)
}

#[derive(Clone, Copy)]
enum ReceivedMedia {
    File,
    Video { representation_cap: Option<u64> },
    OriginalPicture,
    ForwardStandardPicture,
    TranscodedPicture,
}

impl wechat_protocol::media::AsyncDownloadSink for DiscardFileBytes {
    fn write_all<'a>(
        &'a mut self,
        _: &'a [u8],
    ) -> wechat_protocol::transport::TransportFuture<'a, anyhow::Result<()>> {
        Box::pin(async { Ok(()) })
    }
    fn flush(&mut self) -> wechat_protocol::transport::TransportFuture<'_, anyhow::Result<()>> {
        Box::pin(async { Ok(()) })
    }
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct RecallIntent {
    account: String,
    recipient: String,
    confirmed_recipient: String,
    server_id: String,
    source_operation: String,
    local_id: u32,
    created_at: u32,
    #[serde(default, rename = "isFile")]
    pub(crate) is_file: bool,
}

/// Whether a recall attempt is outside WeChat's recall time window
/// (2 minutes for normal messages, 3 hours for files, allowing 10s clock skew).
pub(crate) fn recall_window_expired(created_at: u32, now_unix: u32, is_file: bool) -> bool {
    if created_at == 0 || now_unix == 0 {
        return false;
    }
    let limit: i64 = if is_file { 10_800 } else { 120 };
    let age = i64::from(now_unix) - i64::from(created_at);
    age > limit || age < -10
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum RecallOutcome {
    Accepted,
    Rejected,
    NotSubmitted,
    NeedsReview,
}

impl RecallOutcome {
    pub(crate) fn kind(&self) -> &'static str {
        match self {
            Self::Accepted => "recall_accepted",
            Self::Rejected => "rejected",
            Self::NotSubmitted => "not_submitted",
            Self::NeedsReview => "needs_review",
        }
    }
}

fn valid_openim_lookup(id: &str) -> bool {
    id.len() <= 256
        && !id.chars().any(|c| c.is_control() || c.is_whitespace())
        && id
            .split_once('@')
            .is_some_and(|(name, ty)| !name.is_empty() && matches!(ty, "openim" | "im.chatroom"))
}

#[derive(Default, serde::Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct OpenImRead {
    pub account: Option<String>,
    pub contact_cursor: Vec<u8>,
    pub refresh: Vec<String>,
    pub refresh_only: bool,
    pub notify: Option<u32>,
    pub legacy: bool,
}

/// One account owner. The caller owns the projected inbox and its cursor.
/// The caller also owns the durable outbox; this session admits a client ID at
/// most once, even if a submitted operation has an ambiguous result.
pub struct NativeSession {
    favorites_writes: HashSet<String>,
    // The tag stream has its own authenticated cursor. Never give it to
    // the item delta, a media-only session or another account.
    favorite_tags: std::sync::Mutex<native_session_favorites::tags::Catalog>,
    note_conflict: Arc<std::sync::Mutex<Option<favorite_notes::Conflict>>>,
    favorite_save_readback:
        Arc<std::sync::Mutex<Option<native_session_favorites::PendingFavoriteReadback>>>,
    pub(crate) client: NativeClient,
    pub(crate) rpc: Arc<ExtensionRpcSession>,
    transport: ProtocolTransport,
    expected_account: String,
    sticker_library: crate::sticker_library::Library,
    moments: crate::moments::State,
    moments_http_profile: crate::moments_media::HttpProfile,
    attempted_send: HashSet<u32>,
    completed_files: crate::file_send_reuse::CompletedFiles,
    attempted_recall: HashSet<(String, String)>,
    friends: crate::friends::Friends,
    friend_accepts: crate::friend_inbox::Attempts,
    contact_remarks: crate::contact_remark::State,
    contact_privacy: crate::contact_privacy::State,
    contact_removals: crate::contact_removal::State,
    directory_guard: crate::contact_guard::Guard<()>,
    group_creations: crate::group_creation::State,
    group_management: crate::group_management::State,
    thread_preferences: crate::thread_preferences::State,
    read_notifications: crate::read_sync::State,
    call_notice_nonce: Option<[u8; 32]>,
    call_actions: Option<call_notifications::Offers>,
    voice_call: Option<crate::call_voice::VoiceCall>,
    ringing_call: Option<crate::call_voice::VoiceCall>,
    incoming_auth: crate::call_voice::IncomingAuth,
    outgoing_calls: HashSet<String>,
    avatar_room: Option<crate::avatars::RoomProof>,
    direct_cdn: Option<Arc<AtomicBool>>,
    video_cache: Arc<video_stream::Cache>,
    channel_tickets: Arc<crate::channels_playback::TicketCache>,
    openim_corp_cache: Arc<std::sync::Mutex<std::collections::HashMap<(String, String), String>>>,
    miniprogram_sessions: Arc<
        tokio::sync::Mutex<
            std::collections::HashMap<String, wechat_ext_miniprogram::MiniProgramSession>,
        >,
    >,
    miniprogram_cache_dir: Arc<std::sync::Mutex<Option<std::path::PathBuf>>>,
    wxa_peer_meta: Arc<
        std::sync::Mutex<
            std::collections::HashMap<String, wechat_ext_miniprogram::MiniProgramMetadata>,
        >,
    >,
    h5_auth_cache: Arc<std::sync::Mutex<Option<wechat_ext_miniprogram::H5AuthSession>>>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ContactCardNicknameHint {
    account: String,
    username: String,
    nickname: String,
}

fn contact_card_target<'a>(account: &'a str, requested: &'a str) -> &'a str {
    if requested == "self" {
        account
    } else {
        requested
    }
}

fn resolved_contact_card_xml(
    lookup: wire::ContactLookup,
    account: &str,
    contact_username: &str,
    hint: Option<&ContactCardNicknameHint>,
) -> Result<String, SessionError> {
    if lookup.results.iter().any(|code| *code != 0) {
        return Err(SessionError::InvalidPage);
    }
    let Some(record) = lookup
        .contacts
        .into_iter()
        .find(|c| c.username == contact_username)
    else {
        return Err(SessionError::InvalidPage);
    };
    let mut profile = wechat_protocol::contact_card::decode_contact_card_profile(&record.raw)
        .map_err(|_| SessionError::InvalidPage)?;
    if profile.username != contact_username {
        return Err(SessionError::InvalidPage);
    }
    if profile.nickname.is_empty() {
        if let Some(hint) =
            hint.filter(|hint| hint.account == account && hint.username == contact_username)
        {
            let nick = hint.nickname.trim();
            if !nick.is_empty() && nick.len() <= 512 && !nick.chars().any(|c| {
                c.is_control() || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}' | '\u{fffe}' | '\u{ffff}')
            }) {
                profile.nickname = nick.to_owned();
            }
        }
    }
    wechat_protocol::contact_card::contact_card_xml(&profile)
        .map_err(|_| SessionError::InvalidConfiguration)
}

impl NativeSession {
    pub(crate) fn typing_client(&self) -> (NativeClient, String) {
        (self.client.clone(), self.expected_account.clone())
    }

    pub(crate) fn call_drop_diagnostics(&self) -> std::collections::BTreeMap<String, u64> {
        self.call_actions
            .as_ref()
            .map(|offers| offers.dropped_snapshot())
            .unwrap_or_default()
    }

    #[cfg(test)]
    pub(crate) fn bind(
        accepted: AccountState,
        options: NativeOptions,
        transport: ProtocolTransport,
        expected: &str,
    ) -> Result<Self, SessionError> {
        Self::bind_with_persistence(accepted, options, transport, expected, None)
    }

    fn bind_with_persistence(
        accepted: AccountState,
        options: NativeOptions,
        transport: ProtocolTransport,
        expected: &str,
        persistence: Option<Arc<dyn AccountPersistence>>,
    ) -> Result<Self, SessionError> {
        if accepted.own_username != expected {
            return Err(SessionError::AccountMismatch);
        }
        let moments_http_profile = crate::moments_media::HttpProfile {
            version: accepted.device.client_version as u32,
            os: accepted.device.device_type.clone(),
        };
        let client = match persistence {
            Some(store) => NativeClient::from_account_with_transport_and_persistence(
                accepted,
                options,
                transport.clone(),
                store,
            ),
            None => NativeClient::from_account_with_transport(accepted, options, transport.clone()),
        }
        .map_err(|_| SessionError::InvalidConfiguration)?;
        let rpc = Arc::new(ExtensionRpcSession::new(
            Arc::new(client.clone()),
            transport.clone(),
        ));
        Ok(Self {
            client,
            rpc,
            transport,
            expected_account: expected.into(),
            sticker_library: crate::sticker_library::Library::default(),
            note_conflict: Default::default(),
            favorites_writes: HashSet::new(),
            favorite_tags: Default::default(),
            favorite_save_readback: Default::default(),
            moments: crate::moments::State::default(),
            moments_http_profile,
            attempted_send: HashSet::new(),
            completed_files: crate::file_send_reuse::CompletedFiles::default(),
            attempted_recall: HashSet::new(),
            friends: crate::friends::Friends::default(),
            friend_accepts: crate::friend_inbox::Attempts::default(),
            contact_remarks: crate::contact_remark::State::default(),
            contact_privacy: crate::contact_privacy::State::default(),
            contact_removals: crate::contact_removal::State::default(),
            directory_guard: Default::default(),
            group_creations: crate::group_creation::State::default(),
            group_management: crate::group_management::State::default(),
            thread_preferences: crate::thread_preferences::State::default(),
            read_notifications: crate::read_sync::State::default(),
            call_notice_nonce: wechat_protocol::crypto::random().ok(),
            call_actions: None,
            voice_call: None,
            ringing_call: None,
            incoming_auth: Default::default(),
            outgoing_calls: HashSet::new(),
            avatar_room: None,
            direct_cdn: None,
            video_cache: Default::default(),
            channel_tickets: Default::default(),
            openim_corp_cache: Arc::new(std::sync::Mutex::new(std::collections::HashMap::new())),
            miniprogram_sessions: Arc::new(tokio::sync::Mutex::new(
                std::collections::HashMap::new(),
            )),
            miniprogram_cache_dir: Arc::new(std::sync::Mutex::new(None)),
            wxa_peer_meta: Arc::new(std::sync::Mutex::new(std::collections::HashMap::new())),
            h5_auth_cache: Arc::new(std::sync::Mutex::new(None)),
        })
    }

    /// Lightweight, lock-free clone for concurrent read-only media downloads.
    pub(crate) fn media_view(&self) -> Result<Self, SessionError> {
        self.ensure_identity()?;
        Ok(Self {
            client: self.client.clone(),
            rpc: self.rpc.clone(),
            transport: self.transport.clone(),
            expected_account: self.expected_account.clone(),
            direct_cdn: self.direct_cdn.clone(),
            moments_http_profile: self.moments_http_profile.clone(),
            sticker_library: crate::sticker_library::Library::default(),
            note_conflict: self.note_conflict.clone(),
            favorites_writes: HashSet::new(),
            favorite_tags: Default::default(),
            favorite_save_readback: self.favorite_save_readback.clone(),
            moments: crate::moments::State::default(),
            attempted_send: HashSet::new(),
            completed_files: crate::file_send_reuse::CompletedFiles::default(),
            attempted_recall: HashSet::new(),
            friends: crate::friends::Friends::default(),
            friend_accepts: crate::friend_inbox::Attempts::default(),
            contact_remarks: crate::contact_remark::State::default(),
            contact_privacy: crate::contact_privacy::State::default(),
            contact_removals: crate::contact_removal::State::default(),
            directory_guard: Default::default(),
            group_creations: crate::group_creation::State::default(),
            group_management: crate::group_management::State::default(),
            thread_preferences: crate::thread_preferences::State::default(),
            read_notifications: crate::read_sync::State::default(),
            call_notice_nonce: None,
            call_actions: None,
            voice_call: None,
            ringing_call: None,
            incoming_auth: Default::default(),
            outgoing_calls: HashSet::new(),
            avatar_room: None,
            video_cache: self.video_cache.clone(),
            channel_tickets: self.channel_tickets.clone(),
            openim_corp_cache: self.openim_corp_cache.clone(),
            miniprogram_sessions: self.miniprogram_sessions.clone(),
            miniprogram_cache_dir: self.miniprogram_cache_dir.clone(),
            wxa_peer_meta: self.wxa_peer_meta.clone(),
            h5_auth_cache: self.h5_auth_cache.clone(),
        })
    }

    pub(crate) fn enable_direct_cdn(&mut self, allowed: Arc<AtomicBool>) {
        self.direct_cdn = Some(allowed);
    }

    fn bind_cdn(
        &self,
        config: wechat_protocol::media::CdnConfig,
        timeout: std::time::Duration,
    ) -> anyhow::Result<BoundCdn> {
        let scope = if let Some(allowed) = self.direct_cdn.clone() {
            let lease = self.client.account_lease()?;
            Some(Arc::new(move || lease.current() && allowed.load(Ordering::Acquire)) as CdnFence)
        } else {
            None
        };
        bind_cdn(config, timeout, &self.transport, scope)
    }

    pub(crate) fn ensure_identity(&self) -> Result<(), SessionError> {
        let identity = self.client.account_identity().map_err(classify)?;
        if identity.own_username != self.expected_account {
            return Err(SessionError::AccountMismatch);
        }
        Ok(())
    }

    pub(crate) fn bound_account(&self) -> Result<&str, SessionError> {
        self.ensure_identity()?;
        Ok(&self.expected_account)
    }

    pub(crate) async fn renew_rejected(
        &self,
        vault: &crate::session_vault::Remembered,
        label: &str,
        allowed: Arc<AtomicBool>,
    ) -> &'static str {
        let Ok(before) = self.client.export_account_state() else { return "not_submitted" };
        if self.ensure_identity().is_err() || vault.check_device_approval(&before).is_err() {
            return "stale";
        }
        let trimmed = label.trim();
        let computer_name = if trimmed.is_empty() { "XiaoeMei" } else { trimmed };
        let permit = allowed.clone();
        let result = self.client.renew_session_guarded(computer_name, move || {
            anyhow::ensure!(permit.load(Ordering::Acquire), "Cancelled");
            Ok(())
        }).await;
        if !allowed.load(Ordering::Acquire) {
            return "stale";
        }
        if let Err(error) = result {
            // A rejection belongs only to the authorization that sent the request.
            return if vault.check_device_approval(&before).is_err() {
                "stale"
            } else if error.downcast_ref::<NativeRequestNotSubmitted>().is_some() {
                "not_submitted"
            } else if ServiceRejected::find(&error).is_some() || is_session_rejected(&error) {
                "rejected"
            } else {
                "failed"
            };
        }
        let Ok(after) = self.client.export_account_state() else {
            return if vault.check_device_approval(&before).is_err() { "stale" } else { "failed" };
        };
        if vault.check_device_approval(&after).is_err() {
            return "stale";
        }
        match verify_renewal(&before, &after) {
            Ok(()) => "accepted",
            Err(SessionError::ServiceRequiresApproval) => "unchanged",
            Err(_) => "stale",
        }
    }

    pub(crate) fn reserve_logout(&self) -> Result<wechat_protocol::PendingLogout, SessionError> {
        self.ensure_identity()?;
        self.client.prepare_logout().map_err(classify)
    }

    pub(crate) fn push_client(&self) -> Result<NativeClient, SessionError> {
        self.ensure_identity()?;
        self.client.account_lease().map_err(classify)?;
        Ok(self.client.clone())
    }

    pub(crate) fn bind_call_installation(&mut self, installation: [u8; 16]) {
        if self.call_actions.is_some() {
            return;
        }
        use sha2::{Digest, Sha256};
        let mut hash = Sha256::new();
        hash.update(b"XiaoeMei/installation-call-id/v1");
        hash.update(installation);
        self.call_notice_nonce = Some(hash.finalize().into());
        self.call_actions = Some(call_notifications::Offers::default());
    }

    fn prepare_ringing_call(
        &mut self,
        generation: u64,
        events: &[call_notifications::Event],
        owner: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        rules: crate::call_voice::RelayRules,
    ) {
        use crate::call_voice::{self, VoiceCall};
        if rules.empty()
            || !owner.load(Ordering::Acquire)
            || !foreground.load(Ordering::Acquire)
            || self.voice_call.as_ref().is_some_and(VoiceCall::busy)
            || self
                .ringing_call
                .as_ref()
                .is_some_and(VoiceCall::ringing_busy)
        {
            return;
        }
        let Some(offers) = self.call_actions.as_mut() else {
            return;
        };
        let Some((id, caller, offer)) = offers.prepare(events, std::time::Instant::now()) else {
            return;
        };
        match call_voice::start(
            self.client.clone(),
            self.expected_account.clone(),
            id.clone(),
            caller,
            generation,
            owner,
            foreground,
            offer,
            rules,
            self.incoming_auth.clone(),
            true,
        ) {
            Ok(call) => self.ringing_call = Some(call),
            Err(_) => offers.clear_unsent_preparation(&id),
        }
    }

    pub(crate) fn decline_incoming(
        &mut self,
        runtime: &tokio::runtime::Runtime,
        generation: u64,
        account: &str,
        id: &str,
        caller: &str,
        video: bool,
        owner: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        restored_phone: bool,
    ) -> crate::call_signaling::DeclineOutcome {
        use crate::call_signaling::{self, DeclineOutcome};
        if self.bound_account() != Ok(account)
            || !owner.load(Ordering::Acquire)
            || !foreground.load(Ordering::Acquire)
            || self
                .voice_call
                .as_ref()
                .is_some_and(crate::call_voice::VoiceCall::busy)
        {
            return DeclineOutcome::NotSubmitted;
        }
        let Some(offer) = self.call_actions.as_mut().and_then(|incoming| {
            incoming.claim_kind(
                generation,
                id,
                caller,
                if video { 1 } else { 2 },
                std::time::Instant::now(),
            )
        }) else {
            return DeclineOutcome::NotSubmitted;
        };
        if let Some(call) = self
            .ringing_call
            .as_ref()
            .filter(|call| call.id == id && call.generation == generation && call.video == video)
        {
            return call.decline_prepared(offer.deadline);
        }
        if offer.prepared
            || self
                .ringing_call
                .as_ref()
                .is_some_and(crate::call_voice::VoiceCall::ringing_busy)
        {
            return DeclineOutcome::NotSubmitted;
        }
        call_signaling::decline(
            &self.client,
            runtime,
            account,
            caller,
            generation,
            owner,
            foreground,
            offer,
            restored_phone,
        )
    }

    pub(crate) fn answer_voice(
        &mut self,
        generation: u64,
        account: &str,
        id: &str,
        caller: &str,
        video: bool,
        owner: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        rules: crate::call_voice::RelayRules,
    ) -> crate::call_voice::Phase {
        use crate::call_voice::{self, Phase};
        if rules.empty()
            || self.bound_account() != Ok(account)
            || !owner.load(Ordering::Acquire)
            || !foreground.load(Ordering::Acquire)
            || self
                .voice_call
                .as_ref()
                .is_some_and(call_voice::VoiceCall::busy)
        {
            return Phase::NotSubmitted;
        }
        let Some(offer) = self.call_actions.as_mut().and_then(|incoming| {
            incoming.claim_kind(
                generation,
                id,
                caller,
                if video { 1 } else { 2 },
                std::time::Instant::now(),
            )
        }) else {
            return Phase::NotSubmitted;
        };
        if self
            .ringing_call
            .as_ref()
            .is_some_and(|call| call.id == id && call.generation == generation)
        {
            let call = self.ringing_call.take().expect("checked prepared call");
            let phase = call.answer_prepared();
            self.voice_call = Some(call);
            return phase;
        }
        if offer.prepared
            || self
                .ringing_call
                .as_ref()
                .is_some_and(call_voice::VoiceCall::ringing_busy)
        {
            return Phase::NotSubmitted;
        }
        let Ok(voice) = call_voice::start(
            self.client.clone(),
            account.into(),
            id.into(),
            caller.into(),
            generation,
            owner,
            foreground,
            offer,
            rules,
            self.incoming_auth.clone(),
            false,
        ) else {
            return Phase::NotSubmitted;
        };
        self.voice_call = Some(voice);
        Phase::Connecting
    }

    pub(crate) fn voice_call(
        &self,
        id: &str,
        generation: u64,
    ) -> Option<&crate::call_voice::VoiceCall> {
        self.voice_call
            .as_ref()
            .filter(|call| call.id == id && call.generation == generation)
    }

    pub(crate) fn prepared_offer_ended(&self, id: &str, generation: u64) -> bool {
        self.ringing_call.as_ref().is_some_and(|call| {
            call.id == id && call.generation == generation && call.prepared_offer_ended()
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn join_conference(
        &mut self,
        generation: u64,
        account: &str,
        id: &str,
        group: &str,
        caller: &str,
        video: bool,
        owner: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        rules: crate::call_voice::RelayRules,
    ) -> crate::call_voice::Phase {
        use crate::call_voice::{self, Phase};
        if rules.empty()
            || self.bound_account() != Ok(account)
            || !owner.load(Ordering::Acquire)
            || !foreground.load(Ordering::Acquire)
            || self
                .ringing_call
                .as_ref()
                .is_some_and(call_voice::VoiceCall::ringing_busy)
            || self
                .voice_call
                .as_ref()
                .is_some_and(call_voice::VoiceCall::busy)
        {
            return Phase::NotSubmitted;
        }
        let Some(offer) = self.call_actions.as_mut().and_then(|incoming| {
            incoming.claim_conference(
                generation,
                id,
                account,
                group,
                caller,
                std::time::Instant::now(),
            )
        }) else {
            return Phase::NotSubmitted;
        };
        let Ok(call) = call_voice::join_conference(
            self.client.clone(),
            account.into(),
            id.into(),
            generation,
            owner,
            foreground,
            offer,
            video,
            rules,
        ) else {
            return Phase::NotSubmitted;
        };
        self.incoming_auth.clear();
        self.voice_call = Some(call);
        Phase::Connecting
    }

    pub(crate) fn dial_voice(
        &mut self,
        generation: u64,
        account: &str,
        id: &str,
        peer: &str,
        confirmed_peer: &str,
        created_at: u64,
        video: bool,
        owner: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        rules: crate::call_voice::RelayRules,
    ) -> Result<(), &'static str> {
        use crate::call_voice;
        if rules.empty() {
            return Err("CALL-RELAY-CONFIG");
        }
        if self.call_actions.is_none() {
            return Err("CALL-INSTALLATION");
        }
        if self.bound_account() != Ok(account) {
            return Err("CALL-ACCOUNT");
        }
        if !owner.load(Ordering::Acquire) || !foreground.load(Ordering::Acquire) {
            return Err("CALL-SCOPE");
        }
        if !call_voice::dial_target(account, peer, confirmed_peer) {
            return Err("CALL-TARGET");
        }
        if !call_notifications::unix_seconds()
            .is_some_and(|now| created_at > 0 && created_at <= now && now - created_at <= 15)
        {
            return Err("CALL-STALE");
        }
        if self
            .voice_call
            .as_ref()
            .is_some_and(call_voice::VoiceCall::busy)
            || self
                .ringing_call
                .as_ref()
                .is_some_and(call_voice::VoiceCall::ringing_busy)
        {
            return Err("CALL-BUSY");
        }
        if self.outgoing_calls.len() >= 256 {
            return Err("CALL-LIMIT");
        }
        if !self.outgoing_calls.insert(id.to_owned()) {
            return Err("CALL-DUPLICATE");
        }
        let Ok(call) = call_voice::dial(
            self.client.clone(),
            account.into(),
            id.into(),
            peer.into(),
            confirmed_peer,
            video,
            generation,
            owner,
            foreground,
            rules,
            self.incoming_auth.clone(),
        ) else {
            return Err("CALL-START");
        };
        self.voice_call = Some(call);
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn create_conference(
        &mut self,
        generation: u64,
        account: &str,
        id: &str,
        group: &str,
        invitees: Vec<String>,
        created_at: u64,
        video: bool,
        owner: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        rules: crate::call_voice::RelayRules,
    ) -> crate::call_voice::Phase {
        use crate::call_voice::{self, Phase};
        if rules.empty()
            || self.bound_account() != Ok(account)
            || !owner.load(Ordering::Acquire)
            || !foreground.load(Ordering::Acquire)
            || !call_voice::conference_targets(account, group, &invitees)
            || !call_notifications::unix_seconds()
                .is_some_and(|now| created_at > 0 && created_at <= now && now - created_at <= 15)
            || self
                .ringing_call
                .as_ref()
                .is_some_and(call_voice::VoiceCall::ringing_busy)
            || self
                .voice_call
                .as_ref()
                .is_some_and(call_voice::VoiceCall::busy)
            || self.outgoing_calls.len() >= 256
            || !self.outgoing_calls.insert(id.to_owned())
        {
            return Phase::NotSubmitted;
        }
        let Ok(call) = call_voice::create_conference(
            self.client.clone(),
            account.into(),
            id.into(),
            generation,
            owner,
            foreground,
            group.into(),
            invitees,
            video,
            rules,
        ) else {
            return Phase::NotSubmitted;
        };
        self.incoming_auth.clear();
        self.voice_call = Some(call);
        Phase::Connecting
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn invite_conference_members(
        &self,
        generation: u64,
        account: &str,
        call_id: &str,
        operation: String,
        group: &str,
        invitees: Vec<String>,
    ) -> bool {
        self.bound_account() == Ok(account)
            && crate::call_voice::conference_targets(account, group, &invitees)
            && self
                .voice_call(call_id, generation)
                .is_some_and(|call| call.queue_invite(group, operation, invitees))
    }

    pub(crate) fn remember(
        &self,
        vault: &crate::session_vault::Remembered,
    ) -> Result<(), crate::session_vault::VaultError> {
        use crate::session_vault::VaultError;
        self.ensure_identity().map_err(|_| VaultError::Invalid)?;
        self.client
            .account_lease()
            .map_err(|_| VaultError::Invalid)?;
        let accepted = self
            .client
            .export_account_state()
            .map_err(|_| VaultError::Invalid)?;
        vault.remember(&accepted)
    }

    /// Check the committed cursor without fetching any message pages.
    pub(crate) async fn inbox_heartbeat(
        &self,
        cursor: &[u8],
        allowed: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
    ) -> Result<crate::foreground_push::FallbackHeartbeat, SessionError> {
        self.ensure_identity()?;
        if cursor.len() > MAX_CURSOR || (!cursor.is_empty() && wire::decode_cursor(cursor).is_err())
        {
            return Err(SessionError::InvalidPage);
        }
        let current = move || allowed.load(Ordering::Acquire) && foreground.load(Ordering::Acquire);
        if !current() {
            return Err(SessionError::Terminal);
        }
        let now_secs = u32::try_from(
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs())
                .unwrap_or(0),
        )
        .unwrap_or(u32::MAX);
        let before = current.clone();
        let beat = wechat_ext_compat::contact_ops::mobile_heartbeat_guarded(
            &self.rpc,
            cursor,
            now_secs,
            move || {
                anyhow::ensure!(before(), "Inbox heartbeat scope ended");
                Ok(())
            },
        )
        .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        self.ensure_identity()?;
        Ok(beat.map_err(classify)?.into())
    }

    /// Request one authenticated read using the caller's committed cursor.
    /// A transient error never advances it or starts a new credential exchange.
    pub(crate) async fn sync_json(
        &mut self,
        cursor: &[u8],
        allowed: Arc<AtomicBool>,
        foreground: Option<Arc<AtomicBool>>,
        scope: Option<(u64, u64)>,
        received: Option<wire::SyncBatch>,
        ringing: Option<(Arc<AtomicBool>, crate::call_voice::RelayRules)>,
    ) -> Result<Vec<u8>, SessionError> {
        self.ensure_identity()?;
        if cursor.len() > MAX_CURSOR || (!cursor.is_empty() && wire::decode_cursor(cursor).is_err())
        {
            return Err(SessionError::InvalidPage);
        }
        let calls_allowed = foreground.is_some() && !cursor.is_empty();
        let call_owner = allowed.clone();
        let current = move || {
            allowed.load(Ordering::Acquire)
                && foreground
                    .as_ref()
                    .is_none_or(|scope| scope.load(Ordering::Acquire))
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let result = if let Some(batch) = received {
            Ok(batch)
        } else {
            let before = current.clone();
            self.client
                .sync_scene_guarded(cursor, 6, move || {
                    anyhow::ensure!(before(), "Inbox scope ended");
                    Ok(())
                })
                .await
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let batch = result.map_err(classify)?;
        self.ensure_identity()?;
        let deleted: Vec<_> = batch
            .commands
            .iter()
            .filter(|cmd| cmd.id == 4)
            .filter_map(|cmd| crate::contact_removal::event(&cmd.payload, &self.expected_account))
            .collect();
        let account = self.expected_account.clone();
        let page = project_batch_with_calls(batch, &account, |batch| {
            let (true, Some((generation, started_at)), Some(now), Some(nonce)) = (
                calls_allowed,
                scope,
                call_notifications::unix_seconds(),
                self.call_notice_nonce.as_ref(),
            ) else {
                return Vec::new();
            };
            let (mut events, drops) = call_notifications::events_with_diagnostics(
                batch,
                &self.expected_account,
                started_at,
                now,
                nonce,
            );
            if let Some(offers) = &mut self.call_actions {
                offers.record_dropped(&drops);
                offers.observe(generation, now, std::time::Instant::now(), &mut events);
            }
            if let Some((permit, rules)) = ringing {
                self.prepare_ringing_call(generation, &events, call_owner, permit, rules);
            }
            events
        })
        .map_err(SessionError::SyncPage)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        for peer in deleted {
            // The app still blocks new sends until it commits this same sync page.
            if crate::group_management::valid_room(&peer) {
                self.group_management.departed(&peer);
            } else {
                self.contact_removals.settle(&peer, &false);
            }
        }
        Ok(page)
    }

    pub(crate) async fn contact_changes(
        &self,
        cursor: &[u8],
        message_cursor: &[u8],
        scene: wechat_protocol::openim::ContactSyncScene,
        notify: u64,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        use wechat_protocol::contact_sync::validate_cursor;
        self.ensure_identity()?;
        if validate_cursor(cursor).is_err()
            || message_cursor.len() > MAX_CURSOR
            || (!message_cursor.is_empty() && wire::decode_cursor(message_cursor).is_err())
            || (cursor.is_empty()
                && (message_cursor.is_empty()
                    || matches!(
                        scene,
                        wechat_protocol::openim::ContactSyncScene::Continuation
                    )))
        {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        let batch = self
            .client
            .contact_sync_guarded(cursor, message_cursor, scene, notify, move || {
                anyhow::ensure!(before(), "Contact sync scope ended");
                Ok(())
            })
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        crate::contact_changes::page(batch.map_err(classify)?, cursor, &self.expected_account)
            .ok_or(SessionError::InvalidPage)
    }

    pub(crate) async fn contact_change_observation(
        &self,
        peer: &str,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if !crate::contact_changes::valid_target(peer, &self.expected_account) {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        let row = self
            .client
            .lookup_contacts_guarded(&[peer.to_owned()], move || {
                anyhow::ensure!(before(), "Contact sync scope ended");
                Ok(())
            })
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let row = row.map_err(classify)?;
        let mut group_membership: Option<bool> = None;
        if crate::group_management::valid_room(peer) {
            let record =
                directory::one_contact(row.clone(), peer).ok_or(SessionError::InvalidPage)?;
            let deleted = wechat_protocol::protobuf::decode(&record.raw)
                .ok()
                .and_then(|fields| wechat_protocol::protobuf::scalar(&fields, 58).ok())
                .is_some_and(|v| v != 0);
            if deleted {
                group_membership = Some(false);
            } else {
                group_membership = crate::group_management::membership(
                    Some(&record),
                    None,
                    &self.expected_account,
                    peer,
                );
                if group_membership.is_none() {
                    let guard = current.clone();
                    match self
                        .client
                        .lookup_room_guarded(peer, 0, move || {
                            anyhow::ensure!(guard(), "Group contact sync scope ended");
                            Ok(())
                        })
                        .await
                    {
                        Ok(roster) => {
                            group_membership = crate::group_management::membership(
                                Some(&record),
                                Some(&roster),
                                &self.expected_account,
                                peer,
                            );
                        }
                        Err(err) => {
                            let classified = classify(err);
                            if matches!(
                                classified,
                                SessionError::Terminal
                                    | SessionError::ServiceRequiresApproval
                                    | SessionError::AccountMismatch
                            ) {
                                return Err(classified);
                            }
                            group_membership = None;
                        }
                    }
                }
            }
        }
        if !current() {
            return Err(SessionError::Terminal);
        }
        crate::contact_changes::observation(row, peer, &self.expected_account, group_membership)
            .ok_or(SessionError::InvalidPage)
    }

    /// Read an image in the same account and conversation, using a descriptor
    /// recovered from the stored authenticated AddMsg. The caller publishes
    /// only a validated still preview, never partial or substituted data.
    pub(crate) async fn image_preview(
        &self,
        locator: (&str, &str, pictures::Variant, &[u8]),
        authorized: Arc<AtomicBool>,
        transfer_allowed: Arc<AtomicBool>,
        reservation: Option<u64>,
    ) -> Result<pictures::Preview, SessionError> {
        let (thread, id, variant, packet) = locator;
        self.ensure_identity()?;
        if !authorized.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        let plan = pictures::plan_for(packet, &self.expected_account, thread, id, variant)
            .ok_or(SessionError::InvalidPage)?;
        if plan
            .expected_bytes()
            .is_some_and(|n| n > pictures::MAX_SOURCE as u64)
        {
            return Err(SessionError::MediaUnavailable);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let source_limit = match reservation {
            Some(limit) if pictures::preview_reservation(&plan, variant) == Some(limit) => limit,
            Some(_) => return Err(SessionError::InvalidPage),
            None => pictures::MAX_SOURCE as u64,
        };
        let current = move || {
            authorized.load(Ordering::Acquire)
                && lease.current()
                && transfer_allowed.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let preview = async {
            let progress = |position, total: Option<u64>| {
                anyhow::ensure!(current(), "Image authorization ended");
                let cap = (source_limit / 16 + 1) * 16;
                anyhow::ensure!(
                    position <= cap && total.is_none_or(|n| n <= cap),
                    "Image exceeds preview budget"
                );
                Ok(())
            };
            use attachments::DownloadPlan;
            let bounded = PrefetchHttp::new(&*self.transport.http, source_limit);
            let http: &dyn wechat_protocol::transport::HttpTransport = if reservation.is_some() {
                &bounded
            } else {
                &*self.transport.http
            };
            let clock = self.transport.clock.as_ref();
            match &plan {
                DownloadPlan::Cdn(descriptor) => {
                    let before = current.clone();
                    let config = self
                        .client
                        .cdn_config_guarded(move || {
                            anyhow::ensure!(before(), "Image authorization ended");
                            Ok(())
                        })
                        .await
                        .map_err(classify)?;
                    if !current() {
                        return Err(SessionError::Terminal);
                    }
                    let client = self
                        .bind_cdn(config, std::time::Duration::from_secs(10))
                        .map_err(|_| SessionError::MediaUnavailable)?;
                    let bounded_cdn = PrefetchHttp::new(client.http.as_ref(), source_limit);
                    let http: &dyn wechat_protocol::transport::HttpTransport =
                        if reservation.is_some() {
                            &bounded_cdn
                        } else {
                            client.http.as_ref()
                        };
                    client
                        .download_with_progress_async(descriptor, http, clock, progress)
                        .await
                }
                DownloadPlan::Tp(descriptor) => {
                    if !current() {
                        return Err(SessionError::Terminal);
                    }
                    wechat_protocol::media::fetch_tp_media_async(descriptor, http, clock, progress)
                        .await
                }
            }
            .map_err(classify_media_error)
        };
        let fetched = tokio::time::timeout(std::time::Duration::from_secs(30), preview)
            .await
            .map_err(|_| SessionError::MediaTimeout)??;
        if !current() {
            return Err(SessionError::Terminal);
        }
        if fetched.bytes.len() as u64 > source_limit {
            return Err(SessionError::MediaUnavailable);
        }
        let decoded = pictures::verified_preview(fetched, &plan, variant);
        if !current() {
            return Err(SessionError::Terminal);
        }
        decoded
    }

    pub(crate) async fn discover_friend(
        &mut self,
        query: &str,
        authorized: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.friends.clear_discovery();
        self.ensure_identity()?;
        if !crate::friends::valid_query(query) {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        if !lease.current() || !authorized.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        let state = self.client.export_account_state().map_err(classify)?;
        let rpc = wechat_ext_compat::contact_ops::build_rich_search_contact_rpc(&state, query)
            .map_err(|_| SessionError::InvalidPage)?;
        let check = lease.clone();
        let allowed = authorized.clone();
        let raw = tokio::time::timeout(
            std::time::Duration::from_secs(23),
            self.client.contact_rpc_raw_guarded(&rpc, move || {
                anyhow::ensure!(
                    check.current() && allowed.load(Ordering::Acquire),
                    "Discovery authorization ended"
                );
                Ok(())
            }),
        )
        .await
        .map_err(|_| SessionError::TransportUnavailable)?
        .map_err(classify)?;
        if !lease.current() || !authorized.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        let matches =
            wechat_ext_compat::contact_ops::decode_rich_contact_search(&raw, query)
                .map_err(classify)?;
        if matches.is_empty() {
            return Err(SessionError::Rejected);
        }
        self.friends
            .remember_rich(
                &self.expected_account,
                query,
                matches,
                lease,
                std::time::Instant::now(),
            )
            .map_err(|_| SessionError::InvalidPage)
    }

    pub(crate) async fn send_friend_request(
        &mut self,
        intent: crate::friends::Intent,
        authorized: Arc<AtomicBool>,
    ) -> crate::friends::Outcome {
        use crate::friends::Outcome;
        if self.ensure_identity().is_err() || !authorized.load(Ordering::Acquire) {
            return Outcome::NotSubmitted;
        }
        let (key, input, lease) =
            match self
                .friends
                .admit(&self.expected_account, intent, std::time::Instant::now())
            {
                Ok(found) => found,
                Err(status) => return status,
            };
        let check = move || {
            if lease.current() && authorized.load(Ordering::Acquire) {
                Ok(())
            } else {
                Err(anyhow::anyhow!("Contact authorization ended")
                    .context(NativeRequestNotSubmitted))
            }
        };
        let submit = async {
            if input.target.username.ends_with("@openim") {
                return crate::friends::send_wecom(&self.client, &input, check).await;
            }
            let reply = self
                .client
                .send_contact_request_guarded(&input, check)
                .await?;
            Ok(if reply.service_code == 0 {
                Outcome::Accepted
            } else {
                Outcome::NeedsReview
            })
        };
        let result = tokio::time::timeout(std::time::Duration::from_secs(28), submit).await;
        let outcome = match result {
            Ok(Ok(outcome)) => outcome,
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => Outcome::NotSubmitted,
            Ok(Err(error)) if is_session_rejected(&error) => Outcome::AuthorizationEnded,
            Ok(Err(error)) if wechat_protocol::ServiceRejected::find(&error).is_some() => {
                Outcome::Rejected
            }
            _ => Outcome::NeedsReview,
        };
        self.friends.finish(&key, outcome);
        outcome
    }

    pub(crate) async fn accept_incoming_friend(
        &mut self,
        intent: crate::friend_inbox::Intent,
        authorized: Arc<AtomicBool>,
    ) -> crate::friends::Outcome {
        use crate::friends::Outcome;
        if self.ensure_identity().is_err() || !authorized.load(Ordering::Acquire) {
            return Outcome::NotSubmitted;
        }
        let Ok(now) = self.transport.clock.unix_time_secs() else {
            return Outcome::NotSubmitted;
        };
        let Ok(lease) = self.client.account_lease() else {
            return Outcome::NotSubmitted;
        };
        if !lease.current() {
            return Outcome::NotSubmitted;
        }
        let (key, input) = match self
            .friend_accepts
            .admit(&self.expected_account, &intent, now)
        {
            Ok(value) => value,
            Err(outcome) => return outcome,
        };
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(28),
            self.client.accept_contact_request_guarded(&input, move || {
                if lease.current() && authorized.load(Ordering::Acquire) {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Friend acceptance authorization ended")
                        .context(NativeRequestNotSubmitted))
                }
            }),
        )
        .await;
        let outcome = match result {
            Ok(Ok(reply)) if reply.service_code == 0 => Outcome::Accepted,
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => Outcome::NotSubmitted,
            Ok(Err(error)) if is_session_rejected(&error) => Outcome::AuthorizationEnded,
            Ok(Err(error)) if wechat_protocol::ServiceRejected::find(&error).is_some() => {
                Outcome::Rejected
            }
            _ => Outcome::NeedsReview,
        };
        self.friend_accepts.finish(&key, outcome);
        outcome
    }

    pub(crate) async fn reject_incoming_friend(
        &mut self,
        intent: crate::friend_inbox::RejectIntent,
        authorized: Arc<AtomicBool>,
    ) -> crate::friends::Outcome {
        use crate::friends::Outcome;
        if self.ensure_identity().is_err() || !authorized.load(Ordering::Acquire) {
            return Outcome::NotSubmitted;
        }
        let Ok(now) = self.transport.clock.unix_time_secs() else {
            return Outcome::NotSubmitted;
        };
        let Ok(lease) = self.client.account_lease() else {
            return Outcome::NotSubmitted;
        };
        if !lease.current() {
            return Outcome::NotSubmitted;
        }
        let (key, target) = match self
            .friend_accepts
            .admit_reject(&self.expected_account, &intent, now)
        {
            Ok(value) => value,
            Err(outcome) => return outcome,
        };
        if target.username.ends_with("@openim") {
            self.friend_accepts.finish(&key, Outcome::Accepted);
            return Outcome::Accepted;
        }
        let Ok(state) = self.client.export_account_state() else {
            self.friend_accepts.finish(&key, Outcome::NotSubmitted);
            return Outcome::NotSubmitted;
        };
        let Ok(rpc) = crate::friend_inbox::verify_user_rpc(&state, &target, 4, "") else {
            self.friend_accepts.finish(&key, Outcome::NotSubmitted);
            return Outcome::NotSubmitted;
        };
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(28),
            self.client.contact_rpc_raw_guarded(&rpc, move || {
                if lease.current() && authorized.load(Ordering::Acquire) {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Friend rejection authorization ended")
                        .context(NativeRequestNotSubmitted))
                }
            }),
        )
        .await;
        let outcome = match result {
            Ok(Ok(raw)) => match wechat_protocol::decode_contact_request(&raw) {
                Ok(reply) if reply.service_code == 0 => Outcome::Accepted,
                Ok(_) => Outcome::Rejected,
                Err(error) if wechat_protocol::ServiceRejected::find(&error).is_some() => {
                    Outcome::Rejected
                }
                Err(_) => Outcome::NeedsReview,
            },
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => Outcome::NotSubmitted,
            Ok(Err(error)) if is_session_rejected(&error) => Outcome::AuthorizationEnded,
            Ok(Err(error)) if wechat_protocol::ServiceRejected::find(&error).is_some() => {
                Outcome::Rejected
            }
            _ => Outcome::NeedsReview,
        };
        self.friend_accepts.finish(&key, outcome);
        outcome
    }

    pub(crate) async fn reply_incoming_friend(
        &mut self,
        intent: crate::friend_inbox::ReplyIntent,
        authorized: Arc<AtomicBool>,
    ) -> crate::friends::Outcome {
        use crate::friends::Outcome;
        if self.ensure_identity().is_err() || !authorized.load(Ordering::Acquire) {
            return Outcome::NotSubmitted;
        }
        let Ok(now) = self.transport.clock.unix_time_secs() else {
            return Outcome::NotSubmitted;
        };
        let Ok(lease) = self.client.account_lease() else {
            return Outcome::NotSubmitted;
        };
        if !lease.current() {
            return Outcome::NotSubmitted;
        }
        let (target, opcode, text) = match self
            .friend_accepts
            .admit_reply(&self.expected_account, &intent, now)
        {
            Ok(value) => value,
            Err(outcome) => return outcome,
        };
        let Ok(state) = self.client.export_account_state() else {
            return Outcome::NotSubmitted;
        };
        let Ok(rpc) = crate::friend_inbox::verify_user_rpc(&state, &target, opcode, &text) else {
            return Outcome::NotSubmitted;
        };
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(28),
            self.client.contact_rpc_raw_guarded(&rpc, move || {
                if lease.current() && authorized.load(Ordering::Acquire) {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Friend reply authorization ended")
                        .context(NativeRequestNotSubmitted))
                }
            }),
        )
        .await;
        match result {
            Ok(Ok(raw)) => match wechat_protocol::decode_contact_request(&raw) {
                Ok(reply) if reply.service_code == 0 => Outcome::Accepted,
                Ok(_) => Outcome::Rejected,
                Err(error) if wechat_protocol::ServiceRejected::find(&error).is_some() => {
                    Outcome::Rejected
                }
                Err(_) => Outcome::NeedsReview,
            },
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => Outcome::NotSubmitted,
            Ok(Err(error)) if is_session_rejected(&error) => Outcome::AuthorizationEnded,
            Ok(Err(error)) if wechat_protocol::ServiceRejected::find(&error).is_some() => {
                Outcome::Rejected
            }
            _ => Outcome::NeedsReview,
        }
    }

    /// Read the selected oversized forward from account transport, never a URL.
    pub(crate) async fn download_forwarded(
        &self,
        thread: &str,
        server_id: &str,
        packet: &[u8],
        authorized: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        use crate::forwarded_card::{request_for, Transfer, MAX_CHUNKS};

        self.ensure_identity()?;
        let mut request = request_for(packet, &self.expected_account, thread, server_id)
            .ok_or(SessionError::InvalidPage)?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || lease.current() && authorized.load(Ordering::Acquire);
        tokio::time::timeout(std::time::Duration::from_secs(45), async {
            let mut transfer = Transfer::default();
            for _ in 0..MAX_CHUNKS {
                if !current() {
                    return Err(SessionError::Terminal);
                }
                let guard = current.clone();
                let reply = self
                    .client
                    .download_app_attach_chunk_guarded(&request, move || {
                        anyhow::ensure!(guard(), "Forwarded record authorization ended");
                        Ok(())
                    })
                    .await
                    .map_err(classify)?;
                if !current() {
                    return Err(SessionError::Terminal);
                }
                if transfer
                    .take(&mut request, reply)
                    .ok_or(SessionError::InvalidPage)?
                {
                    return transfer.finish().ok_or(SessionError::MediaUnavailable);
                }
            }
            Err(SessionError::MediaUnavailable)
        })
        .await
        .map_err(|_| SessionError::TransportUnavailable)?
    }

    /// Read one protected type-40 stub on the existing account transport.
    pub(crate) async fn expand_big_xml(
        &self,
        thread: &str,
        server: &str,
        packet: &[u8],
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        use crate::forwarded_card::{self, Transfer, MAX_CHUNKS, MAX_PACKET};
        self.ensure_identity()?;
        if packet.is_empty() || packet.len() > MAX_PACKET {
            return Err(SessionError::InvalidPage);
        }
        let message = wire::decode_add_message(packet, &self.expected_account)
            .map_err(|_| SessionError::InvalidPage)?;
        if message.peer != thread || message.server_message_id.as_deref() != Some(server) {
            return Err(SessionError::AccountMismatch);
        }
        let (mut request, expected) =
            forwarded_card::expansion_request(&message, &self.expected_account)
                .ok_or(SessionError::InvalidPage)?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        tokio::time::timeout(std::time::Duration::from_secs(30), async {
            let mut transfer = Transfer::default();
            for _ in 0..MAX_CHUNKS {
                if !current() {
                    return Err(SessionError::Terminal);
                }
                let permit = current.clone();
                let reply = self
                    .client
                    .download_app_attach_chunk_guarded(&request, move || {
                        anyhow::ensure!(permit(), "Card expansion scope ended");
                        Ok(())
                    })
                    .await
                    .map_err(classify)?;
                if !current() {
                    return Err(SessionError::Terminal);
                }
                if transfer
                    .take(&mut request, reply)
                    .ok_or(SessionError::InvalidPage)?
                {
                    let bytes = transfer.assemble().ok_or(SessionError::InvalidPage)?;
                    return forwarded_card::expanded_message(
                        &message,
                        &self.expected_account,
                        expected,
                        &bytes,
                    )
                    .ok_or(SessionError::MediaUnavailable);
                }
            }
            Err(SessionError::MediaUnavailable)
        })
        .await
        .map_err(|_| SessionError::TransportUnavailable)?
    }

    /// Fetch one verified file; the untrusted card can never supply a URL.
    pub(crate) async fn download_file(
        &self,
        thread: &str,
        id: &str,
        packet: &[u8],
        authorized: Arc<AtomicBool>,
    ) -> Result<Vec<u8>, SessionError> {
        self.ensure_identity()?;
        let descriptor = attachments::descriptor_for(packet, &self.expected_account, thread, id)
            .ok_or(SessionError::InvalidPage)?;
        if descriptor
            .expected_bytes
            .is_none_or(|size| size > attachments::MAX_BYTES as u64)
        {
            return Err(SessionError::MediaUnavailable);
        }
        let downloaded = self.read_cdn_media(&descriptor, authorized).await?;
        attachments::verified(downloaded, &descriptor).ok_or(SessionError::MediaUnavailable)
    }

    /// Fetch on the upstream ordinary or large-file route, without handing
    /// plaintext to the app until it is fully checked on a private descriptor.
    pub(crate) async fn download_file_into(
        &self,
        thread: &str,
        id: &str,
        packet: &[u8],
        file: std::fs::File,
        authorized: Arc<AtomicBool>,
        transfer_allowed: Arc<AtomicBool>,
    ) -> Result<wechat_protocol::media::DownloadReceipt, SessionError> {
        self.ensure_identity()?;
        let plan = attachments::plan_for(packet, &self.expected_account, thread, id)
            .ok_or(SessionError::InvalidPage)?;
        self.receive_media_into(
            &plan,
            file,
            authorized,
            transfer_allowed,
            ReceivedMedia::File,
        )
        .await
        .map(|(receipt, _)| receipt)
    }

    pub(crate) async fn download_video_into(
        &self,
        locator: (&str, &str, videos::CopyKind, &[u8]),
        standard_cap: Option<u64>,
        file: std::fs::File,
        authorized: Arc<AtomicBool>,
        transfer_allowed: Arc<AtomicBool>,
    ) -> Result<(wechat_protocol::media::DownloadReceipt, &'static str), SessionError> {
        self.ensure_identity()?;
        let (thread, id, copy, packet) = locator;
        let mut plan = videos::plan_for(packet, &self.expected_account, thread, id, copy)
            .ok_or(SessionError::InvalidPage)?;
        let representation_cap =
            videos::permit_standard_representation(&mut plan, copy, standard_cap);
        let (receipt, kind) = self
            .receive_media_into(
                &plan,
                file,
                authorized,
                transfer_allowed,
                ReceivedMedia::Video { representation_cap },
            )
            .await?;
        Ok((receipt, kind.ok_or(SessionError::MediaUnavailable)?))
    }

    pub(crate) async fn download_original_picture_into(
        &self,
        locator: (&str, &str, &[u8]),
        file: std::fs::File,
        authorized: Arc<AtomicBool>,
        transfer_allowed: Arc<AtomicBool>,
    ) -> Result<(wechat_protocol::media::DownloadReceipt, &'static str), SessionError> {
        self.ensure_identity()?;
        let (thread, id, packet) = locator;
        let plan = pictures::original_plan(packet, &self.expected_account, thread, id)
            .ok_or(SessionError::InvalidPage)?;
        let (receipt, kind) = self
            .receive_media_into(
                &plan,
                file,
                authorized,
                transfer_allowed,
                ReceivedMedia::OriginalPicture,
            )
            .await?;
        Ok((receipt, kind.ok_or(SessionError::MediaUnavailable)?))
    }

    pub(crate) async fn download_forward_standard_into(
        &self,
        locator: (&str, &str, &[u8]),
        file: std::fs::File,
        authorized: Arc<AtomicBool>,
        transfer_allowed: Arc<AtomicBool>,
    ) -> Result<(wechat_protocol::media::DownloadReceipt, &'static str), SessionError> {
        self.ensure_identity()?;
        let (thread, id, packet) = locator;
        let plan = pictures::plan_for(
            packet,
            &self.expected_account,
            thread,
            id,
            pictures::Variant::Standard,
        )
        .ok_or(SessionError::InvalidPage)?;
        let (receipt, format) = self
            .receive_media_into(
                &plan,
                file,
                authorized,
                transfer_allowed,
                ReceivedMedia::ForwardStandardPicture,
            )
            .await?;
        Ok((receipt, format.ok_or(SessionError::MediaUnavailable)?))
    }

    pub(crate) async fn download_transcoded_picture_into(
        &self,
        locator: (&str, &str, &[u8]),
        file: std::fs::File,
        authorized: Arc<AtomicBool>,
        transfer_allowed: Arc<AtomicBool>,
    ) -> Result<(wechat_protocol::media::DownloadReceipt, &'static str), SessionError> {
        self.ensure_identity()?;
        let (thread, id, packet) = locator;
        let mut plan = pictures::original_plan(packet, &self.expected_account, thread, id)
            .ok_or(SessionError::InvalidPage)?;
        let attachments::DownloadPlan::Cdn(ref mut descriptor) = plan else {
            return Err(SessionError::MediaUnavailable);
        };
        descriptor.strict_size = false;
        let (receipt, kind) = self
            .receive_media_into(
                &plan,
                file,
                authorized,
                transfer_allowed,
                ReceivedMedia::TranscodedPicture,
            )
            .await?;
        Ok((receipt, kind.ok_or(SessionError::MediaUnavailable)?))
    }

    async fn receive_media_into(
        &self,
        plan: &attachments::DownloadPlan,
        file: std::fs::File,
        authorized: Arc<AtomicBool>,
        transfer_allowed: Arc<AtomicBool>,
        media: ReceivedMedia,
    ) -> Result<
        (
            wechat_protocol::media::DownloadReceipt,
            Option<&'static str>,
        ),
        SessionError,
    > {
        use attachments::DownloadPlan;
        use std::time::Duration;
        use wechat_protocol::media::{
            fetch_tp_media_to_async, LargeCdnRoute, MediaDescriptor, MediaQuality,
            TpMediaDescriptor, MAX_CDN_TRANSFER_BYTES,
        };
        let expected = plan.expected_bytes();
        let limit = match (expected, media) {
            (
                _,
                ReceivedMedia::Video {
                    representation_cap: Some(cap),
                },
            ) => cap,
            (_, ReceivedMedia::TranscodedPicture) => MAX_CDN_TRANSFER_BYTES as u64,
            (Some(n), _) => n,
            (None, ReceivedMedia::ForwardStandardPicture) => pictures::MAX_SOURCE as u64,
            (None, ReceivedMedia::OriginalPicture) => MAX_CDN_TRANSFER_BYTES as u64,
            (None, _) => return Err(SessionError::InvalidPage),
        };
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current()
                && authorized.load(Ordering::Acquire)
                && transfer_allowed.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let mut sink = crate::attachment_sink::AttachmentSink::new(file, limit)
            .map_err(|_| SessionError::MediaStorage)?;
        enum Route<'a> {
            Cdn(BoundCdn, &'a MediaDescriptor),
            Tp(&'a TpMediaDescriptor),
        }
        let route = match plan {
            DownloadPlan::Cdn(descriptor) => {
                let bootstrap_scope = current.clone();
                let config = tokio::time::timeout(Duration::from_secs(20), async {
                    let check = move || {
                        anyhow::ensure!(bootstrap_scope(), "Attachment scope ended");
                        Ok(())
                    };
                    let large_route = if descriptor.quality == MediaQuality::LargeFile {
                        Some(LargeCdnRoute::Download)
                    } else {
                        videos::cdn_route(descriptor)
                    };
                    if let Some(route) = large_route {
                        self.client.large_cdn_config_guarded(route, check).await
                    } else {
                        self.client.cdn_config_guarded(check).await
                    }
                })
                .await
                .map_err(|_| SessionError::MediaTimeout)?
                .map_err(classify_media_error)?;
                let cdn = self
                    .bind_cdn(config, Duration::from_secs(25))
                    .map_err(|_| SessionError::MediaUnavailable)?;
                Route::Cdn(cdn, descriptor)
            }
            DownloadPlan::Tp(descriptor) => Route::Tp(descriptor),
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let cap = (limit / 16 + 1) * 16;
        let transfer = async {
            let progress = |position, total: Option<u64>| {
                anyhow::ensure!(current(), "Attachment scope ended");
                anyhow::ensure!(
                    position <= cap && total.is_none_or(|value| value <= cap),
                    "Attachment exceeds approved length bound"
                );
                Ok(())
            };
            let http = self.transport.http.as_ref();
            let clock = self.transport.clock.as_ref();
            let receipt = match route {
                Route::Cdn(cdn, desc) => cdn
                    .download_to_with_progress_async(
                        desc,
                        cdn.http.as_ref(),
                        clock,
                        progress,
                        &mut sink,
                    )
                    .await
                    .map_err(classify_media_error)?,
                Route::Tp(desc) => fetch_tp_media_to_async(desc, http, clock, progress, &mut sink)
                    .await
                    .map_err(classify_media_error)?,
            };
            if !current() {
                return Err(SessionError::Terminal);
            }
            let verified = match media {
                ReceivedMedia::File => plan.verifies(&receipt),
                ReceivedMedia::Video { .. } => videos::verifies(&receipt, plan),
                ReceivedMedia::ForwardStandardPicture => {
                    pictures::verifies_forward_standard(&receipt, plan)
                }
                ReceivedMedia::OriginalPicture => pictures::verifies_original(&receipt, plan),
                ReceivedMedia::TranscodedPicture => pictures::verifies_transcoded(&receipt),
            };
            if !verified {
                return Err(SessionError::MediaIntegrity);
            }
            if expected.is_none()
                || matches!(
                    media,
                    ReceivedMedia::Video {
                        representation_cap: Some(_)
                    } | ReceivedMedia::TranscodedPicture
                )
            {
                sink.finish_received(receipt.byte_length)
                    .await
                    .map_err(|_| SessionError::MediaStorage)?;
            } else {
                sink.finish()
                    .await
                    .map_err(|_| SessionError::MediaStorage)?;
            }
            let media_type = match media {
                ReceivedMedia::Video { .. } => match sink
                    .inspect_movie(receipt.byte_length)
                    .await
                    .map_err(|_| SessionError::MediaFormat)?
                {
                    "video/mp4" => Some("mp4"),
                    "video/quicktime" => Some("mov"),
                    _ => return Err(SessionError::MediaFormat),
                },
                ReceivedMedia::OriginalPicture | ReceivedMedia::ForwardStandardPicture => Some(
                    sink.inspect_original_picture(receipt.byte_length)
                        .await
                        .map_err(|_| SessionError::MediaFormat)?,
                ),
                ReceivedMedia::TranscodedPicture => {
                    if sink
                        .inspect_original_picture(receipt.byte_length)
                        .await
                        .map_err(|_| SessionError::MediaFormat)?
                        != "jpg"
                    {
                        return Err(SessionError::MediaFormat);
                    }
                    Some("jpg")
                }
                ReceivedMedia::File => None,
            };
            if !current() {
                return Err(SessionError::Terminal);
            }
            Ok((receipt, media_type))
        };
        match tokio::time::timeout(Duration::from_secs(120 + limit / (512 * 1024)), transfer).await
        {
            Ok(Ok(receipt)) => Ok(receipt),
            other => {
                sink.discard().await;
                if !current() {
                    Err(SessionError::Terminal)
                } else {
                    other.unwrap_or(Err(SessionError::MediaTimeout))
                }
            }
        }
    }

    pub(crate) async fn channels_cover(
        &self,
        media: (&str, &str, &[u8]),
        transport: &crate::native_transport::ChannelsCoverHttp,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<Vec<u8>, SessionError> {
        self.ensure_identity()?;
        let (thread, id, packet) = media;
        let sources =
            crate::channels_playback::covers_for(packet, &self.expected_account, thread, id)
                .ok_or(SessionError::InvalidPage)?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        Self::verified_channel_cover(sources, transport, current).await
    }

    async fn verified_channel_cover(
        sources: Vec<String>,
        transport: &crate::native_transport::ChannelsCoverHttp,
        current: impl Fn() -> bool,
    ) -> Result<Vec<u8>, SessionError> {
        let source = sources
            .into_iter()
            .find(|source| transport.permits(source))
            .ok_or(SessionError::MediaUnavailable)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let bytes = tokio::select! {
            response = wechat_protocol::media::fetch_link_thumbnail_async(&source, transport, |_, _| {
                anyhow::ensure!(current(), "Cover scope ended");
                Ok(())
            }) => response.map_err(|_| SessionError::MediaUnavailable)?,
            () = async {
                while current() { tokio::time::sleep(std::time::Duration::from_millis(60)).await; }
            } => return Err(SessionError::Terminal),
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        crate::pictures::channels_cover_thumbnail(&bytes)
            .filter(|_| current())
            .ok_or(SessionError::MediaUnavailable)
    }

    pub(crate) async fn download_channels(
        &self,
        thread: &str,
        server_id: &str,
        packet: &[u8],
        allowed: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
        progress: Arc<AtomicU64>,
    ) -> Result<Vec<u8>, SessionError> {
        self.ensure_identity()?;
        if !allowed.load(Ordering::Acquire) || !transfer.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        let post =
            crate::channels_playback::post_for(packet, &self.expected_account, thread, server_id)
                .ok_or(SessionError::InvalidPage)?;
        let lease = self.client.account_lease().map_err(classify)?;
        let fence = move || {
            anyhow::ensure!(
                lease.current()
                    && allowed.load(Ordering::Acquire)
                    && transfer.load(Ordering::Acquire),
                "Channels scope ended"
            );
            Ok(())
        };
        let watch = fence.clone();
        let fetch = async {
            let cap = crate::channels_playback::MAX_BYTES;
            let video = crate::channels_playback::resolve_video(
                &self.channel_tickets,
                &self.client,
                &self.rpc,
                &post,
                &fence,
            )
            .await?;
            let bytes = video
                .fetch(cap, self.transport.http.as_ref(), |bytes, _| {
                    fence()?;
                    progress.store(bytes, Ordering::Release);
                    Ok(())
                })
                .await?;
            fence()?;
            Ok::<_, anyhow::Error>(bytes)
        };
        let fetched = tokio::select! {
            biased;
            _ = async {
                while watch().is_ok() {
                    tokio::time::sleep(std::time::Duration::from_millis(60)).await;
                }
            } => return Err(SessionError::Terminal),
            result = tokio::time::timeout(std::time::Duration::from_secs(90), fetch) =>
                result.map_err(|_| SessionError::TransportUnavailable)?.map_err(classify)?,
        };
        fence().map_err(|_| SessionError::Terminal)?;
        crate::channels_playback::verified(fetched).ok_or(SessionError::MediaUnavailable)
    }

    pub(crate) async fn download_channels_to_sink(
        &self,
        thread: &str,
        server_id: &str,
        packet: &[u8],
        sink: &mut crate::attachment_sink::AttachmentSink,
        allowed: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
        progress: Arc<AtomicU64>,
    ) -> Result<(u64, String), SessionError> {
        self.ensure_identity()?;
        if !allowed.load(Ordering::Acquire) || !transfer.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        let post =
            crate::channels_playback::post_for(packet, &self.expected_account, thread, server_id)
                .ok_or(SessionError::InvalidPage)?;
        let lease = self.client.account_lease().map_err(classify)?;
        let fence = move || {
            anyhow::ensure!(
                lease.current()
                    && allowed.load(Ordering::Acquire)
                    && transfer.load(Ordering::Acquire),
                "Channels scope ended"
            );
            Ok(())
        };
        self.download_channels_post(post, sink, fence, progress)
            .await
    }

    async fn download_channels_post(
        &self,
        post: wechat_protocol::ChannelsPost,
        sink: &mut crate::attachment_sink::AttachmentSink,
        fence: impl Fn() -> anyhow::Result<()> + Send + Clone,
        progress: Arc<AtomicU64>,
    ) -> Result<(u64, String), SessionError> {
        fence().map_err(|_| SessionError::Terminal)?;
        let watch = fence.clone();
        let resolve = crate::channels_playback::resolve_video(
            &self.channel_tickets,
            &self.client,
            &self.rpc,
            &post,
            &fence,
        );
        let video = tokio::select! {
            biased;
            _ = async {
                while watch().is_ok() {
                    tokio::time::sleep(std::time::Duration::from_millis(60)).await;
                }
            } => return Err(SessionError::Terminal),
            result = tokio::time::timeout(std::time::Duration::from_secs(60), resolve) =>
                result.map_err(|_| SessionError::TransportUnavailable)?.map_err(classify)?,
        };
        let std_file = sink
            .clone_std_file_for_streaming()
            .await
            .map_err(|_| SessionError::MediaStorage)?;
        let stream_fut = wechat_ext_compat::channels_ext::stream_channels_video_to_file_async(
            &video,
            crate::channels_playback::MAX_BYTES,
            self.transport.http.as_ref(),
            std_file,
            |bytes, _| {
                fence()?;
                progress.store(bytes, Ordering::Release);
                Ok(())
            },
        );
        let outcome = tokio::select! {
            biased;
            _ = async {
                while watch().is_ok() {
                    tokio::time::sleep(std::time::Duration::from_millis(60)).await;
                }
            } => Err(SessionError::Terminal),
            result = tokio::time::timeout(std::time::Duration::from_secs(300), stream_fut) =>
                result.map_err(|_| SessionError::TransportUnavailable)?.map_err(classify),
        };
        let (length, sha) = match outcome {
            Ok(receipt) if watch().is_ok() => receipt,
            Ok(_) => {
                sink.discard().await;
                return Err(SessionError::Terminal);
            }
            Err(err) => {
                sink.discard().await;
                return Err(err);
            }
        };
        if sink.confirm_streamed(length).await.is_err() {
            sink.discard().await;
            return Err(SessionError::MediaStorage);
        }
        Ok((length, sha))
    }

    pub(crate) async fn download_video(
        &self,
        thread: &str,
        id: &str,
        copy: videos::CopyKind,
        packet: &[u8],
        authorized: Arc<AtomicBool>,
    ) -> Result<Vec<u8>, SessionError> {
        self.ensure_identity()?;
        let descriptor = videos::descriptor_for(packet, &self.expected_account, thread, id, copy)
            .ok_or(SessionError::InvalidPage)?;
        let downloaded = self.read_cdn_media(&descriptor, authorized).await?;
        videos::verified(downloaded, &descriptor).ok_or(SessionError::MediaUnavailable)
    }

    pub(crate) async fn sticker_library(
        &mut self,
        command: crate::sticker_library::Command,
        authorized: Arc<AtomicBool>,
        foreground: Option<Arc<AtomicBool>>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current()
                && foreground
                    .as_ref()
                    .is_none_or(|scope| scope.load(Ordering::Acquire))
        };
        let permit = current.clone();
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(55),
            self.sticker_library.request(
                &self.client,
                &self.transport,
                &self.expected_account,
                command,
                authorized.clone(),
                permit,
            ),
        )
        .await
        .map_err(|_| SessionError::TransportUnavailable)?
        .map_err(|error| {
            let rejection = classify_sticker_library(error);
            if matches!(rejection, SessionError::StickerLibraryRejected(_))
                && (!authorized.load(Ordering::Acquire) || !current())
            {
                return SessionError::Terminal;
            }
            rejection
        })?;
        self.ensure_identity()?;
        if !authorized.load(Ordering::Acquire) || !current() {
            return Err(SessionError::Terminal);
        }
        Ok(result)
    }

    pub(crate) async fn save_prepared_sticker(
        &mut self,
        operation: &str,
        digest: &str,
        gif: &[u8],
        authorized: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        let permit = move || lease.current() && authorized.load(Ordering::Acquire);
        let value = tokio::time::timeout(
            std::time::Duration::from_secs(65),
            self.sticker_library.save_prepared(
                &self.client,
                operation,
                digest,
                gif,
                permit.clone(),
            ),
        )
        .await
        .map_err(|_| SessionError::TransportUnavailable)?;
        if !permit() {
            return Err(SessionError::Terminal);
        }
        Ok(value)
    }

    pub(crate) async fn sticker_pack_archive(
        &mut self,
        request: crate::pack_archive::Download,
        authorized: Arc<AtomicBool>,
    ) -> Result<Vec<u8>, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        let permit = move || lease.current() && authorized.load(Ordering::Acquire);
        if !permit() {
            return Err(SessionError::Terminal);
        }
        tokio::time::timeout(
            std::time::Duration::from_secs(100),
            self.sticker_library.download_archive(
                &self.client,
                &self.transport,
                &self.expected_account,
                request,
                self.direct_cdn.is_some(),
                permit,
            ),
        )
        .await
        .map_err(|_| SessionError::TransportUnavailable)?
        .map_err(|_| SessionError::MediaUnavailable)
    }

    pub(crate) fn prepare_library_asset(
        &self,
        asset: crate::sticker_library::Asset,
    ) -> Result<crate::sticker_library::PreparedLibraryAsset, SessionError> {
        self.ensure_identity()?;
        self.client.account_lease().map_err(classify)?;
        self.sticker_library
            .prepare_asset(&self.client, &self.transport, asset)
            .map_err(|_| SessionError::MediaUnavailable)
    }

    pub(crate) async fn download_sticker(
        &self,
        thread: &str,
        id: &str,
        packet: &[u8],
        authorized: Arc<AtomicBool>,
        transfer_allowed: Arc<AtomicBool>,
        reservation: Option<u64>,
        (preview_only, recover_length): (bool, bool),
        trace: &stickers::ReadTrace,
    ) -> Result<Vec<u8>, stickers::ReadError> {
        use stickers::ReadError;
        self.ensure_identity().map_err(|_| ReadError::NoSource)?;
        let lease = self
            .client
            .account_lease()
            .map_err(|_| ReadError::Cancelled)?;
        let current = move || {
            lease.current()
                && authorized.load(Ordering::Acquire)
                && transfer_allowed.load(Ordering::Acquire)
        };
        if !current() {
            return Err(ReadError::Cancelled);
        }

        let operation = async {
            if recover_length && (!preview_only || reservation.is_none()) {
                return Err(ReadError::NoSource);
            }
            if !preview_only {
                let originals = stickers::original_for(packet, &self.expected_account, thread, id)
                    .ok_or(ReadError::NoSource)?;
                if reservation.is_some_and(|n| n == 0 || n != originals.bounded_reservation(n)) {
                    return Err(ReadError::NoSource);
                }
                return originals
                    .download_budgeted(
                        &*self.transport.http,
                        &*self.transport.clock,
                        &current,
                        Some(trace),
                        reservation,
                    )
                    .await;
            }
            let thumbs = stickers::scoped_thumbnails(
                packet,
                &self.expected_account,
                thread,
                id,
                recover_length,
            )
            .ok_or(ReadError::NoSource)?;
            if reservation.is_some_and(|n| n == 0 || n != thumbs.bounded_reservation(n)) {
                return Err(ReadError::NoSource);
            }
            let mut budget = reservation.unwrap_or_else(|| thumbs.reservation());
            let mut failure = ReadError::NoSource;
            if let Some((descriptor, cost)) = thumbs
                .cdn
                .as_ref()
                .zip(thumbs.cdn_budget())
                .filter(|(_, n)| *n <= budget)
            {
                budget -= cost;
                let fetch = async {
                    let allowed = current.clone();
                    let config = self
                        .client
                        .cdn_config_guarded(move || {
                            anyhow::ensure!(allowed(), "Sticker preview cancelled");
                            Ok(())
                        })
                        .await
                        .map_err(|error| stickers::transport_error(&error))?;
                    if !current() {
                        return Err(ReadError::Cancelled);
                    }
                    let cdn = self
                        .bind_cdn(config, std::time::Duration::from_secs(10))
                        .map_err(|error| stickers::transport_error(&error))?;
                    download_sticker_cdn_preview(
                        &cdn,
                        descriptor,
                        &*self.transport.clock,
                        &current,
                        trace,
                    )
                    .await
                };
                match tokio::time::timeout(std::time::Duration::from_secs(19), fetch).await {
                    Ok(Ok(bytes)) => return Ok(bytes),
                    Ok(Err(ReadError::Cancelled)) => return Err(ReadError::Cancelled),
                    Ok(Err(issue)) => failure = issue,
                    Err(_) => failure = ReadError::Timeout,
                }
            }
            if !current() {
                return Err(ReadError::Cancelled);
            }
            thumbs
                .fallback_preview(
                    &*self.transport.http,
                    &*self.transport.clock,
                    &current,
                    Some(trace),
                    failure,
                    budget,
                )
                .await
        };
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(55),
            stickers::STICKER_READ_SCOPE.scope(Arc::new(current.clone()), operation),
        )
        .await
        .unwrap_or(Err(ReadError::Timeout));
        if current() {
            result
        } else {
            Err(ReadError::Cancelled)
        }
    }

    pub(crate) async fn submit_sticker_once(
        &mut self,
        intent: PersistedText<'_>,
        gif: &[u8],
        authorized: Arc<AtomicBool>,
        foreground: Option<&crate::foreground_push::Foreground>,
    ) -> TextOutcome {
        self.submit_sticker_with_quote(intent, gif, authorized, foreground, None)
            .await
    }

    pub(crate) async fn submit_sticker_with_quote(
        &mut self,
        intent: PersistedText<'_>,
        gif: &[u8],
        authorized: Arc<AtomicBool>,
        foreground: Option<&crate::foreground_push::Foreground>,
        quote: Option<wechat_protocol::media_send::MediaQuote>,
    ) -> TextOutcome {
        if self.ensure_identity().is_err()
            || !intent.valid_for(&self.expected_account)
            || !intent.mentions.is_empty()
            || !authorized.load(Ordering::Acquire)
        {
            return TextOutcome::NotSubmitted;
        }
        if self.attempted_send.contains(&intent.client_id) {
            return TextOutcome::NeedsReview;
        }
        if self.attempted_send.len() >= 8_000 || !stickers::valid_image(gif, true) {
            return TextOutcome::NotSubmitted;
        }
        let Ok(lease) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        if !lease.current() || !authorized.load(Ordering::Acquire) {
            return TextOutcome::NotSubmitted;
        }
        let client_id = format!("aw_{}", intent.operation_id.replace('-', ""));
        self.attempted_send.insert(intent.client_id);
        if let Some(foreground) = foreground {
            if let Some(outcome) = foreground
                .send_sticker_with_quote(intent.recipient, &client_id, gif, quote.clone())
                .await
            {
                return outcome;
            }
        }
        if !lease.current() || !authorized.load(Ordering::Acquire) {
            return TextOutcome::NotSubmitted;
        }
        match tokio::time::timeout(
            std::time::Duration::from_secs(60),
            self.client.send_sticker_with_quote_guarded(
                intent.recipient,
                &client_id,
                gif,
                quote,
                move || {
                    anyhow::ensure!(
                        lease.current() && authorized.load(Ordering::Acquire),
                        "Sticker send authorization ended"
                    );
                    Ok(())
                },
            ),
        )
        .await
        {
            Ok(Ok(server_id)) => TextOutcome::Accepted { server_id },
            Ok(Err(error)) if error.is::<wechat_protocol::NativeRequestNotSubmitted>() => {
                TextOutcome::NotSubmitted
            }
            _ => TextOutcome::NeedsReview,
        }
    }

    /// Resolve only the voice note identified in this authenticated inbox.
    /// Inline bytes take precedence; CDN failure may fall back to the upstream
    /// authenticated range API, not to any URL embedded in the message.
    pub(crate) async fn download_voice(
        &self,
        thread: &str,
        id: &str,
        packet: &[u8],
        authorized: Arc<AtomicBool>,
        transfer_allowed: Arc<AtomicBool>,
        options: voices::DownloadOptions,
    ) -> Result<Vec<u8>, SessionError> {
        use std::time::Duration;
        let voices::DownloadOptions {
            reservation,
            preserve_encoded,
        } = options;
        self.ensure_identity()?;
        let note = voices::offered(packet, &self.expected_account, thread, id)
            .ok_or(SessionError::InvalidPage)?;
        let source_limit = match reservation {
            Some(limit) if note.prefetch_reservation() == Some(limit) => limit as usize,
            Some(_) => return Err(SessionError::InvalidPage),
            None => voices::MAX_ENCODED,
        };
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current()
                && authorized.load(Ordering::Acquire)
                && transfer_allowed.load(Ordering::Acquire)
        };
        fn check(scope: impl Fn() -> bool) -> anyhow::Result<()> {
            anyhow::ensure!(scope(), "Voice transfer authorization ended");
            Ok(())
        }
        let verified = |bytes: &[u8]| {
            let decoded = voices::to_wav(bytes)?;
            Some(if preserve_encoded {
                bytes.to_vec()
            } else {
                decoded
            })
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        if let Some(output) = note
            .inline
            .as_deref()
            .filter(|bytes| bytes.len() <= source_limit)
            .and_then(verified)
        {
            return current().then_some(output).ok_or(SessionError::Terminal);
        }
        let payload = async {
            if let Some(descriptor) = note.cdn {
                let before = current.clone();
                let config = tokio::time::timeout(
                    Duration::from_secs(12),
                    self.client.cdn_config_guarded(move || check(before)),
                )
                .await;
                if !current() {
                    return Err(SessionError::Terminal);
                }
                if matches!(&config, Ok(Err(error)) if is_session_rejected(error)) {
                    return Err(SessionError::ServiceRequiresApproval);
                }
                let config = match config {
                    Ok(Ok(config)) => Some(config),
                    Err(_) if reservation.is_some() => return Err(SessionError::MediaTimeout),
                    Ok(Err(error)) if reservation.is_some() => {
                        return Err(classify_media_error(error))
                    }
                    _ => None,
                };
                if let Some(config) = config {
                    if let Ok(cdn) = self.bind_cdn(config, Duration::from_secs(8)) {
                        let bounded = PrefetchHttp::new(cdn.http.as_ref(), source_limit as u64);
                        let http: &dyn wechat_protocol::transport::HttpTransport =
                            if reservation.is_some() {
                                &bounded
                            } else {
                                cdn.http.as_ref()
                            };
                        let cdn_result = tokio::time::timeout(
                            Duration::from_secs(40),
                            cdn.download_voice_with_progress_async(
                                &descriptor,
                                http,
                                &*self.transport.clock,
                                |position, total| {
                                    let limit = (source_limit as u64 / 16 + 1) * 16;
                                    anyhow::ensure!(
                                        current()
                                            && position <= limit
                                            && total.is_none_or(|n| n <= limit),
                                        "Voice was revoked or crossed the size bound"
                                    );
                                    Ok(())
                                },
                            ),
                        )
                        .await;
                        if matches!(&cdn_result, Ok(Err(error)) if is_session_rejected(error)) {
                            return Err(SessionError::ServiceRequiresApproval);
                        }
                        let failure = match cdn_result {
                            Ok(Ok(encoded)) => {
                                if let Some(output) = (encoded.len() <= source_limit)
                                    .then(|| verified(&encoded))
                                    .flatten()
                                {
                                    return current()
                                        .then_some(output)
                                        .ok_or(SessionError::Terminal);
                                }
                                SessionError::MediaFormat
                            }
                            Ok(Err(error)) => classify_media_error(error),
                            Err(_) => SessionError::MediaTimeout,
                        };
                        if reservation.is_some() {
                            return Err(failure);
                        }
                    }
                }
                // Do not spend another reservation on a second route. Manual
                // playback can still follow the upstream CDN/CGI fallback.
                if reservation.is_some() {
                    return Err(SessionError::MediaUnavailable);
                }
            }
            let total = note.length.ok_or(SessionError::MediaUnavailable)?;
            if total as usize > source_limit {
                return Err(SessionError::MediaUnavailable);
            }
            let server = id
                .parse::<u64>()
                .ok()
                .filter(|n| *n > 0)
                .ok_or(SessionError::InvalidPage)?;
            let mut offset = 0;
            let mut audio = Vec::with_capacity(total as usize);
            for _ in 0..voices::MAX_CHUNKS {
                if !current() {
                    return Err(SessionError::Terminal);
                }
                let before = current.clone();
                let chunk = self
                    .client
                    .download_voice_chunk_guarded(server, total, offset, move || check(before))
                    .await
                    .map_err(classify_media_error)?;
                if !chunk.offset_matches
                    || chunk.offset != offset
                    || chunk.bytes.is_empty()
                    || chunk.next_offset
                        != offset.checked_add(chunk.bytes.len() as u32).unwrap_or(0)
                    || chunk.next_offset as usize > source_limit
                {
                    return Err(SessionError::MediaUnavailable);
                }
                offset = chunk.next_offset;
                audio.extend_from_slice(&chunk.bytes);
                if chunk.complete && offset >= total {
                    if !current() {
                        return Err(SessionError::Terminal);
                    }
                    return verified(&audio).ok_or(SessionError::MediaFormat);
                }
            }
            Err(SessionError::MediaUnavailable)
        };
        let output = tokio::time::timeout(Duration::from_secs(120), payload)
            .await
            .map_err(|_| SessionError::TransportUnavailable)??;
        current().then_some(output).ok_or(SessionError::Terminal)
    }

    pub(crate) async fn submit_voice_once(
        &mut self,
        intent: PersistedText<'_>,
        pcm: &[u8],
        authorized: Arc<AtomicBool>,
    ) -> TextOutcome {
        self.submit_voice_with_quote(intent, pcm, authorized, None)
            .await
    }

    pub(crate) async fn submit_voice_with_quote(
        &mut self,
        intent: PersistedText<'_>,
        pcm: &[u8],
        authorized: Arc<AtomicBool>,
        quote: Option<wechat_protocol::media_send::MediaQuote>,
    ) -> TextOutcome {
        use std::time::Duration;
        if self.ensure_identity().is_err()
            || !intent.valid_for(&self.expected_account)
            || !intent.mentions.is_empty()
            || !authorized.load(Ordering::Acquire)
        {
            return TextOutcome::NotSubmitted;
        }
        if self.attempted_send.contains(&intent.client_id) {
            return TextOutcome::NeedsReview;
        }
        if self.attempted_send.len() >= 8_000 {
            return TextOutcome::NotSubmitted;
        }
        let Some((encoded, duration_ms)) = voices::encode(pcm) else {
            return TextOutcome::NotSubmitted;
        };
        if wechat_protocol::clawbot::is_clawbot_chat(intent.recipient) {
            if quote.is_some() {
                return TextOutcome::NotSubmitted;
            }
            use wechat_protocol::media::{MediaQuality, PreparedUpload};
            let Ok(prepared) = PreparedUpload::prepare(
                &encoded,
                MediaQuality::Voice,
                "voice.silk",
                intent.recipient,
            ) else {
                return TextOutcome::NotSubmitted;
            };
            let Ok(lease) = self.client.account_lease() else {
                return TextOutcome::NotSubmitted;
            };
            let current = || lease.current() && authorized.load(Ordering::Acquire);
            if !current() {
                return TextOutcome::NotSubmitted;
            }
            let client_id = format!("aw_{}", intent.operation_id.replace('-', ""));
            let Ok(Ok(config)) =
                tokio::time::timeout(Duration::from_secs(15), self.client.cdn_config()).await
            else {
                return TextOutcome::NotSubmitted;
            };
            let Ok(cdn) = self.bind_cdn(config, Duration::from_secs(10)) else {
                return TextOutcome::NotSubmitted;
            };
            let limit = encoded.len() as u64 + 16;
            let fence = |position, total: Option<u64>| {
                anyhow::ensure!(current(), "Voice authorization ended");
                anyhow::ensure!(
                    position <= limit && total.is_none_or(|n| n <= limit),
                    "Invalid voice transfer size"
                );
                Ok(())
            };
            let Ok(Ok(upload)) = tokio::time::timeout(
                Duration::from_secs(40),
                cdn.upload_with_progress_async(
                    &prepared,
                    cdn.http.as_ref(),
                    &*self.transport.clock,
                    fence,
                ),
            )
            .await
            else {
                return TextOutcome::NotSubmitted;
            };
            if !current() {
                return TextOutcome::NotSubmitted;
            }
            self.attempted_send.insert(intent.client_id);
            let message = wechat_protocol::clawbot::ClawBotMessage::Voice {
                upload: Box::new(upload),
                duration_ms: duration_ms.max(1),
            };
            return match tokio::time::timeout(
                Duration::from_secs(40),
                self.client.send_clawbot_guarded(
                    intent.recipient,
                    &client_id,
                    message,
                    move || {
                        anyhow::ensure!(
                            lease.current() && authorized.load(Ordering::Acquire),
                            "Voice send authorization ended"
                        );
                        Ok(())
                    },
                ),
            )
            .await
            {
                Ok(reply) => classify_quote(reply),
                Err(_) => TextOutcome::NeedsReview,
            };
        }
        let Ok(lease) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        if !lease.current() || !authorized.load(Ordering::Acquire) {
            return TextOutcome::NotSubmitted;
        }
        // Unlike text, the upstream voice uploader requires a long client ID.
        let client_id = format!("aw_{}", intent.operation_id.replace('-', ""));
        self.attempted_send.insert(intent.client_id);
        match tokio::time::timeout(
            Duration::from_secs(40),
            self.client.send_voice_with_quote_guarded(
                intent.recipient,
                &client_id,
                intent.created_at,
                duration_ms,
                &encoded,
                quote,
                move || {
                    anyhow::ensure!(
                        lease.current() && authorized.load(Ordering::Acquire),
                        "Voice send authorization ended"
                    );
                    Ok(())
                },
            ),
        )
        .await
        {
            Ok(reply) => classify_quote(reply),
            Err(_) => TextOutcome::NeedsReview,
        }
    }

    async fn read_cdn_media(
        &self,
        descriptor: &wechat_protocol::media::MediaDescriptor,
        authorized: Arc<AtomicBool>,
    ) -> Result<wechat_protocol::media::DownloadedMedia, SessionError> {
        use std::time::Duration;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = || lease.current() && authorized.load(Ordering::Acquire);
        if !current() {
            return Err(SessionError::Terminal);
        }
        let config = tokio::time::timeout(Duration::from_secs(15), self.client.cdn_config())
            .await
            .map_err(|_| SessionError::TransportUnavailable)?
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let cdn = self
            .bind_cdn(config, Duration::from_secs(10))
            .map_err(|_| SessionError::MediaUnavailable)?;
        let limit = descriptor
            .expected_bytes
            .ok_or(SessionError::MediaUnavailable)?
            + 16;
        let downloaded = tokio::time::timeout(
            Duration::from_secs(45),
            cdn.download_with_progress_async(
                descriptor,
                cdn.http.as_ref(),
                &*self.transport.clock,
                |position, total| {
                    anyhow::ensure!(current(), "Media authorization ended");
                    anyhow::ensure!(
                        position <= limit && total.is_none_or(|n| n <= limit),
                        "Media exceeds advertised size"
                    );
                    Ok(())
                },
            ),
        )
        .await
        .map_err(|_| SessionError::TransportUnavailable)?
        .map_err(|_| SessionError::MediaUnavailable)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        Ok(downloaded)
    }

    /// A standard upload follows the upstream upload -> readback -> submit
    /// sequence. Only the final guarded RPC can create a chat message.
    pub(crate) async fn submit_file_once(
        &mut self,
        intent: PersistedText<'_>,
        name: &str,
        bytes: &[u8],
        authorized: Arc<AtomicBool>,
    ) -> TextOutcome {
        use std::time::Duration;
        use wechat_protocol::media::{MediaQuality, PreparedUpload};

        if self.ensure_identity().is_err()
            || !intent.valid_for(&self.expected_account)
            || !intent.mentions.is_empty()
            || !attachments::valid_name(name)
            || bytes.is_empty()
            || bytes.len() > attachments::MAX_BYTES
            || !authorized.load(Ordering::Acquire)
        {
            return TextOutcome::NotSubmitted;
        }
        if self.attempted_send.contains(&intent.client_id) {
            return TextOutcome::NeedsReview;
        }
        if self.attempted_send.len() >= 8_000 {
            return TextOutcome::NotSubmitted;
        }
        let Ok(prepared) =
            PreparedUpload::prepare(bytes, MediaQuality::File, name, intent.recipient)
        else {
            return TextOutcome::NotSubmitted;
        };
        let Ok(lease) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        let current = || lease.current() && authorized.load(Ordering::Acquire);
        if !current() {
            return TextOutcome::NotSubmitted;
        }
        self.attempted_send.insert(intent.client_id);
        let Ok(Ok(config)) =
            tokio::time::timeout(Duration::from_secs(15), self.client.cdn_config()).await
        else {
            return TextOutcome::NotSubmitted;
        };
        let Ok(cdn) = self.bind_cdn(config, Duration::from_secs(10)) else {
            return TextOutcome::NotSubmitted;
        };
        let limit = bytes.len() as u64 + 16;
        let fence = |position, total: Option<u64>| {
            anyhow::ensure!(current(), "File authorization ended");
            anyhow::ensure!(
                position <= limit && total.is_none_or(|n| n <= limit),
                "Invalid file transfer size"
            );
            Ok(())
        };
        let Ok(Ok(upload)) = tokio::time::timeout(
            Duration::from_secs(45),
            cdn.upload_with_progress_async(
                &prepared,
                cdn.http.as_ref(),
                &*self.transport.clock,
                fence,
            ),
        )
        .await
        else {
            return TextOutcome::NotSubmitted;
        };
        if !current() {
            return TextOutcome::NotSubmitted;
        }
        let Ok(Ok(receipt)) = tokio::time::timeout(
            Duration::from_secs(45),
            cdn.download_to_with_progress_async(
                &upload.descriptor,
                cdn.http.as_ref(),
                &*self.transport.clock,
                fence,
                &mut DiscardFileBytes,
            ),
        )
        .await
        else {
            return TextOutcome::NotSubmitted;
        };
        if !current()
            || receipt.byte_length != bytes.len() as u64
            || receipt.requested_quality != MediaQuality::File
            || receipt
                .substituted_filetype
                .is_some_and(|n| n != MediaQuality::File.filetype())
            || receipt.sha256 != prepared.sha256
        {
            return TextOutcome::NotSubmitted;
        }
        let client_id = intent.client_id.to_string();
        let result = if wechat_protocol::clawbot::is_clawbot_chat(intent.recipient) {
            tokio::time::timeout(
                Duration::from_secs(20),
                self.client.send_clawbot_guarded(
                    intent.recipient,
                    &client_id,
                    wechat_protocol::clawbot::ClawBotMessage::File(Box::new(upload)),
                    move || {
                        anyhow::ensure!(
                            lease.current() && authorized.load(Ordering::Acquire),
                            "File send authorization ended"
                        );
                        Ok(())
                    },
                ),
            )
            .await
        } else {
            tokio::time::timeout(
                Duration::from_secs(20),
                self.client.send_ordinary_file_guarded(
                    intent.recipient,
                    &client_id,
                    intent.created_at,
                    &upload,
                    move || {
                        anyhow::ensure!(
                            lease.current() && authorized.load(Ordering::Acquire),
                            "File send authorization ended"
                        );
                        Ok(())
                    },
                ),
            )
            .await
        };
        match result {
            Ok(reply) => classify_quote(reply),
            Err(_) => TextOutcome::NeedsReview,
        }
    }

    /// Stream, verify, and submit one confirmed disk-backed file. The
    /// reservation can create remote state before the final chat send.
    pub(crate) async fn submit_disk_file_once(
        &mut self,
        intent: PersistedText<'_>,
        input: crate::file_send::Input<'_>,
        authorized: Arc<AtomicBool>,
        transfer: crate::file_send::Transfer,
    ) -> TextOutcome {
        use crate::file_send::{self, Journal, Source, Stage};
        use serde_json::json;
        use std::time::Duration;
        use wechat_protocol::media::{LargeCdnRoute, MediaQuality, PreparedAsyncUpload};

        let Some((quality, modern)) = file_send::route(input.length) else {
            return TextOutcome::NotSubmitted;
        };
        if wechat_protocol::clawbot::is_clawbot_chat(intent.recipient)
            && (modern || quality != MediaQuality::File)
        {
            return TextOutcome::NotSubmitted;
        }
        if self.ensure_identity().is_err()
            || !intent.valid_for(&self.expected_account)
            || !intent.mentions.is_empty()
            || !attachments::valid_name(input.name)
            || !file_send::digest_shape(input.sha256)
            || !authorized.load(Ordering::Acquire)
            || !transfer.allowed.load(Ordering::Acquire)
            || self.contact_removals.is_held(intent.recipient)
        {
            return TextOutcome::NotSubmitted;
        }
        if self.attempted_send.contains(&intent.client_id) {
            return TextOutcome::NeedsReview;
        }
        if self.attempted_send.len() >= 8_000 {
            return TextOutcome::NotSubmitted;
        }
        let (Ok(source), Ok(mut journal), Ok(lease)) = (
            Source::new(input.source, input.length),
            Journal::new(input.journal),
            self.client.account_lease(),
        ) else {
            return TextOutcome::NotSubmitted;
        };
        let permitted = transfer.allowed.clone();
        let upload_epoch = lease.clone();
        let current = move || {
            lease.current()
                && authorized.load(Ordering::Acquire)
                && permitted.load(Ordering::Acquire)
        };
        fn handoff(
            scope: impl Fn() -> bool + Send + 'static,
        ) -> impl FnOnce() -> anyhow::Result<()> + Send + 'static {
            move || {
                if scope() {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("File send scope ended").context(NativeRequestNotSubmitted))
                }
            }
        }
        transfer.report(Stage::VerifySource, 0);
        let Ok((md5, sha)) = source
            .hashes(&current, |pos| transfer.report(Stage::VerifySource, pos))
            .await
        else {
            return TextOutcome::NotSubmitted;
        };
        if sha != input.sha256 || !current() {
            return TextOutcome::NotSubmitted;
        }
        let (Ok(key), Ok(file_key), Ok(task)) = (
            wechat_protocol::crypto::random::<16>(),
            wechat_protocol::crypto::random::<16>(),
            wechat_protocol::crypto::random::<8>(),
        ) else {
            return TextOutcome::NotSubmitted;
        };
        let key = zeroize::Zeroizing::new(key);
        let file_key = zeroize::Zeroizing::new(
            file_key
                .iter()
                .map(|n| format!("{n:02x}"))
                .collect::<String>(),
        );
        let task_id = u64::from_le_bytes(task).max(1);
        let source = Arc::new(source);
        let source_ref = Arc::clone(&source);
        let Ok(prepared) = PreparedAsyncUpload::new(
            source,
            input.length,
            &md5,
            &sha,
            quality,
            input.name,
            intent.recipient,
            &*key,
            &file_key,
        ) else {
            return TextOutcome::NotSubmitted;
        };
        let progress_id = format!(
            "{}_{}_{}",
            intent.recipient, intent.created_at, intent.client_id
        );
        let client_id = if modern {
            format!("{progress_id}_xwechat_1")
        } else {
            intent.client_id.to_string()
        };
        if journal.record(&json!({
            "phase":"prepared","operation":intent.operation_id,"account":intent.account,"recipient":intent.recipient,
            "sha256":sha,"key":&*key,"fileKey":file_key.as_str(),"task":task_id,"client":client_id
        })).await.is_err() { return TextOutcome::NotSubmitted; }
        self.attempted_send.insert(intent.client_id);
        let Ok(Ok(config)) = tokio::time::timeout(Duration::from_secs(20), async {
            if modern {
                self.client
                    .large_cdn_config_guarded(LargeCdnRoute::Upload, handoff(current.clone()))
                    .await
            } else {
                self.client
                    .cdn_config_guarded(handoff(current.clone()))
                    .await
            }
        })
        .await
        else {
            return TextOutcome::NotSubmitted;
        };
        let Ok(cdn) = self.bind_cdn(config, Duration::from_secs(25)) else {
            return TextOutcome::NotSubmitted;
        };
        let reservation = if modern {
            transfer.report(Stage::Reserving, 0);
            if !current()
                || journal
                    .record(&json!({"phase":"reserving","progress":progress_id}))
                    .await
                    .is_err()
            {
                return TextOutcome::NotSubmitted;
            }
            match tokio::time::timeout(
                Duration::from_secs(20),
                self.client.reserve_file_upload_guarded(
                    intent.recipient,
                    &progress_id,
                    input.name,
                    input.length as usize,
                    &md5,
                    handoff(current.clone()),
                ),
            )
            .await
            {
                Ok(Ok(reservation)) => {
                    if journal.record(&("reserved", &reservation)).await.is_err() {
                        return TextOutcome::NeedsReview;
                    }
                    Some(reservation)
                }
                Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => {
                    return TextOutcome::NotSubmitted
                }
                Ok(Err(error))
                    if wechat_protocol::ServiceRejected::find(&error).is_some_and(|error| {
                        error.service == wechat_protocol::Service::FileUploadReservation
                    }) =>
                {
                    return TextOutcome::Rejected
                }
                _ => return TextOutcome::NeedsReview,
            }
        } else {
            None
        };
        let stopped = if reservation.is_some() {
            TextOutcome::NeedsReview
        } else {
            TextOutcome::NotSubmitted
        };
        if !current() {
            return stopped;
        }
        let cap = prepared.encrypted_len() as u64;
        let deadline = Duration::from_secs(120 + input.length / (512 * 1024));
        let progress = |stage, pos: u64, total: Option<u64>| {
            anyhow::ensure!(
                current() && pos <= cap && total.is_none_or(|n| n <= cap),
                "File transfer scope or length changed"
            );
            transfer.report(stage, pos.min(input.length));
            Ok(())
        };
        transfer.report(Stage::Uploading, 0);
        let Ok(Ok(upload)) = tokio::time::timeout(deadline, async {
            let hook = |pos, total| progress(Stage::Uploading, pos, total);
            if modern {
                cdn.upload_large_file_from_source_with_progress_async(
                    &prepared,
                    task_id,
                    cdn.http.as_ref(),
                    &*self.transport.clock,
                    hook,
                )
                .await
            } else {
                cdn.upload_source_with_progress_async(
                    &prepared,
                    cdn.http.as_ref(),
                    &*self.transport.clock,
                    hook,
                )
                .await
            }
        })
        .await
        else {
            return stopped;
        };
        if !current()
            || upload.sha256 != sha
            || upload.descriptor.expected_bytes != Some(input.length)
            || upload.descriptor.quality != quality
        {
            return stopped;
        }
        transfer.report(Stage::Readback, 0);
        let readback_ok = async {
            let config = tokio::time::timeout(Duration::from_secs(20), async {
                if quality == MediaQuality::LargeFile {
                    self.client
                        .large_cdn_config_guarded(LargeCdnRoute::Download, handoff(current.clone()))
                        .await
                } else {
                    self.client
                        .cdn_config_guarded(handoff(current.clone()))
                        .await
                }
            })
            .await
            .ok()?
            .ok()?;
            let download = self.bind_cdn(config, Duration::from_secs(25)).ok()?;
            if quality == MediaQuality::LargeFile {
                let range = tokio::time::timeout(
                    deadline,
                    download.download_first_range_async(
                        &upload.descriptor,
                        download.http.as_ref(),
                        &*self.transport.clock,
                        |pos, total| progress(Stage::Readback, pos, total),
                    ),
                )
                .await
                .ok()?
                .ok()?;
                if range.is_empty() || range.len() as u64 > input.length {
                    return None;
                }
                use wechat_protocol::media::AsyncUploadSource as _;
                let mut expected = vec![0u8; range.len()];
                source_ref.read_at(0, &mut expected).await.ok()?;
                (range == expected).then_some(true)
            } else {
                let receipt = tokio::time::timeout(
                    deadline,
                    download.download_to_with_progress_async(
                        &upload.descriptor,
                        download.http.as_ref(),
                        &*self.transport.clock,
                        |pos, total| progress(Stage::Readback, pos, total),
                        &mut DiscardFileBytes,
                    ),
                )
                .await
                .ok()?
                .ok()?;
                (attachments::verified_receipt(&receipt, &upload.descriptor)
                    && receipt.sha256 == sha
                    && receipt.md5 == md5)
                    .then_some(true)
            }
        }
        .await;
        if !current() {
            return stopped;
        }
        if readback_ok != Some(true) {
            // The reserved upload finished, but no final send was even
            // prepared. Only retain this capability on the accepted epoch.
            if upload.file_name == input.name && u64::from(upload.plaintext_bytes) == input.length {
                if let Some(entry) = reservation.and_then(|ticket| {
                    crate::file_send_reuse::CompletedFile::new(
                        intent,
                        upload,
                        ticket,
                        &md5,
                        &sha,
                        move || upload_epoch.current(),
                    )
                }) {
                    self.completed_files.put(entry);
                }
            }
            return stopped;
        }
        if journal
            .record(&json!({"phase":"sending","sha256":sha}))
            .await
            .is_err()
        {
            return stopped;
        }
        transfer.report(Stage::Sending, input.length);
        let result = tokio::time::timeout(Duration::from_secs(20), async {
            let guard = handoff(current.clone());
            match reservation.as_ref() {
                Some(ticket) => {
                    self.client
                        .send_reserved_file_guarded(
                            intent.recipient,
                            &client_id,
                            intent.created_at,
                            &upload,
                            ticket,
                            guard,
                        )
                        .await
                }
                None => {
                    if wechat_protocol::clawbot::is_clawbot_chat(intent.recipient) {
                        self.client
                            .send_clawbot_guarded(
                                intent.recipient,
                                &client_id,
                                wechat_protocol::clawbot::ClawBotMessage::File(Box::new(upload)),
                                guard,
                            )
                            .await
                    } else {
                        self.client
                            .send_ordinary_file_guarded(
                                intent.recipient,
                                &client_id,
                                intent.created_at,
                                &upload,
                                guard,
                            )
                            .await
                    }
                }
            }
        })
        .await;
        match result {
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => stopped,
            Ok(reply) => match classify_quote(reply) {
                confirmed @ TextOutcome::Accepted { .. } => confirmed,
                other if !modern => other,
                _ => TextOutcome::NeedsReview,
            },
            Err(_) => TextOutcome::NeedsReview,
        }
    }

    pub(crate) fn completed_file_offered(
        &self,
        intent: PersistedText<'_>,
        name: &str,
        size: u64,
        sha: &str,
    ) -> bool {
        self.completed_files.offered(intent, name, size, sha)
    }

    /// Only re-read the completed upload and perform the first chat submit.
    /// No upload, reservation or replacement client ID is possible here.
    pub(crate) async fn resume_completed_file(
        &mut self,
        intent: PersistedText<'_>,
        name: &str,
        size: u64,
        sha: &str,
        allowed: Arc<AtomicBool>,
    ) -> TextOutcome {
        use std::time::Duration;
        use wechat_protocol::media::{LargeCdnRoute, MediaQuality};

        if self.ensure_identity().is_err()
            || !intent.valid_for(&self.expected_account)
            || !allowed.load(Ordering::Acquire)
            || !self.attempted_send.contains(&intent.client_id)
            || self.contact_removals.is_held(intent.recipient)
        {
            return TextOutcome::NotSubmitted;
        }
        let Some(entry) = self.completed_files.take(intent, name, size, sha) else {
            return TextOutcome::NotSubmitted;
        };
        let Ok(epoch) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        let current = || allowed.load(Ordering::Acquire) && entry.current() && epoch.current();
        let check = async {
            if !current() {
                return None;
            }
            let epoch = epoch.clone();
            let permitted = allowed.clone();
            let guard = move || {
                anyhow::ensure!(
                    epoch.current() && permitted.load(Ordering::Acquire),
                    "File reuse scope ended"
                );
                Ok(())
            };
            let config = tokio::time::timeout(Duration::from_secs(20), async {
                if entry.upload.descriptor.quality == MediaQuality::LargeFile {
                    self.client
                        .large_cdn_config_guarded(LargeCdnRoute::Download, guard)
                        .await
                } else {
                    self.client.cdn_config_guarded(guard).await
                }
            })
            .await
            .ok()?
            .ok()?;
            let cdn = self.bind_cdn(config, Duration::from_secs(25)).ok()?;
            let cap = size + 16;
            tokio::time::timeout(
                Duration::from_secs(120 + size / (512 * 1024)),
                cdn.download_to_with_progress_async(
                    &entry.upload.descriptor,
                    cdn.http.as_ref(),
                    &*self.transport.clock,
                    |position, total| {
                        anyhow::ensure!(
                            current() && position <= cap && total.is_none_or(|n| n <= cap),
                            "Invalid file readback"
                        );
                        Ok(())
                    },
                    &mut DiscardFileBytes,
                ),
            )
            .await
            .ok()?
            .ok()
        }
        .await;
        if !current() {
            return TextOutcome::NotSubmitted;
        }
        if !check.is_some_and(|receipt| {
            attachments::verified_receipt(&receipt, &entry.upload.descriptor)
                && receipt.sha256 == entry.upload.sha256
                && receipt.md5 == entry.upload.md5
        }) {
            self.completed_files.put(entry);
            return TextOutcome::NotSubmitted;
        }
        // Entry consumed before the first guarded RPC. An uncertain result
        // cannot re-admit this operation into the completed upload cache.
        let permit = allowed.clone();
        let deadline = entry.expires;
        let result = tokio::time::timeout(
            Duration::from_secs(20),
            self.client.send_reserved_file_guarded(
                intent.recipient,
                &entry.wire_id,
                entry.created_at,
                &entry.upload,
                &entry.reservation,
                move || {
                    anyhow::ensure!(
                        permit.load(Ordering::Acquire)
                            && epoch.current()
                            && std::time::Instant::now() < deadline,
                        "File reuse scope ended"
                    );
                    Ok(())
                },
            ),
        )
        .await;
        match result {
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => TextOutcome::NotSubmitted,
            Ok(reply) => match classify_quote(reply) {
                accepted @ TextOutcome::Accepted { .. } => accepted,
                _ => TextOutcome::NeedsReview,
            },
            Err(_) => TextOutcome::NeedsReview,
        }
    }

    /// Upload and verify the compressed movie and its independent poster.
    /// None of these CDN steps can create a chat message.
    pub(crate) async fn submit_video_once(
        &mut self,
        intent: PersistedText<'_>,
        clip: &[u8],
        poster: &[u8],
        seconds: u32,
        authorized: Arc<AtomicBool>,
    ) -> TextOutcome {
        self.submit_video_with_original(intent, clip, poster, seconds, authorized, None)
            .await
    }

    /// The file-backed original is independent of the bounded playback and
    /// poster. All three must be verified before the one message handoff.
    pub(crate) async fn submit_video_with_original(
        &mut self,
        intent: PersistedText<'_>,
        clip: &[u8],
        poster: &[u8],
        seconds: u32,
        authorized: Arc<AtomicBool>,
        original: Option<(crate::file_send::Input<'_>, crate::file_send::Transfer)>,
    ) -> TextOutcome {
        self.submit_video_with_options(intent, clip, poster, seconds, authorized, original, None)
            .await
    }

    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) async fn submit_video_with_options(
        &mut self,
        intent: PersistedText<'_>,
        clip: &[u8],
        poster: &[u8],
        seconds: u32,
        authorized: Arc<AtomicBool>,
        original: Option<(crate::file_send::Input<'_>, crate::file_send::Transfer)>,
        media_group: Option<(&str, u32)>,
    ) -> TextOutcome {
        self.submit_video_with_options_and_quote(
            intent,
            clip,
            poster,
            seconds,
            authorized,
            original,
            media_group,
            None,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn submit_video_with_options_and_quote(
        &mut self,
        intent: PersistedText<'_>,
        clip: &[u8],
        poster: &[u8],
        seconds: u32,
        authorized: Arc<AtomicBool>,
        original: Option<(crate::file_send::Input<'_>, crate::file_send::Transfer)>,
        media_group: Option<(&str, u32)>,
        media_quote: Option<wechat_protocol::media_send::MediaQuote>,
    ) -> TextOutcome {
        use crate::file_send::{Journal, Source, Stage};
        use std::time::Duration;
        use wechat_protocol::media::{
            LargeCdnRoute, MediaQuality, PreparedAsyncUpload, MAX_NATIVE_UPLOAD_BYTES,
        };
        if self.ensure_identity().is_err()
            || !intent.valid_for(&self.expected_account)
            || !intent.mentions.is_empty()
            || (wechat_protocol::clawbot::is_clawbot_chat(intent.recipient)
                && (media_group.is_some() || media_quote.is_some()))
            || !authorized.load(Ordering::Acquire)
        {
            return TextOutcome::NotSubmitted;
        }
        if self.attempted_send.contains(&intent.client_id) {
            return TextOutcome::NeedsReview;
        }
        if self.attempted_send.len() >= 8_000 {
            return TextOutcome::NotSubmitted;
        }
        let Some(prepared) = videos::prepare_send(clip, poster, seconds, intent.recipient) else {
            return TextOutcome::NotSubmitted;
        };
        let Ok(lease) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        let transfer = original.as_ref().map(|(_, transfer)| transfer.clone());
        let permit = transfer.as_ref().map(|transfer| transfer.allowed.clone());
        let final_permit = permit.clone();
        let scope_lease = lease.clone();
        let scope_auth = authorized.clone();
        let current = move || {
            scope_lease.current()
                && scope_auth.load(Ordering::Acquire)
                && permit
                    .as_ref()
                    .is_none_or(|flag| flag.load(Ordering::Acquire))
        };
        fn handoff(
            scope: impl Fn() -> bool + Send + 'static,
        ) -> impl FnOnce() -> anyhow::Result<()> + Send + 'static {
            move || {
                anyhow::ensure!(scope(), "Video send scope ended");
                Ok(())
            }
        }
        if !current() {
            return TextOutcome::NotSubmitted;
        }
        let original = if let Some((input, transfer)) = original {
            if !(1..=wechat_media::MAX_VIDEO_SOURCE_BYTES as u64).contains(&input.length)
                || !attachments::valid_name(input.name)
                || !crate::file_send::digest_shape(input.sha256)
            {
                return TextOutcome::NotSubmitted;
            }
            let Ok(mut inspected) = input.source.try_clone() else {
                return TextOutcome::NotSubmitted;
            };
            let Ok(source) = Source::new(input.source, input.length) else {
                return TextOutcome::NotSubmitted;
            };
            let Ok(mut journal) = Journal::new(input.journal) else {
                return TextOutcome::NotSubmitted;
            };
            transfer.report(Stage::VerifySource, 0);
            let length = input.length;
            let inspected = tokio::task::spawn_blocking(move || {
                wechat_media::inspect_video_reader(&mut inspected, length)
            })
            .await;
            if !matches!(
                inspected,
                Ok(Ok("video/mp4"
                    | "video/quicktime"
                    | "video/3gpp"
                    | "video/3gpp2"))
            ) {
                return TextOutcome::NotSubmitted;
            }
            let Ok((md5, sha)) = source
                .hashes(&current, |n| transfer.report(Stage::VerifySource, n))
                .await
            else {
                return TextOutcome::NotSubmitted;
            };
            if sha != input.sha256 || !current() {
                return TextOutcome::NotSubmitted;
            }
            let (Ok(key), Ok(file_key), Ok(task)) = (
                wechat_protocol::crypto::random::<16>(),
                wechat_protocol::crypto::random::<16>(),
                wechat_protocol::crypto::random::<8>(),
            ) else {
                return TextOutcome::NotSubmitted;
            };
            let key = zeroize::Zeroizing::new(key);
            let file_key = zeroize::Zeroizing::new(
                file_key
                    .iter()
                    .map(|n| format!("{n:02x}"))
                    .collect::<String>(),
            );
            let task_id = u64::from_le_bytes(task).max(1);
            let Ok(raw) = PreparedAsyncUpload::new(
                Arc::new(source),
                input.length,
                &md5,
                &sha,
                MediaQuality::Video,
                input.name,
                intent.recipient,
                &*key,
                &file_key,
            ) else {
                return TextOutcome::NotSubmitted;
            };
            // Both independently generated file keys belong only to this
            // protected operation; the durable chat outbox has no secrets.
            if journal
                .record(&(
                    "video_prepared",
                    intent.operation_id,
                    intent.account,
                    intent.recipient,
                    task_id,
                    input.length,
                    &sha,
                    &*key,
                    &*file_key,
                    &prepared.video.aes_key,
                    &prepared.video.file_key,
                ))
                .await
                .is_err()
                || !current()
            {
                return TextOutcome::NotSubmitted;
            }
            Some((raw, task_id, journal))
        } else {
            None
        };
        if let Some(transfer) = &transfer {
            transfer.report(Stage::Reserving, 0);
        }
        self.attempted_send.insert(intent.client_id);
        let Ok(Ok(config)) = tokio::time::timeout(
            Duration::from_secs(15),
            self.client.cdn_config_guarded(handoff(current.clone())),
        )
        .await
        else {
            return TextOutcome::NotSubmitted;
        };
        let Ok(cdn) = self.bind_cdn(config, Duration::from_secs(10)) else {
            return TextOutcome::NotSubmitted;
        };
        let Ok(Ok(mut upload)) = tokio::time::timeout(
            Duration::from_secs(45),
            cdn.upload_video_with_progress_async(
                &prepared,
                cdn.http.as_ref(),
                &*self.transport.clock,
                |_, _| {
                    anyhow::ensure!(current(), "Video upload authorization ended");
                    Ok(())
                },
            ),
        )
        .await
        else {
            return TextOutcome::NotSubmitted;
        };
        let mut original_receipt = None;
        let mut fresh_readback = None;
        if let Some((raw, task_id, mut journal)) = original {
            let transfer = transfer.as_ref().expect("original transfer capability");
            if !current() {
                return TextOutcome::NotSubmitted;
            }
            let large = raw.plaintext_bytes as usize > MAX_NATIVE_UPLOAD_BYTES;
            let raw_client = if large {
                let Ok(Ok(config)) = tokio::time::timeout(
                    Duration::from_secs(20),
                    self.client
                        .large_cdn_config_guarded(LargeCdnRoute::Upload, handoff(current.clone())),
                )
                .await
                else {
                    return TextOutcome::NotSubmitted;
                };
                let Ok(client) = self.bind_cdn(config, Duration::from_secs(25)) else {
                    return TextOutcome::NotSubmitted;
                };
                Some(client)
            } else {
                None
            };
            let size = u64::from(raw.plaintext_bytes);
            let cap = raw.encrypted_len() as u64;
            let deadline = Duration::from_secs(120 + size / (512 * 1024));
            transfer.report(Stage::Uploading, 0);
            let raw_client = raw_client.as_ref().unwrap_or(&cdn);
            let Ok(Ok(copy)) = tokio::time::timeout(
                deadline,
                raw_client.upload_video_original_from_source_with_progress_async(
                    &raw,
                    task_id,
                    raw_client.http.as_ref(),
                    self.transport.clock.as_ref(),
                    |position, total| {
                        anyhow::ensure!(
                            current() && position <= cap && total.is_none_or(|v| v <= cap),
                            "Video original scope or length changed"
                        );
                        transfer.report(Stage::Uploading, position.min(size));
                        Ok(())
                    },
                ),
            )
            .await
            else {
                return TextOutcome::NotSubmitted;
            };
            if !current()
                || copy.sha256 != raw.sha256
                || copy.md5 != raw.md5
                || copy.descriptor.quality != MediaQuality::Video
                || copy.descriptor.expected_bytes != Some(size)
                || journal
                    .record(&("video_original_uploaded", &copy))
                    .await
                    .is_err()
            {
                return TextOutcome::NotSubmitted;
            }
            let Ok(Ok(config)) = tokio::time::timeout(
                Duration::from_secs(20),
                self.client.cdn_config_guarded(handoff(current.clone())),
            )
            .await
            else {
                return TextOutcome::NotSubmitted;
            };
            let Ok(client) = self.bind_cdn(config, Duration::from_secs(25)) else {
                return TextOutcome::NotSubmitted;
            };
            fresh_readback = Some(client);
            original_receipt = Some((size, raw.sha256.clone(), deadline, cap));
            upload.original = Some(copy);
        }
        let cdn = fresh_readback.as_ref().unwrap_or(&cdn);
        for (copy, size, expected_sha, deadline, raw_cap) in
            [
                (
                    &upload.video,
                    clip.len() as u64,
                    &prepared.video.sha256,
                    Duration::from_secs(45),
                    None,
                ),
                (
                    &upload.thumbnail,
                    poster.len() as u64,
                    &prepared.thumbnail.sha256,
                    Duration::from_secs(45),
                    None,
                ),
            ]
            .into_iter()
            .chain(upload.original.as_ref().zip(original_receipt.as_ref()).map(
                |(copy, (size, sha, deadline, cap))| (copy, *size, sha, *deadline, Some(*cap)),
            ))
        {
            if !current() {
                return TextOutcome::NotSubmitted;
            }
            let Ok(Ok(receipt)) = tokio::time::timeout(
                deadline,
                cdn.download_to_with_progress_async(
                    &copy.descriptor,
                    cdn.http.as_ref(),
                    &*self.transport.clock,
                    |position, total| {
                        anyhow::ensure!(
                            current()
                                && position <= raw_cap.unwrap_or(size + 16)
                                && total.is_none_or(|n| n <= raw_cap.unwrap_or(size + 16)),
                            "Invalid or revoked video readback"
                        );
                        if raw_cap.is_some() {
                            if let Some(transfer) = &transfer {
                                transfer.report(Stage::Readback, position.min(size));
                            }
                        }
                        Ok(())
                    },
                    &mut DiscardFileBytes,
                ),
            )
            .await
            else {
                return TextOutcome::NotSubmitted;
            };
            if receipt.byte_length != size
                || receipt.sha256 != *expected_sha
                || receipt.advertised_size_matches != Some(true)
                || receipt.requested_quality != copy.descriptor.quality
                || receipt
                    .substituted_filetype
                    .is_some_and(|n| n != copy.descriptor.quality.filetype())
            {
                return TextOutcome::NotSubmitted;
            }
        }
        if !current() {
            return TextOutcome::NotSubmitted;
        }
        if let (Some(transfer), Some((size, _, _, _))) = (&transfer, &original_receipt) {
            transfer.report(Stage::Sending, *size);
        }
        let client_id = intent.client_id.to_string();
        let before_submit = move || {
            anyhow::ensure!(
                lease.current()
                    && authorized.load(Ordering::Acquire)
                    && final_permit
                        .as_ref()
                        .is_none_or(|flag| flag.load(Ordering::Acquire)),
                "Video send authorization ended"
            );
            Ok(())
        };
        if media_group.is_some() {
            let Ok(Some(ext_xml)) =
                crate::message_projection::format_ext_common_info_xml(media_group, media_quote)
            else {
                return TextOutcome::NotSubmitted;
            };
            let recipient = intent.recipient.to_owned();
            let cid = client_id.clone();
            match tokio::time::timeout(
                Duration::from_secs(20),
                self.rpc.call_cgi_guarded(
                    move |state| {
                        let req = encode_video_send_with_group(
                            state,
                            &recipient,
                            &cid,
                            &upload,
                            seconds,
                            Some(&ext_xml),
                        )?;
                        Ok((
                            149,
                            std::borrow::Cow::Borrowed("/cgi-bin/micromsg-bin/uploadvideo"),
                            req,
                        ))
                    },
                    move |_state, reply| {
                        wechat_protocol::media_send::decode_video_send(reply, &client_id)
                    },
                    before_submit,
                ),
            )
            .await
            {
                Ok(reply) => classify_quote(reply),
                Err(_) => TextOutcome::NeedsReview,
            }
        } else if let Some(quote) = media_quote {
            let options = wechat_protocol::media_send::MediaSendOptions::new().with_quote(quote);
            match tokio::time::timeout(
                Duration::from_secs(20),
                self.client.send_video_with_options_guarded(
                    intent.recipient,
                    &client_id,
                    &upload,
                    seconds,
                    options,
                    before_submit,
                ),
            )
            .await
            {
                Ok(reply) => classify_quote(reply),
                Err(_) => TextOutcome::NeedsReview,
            }
        } else if wechat_protocol::clawbot::is_clawbot_chat(intent.recipient) {
            match tokio::time::timeout(
                Duration::from_secs(20),
                self.client.send_clawbot_guarded(
                    intent.recipient,
                    &client_id,
                    wechat_protocol::clawbot::ClawBotMessage::Video {
                        upload: Box::new(upload),
                        play_seconds: seconds.max(1),
                    },
                    before_submit,
                ),
            )
            .await
            {
                Ok(reply) => classify_quote(reply),
                Err(_) => TextOutcome::NeedsReview,
            }
        } else {
            match tokio::time::timeout(
                Duration::from_secs(20),
                self.client.send_video_guarded(
                    intent.recipient,
                    &client_id,
                    &upload,
                    seconds,
                    before_submit,
                ),
            )
            .await
            {
                Ok(reply) => classify_quote(reply),
                Err(_) => TextOutcome::NeedsReview,
            }
        }
    }

    /// Upload a selected still, then send the actual image RPC at most once.
    /// A failed upload never produces a chat message or triggers a retry.
    pub(crate) async fn submit_picture_once(
        &mut self,
        intent: PersistedText<'_>,
        jpeg: &[u8],
        authorized: Arc<AtomicBool>,
    ) -> TextOutcome {
        self.submit_picture_with_original(intent, jpeg, authorized, None)
            .await
    }

    pub(crate) async fn submit_picture_with_original(
        &mut self,
        intent: PersistedText<'_>,
        jpeg: &[u8],
        authorized: Arc<AtomicBool>,
        original: Option<(crate::file_send::Input<'_>, crate::file_send::Transfer)>,
    ) -> TextOutcome {
        self.submit_picture_with_options(intent, jpeg, authorized, original, None)
            .await
    }

    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) async fn submit_picture_with_options(
        &mut self,
        intent: PersistedText<'_>,
        jpeg: &[u8],
        authorized: Arc<AtomicBool>,
        original: Option<(crate::file_send::Input<'_>, crate::file_send::Transfer)>,
        media_group: Option<(&str, u32)>,
    ) -> TextOutcome {
        self.submit_picture_with_options_and_quote(
            intent,
            jpeg,
            authorized,
            original,
            media_group,
            None,
        )
        .await
    }

    pub(crate) async fn submit_picture_with_options_and_quote(
        &mut self,
        intent: PersistedText<'_>,
        jpeg: &[u8],
        authorized: Arc<AtomicBool>,
        original: Option<(crate::file_send::Input<'_>, crate::file_send::Transfer)>,
        media_group: Option<(&str, u32)>,
        media_quote: Option<wechat_protocol::media_send::MediaQuote>,
    ) -> TextOutcome {
        use crate::file_send::{digest_shape, Journal, Source, Stage};
        use sha2::{Digest, Sha256};
        use std::time::Duration;
        use wechat_protocol::media::{AsyncUploadSource, MediaQuality, MAX_NATIVE_UPLOAD_BYTES};
        if self.ensure_identity().is_err()
            || !intent.valid_for(&self.expected_account)
            || !intent.mentions.is_empty()
            || (wechat_protocol::clawbot::is_clawbot_chat(intent.recipient)
                && (media_group.is_some() || media_quote.is_some()))
            || !authorized.load(Ordering::Acquire)
        {
            return TextOutcome::NotSubmitted;
        }
        if self.attempted_send.contains(&intent.client_id) {
            return TextOutcome::NeedsReview;
        }
        if self.attempted_send.len() >= 8_000 {
            return TextOutcome::NotSubmitted;
        }
        let Ok(lease) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        let transfer = original.as_ref().map(|(_, transfer)| transfer.clone());
        let scope_lease = lease.clone();
        let scope_allowed = authorized.clone();
        let permit = transfer.as_ref().map(|transfer| transfer.allowed.clone());
        let active = move || {
            scope_lease.current()
                && scope_allowed.load(Ordering::Acquire)
                && permit
                    .as_ref()
                    .is_none_or(|flag| flag.load(Ordering::Acquire))
        };
        fn check(
            scope: impl Fn() -> bool + Send + 'static,
        ) -> impl FnOnce() -> anyhow::Result<()> + Send + 'static {
            move || {
                anyhow::ensure!(scope(), "Image send authorization ended");
                Ok(())
            }
        }
        if !active() {
            return TextOutcome::NotSubmitted;
        }
        enum PreparedKind {
            WithOriginal(wechat_protocol::media::PreparedImageUpload),
            StandardOnly(wechat_protocol::media::PreparedStandardImageUpload),
        }
        let mut journal = None;
        let prepared = if let Some((input, operation)) = original {
            if input.name != "photo.jpg"
                || !(1..=MAX_NATIVE_UPLOAD_BYTES as u64).contains(&input.length)
                || !digest_shape(input.sha256)
            {
                return TextOutcome::NotSubmitted;
            }
            let Ok(source) = Source::new(input.source, input.length) else {
                return TextOutcome::NotSubmitted;
            };
            let Ok(mut private_journal) = Journal::new(input.journal) else {
                return TextOutcome::NotSubmitted;
            };
            operation.report(Stage::VerifySource, 0);
            let mut bytes = zeroize::Zeroizing::new(vec![0u8; input.length as usize]);
            let mut hash = Sha256::new();
            let mut offset = 0u64;
            for chunk in bytes.chunks_mut(512 * 1024) {
                if !active() || source.read_at(offset, chunk).await.is_err() {
                    return TextOutcome::NotSubmitted;
                }
                hash.update(&*chunk);
                offset += chunk.len() as u64;
                operation.report(Stage::VerifySource, offset);
            }
            if format!("{:x}", hash.finalize()) != input.sha256 || !active() {
                return TextOutcome::NotSubmitted;
            }
            let Some(prepared) = pictures::prepare_original_upload(&bytes, jpeg, intent.recipient)
            else {
                return TextOutcome::NotSubmitted;
            };
            if prepared.original.sha256 != input.sha256
                || private_journal
                    .record(&(
                        "photo_prepared",
                        intent.operation_id,
                        intent.account,
                        intent.recipient,
                        input.length,
                        input.sha256,
                        &prepared.original.aes_key,
                        &prepared.original.file_key,
                    ))
                    .await
                    .is_err()
            {
                return TextOutcome::NotSubmitted;
            }
            journal = Some(private_journal);
            PreparedKind::WithOriginal(prepared)
        } else {
            let Some(prepared) = pictures::prepare_standard_upload(jpeg, intent.recipient) else {
                return TextOutcome::NotSubmitted;
            };
            PreparedKind::StandardOnly(prepared)
        };
        if !active() {
            return TextOutcome::NotSubmitted;
        }
        let size = match &prepared {
            PreparedKind::WithOriginal(p) => u64::from(p.original.plaintext_bytes),
            PreparedKind::StandardOnly(p) => u64::from(p.standard.plaintext_bytes),
        };
        let deadline = if transfer.is_some() {
            Duration::from_secs(45 + size / (256 * 1024))
        } else {
            Duration::from_secs(35)
        };
        if let Some(transfer) = &transfer {
            transfer.report(Stage::Reserving, 0);
        }
        // Reserve the same correlation namespace as text and quotes before any
        // network action. This remains reserved even after a local failure.
        self.attempted_send.insert(intent.client_id);
        let Ok(Ok(config)) = tokio::time::timeout(
            Duration::from_secs(15),
            self.client.cdn_config_guarded(check(active.clone())),
        )
        .await
        else {
            return TextOutcome::NotSubmitted;
        };
        if !active() {
            return TextOutcome::NotSubmitted;
        }
        let Ok(cdn) = self.bind_cdn(config, Duration::from_secs(10)) else {
            return TextOutcome::NotSubmitted;
        };
        let upload_res = match &prepared {
            PreparedKind::WithOriginal(p) => {
                tokio::time::timeout(
                    deadline,
                    cdn.upload_image_with_progress_async(
                        p,
                        cdn.http.as_ref(),
                        &*self.transport.clock,
                        |position, total| {
                            anyhow::ensure!(active(), "Image upload authorization ended");
                            if let Some(transfer) = &transfer {
                                anyhow::ensure!(
                                    position <= size + 16
                                        && total.is_none_or(|total| total <= size + 16),
                                    "Image upload outside approved size"
                                );
                                transfer.report(Stage::Uploading, position.min(size));
                            }
                            Ok(())
                        },
                    ),
                )
                .await
            }
            PreparedKind::StandardOnly(p) => {
                tokio::time::timeout(
                    deadline,
                    cdn.upload_standard_image_with_progress_async(
                        p,
                        cdn.http.as_ref(),
                        &*self.transport.clock,
                        |position, total| {
                            anyhow::ensure!(active(), "Image upload authorization ended");
                            let _ = (position, total);
                            Ok(())
                        },
                    ),
                )
                .await
            }
        };
        let Ok(Ok(upload)) = upload_res else {
            return TextOutcome::NotSubmitted;
        };
        if let (PreparedKind::WithOriginal(prepared), Some(transfer), Some(mut journal)) =
            (&prepared, &transfer, journal)
        {
            let Some(copy) = upload.original.as_ref() else {
                return TextOutcome::NotSubmitted;
            };
            if !active() || journal.record(&("photo_uploaded", copy)).await.is_err() {
                return TextOutcome::NotSubmitted;
            }
            let Ok(Ok(config)) = tokio::time::timeout(
                Duration::from_secs(15),
                self.client.cdn_config_guarded(check(active.clone())),
            )
            .await
            else {
                return TextOutcome::NotSubmitted;
            };
            let Ok(cdn) = self.bind_cdn(config, Duration::from_secs(10)) else {
                return TextOutcome::NotSubmitted;
            };
            for (copy, quality, length, sha) in [
                (
                    &upload.thumbnail,
                    MediaQuality::Thumbnail,
                    u64::from(prepared.thumbnail.plaintext_bytes),
                    &prepared.thumbnail.sha256,
                ),
                (
                    &upload.standard,
                    MediaQuality::Standard,
                    u64::from(prepared.standard.plaintext_bytes),
                    &prepared.standard.sha256,
                ),
                (
                    copy,
                    MediaQuality::Original,
                    size,
                    &prepared.original.sha256,
                ),
            ] {
                if !active()
                    || copy.descriptor.quality != quality
                    || copy.descriptor.expected_bytes != Some(length)
                    || copy.sha256 != *sha
                {
                    return TextOutcome::NotSubmitted;
                }
                let Ok(Ok(receipt)) = tokio::time::timeout(
                    if quality == MediaQuality::Original {
                        deadline
                    } else {
                        Duration::from_secs(20)
                    },
                    cdn.download_to_with_progress_async(
                        &copy.descriptor,
                        cdn.http.as_ref(),
                        &*self.transport.clock,
                        |position, total| {
                            anyhow::ensure!(
                                active()
                                    && position <= length + 16
                                    && total.is_none_or(|n| n <= length + 16),
                                "Image readback outside approved scope"
                            );
                            transfer.report(
                                Stage::Readback,
                                if quality == MediaQuality::Original {
                                    position.min(length)
                                } else {
                                    0
                                },
                            );
                            Ok(())
                        },
                        &mut DiscardFileBytes,
                    ),
                )
                .await
                else {
                    return TextOutcome::NotSubmitted;
                };
                if receipt.byte_length != length
                    || receipt.sha256 != *sha
                    || receipt.advertised_size_matches != Some(true)
                    || receipt.requested_quality != quality
                    || receipt
                        .substituted_filetype
                        .is_some_and(|n| n != quality.filetype())
                {
                    return TextOutcome::NotSubmitted;
                }
            }
            transfer.report(Stage::Sending, size);
        }
        if !active() {
            return TextOutcome::NotSubmitted;
        }
        let client_id = intent.client_id.to_string();
        if media_group.is_some() {
            let Ok(Some(ext_xml)) =
                crate::message_projection::format_ext_common_info_xml(media_group, media_quote)
            else {
                return TextOutcome::NotSubmitted;
            };
            let recipient = intent.recipient.to_owned();
            let recipient_for_dec = recipient.clone();
            let cid = client_id.clone();
            let guard = check(active);
            match tokio::time::timeout(
                Duration::from_secs(20),
                self.rpc.call_cgi_guarded(
                    move |state| {
                        let req = encode_image_send_with_group(
                            state,
                            &recipient,
                            &cid,
                            &upload,
                            Some(&ext_xml),
                        )?;
                        Ok((
                            110,
                            std::borrow::Cow::Borrowed("/cgi-bin/micromsg-bin/uploadmsgimg"),
                            req,
                        ))
                    },
                    move |state, reply| {
                        wechat_protocol::media_send::decode_image_send(
                            reply,
                            &client_id,
                            &state.own_username,
                            &recipient_for_dec,
                        )
                    },
                    guard,
                ),
            )
            .await
            {
                Ok(result) => classify_quote(result),
                Err(_) => TextOutcome::NeedsReview,
            }
        } else if let Some(quote) = media_quote {
            let options = wechat_protocol::media_send::MediaSendOptions::new().with_quote(quote);
            match tokio::time::timeout(
                Duration::from_secs(20),
                self.client.send_image_with_options_guarded(
                    intent.recipient,
                    &client_id,
                    &upload,
                    options,
                    check(active),
                ),
            )
            .await
            {
                Ok(result) => classify_quote(result),
                Err(_) => TextOutcome::NeedsReview,
            }
        } else if wechat_protocol::clawbot::is_clawbot_chat(intent.recipient) {
            match tokio::time::timeout(
                Duration::from_secs(20),
                self.client.send_clawbot_guarded(
                    intent.recipient,
                    &client_id,
                    wechat_protocol::clawbot::ClawBotMessage::Image(Box::new(upload)),
                    check(active),
                ),
            )
            .await
            {
                Ok(result) => classify_quote(result),
                Err(_) => TextOutcome::NeedsReview,
            }
        } else {
            match tokio::time::timeout(
                Duration::from_secs(20),
                self.client.send_image_guarded(
                    intent.recipient,
                    &client_id,
                    &upload,
                    check(active),
                ),
            )
            .await
            {
                // The upstream receipt checks client ID, sender and recipient.
                Ok(result) => classify_quote(result),
                Err(_) => TextOutcome::NeedsReview,
            }
        }
    }

    pub(crate) fn media_group_info(&self, packets: &[String]) -> serde_json::Value {
        use base64::{engine::general_purpose::STANDARD, Engine};
        let capped = &packets[..packets.len().min(256)];
        let results: Vec<serde_json::Value> = capped
            .iter()
            .map(|encoded| {
                let Ok(raw) = STANDARD.decode(encoded.as_bytes()) else {
                    return serde_json::Value::Null;
                };
                let Some(info) = crate::message_projection::media_group_from_packet(
                    &raw,
                    &self.expected_account,
                ) else {
                    return serde_json::Value::Null;
                };
                serde_json::json!({
                    "id": info.id,
                    "count": info.count,
                    "groupType": info.group_type,
                })
            })
            .collect();
        serde_json::json!({
            "kind": "media_group_info",
            "account": self.expected_account,
            "mediaGroups": results,
        })
    }

    /// Fetch one account-scoped contact inventory page. The caller decides
    /// when the returned sequences are durable.
    pub(crate) async fn directory_page(
        &mut self,
        contacts: u32,
        rooms: u32,
        current: impl Fn() -> bool + Send + Clone + 'static,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        let page = self
            .client
            .init_contacts_guarded(contacts, rooms, move || {
                anyhow::ensure!(before(), "Contact inventory scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        self.ensure_identity()?;
        directory::page(page, &self.expected_account).ok_or(SessionError::InvalidPage)
    }

    /// A push names one of two independent streams. Each cursor advances in
    /// the same Swift transaction as the exact rows and removals it describes.
    pub(crate) async fn sync_openim_contacts(
        &self,
        message_cursor: &[u8],
        options: OpenImRead,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if options
            .account
            .as_ref()
            .is_some_and(|id| id != &self.expected_account)
        {
            return Err(SessionError::AccountMismatch);
        }
        if message_cursor.len() > MAX_CURSOR
            || (!message_cursor.is_empty() && wire::decode_cursor(message_cursor).is_err())
            || options.contact_cursor.len() > 65_536
            || options.refresh.len() > 1024
            || options.refresh.iter().any(|id| !valid_openim_lookup(id))
            || (options.refresh_only && (options.legacy || options.notify.is_some()))
            || (options.legacy && options.notify.is_some())
        {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        use std::collections::{BTreeMap, VecDeque};
        use wechat_protocol::openim;
        let mut by_user = BTreeMap::new();
        let mut rooms = BTreeMap::new();
        let mut deleted = HashSet::new();
        let mut primary = options.contact_cursor;
        let mut shared = message_cursor.to_vec();
        let mut refresh = VecDeque::from(options.refresh);
        // CGI 810 participates in NewSync. CGI 15031 alone has its own buffer.
        // Never drain 810's continuation bit or substitute it for a failed 15031.
        if !options.refresh_only {
            for index in 0..32 {
                let before = current.clone();
                let guard = move || {
                    anyhow::ensure!(before(), "OpenIM sync scope ended");
                    Ok(())
                };
                let mut page = if options.legacy {
                    wechat_ext_compat::openim_ext::sync_openim_contacts_guarded(
                        &self.rpc,
                        message_cursor,
                        guard,
                    )
                    .await
                } else {
                    wechat_ext_compat::openim_ext::sync_openim_contact_stream_guarded(
                        &self.rpc,
                        &primary,
                        message_cursor,
                        index != 0,
                        options.notify,
                        guard,
                    )
                    .await
                }
                .map_err(classify)?;
                if !current() {
                    return Err(SessionError::Terminal);
                }
                if options.legacy {
                    shared = wire::apply_cursor(message_cursor, &page.next_cursor, 0)
                        .map_err(|_| SessionError::InvalidPage)?;
                    if shared.len() > MAX_CURSOR
                        || (!shared.is_empty() && wire::decode_cursor(&shared).is_err())
                    {
                        return Err(SessionError::InvalidPage);
                    }
                } else {
                    if page.has_more
                        && (page.next_cursor.is_empty()
                            || page.next_cursor == primary
                            || index == 31)
                    {
                        return Err(SessionError::InvalidPage);
                    }
                    if !page.next_cursor.is_empty() {
                        primary = std::mem::take(&mut page.next_cursor);
                    }
                }
                let superseded: HashSet<&str> = page
                    .contacts
                    .iter()
                    .map(|row| row.username.as_str())
                    .chain(page.rooms.iter().map(|row| row.username.as_str()))
                    .chain(page.deleted.iter().map(String::as_str))
                    .collect();
                refresh.retain(|id| !superseded.contains(id.as_str()));
                for id in std::mem::take(&mut page.refresh) {
                    if !valid_openim_lookup(&id) {
                        return Err(SessionError::InvalidPage);
                    }
                    if !refresh.contains(&id) {
                        refresh.push_back(id);
                    }
                    if refresh.len() > 1024 {
                        return Err(SessionError::InvalidPage);
                    }
                }
                for room in page.rooms.drain(..) {
                    rooms.insert(room.username.clone(), room);
                }
                page.merge_into(&mut by_user, &mut deleted);
                if by_user.len() + deleted.len() + rooms.len() > 10_000 {
                    return Err(SessionError::InvalidPage);
                }
                if options.legacy || !page.has_more {
                    break;
                }
            }
        }
        // A 404 is a lookup hint, never a deletion. Retain failed reads with the
        // committed page. Rotate the queue so a missing contact can't starve it.
        for _ in 0..refresh.len().min(8) {
            let Some(id) = refresh.pop_front() else { break };
            if !current() {
                return Err(SessionError::Terminal);
            }
            let before = current.clone();
            let guard = move || {
                anyhow::ensure!(before(), "OpenIM lookup scope ended");
                Ok(())
            };
            let result = if id.ends_with("@im.chatroom") {
                let request = openim::chatroom_contact_request(&id).map_err(classify)?;
                self.client
                    .contact_rpc_raw_guarded(&request, guard)
                    .await
                    .and_then(|raw| openim::decode_chatroom_contact(&raw, &id))
                    .map(|room| {
                        rooms.insert(id.clone(), room);
                    })
            } else {
                self.client
                    .lookup_openim_contact_raw_guarded(&id, None, None, guard)
                    .await
                    .and_then(|raw| {
                        wechat_ext_compat::openim_ext::decode_openim_contact_detail(&raw, &id)
                    })
                    .map(|contact| {
                        // A refresh alone cannot resurrect a removed relationship.
                        if !deleted.contains(&id)
                            && contact.contact_type.is_some_and(|flag| flag & 1 != 0)
                        {
                            by_user.insert(id.clone(), contact);
                        }
                    })
            };
            if !current() {
                return Err(SessionError::Terminal);
            }
            if let Err(error) = result {
                let reason = classify(error);
                if matches!(
                    reason,
                    SessionError::Terminal
                        | SessionError::ServiceRequiresApproval
                        | SessionError::AccountMismatch
                ) {
                    return Err(reason);
                }
                refresh.push_back(id);
            }
        }
        if by_user.len() + deleted.len() + rooms.len() > 10_000 {
            return Err(SessionError::InvalidPage);
        }
        let mut details: Vec<_> = by_user.into_values().collect();
        let corp_names = self
            .resolve_openim_details(&mut details, current.clone())
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        self.ensure_identity()?;
        let out: Vec<_> = details
            .iter()
            .zip(corp_names.iter())
            .map(|(detail, corp_name)| {
                let mut row = directory::openim_detail_view(detail, corp_name.as_deref());
                if let (Some(flag), Some(ext)) = (detail.contact_type, detail.ext_flag) {
                    if let Some(pref) = crate::thread_preferences::wecom(
                        &detail.username,
                        &self.expected_account,
                        flag,
                        ext,
                    ) {
                        let view = pref.view();
                        row["pinned"] = view["pinned"].clone();
                        row["muted"] = view["muted"].clone();
                        row["folded"] = view["directFolded"].clone();
                        row["preferenceVersion"] = view["version"].clone();
                    }
                }
                row
            })
            .chain(rooms.values().map(directory::openim_room_view))
            .collect();
        Ok(serde_json::json!({
            "kind":"openim_contacts","account":self.expected_account,"directoryNames":out,
            "openIMDeleted":deleted,"openIMContactCursor":primary,
            "sharedCursor":shared,"openIMRefresh":refresh
        }))
    }

    async fn resolve_openim_details<F>(
        &self,
        details: &mut [wechat_ext_compat::openim_ext::OpenImContactDetail],
        current: F,
    ) -> Vec<Option<String>>
    where
        F: Fn() -> bool + Clone + Send + 'static,
    {
        use std::collections::{BTreeMap, BTreeSet};

        let mut pending_by_app: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
        let mut apps_needing_default = BTreeSet::new();

        if let Ok(guard) = self.openim_corp_cache.lock() {
            for detail in details.iter() {
                let Some(app_id) = detail
                    .app_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };
                if let Some(wording_id) = detail
                    .desc_wording_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    let key = (app_id.to_owned(), wording_id.to_owned());
                    if !guard.contains_key(&key) {
                        pending_by_app
                            .entry(app_id.to_owned())
                            .or_default()
                            .insert(wording_id.to_owned());
                    }
                } else if !guard.contains_key(&(app_id.to_owned(), String::new())) {
                    apps_needing_default.insert(app_id.to_owned());
                }

                for field in &detail.custom_info {
                    if field.is_wording_id {
                        let key = (app_id.to_owned(), field.value.clone());
                        if !guard.contains_key(&key) {
                            pending_by_app
                                .entry(app_id.to_owned())
                                .or_default()
                                .insert(field.value.clone());
                        }
                    }
                }
            }
        }

        for app_id in apps_needing_default {
            pending_by_app.entry(app_id).or_default();
        }

        let mut rpc_batches = 0usize;
        'batches: for (app_id, ids) in pending_by_app {
            let id_list: Vec<String> = ids.into_iter().collect();
            let chunks: Vec<&[String]> = if id_list.is_empty() {
                vec![&[]]
            } else {
                id_list.chunks(16).collect()
            };
            for chunk in chunks {
                if rpc_batches >= 32 || !current() {
                    break 'batches;
                }
                rpc_batches += 1;
                let chunk_refs: Vec<&str> = chunk.iter().map(String::as_str).collect();
                let before_res = current.clone();
                if let Ok(res) =
                    wechat_ext_compat::openim_ext::fetch_openim_resource_wordings_guarded(
                        &self.rpc,
                        &app_id,
                        &chunk_refs,
                        move || {
                            anyhow::ensure!(before_res(), "OpenIM resource scope ended");
                            Ok(())
                        },
                    )
                    .await
                {
                    if let Ok(mut guard) = self.openim_corp_cache.lock() {
                        if guard.len() >= 1024 {
                            guard.clear();
                        }
                        if let Some(corp) = res.corp_name {
                            guard.insert((app_id.clone(), String::new()), corp);
                        }
                        for (id, wording) in res.wordings {
                            guard.insert((app_id.clone(), id), wording);
                        }
                    }
                }
            }
        }

        let guard = self.openim_corp_cache.lock().ok();
        let mut corp_names = Vec::with_capacity(details.len());
        for detail in details.iter_mut() {
            let app_id = detail
                .app_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned);
            let mut corp_name = None;
            if let (Some(app_id), Some(cache)) = (app_id.as_ref(), guard.as_ref()) {
                if let Some(wording_id) = detail
                    .desc_wording_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    corp_name = cache.get(&(app_id.clone(), wording_id.to_owned())).cloned();
                } else {
                    corp_name = cache.get(&(app_id.clone(), String::new())).cloned();
                }

                for field in &mut detail.custom_info {
                    if field.is_wording_id {
                        if let Some(resolved) = cache.get(&(app_id.clone(), field.value.clone())) {
                            field.value = resolved.clone();
                            field.is_wording_id = false;
                        }
                    }
                }
            }
            corp_names.push(corp_name);
        }
        corp_names
    }

    async fn contact_for_edit(
        &self,
        peer: &str,
        lease: wechat_protocol::AccountLease,
        allowed: Arc<AtomicBool>,
    ) -> Result<wire::ContactRecord, SessionError> {
        self.ensure_identity()?;
        if !crate::contact_remark::valid_peer(peer, &self.expected_account) {
            return Err(SessionError::InvalidPage);
        }
        let current = move || lease.current() && allowed.load(Ordering::Acquire);
        if !current() {
            return Err(SessionError::Terminal);
        }
        let guard = current.clone();
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(16),
            self.client
                .lookup_contacts_guarded(&[peer.to_owned()], move || {
                    anyhow::ensure!(guard(), "Contact lookup authorization ended");
                    Ok(())
                }),
        )
        .await
        .map_err(|_| SessionError::TransportUnavailable)?
        .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        directory::one_contact(result, peer).ok_or(SessionError::InvalidPage)
    }

    async fn read_remark(
        &self,
        peer: &str,
        lease: wechat_protocol::AccountLease,
        allowed: Arc<AtomicBool>,
    ) -> Result<(wire::ContactRecord, crate::contact_remark::Observed), SessionError> {
        let record = self.contact_for_edit(peer, lease, allowed).await?;
        let view = crate::contact_remark::observe(&record, &self.expected_account)
            .ok_or(SessionError::InvalidPage)?;
        Ok((record, view))
    }

    pub(crate) async fn open_remark(
        &mut self,
        peer: &str,
        allowed: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.contact_remarks.forget();
        let lease = self.client.account_lease().map_err(classify)?;
        let (_, view) = self.read_remark(peer, lease.clone(), allowed).await?;
        self.contact_remarks
            .observe(peer, &view, lease, std::time::Instant::now());
        Ok(view.view())
    }

    pub(crate) async fn submit_remark(
        &mut self,
        intent: crate::contact_remark::Intent,
        allowed: Arc<AtomicBool>,
    ) -> serde_json::Value {
        use crate::contact_remark::outcome;
        if self.ensure_identity().is_err()
            || !allowed.load(Ordering::Acquire)
            || self.contact_privacy.is_held(&intent.peer)
            || self.contact_removals.is_held(&intent.peer)
        {
            return outcome("not_submitted", None, false);
        }
        let lease = match self.contact_remarks.admit(
            &intent,
            &self.expected_account,
            std::time::Instant::now(),
        ) {
            Ok(lease) => lease,
            Err(status) => return outcome(status, None, false),
        };
        let (current, view) = match self
            .read_remark(&intent.peer, lease.clone(), allowed.clone())
            .await
        {
            Ok(value) => value,
            Err(error) => {
                return outcome(
                    "not_submitted",
                    None,
                    error == SessionError::ServiceRequiresApproval,
                )
            }
        };
        if view.version != intent.expected_version {
            self.contact_remarks
                .observe(&intent.peer, &view, lease, std::time::Instant::now());
            return outcome("stale", Some(&view), false);
        }
        if view.remark == intent.desired {
            self.contact_remarks
                .observe(&intent.peer, &view, lease, std::time::Instant::now());
            return outcome("confirmed", Some(&view), false);
        }
        let Ok(rpc) = wechat_protocol::contact_remark_request(&current, &intent.desired) else {
            return outcome("not_submitted", None, false);
        };
        let packet_shape = wechat_protocol::GroupRpc {
            cgi: rpc.cgi,
            path: rpc.path.clone(),
            opcode: Some(2),
            body: Vec::new(),
        };
        let fence = lease.clone();
        let permitted = allowed.clone();
        let raw = tokio::time::timeout(
            std::time::Duration::from_secs(20),
            self.client.contact_rpc_raw_guarded(&rpc, move || {
                if fence.current() && permitted.load(Ordering::Acquire) {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Remark authorization ended")
                        .context(NativeRequestNotSubmitted))
                }
            }),
        )
        .await;
        let status = match raw {
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => {
                return outcome("not_submitted", None, false)
            }
            Ok(Err(error)) if is_session_rejected(&error) => {
                self.contact_remarks.hold(intent);
                return outcome("needs_review", None, true);
            }
            Ok(Ok(raw)) => match wechat_protocol::decode_group_mutation(&packet_shape, &raw, &[]) {
                Ok(reply) if reply.accepted && !reply.uncertain => "awaiting_readback",
                Ok(reply) if !reply.uncertain => return outcome("rejected", None, false),
                _ => "needs_review",
            },
            _ => "needs_review",
        };
        match self.read_remark(&intent.peer, lease.clone(), allowed).await {
            Ok((_, observed)) if observed.remark == intent.desired => {
                self.contact_remarks.observe(
                    &intent.peer,
                    &observed,
                    lease,
                    std::time::Instant::now(),
                );
                outcome("confirmed", Some(&observed), false)
            }
            Ok((_, observed)) => {
                self.contact_remarks.hold(intent);
                outcome(status, Some(&observed), false)
            }
            Err(error) => {
                self.contact_remarks.hold(intent);
                outcome(status, None, error == SessionError::ServiceRequiresApproval)
            }
        }
    }

    async fn read_privacy(
        &self,
        peer: &str,
        lease: wechat_protocol::AccountLease,
        allowed: Arc<AtomicBool>,
    ) -> Result<crate::contact_privacy::Observed, SessionError> {
        let record = self.contact_for_edit(peer, lease, allowed).await?;
        crate::contact_privacy::observe(&record, &self.expected_account)
            .ok_or(SessionError::InvalidPage)
    }

    pub(crate) async fn open_contact_privacy(
        &mut self,
        peer: &str,
        allowed: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.contact_privacy.forget();
        let lease = self.client.account_lease().map_err(classify)?;
        let view = self.read_privacy(peer, lease.clone(), allowed).await?;
        self.contact_privacy.observe(
            peer,
            &view.version,
            &view.settings,
            lease,
            std::time::Instant::now(),
        );
        Ok(view.view())
    }

    pub(crate) async fn submit_contact_privacy(
        &mut self,
        intent: crate::contact_privacy::Intent,
        allowed: Arc<AtomicBool>,
    ) -> serde_json::Value {
        use crate::contact_privacy::{outcome, result, Receipt};
        if self.ensure_identity().is_err()
            || !allowed.load(Ordering::Acquire)
            || intent.account != self.expected_account
            || !crate::contact_remark::valid_peer(&intent.peer, &self.expected_account)
            || self.contact_remarks.is_held(&intent.peer)
            || self.contact_removals.is_held(&intent.peer)
        {
            return outcome("not_submitted", None, false);
        }
        let lease = match self.contact_privacy.admit(
            &intent.peer,
            &intent.expected_version,
            &intent.operation,
            std::time::Instant::now(),
        ) {
            Ok(lease) => lease,
            Err(status) => return outcome(status, None, false),
        };
        let before = match self
            .read_privacy(&intent.peer, lease.clone(), allowed.clone())
            .await
        {
            Ok(view) => view,
            Err(error) => {
                return outcome(
                    "not_submitted",
                    None,
                    error == SessionError::ServiceRequiresApproval,
                )
            }
        };
        if before.version != intent.expected_version || before.settings == intent.desired {
            let status = if before.version != intent.expected_version {
                "stale"
            } else {
                "confirmed"
            };
            self.contact_privacy.observe(
                &intent.peer,
                &before.version,
                &before.settings,
                lease,
                std::time::Instant::now(),
            );
            return outcome(status, Some(&before), false);
        }
        let fence = lease.clone();
        let permitted = allowed.clone();
        let raw = tokio::time::timeout(
            std::time::Duration::from_secs(20),
            self.client.update_contact_privacy_guarded(
                &intent.peer,
                before.settings,
                intent.desired,
                move || {
                    if fence.current() && permitted.load(Ordering::Acquire) {
                        Ok(())
                    } else {
                        Err(anyhow::anyhow!("Privacy authorization ended")
                            .context(NativeRequestNotSubmitted))
                    }
                },
            ),
        )
        .await;
        let receipt = match raw {
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => {
                return outcome("not_submitted", None, false)
            }
            Ok(Err(error)) if is_session_rejected(&error) => Receipt::AuthorizationEnded,
            Ok(Ok(reply)) => {
                crate::contact_privacy::classify(&reply, before.settings, intent.desired)
            }
            _ => Receipt::Unknown,
        };
        let (status, partial) = match receipt {
            Receipt::Rejected => return outcome("rejected", None, false),
            Receipt::AuthorizationEnded => {
                self.contact_privacy.hold(intent.peer, intent.desired, None);
                return outcome("needs_review", None, true);
            }
            Receipt::Partial(settings) => ("partial_pending", Some(settings)),
            Receipt::Accepted => ("awaiting_readback", None),
            Receipt::Unknown => ("needs_review", None),
        };
        match self
            .read_privacy(&intent.peer, lease.clone(), allowed)
            .await
        {
            Ok(view) if view.settings == intent.desired || Some(view.settings) == partial => {
                self.contact_privacy.observe(
                    &intent.peer,
                    &view.version,
                    &view.settings,
                    lease,
                    std::time::Instant::now(),
                );
                outcome(
                    if view.settings == intent.desired {
                        "confirmed"
                    } else {
                        "partial"
                    },
                    Some(&view),
                    false,
                )
            }
            Ok(view) => {
                self.contact_privacy
                    .hold(intent.peer, intent.desired, partial);
                result(status, Some(&view), false, partial)
            }
            Err(error) => {
                self.contact_privacy
                    .hold(intent.peer, intent.desired, partial);
                result(
                    status,
                    None,
                    error == SessionError::ServiceRequiresApproval,
                    partial,
                )
            }
        }
    }

    async fn read_contact_removal(
        &self,
        peer: &str,
        lease: wechat_protocol::AccountLease,
        allowed: Arc<AtomicBool>,
    ) -> Result<crate::contact_removal::Observed, SessionError> {
        let record = self.contact_for_edit(peer, lease, allowed).await?;
        crate::contact_removal::observe(&record, &self.expected_account)
            .ok_or(SessionError::InvalidPage)
    }

    pub(crate) async fn open_contact_removal(
        &mut self,
        peer: &str,
        allowed: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.contact_removals.forget();
        let lease = self.client.account_lease().map_err(classify)?;
        let view = self
            .read_contact_removal(peer, lease.clone(), allowed)
            .await?;
        self.contact_removals.observe(
            peer,
            &view.version,
            &view.member,
            lease,
            std::time::Instant::now(),
        );
        Ok(view.view())
    }

    pub(crate) async fn submit_contact_removal(
        &mut self,
        intent: crate::contact_removal::Intent,
        allowed: Arc<AtomicBool>,
    ) -> serde_json::Value {
        use crate::contact_removal::{outcome, Receipt};
        if self.ensure_identity().is_err()
            || !allowed.load(Ordering::Acquire)
            || intent.account != self.expected_account
            || !crate::contact_remark::valid_peer(&intent.peer, &self.expected_account)
            || self.contact_remarks.is_held(&intent.peer)
            || self.contact_privacy.is_held(&intent.peer)
        {
            return outcome("not_submitted", None, false);
        }
        let lease = match self.contact_removals.admit(
            &intent.peer,
            &intent.expected_version,
            &intent.operation,
            std::time::Instant::now(),
        ) {
            Ok(lease) => lease,
            Err(status) => return outcome(status, None, false),
        };
        let before = match self
            .read_contact_removal(&intent.peer, lease.clone(), allowed.clone())
            .await
        {
            Ok(view) => view,
            Err(error) => {
                return outcome(
                    "not_submitted",
                    None,
                    error == SessionError::ServiceRequiresApproval,
                )
            }
        };
        if !before.member {
            return outcome("confirmed", Some(&before), false);
        }
        if before.version != intent.expected_version {
            self.contact_removals.observe(
                &intent.peer,
                &before.version,
                &before.member,
                lease,
                std::time::Instant::now(),
            );
            return outcome("stale", Some(&before), false);
        }
        let fence = lease.clone();
        let permitted = allowed.clone();
        let raw = tokio::time::timeout(
            std::time::Duration::from_secs(20),
            self.client.remove_contact_guarded(&intent.peer, move || {
                if fence.current() && permitted.load(Ordering::Acquire) {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Contact removal authorization ended")
                        .context(NativeRequestNotSubmitted))
                }
            }),
        )
        .await;
        let receipt = match raw {
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => {
                return outcome("not_submitted", None, false)
            }
            Ok(Err(error)) if is_session_rejected(&error) => Receipt::AuthorizationEnded,
            Ok(Ok(reply)) => crate::contact_removal::receipt(&reply),
            _ => Receipt::Unknown,
        };
        let status = match receipt {
            Receipt::AuthorizationEnded => {
                self.contact_removals.hold(intent.peer, false, None);
                return outcome("needs_review", None, true);
            }
            Receipt::Rejected => return outcome("rejected", None, false),
            Receipt::Accepted => "awaiting_readback",
            Receipt::Unknown => "needs_review",
        };
        match self
            .read_contact_removal(&intent.peer, lease, allowed)
            .await
        {
            Ok(view) if !view.member => outcome("confirmed", Some(&view), false),
            Ok(view) => {
                self.contact_removals.hold(intent.peer, false, None);
                outcome(status, Some(&view), false)
            }
            Err(error) => {
                self.contact_removals.hold(intent.peer, false, None);
                outcome(status, None, error == SessionError::ServiceRequiresApproval)
            }
        }
    }

    pub(crate) async fn create_chatroom(
        &mut self,
        intent: crate::group_creation::Intent,
        allowed: Arc<AtomicBool>,
    ) -> serde_json::Value {
        use crate::group_creation::{exact_friends, outcome, receipt};
        if self.ensure_identity().is_err()
            || !allowed.load(Ordering::Acquire)
            || !intent.valid(&self.expected_account)
            || intent
                .members
                .iter()
                .any(|peer| self.contact_removals.is_held(peer))
        {
            return outcome(&intent, "not_submitted", false);
        }
        let Ok(lease) = self.client.account_lease() else {
            return outcome(&intent, "not_submitted", false);
        };
        if !self.group_creations.admit(&intent) {
            return outcome(&intent, "not_submitted", false);
        }
        let current = move || lease.current() && allowed.load(Ordering::Acquire);
        // GetContact takes at most two identities at a time. A missing,
        // non-friend, foreign, or partial result prevents the entire mutation.
        let verification = tokio::time::timeout(std::time::Duration::from_secs(50), async {
            for chunk in intent.members.chunks(2) {
                let fence = current.clone();
                let found = self
                    .client
                    .lookup_contacts_guarded(chunk, move || {
                        anyhow::ensure!(fence(), "Group verification authorization ended");
                        Ok(())
                    })
                    .await
                    .map_err(classify)?;
                if !exact_friends(&found, chunk, &self.expected_account) {
                    return Err(SessionError::InvalidPage);
                }
            }
            Ok(())
        })
        .await;
        match verification {
            Ok(Ok(())) if current() => {}
            Ok(Err(SessionError::ServiceRequiresApproval)) => {
                return outcome(&intent, "not_submitted", true)
            }
            _ => return outcome(&intent, "not_submitted", false),
        }
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(20),
            self.client.create_chatroom_guarded(
                &intent.members,
                intent.name.as_deref(),
                move || {
                    if current() {
                        Ok(())
                    } else {
                        Err(anyhow::anyhow!("Group creation authorization ended")
                            .context(NativeRequestNotSubmitted))
                    }
                },
            ),
        )
        .await;
        let response = match result {
            Ok(Ok(reply)) => receipt(&intent, reply),
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => {
                outcome(&intent, "not_submitted", false)
            }
            Ok(Err(error)) if is_session_rejected(&error) => outcome(&intent, "needs_review", true),
            _ => outcome(&intent, "needs_review", false),
        };
        if response["status"] == "needs_review" {
            self.group_creations.held.insert(intent.membership_key());
        }
        response
    }

    async fn read_group_management(
        &self,
        room: &str,
        allow_departure: bool,
        lease: wechat_protocol::AccountLease,
        allowed: Arc<AtomicBool>,
    ) -> Result<crate::group_management::RoomRead, SessionError> {
        use crate::group_management::{membership, observe, RoomRead};
        self.ensure_identity()?;
        if !crate::group_management::valid_room(room) {
            return Err(SessionError::InvalidConfiguration);
        }
        let current = move || lease.current() && allowed.load(Ordering::Acquire);
        if !current() {
            return Err(SessionError::Terminal);
        }
        let contact_fence = current.clone();
        let roster_fence = current.clone();
        let (contact, roster) = tokio::time::timeout(std::time::Duration::from_secs(24), async {
            let contact = match self
                .client
                .lookup_contacts_guarded(&[room.to_owned()], move || {
                    anyhow::ensure!(contact_fence(), "Room contact lookup authorization ended");
                    Ok(())
                })
                .await
                .map_err(classify)
            {
                Ok(result) => directory::one_contact(result, room),
                Err(error) if allow_departure && error != SessionError::ServiceRequiresApproval => {
                    None
                }
                Err(error) => return Err(error),
            };
            if !allow_departure && contact.is_none() {
                return Err(SessionError::InvalidPage);
            }
            let roster = match self
                .client
                .lookup_room_guarded(room, 0, move || {
                    anyhow::ensure!(roster_fence(), "Room roster lookup authorization ended");
                    Ok(())
                })
                .await
                .map_err(classify)
            {
                Ok(roster) => Some(roster),
                Err(error) if allow_departure && error != SessionError::ServiceRequiresApproval => {
                    None
                }
                Err(error) => return Err(error),
            };
            Ok((contact, roster))
        })
        .await
        .map_err(|_| SessionError::TransportUnavailable)??;
        if !current() {
            return Err(SessionError::Terminal);
        }
        match membership(
            contact.as_ref(),
            roster.as_ref(),
            &self.expected_account,
            room,
        ) {
            Some(false) if allow_departure => return Ok(RoomRead::Departed),
            Some(true) => {}
            _ => return Err(SessionError::InvalidPage),
        }
        let (Some(contact), Some(roster)) = (contact, roster) else {
            return Err(SessionError::InvalidPage);
        };
        let detail_fence = current.clone();
        let detail = match tokio::time::timeout(
            std::time::Duration::from_secs(12),
            self.client.group_detail_guarded(room, move || {
                anyhow::ensure!(detail_fence(), "Group details authorization ended");
                Ok(())
            }),
        )
        .await
        {
            Ok(Ok(detail)) => Some(detail),
            Ok(Err(error)) if is_session_rejected(&error) => {
                return Err(SessionError::ServiceRequiresApproval)
            }
            _ => None, // Missing announcement data does not disable unrelated edits.
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        observe(&contact, roster, &self.expected_account, room, detail)
            .map(RoomRead::Joined)
            .ok_or(SessionError::InvalidPage)
    }

    pub(crate) async fn group_announcement(
        &self,
        room: &str,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if !crate::group_management::valid_room(room) {
            return Err(SessionError::InvalidConfiguration);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let room_fence = current.clone();
        let roster = self
            .client
            .lookup_room_guarded(room, 0, move || {
                anyhow::ensure!(room_fence(), "Group membership read authorization ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current()
            || crate::group_management::membership(
                None,
                Some(&roster),
                &self.expected_account,
                room,
            ) != Some(true)
        {
            return Err(SessionError::Terminal);
        }
        let detail_fence = current.clone();
        let detail = self
            .client
            .group_detail_guarded(room, move || {
                anyhow::ensure!(detail_fence(), "Announcement read authorization ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        crate::group_management::announcement_view(&detail, room).ok_or(SessionError::InvalidPage)
    }

    pub(crate) async fn open_group_management(
        &mut self,
        room: &str,
        check_departure: bool,
        allowed: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        use crate::group_management::RoomRead;
        self.group_management.forget();
        let lease = self.client.account_lease().map_err(classify)?;
        match self
            .read_group_management(room, check_departure, lease.clone(), allowed)
            .await?
        {
            RoomRead::Joined(observed) => {
                self.group_management.observed(&observed, lease);
                Ok(serde_json::json!({"snapshot":observed.view(&self.expected_account)}))
            }
            RoomRead::Departed => {
                self.group_management.departed(room);
                Ok(serde_json::json!({"departedRoom":room}))
            }
        }
    }

    pub(crate) async fn edit_group(
        &mut self,
        intent: crate::group_management::Intent,
        allowed: Arc<AtomicBool>,
    ) -> serde_json::Value {
        use crate::contact_removal::{receipt, Receipt};
        use crate::group_management::{departed_outcome, outcome, RoomRead};
        let Some(room) = intent.valid_room_for(&self.expected_account) else {
            return outcome(&intent, "not_submitted", None, false);
        };
        if self.ensure_identity().is_err() || !allowed.load(Ordering::Acquire) {
            return outcome(&intent, "not_submitted", None, false);
        }
        let lease = match self.group_management.admit(room, &intent) {
            Ok(lease) => lease,
            Err(status) => return outcome(&intent, status, None, false),
        };
        if let wechat_protocol::GroupMutation::AddMembers { members, .. } = &intent.change {
            if members
                .iter()
                .any(|peer| self.contact_removals.is_held(peer))
            {
                return outcome(&intent, "not_submitted", None, false);
            }
            let checked = tokio::time::timeout(std::time::Duration::from_secs(50), async {
                for chunk in members.chunks(2) {
                    let scope = lease.clone();
                    let permission = allowed.clone();
                    let lookup = self
                        .client
                        .lookup_contacts_guarded(chunk, move || {
                            anyhow::ensure!(
                                scope.current() && permission.load(Ordering::Acquire),
                                "Group invite verification ended"
                            );
                            Ok(())
                        })
                        .await
                        .map_err(classify)?;
                    if !crate::group_creation::exact_friends(&lookup, chunk, &self.expected_account)
                    {
                        return Err(SessionError::InvalidPage);
                    }
                }
                Ok(())
            })
            .await;
            match checked {
                Ok(Ok(())) => {}
                Ok(Err(SessionError::ServiceRequiresApproval)) => {
                    return outcome(&intent, "not_submitted", None, true)
                }
                _ => return outcome(&intent, "not_submitted", None, false),
            }
        }
        let before = match self
            .read_group_management(room, false, lease.clone(), allowed.clone())
            .await
        {
            Ok(RoomRead::Joined(observed)) => observed,
            Ok(RoomRead::Departed) => return outcome(&intent, "not_submitted", None, false),
            Err(error) => {
                return outcome(
                    &intent,
                    "not_submitted",
                    None,
                    error == SessionError::ServiceRequiresApproval,
                )
            }
        };
        if before.matches(&intent.change)
            || before.version != intent.expected_version
            || !before.permits(&intent.change, &self.expected_account)
        {
            self.group_management.observed(&before, lease);
            return outcome(
                &intent,
                if before.matches(&intent.change) {
                    "confirmed"
                } else {
                    "stale"
                },
                Some(&before),
                false,
            );
        }
        let fence = lease.clone();
        let permission = allowed.clone();
        let leaving = matches!(intent.change, wechat_protocol::GroupMutation::Leave { .. });
        let before_submit = move || {
            if fence.current() && permission.load(Ordering::Acquire) {
                Ok(())
            } else {
                Err(anyhow::anyhow!("Room edit authorization ended")
                    .context(NativeRequestNotSubmitted))
            }
        };
        let raw = if leaving {
            tokio::time::timeout(
                std::time::Duration::from_secs(60),
                self.client.leave_chatroom_guarded(room, before_submit),
            )
            .await
        } else {
            tokio::time::timeout(
                std::time::Duration::from_secs(20),
                self.client
                    .edit_chatroom_guarded(&intent.change, before_submit),
            )
            .await
        };
        let receipt = match raw {
            Ok(Ok(value)) => receipt(&value),
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => {
                return outcome(&intent, "not_submitted", None, false)
            }
            Ok(Err(error)) if is_session_rejected(&error) => Receipt::AuthorizationEnded,
            _ => Receipt::Unknown,
        };
        match receipt {
            Receipt::Accepted if leaving => {
                // The sequence reports Accepted only for the final Quit command.
                self.group_management.departed(room);
                return departed_outcome(&intent, room);
            }
            Receipt::Rejected => return outcome(&intent, "rejected", None, false),
            Receipt::AuthorizationEnded => {
                self.group_management.hold(room, intent.change.clone());
                return outcome(&intent, "needs_review", None, true);
            }
            _ => {}
        }
        let after = self
            .read_group_management(room, leaving, lease.clone(), allowed)
            .await;
        match after {
            Ok(RoomRead::Departed) => {
                self.group_management.departed(room);
                departed_outcome(&intent, room)
            }
            Ok(RoomRead::Joined(value)) if value.matches(&intent.change) => {
                self.group_management.observed(&value, lease);
                outcome(&intent, "confirmed", Some(&value), false)
            }
            Ok(RoomRead::Joined(value)) => {
                self.group_management.hold(room, intent.change.clone());
                outcome(&intent, "needs_review", Some(&value), false)
            }
            Err(error) => {
                self.group_management.hold(room, intent.change.clone());
                outcome(
                    &intent,
                    "needs_review",
                    None,
                    error == SessionError::ServiceRequiresApproval,
                )
            }
        }
    }

    pub(crate) async fn group_qrcode(
        &self,
        room: &str,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        use base64::{engine::general_purpose::STANDARD, Engine};
        self.ensure_identity()?;
        if !crate::group_management::valid_room(room) {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        let qr =
            wechat_ext_compat::group_ext::fetch_group_qrcode_guarded(&self.rpc, room, move || {
                anyhow::ensure!(before(), "Group QR scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        Ok(serde_json::json!({
            "room": room,
            "imageBase64": STANDARD.encode(&qr.image_bytes),
            "footerWording": qr.footer_wording,
            "revokeId": qr.revoke_id,
            "revokeWording": qr.revoke_wording,
        }))
    }

    pub(crate) async fn set_group_remark(
        &self,
        room: &str,
        remark: &str,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let trimmed = remark.trim();
        if !crate::group_management::valid_room(room)
            || trimmed.len() > wechat_protocol::MAX_CONTACT_REMARK_BYTES
            || (!trimmed.is_empty() && !crate::group_creation::valid_display(trimmed))
        {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before_lookup = current.clone();
        let result = self
            .client
            .lookup_contacts_guarded(&[room.to_owned()], move || {
                anyhow::ensure!(before_lookup(), "Group remark lookup scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        let record =
            crate::directory::one_contact(result, room).ok_or(SessionError::InvalidPage)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before_write = current.clone();
        wechat_ext_compat::group_ext::set_group_remark_guarded(
            &self.rpc,
            &record,
            trimmed,
            move || {
                anyhow::ensure!(before_write(), "Group remark write scope ended");
                Ok(())
            },
        )
        .await
        .map_err(classify)?;
        Ok(serde_json::json!({
            "accepted": true,
            "remark": trimmed,
        }))
    }

    pub(crate) async fn set_group_saved_to_contacts(
        &self,
        room: &str,
        saved: bool,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if !crate::group_management::valid_room(room) {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before_lookup = current.clone();
        let result = self
            .client
            .lookup_contacts_guarded(&[room.to_owned()], move || {
                anyhow::ensure!(before_lookup(), "Group save lookup scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        let record =
            crate::directory::one_contact(result, room).ok_or(SessionError::InvalidPage)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before_write = current.clone();
        wechat_ext_compat::group_ext::set_group_saved_to_contacts_guarded(
            &self.rpc,
            &record,
            saved,
            move || {
                anyhow::ensure!(before_write(), "Group save write scope ended");
                Ok(())
            },
        )
        .await
        .map_err(classify)?;
        Ok(serde_json::json!({
            "accepted": true,
            "saved": saved,
        }))
    }

    async fn read_thread_preferences(
        &self,
        thread: &str,
        lease: wechat_protocol::AccountLease,
        allowed: Arc<AtomicBool>,
    ) -> Result<crate::thread_preferences::Snapshot, SessionError> {
        self.ensure_identity()?;
        if !crate::thread_preferences::valid_target(thread, &self.expected_account) {
            return Err(SessionError::InvalidConfiguration);
        }
        let current = move || lease.current() && allowed.load(Ordering::Acquire);
        if !current() {
            return Err(SessionError::Terminal);
        }
        let contact_fence = current.clone();
        let roster_fence = current.clone();
        let observed = tokio::time::timeout(std::time::Duration::from_secs(24), async {
            if wechat_protocol::clawbot::is_clawbot_chat(thread) {
                let state = self.client.export_account_state().map_err(classify)?;
                let rpc = wechat_protocol::clawbot::contacts_request(&state, &[thread.to_owned()])
                    .map_err(|_| SessionError::InvalidConfiguration)?;
                let raw = self
                    .client
                    .contact_rpc_raw_guarded(&rpc, || {
                        anyhow::ensure!(contact_fence(), "ClawBot scope ended");
                        Ok(())
                    })
                    .await
                    .map_err(classify)?;
                let records =
                    wechat_protocol::clawbot::decode_contacts_response(&raw).map_err(classify)?;
                let record = records
                    .into_iter()
                    .find(|r| r.username == thread)
                    .ok_or(SessionError::InvalidPage)?;
                return crate::thread_preferences::clawbot(record, thread, &self.expected_account)
                    .ok_or(SessionError::InvalidPage);
            }
            if thread.ends_with("@openim") {
                let raw = self
                    .client
                    .lookup_openim_contact_raw_guarded(thread, None, None, || {
                        anyhow::ensure!(contact_fence(), "WeCom scope ended");
                        Ok(())
                    })
                    .await
                    .map_err(classify)?;
                let record = wechat_protocol::openim::decode_contact_reply(&raw, thread)
                    .map_err(classify)?;
                return crate::thread_preferences::wecom(
                    thread,
                    &self.expected_account,
                    record.flag,
                    record.ext_flag,
                )
                .ok_or(SessionError::InvalidPage);
            }
            let lookup = self
                .client
                .lookup_contacts_guarded(&[thread.to_owned()], move || {
                    anyhow::ensure!(
                        contact_fence(),
                        "Conversation contact read authorization ended"
                    );
                    Ok(())
                })
                .await
                .map_err(classify)?;
            let record = directory::one_contact(lookup, thread).ok_or(SessionError::InvalidPage)?;
            let mut joined = false;
            if thread.ends_with("@chatroom") {
                let membership = crate::group_management::membership(
                    Some(&record),
                    None,
                    &self.expected_account,
                    thread,
                );
                joined = match membership {
                    Some(value) => value,
                    None => {
                        let roster = self
                            .client
                            .lookup_room_guarded(thread, 0, move || {
                                anyhow::ensure!(
                                    roster_fence(),
                                    "Conversation roster authorization ended"
                                );
                                Ok(())
                            })
                            .await
                            .map_err(classify)?;
                        crate::group_management::membership(
                            Some(&record),
                            Some(&roster),
                            &self.expected_account,
                            thread,
                        ) == Some(true)
                    }
                };
            }
            crate::thread_preferences::observe(record, thread, &self.expected_account, joined)
                .ok_or(SessionError::InvalidPage)
        })
        .await
        .map_err(|_| SessionError::TransportUnavailable)??;
        if current() {
            Ok(observed)
        } else {
            Err(SessionError::Terminal)
        }
    }

    pub(crate) async fn open_thread_preferences(
        &mut self,
        thread: &str,
        allowed: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.thread_preferences.forget();
        let lease = self.client.account_lease().map_err(classify)?;
        let view = self
            .read_thread_preferences(thread, lease.clone(), allowed)
            .await?;
        self.thread_preferences.observed(&view, lease);
        Ok(view.view())
    }

    pub(crate) async fn edit_thread_preference(
        &mut self,
        intent: crate::thread_preferences::Intent,
        allowed: Arc<AtomicBool>,
    ) -> serde_json::Value {
        use crate::contact_removal::{receipt, Receipt};
        use crate::thread_preferences::outcome;
        if !intent.valid(&self.expected_account)
            || self.ensure_identity().is_err()
            || !allowed.load(Ordering::Acquire)
            || self.contact_removals.is_held(&intent.thread)
        {
            return outcome(&intent, "not_submitted", None, false);
        }
        let lease = match self.thread_preferences.admit(&intent) {
            Ok(lease) => lease,
            Err(status) => return outcome(&intent, status, None, false),
        };
        let view = match self
            .read_thread_preferences(&intent.thread, lease.clone(), allowed.clone())
            .await
        {
            Ok(view) => view,
            Err(error) => {
                return outcome(
                    &intent,
                    "not_submitted",
                    None,
                    error == SessionError::ServiceRequiresApproval,
                )
            }
        };
        if view.version != intent.expected_version || !view.permits(&intent) {
            self.thread_preferences.observed(&view, lease);
            return outcome(
                &intent,
                if view.matches(&intent) {
                    "confirmed"
                } else {
                    "stale"
                },
                Some(&view),
                false,
            );
        }
        let fence = lease.clone();
        let permitted = allowed.clone();
        let before_submit = || {
            if fence.current() && permitted.load(Ordering::Acquire) {
                Ok(())
            } else {
                Err(
                    anyhow::anyhow!("Conversation preference authorization ended")
                        .context(NativeRequestNotSubmitted),
                )
            }
        };
        let send = async {
            if let Some(record) = &view.record {
                let reply = self
                    .client
                    .set_thread_preference_guarded(record, &intent.action(), before_submit)
                    .await?;
                return Ok::<_, anyhow::Error>(receipt(&reply));
            }
            use wechat_protocol::protobuf as p;
            if wechat_protocol::clawbot::is_clawbot_chat(&intent.thread) {
                let state = self.client.export_account_state()?;
                let step = view
                    .clawbot_request(&state, &intent)
                    .map_err(|e| e.context(NativeRequestNotSubmitted))?;
                let raw = self
                    .client
                    .contact_rpc_raw_guarded(&step, before_submit)
                    .await?;
                let code = p::base_code(&p::decode(&raw)?)?;
                return Ok(if code == ServiceRejected::SESSION_REJECTED {
                    Receipt::AuthorizationEnded
                } else if code == 0 {
                    Receipt::Accepted
                } else {
                    Receipt::Rejected
                });
            }
            let steps = view
                .wecom_requests(&intent)
                .map_err(|e| e.context(NativeRequestNotSubmitted))?;
            for (index, step) in steps.iter().enumerate() {
                let raw = match self
                    .client
                    .contact_rpc_raw_guarded(step, before_submit)
                    .await
                {
                    Ok(raw) => raw,
                    Err(e) if index == 0 || is_session_rejected(&e) => return Err(e),
                    Err(_) => return Ok(Receipt::Unknown),
                };
                let code = p::base_code(&p::decode(&raw)?)?;
                if code == ServiceRejected::SESSION_REJECTED {
                    return Ok(Receipt::AuthorizationEnded);
                }
                if code != 0 {
                    return Ok(if index == 0 {
                        Receipt::Rejected
                    } else {
                        Receipt::Unknown
                    });
                }
                // Only an unambiguous first acknowledgement authorizes the
                // reviewed second change (unpin after fold, or unfold first).
                wechat_protocol::decode_contact_request(&raw)?;
            }
            Ok(Receipt::Accepted)
        };
        let receipt = match tokio::time::timeout(std::time::Duration::from_secs(45), send).await {
            Ok(Ok(value)) => value,
            Ok(Err(e)) if e.is::<NativeRequestNotSubmitted>() => {
                return outcome(&intent, "not_submitted", None, false)
            }
            Ok(Err(e)) if is_session_rejected(&e) => Receipt::AuthorizationEnded,
            _ => Receipt::Unknown,
        };
        match receipt {
            Receipt::Rejected => return outcome(&intent, "rejected", None, false),
            Receipt::AuthorizationEnded => {
                let response = outcome(&intent, "needs_review", None, true);
                self.thread_preferences.hold(intent);
                return response;
            }
            _ => {}
        }
        match self
            .read_thread_preferences(&intent.thread, lease.clone(), allowed)
            .await
        {
            Ok(after) if after.matches(&intent) => {
                self.thread_preferences.observed(&after, lease);
                outcome(&intent, "confirmed", Some(&after), false)
            }
            Ok(after) => {
                let response = outcome(&intent, "needs_review", Some(&after), false);
                self.thread_preferences.hold(intent);
                response
            }
            Err(error) => {
                let response = outcome(
                    &intent,
                    "needs_review",
                    None,
                    error == SessionError::ServiceRequiresApproval,
                );
                self.thread_preferences.hold(intent);
                response
            }
        }
    }

    pub(crate) async fn notify_conversation_read(
        &mut self,
        intent: crate::read_sync::Intent,
        authorized: Arc<AtomicBool>,
    ) -> serde_json::Value {
        if !intent.valid(&self.expected_account)
            || self.ensure_identity().is_err()
            || !authorized.load(Ordering::Acquire)
            || self.contact_removals.is_held(&intent.boundary.thread)
        {
            return intent.outcome("not_submitted", false);
        }
        if !self.read_notifications.can_submit(&intent.boundary) {
            return intent.outcome("needs_review", false);
        }
        let Ok(lease) = self.client.account_lease() else {
            return intent.outcome("not_submitted", false);
        };
        let notification = intent.notification();
        let outcome = if wechat_protocol::clawbot::is_clawbot_chat(&notification.peer_username) {
            if !(lease.current() && authorized.load(Ordering::Acquire)) {
                return intent.outcome("not_submitted", false);
            }
            tokio::time::timeout(
                std::time::Duration::from_secs(20),
                self.client.notify_clawbot_read(&notification),
            )
            .await
        } else {
            tokio::time::timeout(
                std::time::Duration::from_secs(20),
                self.client
                    .notify_read_session_guarded(&notification, move || {
                        if lease.current() && authorized.load(Ordering::Acquire) {
                            Ok(())
                        } else {
                            Err(anyhow::anyhow!("Read notification scope ended")
                                .context(NativeRequestNotSubmitted))
                        }
                    }),
            )
            .await
        };
        let (status, approval) = match outcome {
            Ok(Err(error)) if error.is::<NativeRequestNotSubmitted>() => {
                return intent.outcome("not_submitted", false)
            }
            Ok(Err(error)) if is_session_rejected(&error) => ("needs_review", true),
            Ok(Ok(reply))
                if reply.service_code == wechat_protocol::ServiceRejected::SESSION_REJECTED =>
            {
                ("rejected", true)
            }
            Ok(Ok(reply)) if reply.accepted => ("accepted", false),
            Ok(Ok(_)) => ("rejected", false),
            _ => ("needs_review", false),
        };
        self.read_notifications.record_submission(&intent.boundary);
        intent.outcome(status, approval)
    }

    pub(crate) async fn own_account_nickname(
        &self,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let own = self.bound_account()?.to_owned();
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        let result = self
            .client
            .lookup_contacts_guarded(std::slice::from_ref(&own), move || {
                anyhow::ensure!(before(), "Account nickname scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        self.ensure_identity()?;
        directory::own_account_nickname(result, &own).ok_or(SessionError::InvalidPage)
    }

    pub(crate) async fn conversation_contacts(
        &self,
        peers: Vec<String>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if !directory::valid_conversation_peers(&peers, &self.expected_account) {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        let result = self
            .client
            .lookup_contacts_guarded(&peers, move || {
                anyhow::ensure!(before(), "Conversation metadata scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        directory::conversation_contacts(result, &peers).ok_or(SessionError::InvalidPage)
    }

    async fn lookup_wxa_peer_meta(
        &self,
        peer: &str,
    ) -> Result<wechat_ext_miniprogram::MiniProgramMetadata, SessionError> {
        if let Ok(guard) = self.wxa_peer_meta.lock() {
            if let Some(cached) = guard.get(peer) {
                return Ok(cached.clone());
            }
        }
        let meta = wechat_ext_miniprogram::rpc_wxa_attr_sync(&self.rpc, Some(peer), None, 1001)
            .await
            .map_err(classify)?;
        if !meta.nickname.is_empty() || !meta.icon_url.is_empty() {
            if let Ok(mut guard) = self.wxa_peer_meta.lock() {
                const MAX_WXA_PEER_META_ENTRIES: usize = 256;
                if guard.len() >= MAX_WXA_PEER_META_ENTRIES && !guard.contains_key(peer) {
                    if let Some(evict_key) = guard.keys().next().cloned() {
                        guard.remove(&evict_key);
                    }
                }
                guard.insert(peer.to_owned(), meta.clone());
            }
        }
        Ok(meta)
    }

    pub(crate) async fn directory_names(
        &self,
        peers: Vec<String>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if !directory::valid_name_peers(&peers, &self.expected_account) {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        if let Some(peer) = peers.first().filter(|peer| peer.ends_with("@app")) {
            let meta = self.lookup_wxa_peer_meta(peer).await?;
            if !current() {
                return Err(SessionError::Terminal);
            }
            return Ok(serde_json::json!([directory::wxa_contact_view(
                peer, &meta
            )]));
        }
        if let Some(peer) = peers.first().filter(|peer| peer.ends_with("@kefu.openim")) {
            let detail = wechat_ext_compat::openim_ext::fetch_openim_kefu_contact_guarded(
                &self.rpc,
                peer,
                move || {
                    anyhow::ensure!(before(), "Directory name scope ended");
                    Ok(())
                },
            )
            .await
            .map_err(classify)?;
            if !current() {
                return Err(SessionError::Terminal);
            }
            let mut details = vec![detail];
            let corp_names = self.resolve_openim_details(&mut details, current).await;
            return Ok(serde_json::json!([directory::openim_detail_view(
                &details[0],
                corp_names[0].as_deref(),
            )]));
        }
        if let Some(peer) = peers.first().filter(|peer| peer.ends_with("@openim")) {
            let raw = self
                .client
                .lookup_openim_contact_raw_guarded(peer, None, None, move || {
                    anyhow::ensure!(before(), "Directory name scope ended");
                    Ok(())
                })
                .await
                .map_err(classify)?;
            let detail = wechat_ext_compat::openim_ext::decode_openim_contact_detail(&raw, peer)
                .map_err(classify)?;
            if !current() {
                return Err(SessionError::Terminal);
            }
            let mut details = vec![detail];
            let corp_names = self.resolve_openim_details(&mut details, current).await;
            return Ok(serde_json::json!([directory::openim_detail_view(
                &details[0],
                corp_names[0].as_deref(),
            )]));
        }
        let result = self
            .client
            .lookup_contacts_guarded(&peers, move || {
                anyhow::ensure!(before(), "Directory name scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        directory::name_contacts(result, &peers).ok_or(SessionError::InvalidPage)
    }

    pub(crate) async fn contact_labels(
        &self,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<Vec<serde_json::Value>, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        let rows =
            wechat_ext_compat::contact_labels::fetch_contact_labels_guarded(&self.rpc, move || {
                anyhow::ensure!(before(), "Contact labels scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let labels = rows
            .into_iter()
            .filter_map(|row| {
                let name = row.name.trim();
                if row.id == 0
                    || name.is_empty()
                    || name.len() > 512
                    || name.chars().any(|c| {
                        c.is_control()
                            || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
                    })
                {
                    return None;
                }
                Some(serde_json::json!({
                    "id": row.id,
                    "name": name,
                }))
            })
            .collect();
        Ok(labels)
    }

    /// Ask WeChat to authorize a web address for this account's built-in browser.
    pub(crate) async fn resolve_web_a8key(
        &self,
        req: wechat_ext_compat::webview_a8key::WebA8KeyRequest,
        platform: String,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        let resolved = wechat_ext_compat::webview_a8key::resolve_web_a8key_guarded(
            &self.rpc,
            &req,
            &platform,
            move || {
                anyhow::ensure!(before(), "Web address scope ended");
                Ok(())
            },
        )
        .await
        .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        Ok(serde_json::json!({
            "kind": "web_a8key",
            "account": self.moments_account(),
            "webA8Key": resolved,
        }))
    }

    pub(crate) fn resolve_miniprogram_cache(
        &self,
        cache_dir: Option<&str>,
    ) -> Option<wechat_ext_miniprogram::MiniProgramDiskCache> {
        let mut guard = self.miniprogram_cache_dir.lock().ok()?;
        if let Some(dir) = cache_dir.map(str::trim).filter(|s| !s.is_empty()) {
            let path = std::path::PathBuf::from(dir);
            *guard = Some(path.clone());
            return Some(wechat_ext_miniprogram::MiniProgramDiskCache::new(path));
        }
        guard
            .as_ref()
            .cloned()
            .map(wechat_ext_miniprogram::MiniProgramDiskCache::new)
    }

    pub(crate) fn prepare_miniprogram_launch(
        &self,
        mut launch: wechat_ext_miniprogram::MiniProgramLaunchContext,
        cache_dir: Option<String>,
        allowed: &Arc<AtomicBool>,
        scope: &Arc<AtomicBool>,
    ) -> Result<PreparedMiniProgramLaunch, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        if !lease.current() || !allowed.load(Ordering::Acquire) || !scope.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        if launch
            .account_username
            .as_deref()
            .is_some_and(|a| a != self.moments_account())
        {
            return Err(SessionError::Terminal);
        }
        let account = self.moments_account().to_string();
        launch.account_username = Some(account.clone());
        let disk_cache = self.resolve_miniprogram_cache(cache_dir.as_deref());
        Ok(PreparedMiniProgramLaunch {
            rpc: self.rpc.clone(),
            account,
            lease,
            disk_cache,
            sessions: self.miniprogram_sessions.clone(),
            launch,
        })
    }

    pub(crate) async fn execute_miniprogram_launch(
        prepared: PreparedMiniProgramLaunch,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        progress: Option<&wechat_ext_miniprogram::LaunchProgressTracker>,
    ) -> Result<serde_json::Value, SessionError> {
        let PreparedMiniProgramLaunch {
            rpc,
            account,
            lease,
            disk_cache,
            sessions,
            launch,
        } = prepared;
        let current = Arc::new({
            let lease = lease.clone();
            let allowed = allowed.clone();
            let scope = scope.clone();
            move || {
                lease.current()
                    && allowed.load(Ordering::Acquire)
                    && scope.load(Ordering::Acquire)
            }
        });
        if !current() {
            return Err(SessionError::Terminal);
        }
        static NEXT_MP_SESSION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        let session_id = format!(
            "mp_{}_{}_{}",
            if launch.app_id.is_empty() {
                launch.username.as_deref().unwrap_or("app")
            } else {
                &launch.app_id
            },
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis())
                .unwrap_or(0),
            NEXT_MP_SESSION.fetch_add(1, Ordering::Relaxed)
        );
        let session_res = wechat_ext_miniprogram::MiniProgramSession::launch_remote_cached_with_progress(
            session_id.clone(),
            &rpc,
            launch,
            disk_cache.as_ref(),
            progress,
            current.clone(),
        )
        .await;
        let logs = progress.map(|p| p.snapshot().logs).unwrap_or_default();
        let (session, _) = match session_res {
            Ok(s) => s,
            Err(e) => {
                if wechat_ext_rpc::is_session_rejected_any(&e) {
                    return Err(SessionError::ServiceRequiresApproval);
                }
                return Ok(serde_json::json!({
                    "kind": "miniprogram_launch_error",
                    "account": account,
                    "error": format!("{e:#}"),
                    "logs": logs,
                }));
            }
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        // The dual runtime starts the sole version check once its listeners are installed.
        let app_id = session.launch.app_id.clone();
        if !session.launch.is_built_in_demo && session.launch.local_wxapkg_base64.is_none() {
            let usage_user = if !session.metadata.username.is_empty() {
                session.metadata.username.clone()
            } else {
                session.launch.username.clone().unwrap_or_default()
            };
            if !usage_user.is_empty() {
                let bg_rpc = rpc.clone();
                let ver_type = session.launch.version_type;
                let launch_scene = session.launch.scene;
                tokio::spawn(async move {
                    let _ = wechat_ext_miniprogram::rpc_update_wxa_usage_record(
                        &bg_rpc,
                        &usage_user,
                        ver_type,
                        1,
                        launch_scene,
                        false,
                    )
                    .await;
                });
            }
        }
        let reply = serde_json::json!({
            "kind": "miniprogram_launch",
            "account": account,
            "sessionId": session_id,
            "bootUrl": format!("wxapp://{app_id}/__boot__.html"),
            "launchInfo": session.launch,
            "metadata": session.metadata,
            "appConfig": session.package.config,
            "logs": logs,
        });
        let mut guard = sessions.lock().await;
        if guard.len() >= 16 {
            // Do not evict a random parent, active tab or pending authorization.
            return Ok(serde_json::json!({
                "kind": "miniprogram_launch_error",
                "account": account,
                "error": "打开的小程序过多，请先关闭已打开的小程序。",
                "logs": logs,
            }));
        }
        guard.insert(session_id, session);
        Ok(reply)
    }

    pub(crate) async fn miniprogram_launch(
        &self,
        launch: wechat_ext_miniprogram::MiniProgramLaunchContext,
        cache_dir: Option<String>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let prepared = self.prepare_miniprogram_launch(launch, cache_dir, &allowed, &scope)?;
        Self::execute_miniprogram_launch(prepared, allowed, scope, None).await
    }

    pub(crate) fn miniprogram_sessions_handle(
        &self,
    ) -> Arc<
        tokio::sync::Mutex<
            std::collections::HashMap<String, wechat_ext_miniprogram::MiniProgramSession>,
        >,
    > {
        self.miniprogram_sessions.clone()
    }

    pub(crate) async fn miniprogram_asset(
        &self,
        session_id: &str,
        path: &str,
    ) -> Result<serde_json::Value, SessionError> {
        use base64::{engine::general_purpose::STANDARD, Engine as _};
        self.ensure_identity()?;
        let guard = self.miniprogram_sessions.lock().await;
        let session = guard.get(session_id).ok_or(SessionError::InvalidPage)?;
        let Some((mime, bytes)) = session.read_asset(path) else {
            return Err(SessionError::MediaUnavailable);
        };
        Ok(serde_json::json!({
            "kind": "miniprogram_asset",
            "mime": mime,
            "bodyBase64": STANDARD.encode(bytes),
        }))
    }

    pub(crate) async fn miniprogram_bridge(
        &self,
        session_id: &str,
        method: &str,
        params: &serde_json::Value,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        if method == "closeSession" && !session_id.is_empty() {
            let mut sessions = self.miniprogram_sessions.lock().await;
            if sessions.get(session_id).is_some_and(|s| {
                s.launch.account_username.as_deref() != Some(self.moments_account())
            }) {
                return Err(SessionError::InvalidPage);
            }
            sessions.remove(session_id);
            return Ok(serde_json::json!({
                "kind": "miniprogram_bridge", "ok": true, "result": {"errMsg": "closeSession:ok"}
            }));
        }
        if session_id.is_empty() && matches!(method, "updateUsageRecord" | "clearCache") {
            let res = if method == "clearCache" {
                let clear_all = params.get("all").and_then(|v| v.as_bool()).unwrap_or(false);
                if let Some(cache) = self.resolve_miniprogram_cache(None) {
                    let app_id = params.get("appId").and_then(|v| v.as_str()).unwrap_or("");
                    if !clear_all && app_id.is_empty() {
                        return Err(SessionError::InvalidPage);
                    }
                    let op = if clear_all {
                        cache.clear_all()
                    } else {
                        cache.clear_app(app_id)
                    };
                    match op {
                        Ok(()) => wechat_ext_miniprogram::BridgeInvokeResult::ok(
                            serde_json::json!({ "errMsg": "clearCache:ok" }),
                        ),
                        Err(e) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                            "clearCache:fail {e}"
                        )),
                    }
                } else {
                    wechat_ext_miniprogram::BridgeInvokeResult::ok(
                        serde_json::json!({ "errMsg": "clearCache:ok" }),
                    )
                }
            } else {
                let username = params
                    .get("username")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let version_type = params
                    .get("versionType")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0) as u32;
                let record_type = params
                    .get("recordType")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(2) as u32;
                let is_delete = params
                    .get("isDelete")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                if username.is_empty() {
                    wechat_ext_miniprogram::BridgeInvokeResult::err(
                        "updateUsageRecord:fail missing username",
                    )
                } else {
                    match wechat_ext_miniprogram::rpc_update_wxa_usage_record(
                        &self.rpc,
                        username,
                        version_type,
                        record_type,
                        wechat_ext_miniprogram::scene::DISCOVERY_RECENT,
                        is_delete,
                    )
                    .await
                    {
                        Ok((0, _)) => wechat_ext_miniprogram::BridgeInvokeResult::ok(
                            serde_json::json!({ "errMsg": "updateUsageRecord:ok" }),
                        ),
                        Ok((c, m)) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                            "updateUsageRecord:fail ({c}) {m}"
                        )),
                        Err(e) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                            "updateUsageRecord:fail {e}"
                        )),
                    }
                }
            };
            return Ok(serde_json::json!({
                "kind": "miniprogram_bridge",
                "ok": res.ok,
                "result": res.result,
                "error": res.error,
            }));
        }
        let (launch, metadata) = {
            let guard = self.miniprogram_sessions.lock().await;
            let session = guard.get(session_id).ok_or(SessionError::InvalidPage)?;
            if session.launch.account_username.as_deref() != Some(self.moments_account()) {
                return Err(SessionError::InvalidPage);
            }
            (session.launch.clone(), session.metadata.clone())
        };
        let res = if launch.local_wxapkg_base64.is_some() && method != "verifyPlugin" {
            wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                "{method}:fail local package offline"
            ))
        } else if method == "loadSubPackage" {
            if launch.is_built_in_demo {
                wechat_ext_miniprogram::BridgeInvokeResult::ok(
                    serde_json::json!({ "errMsg": "loadSubPackage:ok" }),
                )
            } else {
                let raw_root = params
                    .get("moduleName")
                    .or_else(|| params.get("root"))
                    .or_else(|| params.get("name"))
                    .and_then(|v| v.as_str())
                    .unwrap_or_default()
                    .trim();
                let trimmed_root = raw_root.trim_matches('/');
                if trimmed_root.is_empty()
                    || trimmed_root == "__APP__"
                    || trimmed_root == "__COMMON__"
                {
                    wechat_ext_miniprogram::BridgeInvokeResult::ok(serde_json::json!({
                        "errMsg": "loadSubPackage:ok",
                        "root": "",
                        "moduleName": "__APP__",
                        "viewScripts": [],
                        "serviceScripts": [],
                        "pageConfigs": {},
                    }))
                } else {
                    let (resolved_root, embedded, game, main_plugin_providers) = {
                        let guard = self.miniprogram_sessions.lock().await;
                        let package = &guard
                            .get(session_id)
                            .ok_or(SessionError::InvalidPage)?
                            .package;
                        if wechat_ext_miniprogram::runtime::is_mini_game(package) {
                            let (root, ready) = wechat_ext_miniprogram::game_resources::resolve(
                                package, trimmed_root,
                            ).ok_or(SessionError::InvalidPage)?;
                            (root, ready, true, Vec::new())
                        } else {
                            let root = package
                                .module_root(trimmed_root)
                                .ok_or(SessionError::InvalidPage)?;
                            let root_trimmed = root.trim_matches('/');
                            let mut providers: Vec<String> = Vec::new();
                            let mut push_provider = |raw: &str| {
                                let p = raw.trim();
                                if !p.is_empty() && !providers.iter().any(|existing| existing == p) {
                                    providers.push(p.to_string());
                                }
                            };
                            for sp in &package.config.sub_packages {
                                if sp.root.trim_matches('/') == root_trimmed {
                                    if let Some(map) = sp.extra.get("plugins").and_then(|v| v.as_object()) {
                                        for item in map.values() {
                                            if let Some(p) = item.get("provider").and_then(|v| v.as_str()) {
                                                push_provider(p);
                                            }
                                        }
                                    }
                                }
                            }
                            if let Some(map) = package.config.plugins.as_object() {
                                for item in map.values() {
                                    if item
                                        .get("subpackage")
                                        .and_then(|v| v.as_str())
                                        .is_some_and(|sp| sp.trim_matches('/') == root_trimmed)
                                    {
                                        if let Some(p) = item.get("provider").and_then(|v| v.as_str()) {
                                            push_provider(p);
                                        }
                                    }
                                }
                            }
                            providers.retain(|p| {
                                let prefix = format!("/__plugins__/{p}/");
                                !package.files.keys().any(|k| k.starts_with(&prefix))
                            });
                            (root.to_owned(), package.contains_module_code(root), false, providers)
                        }
                    };
                    let root = resolved_root.as_str();
                    let disk_cache = self.resolve_miniprogram_cache(None);
                    let pkg_version = launch
                        .version
                        .filter(|&v| v > 0)
                        .unwrap_or(metadata.app_version);
                    let fetched = if embedded {
                        Ok(wechat_ext_miniprogram::MiniProgramPackage {
                            app_id: launch.app_id.clone(),
                            files: Default::default(),
                            config: Default::default(),
                        })
                    } else if game {
                        wechat_ext_miniprogram::fetch_game_subpackage_cached(
                            &self.rpc, &launch, &metadata, pkg_version, root, disk_cache.as_ref(),
                        ).await
                    } else {
                        wechat_ext_miniprogram::fetch_subpackage_cached(
                            &self.rpc,
                            &launch,
                            &metadata,
                            pkg_version,
                            root,
                            disk_cache.as_ref(),
                        )
                        .await
                    };
                    match fetched {
                        Ok(sub) if game => {
                            let mut guard = self.miniprogram_sessions.lock().await;
                            if !current() { return Err(SessionError::Terminal); }
                            let session = guard.get_mut(session_id).ok_or(SessionError::InvalidPage)?;
                            if session.launch.account_username.as_deref() != Some(self.moments_account())
                                || session.launch.app_id != launch.app_id
                                || session.metadata.app_version != metadata.app_version
                            {
                                return Err(SessionError::InvalidPage);
                            }
                            match wechat_ext_miniprogram::game_resources::install(
                                &mut session.package, root, sub,
                            ) {
                                Some(plan) => wechat_ext_miniprogram::BridgeInvokeResult::ok(
                                    serde_json::json!({
                                        "errMsg": "loadSubPackage:ok",
                                        "moduleName": format!("/{root}/"),
                                        "gamePackage": plan,
                                    }),
                                ),
                                None => wechat_ext_miniprogram::BridgeInvokeResult::err(
                                    "loadSubPackage:fail invalid game package",
                                ),
                            }
                        }
                        Ok(sub) => {
                            let mut page_configs = serde_json::to_value(&sub.config.page)
                                .unwrap_or_else(|_| serde_json::json!({}));
                            if let Some(map) = page_configs.as_object_mut() {
                                wechat_ext_miniprogram::runtime::normalize_webview_renderer_in_page_configs(map);
                            }
                            let mut needed_providers = main_plugin_providers;
                            if let Some(sub_plugins) = sub.config.plugins.as_object() {
                                for pval in sub_plugins.values() {
                                    if let Some(provider) =
                                        pval.get("provider").and_then(|v| v.as_str())
                                    {
                                        let trimmed = provider.trim();
                                        if !trimmed.is_empty()
                                            && !needed_providers.iter().any(|p| p == trimmed)
                                        {
                                            needed_providers.push(trimmed.to_string());
                                        }
                                    }
                                }
                            }
                            let mut loaded_plugins = Vec::new();
                            for provider in needed_providers {
                                if let Some(meta_plug) =
                                    metadata.plugins.iter().find(|p| p.provider == provider)
                                {
                                    if let Ok(plug_pkg) =
                                        wechat_ext_miniprogram::fetch_plugin_package_cached(
                                            &self.rpc,
                                            &launch,
                                            meta_plug,
                                            disk_cache.as_ref(),
                                        )
                                        .await
                                    {
                                        loaded_plugins.push((provider, plug_pkg));
                                    }
                                }
                            }
                            let (view_scripts, service_scripts, separated_plugins) = {
                                let mut guard = self.miniprogram_sessions.lock().await;
                                if !current() {
                                    return Err(SessionError::Terminal);
                                }
                                let session =
                                    guard.get_mut(session_id).ok_or(SessionError::InvalidPage)?;
                                session.package.merge_subpackage(sub);
                                for (provider, plug_pkg) in loaded_plugins {
                                    session.package.merge_plugin(&provider, plug_pkg);
                                }
                                let (views, services) = wechat_ext_miniprogram::runtime::collect_subpackage_script_groups(
                                    &session.package, root,
                                );
                                let plugins =
                                    wechat_ext_miniprogram::runtime::collect_separated_plugins(
                                        &session.package,
                                    );
                                (views, services, plugins)
                            };
                            let module_name = if root.is_empty() {
                                "__APP__".to_string()
                            } else {
                                format!("/{root}/")
                            };
                            wechat_ext_miniprogram::BridgeInvokeResult::ok(serde_json::json!({
                                "errMsg": "loadSubPackage:ok",
                                "root": root,
                                "moduleName": module_name,
                                "viewScripts": view_scripts,
                                "serviceScripts": service_scripts,
                                "separatedPlugins": separated_plugins,
                                "pageConfigs": page_configs,
                            }))
                        }
                        Err(e) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                            "loadSubPackage:fail {e:#}"
                        )),
                    }
                }
            }
        } else if method == "getPhoneNumberPrepare" {
            let is_realtime =
                params.get("openType").and_then(|v| v.as_str()) == Some("getRealtimePhoneNumber");
            match wechat_ext_miniprogram::prepare_phone_auth_for_open_type(
                &launch,
                &metadata,
                Some(&self.rpc),
                is_realtime,
            )
            .await
            {
                Ok((ui_json, pending)) => {
                    let mut guard = self.miniprogram_sessions.lock().await;
                    let session = guard.get_mut(session_id).ok_or(SessionError::InvalidPage)?;
                    if !current() {
                        return Err(SessionError::Terminal);
                    }
                    session.pending_phone_auth = Some(pending);
                    wechat_ext_miniprogram::BridgeInvokeResult::ok(ui_json)
                }
                Err(err_res) => err_res,
            }
        } else if method == "getPhoneNumberConfirm" {
            let token = params.get("token").and_then(|v| v.as_str()).unwrap_or("");
            let allow = params
                .get("allow")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let pending = {
                let mut guard = self.miniprogram_sessions.lock().await;
                guard
                    .get_mut(session_id)
                    .and_then(|s| s.take_phone_auth(token))
            };
            match pending {
                Some(p) => {
                    wechat_ext_miniprogram::confirm_phone_auth(&launch, Some(&self.rpc), p, allow)
                        .await
                }
                None => wechat_ext_miniprogram::BridgeInvokeResult::err(
                    "getPhoneNumber:fail no pending authorization",
                ),
            }
        } else if method == "clearCache" {
            let clear_all = params.get("all").and_then(|v| v.as_bool()).unwrap_or(false);
            if let Some(cache) = self.resolve_miniprogram_cache(None) {
                let res = if clear_all {
                    cache.clear_all()
                } else {
                    cache.clear_app(&launch.app_id)
                };
                match res {
                    Ok(()) => wechat_ext_miniprogram::BridgeInvokeResult::ok(
                        serde_json::json!({ "errMsg": "clearCache:ok" }),
                    ),
                    Err(e) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                        "clearCache:fail {e}"
                    )),
                }
            } else {
                wechat_ext_miniprogram::BridgeInvokeResult::ok(
                    serde_json::json!({ "errMsg": "clearCache:ok" }),
                )
            }
        } else if method == "updateUsageRecord" {
            let username = params
                .get("username")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .or(launch.username.as_deref())
                .unwrap_or("");
            let version_type = params
                .get("versionType")
                .and_then(|v| v.as_u64())
                .map(|v| v as u32)
                .unwrap_or(launch.version_type);
            let record_type = params
                .get("recordType")
                .and_then(|v| v.as_u64())
                .map(|v| v as u32)
                .unwrap_or(2);
            let is_delete = params
                .get("isDelete")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if username.is_empty() {
                wechat_ext_miniprogram::BridgeInvokeResult::err(
                    "updateUsageRecord:fail missing username",
                )
            } else {
                match wechat_ext_miniprogram::rpc_update_wxa_usage_record(
                    &self.rpc,
                    username,
                    version_type,
                    record_type,
                    launch.scene,
                    is_delete,
                )
                .await
                {
                    Ok((0, _)) => wechat_ext_miniprogram::BridgeInvokeResult::ok(
                        serde_json::json!({ "errMsg": "updateUsageRecord:ok" }),
                    ),
                    Ok((c, m)) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                        "updateUsageRecord:fail ({c}) {m}"
                    )),
                    Err(e) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                        "updateUsageRecord:fail {e}"
                    )),
                }
            }
        } else if method == "checkShortLink" {
            let short_link = params
                .get("shortLink")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if short_link.is_empty() {
                wechat_ext_miniprogram::BridgeInvokeResult::err(
                    "checkShortLink:fail missing shortLink",
                )
            } else {
                match wechat_ext_miniprogram::rpc_check_short_link(
                    &self.rpc,
                    short_link,
                    launch.scene,
                    0,
                )
                .await
                {
                    Ok(res) if res.errcode == 0 => {
                        wechat_ext_miniprogram::BridgeInvokeResult::ok(serde_json::json!({
                            "appId": res.app_id,
                            "path": res.path,
                            "nickname": res.nickname,
                            "iconUrl": res.icon_url,
                            "appVersion": res.app_version,
                            "versionType": res.version_type,
                            "errMsg": "checkShortLink:ok",
                        }))
                    }
                    Ok(res) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                        "checkShortLink:fail ({}) {}",
                        res.errcode, res.errmsg
                    )),
                    Err(e) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                        "checkShortLink:fail {e}"
                    )),
                }
            }
        } else if method == "checkUpdate" {
            if let Some(bg_cache) = self.resolve_miniprogram_cache(None) {
                let running_ver = launch.version.unwrap_or(metadata.app_version);
                match wechat_ext_miniprogram::background_check_and_update(
                    self.rpc.clone(),
                    bg_cache,
                    launch.clone(),
                    running_ver,
                )
                .await
                {
                    Err(_) => wechat_ext_miniprogram::BridgeInvokeResult::err(
                        "checkUpdate:fail verification or fetch failed",
                    ),
                    Ok(Some(new_ver)) => wechat_ext_miniprogram::BridgeInvokeResult::ok(
                        serde_json::json!({ "hasUpdate": true, "version": new_ver, "errMsg": "checkUpdate:ok" }),
                    ),
                    Ok(None) => wechat_ext_miniprogram::BridgeInvokeResult::ok(
                        serde_json::json!({ "hasUpdate": false, "version": running_ver, "errMsg": "checkUpdate:ok" }),
                    ),
                }
            } else {
                wechat_ext_miniprogram::BridgeInvokeResult::ok(
                    serde_json::json!({ "hasUpdate": false, "errMsg": "checkUpdate:ok" }),
                )
            }
        } else if method == "checkJsApiInfo" {
            let url = params.get("url").and_then(|v| v.as_str()).unwrap_or("");
            let apis: Vec<String> = params
                .get("jsApiList")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(str::to_string))
                        .collect()
                })
                .unwrap_or_default();
            match wechat_ext_miniprogram::rpc_jsapi_preverify(
                &self.rpc,
                &launch.app_id,
                url,
                &apis,
                launch.scene,
            )
            .await
            {
                Ok(res) => wechat_ext_miniprogram::BridgeInvokeResult::ok(serde_json::json!({
                    "verifyOk": res.verify_ok,
                    "errcode": res.errcode,
                    "errmsg": res.errmsg,
                    "errMsg": "checkJsApiInfo:ok",
                })),
                Err(e) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                    "checkJsApiInfo:fail {e}"
                )),
            }
        } else if method == "loadPlugin" {
            let plugin_id = params
                .get("pluginId")
                .or_else(|| params.get("provider"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if plugin_id.is_empty() || launch.is_built_in_demo {
                wechat_ext_miniprogram::BridgeInvokeResult::err("loadPlugin:fail invalid plugin")
            } else if let Some(plugin_info) = metadata
                .plugins
                .iter()
                .find(|p| p.provider.trim() == plugin_id)
            {
                let bg_cache = self.resolve_miniprogram_cache(None);
                match wechat_ext_miniprogram::fetch_plugin_package_cached(
                    &self.rpc,
                    &launch,
                    plugin_info,
                    bg_cache.as_ref(),
                )
                .await
                {
                    Ok(plugin_pkg) => {
                        let mut guard = self.miniprogram_sessions.lock().await;
                        if !current() {
                            return Err(SessionError::Terminal);
                        }
                        let session = guard.get_mut(session_id).ok_or(SessionError::InvalidPage)?;
                        session.package.merge_plugin(plugin_id, plugin_pkg);
                        wechat_ext_miniprogram::BridgeInvokeResult::ok(serde_json::json!({
                            "errMsg": "loadPlugin:ok",
                            "pluginId": plugin_id,
                            "separatedPlugins": wechat_ext_miniprogram::runtime::collect_separated_plugins(&session.package),
                        }))
                    }
                    Err(e) => wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                        "loadPlugin:fail {e:#}"
                    )),
                }
            } else {
                wechat_ext_miniprogram::BridgeInvokeResult::err("loadPlugin:fail undeclared plugin")
            }
        } else {
            wechat_ext_miniprogram::invoke_stateless_bridge(
                &launch,
                &metadata,
                Some(&self.rpc),
                method,
                params,
            )
            .await
            .unwrap_or_else(|| {
                wechat_ext_miniprogram::BridgeInvokeResult::err(format!(
                    "{method}:fail unsupported bridge method"
                ))
            })
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        Ok(serde_json::json!({
            "kind": "miniprogram_bridge",
            "ok": res.ok,
            "result": res.result,
            "error": res.error,
        }))
    }

    pub(crate) async fn miniprogram_usage_list(
        &self,
        history_count: u32,
        cache_dir: Option<String>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let disk_cache = self.resolve_miniprogram_cache(cache_dir.as_deref());
        let mut list =
            wechat_ext_miniprogram::rpc_get_wxa_usage_record(&self.rpc, history_count.clamp(1, 50))
                .await
                .map_err(classify)?;

        // Enrich usage items immediately from cached WxaAttr without blocking on per-item RPCs;
        // missing names/icons are backfilled progressively by the UI via `miniprogram_attr_batch`.
        if let Some(ref cache) = disk_cache {
            for item in list.starred.iter_mut().chain(list.recent.iter_mut()) {
                if let Some(attr) = cache.load_attr(
                    (!item.app_id.is_empty()).then_some(item.app_id.as_str()),
                    (!item.username.is_empty()).then_some(item.username.as_str()),
                ) {
                    if item.app_id.is_empty() && !attr.metadata.app_id.is_empty() {
                        item.app_id = attr.metadata.app_id.clone();
                    }
                    if item.nickname.is_empty() && !attr.metadata.nickname.is_empty() {
                        item.nickname = attr.metadata.nickname.clone();
                    }
                    if item.icon_url.is_empty() && !attr.metadata.icon_url.is_empty() {
                        item.icon_url = attr.metadata.icon_url.clone();
                    }
                }
            }
        }

        Ok(serde_json::json!({
            "kind": "miniprogram_usage_list",
            "account": self.moments_account(),
            "starred": list.starred,
            "recent": list.recent,
        }))
    }

    pub(crate) async fn miniprogram_attr_batch(
        &self,
        items: Vec<(Option<String>, Option<String>)>,
        cache_dir: Option<String>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let disk_cache = self.resolve_miniprogram_cache(cache_dir.as_deref());
        let mut deduped: Vec<(Option<String>, Option<String>)> = Vec::new();
        for (raw_aid, raw_user) in items {
            let aid = raw_aid
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            let user = raw_user
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            if aid.is_none() && user.is_none() {
                continue;
            }
            let key = (aid, user);
            if !deduped.contains(&key) {
                deduped.push(key);
                if deduped.len() >= 24 {
                    break;
                }
            }
        }

        let mut results: Vec<wechat_ext_miniprogram::MiniProgramMetadata> = Vec::new();
        let mut pending: Vec<(Option<String>, Option<String>)> = Vec::new();
        for (aid, user) in deduped {
            if let Some(ref cache) = disk_cache {
                if let Some(cached) = cache.load_attr(aid.as_deref(), user.as_deref()) {
                    let m = &cached.metadata;
                    if !m.app_id.is_empty() && !m.nickname.is_empty() && !m.icon_url.is_empty() {
                        results.push(cached.metadata);
                        continue;
                    }
                }
            }
            pending.push((aid, user));
        }

        if !pending.is_empty() {
            let batch_req: Vec<wechat_ext_miniprogram::BatchWxaAttrSyncReqItem> = pending
                .iter()
                .map(
                    |(aid, user)| wechat_ext_miniprogram::BatchWxaAttrSyncReqItem {
                        username: user.clone(),
                        app_id: aid.clone(),
                        last_attr_version: None,
                    },
                )
                .collect();
            if let Ok(batch_metas) =
                wechat_ext_miniprogram::rpc_batch_wxa_attr_sync(&self.rpc, &batch_req).await
            {
                for meta in batch_metas {
                    if !meta.app_id.is_empty() || !meta.username.is_empty() {
                        if let Some(ref cache) = disk_cache {
                            let _ = cache.save_attr(&meta);
                        }
                        results.push(meta);
                    }
                }
            }
            pending.retain(|(aid, user)| {
                !results.iter().any(|m| {
                    aid.as_deref()
                        .is_some_and(|a| !a.is_empty() && m.app_id == a)
                        || user
                            .as_deref()
                            .is_some_and(|u| !u.is_empty() && m.username == u)
                })
            });
        }

        if !pending.is_empty() {
            let sem = Arc::new(tokio::sync::Semaphore::new(8));
            let mut join_set = tokio::task::JoinSet::new();
            for (aid, user) in pending {
                if !current() {
                    break;
                }
                let rpc = self.rpc.clone();
                let sem = Arc::clone(&sem);
                join_set.spawn(async move {
                    let _permit = sem.acquire_owned().await.ok()?;
                    let mut meta = wechat_ext_miniprogram::rpc_wxa_attr_sync(
                        &rpc,
                        user.as_deref(),
                        aid.as_deref(),
                        wechat_ext_miniprogram::scene::DISCOVERY_RECENT,
                    )
                    .await
                    .ok()?;
                    if meta.username.is_empty() {
                        if let Some(u) = user {
                            meta.username = u;
                        }
                    }
                    if meta.app_id.is_empty() {
                        if let Some(a) = aid {
                            meta.app_id = a;
                        }
                    }
                    Some(meta)
                });
            }
            while let Some(joined) = join_set.join_next().await {
                if !current() {
                    join_set.abort_all();
                    break;
                }
                if let Ok(Some(meta)) = joined {
                    if let Some(ref cache) = disk_cache {
                        let _ = cache.save_attr(&meta);
                    }
                    results.push(meta);
                }
            }
        }

        Ok(serde_json::json!({
            "kind": "miniprogram_attr_batch",
            "account": self.moments_account(),
            "items": results,
        }))
    }

    pub(crate) async fn miniprogram_attr_lookup(
        &self,
        app_id: Option<String>,
        username: Option<String>,
        cache_dir: Option<String>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let aid = app_id.as_deref().map(str::trim).filter(|s| !s.is_empty());
        let user = username.as_deref().map(str::trim).filter(|s| !s.is_empty());
        if aid.is_none() && user.is_none() {
            return Err(SessionError::InvalidPage);
        }
        let disk_cache = self.resolve_miniprogram_cache(cache_dir.as_deref());
        if let Some(ref cache) = disk_cache {
            if let Some(cached) = cache.load_attr(aid, user) {
                let m = &cached.metadata;
                if !m.app_id.is_empty() && !m.nickname.is_empty() && !m.icon_url.is_empty() {
                    return Ok(serde_json::json!({
                        "kind": "miniprogram_attr",
                        "account": self.moments_account(),
                        "metadata": cached.metadata,
                    }));
                }
            }
        }
        let mut meta = wechat_ext_miniprogram::rpc_wxa_attr_sync(
            &self.rpc,
            user,
            aid,
            wechat_ext_miniprogram::scene::SINGLE_CHAT_CARD,
        )
        .await
        .map_err(classify)?;
        if meta.username.is_empty() {
            if let Some(u) = user {
                meta.username = u.to_string();
            }
        }
        if meta.app_id.is_empty() {
            if let Some(a) = aid {
                meta.app_id = a.to_string();
            }
        }
        if let Some(ref cache) = disk_cache {
            let _ = cache.save_attr(&meta);
        }
        Ok(serde_json::json!({
            "kind": "miniprogram_attr",
            "account": self.moments_account(),
            "metadata": meta,
        }))
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn miniprogram_search(
        &self,
        query: String,
        offset: u32,
        search_id: String,
        session_id: String,
        cache_dir: Option<String>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let lease = self.client.account_lease().map_err(classify)?;
        if !(lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)) {
            return Err(SessionError::Terminal);
        }
        let disk_cache_dir = self
            .resolve_miniprogram_cache(cache_dir.as_deref())
            .map(|c| c.root().to_path_buf());
        match wechat_ext_miniprogram::search_miniprograms(
            &self.rpc,
            &self.h5_auth_cache,
            &query,
            offset,
            &search_id,
            &session_id,
            disk_cache_dir.as_deref(),
        )
        .await
        {
            Ok(page) => Ok(serde_json::json!({
                "kind": "miniprogram_search",
                "account": self.moments_account(),
                "search_results": page.items,
                "search_id": page.search_id,
                "next_offset": page.next_offset,
                "has_more": page.has_more,
            })),
            Err(error) => {
                if wechat_ext_rpc::is_session_rejected_any(&error) {
                    Err(SessionError::Rejected)
                } else {
                    Ok(serde_json::json!({
                        "kind": "error",
                        "error": format!("{error}"),
                    }))
                }
            }
        }
    }

    pub(crate) async fn avatar_preview(
        &mut self,
        peer: &str,
        room: Option<&str>,
        generation: u64,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<Vec<u8>, SessionError> {
        use crate::avatars;
        use std::time::Instant;
        self.ensure_identity()?;
        if !avatars::valid_target(peer, room, &self.expected_account) {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        if let Some(room) = room {
            if !self
                .avatar_room
                .as_ref()
                .is_some_and(|proof| proof.contains(peer, room, generation, Instant::now()))
            {
                let before = current.clone();
                let roster = self
                    .client
                    .lookup_room_guarded(room, 0, move || {
                        anyhow::ensure!(before(), "Avatar room scope ended");
                        Ok(())
                    })
                    .await
                    .map_err(classify)?;
                self.avatar_room = avatars::RoomProof::from_roster(
                    roster,
                    room,
                    &self.expected_account,
                    generation,
                    Instant::now(),
                );
                if !self
                    .avatar_room
                    .as_ref()
                    .is_some_and(|proof| proof.contains(peer, room, generation, Instant::now()))
                {
                    return Err(SessionError::NotApproved);
                }
            }
        }
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        let upgrade_avatar_https = |raw: String| -> Option<String> {
            let trimmed = raw.trim();
            if trimmed.is_empty() || trimmed.len() > 4096 {
                return None;
            }
            let candidate = if let Some(rest) = trimmed.strip_prefix("http://") {
                format!("https://{rest}")
            } else {
                trimmed.to_owned()
            };
            let parsed = url::Url::parse(&candidate).ok()?;
            if parsed.scheme() != "https"
                || !parsed.username().is_empty()
                || parsed.password().is_some()
                || parsed.port().is_some()
                || parsed.fragment().is_some()
            {
                return None;
            }
            let host = parsed.host_str()?;
            let allowed = wechat_protocol::media::validate_avatar_url(&candidate).is_ok()
                || host.ends_with(".qlogo.cn")
                || host.ends_with(".qpic.cn")
                || wechat_ext_compat::media_ext::AVATAR_HOSTS.contains(&host);
            allowed.then_some(candidate)
        };
        let is_kefu = peer.ends_with("@kefu.openim");
        let is_openim = !is_kefu && peer.ends_with("@openim");
        let is_app = peer.ends_with("@app");
        let can_batch_head_img =
            !is_app && !is_kefu && !is_openim && !peer.ends_with("@chatroom");
        let source = if is_app {
            let meta = self.lookup_wxa_peer_meta(peer).await?;
            upgrade_avatar_https(meta.icon_url)
        } else if is_kefu {
            let detail = wechat_ext_compat::openim_ext::fetch_openim_kefu_contact_guarded(
                &self.rpc,
                peer,
                move || {
                    anyhow::ensure!(before(), "Avatar identity scope ended");
                    Ok(())
                },
            )
            .await
            .map_err(classify)?;
            detail
                .small_avatar_url
                .or(detail.large_avatar_url)
                .and_then(upgrade_avatar_https)
        } else if is_openim {
            let raw = self
                .client
                .lookup_openim_contact_raw_guarded(peer, room, None, move || {
                    anyhow::ensure!(before(), "Avatar identity scope ended");
                    Ok(())
                })
                .await
                .map_err(classify)?;
            let decoded = wechat_protocol::openim::decode_response(&raw, peer).map_err(classify)?;
            decoded
                .small_avatar_url
                .filter(|u| !u.is_empty())
                .or(decoded.large_avatar_url)
                .and_then(upgrade_avatar_https)
        } else {
            let reply = self
                .client
                .lookup_contacts_guarded(&[peer.to_owned()], move || {
                    anyhow::ensure!(before(), "Avatar identity scope ended");
                    Ok(())
                })
                .await;
            match reply {
                Ok(reply) => directory::one_contact(reply, peer)
                    .and_then(|c| c.small_avatar_url.or(c.large_avatar_url))
                    .and_then(upgrade_avatar_https),
                Err(err) if can_batch_head_img => {
                    let _ = err;
                    None
                }
                Err(err) => return Err(classify(err)),
            }
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let mut image_bytes: Option<Vec<u8>> = None;
        if let Some(source) = source {
            let parsed_avatar = wechat_protocol::media::validate_avatar_url(&source).ok();
            let fallback_url = if parsed_avatar.is_none() {
                url::Url::parse(&source).ok().filter(|u| {
                    u.scheme() == "https"
                        && u.username().is_empty()
                        && u.password().is_none()
                        && u.port().is_none()
                        && u.fragment().is_none()
                        && u.host_str().is_some_and(|h| {
                            h.ends_with(".qlogo.cn")
                                || h.ends_with(".qpic.cn")
                                || wechat_ext_compat::media_ext::AVATAR_HOSTS.contains(&h)
                        })
                })
            } else {
                None
            };
            let cancellable = current.clone();
            if parsed_avatar.is_some() {
                let downloaded = tokio::select! {
                    result = wechat_protocol::media::download_advertised_avatar_async(&source, self.transport.http.as_ref()) => result.ok(),
                    () = async move {
                        while cancellable() { tokio::time::sleep(std::time::Duration::from_millis(60)).await; }
                    } => return Err(SessionError::Terminal),
                };
                if downloaded
                    .as_deref()
                    .and_then(crate::pictures::avatar_thumbnail)
                    .is_some()
                {
                    image_bytes = downloaded;
                }
            } else if let Some(url) = fallback_url {
                let req = wechat_protocol::transport::HttpRequest {
                    method: wechat_protocol::transport::HttpMethod::Get,
                    url,
                    headers: vec![("Accept-Encoding".into(), "identity".into())],
                    body: Vec::new(),
                    timeout: std::time::Duration::from_secs(20),
                    max_response_bytes: crate::avatars::MAX_SOURCE,
                };
                let downloaded = tokio::select! {
                    result = self.transport.http.send(req) => {
                        result.ok().filter(|resp| resp.status == 200 && !resp.body.is_empty()).map(|resp| resp.body)
                    }
                    () = async move {
                        while cancellable() { tokio::time::sleep(std::time::Duration::from_millis(60)).await; }
                    } => return Err(SessionError::Terminal),
                };
                if downloaded
                    .as_deref()
                    .and_then(crate::pictures::avatar_thumbnail)
                    .is_some()
                {
                    image_bytes = downloaded;
                }
            }
        }
        if image_bytes.is_none() && can_batch_head_img {
            if !current() {
                return Err(SessionError::Terminal);
            }
            let guard_current = current.clone();
            image_bytes = wechat_ext_compat::media_ext::fetch_head_img_guarded(
                &self.rpc,
                peer,
                crate::avatars::MAX_SOURCE,
                move || {
                    anyhow::ensure!(guard_current(), "Avatar identity scope ended");
                    Ok(())
                },
            )
            .await
            .map_err(classify)?;
        }
        if !current() {
            return Err(SessionError::Terminal);
        }
        let bytes = image_bytes.ok_or(SessionError::MediaUnavailable)?;
        let image =
            crate::pictures::avatar_thumbnail(&bytes).ok_or(SessionError::MediaUnavailable)?;
        if current() {
            Ok(image)
        } else {
            Err(SessionError::Terminal)
        }
    }

    pub(crate) async fn contact_card(
        &mut self,
        peer: &str,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if !valid_account(peer) || peer.chars().any(char::is_whitespace) {
            return Err(SessionError::InvalidConfiguration);
        }
        if peer.ends_with("@app") {
            let meta = self.lookup_wxa_peer_meta(peer).await?;
            self.ensure_identity()?;
            return Ok(directory::wxa_contact_view(peer, &meta));
        }
        if peer.ends_with("@kefu.openim") {
            let lease = self.client.account_lease().map_err(classify)?;
            let detail = wechat_ext_compat::openim_ext::fetch_openim_kefu_contact_guarded(
                &self.rpc,
                peer,
                || Ok(()),
            )
            .await
            .map_err(classify)?;
            self.ensure_identity()?;
            let mut details = vec![detail];
            let corp_names = self
                .resolve_openim_details(&mut details, move || lease.current())
                .await;
            return Ok(directory::openim_detail_view(
                &details[0],
                corp_names[0].as_deref(),
            ));
        }
        if peer.ends_with("@openim") {
            let lease = self.client.account_lease().map_err(classify)?;
            let raw = self
                .client
                .lookup_openim_contact_raw(peer, None, None)
                .await
                .map_err(classify)?;
            self.ensure_identity()?;
            let detail = wechat_ext_compat::openim_ext::decode_openim_contact_detail(&raw, peer)
                .map_err(classify)?;
            let mut details = vec![detail];
            let corp_names = self
                .resolve_openim_details(&mut details, move || lease.current())
                .await;
            return Ok(directory::openim_detail_view(
                &details[0],
                corp_names[0].as_deref(),
            ));
        }
        let reply = self
            .client
            .lookup_contacts(&[peer.to_owned()])
            .await
            .map_err(classify)?;
        self.ensure_identity()?;
        directory::contact(reply, peer).ok_or(SessionError::InvalidPage)
    }

    pub(crate) async fn room_roster(
        &mut self,
        room: &str,
        require_member: bool,
        current: impl FnOnce() -> bool + Send + 'static,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if !valid_account(room)
            || room.chars().any(char::is_whitespace)
            || !room.ends_with("@chatroom")
        {
            return Err(SessionError::InvalidConfiguration);
        }
        self.avatar_room = None;
        let roster = self
            .client
            .lookup_room_guarded(room, 0, move || {
                anyhow::ensure!(current(), "Room roster scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        self.ensure_identity()?;
        if require_member
            && crate::group_management::membership(
                None,
                Some(&roster),
                &self.expected_account,
                room,
            ) != Some(true)
        {
            return Err(SessionError::InvalidPage);
        }
        directory::roster(roster, room).ok_or(SessionError::InvalidPage)
    }

    /// A stale or partial roster must never authorize a mention or an incoming
    /// group quote. Fetch only the selected room, under this account.
    async fn verify_group_targets(
        &self,
        room: &str,
        ids: &[String],
        sender: Option<&str>,
        everyone: bool,
        current: impl Fn() -> bool + Clone + Send + 'static,
    ) -> bool {
        if ids.is_empty() && sender.is_none() && !everyone {
            return true;
        }
        if !room.ends_with("@chatroom") || !current() {
            return false;
        }
        fn check(
            scope: impl Fn() -> bool + Send + 'static,
        ) -> impl FnOnce() -> anyhow::Result<()> + Send + 'static {
            move || {
                anyhow::ensure!(scope(), "Group mention authorization ended");
                Ok(())
            }
        }
        let fetch = async {
            let contact = if everyone {
                let found = self
                    .client
                    .lookup_contacts_guarded(&[room.to_owned()], check(current.clone()))
                    .await
                    .ok()?;
                Some(directory::one_contact(found, room)?)
            } else {
                None
            };
            let roster = self
                .client
                .lookup_room_guarded(room, 0, check(current.clone()))
                .await
                .ok()?;
            Some((contact, roster))
        };
        let Ok(Some((contact, roster))) =
            tokio::time::timeout(std::time::Duration::from_secs(22), fetch).await
        else {
            return false;
        };
        current()
            && self.ensure_identity().is_ok()
            && members_confirmed(&roster, room, &self.expected_account, ids, sender)
            && (!everyone
                || contact.as_ref().is_some_and(|contact| {
                    everyone_confirmed(contact, &roster, room, &self.expected_account)
                }))
    }

    /// The app durably claims an accepted local outbox row before calling.
    /// Its recorded source ID and timestamp supply the local fields expected
    pub(crate) async fn send_pat(
        &mut self,
        chat_username: String,
        patted_username: String,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if !valid_account(&chat_username)
            || chat_username.chars().any(char::is_whitespace)
            || !valid_account(&patted_username)
            || patted_username.chars().any(char::is_whitespace)
        {
            return Err(SessionError::InvalidConfiguration);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        if !lease.current() || !allowed.load(Ordering::Acquire) || !scope.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        let now_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        let client_message_id = wechat_protocol::pat::pat_client_id(&chat_username, 0, 0, now_ms);
        let local_id = crate::text_send::client_id(client_message_id.as_bytes()).max(1);
        let created_at = u32::try_from((now_ms / 1000).max(1)).unwrap_or(u32::MAX);
        let reply = self
            .client
            .send_pat_guarded(&chat_username, &patted_username, 0, 0, now_ms, move || {
                if lease.current()
                    && allowed.load(Ordering::Acquire)
                    && scope.load(Ordering::Acquire)
                {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Pat authorization has ended")
                        .context(NativeRequestNotSubmitted))
                }
            })
            .await
            .map_err(classify)?;
        self.ensure_identity()?;
        let parsed_pat = wechat_ext_compat::pat_projection::parse_pat_sysmsg(
            &reply.sysmsg,
            &self.expected_account,
        );
        Ok(serde_json::json!({
            "kind": "pat_sent",
            "patReply": {
                "chatUsername": chat_username,
                "pattedUsername": patted_username,
                "serviceCode": reply.service_code,
                "accepted": reply.accepted,
                "patSuffix": parsed_pat.as_ref().map(|p| p.suffix.clone()).unwrap_or_default(),
                "template": parsed_pat.as_ref().map(|p| p.template.clone()).unwrap_or_default(),
                "serverMessageId": reply.server_message_id,
                "clientMessageId": client_message_id,
                "localId": local_id,
                "createdAt": created_at,
                "recallWindowSeconds": 120,
                "sysmsg": reply.sysmsg,
            }
        }))
    }

    pub(crate) async fn send_group_note(
        &mut self,
        chat_username: String,
        title: String,
        entries: Vec<(String, String, String)>,
        format: Option<String>,
        extra: Option<String>,
        note_id: Option<String>,
        author: Option<String>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if !valid_account(&chat_username)
            || chat_username.chars().any(char::is_whitespace)
            || title.trim().is_empty()
            || entries.is_empty()
            || entries.len() > wechat_ext_compat::group_notes::GROUP_NOTE_MAX_ENTRIES
        {
            return Err(SessionError::InvalidConfiguration);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        if !lease.current() || !allowed.load(Ordering::Acquire) || !scope.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        let now_secs = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as u32)
            .unwrap_or(1);
        let now_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        let stored_entries: Vec<wechat_ext_compat::group_notes::StoredNoteEntry> = entries
            .into_iter()
            .map(|(user, time, text)| {
                let user = if user.is_empty() {
                    self.expected_account.clone()
                } else {
                    user
                };
                let time = if time.is_empty() {
                    now_secs.to_string()
                } else {
                    time
                };
                wechat_ext_compat::group_notes::StoredNoteEntry { user, time, text }
            })
            .collect();
        let effective_author = author
            .filter(|a| !a.is_empty())
            .unwrap_or_else(|| self.expected_account.clone());
        let starts = note_id.as_deref().is_none_or(str::is_empty);
        let effective_note_id = note_id
            .filter(|id| !id.is_empty())
            .unwrap_or_else(|| format!("solitaire_{}_{}", self.expected_account, now_ms));
        let draft = wechat_ext_compat::group_notes::GroupNoteDraft {
            title: title.trim(),
            format: format.as_deref(),
            extra: extra.as_deref(),
            author: &effective_author,
            note_id: &effective_note_id,
            starts,
            entries: &stored_entries,
        };
        let (content_xml, rendered_body) =
            wechat_ext_compat::group_notes::build_group_note_xml(&self.expected_account, &draft);
        let client_id = format!(
            "{}_{}_{}",
            self.expected_account,
            now_ms,
            crate::text_send::client_id(content_xml.as_bytes())
        );
        let params = wechat_protocol::forward::AppMsgSendParams {
            destination: chat_username.clone(),
            client_id: client_id.clone(),
            created_at: now_secs,
            subtype: 53,
            content_xml,
            md5: None,
            file_type: None,
            msg_forward_type: 2,
        };
        let reply = self
            .client
            .send_app_msg_with_source_guarded(
                &params,
                Some(wechat_ext_compat::group_notes::GROUP_NOTE_MSG_SOURCE),
                move || {
                    if lease.current()
                        && allowed.load(Ordering::Acquire)
                        && scope.load(Ordering::Acquire)
                    {
                        Ok(())
                    } else {
                        Err(anyhow::anyhow!("Group note authorization has ended")
                            .context(NativeRequestNotSubmitted))
                    }
                },
            )
            .await
            .map_err(classify)?;
        self.ensure_identity()?;
        Ok(serde_json::json!({
            "kind": "group_note_sent",
            "groupNoteReply": {
                "chatUsername": chat_username,
                "noteId": effective_note_id,
                "title": title.trim(),
                "renderedBody": rendered_body,
                "accepted": reply.result.service_code == 0,
                "serviceCode": reply.result.service_code,
                "serverMessageId": reply.result.server_message_id,
                "serverCreateTime": reply.server_create_time.unwrap_or(now_secs),
                "clientId": client_id,
            }
        }))
    }

    pub(crate) async fn send_reviewed_forward(
        &mut self,
        draft: crate::combine_send::Draft,
        separate: bool,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let Ok(params) = draft.prepare(&self.expected_account, separate) else {
            return Ok(serde_json::json!({"kind":"combined_forward_not_submitted"}));
        };
        self.submit_prepared_forward(params, allowed, scope).await
    }

    pub(crate) async fn send_forward_text(
        &mut self,
        draft: crate::combine_send::ForwardText,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let Ok(params) = draft.prepare(&self.expected_account) else {
            return Ok(serde_json::json!({"kind":"combined_forward_not_submitted"}));
        };
        self.submit_prepared_forward(params, allowed, scope).await
    }
    async fn submit_prepared_forward(
        &mut self,
        params: crate::combine_send::Prepared,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        use crate::text_send::{classify_quote, TextOutcome};
        let lease = self.client.account_lease().map_err(classify)?;
        let id = crate::text_send::client_id(params.operation().as_bytes());
        if self.attempted_send.contains(&id) {
            return Ok(serde_json::json!({"kind":"combined_forward_unconfirmed"}));
        }
        if id == 0
            || self.attempted_send.len() >= 8_000
            || !lease.current()
            || !allowed.load(Ordering::Acquire)
            || !scope.load(Ordering::Acquire)
        {
            return Ok(serde_json::json!({"kind":"combined_forward_not_submitted"}));
        }
        self.attempted_send.insert(id);
        let handoff = move || {
            if lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire) {
                Ok(())
            } else {
                Err(anyhow::anyhow!("Forward authorization ended")
                    .context(NativeRequestNotSubmitted))
            }
        };
        // The durable Swift review and per-session operation admission precede
        // all TP reads and uploads. No partial record is ever sent.
        let params = if let crate::combine_send::Prepared::Pending {
            mut params,
            mut payload,
            copies,
        } = params
        {
            let prepare = async {
                let config = self.client.cdn_config_guarded(&handoff).await?;
                let cdn = self.bind_cdn(config, std::time::Duration::from_secs(25))?;
                for (index, plan) in copies {
                    handoff()?;
                    let item = payload
                        .items
                        .get_mut(index)
                        .ok_or_else(|| anyhow::anyhow!("invalid record index"))?;
                    plan.transfer(item, &params.destination, &self.transport, &cdn, &handoff)
                        .await?;
                }
                handoff()?;
                wechat_protocol::forward::combine_record_xml(&self.expected_account, &payload)
            };
            match tokio::time::timeout(std::time::Duration::from_secs(110), prepare).await {
                Ok(Ok(xml)) => params.content_xml = xml,
                Ok(Err(e)) if is_session_rejected(&e) => {
                    return Err(SessionError::ServiceRequiresApproval)
                }
                _ => return Ok(serde_json::json!({"kind":"combined_forward_not_submitted"})),
            }
            crate::combine_send::Prepared::App(params)
        } else {
            params
        };
        let history_digest = match &params {
            crate::combine_send::Prepared::App(app) if app.subtype == 19 => {
                crate::forward_record::history_digest(&app.content_xml)
            }
            _ => None,
        };
        let outcome = match params {
            crate::combine_send::Prepared::Pending { .. } => return Err(SessionError::InvalidPage),
            crate::combine_send::Prepared::Text {
                recipient,
                created_at,
                body,
                ..
            } => {
                if wechat_protocol::clawbot::is_clawbot_chat(&recipient) {
                    crate::text_send::classify_quote(
                        self.client
                            .send_clawbot_guarded(
                                &recipient,
                                &id.to_string(),
                                wechat_protocol::clawbot::ClawBotMessage::Text(body),
                                handoff,
                            )
                            .await,
                    )
                } else {
                    crate::text_send::classify_send(
                        self.client
                            .send_text_guarded(
                                &recipient,
                                &body,
                                wechat_protocol::TextSendOptions {
                                    created_at,
                                    client_message_id: id,
                                    source: None,
                                },
                                handoff,
                            )
                            .await,
                    )
                }
            }
            crate::combine_send::Prepared::Contact {
                recipient,
                created_at,
                kind,
                xml,
                ..
            } => crate::text_send::classify_send(
                self.client
                    .send_contact_card_guarded(&recipient, &xml, kind, created_at, id, handoff)
                    .await,
            ),
            crate::combine_send::Prepared::Location {
                recipient,
                operation: _,
                created_at,
                xml,
            } => crate::text_send::classify_send(
                self.client
                    .send_location_guarded(&recipient, &xml, created_at, id, handoff)
                    .await,
            ),
            crate::combine_send::Prepared::App(params) => {
                let response = self.client.send_app_msg_guarded(&params, handoff).await;
                if response.as_ref().is_ok_and(|receipt| {
                    receipt.status == wechat_protocol::media_send::SendStatus::Rejected
                        && receipt.service_code != 0
                        && receipt.server_message_id.is_none()
                }) {
                    TextOutcome::Rejected
                } else {
                    classify_quote(response)
                }
            }
        };
        self.ensure_identity()?;
        Ok(match outcome {
            TextOutcome::Accepted { server_id } => {
                serde_json::json!({"kind":"combined_forward_accepted","serverID":server_id,"historyDigest":history_digest})
            }
            TextOutcome::Rejected => serde_json::json!({"kind":"combined_forward_rejected"}),
            TextOutcome::NotSubmitted => {
                serde_json::json!({"kind":"combined_forward_not_submitted"})
            }
            TextOutcome::NeedsReview => serde_json::json!({"kind":"combined_forward_unconfirmed"}),
        })
    }

    pub(crate) async fn send_contact_card(
        &mut self,
        recipient: String,
        contact_username: String,
        nickname_hint: Option<ContactCardNicknameHint>,
        client_id: u32,
        created_at: u32,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        let contact_username = contact_card_target(&self.expected_account, &contact_username);
        if wechat_protocol::ordinary_identity(&recipient).is_err()
            || wechat_protocol::ordinary_identity(contact_username).is_err()
            || contact_username.ends_with("@openim")
            || contact_username.ends_with("@kefu.openim")
            || contact_username.ends_with("@stranger")
            || client_id == 0
            || created_at == 0
        {
            return Err(SessionError::InvalidConfiguration);
        }
        let lookup = self
            .client
            .lookup_contacts(&[contact_username.to_owned()])
            .await
            .map_err(classify)?;
        self.ensure_identity()?;
        let card_xml = resolved_contact_card_xml(
            lookup,
            &self.expected_account,
            contact_username,
            nickname_hint.as_ref(),
        )?;
        let lease = self.client.account_lease().map_err(classify)?;
        if !lease.current() || !allowed.load(Ordering::Acquire) || !scope.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        let reply = self
            .client
            .send_contact_card_guarded(
                &recipient,
                &card_xml,
                42,
                created_at,
                client_id,
                move || {
                    if lease.current()
                        && allowed.load(Ordering::Acquire)
                        && scope.load(Ordering::Acquire)
                    {
                        Ok(())
                    } else {
                        Err(anyhow::anyhow!("Contact card authorization has ended")
                            .context(NativeRequestNotSubmitted))
                    }
                },
            )
            .await
            .map_err(classify)?;
        self.ensure_identity()?;
        use crate::text_send::{classify_send, TextOutcome};
        Ok(match classify_send(Ok(reply)) {
            TextOutcome::Accepted { server_id } => serde_json::json!({
                "kind": "contact_card_sent",
                "serverID": server_id,
                "accepted": true,
            }),
            TextOutcome::Rejected => serde_json::json!({"kind": "contact_card_rejected"}),
            _ => serde_json::json!({"kind": "contact_card_needs_review"}),
        })
    }

    pub(crate) async fn prepare_card_friend(
        &mut self,
        peer: String,
        message_id: String,
        packet_b64: String,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        use base64::{engine::general_purpose::STANDARD, Engine};
        self.ensure_identity()?;
        let packet = STANDARD
            .decode(&packet_b64)
            .map_err(|_| SessionError::InvalidConfiguration)?;
        if packet.is_empty() || packet.len() > crate::pictures::MAX_PACKET {
            return Err(SessionError::InvalidConfiguration);
        }
        let msg = wire::decode_add_message(&packet, &self.expected_account)
            .map_err(|_| SessionError::InvalidConfiguration)?;
        if msg.peer != peer
            || msg.server_message_id.as_deref() != Some(message_id.as_str())
            || !matches!(msg.message_type, 42 | 66 | 67)
        {
            return Err(SessionError::InvalidConfiguration);
        }
        let raw = msg
            .content_text
            .as_deref()
            .ok_or(SessionError::InvalidPage)?;
        let content = crate::message_projection::group_sender(&msg, &self.expected_account)
            .and_then(|sender| raw.strip_prefix(sender)?.strip_prefix(":\n"))
            .unwrap_or(raw);
        let (card, ticket) = wechat_ext_compat::message_cards::parse_shared_contact_ticket(content)
            .ok_or(SessionError::InvalidPage)?;
        if !card.can_add_friend
            || (msg.message_type != 42 && !card.username.ends_with("@openim"))
            || (card.username.ends_with("@openim") && ticket.is_none())
        {
            return Err(SessionError::InvalidPage);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        if !lease.current() || !allowed.load(Ordering::Acquire) || !scope.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        if let Some(ticket) = ticket {
            let query = card.alias.clone().unwrap_or_else(|| card.username.clone());
            let discovery = self
                .friends
                .remember_contact_card(
                    &self.expected_account,
                    wechat_protocol::ContactRequestTarget {
                        username: card.username,
                        ticket,
                        scene: 17,
                    },
                    query,
                    lease,
                    std::time::Instant::now(),
                )
                .map_err(|_| SessionError::InvalidPage)?;
            return Ok(serde_json::json!({
                "kind": "discovery",
                "discovery": discovery,
            }));
        }
        let query = card
            .alias
            .filter(|a| crate::friends::valid_query(a))
            .unwrap_or(card.username);
        if !crate::friends::valid_query(&query) {
            return Ok(serde_json::json!({
                "kind": "error",
                "error": "rejected",
            }));
        }
        let found = match self.client.search_contact(&query).await {
            Ok(found) => found,
            Err(error)
                if error
                    .downcast_ref::<wechat_protocol::ServiceRejected>()
                    .is_some() =>
            {
                return Ok(serde_json::json!({
                    "kind": "error",
                    "error": "rejected",
                }));
            }
            Err(error) => return Err(classify(error)),
        };
        self.ensure_identity()?;
        let discovery = self
            .friends
            .remember(
                &self.expected_account,
                found,
                lease,
                std::time::Instant::now(),
            )
            .map_err(|_| SessionError::InvalidPage)?;
        Ok(serde_json::json!({
            "kind": "discovery",
            "discovery": discovery,
        }))
    }

    pub(crate) async fn transfer_rpc(
        &mut self,
        op: &str,
        peer: String,
        message_id: String,
        packet_b64: String,
        signing_key: Option<String>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        use base64::{engine::general_purpose::STANDARD, Engine};
        self.ensure_identity()?;
        let resolved_key = signing_key
            .map(|k| k.trim().to_owned())
            .filter(|k| !k.is_empty())
            .or_else(|| {
                std::env::var("XIAOMEI_WCPAY_SIGN_KEY")
                    .ok()
                    .map(|k| k.trim().to_owned())
                    .filter(|k| !k.is_empty())
            })
            .unwrap_or_else(|| wechat_ext_payments::DEFAULT_WCPAY_SIGN_KEY.to_owned());
        let packet = STANDARD
            .decode(&packet_b64)
            .map_err(|_| SessionError::InvalidConfiguration)?;
        if packet.is_empty() || packet.len() > crate::pictures::MAX_PACKET {
            return Err(SessionError::InvalidConfiguration);
        }
        let (_trans_id, transfer_id, invalid_time, _other_party, transfer_attach, payment_key) =
            crate::message_projection::extract_transfer_params(
                &packet,
                &self.expected_account,
                &peer,
                &message_id,
            )
            .ok_or(SessionError::InvalidConfiguration)?;
        let lease = self.client.account_lease().map_err(classify)?;
        if !lease.current() || !allowed.load(Ordering::Acquire) || !scope.load(Ordering::Acquire) {
            return Err(SessionError::Terminal);
        }
        let action_op = match op {
            "query" => None,
            "confirm" => Some(wechat_ext_payments::TransferActionOp::Confirm),
            "refuse" => Some(wechat_ext_payments::TransferActionOp::Refuse),
            _ => return Err(SessionError::InvalidConfiguration),
        };
        let transfer = wechat_protocol::payments::TransferRef {
            transfer_id,
            invalid_time,
            chat: peer,
            attach: transfer_attach,
        };
        transfer
            .validate()
            .map_err(|_| SessionError::InvalidConfiguration)?;
        let reply = match wechat_ext_payments::PaymentRpcClient::new(&self.rpc)
            .guarded_transfer(transfer, action_op, &resolved_key, move || {
                if lease.current()
                    && allowed.load(Ordering::Acquire)
                    && scope.load(Ordering::Acquire)
                {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Transfer authorization ended")
                        .context(NativeRequestNotSubmitted))
                }
            })
            .await
        {
            Ok(reply) => reply,
            Err(error) => {
                if is_session_rejected(&error) {
                    return Err(SessionError::ServiceRequiresApproval);
                }
                return Ok(serde_json::json!({
                    "kind": "error", "error": payment_rpc_error_detail(&error),
                }));
            }
        };
        self.ensure_identity()?;
        Ok(serde_json::json!({
            "kind": "payment_reply",
            "paymentKey": payment_key,
            "paymentReply": reply.json,
        }))
    }

    pub(crate) fn prepare_forwarded_media(
        &self,
        peer: &str,
        message_id: &str,
        packet_b64: &str,
        item_path: &str,
        thumbnail: bool,
    ) -> Result<Result<PreparedForwardedMedia, serde_json::Value>, SessionError> {
        use base64::{engine::general_purpose::STANDARD, Engine};
        self.ensure_identity()?;
        let packet = STANDARD
            .decode(packet_b64)
            .map_err(|_| SessionError::InvalidConfiguration)?;
        if packet.is_empty() || packet.len() > 1024 * 1024 {
            return Err(SessionError::InvalidConfiguration);
        }
        let Some((data_type, file_ext, title, plans)) = crate::forwarded_card::media_download_plans(
            &packet,
            &self.expected_account,
            peer,
            message_id,
            item_path,
            thumbnail,
        ) else {
            return Ok(Err(serde_json::json!({
                "kind": "error",
                "error": "no_media_locator",
            })));
        };
        self.client.account_lease().map_err(classify)?;
        Ok(Ok(PreparedForwardedMedia {
            client: self.client.clone(),
            transport: self.transport.clone(),
            direct_cdn: self.direct_cdn.clone(),
            data_type,
            file_ext,
            title,
            plans,
            thumbnail,
        }))
    }

    pub(crate) fn prepare_forwarded_avatar(
        &self,
        url: String,
    ) -> Result<PreparedForwardedAvatar, SessionError> {
        self.ensure_identity()?;
        let parsed = wechat_protocol::media::validate_avatar_url(&url)
            .map_err(|_| SessionError::MediaUnavailable)?;
        if parsed.scheme() != "https" {
            return Err(SessionError::NotApproved);
        }
        Ok(PreparedForwardedAvatar {
            transport: self.transport.clone(),
            url,
        })
    }

    pub(crate) async fn load_forwarded_media(
        &mut self,
        peer: String,
        message_id: String,
        packet_b64: String,
        item_path: String,
        thumbnail: bool,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let prepared = match self.prepare_forwarded_media(
            &peer,
            &message_id,
            &packet_b64,
            &item_path,
            thumbnail,
        )? {
            Ok(job) => job,
            Err(err_json) => return Ok(err_json),
        };
        let (value, _) = prepared.run(None, allowed, scope).await?;
        self.ensure_identity()?;
        Ok(value)
    }

    pub(crate) async fn load_forwarded_avatar(
        &mut self,
        url: String,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let prepared = self.prepare_forwarded_avatar(url)?;
        prepared.run(allowed, scope).await
    }

    /// by the upstream builder. A service receipt is not a sync cursor.
    pub(crate) async fn recall_once(
        &mut self,
        intent: RecallIntent,
        authorized: Arc<AtomicBool>,
    ) -> RecallOutcome {
        if self.ensure_identity().is_err()
            || intent.account != self.expected_account
            || intent.recipient != intent.confirmed_recipient
            || wechat_protocol::ordinary_identity(&intent.recipient).is_err()
            || crate::text_send::client_id(intent.source_operation.as_bytes()) != intent.local_id
            || !authorized.load(Ordering::Acquire)
        {
            return RecallOutcome::NotSubmitted;
        }
        let request = MessageRecall::for_source(
            intent.recipient,
            intent.server_id,
            intent.local_id,
            intent.created_at,
        );
        if request.validate().is_err() {
            return RecallOutcome::NotSubmitted;
        }
        if let Ok(now) = wechat_protocol::wire::unix_time() {
            if recall_window_expired(request.create_time, now, intent.is_file) {
                return RecallOutcome::Rejected;
            }
        }
        let target = (request.peer_username.clone(), request.server_id.clone());
        if self.attempted_recall.contains(&target) {
            return RecallOutcome::NeedsReview;
        }
        let Ok(lease) = self.client.account_lease() else {
            return RecallOutcome::NotSubmitted;
        };
        if self.attempted_recall.len() >= 8_000 || !lease.current() {
            return RecallOutcome::NotSubmitted;
        }
        self.attempted_recall.insert(target);
        match self
            .client
            .recall_message_guarded(&request, move || {
                if lease.current() && authorized.load(Ordering::Acquire) {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Recall authorization has ended")
                        .context(NativeRequestNotSubmitted))
                }
            })
            .await
        {
            Ok(reply) if reply.accepted => RecallOutcome::Accepted,
            Ok(_) => RecallOutcome::Rejected,
            Err(error) if error.is::<NativeRequestNotSubmitted>() => RecallOutcome::NotSubmitted,
            Err(_) => RecallOutcome::NeedsReview,
        }
    }

    pub(crate) async fn recall_pat_once(
        &mut self,
        chat_username: String,
        server_id: String,
        client_message_id: String,
        local_id: u32,
        created_at: u32,
        authorized: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> RecallOutcome {
        if self.ensure_identity().is_err()
            || !valid_account(&chat_username)
            || chat_username.chars().any(char::is_whitespace)
            || !authorized.load(Ordering::Acquire)
            || !scope.load(Ordering::Acquire)
        {
            return RecallOutcome::NotSubmitted;
        }
        let request = MessageRecall {
            peer_username: chat_username,
            server_id,
            local_id,
            create_time: created_at,
            client_message_id,
        };
        if request.validate().is_err() {
            return RecallOutcome::NotSubmitted;
        }
        if let Ok(now) = wechat_protocol::wire::unix_time() {
            if recall_window_expired(request.create_time, now, false) {
                return RecallOutcome::Rejected;
            }
        }
        let target = (request.peer_username.clone(), request.server_id.clone());
        if self.attempted_recall.contains(&target) {
            return RecallOutcome::NeedsReview;
        }
        let Ok(lease) = self.client.account_lease() else {
            return RecallOutcome::NotSubmitted;
        };
        if self.attempted_recall.len() >= 8_000 || !lease.current() {
            return RecallOutcome::NotSubmitted;
        }
        self.attempted_recall.insert(target);
        match self
            .client
            .recall_message_guarded(&request, move || {
                if lease.current()
                    && authorized.load(Ordering::Acquire)
                    && scope.load(Ordering::Acquire)
                {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Pat recall authorization has ended")
                        .context(NativeRequestNotSubmitted))
                }
            })
            .await
        {
            Ok(reply) if reply.accepted => RecallOutcome::Accepted,
            Ok(_) => RecallOutcome::Rejected,
            Err(error) if error.is::<NativeRequestNotSubmitted>() => RecallOutcome::NotSubmitted,
            Err(_) => RecallOutcome::NeedsReview,
        }
    }

    /// Submit one user-confirmed text from a durable outbox. Authorization is
    /// revocable immediately before handoff. No retry or fallback is performed.
    pub async fn submit_text_once(
        &mut self,
        text: PersistedText<'_>,
        authorized: Arc<AtomicBool>,
    ) -> TextOutcome {
        self.submit_text_with_everyone(text, false, authorized)
            .await
    }

    pub(crate) async fn submit_text_with_everyone(
        &mut self,
        text: PersistedText<'_>,
        everyone: bool,
        authorized: Arc<AtomicBool>,
    ) -> TextOutcome {
        if self.ensure_identity().is_err()
            || !text.valid_for(&self.expected_account)
            || (everyone && !crate::text_send::valid_everyone_intent(text))
            || !authorized.load(Ordering::Acquire)
        {
            return TextOutcome::NotSubmitted;
        }
        if self.attempted_send.contains(&text.client_id) {
            return TextOutcome::NeedsReview;
        }
        if self.attempted_send.len() >= 8_000 {
            return TextOutcome::NotSubmitted;
        }
        let Ok(lease) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        let permission_lease = lease.clone();
        let permission_auth = authorized.clone();
        if !self
            .verify_group_targets(text.recipient, text.mentions, None, everyone, move || {
                permission_lease.current() && permission_auth.load(Ordering::Acquire)
            })
            .await
            || !authorized.load(Ordering::Acquire)
            || !lease.current()
        {
            return TextOutcome::NotSubmitted;
        }
        if wechat_protocol::clawbot::is_clawbot_chat(text.recipient) {
            if everyone || !text.mentions.is_empty() {
                return TextOutcome::NotSubmitted;
            }
            self.attempted_send.insert(text.client_id);
            let result = self
                .client
                .send_clawbot_guarded(
                    text.recipient,
                    &text.client_id.to_string(),
                    wechat_protocol::clawbot::ClawBotMessage::Text(text.content.to_owned()),
                    move || {
                        anyhow::ensure!(
                            lease.current() && authorized.load(Ordering::Acquire),
                            "Text send authorization has ended"
                        );
                        Ok(())
                    },
                )
                .await;
            return classify_quote(result);
        }
        let source = if everyone {
            Some(crate::text_send::everyone_source())
        } else {
            mention_source(text.mentions)
        };
        self.attempted_send.insert(text.client_id);
        let result = self
            .client
            .send_text_guarded(
                text.recipient,
                text.content,
                wechat_protocol::TextSendOptions {
                    created_at: text.created_at,
                    client_message_id: text.client_id,
                    source,
                },
                move || {
                    anyhow::ensure!(
                        lease.current() && authorized.load(Ordering::Acquire),
                        "Text send authorization has ended"
                    );
                    Ok(())
                },
            )
            .await;
        classify_send(result)
    }

    /// Send a confirmed structured card, never caller-provided XML or a URL fetch.
    pub(crate) async fn submit_share_once(
        &mut self,
        intent: PersistedText<'_>,
        card: &ShareFields,
        authorized: Arc<AtomicBool>,
    ) -> TextOutcome {
        if self.ensure_identity().is_err()
            || !intent.valid_for(&self.expected_account)
            || !intent.mentions.is_empty()
            || intent.content != card.title
            || !authorized.load(Ordering::Acquire)
        {
            return TextOutcome::NotSubmitted;
        }
        let Some(xml) = card.build(&self.expected_account) else {
            return TextOutcome::NotSubmitted;
        };
        if self.attempted_send.contains(&intent.client_id) {
            return TextOutcome::NeedsReview;
        }
        let Ok(lease) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        if self.attempted_send.len() >= 8_000 || !lease.current() {
            return TextOutcome::NotSubmitted;
        }
        let client_id = format!("aw_{}", intent.operation_id.replace('-', ""));
        self.attempted_send.insert(intent.client_id);
        let result = self
            .client
            .send_share_guarded(
                intent.recipient,
                &client_id,
                intent.created_at,
                &xml,
                move || {
                    if lease.current() && authorized.load(Ordering::Acquire) {
                        Ok(())
                    } else {
                        Err(anyhow::anyhow!("Share authorization has ended")
                            .context(NativeRequestNotSubmitted))
                    }
                },
            )
            .await;
        if result.as_ref().is_ok_and(|receipt| {
            receipt.status == wechat_protocol::media_send::SendStatus::Rejected
                && receipt.service_code != 0
        }) {
            return TextOutcome::Rejected;
        }
        // Quote and share use the same final app message acknowledgement.
        classify_quote(result)
    }

    pub(crate) async fn submit_miniprogram_card_once(
        &mut self,
        intent: PersistedText<'_>,
        card: &crate::miniprogram_card::MiniProgramCard,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> TextOutcome {
        if self.ensure_identity().is_err()
            || !intent.valid_for(&self.expected_account)
            || intent.recipient == self.expected_account
            || intent.recipient == "notify@all"
            || !intent.mentions.is_empty()
            || intent.content != card.title
            || !allowed.load(Ordering::Acquire)
            || !scope.load(Ordering::Acquire)
        {
            return TextOutcome::NotSubmitted;
        }
        let content = {
            let active = self.miniprogram_sessions.lock().await;
            active
                .get(&card.session_id)
                .and_then(|s| card.build(&self.expected_account, s))
        };
        let Some(content_xml) = content else {
            return TextOutcome::NotSubmitted;
        };
        let Ok(lease) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        if !lease.current() || self.attempted_send.len() >= 8_000 {
            return TextOutcome::NotSubmitted;
        }
        if !self.attempted_send.insert(intent.client_id) {
            return TextOutcome::NeedsReview;
        }
        let params = wechat_protocol::forward::AppMsgSendParams {
            destination: intent.recipient.to_owned(),
            client_id: format!("aw_{}", intent.operation_id.replace('-', "")),
            created_at: intent.created_at,
            subtype: 33,
            content_xml,
            md5: None,
            file_type: None,
            msg_forward_type: 2,
        };
        let result = self
            .client
            .send_app_msg_guarded(&params, move || {
                if lease.current()
                    && allowed.load(Ordering::Acquire)
                    && scope.load(Ordering::Acquire)
                {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Mini Program share consent expired")
                        .context(NativeRequestNotSubmitted))
                }
            })
            .await;
        if result.as_ref().is_ok_and(|r| {
            r.status == wechat_protocol::media_send::SendStatus::Rejected && r.service_code != 0
        }) {
            return TextOutcome::Rejected;
        }
        classify_quote(result)
    }

    pub(crate) async fn submit_music_card_once(
        &mut self,
        intent: PersistedText<'_>,
        card: &MusicCardFields,
        authorized: Arc<AtomicBool>,
    ) -> TextOutcome {
        if self.ensure_identity().is_err()
            || !intent.valid_for(&self.expected_account)
            || !intent.mentions.is_empty()
            || intent.content != card.title
            || !authorized.load(Ordering::Acquire)
        {
            return TextOutcome::NotSubmitted;
        }
        let Some(xml) = card.build(&self.expected_account) else {
            return TextOutcome::NotSubmitted;
        };
        if self.attempted_send.contains(&intent.client_id) {
            return TextOutcome::NeedsReview;
        }
        let Ok(lease) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        if self.attempted_send.len() >= 8_000 || !lease.current() {
            return TextOutcome::NotSubmitted;
        }
        let client_id = format!("aw_{}", intent.operation_id.replace('-', ""));
        self.attempted_send.insert(intent.client_id);
        let params = wechat_protocol::forward::AppMsgSendParams {
            destination: intent.recipient.to_owned(),
            client_id,
            created_at: intent.created_at,
            subtype: card.subtype,
            content_xml: xml,
            md5: None,
            file_type: None,
            msg_forward_type: 2,
        };
        let result = self
            .client
            .send_app_msg_guarded(&params, move || {
                if lease.current() && authorized.load(Ordering::Acquire) {
                    Ok(())
                } else {
                    Err(anyhow::anyhow!("Music card authorization has ended")
                        .context(NativeRequestNotSubmitted))
                }
            })
            .await;
        if result.as_ref().is_ok_and(|receipt| {
            receipt.status == wechat_protocol::media_send::SendStatus::Rejected
                && receipt.service_code != 0
        }) {
            return TextOutcome::Rejected;
        }
        classify_quote(result)
    }

    /// Submit a persisted reply to one verified, same-thread original.
    pub async fn submit_quote_once(
        &mut self,
        text: PersistedText<'_>,
        original: QuoteOriginal<'_>,
        authorized: Arc<AtomicBool>,
    ) -> TextOutcome {
        self.submit_quote_with_everyone(text, original, false, authorized)
            .await
    }

    pub(crate) async fn submit_quote_with_everyone(
        &mut self,
        text: PersistedText<'_>,
        original: QuoteOriginal<'_>,
        everyone: bool,
        authorized: Arc<AtomicBool>,
    ) -> TextOutcome {
        if self.ensure_identity().is_err()
            || !text.valid_for(&self.expected_account)
            || (everyone && !crate::text_send::valid_everyone_intent(text))
            || !authorized.load(Ordering::Acquire)
        {
            return TextOutcome::NotSubmitted;
        }
        let Some(xml) = original.build(&text) else {
            return TextOutcome::NotSubmitted;
        };
        if self.attempted_send.contains(&text.client_id) {
            return TextOutcome::NeedsReview;
        }
        if self.attempted_send.len() >= 8_000 {
            return TextOutcome::NotSubmitted;
        }
        let Ok(lease) = self.client.account_lease() else {
            return TextOutcome::NotSubmitted;
        };
        let permission_lease = lease.clone();
        let permission_auth = authorized.clone();
        if !self
            .verify_group_targets(
                text.recipient,
                text.mentions,
                original.group_sender,
                everyone,
                move || permission_lease.current() && permission_auth.load(Ordering::Acquire),
            )
            .await
            || !authorized.load(Ordering::Acquire)
            || !lease.current()
        {
            return TextOutcome::NotSubmitted;
        }
        if wechat_protocol::clawbot::is_clawbot_chat(text.recipient) {
            return TextOutcome::NotSubmitted;
        }
        let source = if everyone {
            Some(crate::text_send::everyone_source())
        } else {
            mention_source(text.mentions)
        };
        self.attempted_send.insert(text.client_id);
        let client_id = text.client_id.to_string();
        let result = self
            .client
            .send_quote_guarded(
                text.recipient,
                &client_id,
                text.created_at,
                &xml,
                source.as_deref(),
                move || {
                    anyhow::ensure!(
                        lease.current() && authorized.load(Ordering::Acquire),
                        "Quote send authorization has ended"
                    );
                    Ok(())
                },
            )
            .await;
        classify_quote(result)
    }

    /// Stop accepting work and drain outstanding protocol operations.
    pub async fn shutdown(self) -> Result<(), SessionError> {
        self.client.shutdown().await.map_err(classify)
    }
}

pub(crate) fn members_confirmed(
    roster: &wire::RoomRoster,
    room: &str,
    account: &str,
    ids: &[String],
    sender: Option<&str>,
) -> bool {
    if roster.room_id != room {
        return false;
    }
    let Some(full) = &roster.full_member_ids else {
        return false;
    };
    let member = |id: &str| full.iter().any(|row| row == id);
    member(account) && ids.iter().all(|id| member(id)) && sender.is_none_or(member)
}

fn everyone_confirmed(
    contact: &wire::ContactRecord,
    roster: &wire::RoomRoster,
    room: &str,
    account: &str,
) -> bool {
    use wechat_protocol::protobuf as p;
    let Ok(fields) = p::decode(&contact.raw) else {
        return false;
    };
    // Absent self-membership can be supplied by the full roster, but malformed
    // or explicitly departed contact evidence is never ignored.
    let available = matches!(
        p::optional(&fields, 85),
        Ok(None | Some(p::Value::Varint(0 | 1)))
    );
    if contact.username != room
        || roster.room_id != room
        || !available
        || crate::group_management::membership(Some(contact), Some(roster), account, room)
            != Some(true)
    {
        return false;
    }
    let Some(members) = roster.full_member_ids.as_ref() else {
        return false;
    };
    let complete: std::collections::HashSet<_> = members.iter().map(String::as_str).collect();
    if complete.len() != members.len() || !complete.contains(account) {
        return false;
    }
    if roster.owner.as_deref() == Some(account) {
        return true;
    }
    roster.administrator_ids.as_ref().is_some_and(|admins| {
        let unique: std::collections::HashSet<_> = admins.iter().map(String::as_str).collect();
        unique.len() == admins.len() && unique.is_subset(&complete) && unique.contains(account)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn contact_card_send_uses_upstream_fields_only_for_the_requested_identity() {
        use wechat_protocol::protobuf as p;
        let raw = p::message(&[
            p::bytes(1, &p::bytes(1, b"wxid_sample")),
            p::bytes(2, &p::bytes(1, b"A & B")),
            p::bytes(21, b"example signature"),
        ])
        .unwrap();
        let lookup = |code| wire::ContactLookup {
            contacts: vec![wire::decode_contact_record(&raw).unwrap()],
            results: vec![code],
        };
        let xml = resolved_contact_card_xml(lookup(0), "account", "wxid_sample", None).unwrap();
        let doc = roxmltree::Document::parse(&xml).unwrap();
        let card = doc.root_element();
        assert_eq!(card.attribute("nickname"), Some("A & B"));
        assert_eq!(card.attribute("sign"), Some("example signature"));
        assert_eq!(
            resolved_contact_card_xml(lookup(1), "account", "wxid_sample", None),
            Err(SessionError::InvalidPage)
        );
        assert_eq!(
            resolved_contact_card_xml(lookup(0), "account", "wxid_other", None),
            Err(SessionError::InvalidPage)
        );
    }

    #[test]
    fn contact_card_self_and_scoped_nickname_fallback() {
        use wechat_protocol::protobuf as p;
        let own = "wxid_owner";
        let target = contact_card_target(own, "self");
        assert_eq!(target, own);
        assert_eq!(contact_card_target(own, "wxid_friend"), "wxid_friend");
        let make = |nick: &str| {
            let raw = p::message(&[
                p::bytes(1, &p::bytes(1, own.as_bytes())),
                p::bytes(2, &p::bytes(1, nick.as_bytes())),
            ])
            .unwrap();
            wire::ContactLookup {
                contacts: vec![wire::decode_contact_record(&raw).unwrap()],
                results: vec![0],
            }
        };
        for (account, user, cached, service, expected) in [
            (own, own, "  A & B  ", "", "A & B"),
            (own, own, "cached", "remote", "remote"),
            ("other", own, "private", "", ""),
            (own, "other", "private", "", ""),
            (own, own, "bad\u{202e}name", "", ""),
        ] {
            let hint = ContactCardNicknameHint {
                account: account.into(),
                username: user.into(),
                nickname: cached.into(),
            };
            let xml = resolved_contact_card_xml(make(service), own, target, Some(&hint)).unwrap();
            assert_eq!(
                roxmltree::Document::parse(&xml)
                    .unwrap()
                    .root_element()
                    .attribute("nickname"),
                Some(expected)
            );
        }
    }

    #[test]
    fn sticker_library_diagnostic_is_scoped_to_saved_service() {
        assert_eq!(
            classify_sticker_library(
                anyhow::Error::new(ServiceRejected::new(Service::Sync, -13))
                    .context("arbitrary server detail")
            ),
            SessionError::StickerLibraryRejected(-13),
        );
        assert_eq!(
            classify_sticker_library(ServiceRejected::new(Service::NativeEnvelope, -13).into()),
            SessionError::StickerLibraryRejected(-13),
        );
        assert_eq!(
            classify_sticker_library(TransportError::Timeout.into()),
            SessionError::TransportUnavailable,
        );
    }

    #[test]
    fn media_error_categories_do_not_promote_unknown_or_integrity_failures_to_transport() {
        for (error, expected) in [
            (
                anyhow::Error::from(TransportError::Timeout).context("bounded read"),
                SessionError::MediaTimeout,
            ),
            (
                TransportError::Interrupted.into(),
                SessionError::TransportUnavailable,
            ),
            (
                TransportError::DestinationNotAllowed.into(),
                SessionError::NotApproved,
            ),
            (
                anyhow::anyhow!("CDN HTTP status 429"),
                SessionError::MediaBusy,
            ),
            (
                anyhow::anyhow!("CDN HTTP status 410"),
                SessionError::MediaExpired,
            ),
            (
                anyhow::anyhow!("CDN HTTP status 404"),
                SessionError::MediaNoSource,
            ),
            (
                anyhow::anyhow!("Advertised media checksum mismatch"),
                SessionError::MediaIntegrity,
            ),
            (
                anyhow::anyhow!("unexpected reply"),
                SessionError::MediaUnavailable,
            ),
        ] {
            assert_eq!(classify_media_error(error), expected);
        }
    }

    #[test]
    fn pairing_exchange_diagnostics_preserve_stage_and_do_not_emit_raw_errors() {
        let context = |error: anyhow::Error| error.context(LoginCompletionStage::RedirectExchange);
        let blocked = context(EndpointError::NotApproved.into());
        assert_eq!(
            PairingDiagnostic::from_exchange(&blocked),
            PairingDiagnostic {
                error: "login_region_unapproved",
                code: "AUTH-ROUTE-REGION".into(),
            }
        );
        let timeout = context(TransportError::Timeout.into());
        assert_eq!(
            PairingDiagnostic::from_exchange(&timeout).code,
            "AUTH-NET-REGION"
        );
        let service = anyhow::Error::from(ServiceRejected::new(
            wechat_protocol::Service::AccountAuthentication,
            -301,
        ));
        assert_eq!(
            PairingDiagnostic::from_exchange(&service),
            PairingDiagnostic {
                error: "login_service_error",
                code: "AUTH-WX--301".into(),
            }
        );
        let private =
            anyhow::anyhow!("secret token and payload").context(LoginCompletionStage::Account);
        assert_eq!(
            PairingDiagnostic::from_exchange(&private),
            PairingDiagnostic {
                error: "login_exchange_unverified",
                code: "AUTH-ACCOUNT".into(),
            }
        );
    }
    use std::sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    };
    use std::time::Duration;

    use wechat_ext_compat::contact_ops::LoginCompletionStage;
    use wechat_protocol::{
        transport::{
            AsyncByteStream, HttpRequest, HttpResponse, HttpTransport, StreamTransport,
            SystemClock, TransportFuture,
        },
        AuthSnapshot,
    };

    #[test]
    fn interrupted_exchange_remains_a_transport_unavailable_error() {
        assert_eq!(
            classify_login_poll(TransportError::Timeout.into()),
            SessionError::TransportUnavailable
        );
        assert_eq!(
            classify_login_poll(
                ServiceRejected::new(wechat_protocol::Service::Heartbeat, -13).into()
            ),
            SessionError::ServiceRequiresApproval
        );
        // Login polling has a narrower retry contract than general transport.
        for message in ["Invalid shortlink sequence", "Empty transport stream read"] {
            let error = anyhow::anyhow!(message);
            assert!(!wechat_protocol::is_retryable_login_poll_error(&error));
            assert_eq!(classify_login_poll(error), SessionError::LoginPollFailed);
            assert_eq!(classify(anyhow::anyhow!(message)), SessionError::TransportUnavailable);
        }
        assert_eq!(
            classify(TransportError::Interrupted.into()),
            SessionError::TransportUnavailable
        );
        assert_eq!(
            classify(anyhow::Error::new(TransportError::Timeout).context("wrapped timeout")),
            SessionError::TransportUnavailable
        );
        for transient in [
            "MMTLS deadline exceeded",
            "MMTLS connection closed",
            "Server returned MMTLS alert",
            "Empty transport stream read",
            "Native shortlink HTTP status 502",
            "Native shortlink HTTP status 503",
        ] {
            assert_eq!(
                classify(anyhow::anyhow!(transient)),
                SessionError::TransportUnavailable,
                "{transient}"
            );
        }
        assert_eq!(
            classify(ServiceRejected::new(wechat_protocol::Service::Heartbeat, -1).into()),
            SessionError::Rejected
        );
        assert_eq!(
            classify(ServiceRejected::new(wechat_protocol::Service::Heartbeat, -13).into()),
            SessionError::ServiceRequiresApproval
        );
    }

    #[test]
    fn restore_prepares_call_policy_before_publishing_phone_session() {
        use std::cell::RefCell;

        let run = |probe, missing, first, renewal, recheck| {
            let events = RefCell::new(Vec::new());
            let step = std::cell::Cell::new(ConnectionStep::RestoreHeartbeat);
            let outcome = runtime().block_on(prepare_restored_connection(
                probe,
                missing,
                &step,
                async |cursor| {
                    assert_eq!(cursor, [4, 2]);
                    let mut events = events.borrow_mut();
                    let reply = if events.is_empty() { first } else { recheck };
                    events.push("heartbeat");
                    reply
                },
                async || {
                    events.borrow_mut().push("renew");
                    renewal
                },
            ));
            (outcome, events.into_inner())
        };
        use ConnectionStep::{RestoreHeartbeat, RestoreRenew};
        use SessionError::{
            AccountMismatch, ServiceRequiresApproval, Terminal, TransportUnavailable,
        };

        let probe = &[4, 2][..];
        assert_eq!(
            run(probe, true, Ok(()), Ok(()), Err(Terminal)),
            (Ok(()), vec!["heartbeat", "renew"])
        );
        assert_eq!(
            run(probe, false, Ok(()), Err(Terminal), Err(Terminal)),
            (Ok(()), vec!["heartbeat"])
        );
        assert_eq!(
            run(probe, true, Ok(()), Err(TransportUnavailable), Ok(())),
            (Ok(()), vec!["heartbeat", "renew", "heartbeat"])
        );
        assert_eq!(
            run(
                probe,
                true,
                Ok(()),
                Err(TransportUnavailable),
                Err(ServiceRequiresApproval)
            ),
            (
                Err((ServiceRequiresApproval, RestoreRenew)),
                vec!["heartbeat", "renew", "heartbeat"]
            )
        );
        for error in [Terminal, AccountMismatch] {
            assert_eq!(
                run(probe, true, Ok(()), Err(error), Ok(())),
                (Err((error, RestoreRenew)), vec!["heartbeat", "renew"])
            );
        }
        assert_eq!(
            run(probe, true, Err(TransportUnavailable), Ok(()), Ok(())),
            (
                Err((TransportUnavailable, RestoreHeartbeat)),
                vec!["heartbeat"]
            )
        );
        assert_eq!(
            run(
                probe,
                false,
                Err(ServiceRequiresApproval),
                Ok(()),
                Err(Terminal)
            ),
            (Ok(()), vec!["heartbeat", "renew"])
        );
        assert_eq!(
            run(probe, false, Err(Terminal), Ok(()), Err(Terminal)),
            (Err((Terminal, RestoreHeartbeat)), vec!["heartbeat"])
        );
        for missing in [false, true] {
            assert_eq!(
                run(probe, missing, Err(SessionError::Rejected), Ok(()), Err(Terminal)),
                (Err((SessionError::Rejected, RestoreHeartbeat)), vec!["heartbeat"])
            );
        }
    }

    /// A closed test boundary, not a socket: count any request the real crate
    /// attempts and fail it without sending bytes.
    #[derive(Default)]
    struct ClosedTransport(AtomicUsize);

    impl StreamTransport for ClosedTransport {
        fn connect<'a>(
            &'a self,
            _: &'a str,
            _: u16,
            _: Duration,
        ) -> TransportFuture<'a, anyhow::Result<Box<dyn AsyncByteStream>>> {
            self.0.fetch_add(1, Ordering::Relaxed);
            Box::pin(async { Err(TransportError::Disconnected.into()) })
        }
    }

    impl HttpTransport for ClosedTransport {
        fn send<'a>(&'a self, _: HttpRequest) -> TransportFuture<'a, anyhow::Result<HttpResponse>> {
            self.0.fetch_add(1, Ordering::Relaxed);
            Box::pin(async { Err(TransportError::Disconnected.into()) })
        }
    }

    fn transport(closed: Arc<ClosedTransport>) -> ProtocolTransport {
        ProtocolTransport::new(closed.clone(), closed, Arc::new(SystemClock::new()))
    }

    fn device() -> DeviceProfile {
        DeviceProfile::generate("synthetic-device".into()).unwrap()
    }

    fn runtime() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap()
    }

    fn fixture_state() -> AccountState {
        let options = NativeOptions::default();
        AccountState {
            schema: 1,
            device: device(),
            uin: 1,
            own_username: "fixture_account".into(),
            cookie: vec![],
            session_key: vec![0; 16],
            request_key: vec![],
            response_key: vec![],
            auto_auth_key: vec![],
            key_info: vec![],
            database_password: vec![],
            auth_snapshot: AuthSnapshot::default(),
            long_host: options.long_host,
            short_host: options.short_host,
        }
    }

    #[test]
    fn ext_common_info_group_xml_and_protobuf_fields_56_and_58_encode_cleanly() {
        let xml = crate::message_projection::format_ext_common_info_group_xml("grp-abc", 5)
            .expect("valid group xml");
        assert_eq!(
            xml,
            "<extcommoninfo><groupinfo><type>1</type><id>grp-abc</id><count>5</count></groupinfo></extcommoninfo>"
        );
        assert!(crate::message_projection::format_ext_common_info_group_xml("", 5).is_err());
        assert!(crate::message_projection::format_ext_common_info_group_xml("grp<1>", 5).is_err());
        assert!(crate::message_projection::format_ext_common_info_group_xml("grp-abc", 1).is_err());

        let state = fixture_state();
        let key = vec![0x11_u8; 16];
        let md5 = "0123456789abcdef0123456789abcdef".to_owned();
        let make_media = |quality, file_id: &str, bytes: u32, w: Option<u32>, h: Option<u32>| {
            wechat_protocol::media::UploadedMedia {
                descriptor: wechat_protocol::media::MediaDescriptor {
                    file_id: file_id.to_owned(),
                    aes_key: key.clone(),
                    quality,
                    expected_bytes: Some(u64::from(bytes)),
                    expected_md5: Some(md5.clone()),
                    strict_size: true,
                    expires_at: None,
                },
                md5: md5.clone(),
                sha256: "a".repeat(64),
                file_name: String::new(),
                plaintext_bytes: bytes,
                width: w,
                height: h,
            }
        };
        let img = wechat_protocol::media::UploadedImage {
            standard: make_media(
                wechat_protocol::media::MediaQuality::Standard,
                "std-id",
                1200,
                None,
                None,
            ),
            thumbnail: make_media(
                wechat_protocol::media::MediaQuality::Thumbnail,
                "thumb-id",
                300,
                Some(120),
                Some(120),
            ),
            original: None,
        };
        let img_req =
            encode_image_send_with_group(&state, "peer", "cid-1", &img, Some(&xml)).unwrap();
        let img_fields = wechat_protocol::protobuf::decode(&img_req).unwrap();
        assert!(img_fields.iter().any(|f| {
            f.number == 56
                && matches!(&f.value, wechat_protocol::protobuf::Value::Bytes(b) if b == xml.as_bytes())
        }));

        let vid = wechat_protocol::media::UploadedVideo {
            video: make_media(
                wechat_protocol::media::MediaQuality::Video,
                "vid-id",
                4096,
                None,
                None,
            ),
            thumbnail: make_media(
                wechat_protocol::media::MediaQuality::Thumbnail,
                "vthumb-id",
                300,
                Some(120),
                Some(120),
            ),
            original: None,
        };
        let vid_req =
            encode_video_send_with_group(&state, "peer", "cid-2", &vid, 5, Some(&xml)).unwrap();
        let vid_fields = wechat_protocol::protobuf::decode(&vid_req).unwrap();
        assert!(vid_fields.iter().any(|f| {
            f.number == 58
                && matches!(&f.value, wechat_protocol::protobuf::Value::Bytes(b) if b == xml.as_bytes())
        }));
    }

    #[test]
    fn concrete_tcp_requires_both_bootstrap_destinations_before_pairing() {
        let options = NativeOptions::default();
        let short = options.short_host.clone();
        let long = options.long_host.clone();
        // Documentation-only addresses; construction makes no connections.
        let rules = ApprovedTcp::new([(short.clone(), "192.0.2.1:80".parse().unwrap())]).unwrap();
        assert!(matches!(
            NativeConnector::with_approved_tcp(options.clone(), rules, device(), "fixture".into()),
            Err(SessionError::InvalidConfiguration)
        ));
        let rules = ApprovedTcp::new([
            (short, "192.0.2.1:80".parse().unwrap()),
            (long, "192.0.2.2:80".parse().unwrap()),
        ])
        .unwrap();
        assert!(
            NativeConnector::with_approved_tcp(options, rules, device(), "fixture".into()).is_ok()
        );
    }

    #[test]
    fn pairing_renewal_only_for_unscanned_expiry_with_remaining_budget() {
        use LoginStatus::*;
        assert!(PairingRenewal::new(4).is_none());
        assert!(!PairingRenewal::default().observe(Ok(Expired)));
        let mut opted_in = PairingRenewal::new(3).unwrap();
        assert!(!opted_in.observe(Ok(Pending)));
        for remaining in [2, 1, 0] {
            assert!(opted_in.observe(Ok(Expired)));
            assert_eq!(opted_in.remaining, remaining);
        }
        assert!(!opted_in.observe(Ok(Expired)));

        for terminal in [Scanned, Approved, Cancelled, Rejected] {
            let mut budget = PairingRenewal::new(2).unwrap();
            assert!(!budget.observe(Ok(terminal)));
            assert!(!budget.observe(Ok(Pending)));
            assert!(!budget.observe(Ok(Expired)));
        }
        let mut disconnected = PairingRenewal::new(1).unwrap();
        assert!(!disconnected.observe(Err(SessionError::TransportUnavailable)));
        assert_eq!(disconnected.remaining, 1);
        assert!(disconnected.observe(Ok(Expired)));
        let mut recovered = PairingRenewal::new(1).unwrap();
        assert!(!recovered.observe(Err(SessionError::TransportUnavailable)));
        assert!(!recovered.observe(Ok(Pending)));
        assert!(recovered.observe(Ok(Expired)));
    }

    #[test]
    fn pairing_qr_context_is_scoped_to_the_same_account_and_device() {
        let mut saved = crate::session_vault::tests::accepted();
        let closed = Arc::new(ClosedTransport::default());
        let connector = NativeConnector::new(
            NativeOptions::default(),
            transport(closed.clone()),
            saved.device.clone(),
            saved.own_username.clone(),
        )
        .unwrap();
        let rt = runtime();
        assert!(rt.block_on(connector.qr_context(None)).unwrap().1.is_empty());
        assert!(!saved.key_info.is_empty());
        let (_, key) = rt.block_on(connector.qr_context(Some(&saved))).unwrap();
        assert!(key == saved.key_info.as_slice());
        let mut foreign = saved.clone();
        foreign.own_username = "different_fixture".into();
        assert!(matches!(
            rt.block_on(connector.qr_context(Some(&foreign))),
            Err(SessionError::AccountMismatch)
        ));
        saved.device.device_id[0] ^= 1;
        assert!(matches!(
            rt.block_on(connector.request_pairing_diagnosed("fixture", Some(saved))),
            Err((SessionError::AccountMismatch, _))
        ));
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
    }

    #[test]
    fn pairing_region_requires_both_approved_hosts_and_a_matching_saved_device() {
        let mut state = fixture_state();
        state.long_host = "sglong.wechat.com".into();
        state.short_host = "sgshort.wechat.com".into();
        state.key_info = vec![7, 8];
        let base = NativeOptions::default();
        let connector = |include_short: bool| {
            let mut pins = vec![
                (base.long_host.clone(), "192.0.2.1:80".parse().unwrap()),
                (base.short_host.clone(), "192.0.2.2:80".parse().unwrap()),
                (state.long_host.clone(), "192.0.2.3:80".parse().unwrap()),
            ];
            if include_short {
                pins.push((state.short_host.clone(), "192.0.2.4:80".parse().unwrap()));
            }
            NativeConnector::with_approved_tcp(
                base.clone(),
                ApprovedTcp::new(pins).unwrap(),
                state.device.clone(),
                state.own_username.clone(),
            )
            .unwrap()
        };
        runtime().block_on(async {
            let mut fallback = connector(true);
            fallback.retain_qr_route(&state).unwrap();
            let (fresh_route, no_keys) = fallback.qr_context(None).await.unwrap();
            assert!(no_keys.is_empty());
            assert_eq!(fallback.fallback_uin, Some(state.uin));
            assert_eq!(fresh_route.long_host, state.long_host);
            assert_eq!(fresh_route.short_host, state.short_host);
            let full = connector(true);
            let (options, key) = full.qr_context(Some(&state)).await.unwrap();
            assert_eq!(options.long_host, state.long_host);
            assert_eq!(options.short_host, state.short_host);
            assert!(key == state.key_info);
            let (fresh, key) = full.qr_context(None).await.unwrap();
            assert!(key.is_empty());
            assert_eq!(fresh.long_host, base.long_host);
            assert_eq!(fresh.short_host, base.short_host);
            let (partial, _) = connector(false).qr_context(Some(&state)).await.unwrap();
            assert_eq!(partial.long_host, base.long_host);
            assert_eq!(partial.short_host, base.short_host);
            let mut other = state.clone();
            other.device.device_id[0] ^= 1;
            assert!(matches!(
                full.qr_context(Some(&other)).await,
                Err(SessionError::AccountMismatch)
            ));
        });
    }

    #[test]
    fn renewal_verification_ignores_cookies_and_rejects_foreign_accounts() {
        let original = fixture_state();
        let mut state = original.clone();
        state.cookie = vec![42; 15];
        assert_eq!(verify_renewal(&original, &state), Err(SessionError::ServiceRequiresApproval));
        state.session_key[0] ^= 1;
        assert_eq!(verify_renewal(&original, &state), Ok(()));
        state.uin += 1;
        assert_eq!(verify_renewal(&original, &state), Err(SessionError::AccountMismatch));
    }

    #[test]
    fn pairing_login_budget_survives_retries_and_fallbacks_without_reopening() {
        let saved = crate::session_vault::tests::accepted();
        let closed = Arc::new(ClosedTransport::default());
        let make = || {
            NativeConnector::new(
                NativeOptions::default(),
                transport(closed.clone()),
                saved.device.clone(),
                saved.own_username.clone(),
            )
            .unwrap()
        };
        for seconds in [9, 901] {
            assert_eq!(make().limit_login(seconds, None), Err(SessionError::InvalidConfiguration));
        }
        let mut extended = make();
        extended.limit_login(900, None).unwrap();
        assert!(extended.login_deadline().0 > PairingDeadline::start().0);
        let mut connector = make();
        connector.limit_login(300, Some(60_000)).unwrap();
        let initial = connector.login_deadline().0;
        for remaining in [None, Some(300_000), Some(u32::MAX)] {
            connector.limit_login(300, remaining).unwrap();
            assert_eq!(connector.login_deadline().0, initial);
        }
        connector.limit_login(300, Some(10_000)).unwrap();
        assert!(connector.login_deadline().0 < initial);
        assert_eq!(connector.limit_login(300, Some(0)), Err(SessionError::PairingExpired));
        assert_eq!(connector.limit_login(300, None), Err(SessionError::PairingExpired));
        let rt = runtime();
        assert!(matches!(
            rt.block_on(connector.request_saved_device(
                &saved,
                "fixture",
                Arc::new(AtomicBool::new(true))
            )),
            Err((SessionError::PairingExpired, _))
        ));
        assert!(matches!(
            rt.block_on(connector.request_pairing_diagnosed("fixture", Some(saved.clone()))),
            Err((SessionError::PairingExpired, _))
        ));
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        let mut fresh = make();
        fresh.limit_login(300, None).unwrap();
        assert!(fresh.login_deadline().0 > initial);
    }

    #[test]
    fn pairing_deadline_blocks_expired_work_and_discards_late_success() {
        use std::time::{Duration, Instant};
        runtime().block_on(async {
            let past = PairingDeadline(Instant::now());
            let result = past.run(async { panic!("expired work started") }).await;
            assert!(matches!(result, Err(SessionError::PairingExpired)));
            let end = Instant::now() + Duration::from_millis(10);
            let late = PairingDeadline(end)
                .run(async {
                    // Simulate a non-yielding last poll returning after expiry.
                    std::thread::sleep(end.saturating_duration_since(Instant::now()));
                    LoginStatus::Approved
                })
                .await;
            assert!(matches!(late, Err(SessionError::PairingExpired)));
            let soon = PairingDeadline(Instant::now() + Duration::from_millis(10));
            assert!(matches!(
                soon.run(std::future::pending::<()>()).await,
                Err(SessionError::PairingExpired)
            ));
        });
    }

    #[test]
    fn actual_native_qr_entry_uses_injected_transport_without_retrying() {
        let closed = Arc::new(ClosedTransport::default());
        let result = NativeConnector::new(
            NativeOptions::default(),
            transport(closed.clone()),
            device(),
            "fixture_account".into(),
        )
        .unwrap();
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert!(matches!(
            runtime().block_on(result.request_pairing("Synthetic test")),
            Err(SessionError::TransportUnavailable)
        ));
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn own_account_nickname_requires_session_and_foreground_authority() {
        let closed = Arc::new(ClosedTransport::default());
        let session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let runtime = runtime();
        for (allowed, foreground) in [(false, true), (true, false)] {
            let outcome = runtime.block_on(session.own_account_nickname(
                Arc::new(AtomicBool::new(allowed)),
                Arc::new(AtomicBool::new(foreground)),
            ));
            assert!(matches!(outcome, Err(SessionError::Terminal)));
        }
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        let authorized = runtime.block_on(session.own_account_nickname(
            Arc::new(AtomicBool::new(true)),
            Arc::new(AtomicBool::new(true)),
        ));
        assert!(matches!(
            authorized,
            Err(SessionError::TransportUnavailable)
        ));
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn disk_file_send_rejects_scope_or_wrong_source_before_network() {
        use crate::{
            attachment_sink::tests::Temporary,
            file_send::{Input, Transfer},
        };
        use sha2::{Digest, Sha256};
        use std::sync::atomic::AtomicU64;
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let length = crate::attachments::MAX_BYTES as u64 + 1;
        let account = Arc::new(AtomicBool::new(true));
        let operation = "66f79abd-d470-429b-853c-fa9e752971bd";
        let rt = runtime();
        let mut sha = Sha256::new();
        for _ in 0..16 {
            sha.update([0; 1024 * 1024]);
        }
        sha.update([0]);
        let valid = format!("{:x}", sha.finalize());
        for (confirmed, sha, allowed, prepares) in [
            ("wrong", valid.as_str(), true, false),
            ("peer", "different", true, false),
            (
                "peer",
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                true,
                false,
            ),
            ("peer", valid.as_str(), false, false),
            ("peer", valid.as_str(), true, true),
        ] {
            let (_staged, source) = Temporary::new();
            source.set_len(length).unwrap();
            let (journal_path, journal) = Temporary::new();
            let input = Input {
                name: "archive.zip",
                length,
                sha256: sha,
                source,
                journal,
            };
            let transfer = Transfer {
                allowed: Arc::new(AtomicBool::new(allowed)),
                packed_progress: Arc::new(AtomicU64::new(0)),
            };
            let intent = PersistedText {
                operation_id: operation,
                account: "fixture_account",
                recipient: "peer",
                confirmed_recipient: confirmed,
                content: "文件",
                client_id: crate::text_send::client_id(operation.as_bytes()),
                created_at: 100,
                mentions: &[],
            };
            assert!(matches!(
                rt.block_on(session.submit_disk_file_once(
                    intent,
                    input,
                    account.clone(),
                    transfer
                )),
                TextOutcome::NotSubmitted
            ));
            assert_eq!(journal_path.size() > 0, prepares);
        }
        assert_eq!(closed.0.load(Ordering::Relaxed), 1); // Only bootstrap, never reservations or sends.
    }

    #[test]
    fn large_attachment_scope_and_cancel_are_checked_before_any_network() {
        use crate::attachment_sink::tests::Temporary;
        let closed = Arc::new(ClosedTransport::default());
        let session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let cancellable = Arc::new(AtomicBool::new(true));
        let account = Arc::new(AtomicBool::new(true));
        let text = "<msg><appmsg><title>archive.zip</title><type>6</type><md5>0123456789abcdef0123456789abcdef</md5><appattach><totallen>30000000</totallen><cdnattachurl>fixture_cdn</cdnattachurl><aeskey>000102030405060708090a0b0c0d0e0f</aeskey></appattach></appmsg></msg>";
        let packet = crate::fixture_message_kind("peer", "fixture_account", text, 38, 100, 49);
        let rt = runtime();
        for (peer, allowed) in [
            ("wrong", cancellable.clone()),
            ("peer", Arc::new(AtomicBool::new(false))),
        ] {
            let (tmp, output) = Temporary::new();
            assert!(rt
                .block_on(session.download_file_into(
                    peer,
                    "38",
                    &packet,
                    output,
                    account.clone(),
                    allowed
                ))
                .is_err());
            assert_eq!(tmp.size(), 0);
        }
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        let (tmp, output) = Temporary::new();
        assert!(rt
            .block_on(session.download_file_into(
                "peer",
                "38",
                &packet,
                output,
                account,
                cancellable
            ))
            .is_err());
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        assert_eq!(tmp.size(), 0);
    }

    #[test]
    fn enterprise_attachment_reads_one_https_range_and_discards_rejected_output() {
        use crate::attachment_sink::tests::Temporary;
        use std::io::Read;
        use wechat_protocol::transport::HttpMethod;

        struct TpFixture {
            calls: AtomicUsize,
            cancel_after_request: Option<Arc<AtomicBool>>,
        }

        impl HttpTransport for TpFixture {
            fn send<'a>(
                &'a self,
                request: HttpRequest,
            ) -> TransportFuture<'a, anyhow::Result<HttpResponse>> {
                self.calls.fetch_add(1, Ordering::Relaxed);
                assert_eq!(
                    request.url.as_str(),
                    "https://wwfile.work.weixin.qq.com/file"
                );
                assert!(matches!(request.method, HttpMethod::Get) && request.body.is_empty());
                assert!(request
                    .headers
                    .iter()
                    .any(|(name, value)| name == "authkey" && value == "fixture"));
                assert!(request
                    .headers
                    .iter()
                    .any(|(name, value)| name == "Range" && value == "bytes=0-524287"));
                if let Some(flag) = &self.cancel_after_request {
                    flag.store(false, Ordering::Release);
                }
                Box::pin(async {
                    Ok(HttpResponse {
                        status: 206,
                        headers: vec![
                            ("Content-Range".into(), "bytes 0-15/16".into()),
                            ("Content-Length".into(), "16".into()),
                        ],
                        body: vec![
                            0xaf, 0x32, 0x2a, 0x79, 0xc5, 0x51, 0x95, 0xde, 0xb2, 0xb6, 0x3c, 0x09,
                            0xe9, 0x1e, 0x65, 0x45,
                        ],
                    })
                })
            }
        }

        let text = "<msg><appmsg><title>fixture.pdf</title><type>6</type><md5>098f6bcd4621d373cade4e832627b4f6</md5><appattach><totallen>4</totallen><tpurl>https://wwfile.work.weixin.qq.com/file</tpurl><tpauthkey>fixture</tpauthkey><aeskey>000102030405060708090a0b0c0d0e0f</aeskey></appattach></appmsg></msg>";
        let rt = runtime();
        for (peer, enabled, cancel, corrupt, expected_requests) in [
            ("elsewhere", true, false, false, 0),
            ("peer", false, false, false, 0),
            ("peer", true, false, false, 1),
            ("peer", true, true, false, 1),
            ("peer", true, false, true, 1),
        ] {
            let allowed = Arc::new(AtomicBool::new(enabled));
            let wire = Arc::new(TpFixture {
                calls: AtomicUsize::new(0),
                cancel_after_request: cancel.then(|| allowed.clone()),
            });
            let closed = Arc::new(ClosedTransport::default());
            let session = NativeSession::bind(
                fixture_state(),
                NativeOptions::default(),
                ProtocolTransport::new(closed.clone(), wire.clone(), Arc::new(SystemClock::new())),
                "fixture_account",
            )
            .unwrap();
            let changed = if corrupt {
                text.replace("098f", "0980")
            } else {
                text.to_owned()
            };
            let packet =
                crate::fixture_message_kind("peer", "fixture_account", &changed, 38, 100, 49);
            let (tmp, output) = Temporary::new();
            let result = rt.block_on(session.download_file_into(
                peer,
                "38",
                &packet,
                output,
                Arc::new(AtomicBool::new(true)),
                allowed,
            ));
            if expected_requests == 1 && !cancel && !corrupt {
                assert_eq!(result.unwrap().byte_length, 4);
                let mut bytes = Vec::new();
                tmp.open().read_to_end(&mut bytes).unwrap();
                assert_eq!(bytes, b"test");
            } else {
                assert!(result.is_err());
                assert_eq!(tmp.size(), 0);
            }
            assert_eq!(closed.0.load(Ordering::Relaxed), 0);
            assert_eq!(wire.calls.load(Ordering::Relaxed), expected_requests);
        }
    }

    #[test]
    fn prefetch_picture_caps_http_and_refuses_over_budget_plaintext() {
        use wechat_protocol::media::{MediaQuality, PreparedUpload};
        struct PhotoHttp {
            body: Vec<u8>,
            caps: std::sync::Mutex<Vec<usize>>,
        }
        impl HttpTransport for PhotoHttp {
            fn send(
                &self,
                request: HttpRequest,
            ) -> TransportFuture<'_, anyhow::Result<HttpResponse>> {
                assert_eq!(
                    request.url.as_str(),
                    "https://wwfile.work.weixin.qq.com/preview"
                );
                self.caps.lock().unwrap().push(request.max_response_bytes);
                Box::pin(async {
                    Ok(HttpResponse {
                        status: 200,
                        headers: vec![],
                        body: self.body.clone(),
                    })
                })
            }
        }
        let jpeg = pictures::fixture_preview().unwrap();
        let key: [u8; 16] = std::array::from_fn(|i| i as u8);
        let upload = PreparedUpload::with_material(
            &jpeg,
            MediaQuality::Original,
            "photo.jpg",
            "peer",
            &key,
            "000102030405060708090a0b0c0d0e0f",
        )
        .unwrap();
        let http = Arc::new(PhotoHttp {
            body: upload.encrypted.clone(),
            caps: Default::default(),
        });
        let closed = Arc::new(ClosedTransport::default());
        let session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            ProtocolTransport::new(closed.clone(), http.clone(), Arc::new(SystemClock::new())),
            "fixture_account",
        )
        .unwrap();
        let located = |size| {
            let xml = format!("<msg><img tpurl='https://wwfile.work.weixin.qq.com/preview' tpauthkey='fixture' tplength='{size}' aeskey='000102030405060708090a0b0c0d0e0f'/></msg>");
            crate::fixture_message_kind("peer", "fixture_account", &xml, 17, 100, 3)
        };
        let rt = runtime();
        let exact = jpeg.len() as u64;
        let active = Arc::new(AtomicBool::new(true));
        let normal = located(exact);
        let read = |packet: &[u8], reserved, permitted| {
            rt.block_on(session.image_preview(
                ("peer", "17", pictures::Variant::Standard, packet),
                active.clone(),
                Arc::new(AtomicBool::new(permitted)),
                Some(reserved),
            ))
        };
        assert!(matches!(
            read(&normal, exact, false),
            Err(SessionError::Terminal)
        ));
        assert!(matches!(
            read(&normal, exact - 1, true),
            Err(SessionError::InvalidPage)
        ));
        assert!(http.caps.lock().unwrap().is_empty());
        assert!(matches!(
            read(&normal, exact, true),
            Ok(pictures::Preview::Still { .. })
        ));
        let short = exact - 128;
        assert!(matches!(
            read(&located(short), short, true),
            Err(SessionError::MediaUnavailable)
        ));
        assert_eq!(
            &*http.caps.lock().unwrap(),
            &[exact as usize + 16 * 1024, short as usize + 16 * 1024]
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
    }

    #[test]
    fn streamed_enterprise_original_picture_preserves_announced_and_unannounced_bytes() {
        use crate::attachment_sink::tests::Temporary;
        use std::io::Read;

        use wechat_protocol::{
            media::{MediaQuality, PreparedUpload},
            transport::HttpMethod,
        };
        struct PictureFixture {
            calls: AtomicUsize,
            encrypted: Vec<u8>,
            cancel: Option<Arc<AtomicBool>>,
        }
        impl HttpTransport for PictureFixture {
            fn send(
                &self,
                request: HttpRequest,
            ) -> TransportFuture<'_, anyhow::Result<HttpResponse>> {
                self.calls.fetch_add(1, Ordering::Relaxed);
                assert_eq!(
                    request.url.as_str(),
                    "https://wwfile.work.weixin.qq.com/photo"
                );
                assert!(matches!(request.method, HttpMethod::Get) && request.body.is_empty());
                if let Some(cancel) = self.cancel.as_ref() {
                    cancel.store(false, Ordering::Release);
                }
                Box::pin(async {
                    Ok(HttpResponse {
                        status: 206,
                        headers: vec![(
                            "Content-Range".into(),
                            format!(
                                "bytes 0-{}/{}",
                                self.encrypted.len() - 1,
                                self.encrypted.len()
                            ),
                        )],
                        body: self.encrypted.clone(),
                    })
                })
            }
        }
        let key: [u8; 16] = std::array::from_fn(|i| i as u8);
        let mut jpeg = pictures::fixture_preview().unwrap();
        jpeg.splice(2..2, [0xff, 0xfe, 0, 7, b'p', b'h', b'o', b't', b'o']);
        let short = &jpeg[..jpeg.len() - 2];
        let rt = runtime();
        for (bytes, size, hash_ok, peer, enabled, cancel, success, calls) in [
            (
                jpeg.as_slice(),
                Some(jpeg.len()),
                Some(true),
                "peer",
                true,
                false,
                true,
                1,
            ),
            (
                jpeg.as_slice(),
                None,
                Some(true),
                "peer",
                true,
                false,
                true,
                1,
            ),
            (jpeg.as_slice(), None, None, "peer", true, false, true, 1),
            (
                jpeg.as_slice(),
                None,
                Some(false),
                "peer",
                true,
                false,
                false,
                1,
            ),
            (
                jpeg.as_slice(),
                Some(jpeg.len() + 1),
                Some(true),
                "peer",
                true,
                false,
                false,
                1,
            ),
            (short, None, Some(true), "peer", true, false, false, 1),
            (
                jpeg.as_slice(),
                None,
                Some(true),
                "peer",
                true,
                true,
                false,
                1,
            ),
            (
                jpeg.as_slice(),
                None,
                Some(true),
                "elsewhere",
                true,
                false,
                false,
                0,
            ),
            (
                jpeg.as_slice(),
                None,
                Some(true),
                "peer",
                false,
                false,
                false,
                0,
            ),
        ] {
            let upload = PreparedUpload::with_material(
                bytes,
                MediaQuality::Original,
                "photo.jpg",
                "peer",
                &key,
                "000102030405060708090a0b0c0d0e0f",
            )
            .unwrap();
            let allowed = Arc::new(AtomicBool::new(enabled));
            let fixture = Arc::new(PictureFixture {
                calls: AtomicUsize::new(0),
                encrypted: upload.encrypted.clone(),
                cancel: cancel.then(|| allowed.clone()),
            });
            let closed = Arc::new(ClosedTransport::default());
            let session = NativeSession::bind(
                fixture_state(),
                NativeOptions::default(),
                ProtocolTransport::new(
                    closed.clone(),
                    fixture.clone(),
                    Arc::new(SystemClock::new()),
                ),
                "fixture_account",
            )
            .unwrap();
            let md5 = match hash_ok {
                Some(true) => format!("md5='{}'", upload.md5.to_ascii_uppercase()),
                Some(false) => format!("md5='{}'", "f".repeat(32)),
                None => String::new(),
            };
            let length = size.map_or_else(String::new, |size| format!("tphdlength='{size}'"));
            let xml = format!(
                "<msg><img tphdurl='https://wwfile.work.weixin.qq.com/photo' tpauthkey='fixture' {length} aeskey='000102030405060708090a0b0c0d0e0f' {md5}/></msg>"
            );
            let packet = crate::fixture_message_kind("peer", "fixture_account", &xml, 38, 100, 3);
            let (temp, file) = Temporary::new();
            let result = rt.block_on(session.download_original_picture_into(
                (peer, "38", &packet),
                file,
                Arc::new(AtomicBool::new(true)),
                allowed,
            ));
            if success {
                let (receipt, format) = result.unwrap();
                assert_eq!(format, "jpg");
                assert_eq!(receipt.sha256, upload.sha256);
                assert_eq!(receipt.advertised_size_matches, size.map(|_| true));
                let mut actual = Vec::new();
                temp.open().read_to_end(&mut actual).unwrap();
                assert_eq!(actual, bytes);
            } else {
                assert!(result.is_err());
                assert_eq!(temp.size(), 0);
            }
            assert_eq!(closed.0.load(Ordering::Relaxed), 0);
            assert_eq!(fixture.calls.load(Ordering::Relaxed), calls);
            if success && size.is_some() {
                for (route, expected) in [("tpurl", true), ("tpthumburl", false)] {
                    let xml = xml
                        .replace("tphdurl", route)
                        .replace("tphdlength", "tplength");
                    let packet =
                        crate::fixture_message_kind("peer", "fixture_account", &xml, 39, 100, 3);
                    let (target, file) = Temporary::new();
                    let fetched = rt.block_on(session.download_forward_standard_into(
                        ("peer", "39", &packet),
                        file,
                        Arc::new(AtomicBool::new(true)),
                        Arc::new(AtomicBool::new(true)),
                    ));
                    if expected {
                        let (receipt, format) = fetched.unwrap();
                        assert_eq!(
                            (format, receipt.requested_quality),
                            ("jpg", MediaQuality::Standard)
                        );
                        assert_eq!(receipt.sha256, upload.sha256);
                        let mut actual = Vec::new();
                        target.open().read_to_end(&mut actual).unwrap();
                        assert_eq!(actual, bytes);
                    } else {
                        assert!(fetched.is_err());
                        assert_eq!(target.size(), 0)
                    }
                }
            }
        }
    }

    #[test]
    fn streamed_video_formats_are_checked_before_publishing_and_bad_bytes_are_discarded() {
        use crate::attachment_sink::tests::Temporary;
        use crate::videos::CopyKind;
        use wechat_protocol::transport::HttpMethod;

        struct VideoFixture {
            calls: AtomicUsize,
            contents: &'static [u8],
        }
        impl HttpTransport for VideoFixture {
            fn send(
                &self,
                request: HttpRequest,
            ) -> TransportFuture<'_, anyhow::Result<HttpResponse>> {
                self.calls.fetch_add(1, Ordering::Relaxed);
                assert_eq!(
                    request.url.as_str(),
                    "https://wwfile.work.weixin.qq.com/video"
                );
                assert!(matches!(request.method, HttpMethod::Get) && request.body.is_empty());
                Box::pin(async {
                    Ok(HttpResponse {
                        status: 206,
                        headers: vec![(
                            "Content-Range".into(),
                            format!(
                                "bytes 0-{}/{}",
                                self.contents.len() - 1,
                                self.contents.len()
                            ),
                        )],
                        body: self.contents.to_vec(),
                    })
                })
            }
        }
        // Synthetic AES-ECB/PKCS#7 fixtures. The MP4 and MOV variants here
        // contain only enough boxes for the container reader, not playable streams.
        let mp4 = &[
            0xec, 0xd0, 0x75, 0x7d, 0x6e, 0xf9, 0xff, 0xbb, 0x6b, 0x3b, 0x0e, 0xe3, 0xc3, 0x56,
            0x7a, 0x58, 0xb3, 0x60, 0xf7, 0x28, 0x24, 0xc3, 0x61, 0x81, 0x23, 0x3c, 0x82, 0xeb,
            0x6f, 0xbe, 0x61, 0x9f, 0x9e, 0xbc, 0xaa, 0x79, 0xb7, 0x37, 0xd4, 0x36, 0xb2, 0xea,
            0xa3, 0xcb, 0x83, 0xea, 0x12, 0x7e,
        ];
        let mov = &[
            0xb3, 0x60, 0xf7, 0x28, 0x24, 0xc3, 0x61, 0x81, 0x23, 0x3c, 0x82, 0xeb, 0x6f, 0xbe,
            0x61, 0x9f, 0x9e, 0xbc, 0xaa, 0x79, 0xb7, 0x37, 0xd4, 0x36, 0xb2, 0xea, 0xa3, 0xcb,
            0x83, 0xea, 0x12, 0x7e,
        ];
        let bad = &[
            0xc6, 0xa1, 0x3b, 0x37, 0x87, 0x8f, 0x5b, 0x82, 0x6f, 0x4f, 0x81, 0x62, 0xa1, 0xc8,
            0xd8, 0x79, 0xc6, 0xa1, 0x3b, 0x37, 0x87, 0x8f, 0x5b, 0x82, 0x6f, 0x4f, 0x81, 0x62,
            0xa1, 0xc8, 0xd8, 0x79, 0x45, 0xe5, 0x94, 0x0c, 0x88, 0x9e, 0x4d, 0xaa, 0x5e, 0x96,
            0xcf, 0xc7, 0x75, 0x70, 0x9e, 0xec,
        ];
        let rt = runtime();
        for (contents, size, peer, allowed, kind) in [
            (mp4.as_slice(), 34, "peer", true, Some("mp4")),
            (mov.as_slice(), 18, "peer", true, Some("mov")),
            (bad.as_slice(), 34, "peer", true, None),
            (mp4.as_slice(), 34, "wrong", true, None),
            (mp4.as_slice(), 34, "peer", false, None),
        ] {
            let text = format!("<msg><videomsg length='{size}' tpvideourl='https://wwfile.work.weixin.qq.com/video' tpauthkey='fixture' aeskey='000102030405060708090a0b0c0d0e0f'/></msg>");
            let packet = crate::fixture_message_kind("peer", "fixture_account", &text, 38, 100, 43);
            let wire = Arc::new(VideoFixture {
                calls: AtomicUsize::new(0),
                contents,
            });
            let closed = Arc::new(ClosedTransport::default());
            let session = NativeSession::bind(
                fixture_state(),
                NativeOptions::default(),
                ProtocolTransport::new(closed.clone(), wire.clone(), Arc::new(SystemClock::new())),
                "fixture_account",
            )
            .unwrap();
            let (tmp, output) = Temporary::new();
            let result = rt.block_on(session.download_video_into(
                (peer, "38", CopyKind::Standard, &packet),
                Some(512 * 1024 * 1024),
                output,
                Arc::new(AtomicBool::new(true)),
                Arc::new(AtomicBool::new(allowed)),
            ));
            if let Some(kind) = kind {
                let (receipt, got) = result.unwrap();
                assert_eq!(kind, got);
                assert_eq!(receipt.byte_length, size);
                assert_eq!(tmp.size(), size);
            } else {
                assert!(result.is_err());
                assert_eq!(tmp.size(), 0);
            }
            assert_eq!(closed.0.load(Ordering::Relaxed), 0);
            assert_eq!(
                wire.calls.load(Ordering::Relaxed),
                usize::from(peer == "peer" && allowed)
            );
        }
    }

    #[test]
    fn channels_playback_does_not_start_for_a_foreign_or_cancelled_message() {
        let closed = Arc::new(ClosedTransport::default());
        let session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let packet = crate::fixture_message_kind(
            "peer",
            "fixture_account",
            crate::channels_playback::tests::CARD,
            81,
            100,
            49,
        );
        let rt = runtime();
        let progress = Arc::new(AtomicU64::new(0));
        for (peer, session_allowed, transfer_allowed) in [
            ("bad", true, true),
            ("peer", false, true),
            ("peer", true, false),
        ] {
            assert!(rt
                .block_on(session.download_channels(
                    peer,
                    "81",
                    &packet,
                    Arc::new(AtomicBool::new(session_allowed)),
                    Arc::new(AtomicBool::new(transfer_allowed)),
                    progress.clone(),
                ))
                .is_err());
        }
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert!(rt
            .block_on(session.download_channels(
                "peer",
                "81",
                &packet,
                Arc::new(AtomicBool::new(true)),
                Arc::new(AtomicBool::new(true)),
                progress.clone(),
            ))
            .is_err());
        assert_eq!(closed.0.load(Ordering::Relaxed), 1); // Failure before ticket or CDN.
        assert_eq!(progress.load(Ordering::Acquire), 0);
    }

    #[test]
    fn thread_preferences_never_write_for_another_thread_or_without_a_fresh_read() {
        use crate::thread_preferences::Intent;
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let intent = |account, thread, unfolded| {
            serde_json::from_value::<Intent>(serde_json::json!({
            "account":account,"thread":thread,"operation":"550e8400-e29b-41d4-a716-446655440101",
            "expected_version":"a".repeat(64),"kind":"pin","value":true,"require_unfold":unfolded
        })).unwrap()
        };
        for request in [
            intent("foreign", "peer", false),
            intent("fixture_account", "filehelper", false),
            intent("fixture_account", "peer", true),
            intent("fixture_account", "peer", false),
        ] {
            assert_eq!(
                rt.block_on(session.edit_thread_preference(request, allowed.clone()))["status"],
                "not_submitted"
            );
        }
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert!(rt
            .block_on(session.open_thread_preferences("peer", allowed.clone()))
            .is_err());
        assert_eq!(
            rt.block_on(
                session.edit_thread_preference(intent("fixture_account", "peer", false), allowed)
            )["status"],
            "not_submitted"
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1); // one read, no edits
    }

    #[test]
    fn group_management_rejects_unscoped_writes_without_contacting_transport() {
        use crate::group_management::Intent;
        use wechat_protocol::GroupMutation;
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let change = || Intent {
            account: "fixture_account".into(),
            operation: "550e8400-e29b-41d4-a716-446655440101".into(),
            expected_version: "a".repeat(64),
            change: GroupMutation::Rename {
                group_id: "room@chatroom".into(),
                name: "Group name".into(),
            },
        };
        for invalid in [
            Intent {
                account: "wrong".into(),
                ..change()
            },
            Intent {
                change: GroupMutation::Mute {
                    thread_id: "room@chatroom".into(),
                    muted: true,
                },
                ..change()
            },
            Intent {
                change: GroupMutation::Rename {
                    group_id: "other@also@chatroom".into(),
                    name: "Group name".into(),
                },
                ..change()
            },
            change(), // syntactically valid but no selected-room proof
        ] {
            assert_eq!(
                rt.block_on(session.edit_group(invalid, allowed.clone()))["status"],
                "not_submitted"
            );
        }
        assert!(rt
            .block_on(session.open_group_management(
                "room@chatroom",
                false,
                Arc::new(AtomicBool::new(false))
            ))
            .is_err());
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert!(rt
            .block_on(session.open_group_management("room@chatroom", false, allowed.clone()))
            .is_err());
        assert_eq!(
            rt.block_on(session.edit_group(change(), allowed))["status"],
            "not_submitted"
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1); // failed read, not a write
    }

    #[test]
    fn group_create_never_skips_authenticated_friend_preflight() {
        use crate::group_creation::{tests::intent, Intent};
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        for invalid in [
            Intent {
                account: "wrong".into(),
                ..intent()
            },
            Intent {
                members: vec!["alice".into(), "ALICE".into()],
                ..intent()
            },
            Intent {
                members: vec!["alice".into(), "filehelper".into()],
                ..intent()
            },
            Intent {
                members: vec!["alice".into(), "room@chatroom".into()],
                ..intent()
            },
        ] {
            assert_eq!(
                rt.block_on(session.create_chatroom(invalid, allowed.clone()))["status"],
                "not_submitted"
            );
        }
        assert_eq!(
            rt.block_on(session.create_chatroom(intent(), Arc::new(AtomicBool::new(false))))
                ["status"],
            "not_submitted"
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.create_chatroom(intent(), allowed.clone()))["status"],
            "not_submitted"
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1); // only the lookup reached the closed transport
        assert_eq!(
            rt.block_on(session.create_chatroom(intent(), allowed))["status"],
            "not_submitted"
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn contact_removal_never_submits_without_the_exact_fresh_friend() {
        use crate::contact_remark::fixture_record;
        use crate::contact_removal::{observe, Intent};
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let view = observe(&fixture_record("peer", "Old", 1, b""), "fixture_account").unwrap();
        let lease = session.client.account_lease().unwrap();
        let now = std::time::Instant::now();
        session
            .contact_removals
            .observe("peer", &view.version, &view.member, lease, now);
        let intent = || Intent {
            account: "fixture_account".into(),
            peer: "peer".into(),
            expected_version: view.version.clone(),
            operation: "550e8400-e29b-41d4-a716-446655440003".into(),
        };
        for invalid in [
            Intent {
                peer: "other".into(),
                ..intent()
            },
            Intent {
                account: "other".into(),
                ..intent()
            },
            Intent {
                expected_version: "foreign".into(),
                ..intent()
            },
        ] {
            assert_eq!(
                rt.block_on(session.submit_contact_removal(invalid, allowed.clone()))["status"],
                "not_submitted"
            );
        }
        assert_eq!(
            rt.block_on(session.submit_contact_removal(intent(), Arc::new(AtomicBool::new(false))))
                ["status"],
            "not_submitted"
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.submit_contact_removal(intent(), allowed.clone()))["status"],
            "not_submitted"
        );
        assert_eq!(
            rt.block_on(session.submit_contact_removal(intent(), allowed))["status"],
            "needs_review"
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1); // preread only
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn privacy_holds_unchanged_readback_and_never_writes_after_failed_preread() {
        use crate::contact_privacy::{observe, Intent};
        use crate::contact_remark::fixture_record;
        use wechat_protocol::ContactPrivacySettings;

        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let base = observe(&fixture_record("peer", "Old", 1, b""), "fixture_account").unwrap();
        let lease = session.client.account_lease().unwrap();
        let now = std::time::Instant::now();
        let desired = ContactPrivacySettings {
            chats_only: true,
            hide_my_posts: true,
            hide_their_posts: false,
        };
        let partial = ContactPrivacySettings {
            chats_only: true,
            ..ContactPrivacySettings::default()
        };
        session
            .contact_privacy
            .hold("peer".into(), desired, Some(partial));
        session
            .contact_privacy
            .observe("peer", &base.version, &base.settings, lease.clone(), now);
        assert!(session.contact_privacy.is_held("peer"));
        session
            .contact_privacy
            .observe("peer", &base.version, &partial, lease, now);
        assert!(!session.contact_privacy.is_held("peer"));
        let intent = || Intent {
            account: "fixture_account".into(),
            peer: "peer".into(),
            expected_version: base.version.clone(),
            desired,
            operation: "550e8400-e29b-41d4-a716-446655440003".into(),
        };
        let wrong = Intent {
            peer: "another".into(),
            ..intent()
        };
        assert_eq!(
            rt.block_on(session.submit_contact_privacy(wrong, allowed.clone()))["status"],
            "not_submitted"
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.submit_contact_privacy(intent(), allowed.clone()))["status"],
            "not_submitted"
        );
        assert_eq!(
            rt.block_on(session.submit_contact_privacy(intent(), allowed))["status"],
            "needs_review"
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn recall_window_enforces_2min_normal_3h_file_and_future_skew() {
        let now = 1_750_000_000u32;
        assert!(!recall_window_expired(now - 120, now, false));
        assert!(recall_window_expired(now - 121, now, false));
        assert!(!recall_window_expired(now - 10_800, now, true));
        assert!(recall_window_expired(now - 10_801, now, true));
        assert!(!recall_window_expired(now + 10, now, false));
        assert!(recall_window_expired(now + 11, now, false));
        assert!(!recall_window_expired(0, now, false));
    }

    #[test]
    fn clawbot_voice_upload_uses_media_quality_voice_filetype() {
        use wechat_protocol::media::{MediaQuality, PreparedUpload};
        assert!(wechat_protocol::clawbot::is_clawbot_chat("assistant@weclaw"));
        assert!(!wechat_protocol::clawbot::is_clawbot_chat("wxid_ordinary"));
        let sample_silk = b"#!SILK_V3\x00\x01\x02\x03";
        let prepared = PreparedUpload::prepare(
            sample_silk,
            MediaQuality::Voice,
            "voice.silk",
            "assistant@weclaw",
        )
        .expect("voice upload preparation succeeds");
        assert_eq!(prepared.kind, MediaQuality::Voice);
        assert_eq!(prepared.kind.filetype(), 15);
        assert_eq!(prepared.plaintext_bytes, sample_silk.len() as u32);
    }

    #[test]
    fn remark_mutation_never_passes_failed_scoped_preread() {
        use crate::contact_remark::{fixture_record, observe, Intent};

        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let view = observe(&fixture_record("peer", "Old", 1, b""), "fixture_account").unwrap();
        let intent = || Intent {
            account: "fixture_account".into(),
            peer: "peer".into(),
            expected_version: view.version.clone(),
            desired: "New".into(),
            operation: "550e8400-e29b-41d4-a716-446655440003".into(),
        };
        let lease = session.client.account_lease().unwrap();
        let now = std::time::Instant::now();
        session.contact_remarks.observe("peer", &view, lease, now);
        for invalid in [
            Intent {
                peer: "elsewhere".into(),
                ..intent()
            },
            Intent {
                account: "foreign".into(),
                ..intent()
            },
            Intent {
                expected_version: "old".into(),
                ..intent()
            },
            Intent {
                desired: " bad".into(),
                ..intent()
            },
        ] {
            let reply = rt.block_on(session.submit_remark(invalid, allowed.clone()));
            assert_eq!(reply["status"], "not_submitted");
        }
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        let disappeared = rt.block_on(session.submit_remark(intent(), allowed.clone()));
        assert_eq!(disappeared["status"], "not_submitted");
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        let duplicate = rt.block_on(session.submit_remark(intent(), allowed));
        assert_eq!(duplicate["status"], "needs_review");
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn incoming_friend_acceptance_is_lease_scoped_and_never_replays_uncertain_result() {
        use crate::friends::Outcome;
        use base64::{engine::general_purpose::STANDARD, Engine};

        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let now = session.transport.clock.unix_time_secs().unwrap();
        let raw = crate::fixture_message_kind(
            "fmessage",
            "fixture_account",
            r#"<msg fromusername="fixture_peer" opcode="2" scene="3" ticket="fixture-private" content="hello"/>"#,
            63,
            now,
            37,
        );
        let intent = || crate::friend_inbox::Intent {
            account: "fixture_account".into(),
            peer: "fixture_peer".into(),
            server_id: "63".into(),
            operation: "550e8400-e29b-41d4-a716-446655440009".into(),
            packet: STANDARD.encode(&raw),
            privacy: None,
        };
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let wrong = crate::friend_inbox::Intent {
            peer: "different".into(),
            ..intent()
        };
        assert_eq!(
            rt.block_on(session.accept_incoming_friend(wrong, allowed.clone())),
            Outcome::NotSubmitted
        );
        assert_eq!(
            rt.block_on(session.accept_incoming_friend(intent(), Arc::new(AtomicBool::new(false)))),
            Outcome::NotSubmitted
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.accept_incoming_friend(intent(), allowed.clone())),
            Outcome::NeedsReview
        );
        assert_eq!(
            rt.block_on(session.accept_incoming_friend(intent(), allowed)),
            Outcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn friend_discovery_requires_an_explicit_valid_id_and_cannot_submit_on_its_own() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let approved = Arc::new(AtomicBool::new(true));
        for invalid in ["", "peer@chatroom", "two IDs", "https://elsewhere.invalid"] {
            assert_eq!(
                rt.block_on(session.discover_friend(invalid, approved.clone())),
                Err(SessionError::InvalidPage)
            );
        }
        assert_eq!(
            rt.block_on(session.discover_friend("wxid_peer", Arc::new(AtomicBool::new(false)))),
            Err(SessionError::Terminal)
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.discover_friend("wxid_peer", approved)),
            Err(SessionError::TransportUnavailable)
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn friend_request_is_bound_to_private_recent_discovery_and_never_replays() {
        use crate::friends::{Intent, Outcome};
        use std::time::Instant;
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let approved = Arc::new(AtomicBool::new(true));
        let found = || wechat_protocol::ContactSearchResult {
            query: "fixture_alias".into(),
            target: wechat_protocol::ContactRequestTarget {
                username: "fixture_peer@stranger".into(),
                ticket: "fixture-verification-private".into(),
                scene: 3,
            },
        };
        let own = "fixture_account";
        let lease = session.client.account_lease().unwrap();
        let now = Instant::now();
        let projection = session
            .friends
            .remember(own, found(), lease.clone(), now)
            .unwrap();
        assert!(!projection
            .to_string()
            .contains("fixture-verification-private"));
        assert_eq!(projection["validForSeconds"], 600);
        let reference = projection["reference"].as_str().unwrap().to_owned();
        let intent = || Intent {
            account: own.into(),
            peer: "fixture_peer@stranger".into(),
            reference: reference.clone(),
            operation: "550e8400-e29b-41d4-a716-446655440000".into(),
            greeting: "hello".into(),
            privacy: None,
        };
        assert!(matches!(
            session
                .friends
                .admit(own, intent(), now + Duration::from_secs(600)),
            Err(Outcome::NotSubmitted)
        ));
        for invalid in [
            Intent {
                account: "foreign".into(),
                ..intent()
            },
            Intent {
                peer: "another_peer".into(),
                ..intent()
            },
            Intent {
                reference: "forged".into(),
                ..intent()
            },
            Intent {
                greeting: "a\nb".into(),
                ..intent()
            },
        ] {
            assert_eq!(
                rt.block_on(session.send_friend_request(invalid, approved.clone())),
                Outcome::NotSubmitted
            );
        }
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.send_friend_request(intent(), approved.clone())),
            Outcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        assert_eq!(
            rt.block_on(session.send_friend_request(intent(), approved)),
            Outcome::NeedsReview
        );
        let fresh = session.friends.remember(own, found(), lease, now).unwrap();
        assert!(fresh["reference"].is_null());
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn forwarded_download_rejects_foreign_scope_and_revoked_lease_before_network() {
        let closed = Arc::new(ClosedTransport::default());
        let session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let enabled = Arc::new(AtomicBool::new(true));
        let stub = "<msg><appmsg><type>40</type><realinnertype>19</realinnertype></appmsg></msg>";
        let packet = crate::fixture_message_kind("peer", "fixture_account", stub, 71, 1, 49);
        assert_eq!(
            rt.block_on(session.download_forwarded("different", "71", &packet, enabled.clone())),
            Err(SessionError::InvalidPage)
        );
        assert_eq!(
            rt.block_on(session.download_forwarded(
                "peer",
                "71",
                &packet,
                Arc::new(AtomicBool::new(false))
            )),
            Err(SessionError::Terminal)
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.download_forwarded("peer", "71", &packet, enabled)),
            Err(SessionError::TransportUnavailable)
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn combined_forward_revocation_and_replay_never_start_another_transport() {
        let counter = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(counter.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let scope = Arc::new(AtomicBool::new(false));
        let draft = || {
            serde_json::from_value(serde_json::json!({
            "account":"fixture_account","source":"one","recipient":"two","title":"Title","created_at":10,
            "operation":"55555555-5555-4555-8555-555555555555",
            "items":[{"id":"42","sender":"one","name":"Nick","time":1,"time_label":"1970-01-01 00:00:01","text":"hello"}]
        })).unwrap()
        };
        assert_eq!(
            rt.block_on(session.send_reviewed_forward(
                draft(),
                false,
                allowed.clone(),
                scope.clone()
            ))
            .unwrap()["kind"],
            "combined_forward_not_submitted"
        );
        assert_eq!(counter.0.load(Ordering::Relaxed), 0);
        scope.store(true, Ordering::Release);
        for _ in 0..2 {
            assert_eq!(
                rt.block_on(session.send_reviewed_forward(
                    draft(),
                    false,
                    allowed.clone(),
                    scope.clone()
                ))
                .unwrap()["kind"],
                "combined_forward_unconfirmed"
            );
        }
        assert_eq!(counter.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn forwarded_text_requires_live_scope_and_never_replays_an_uncertain_send() {
        let counter = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(counter.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let scope = Arc::new(AtomicBool::new(false));
        let op = "55555555-5555-4555-8555-555555555555";
        let draft = || {
            serde_json::from_value(serde_json::json!({
            "account":"fixture_account","source":"one","recipient":"two","confirmed_recipient":"two","operation":op,
            "client_id":crate::text_send::client_id(op.as_bytes()),"created_at":1,"body":"t".repeat(65536),"part":0,"count":1,"source_id":"42"
        })).unwrap()
        };
        let run = |session: &mut NativeSession| {
            rt.block_on(session.send_forward_text(draft(), allowed.clone(), scope.clone()))
                .unwrap()["kind"]
                .clone()
        };
        assert_eq!(run(&mut session), "combined_forward_not_submitted");
        assert_eq!(counter.0.load(Ordering::Relaxed), 0);
        scope.store(true, Ordering::Release);
        for _ in 0..2 {
            assert_eq!(run(&mut session), "combined_forward_unconfirmed");
        }
        assert_eq!(counter.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn share_reuses_outbox_scope_and_does_not_retry_an_uncertain_result() {
        let transport_counter = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(transport_counter.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let operation_id = "550e8400-e29b-41d4-a716-446655440000";
        let intent = PersistedText {
            operation_id,
            client_id: crate::text_send::client_id(operation_id.as_bytes()),
            created_at: 1_700_000_000,
            account: "fixture_account",
            recipient: "peer",
            confirmed_recipient: "peer",
            content: "A <title>",
            mentions: &[],
        };
        let valid = || ShareFields {
            title: intent.content.into(),
            url: "HTTPS://Example.Invalid?x=1&y=2".into(),
            summary: Some("plain & text".into()),
            thumbnail_url: None,
        };
        let card = valid();
        let xml = card.build("fixture_account").unwrap();
        assert!(xml.contains("<url>https://example.invalid/?x=1&amp;y=2</url>"));
        assert!(xml.contains("<title>A &lt;title&gt;</title>"));
        assert!(xml.contains("<des>plain &amp; text</des>"));
        let wrong = PersistedText {
            confirmed_recipient: "foreign",
            ..intent
        };
        assert_eq!(
            rt.block_on(session.submit_share_once(wrong, &card, allowed.clone())),
            TextOutcome::NotSubmitted
        );
        for address in [
            "javascript:alert(1)",
            "https://peer.invalid@other.invalid",
            "https:///other.invalid",
            "https://other.invalid:0/",
        ] {
            let invalid = ShareFields {
                url: address.into(),
                ..valid()
            };
            assert_eq!(
                rt.block_on(session.submit_share_once(intent, &invalid, allowed.clone())),
                TextOutcome::NotSubmitted
            );
        }
        let invalid = ShareFields {
            thumbnail_url: Some("http://127.0.0.1/test".into()),
            ..valid()
        };
        assert_eq!(
            rt.block_on(session.submit_share_once(intent, &invalid, allowed.clone())),
            TextOutcome::NotSubmitted
        );
        assert_eq!(transport_counter.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.submit_share_once(intent, &card, allowed.clone())),
            TextOutcome::NeedsReview
        );
        assert_eq!(
            rt.block_on(session.submit_text_once(intent, allowed)),
            TextOutcome::NeedsReview
        );
        assert_eq!(transport_counter.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn recall_refuses_foreign_targets_and_never_resubmits_uncertain_attempts() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let approved = Arc::new(AtomicBool::new(true));
        let op = "550e8400-e29b-41d4-a716-446655440007";
        let target = || RecallIntent {
            account: "fixture_account".into(),
            recipient: "allowed_peer".into(),
            confirmed_recipient: "allowed_peer".into(),
            server_id: "18446744073709551613".into(),
            source_operation: op.into(),
            local_id: crate::text_send::client_id(op.as_bytes()),
            created_at: wechat_protocol::wire::unix_time().unwrap_or(1_700_000_000),
            is_file: false,
        };
        for invalid in [
            RecallIntent {
                account: "foreign".into(),
                ..target()
            },
            RecallIntent {
                confirmed_recipient: "foreign".into(),
                ..target()
            },
            RecallIntent {
                server_id: "018".into(),
                ..target()
            },
            RecallIntent {
                local_id: 0,
                ..target()
            },
            RecallIntent {
                created_at: 0,
                ..target()
            },
        ] {
            assert_eq!(
                rt.block_on(session.recall_once(invalid, approved.clone())),
                RecallOutcome::NotSubmitted
            );
        }
        assert_eq!(
            rt.block_on(session.recall_once(target(), Arc::new(AtomicBool::new(false)))),
            RecallOutcome::NotSubmitted
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.recall_once(target(), approved.clone())),
            RecallOutcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        assert_eq!(
            rt.block_on(session.recall_once(target(), approved)),
            RecallOutcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn send_enforces_confirmed_scope_and_does_not_retry_same_id() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let id = "550e8400-e29b-41d4-a716-446655440000";
        let valid = PersistedText {
            operation_id: id,
            account: "fixture_account",
            recipient: "allowed_peer",
            confirmed_recipient: "allowed_peer",
            content: "synthetic",
            mentions: &[],
            client_id: crate::text_send::client_id(id.as_bytes()),
            created_at: 1_700_000_000,
        };
        let wrong = PersistedText {
            confirmed_recipient: "other",
            ..valid
        };
        let approval = Arc::new(AtomicBool::new(true));
        let revoked = Arc::new(AtomicBool::new(false));
        let rt = runtime();
        assert_eq!(
            rt.block_on(session.submit_text_once(wrong, approval.clone())),
            TextOutcome::NotSubmitted
        );
        assert_eq!(
            rt.block_on(session.submit_text_once(valid, revoked)),
            TextOutcome::NotSubmitted
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        // No authenticated response exists: do not treat an error as a
        // receipt or let a second call send again.
        let first = rt.block_on(session.submit_text_once(valid, approval.clone()));
        assert!(matches!(
            first,
            TextOutcome::NeedsReview | TextOutcome::NotSubmitted
        ));
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        assert_eq!(
            rt.block_on(session.submit_text_once(valid, approval)),
            TextOutcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn file_rejects_wrong_scope_and_prevents_reuse_across_message_classes() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let id = "550e8400-e29b-41d4-a716-446655440002";
        let intent = PersistedText {
            operation_id: id,
            account: "fixture_account",
            recipient: "peer",
            confirmed_recipient: "peer",
            content: "文件",
            mentions: &[],
            client_id: crate::text_send::client_id(id.as_bytes()),
            created_at: 1_700_000_001,
        };
        let active = Arc::new(AtomicBool::new(true));
        let rt = runtime();
        for (scope, name, contents) in [
            (
                PersistedText {
                    confirmed_recipient: "other",
                    ..intent
                },
                "a.txt",
                b"fixture".as_slice(),
            ),
            (intent, "../a.txt", b"fixture".as_slice()),
            (intent, "a.txt", b"".as_slice()),
        ] {
            assert_eq!(
                rt.block_on(session.submit_file_once(scope, name, contents, active.clone())),
                TextOutcome::NotSubmitted,
            );
        }
        assert_eq!(
            rt.block_on(session.download_file("other", "1013", b"arbitrary", active.clone())),
            Err(SessionError::InvalidPage),
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.submit_file_once(intent, "a.txt", b"fixture", active.clone())),
            TextOutcome::NotSubmitted,
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        assert_eq!(
            rt.block_on(session.submit_file_once(intent, "a.txt", b"fixture", active.clone())),
            TextOutcome::NeedsReview,
        );
        assert_eq!(
            rt.block_on(session.submit_text_once(intent, active)),
            TextOutcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn pack_archive_only_resumes_a_retained_scoped_acquisition() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let op = "550e8400-e29b-41d4-a716-446655440008";
        for (pack, resume, restore_only, status) in [
            ("unknown.fixture", false, false, "not_submitted"),
            ("unknown.fixture", true, false, "needs_review"),
            ("../foreign", false, false, "not_submitted"),
            ("unknown.fixture", false, true, "not_submitted"),
            ("../foreign", false, true, "not_submitted"),
        ] {
            let wire = rt
                .block_on(session.sticker_pack_archive(
                    crate::pack_archive::Download {
                        pack: pack.into(),
                        operation: op.into(),
                        resume,
                        restore_only,
                    },
                    allowed.clone(),
                ))
                .unwrap();
            let size = u32::from_le_bytes(wire[4..8].try_into().unwrap()) as usize;
            let value: serde_json::Value = serde_json::from_slice(&wire[8..8 + size]).unwrap();
            assert_eq!(value["status"], status);
            assert_eq!(value["operation"], op);
            assert_eq!(value["account"], "fixture_account");
            assert_eq!(wire.len(), 8 + size);
        }
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn prepared_sticker_save_validates_contents_and_lease_before_reading_saved() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let gif = crate::stickers::builtin(0).unwrap();
        let digest = crate::stickers::digest(gif);
        let operation = "550e8400-e29b-41d4-a716-446655440009";
        let approved = Arc::new(AtomicBool::new(true));
        for (op, id, bytes) in [
            ("invalid", digest.as_str(), gif),
            (operation, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", gif),
            (operation, digest.as_str(), b"not gif".as_slice()),
        ] {
            let result = rt
                .block_on(session.save_prepared_sticker(op, id, bytes, approved.clone()))
                .unwrap();
            assert_eq!(result["mutation"], "not_submitted");
        }
        assert_eq!(
            rt.block_on(session.save_prepared_sticker(
                operation,
                &digest,
                gif,
                Arc::new(AtomicBool::new(false))
            )),
            Err(SessionError::Terminal)
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        let result = rt
            .block_on(session.save_prepared_sticker(operation, &digest, gif, approved))
            .unwrap();
        assert_eq!(result["mutation"], "not_submitted");
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn sticker_library_refuses_unknown_pack_and_foreign_asset_without_network() {
        use crate::sticker_library::{Asset, Command};
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let rt = runtime();
        let allowed = Arc::new(AtomicBool::new(true));
        let id = "0123456789abcdef0123456789abcdef";
        let response = rt
            .block_on(session.sticker_library(
                Command::SetPack {
                    operation: "550e8400-e29b-41d4-a716-446655440006".into(),
                    pack: "unseen_fixture".into(),
                    added: true,
                },
                allowed.clone(),
                None,
            ))
            .unwrap();
        assert_eq!(response["mutation"], "not_submitted");
        let response = rt
            .block_on(session.sticker_library(
                Command::RemoveSaved {
                    operation: "550e8400-e29b-41d4-a716-446655440006".into(),
                    id: id.into(),
                    expected_order: None,
                },
                allowed.clone(),
                None,
            ))
            .unwrap();
        assert_eq!(response["mutation"], "not_submitted");
        let asset: Asset =
            serde_json::from_value(serde_json::json!({"id":id, "pack":"unseen_fixture"})).unwrap();
        assert_eq!(
            session.prepare_library_asset(asset).err(),
            Some(SessionError::MediaUnavailable),
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn sticker_send_does_not_retry_an_unresolved_probe() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let operation = "550e8400-e29b-41d4-a716-446655440005";
        let intent = PersistedText {
            operation_id: operation,
            account: "fixture_account",
            recipient: "peer",
            confirmed_recipient: "peer",
            content: "表情",
            mentions: &[],
            client_id: crate::text_send::client_id(operation.as_bytes()),
            created_at: 1_700_000_012,
        };
        let active = Arc::new(AtomicBool::new(true));
        let gif = stickers::builtin(0).unwrap();
        let rt = runtime();
        assert_eq!(
            rt.block_on(session.submit_sticker_once(
                intent,
                &gif[..gif.len() - 1],
                active.clone(),
                None
            )),
            TextOutcome::NotSubmitted
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        let first = rt.block_on(session.submit_sticker_once(intent, gif, active.clone(), None));
        assert!(matches!(
            first,
            TextOutcome::NotSubmitted | TextOutcome::NeedsReview
        ));
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        assert_eq!(
            rt.block_on(session.submit_sticker_once(intent, gif, active, None)),
            TextOutcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn sticker_preview_cdn_bounds_envelope_separately_from_ciphertext() {
        use wechat_protocol::media::{
            pack_cdn, unpack_cdn, CdnConfig, CdnFields, MediaDescriptor, MediaQuality,
            PreparedUpload,
        };

        struct EnvelopeReply {
            ciphertext: Vec<u8>,
            extra: AtomicBool,
            substitution: AtomicUsize,
        }

        impl HttpTransport for EnvelopeReply {
            fn send<'a>(
                &'a self,
                request: HttpRequest,
            ) -> TransportFuture<'a, anyhow::Result<HttpResponse>> {
                Box::pin(async move {
                    assert_eq!(request.url.path(), "/download");
                    let fields = unpack_cdn(&request.body)?;
                    assert_eq!(fields["fileid"], b"preview-fixture");
                    assert_eq!(fields["filetype"], b"3");
                    let mut reply = CdnFields::from([
                        ("ver".into(), b"0".to_vec()),
                        ("retcode".into(), b"0".to_vec()),
                        ("rangestart".into(), b"0".to_vec()),
                        (
                            "rangeend".into(),
                            (self.ciphertext.len() - 1).to_string().into_bytes(),
                        ),
                        (
                            "totalsize".into(),
                            self.ciphertext.len().to_string().into_bytes(),
                        ),
                        ("seq".into(), fields["seq"].clone()),
                        ("filedata".into(), self.ciphertext.clone()),
                    ]);
                    let substitution = self.substitution.load(Ordering::Relaxed);
                    if substitution != usize::MAX {
                        reply.insert(
                            "substituteftype".into(),
                            substitution.to_string().into_bytes(),
                        );
                    }
                    if self.extra.load(Ordering::Relaxed) {
                        reply.insert("extra".into(), vec![0; 16 * 1024 + 1]);
                    }
                    let body = pack_cdn(&reply)?;
                    assert!(body.len() > self.ciphertext.len());
                    anyhow::ensure!(
                        body.len() <= request.max_response_bytes,
                        TransportError::ResponseTooLarge
                    );
                    Ok(HttpResponse {
                        status: 200,
                        headers: vec![],
                        body,
                    })
                })
            }
        }

        let gif = stickers::builtin(0).unwrap();
        let encrypted = PreparedUpload::with_material(
            gif,
            MediaQuality::File,
            "fixture.gif",
            "fixture-peer",
            &[0x31; 16],
            "0123456789abcdef0123456789abcdef",
        )
        .unwrap();
        let mut descriptor = MediaDescriptor {
            file_id: "preview-fixture".into(),
            aes_key: encrypted.aes_key.clone(),
            quality: MediaQuality::Thumbnail,
            expected_bytes: Some(gif.len() as u64),
            expected_md5: Some(stickers::digest(gif)),
            strict_size: true,
            expires_at: None,
        };
        let fixture = Arc::new(EnvelopeReply {
            ciphertext: encrypted.encrypted.clone(),
            extra: AtomicBool::new(false),
            substitution: AtomicUsize::new(usize::MAX),
        });
        let proto = ProtocolTransport::new(
            Arc::new(ClosedTransport::default()),
            fixture.clone(),
            Arc::new(SystemClock::new()),
        );
        let cdn = bind_cdn(
            CdnConfig {
                version: 1,
                uin: 12345,
                client_version: 456,
                client_os_type: "fixture".into(),
                auth_key: b"fixture-auth".to_vec(),
                server_ips: vec!["1.1.1.1".parse().unwrap()],
                front_id: 0,
                location: None,
            },
            Duration::from_secs(2),
            &proto,
            None,
        )
        .unwrap();
        let old = stickers::BoundedRead {
            inner: fixture.as_ref(),
            exact_length: encrypted.encrypted.len(),
        };
        let rt = runtime();
        let failure = rt
            .block_on(cdn.download_with_progress_async(
                &descriptor,
                &old,
                &SystemClock::new(),
                |_, _| Ok(()),
            ))
            .err()
            .expect("the old HTTP cap must reject the envelope");
        assert_eq!(
            stickers::transport_error(&failure),
            stickers::ReadError::Integrity
        );
        let read_traced = |descriptor: &MediaDescriptor, trace: &stickers::ReadTrace| {
            rt.block_on(download_sticker_cdn_preview(
                &cdn,
                descriptor,
                &SystemClock::new(),
                || true,
                trace,
            ))
        };
        let read =
            |descriptor: &MediaDescriptor| read_traced(descriptor, &stickers::ReadTrace::default());
        let assert_rejection =
            |descriptor: &MediaDescriptor, cause: stickers::TraceCause| {
                let trace = stickers::ReadTrace::default();
                assert_eq!(
                    read_traced(descriptor, &trace),
                    Err(stickers::ReadError::Integrity)
                );
                let mut recorded = [0; stickers::TRACE_BYTES];
                trace.copy_into(&mut recorded);
                assert!(recorded.as_chunks::<8>().0.iter().any(|event| event[..4]
                    == [5, stickers::TraceStage::Integrity as u8, cause as u8, 0]));
            };
        let still = read(&descriptor).unwrap();
        assert_eq!(
            wechat_ext_compat::still_image::inspect_still_image(&still)
                .unwrap()
                .frames,
            1
        );
        fixture.extra.store(true, Ordering::Relaxed);
        assert_eq!(read(&descriptor), Err(stickers::ReadError::Integrity));
        fixture.extra.store(false, Ordering::Relaxed);
        fixture.substitution.store(0, Ordering::Relaxed);
        assert_eq!(
            read(&descriptor).unwrap(),
            still,
            "zero means no substitute"
        );
        fixture.substitution.store(9, Ordering::Relaxed);
        assert_rejection(&descriptor, stickers::TraceCause::InvalidRepresentation);
        fixture.substitution.store(3, Ordering::Relaxed);

        let mut wire_length = descriptor.clone();
        wire_length.expected_bytes = Some(encrypted.encrypted.len() as u64);
        assert_eq!(
            read(&wire_length).unwrap(),
            still,
            "the digest authenticates the thumbnail"
        );
        wire_length.expected_md5 = None;
        assert_rejection(&wire_length, stickers::TraceCause::LengthMismatch);
        descriptor.expected_bytes = Some(gif.len() as u64 + 31);
        assert_rejection(&descriptor, stickers::TraceCause::LengthMismatch);
        descriptor.expected_bytes = Some(gif.len() as u64);
        descriptor.expected_md5 = Some("0".repeat(32));
        assert_rejection(&descriptor, stickers::TraceCause::DigestMismatch);
    }

    #[test]
    fn sticker_transfer_cannot_bypass_scope_length_or_digest() {
        struct StickerFixture {
            calls: AtomicUsize,
            bytes: Vec<u8>,
        }

        impl HttpTransport for StickerFixture {
            fn send<'a>(
                &'a self,
                request: HttpRequest,
            ) -> TransportFuture<'a, anyhow::Result<HttpResponse>> {
                self.calls.fetch_add(1, Ordering::Relaxed);
                assert_eq!(request.url.host_str(), Some("wxapp.tc.qq.com"));
                assert_eq!(request.max_response_bytes, self.bytes.len());
                Box::pin(async {
                    Ok(HttpResponse {
                        status: 200,
                        headers: vec![],
                        body: self.bytes.clone(),
                    })
                })
            }
        }

        let bytes = stickers::builtin(1).unwrap();
        let fixture = Arc::new(StickerFixture {
            calls: AtomicUsize::new(0),
            bytes: bytes.to_vec(),
        });
        let closed = Arc::new(ClosedTransport::default());
        let proto = ProtocolTransport::new(
            closed.clone(),
            fixture.clone(),
            Arc::new(SystemClock::new()),
        );
        let session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            proto,
            "fixture_account",
        )
        .unwrap();
        let message = |digest: &str| {
            let xml = format!("<msg><emoji md5='{digest}' len='{}' cdnurl='https://wxapp.tc.qq.com/offline-fixture'/></msg>", bytes.len());
            crate::fixture_message_kind("peer", "fixture_account", &xml, 61, 1, 47)
        };
        let auth = Arc::new(AtomicBool::new(true));
        let packet = message(&stickers::digest(bytes));
        let rt = runtime();
        assert_eq!(
            rt.block_on(session.download_sticker(
                "wrong",
                "61",
                &packet,
                auth.clone(),
                auth.clone(),
                None,
                (false, false),
                &stickers::ReadTrace::default(),
            )),
            Err(stickers::ReadError::NoSource)
        );
        assert_eq!(
            rt.block_on(session.download_sticker(
                "peer",
                "61",
                &packet,
                auth.clone(),
                auth.clone(),
                Some(1),
                (false, false),
                &stickers::ReadTrace::default(),
            )),
            Err(stickers::ReadError::NoSource)
        );
        assert_eq!(
            rt.block_on(session.download_sticker(
                "peer",
                "61",
                &packet,
                auth.clone(),
                Arc::new(AtomicBool::new(false)),
                Some(bytes.len() as u64),
                (false, false),
                &stickers::ReadTrace::default(),
            )),
            Err(stickers::ReadError::Cancelled)
        );
        assert_eq!(fixture.calls.load(Ordering::Relaxed), 0);
        let payload = rt
            .block_on(session.download_sticker(
                "peer",
                "61",
                &packet,
                auth.clone(),
                auth.clone(),
                Some(bytes.len() as u64),
                (false, false),
                &stickers::ReadTrace::default(),
            ))
            .unwrap();
        assert_eq!(payload, bytes);
        let wrong_digest = message(&"0".repeat(32));
        assert_eq!(
            rt.block_on(session.download_sticker(
                "peer",
                "61",
                &wrong_digest,
                auth.clone(),
                auth,
                None,
                (false, false),
                &stickers::ReadTrace::default(),
            )),
            Err(stickers::ReadError::Integrity)
        );
        assert_eq!(fixture.calls.load(Ordering::Relaxed), 2);
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn voice_inline_never_contacts_transport_and_outgoing_ids_cannot_be_reused() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let encoded = voices::demo_silk().unwrap();
        let text = format!(
            "<msg><voicemsg length='{}' voicelength='800' endflag='1'/></msg>",
            encoded.len()
        );
        let packet =
            crate::fixture_message_with_inline("peer", "fixture_account", &text, 5, 1, 34, encoded);
        let active = Arc::new(AtomicBool::new(true));
        let rt = runtime();
        assert_eq!(
            rt.block_on(session.download_voice(
                "other",
                "5",
                &packet,
                active.clone(),
                active.clone(),
                voices::DownloadOptions::default(),
            )),
            Err(SessionError::InvalidPage)
        );
        assert_eq!(
            rt.block_on(session.download_voice(
                "peer",
                "5",
                &packet,
                active.clone(),
                Arc::new(AtomicBool::new(false)),
                voices::DownloadOptions {
                    reservation: Some(encoded.len() as u64),
                    preserve_encoded: true
                },
            )),
            Err(SessionError::Terminal)
        );
        assert_eq!(
            rt.block_on(session.download_voice(
                "peer",
                "5",
                &packet,
                active.clone(),
                active.clone(),
                voices::DownloadOptions {
                    reservation: Some(2),
                    ..Default::default()
                },
            )),
            Err(SessionError::InvalidPage)
        );
        let decoded = rt
            .block_on(session.download_voice(
                "peer",
                "5",
                &packet,
                active.clone(),
                active.clone(),
                voices::DownloadOptions {
                    reservation: Some(encoded.len() as u64),
                    ..Default::default()
                },
            ))
            .unwrap();
        assert_eq!(decoded, voices::to_wav(encoded).unwrap());
        let original = rt
            .block_on(session.download_voice(
                "peer",
                "5",
                &packet,
                active.clone(),
                active.clone(),
                voices::DownloadOptions {
                    reservation: None,
                    preserve_encoded: true,
                },
            ))
            .unwrap();
        assert_eq!(original, encoded);
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);

        let id = "550e8400-e29b-41d4-a716-446655440004";
        let intent = PersistedText {
            operation_id: id,
            account: "fixture_account",
            recipient: "peer",
            confirmed_recipient: "peer",
            content: "语音",
            mentions: &[],
            client_id: crate::text_send::client_id(id.as_bytes()),
            created_at: 1_700_000_011,
        };
        assert_eq!(
            rt.block_on(session.submit_voice_once(intent, &decoded[44..48], active.clone())),
            TextOutcome::NotSubmitted
        );
        assert_eq!(
            rt.block_on(session.submit_voice_once(
                intent,
                &decoded[44..],
                Arc::new(AtomicBool::new(false))
            )),
            TextOutcome::NotSubmitted
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        let unresolved =
            rt.block_on(session.submit_voice_once(intent, &decoded[44..], active.clone()));
        assert!(matches!(
            unresolved,
            TextOutcome::NeedsReview | TextOutcome::NotSubmitted
        ));
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        assert_eq!(
            rt.block_on(session.submit_voice_once(intent, &decoded[44..], active)),
            TextOutcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn video_submission_checks_duration_recipient_and_the_shared_fence() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let id = "550e8400-e29b-41d4-a716-446655440003";
        let scope = PersistedText {
            operation_id: id,
            account: "fixture_account",
            recipient: "peer",
            confirmed_recipient: "peer",
            content: "视频",
            mentions: &[],
            client_id: crate::text_send::client_id(id.as_bytes()),
            created_at: 1_700_000_010,
        };
        let pixels = image::RgbImage::from_pixel(72, 48, image::Rgb([42, 98, 76]));
        let mut poster = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut poster)
            .encode_image(&pixels)
            .unwrap();
        let active = Arc::new(AtomicBool::new(true));
        let rt = runtime();
        for (intent, seconds) in [
            (
                PersistedText {
                    confirmed_recipient: "wrong",
                    ..scope
                },
                1,
            ),
            (scope, 121),
        ] {
            assert_eq!(
                rt.block_on(session.submit_video_once(
                    intent,
                    videos::DEMO_CLIP,
                    &poster,
                    seconds,
                    active.clone()
                )),
                TextOutcome::NotSubmitted
            );
        }
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.submit_video_once(
                scope,
                videos::DEMO_CLIP,
                &poster,
                1,
                active.clone()
            )),
            TextOutcome::NotSubmitted
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        assert_eq!(
            rt.block_on(session.submit_video_once(scope, videos::DEMO_CLIP, &poster, 1, active)),
            TextOutcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn original_video_preflight_binds_digest_and_recipient_before_cdn_bootstrap() {
        use crate::{
            attachment_sink::tests::Temporary,
            file_send::{Input, Transfer},
        };
        use sha2::{Digest, Sha256};
        use std::{io::Write, sync::atomic::AtomicU64};
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let id = "550e8400-e29b-41d4-a716-446655440073";
        let scope = PersistedText {
            operation_id: id,
            account: "fixture_account",
            recipient: "peer",
            confirmed_recipient: "peer",
            content: "视频",
            mentions: &[],
            client_id: crate::text_send::client_id(id.as_bytes()),
            created_at: 100,
        };
        let pixels = image::RgbImage::from_pixel(72, 48, image::Rgb([42, 98, 76]));
        let mut poster = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut poster)
            .encode_image(&pixels)
            .unwrap();
        let auth = Arc::new(AtomicBool::new(true));
        let rt = runtime();
        let corrupt = vec![0; videos::DEMO_CLIP.len()];
        for (original, peer, enabled, hash_matches, attempts) in [
            (videos::DEMO_CLIP, "other", true, true, 0),
            (videos::DEMO_CLIP, "peer", false, true, 0),
            (videos::DEMO_CLIP, "peer", true, false, 0),
            (&corrupt, "peer", true, true, 0),
            (videos::DEMO_CLIP, "peer", true, true, 1),
        ] {
            let (_data, mut source) = Temporary::new();
            source.write_all(original).unwrap();
            let (checkpoint, journal) = Temporary::new();
            let sha = if hash_matches {
                format!("{:x}", Sha256::digest(original))
            } else {
                "a".repeat(64)
            };
            let transfer = Transfer {
                allowed: Arc::new(AtomicBool::new(enabled)),
                packed_progress: Arc::new(AtomicU64::new(0)),
            };
            let actual = rt.block_on(session.submit_video_with_original(
                PersistedText {
                    confirmed_recipient: peer,
                    ..scope
                },
                videos::DEMO_CLIP,
                &poster,
                1,
                auth.clone(),
                Some((
                    Input {
                        name: "original.mp4",
                        length: original.len() as u64,
                        sha256: &sha,
                        source,
                        journal,
                    },
                    transfer,
                )),
            ));
            assert_eq!(actual, TextOutcome::NotSubmitted);
            assert_eq!(checkpoint.size() > 0, attempts == 1);
            assert_eq!(closed.0.load(Ordering::Relaxed), attempts);
        }
        assert_eq!(
            rt.block_on(session.submit_video_once(scope, videos::DEMO_CLIP, &poster, 1, auth)),
            TextOutcome::NeedsReview,
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn original_picture_does_not_contact_cdn_until_digest_and_recipient_match() {
        use crate::{
            attachment_sink::tests::Temporary,
            file_send::{Input, Transfer},
        };
        use sha2::{Digest, Sha256};
        use std::{io::Write, sync::atomic::AtomicU64};
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let id = "550e8400-e29b-41d4-a716-446655440075";
        let scope = PersistedText {
            operation_id: id,
            account: "fixture_account",
            recipient: "peer",
            confirmed_recipient: "peer",
            content: "图片",
            mentions: &[],
            client_id: crate::text_send::client_id(id.as_bytes()),
            created_at: 100,
        };
        let jpeg = pictures::fixture_preview().unwrap();
        let good = format!("{:x}", Sha256::digest(&jpeg));
        let bad = "a".repeat(64);
        let auth = Arc::new(AtomicBool::new(true));
        let rt = runtime();
        let short = &jpeg[..jpeg.len() - 2];
        let short_sha = format!("{:x}", Sha256::digest(short));
        for (bytes, sha, peer, enabled, calls) in [
            (jpeg.as_slice(), &good, "other", true, 0),
            (jpeg.as_slice(), &good, "peer", false, 0),
            (jpeg.as_slice(), &bad, "peer", true, 0),
            (short, &short_sha, "peer", true, 0),
            (jpeg.as_slice(), &good, "peer", true, 1),
        ] {
            let (_file, mut source) = Temporary::new();
            source.write_all(bytes).unwrap();
            let (checkpoint, journal) = Temporary::new();
            let transfer = Transfer {
                allowed: Arc::new(AtomicBool::new(enabled)),
                packed_progress: Arc::new(AtomicU64::new(0)),
            };
            let result = rt.block_on(session.submit_picture_with_original(
                PersistedText {
                    confirmed_recipient: peer,
                    ..scope
                },
                &jpeg,
                auth.clone(),
                Some((
                    Input {
                        name: "photo.jpg",
                        length: bytes.len() as u64,
                        sha256: sha,
                        source,
                        journal,
                    },
                    transfer,
                )),
            ));
            assert_eq!(result, TextOutcome::NotSubmitted);
            assert_eq!(closed.0.load(Ordering::Relaxed), calls);
            assert_eq!(checkpoint.size() > 0, calls == 1);
        }
        assert_eq!(
            rt.block_on(session.submit_picture_once(scope, &jpeg, auth)),
            TextOutcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn picture_rejects_invalid_inputs_and_reserves_the_shared_send_id() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let id = "550e8400-e29b-41d4-a716-446655440001";
        let valid = PersistedText {
            operation_id: id,
            account: "fixture_account",
            recipient: "allowed_peer",
            confirmed_recipient: "allowed_peer",
            content: "图片",
            mentions: &[],
            client_id: crate::text_send::client_id(id.as_bytes()),
            created_at: 1_700_000_000,
        };
        let jpeg = pictures::fixture_preview().unwrap();
        let active = Arc::new(AtomicBool::new(true));
        let rt = runtime();
        for (intent, bytes, approved) in [
            (
                PersistedText {
                    account: "other",
                    ..valid
                },
                jpeg.as_slice(),
                active.clone(),
            ),
            (
                PersistedText {
                    confirmed_recipient: "other",
                    ..valid
                },
                jpeg.as_slice(),
                active.clone(),
            ),
            (valid, &jpeg[..jpeg.len() - 2], active.clone()),
            (valid, jpeg.as_slice(), Arc::new(AtomicBool::new(false))),
        ] {
            assert_eq!(
                rt.block_on(session.submit_picture_once(intent, bytes, approved)),
                TextOutcome::NotSubmitted
            );
        }
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.submit_picture_once(valid, &jpeg, active.clone())),
            TextOutcome::NotSubmitted,
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1); // CDN config only.
        assert_eq!(
            rt.block_on(session.submit_picture_once(valid, &jpeg, active.clone())),
            TextOutcome::NeedsReview,
        );
        assert_eq!(
            rt.block_on(session.submit_text_once(valid, active)),
            TextOutcome::NeedsReview,
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn group_everyone_permission_requires_fresh_complete_and_unambiguous_role() {
        use wechat_protocol::protobuf as p;
        let contact = |room: &str, claims: &[u64]| {
            let mut fields = vec![p::bytes(1, &p::bytes(1, room.as_bytes()))];
            fields.extend(claims.iter().map(|value| p::uint(85, *value)));
            wire::decode_contact_record(&p::message(&fields).unwrap()).unwrap()
        };
        let room = "r@chatroom";
        let joined = contact(room, &[1]);
        let mut roster = wire::RoomRoster {
            room_id: room.into(),
            version: 4,
            members: vec![],
            full_member_ids: Some(vec!["self".into(), "other".into()]),
            owner: Some("self".into()),
            administrator_ids: None,
        };
        assert!(everyone_confirmed(&joined, &roster, room, "self"));
        assert!(!everyone_confirmed(
            &contact("other@chatroom", &[1]),
            &roster,
            room,
            "self"
        ));
        assert!(!everyone_confirmed(
            &contact(room, &[2]),
            &roster,
            room,
            "self"
        ));
        assert!(!everyone_confirmed(
            &contact(room, &[1, 2]),
            &roster,
            room,
            "self"
        ));
        roster.owner = Some("other".into());
        assert!(!everyone_confirmed(&joined, &roster, room, "self"));
        roster.administrator_ids = Some(vec!["self".into()]);
        assert!(everyone_confirmed(&joined, &roster, room, "self"));
        roster.administrator_ids = Some(vec!["self".into(), "absent".into()]);
        assert!(!everyone_confirmed(&joined, &roster, room, "self"));
        roster.administrator_ids = Some(vec!["self".into()]);
        roster.full_member_ids = Some(vec!["other".into()]);
        assert!(!everyone_confirmed(&joined, &roster, room, "self"));
        roster.full_member_ids = None;
        assert!(!everyone_confirmed(&joined, &roster, room, "self"));
    }

    #[test]
    fn group_everyone_send_does_not_reach_handoff_without_verified_permission() {
        let boundary = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(boundary.clone()),
            "fixture_account",
        )
        .unwrap();
        let operation = "550e8400-e29b-41d4-a716-446655440074";
        let intent = PersistedText {
            operation_id: operation,
            client_id: crate::text_send::client_id(operation.as_bytes()),
            created_at: 100,
            account: "fixture_account",
            recipient: "r@chatroom",
            confirmed_recipient: "r@chatroom",
            content: "@all\u{2005}fixture",
            mentions: &[],
        };
        let allowed = Arc::new(AtomicBool::new(true));
        let rt = runtime();
        for invalid in [
            PersistedText {
                content: "fixture",
                ..intent
            },
            PersistedText {
                confirmed_recipient: "other@chatroom",
                ..intent
            },
            PersistedText {
                mentions: &["notify@all".into()],
                ..intent
            },
            PersistedText {
                mentions: &["member".into()],
                ..intent
            },
        ] {
            assert_eq!(
                rt.block_on(session.submit_text_with_everyone(invalid, true, allowed.clone())),
                TextOutcome::NotSubmitted
            );
        }
        assert_eq!(boundary.0.load(Ordering::Relaxed), 0);
        assert_eq!(
            rt.block_on(session.submit_text_with_everyone(intent, true, allowed)),
            TextOutcome::NotSubmitted
        );
        assert!(
            boundary.0.load(Ordering::Relaxed) > 0,
            "fresh permission read must be attempted"
        );
        assert!(!session.attempted_send.contains(&intent.client_id));
    }

    #[test]
    fn group_scope_requires_own_membership_and_every_selected_identity() {
        let roster = wire::RoomRoster {
            room_id: "r@chatroom".into(),
            version: 7,
            members: vec![],
            full_member_ids: Some(vec!["self".into(), "present".into()]),
            owner: None,
            administrator_ids: None,
        };
        assert!(members_confirmed(
            &roster,
            "r@chatroom",
            "self",
            &["present".into()],
            Some("present")
        ));
        assert!(!members_confirmed(
            &roster,
            "other@chatroom",
            "self",
            &[],
            Some("present")
        ));
        assert!(!members_confirmed(
            &roster,
            "r@chatroom",
            "another",
            &[],
            Some("present")
        ));
        assert!(!members_confirmed(
            &roster,
            "r@chatroom",
            "self",
            &["absent".into()],
            None
        ));
        assert!(!members_confirmed(
            &wire::RoomRoster {
                full_member_ids: None,
                ..roster
            },
            "r@chatroom",
            "self",
            &[],
            Some("present")
        ));
    }

    #[test]
    fn quote_send_keeps_recipient_scope_and_shares_the_duplicate_fence() {
        let closed = Arc::new(ClosedTransport::default());
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        let id = "550e8400-e29b-41d4-a716-446655440000";
        let intent = PersistedText {
            operation_id: id,
            account: "fixture_account",
            recipient: "allowed_peer",
            confirmed_recipient: "allowed_peer",
            content: "synthetic quote",
            mentions: &[],
            client_id: crate::text_send::client_id(id.as_bytes()),
            created_at: 1_700_000_000,
        };
        let target = QuoteOriginal {
            thread: "allowed_peer",
            server_id: "104",
            body: "original text",
            sent_at: 1_699_999_999,
            outgoing: false,
            group_sender: None,
            message_type: 1,
            partial_text: None,
        };
        let approval = Arc::new(AtomicBool::new(true));
        let rt = runtime();
        let wrong = QuoteOriginal {
            thread: "foreign_peer",
            ..target
        };
        assert_eq!(
            rt.block_on(session.submit_quote_once(intent, wrong, approval.clone())),
            TextOutcome::NotSubmitted
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        let first = rt.block_on(session.submit_quote_once(intent, target, approval.clone()));
        assert!(matches!(
            first,
            TextOutcome::NeedsReview | TextOutcome::NotSubmitted
        ));
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        assert_eq!(
            rt.block_on(session.submit_text_once(intent, approval)),
            TextOutcome::NeedsReview
        );
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }

    #[test]
    fn native_account_read_refuses_wrong_identity_and_invalid_cursors_before_transport() {
        let closed = Arc::new(ClosedTransport::default());
        assert!(matches!(
            NativeSession::bind(
                fixture_state(),
                NativeOptions::default(),
                transport(closed.clone()),
                "other_account"
            ),
            Err(SessionError::AccountMismatch)
        ));
        let mut session = NativeSession::bind(
            fixture_state(),
            NativeOptions::default(),
            transport(closed.clone()),
            "fixture_account",
        )
        .unwrap();
        assert!(matches!(
            runtime().block_on(session.sync_json(
                &[0xff],
                Arc::new(AtomicBool::new(true)),
                None,
                None,
                None,
                None
            )),
            Err(SessionError::InvalidPage)
        ));
        let rt = runtime();
        assert!(matches!(
            rt.block_on(session.sync_json(
                &[],
                Arc::new(AtomicBool::new(true)),
                Some(Arc::new(AtomicBool::new(false))),
                Some((1, 1)),
                None,
                None
            )),
            Err(SessionError::Terminal)
        ));
        assert_eq!(closed.0.load(Ordering::Relaxed), 0);
        let packet = crate::fixture_message(
            "wxid_fixture_sender",
            "fixture_account",
            "controlled inbound",
            52,
            1_700_000_000,
        );
        let page = rt
            .block_on(session.sync_json(
                &[],
                Arc::new(AtomicBool::new(true)),
                Some(Arc::new(AtomicBool::new(true))),
                None,
                Some(wire::SyncBatch {
                    code: 0,
                    flags: 0,
                    cursor: vec![],
                    continuation: false,
                    commands: vec![wire::SyncCommand {
                        id: 5,
                        payload: packet,
                    }],
                }),
                None,
            ))
            .unwrap();
        let page: serde_json::Value = serde_json::from_slice(&page).unwrap();
        assert_eq!(page["messages"][0]["id"], "52");
        assert_eq!(page["messages"][0]["outgoing"], false);
        assert_eq!(
            closed.0.load(Ordering::Relaxed),
            0,
            "do not fetch the same page again over the short link"
        );
        assert!(matches!(
            rt.block_on(session.sync_json(
                &[],
                Arc::new(AtomicBool::new(true)),
                None,
                None,
                None,
                None
            )),
            Err(SessionError::TransportUnavailable)
        ));
        assert_eq!(closed.0.load(Ordering::Relaxed), 1);
        rt.block_on(session.shutdown()).unwrap();
    }
}

#[path = "native_session_red_packets.rs"]
mod native_session_red_packets;
pub(crate) use native_session_red_packets::RedPacketCommand;

#[path = "native_session_favorites.rs"]
mod native_session_favorites;
pub(crate) use native_session_favorites::assets as favorite_assets;
pub(crate) use native_session_favorites::notes as favorite_notes;
pub(crate) use native_session_favorites::tags::CatalogRequest as FavoriteCatalogRequest;
pub(crate) use native_session_favorites::{CloudFavoriteTagIndexTarget, CloudFavoriteWrite};

#[path = "directory_actions.rs"]
pub(crate) mod directory_actions;
#[path = "video_stream.rs"]
pub(crate) mod video_stream;

#[path = "native_session_moments.rs"]
mod moments_runtime;

pub(crate) struct PreparedForwardedMedia {
    client: NativeClient,
    transport: ProtocolTransport,
    direct_cdn: Option<Arc<AtomicBool>>,
    data_type: u32,
    file_ext: Option<String>,
    title: Option<String>,
    plans: Vec<attachments::DownloadPlan>,
    thumbnail: bool,
}

impl PreparedForwardedMedia {
    pub(crate) async fn run(
        self,
        cached_cdn: Option<wechat_protocol::media::CdnConfig>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<(serde_json::Value, Option<wechat_protocol::media::CdnConfig>), SessionError> {
        use base64::{engine::general_purpose::STANDARD, Engine};
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let http = &*self.transport.http;
        let clock = self.transport.clock.as_ref();
        let needs_cdn = self
            .plans
            .iter()
            .any(|p| matches!(p, attachments::DownloadPlan::Cdn(_)));
        let mut fresh_cdn: Option<wechat_protocol::media::CdnConfig> = None;
        let bound_cdn = if needs_cdn {
            let config = if let Some(cached) = cached_cdn {
                Some(cached)
            } else {
                let before = current.clone();
                match self
                    .client
                    .cdn_config_guarded(move || {
                        anyhow::ensure!(before(), "Forwarded media scope ended");
                        Ok(())
                    })
                    .await
                {
                    Ok(config) => {
                        fresh_cdn = Some(config.clone());
                        Some(config)
                    }
                    Err(err) => {
                        let classified = classify_media_error(err);
                        if matches!(
                            classified,
                            SessionError::Terminal | SessionError::ServiceRequiresApproval
                        ) {
                            return Err(classified);
                        }
                        None
                    }
                }
            };
            if let Some(config) = config {
                if !current() {
                    return Err(SessionError::Terminal);
                }
                let cdn_scope = if let Some(direct_allowed) = self.direct_cdn.clone() {
                    let lease_cdn = self.client.account_lease().map_err(classify)?;
                    Some(Arc::new(move || {
                        lease_cdn.current() && direct_allowed.load(Ordering::Acquire)
                    }) as CdnFence)
                } else {
                    None
                };
                Some(
                    bind_cdn(
                        config,
                        std::time::Duration::from_secs(45),
                        &self.transport,
                        cdn_scope,
                    )
                    .map_err(|_| SessionError::MediaUnavailable)?,
                )
            } else {
                None
            }
        } else {
            None
        };

        let mut last_reason = "cdn_download_failed";
        for plan in &self.plans {
            for attempt in 0..2 {
                if !current() {
                    return Err(SessionError::Terminal);
                }
                let downloaded = match plan {
                    attachments::DownloadPlan::Cdn(descriptor) => {
                        let Some(client) = &bound_cdn else {
                            last_reason = "cdn_config_unavailable";
                            break;
                        };
                        client
                            .download_with_progress_async(
                                descriptor,
                                client.http.as_ref(),
                                clock,
                                |_, _| Ok(()),
                            )
                            .await
                    }
                    attachments::DownloadPlan::Tp(descriptor) => {
                        wechat_protocol::media::fetch_tp_media_async(
                            descriptor,
                            http,
                            clock,
                            |_, _| Ok(()),
                        )
                        .await
                    }
                };
                let downloaded = match downloaded {
                    Ok(media) => media,
                    Err(err) => {
                        let classified = classify_media_error(err);
                        if matches!(
                            classified,
                            SessionError::Terminal | SessionError::ServiceRequiresApproval
                        ) {
                            return Err(classified);
                        }
                        last_reason = "cdn_download_failed";
                        if attempt == 0 {
                            tokio::time::sleep(std::time::Duration::from_millis(400)).await;
                            continue;
                        }
                        break;
                    }
                };
                if !current() {
                    return Err(SessionError::Terminal);
                }
                if self.data_type == 2 || self.thumbnail {
                    if let Some(preview_bytes) = pictures::first_preview(&downloaded.bytes) {
                        return Ok((
                            serde_json::json!({
                                "kind": "forwarded_media",
                                "dataType": self.data_type,
                                "imagePreview": STANDARD.encode(&preview_bytes),
                            }),
                            fresh_cdn,
                        ));
                    }
                    if !downloaded.bytes.starts_with(b"wxgf")
                        && downloaded.bytes.len() <= 8 * 1024 * 1024
                        && image::guess_format(&downloaded.bytes).is_ok()
                    {
                        return Ok((
                            serde_json::json!({
                                "kind": "forwarded_media",
                                "dataType": self.data_type,
                                "imagePreview": STANDARD.encode(&downloaded.bytes),
                            }),
                            fresh_cdn,
                        ));
                    }
                    last_reason = "image_decode_failed";
                    break;
                }
                if downloaded.bytes.len() > 24 * 1024 * 1024 {
                    last_reason = "media_too_large";
                    break;
                }
                return Ok((
                    serde_json::json!({
                        "kind": "forwarded_media",
                        "dataType": self.data_type,
                        "fileExt": self.file_ext,
                        "title": self.title,
                        "mediaBytes": STANDARD.encode(&downloaded.bytes),
                    }),
                    fresh_cdn,
                ));
            }
        }
        Ok((
            serde_json::json!({
                "kind": "error",
                "error": last_reason,
            }),
            fresh_cdn,
        ))
    }
}

pub(crate) struct PreparedForwardedAvatar {
    transport: ProtocolTransport,
    url: String,
}

impl PreparedForwardedAvatar {
    pub(crate) async fn run(
        self,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        use base64::{engine::general_purpose::STANDARD, Engine};
        for attempt in 0..2 {
            if !allowed.load(Ordering::Acquire) || !scope.load(Ordering::Acquire) {
                return Err(SessionError::Terminal);
            }
            match wechat_protocol::media::download_advertised_avatar_async(
                &self.url,
                self.transport.http.as_ref(),
            )
            .await
            {
                Ok(bytes) => {
                    let image = crate::pictures::avatar_thumbnail(&bytes)
                        .ok_or(SessionError::MediaUnavailable)?;
                    return Ok(serde_json::json!({
                        "kind": "forwarded_avatar",
                        "imagePreview": STANDARD.encode(&image),
                    }));
                }
                Err(_) if attempt == 0 => {
                    tokio::time::sleep(std::time::Duration::from_millis(300)).await;
                }
                Err(_) => return Err(SessionError::MediaUnavailable),
            }
        }
        Err(SessionError::MediaUnavailable)
    }
}
