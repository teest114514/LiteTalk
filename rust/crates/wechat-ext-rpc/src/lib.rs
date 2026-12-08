//! Decoupled authenticated CGI & MMTLS short-link RPC layer built solely on
//! upstream `wechat-protocol` public APIs.

use anyhow::{anyhow, ensure, Context, Result};
use std::borrow::Cow;
use std::fmt;
use std::future::Future;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use wechat_protocol::business::AuthenticatedPacket;
use wechat_protocol::mmtls::{short_exchange_async, AsyncSession, ShortSession};
use wechat_protocol::transport::ProtocolTransport;
use wechat_protocol::{
    is_session_rejected, AccountState, NativeClient, NativeRequestNotSubmitted, MAX_MESSAGE_BYTES,
};

const SHORT_SESSION_TTL_MS: u64 = 15 * 60 * 1000;
const DEFAULT_RPC_TIMEOUT: Duration = Duration::from_secs(20);

/// Extension-owned service boundary for non-upstream CGIs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ExtensionService {
    NativeEnvelope,
    Moments,
    Favorites,
    Payments,
    ContactLabels,
    WebView,
}

impl ExtensionService {
    pub fn label(self) -> &'static str {
        match self {
            Self::NativeEnvelope => "Native envelope",
            Self::Moments => "Moments service",
            Self::Favorites => "Favorites service",
            Self::Payments => "Payments service",
            Self::ContactLabels => "Contact labels service",
            Self::WebView => "WebView A8Key service",
        }
    }
}

/// Typed non-zero service rejection returned by an extension CGI.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ExtensionServiceRejected {
    pub service: ExtensionService,
    pub code: i32,
}

impl ExtensionServiceRejected {
    pub fn new(service: ExtensionService, code: i32) -> Self {
        Self { service, code }
    }

    pub fn check(service: ExtensionService, code: i32) -> Result<()> {
        if code == 0 {
            return Ok(());
        }
        Err(anyhow::Error::new(Self::new(service, code)))
    }

    pub fn find(error: &anyhow::Error) -> Option<Self> {
        error.downcast_ref::<Self>().copied()
    }
}

impl fmt::Display for ExtensionServiceRejected {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{} rejected request (code {})",
            self.service.label(),
            self.code
        )
    }
}

impl std::error::Error for ExtensionServiceRejected {}

/// True if either upstream `wechat-protocol` or an extension service rejected
/// the session (requiring re-authentication or renewal).
pub fn is_session_rejected_any(error: &anyhow::Error) -> bool {
    if is_session_rejected(error) {
        return true;
    }
    matches!(
        ExtensionServiceRejected::find(error).map(|r| r.code),
        Some(-13 | -100 | -2023 | -3002 | -3003)
    )
}

/// True if the error indicates nothing was handed to the network transport.
pub fn is_not_submitted(error: &anyhow::Error) -> bool {
    error.downcast_ref::<NativeRequestNotSubmitted>().is_some()
}

fn ensure_not_submitted(error: anyhow::Error) -> anyhow::Error {
    if is_not_submitted(&error) {
        error
    } else {
        error.context(NativeRequestNotSubmitted)
    }
}

#[derive(Clone)]
struct CachedShort {
    long_host: String,
    session: ShortSession,
    issued_ms: u64,
}

#[derive(Clone)]
struct CookiePair {
    base_cookie: Vec<u8>,
    latest_cookie: Vec<u8>,
}

/// Authenticated RPC runner for extension CGIs that share an account's
/// `NativeClient` credentials and `ProtocolTransport` without modifying upstream.
pub struct ExtensionRpcSession {
    client: Arc<NativeClient>,
    transport: ProtocolTransport,
    timeout: Duration,
    short_cache: Mutex<Option<CachedShort>>,
    cookie_cache: Mutex<Option<CookiePair>>,
}

impl ExtensionRpcSession {
    pub fn new(client: Arc<NativeClient>, transport: ProtocolTransport) -> Self {
        Self::with_timeout(client, transport, DEFAULT_RPC_TIMEOUT)
    }

    pub fn with_timeout(
        client: Arc<NativeClient>,
        transport: ProtocolTransport,
        timeout: Duration,
    ) -> Self {
        Self {
            client,
            transport,
            timeout,
            short_cache: Mutex::new(None),
            cookie_cache: Mutex::new(None),
        }
    }

    pub fn client(&self) -> &Arc<NativeClient> {
        &self.client
    }

    pub fn transport(&self) -> &ProtocolTransport {
        &self.transport
    }

    pub fn export_account_state(&self) -> Result<AccountState> {
        let mut state = self.client.export_account_state()?;
        if let Ok(guard) = self.cookie_cache.lock() {
            if let Some(pair) = guard.as_ref() {
                if state.cookie == pair.base_cookie && !pair.latest_cookie.is_empty() {
                    state.cookie = pair.latest_cookie.clone();
                }
            }
        }
        Ok(state)
    }

    fn record_cookie(&self, base_cookie: Vec<u8>, new_cookie: Vec<u8>) {
        if new_cookie.is_empty() {
            return;
        }
        if let Ok(mut guard) = self.cookie_cache.lock() {
            *guard = Some(CookiePair {
                base_cookie,
                latest_cookie: new_cookie,
            });
        }
    }

    fn cached_short(&self, long_host: &str) -> Option<ShortSession> {
        let now_ms = self.transport.clock.monotonic_ms();
        let guard = self.short_cache.lock().ok()?;
        let cached = guard.as_ref()?;
        if cached.long_host == long_host
            && now_ms.saturating_sub(cached.issued_ms) < SHORT_SESSION_TTL_MS
        {
            Some(cached.session.clone())
        } else {
            None
        }
    }

    fn store_short(&self, long_host: &str, session: ShortSession) {
        let issued_ms = self.transport.clock.monotonic_ms();
        if let Ok(mut guard) = self.short_cache.lock() {
            *guard = Some(CachedShort {
                long_host: long_host.to_owned(),
                session,
                issued_ms,
            });
        }
    }

    async fn ensure_short_session(&self, long_host: &str) -> Result<ShortSession> {
        if let Some(cached) = self.cached_short(long_host) {
            return Ok(cached);
        }
        let session = AsyncSession::connect(
            long_host,
            self.timeout,
            MAX_MESSAGE_BYTES,
            &*self.transport.streams,
            self.transport.clock.clone(),
        )
        .await
        .context("MMTLS short-link ticket bootstrap failed")?;
        let short = session.short.clone();
        let _ = session.close().await;
        self.store_short(long_host, short.clone());
        Ok(short)
    }

    /// Execute one authenticated short-link CGI with a pre-submit guard.
    ///
    /// Any failure before `short_exchange_async` is tagged with
    /// [`NativeRequestNotSubmitted`] so callers know nothing reached the wire.
    /// Once handed to transport, errors are never retried automatically.
    pub async fn call_cgi_guarded<ReqFn, DecFn, GuardFn, T>(
        &self,
        build_request: ReqFn,
        decode_response: DecFn,
        before_submit: GuardFn,
    ) -> Result<T>
    where
        ReqFn: FnOnce(&AccountState) -> Result<(u16, Cow<'static, str>, Vec<u8>)>,
        DecFn: FnOnce(&AccountState, &[u8]) -> Result<T>,
        GuardFn: FnOnce() -> Result<()>,
    {
        let lease = self.client.account_lease().map_err(ensure_not_submitted)?;
        ensure!(
            lease.current(),
            anyhow!(NativeRequestNotSubmitted).context("Account lease is no longer current")
        );

        let state = self.export_account_state().map_err(ensure_not_submitted)?;
        let base_cookie = self
            .client
            .export_account_state()
            .map(|s| s.cookie.clone())
            .unwrap_or_else(|_| state.cookie.clone());

        let (cgi_id, path, plain_req) = build_request(&state).map_err(ensure_not_submitted)?;
        let packet = AuthenticatedPacket::prepare(&state, cgi_id, &plain_req)
            .map_err(ensure_not_submitted)?;

        let short = self
            .ensure_short_session(&state.long_host)
            .await
            .map_err(ensure_not_submitted)?;

        ensure!(
            lease.current(),
            anyhow!(NativeRequestNotSubmitted).context("Account lease revoked before submit")
        );
        before_submit().map_err(ensure_not_submitted)?;

        let raw_reply = short_exchange_async(
            &short,
            &state.short_host,
            &path,
            &packet.packet,
            self.timeout,
            &*self.transport.http,
            &*self.transport.clock,
        )
        .await?;

        let (plain_reply, new_cookie) = packet.decode_verified_transport_reply(&raw_reply)?;
        self.record_cookie(base_cookie, new_cookie);
        decode_response(&state, &plain_reply)
    }

    /// Run an upstream `NativeClient` operation with a pre-submit guard and
    /// lease check, preserving `NativeRequestNotSubmitted` semantics.
    pub async fn run_guarded<GuardFn, Fut, T>(
        &self,
        before_submit: GuardFn,
        op: impl FnOnce(Arc<NativeClient>) -> Fut,
    ) -> Result<T>
    where
        GuardFn: FnOnce() -> Result<()>,
        Fut: Future<Output = Result<T>>,
    {
        let lease = self.client.account_lease().map_err(ensure_not_submitted)?;
        ensure!(
            lease.current(),
            anyhow!(NativeRequestNotSubmitted).context("Account lease is no longer current")
        );
        before_submit().map_err(ensure_not_submitted)?;
        op(self.client.clone()).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extension_service_rejected_maps_session_codes() {
        assert!(ExtensionServiceRejected::check(ExtensionService::Moments, 0).is_ok());

        let err = ExtensionServiceRejected::check(ExtensionService::Payments, -13).unwrap_err();
        assert!(is_session_rejected_any(&err));
        assert_eq!(
            ExtensionServiceRejected::find(&err),
            Some(ExtensionServiceRejected::new(
                ExtensionService::Payments,
                -13
            ))
        );

        let non_session =
            ExtensionServiceRejected::check(ExtensionService::Favorites, -1).unwrap_err();
        assert!(!is_session_rejected_any(&non_session));
    }

    #[test]
    fn ensure_not_submitted_tags_errors() {
        let tagged = ensure_not_submitted(anyhow!("lease gone"));
        assert!(is_not_submitted(&tagged));
        assert!(!is_not_submitted(&anyhow!("transport failed")));
    }
}
