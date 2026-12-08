//! Bounded TCP for the native client. Static integrator profiles retain their
//! exact endpoints. Phone login routes are learned from saved authorization or
//! authenticated protocol redirects and use OS DNS, including VPN/Fake-IP
//! addresses. External media keeps its separate request and integrity checks.

use crate::stickers::{trace_phase, TraceCause, TraceStage};
use std::{
    collections::{BTreeMap, BTreeSet},
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::timeout,
};
use wechat_ext_compat::media_ext::{validate_tp_media_endpoint, TP_CHUNK_BYTES, TP_USER_AGENT};
use wechat_protocol::media::{validate_tp_auth_key, CdnClient, CdnConfig, TP_MEDIA_HOSTS};
use wechat_protocol::transport::{
    AsyncByteStream, HttpBodySink, HttpMethod, HttpOverStream, HttpRequest, HttpResponse,
    HttpResponseHead, HttpTransport, ProtocolTransport, ReadOutcome, StreamTransport, SystemClock,
    TransportError, TransportFuture,
};

const MAX_CALL: Duration = Duration::from_secs(60);
const MAX_IO: usize = wechat_protocol::MAX_MESSAGE_BYTES;
const CHECK_TIMEOUT: Duration = Duration::from_millis(800);
const CHECK_PATH: &str = "/health";
const ROUTE_DNS_LIMIT: Duration = Duration::from_secs(3);
const ROUTE_CONNECT_LIMIT: Duration = Duration::from_secs(4);
const ROUTE_RECHECK: Duration = Duration::from_secs(12);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EndpointError {
    InvalidRule,
    NotApproved,
}

impl std::fmt::Display for EndpointError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidRule => f.write_str("Invalid approved TCP endpoint"),
            Self::NotApproved => f.write_str("TCP destination is not approved"),
        }
    }
}
impl std::error::Error for EndpointError {}

/// Fixed reasons for a rejected authenticated login route. No hostname,
/// DNS answer, or credential is retained in the diagnostic.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PhoneRegionBlock {
    Host,
    DnsAddress,
    Capacity,
}

impl PhoneRegionBlock {
    pub(crate) fn diagnostic(self) -> &'static str {
        match self {
            Self::Host => "HOST",
            Self::DnsAddress => "DNS-ADDRESS",
            Self::Capacity => "LIMIT",
        }
    }

    fn error(self) -> anyhow::Error {
        anyhow::Error::new(EndpointError::NotApproved).context(self)
    }
}

impl std::fmt::Display for PhoneRegionBlock {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.diagnostic())
    }
}

fn canonical_host(value: &str) -> Option<String> {
    let name = value.trim();
    if name.is_empty() || name != value || !name.is_ascii() || name.len() > 253 {
        return None;
    }
    let unbracketed = name
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(name);
    if let Ok(addr) = unbracketed.parse::<IpAddr>() {
        return Some(addr.to_string());
    }
    if name.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-')
    }) {
        return Some(name.to_ascii_lowercase());
    }
    None
}

type EndpointMap = BTreeMap<(String, u16), SocketAddr>;

/// Exact host/port/address policy shared by short and long links. Phone direct
/// owners can add bounded pins after the protocol authenticates a redirect.
#[derive(Clone)]
pub struct ApprovedTcp {
    endpoints: Arc<EndpointMap>,
    phone_regions: Option<Arc<PhoneRegions>>,
}

struct PhoneRegions {
    owner_open: Arc<AtomicBool>,
    pins: Mutex<EndpointMap>,
    recovery: Mutex<BTreeMap<(String, u16), Recovery>>,
}

struct Recovery {
    checked: Instant,
    replacement: Option<SocketAddr>,
}

async fn resolve_public_route(
    host: String,
    port: u16,
    wait: Duration,
) -> anyhow::Result<Vec<SocketAddr>> {
    match timeout(
        wait.min(ROUTE_DNS_LIMIT),
        tokio::net::lookup_host((host.as_str(), port)),
    )
    .await
    {
        Err(_) => {
            trace_phase(TraceStage::Dns, TraceCause::Timeout, 0);
            Err(TransportError::Timeout.into())
        }
        Ok(Err(_)) => {
            trace_phase(TraceStage::Dns, TraceCause::LookupFailed, 0);
            Err(TransportError::Disconnected.into())
        }
        Ok(Ok(results)) => {
            trace_phase(TraceStage::Dns, TraceCause::Ok, 0);
            Ok(results.take(33).collect())
        }
    }
}

impl PhoneRegions {
    fn check_owner(&self) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.owner_open.load(Ordering::Acquire),
            TransportError::Disconnected
        );
        Ok(())
    }

    fn route(&self, host: &str, previous: SocketAddr) -> SocketAddr {
        self.recovery
            .lock()
            .ok()
            .and_then(|routes| {
                routes
                    .get(&(host.into(), previous.port()))
                    .and_then(|route| route.replacement)
            })
            .unwrap_or(previous)
    }

    fn has_recovery_entry(&self, host: &str, port: u16) -> bool {
        self.recovery
            .lock()
            .ok()
            .is_some_and(|routes| routes.contains_key(&(host.into(), port)))
    }

    fn record_initial_route(&self, host: &str, address: SocketAddr) {
        if let Ok(mut routes) = self.recovery.lock() {
            if self.check_owner().is_ok() && routes.len() < 32 {
                routes.insert(
                    (host.into(), address.port()),
                    Recovery {
                        checked: Instant::now(),
                        replacement: Some(address),
                    },
                );
            }
        }
    }

    fn remember(&self, host: &str, address: SocketAddr) {
        if let Ok(mut routes) = self.recovery.lock() {
            if let Some(route) = routes.get_mut(&(host.into(), address.port())) {
                if self.check_owner().is_ok() {
                    route.replacement = Some(address);
                }
            }
        }
    }

    async fn replacement<F, R>(
        &self,
        host: &str,
        previous: SocketAddr,
        wait: Duration,
        allows: impl Fn(SocketAddr) -> bool,
        resolve: F,
    ) -> anyhow::Result<Option<SocketAddr>>
    where
        F: FnOnce(String, u16, Duration) -> R,
        R: std::future::Future<Output = anyhow::Result<Vec<SocketAddr>>>,
    {
        self.check_owner()?;
        let port = previous.port();
        let now = Instant::now();
        {
            let mut routes = self
                .recovery
                .lock()
                .map_err(|_| EndpointError::InvalidRule)?;
            let key = (host.into(), port);
            if let Some(route) = routes.get_mut(&key) {
                if now.duration_since(route.checked) < ROUTE_RECHECK {
                    return Ok(None);
                }
                route.checked = now;
            } else {
                // Only callers that already verified the exact route reach here.
                if routes.len() >= 32 {
                    return Ok(None);
                }
                routes.insert(
                    key,
                    Recovery {
                        checked: now,
                        replacement: None,
                    },
                );
            }
        }
        let answers = resolve(host.into(), port, wait).await?;
        self.check_owner()?;
        anyhow::ensure!(
            (1..=32).contains(&answers.len()) && answers.iter().copied().all(allows),
            EndpointError::NotApproved
        );
        Ok(answers.into_iter().find(|&address| address != previous))
    }
}

/// Socket usability only, not a public-IP policy. These addresses belong
/// to an account-bound login host validated by the shared native protocol.
pub(crate) fn usable_login_address(address: SocketAddr, port: u16) -> bool {
    address.port() == port
        && port != 0
        && !address.ip().is_unspecified()
        && !address.ip().is_multicast()
        && address.ip() != IpAddr::V4(Ipv4Addr::BROADCAST)
}

pub(crate) fn valid_public_pin(host: &str, address: SocketAddr, port: u16) -> bool {
    address.port() == port
        && !matches!(address, SocketAddr::V6(ip) if ip.scope_id() != 0)
        && wechat_ext_compat::media_ext::validate_pinned_link_thumbnail(
            &format!("https://{host}/"),
            SocketAddr::new(address.ip(), 443),
        )
        .is_ok()
}

// Both sticker routes validate the exact CDN URL before calling this.
// System DNS can map that name into a VPN's 198.18.0.0/15 pool. Keep
// the same name in the request, and require the route's original port.
fn sticker_pin(host: &str, address: SocketAddr, port: u16) -> bool {
    address.port() == port
        && (matches!(address.ip(), IpAddr::V4(ip) if matches!(ip.octets(), [198, 18 | 19, _, _]))
            || valid_public_pin(host, address, port))
}

async fn phone_region_pin<F, R>(
    host: &str,
    needed: bool,
    resolve: &F,
) -> anyhow::Result<Option<SocketAddr>>
where
    F: Fn(String) -> R + Sync,
    R: std::future::Future<Output = anyhow::Result<Vec<SocketAddr>>> + Send,
{
    if !needed {
        return Ok(None);
    }
    let answers = resolve(host.into()).await?;
    anyhow::ensure!(
        (1..=32).contains(&answers.len())
            && answers
                .iter()
                .all(|answer| usable_login_address(*answer, 80)),
        PhoneRegionBlock::DnsAddress.error()
    );
    Ok(Some(answers[0]))
}

impl ApprovedTcp {
    /// A rule binds one host to one expressly approved address at that port.
    /// The builder does not access the network.
    pub fn new(
        rules: impl IntoIterator<Item = (String, SocketAddr)>,
    ) -> Result<Self, EndpointError> {
        let mut endpoints = BTreeMap::new();
        for (host, address) in rules {
            let key = canonical_host(&host).ok_or(EndpointError::InvalidRule)?;
            if endpoints.len() == 64
                || address.port() == 0
                || address.ip().is_unspecified()
                || address.ip().is_multicast()
                || address.ip() == IpAddr::V4(Ipv4Addr::BROADCAST)
                || key
                    .parse::<IpAddr>()
                    .is_ok_and(|literal| literal != address.ip())
                || endpoints.insert((key, address.port()), address).is_some()
            {
                return Err(EndpointError::InvalidRule);
            }
        }
        if endpoints.is_empty() {
            return Err(EndpointError::InvalidRule);
        }
        Ok(Self {
            endpoints: Arc::new(endpoints),
            phone_regions: None,
        })
    }

    pub(crate) fn with_phone_regions(mut self, owner_open: Arc<AtomicBool>) -> Self {
        self.phone_regions = Some(Arc::new(PhoneRegions {
            owner_open,
            pins: Mutex::new(BTreeMap::new()),
            recovery: Mutex::new(BTreeMap::new()),
        }));
        self
    }

    async fn prepare_phone_regions<F, R>(
        &self,
        long: &str,
        short: &str,
        resolve: F,
    ) -> anyhow::Result<()>
    where
        F: Fn(String) -> R + Sync + Send,
        R: std::future::Future<Output = anyhow::Result<Vec<SocketAddr>>> + Send,
    {
        let Some(regions) = &self.phone_regions else {
            return Ok(());
        };
        anyhow::ensure!(
            regions.owner_open.load(Ordering::Acquire),
            TransportError::Disconnected
        );
        // Use the shared protocol's host syntax/identity validation rather
        // than another iOS-specific domain allowlist.
        for host in [long, short] {
            wechat_protocol::mmtls::validate_host(host)
                .map_err(|_| PhoneRegionBlock::Host.error())?;
        }
        let (long_pin, short_pin) = tokio::try_join!(
            phone_region_pin(long, !self.permits(long, 80), &resolve),
            phone_region_pin(short, !self.permits(short, 80), &resolve),
        )?;
        let mut pins = regions
            .pins
            .lock()
            .map_err(|_| EndpointError::InvalidRule)?;
        anyhow::ensure!(
            regions.owner_open.load(Ordering::Acquire),
            TransportError::Disconnected
        );
        let mut next = pins.clone();
        for (host, pin) in [(long, long_pin), (short, short_pin)] {
            if let Some(address) = pin {
                next.entry((host.into(), 80)).or_insert(address);
            }
        }
        // Bound memory, not the number of region changes to a fixed pair.
        anyhow::ensure!(next.len() <= 32, PhoneRegionBlock::Capacity.error());
        *pins = next;
        Ok(())
    }

    fn resolve(&self, host: &str, port: u16) -> Result<SocketAddr, EndpointError> {
        let key = canonical_host(host).ok_or(EndpointError::NotApproved)?;
        let key = (key, port);
        if let Some(regions) = &self.phone_regions {
            if !regions.owner_open.load(Ordering::Acquire) {
                return Err(EndpointError::NotApproved);
            }
            if port == 80 {
                if let Some(address) = regions
                    .pins
                    .lock()
                    .map_err(|_| EndpointError::InvalidRule)?
                    .get(&key)
                {
                    return Ok(*address);
                }
            }
        }
        self.endpoints
            .get(&key)
            .copied()
            .ok_or(EndpointError::NotApproved)
    }

    pub fn permits(&self, host: &str, port: u16) -> bool {
        self.resolve(host, port).is_ok()
    }

    pub(crate) fn without_host(&self, name: &str) -> Self {
        Self {
            endpoints: Arc::new(
                self.endpoints
                    .iter()
                    .filter(|((host, _), _)| host != name)
                    .map(|(key, address)| (key.clone(), *address))
                    .collect(),
            ),
            phone_regions: None,
        }
    }

    pub(crate) fn permits_avatar(&self) -> bool {
        self.endpoints.iter().any(|((host, port), address)| {
            *port == 443
                && wechat_ext_compat::media_ext::AVATAR_HOSTS.contains(&host.as_str())
                && wechat_protocol::media::validate_avatar_url(&format!("https://{host}/"))
                    .is_ok_and(|url| {
                        wechat_ext_compat::media_ext::validate_avatar_endpoint(&url, *address)
                            .is_ok()
                    })
        })
    }

    pub(crate) fn channels_covers(
        &self,
        hosts: &[String],
        short: &str,
        long: &str,
    ) -> Result<ChannelsCoverHttp, EndpointError> {
        if hosts.len() > 16 {
            return Err(EndpointError::InvalidRule);
        }
        let mut endpoints = BTreeMap::new();
        for host in hosts {
            let name = canonical_host(host).ok_or(EndpointError::InvalidRule)?;
            if !name.contains('.')
                || name.parse::<IpAddr>().is_ok()
                || name.eq_ignore_ascii_case(short)
                || name.eq_ignore_ascii_case(long)
                || TP_MEDIA_HOSTS.contains(&name.as_str())
            {
                return Err(EndpointError::InvalidRule);
            }
            let address = self.resolve(&name, 443)?;
            wechat_ext_compat::media_ext::validate_pinned_link_thumbnail(
                &format!("https://{name}/"),
                address,
            )
            .map_err(|_| EndpointError::InvalidRule)?;
            if endpoints.insert(name, address).is_some() {
                return Err(EndpointError::InvalidRule);
            }
        }
        Ok(ChannelsCoverHttp {
            endpoints,
            phone: self.phone_regions.clone(),
        })
    }

    /// Retain the upstream short-link transport; TLS is separately routed
    /// only for supported media reads on explicitly bound destinations.
    pub fn protocol(self) -> ProtocolTransport {
        let clock = Arc::new(SystemClock::new());
        let streams = Arc::new(self.clone());
        let http = MediaHttp {
            tcp: self,
            plain: HttpOverStream::new(streams.clone(), clock.clone()),
        };
        ProtocolTransport::new(streams, Arc::new(http), clock)
    }
}

/// Independent from the account/video transport: this permits only image
/// reads from purpose-approved host pins and accepts no caller headers.
#[derive(Default)]
pub(crate) struct ChannelsCoverHttp {
    endpoints: BTreeMap<String, SocketAddr>,
    phone: Option<Arc<PhoneRegions>>,
}

// Legacy profile identifiers; there is no external request handler.
pub(crate) const DEEPSEEK_SUMMARY_HOST: &str = "api.deepseek.com";
pub(crate) const DEEPSEEK_SUMMARY_URL: &str = "https://api.deepseek.com/chat/completions";

impl ChannelsCoverHttp {
    pub(crate) fn use_direct_recovery(&mut self, tcp: &ApprovedTcp) {
        self.phone = tcp.phone_regions.clone();
    }

    fn target(&self, value: &str) -> anyhow::Result<(reqwest::Url, SocketAddr)> {
        let url = wechat_protocol::media::validate_link_thumbnail_url(value)?;
        let host = url.host_str().ok_or(EndpointError::NotApproved)?;
        let address = *self.endpoints.get(host).ok_or(EndpointError::NotApproved)?;
        wechat_ext_compat::media_ext::validate_pinned_link_thumbnail(value, address)?;
        Ok((url, address))
    }

    pub(crate) fn permits(&self, value: &str) -> bool {
        self.target(value).is_ok()
    }

    fn request_target(&self, request: &HttpRequest) -> anyhow::Result<SocketAddr> {
        anyhow::ensure!(
            matches!(request.method, HttpMethod::Get)
                && request.body.is_empty()
                && request.headers.len() == 1
                && request.headers[0].0.eq_ignore_ascii_case("Accept-Encoding")
                && request.headers[0].1 == "identity",
            "Cover request refused"
        );
        Ok(self.target(request.url.as_str())?.1)
    }
}

impl HttpTransport for ChannelsCoverHttp {
    fn send<'a>(
        &'a self,
        request: HttpRequest,
    ) -> TransportFuture<'a, anyhow::Result<HttpResponse>> {
        Box::pin(async move {
            let address = self.request_target(&request)?;
            let host = request.url.host_str().ok_or(EndpointError::NotApproved)?;
            let reply = media_get(
                &request,
                host,
                address,
                MediaResponse::Full(crate::channels_playback::MAX_COVER_SOURCE),
                self.phone.as_deref(),
            )
            .await?;
            if reply.status == 200 {
                anyhow::ensure!(
                    crate::pictures::valid_channels_cover_source(&reply.body),
                    "Invalid cover image"
                );
            }
            Ok(reply)
        })
    }
}

/// A CDN capability never expands the account, avatar, Webhook, or model
/// transport. Its destinations come from one authenticated config reply.
pub(crate) struct BoundCdn {
    client: CdnClient,
    pub(crate) http: Arc<dyn HttpTransport>,
}

impl std::ops::Deref for BoundCdn {
    type Target = CdnClient;
    fn deref(&self) -> &Self::Target {
        &self.client
    }
}

pub(crate) type CdnFence = Arc<dyn Fn() -> bool + Send + Sync>;

pub(crate) fn bind_cdn(
    config: CdnConfig,
    timeout: Duration,
    transport: &ProtocolTransport,
    scope: Option<CdnFence>,
) -> anyhow::Result<BoundCdn> {
    let http = match scope {
        Some(current) => Arc::new(AuthenticatedCdnHttp::new(&config, transport, current)?)
            as Arc<dyn HttpTransport>,
        None => transport.http.clone(), // Integrator profiles keep their exact static pins.
    };
    Ok(BoundCdn {
        client: CdnClient::new(config, timeout)?,
        http,
    })
}

pub(crate) fn bind_sns_cdn_streams(
    config: &CdnConfig,
    transport: &ProtocolTransport,
    scope: Option<CdnFence>,
) -> anyhow::Result<Arc<dyn StreamTransport>> {
    match scope {
        Some(current) => {
            config.validate()?;
            let rules = config.server_ips.iter().copied().collect::<BTreeSet<_>>();
            let routes = ApprovedTcp::new(
                rules
                    .into_iter()
                    .map(|ip| (ip.to_string(), (ip, 443).into())),
            )?;
            Ok(Arc::new(AuthenticatedSnsCdnStreams { routes, current }))
        }
        None => Ok(transport.streams.clone()),
    }
}

struct AuthenticatedSnsCdnStreams {
    routes: ApprovedTcp,
    current: CdnFence,
}

impl StreamTransport for AuthenticatedSnsCdnStreams {
    fn connect<'a>(
        &'a self,
        host: &'a str,
        port: u16,
        timeout: Duration,
    ) -> TransportFuture<'a, anyhow::Result<Box<dyn AsyncByteStream>>> {
        Box::pin(async move {
            anyhow::ensure!(
                (self.current)() && port == 443 && self.routes.permits(host, 443),
                EndpointError::NotApproved
            );
            let stream = self.routes.connect(host, 443, timeout).await?;
            anyhow::ensure!((self.current)(), EndpointError::NotApproved);
            Ok(stream)
        })
    }
}

struct AuthenticatedCdnHttp {
    uin: u64,
    routes: ApprovedTcp,
    wire: HttpOverStream<ApprovedTcp>,
    current: CdnFence,
}

impl AuthenticatedCdnHttp {
    fn new(
        config: &CdnConfig,
        transport: &ProtocolTransport,
        current: CdnFence,
    ) -> anyhow::Result<Self> {
        config.validate()?; // Existing upstream public IPv4 and credential checks.
        let rules = config.server_ips.iter().copied().collect::<BTreeSet<_>>();
        let routes = ApprovedTcp::new(
            rules
                .into_iter()
                .map(|ip| (ip.to_string(), (ip, 443).into())),
        )?;
        Ok(Self {
            uin: config.uin,
            wire: HttpOverStream::new(routes.clone(), transport.clock.clone()),
            routes,
            current,
        })
    }

    fn admits(&self, request: &HttpRequest) -> bool {
        let url = &request.url;
        let Some(host) = url.host_str() else {
            return false;
        };
        if !(self.current)()
            || !matches!(request.method, HttpMethod::Post)
            || url.scheme() != "http"
            || url.port() != Some(443)
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
            || !self.routes.permits(host, 443)
        {
            return false;
        }
        let path = url.path();
        if matches!(
            path,
            "/download" | "/downloadbig" | "/downloadstorage" | "/uploadv3"
        ) {
            return true;
        }
        let mut pieces = path.strip_prefix("/cdn/").unwrap_or("").split('/');
        let own = self.uin.to_string();
        matches!(pieces.next(), Some(account) if account == own)
            && pieces.next().is_some_and(|value| {
                value
                    .parse::<u32>()
                    .is_ok_and(|seq| seq != 0 && seq.to_string() == value)
            })
            && matches!(pieces.next(), Some("4" | "5" | "7"))
            && matches!(
                pieces.next(),
                Some("apply" | "uploadblock" | "fin" | "complete")
            )
            && pieces.next().is_none()
    }
}

impl HttpTransport for AuthenticatedCdnHttp {
    fn send<'a>(
        &'a self,
        request: HttpRequest,
    ) -> TransportFuture<'a, anyhow::Result<HttpResponse>> {
        Box::pin(async move {
            anyhow::ensure!(self.admits(&request), EndpointError::NotApproved);
            let reply = self.wire.send(request).await?;
            anyhow::ensure!((self.current)(), EndpointError::NotApproved);
            Ok(reply)
        })
    }
}

struct MediaHttp {
    tcp: ApprovedTcp,
    plain: HttpOverStream<Arc<ApprovedTcp>>,
}

fn admit_moments_addresses(
    host: &str,
    answers: impl IntoIterator<Item = SocketAddr>,
) -> Vec<SocketAddr> {
    let mut addresses = Vec::new();
    for address in answers {
        if sticker_pin(host, address, 443) && !addresses.contains(&address) {
            addresses.push(address);
            if addresses.len() == 32 {
                break;
            }
        }
    }
    addresses
}

/// Read a locator already bound to an authenticated Moments object. No caller
/// headers, cookies, redirects or private/LAN destinations are admitted.
pub(crate) async fn moments_get(
    source: &wechat_ext_moments::MomentMediaSource,
    cap: usize,
    profile: &crate::moments_media::HttpProfile,
) -> Result<Vec<u8>, crate::moments_media::Failure> {
    use crate::moments_media::Failure;
    let url = wechat_ext_moments::media_url(source.url())
        .map_err(|_| Failure::new("media_no_source", "url"))?;
    let host = url
        .host_str()
        .ok_or_else(|| Failure::new("media_no_source", "url"))?
        .to_owned();
    let failure = |code, stage| {
        let mut f = Failure::new(code, stage);
        f.host = Some(host.clone());
        f
    };
    let wait = Duration::from_secs(30);
    let end = Instant::now() + wait;
    let mut addresses = Vec::new();
    let mut last_route_err = None;
    for (attempt, delay_ms) in [0u64, 200, 500].into_iter().enumerate() {
        if attempt > 0 {
            let now = Instant::now();
            if now >= end {
                break;
            }
            let sleep_for = Duration::from_millis(delay_ms).min(end.saturating_duration_since(now));
            if !sleep_for.is_zero() {
                tokio::time::sleep(sleep_for).await;
            }
        }
        let remaining = end.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            last_route_err.get_or_insert_with(|| failure("media_transport", "dns"));
            break;
        }
        match resolve_public_route(host.clone(), 443, remaining).await {
            Ok(answers) => {
                let admitted = admit_moments_addresses(&host, answers);
                if !admitted.is_empty() {
                    addresses = admitted;
                    break;
                }
                last_route_err = Some(failure("not_approved", "route"));
            }
            Err(_) => {
                last_route_err = Some(failure("media_transport", "dns"));
            }
        }
    }
    if addresses.is_empty() {
        return Err(last_route_err.unwrap_or_else(|| failure("not_approved", "route")));
    }
    static SEQUENCE: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    #[allow(deprecated)]
    let sequence = SEQUENCE
        .fetch_update(Ordering::AcqRel, Ordering::Acquire, |v| v.checked_add(1))
        .map_err(|_| failure("media_limit", "local"))?
        + 1;
    let headers = profile
        .headers(sequence)
        .ok_or_else(|| failure("not_approved", "local"))?;
    let request = HttpRequest {
        method: HttpMethod::Get,
        url,
        headers,
        body: vec![],
        timeout: wait,
        max_response_bytes: cap,
    };
    let open = |address, remaining| {
        open_media_on_pin(
            &request,
            &host,
            address,
            MediaResponse::Full(cap),
            remaining,
            true,
        )
    };
    // Only a failed connection before response headers permits one alternate
    // address from the same already-validated DNS answer. No body/HTTP replay.
    let opened = moments_connect_failover(&addresses, end, open).await;
    let (head, stream) = opened.map_err(|error| {
        let detail = error.downcast_ref::<MediaIoClassification>();
        let (code, stage) = match detail.map(|v| (v.0, v.1)) {
            Some((TraceStage::Tls, TraceCause::Certificate)) => ("media_tls_certificate", "tls"),
            Some((TraceStage::Tls, _)) => ("media_transport", "tls"),
            Some((TraceStage::Tcp | TraceStage::ConnectOrTls, _)) => ("media_transport", "connect"),
            _ => ("media_transport", "headers"),
        };
        failure(code, stage)
    })?;
    if head.status != 200 {
        let mut f = failure("media_http", "http");
        f.http_status = Some(head.status);
        f.cdn_errno = head
            .headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case("x-errno"))
            .and_then(|(_, value)| value.parse().ok());
        return Err(f);
    }
    let (full, prefix) =
        moments_crypto_hints(&head.headers).ok_or_else(|| failure("media_decode", "decode"))?;
    let Some((reply, limit)) = stream else {
        return Err(failure("media_transport", "headers"));
    };
    let mut bytes = Vec::new();
    read_media_body(reply, limit, |chunk| {
        bytes.extend_from_slice(chunk);
        Ok(())
    })
    .await
    .map_err(|error| {
        if error.downcast_ref::<TransportError>() == Some(&TransportError::ResponseTooLarge) {
            failure("media_limit", "limit")
        } else {
            failure("media_transport", "body")
        }
    })?;
    source
        .decode(&mut bytes, full, prefix)
        .map_err(|_| failure("media_decode", "decode"))?;
    Ok(bytes)
}

// Parse only the observed full-buffer/prefix ISAAC flags. No defaults for a
// missing prefix length, no repeated-value ambiguity, and no guessed codec.
// The legacy full-buffer flag takes precedence, as in the native receiver.
fn moments_crypto_hints(headers: &[(String, String)]) -> Option<(bool, Option<usize>)> {
    let integer = |name: &str| -> Option<u32> {
        let mut result = None;
        for (_, value) in headers
            .iter()
            .filter(|(key, _)| key.eq_ignore_ascii_case(name))
        {
            let value = value.trim();
            if value.is_empty() || value.len() > 10 || !value.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            let number = value.parse::<u32>().ok()?;
            if result.is_some_and(|old| old != number) {
                return None;
            }
            result = Some(number);
        }
        Some(result.unwrap_or(0))
    };
    let full = integer("x-enc")?;
    let prefix = integer("x-encflag")?;
    let length = integer("x-enclen")? as usize;
    if full > 1
        || prefix > 1
        || (full == 0 && prefix == 1 && !(1..=crate::moments_media::MAX_BYTES).contains(&length))
    {
        return None;
    }
    Some((full == 1, (full == 0 && prefix == 1).then_some(length)))
}

struct MediaIoClassification(TraceStage, TraceCause);
impl std::fmt::Debug for MediaIoClassification {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("MediaIoClassification")
            .field(&(self.0 as u8))
            .field(&(self.1 as u8))
            .finish()
    }
}
impl std::fmt::Display for MediaIoClassification {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Media I/O failed")
    }
}
impl std::error::Error for MediaIoClassification {}
async fn moments_connect_failover<T, F, D>(
    addresses: &[SocketAddr],
    end: Instant,
    open: F,
) -> anyhow::Result<T>
where
    F: Fn(SocketAddr, Duration) -> D,
    D: std::future::Future<Output = anyhow::Result<T>>,
{
    anyhow::ensure!(
        !addresses.is_empty() && Instant::now() < end,
        TransportError::Timeout
    );
    match open(addresses[0], end.saturating_duration_since(Instant::now())).await {
        Err(error)
            if moments_connect_retry(&error) && addresses.len() > 1 && Instant::now() < end =>
        {
            open(addresses[1], end.saturating_duration_since(Instant::now())).await
        }
        other => other,
    }
}
fn moments_connect_retry(error: &anyhow::Error) -> bool {
    error.downcast_ref::<MediaConnectFailure>().is_some()
        && !error
            .downcast_ref::<MediaIoClassification>()
            .is_some_and(|d| matches!(d.1, TraceCause::Certificate))
}

impl MediaHttp {
    fn avatar_endpoint(&self, request: &HttpRequest) -> anyhow::Result<SocketAddr> {
        anyhow::ensure!(
            matches!(request.method, HttpMethod::Get)
                && request.body.is_empty()
                && request.headers.len() == 1
                && request.headers[0].0.eq_ignore_ascii_case("accept-encoding")
                && request.headers[0].1.eq_ignore_ascii_case("identity"),
            "TLS transport refused avatar request"
        );
        let address = self.tcp.resolve(
            request.url.host_str().ok_or(EndpointError::NotApproved)?,
            443,
        )?;
        wechat_ext_compat::media_ext::validate_avatar_endpoint(&request.url, address)?;
        Ok(address)
    }
    fn channels_endpoint(&self, request: &HttpRequest) -> anyhow::Result<SocketAddr> {
        anyhow::ensure!(
            matches!(request.method, HttpMethod::Get)
                && request.body.is_empty()
                && request.headers.len() == 3
                && request
                    .headers
                    .iter()
                    .filter(|(k, v)| {
                        k.eq_ignore_ascii_case("accept-encoding") && v == "identity"
                    })
                    .count()
                    == 1
                && request
                    .headers
                    .iter()
                    .filter(|(k, v)| {
                        k.eq_ignore_ascii_case("user-agent")
                            && !v.is_empty()
                            && v.len() <= 512
                            && v.bytes().all(|b| b.is_ascii_graphic() || b == b' ')
                    })
                    .count()
                    == 1
                && request
                    .headers
                    .iter()
                    .filter(|(k, v)| {
                        k.eq_ignore_ascii_case("referer") && v == "https://channels.weixin.qq.com/"
                    })
                    .count()
                    == 1,
            "TLS transport refused Channels request"
        );
        let host = request.url.host_str().ok_or(EndpointError::NotApproved)?;
        let address = self.tcp.resolve(host, 443)?;
        wechat_ext_compat::media_ext::validate_channels_video_endpoint(&request.url, address)?;
        Ok(address)
    }

    fn approved_sticker_host(request: &HttpRequest) -> anyhow::Result<&str> {
        wechat_ext_compat::media_ext::validate_ios_sticker_url(request.url.as_str())?;
        let host = request.url.host_str().ok_or(EndpointError::NotApproved)?;
        // Upstream accepts more sticker CDNs, but the iOS bridge only uses this
        // particular host for its numeric sticker download route.
        if host == "vweixinf.tc.qq.com" {
            let numeric_path = request
                .url
                .path()
                .strip_prefix('/')
                .and_then(|path| path.strip_suffix("/stodownload"))
                .and_then(|path| path.split_once('/'))
                .is_some_and(|(region, id)| {
                    [region, id]
                        .into_iter()
                        .all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
                });
            anyhow::ensure!(numeric_path, EndpointError::NotApproved);
        }
        Ok(host)
    }

    fn sticker_request_host(request: &HttpRequest) -> anyhow::Result<&str> {
        anyhow::ensure!(
            request.url.scheme() == "https"
                && matches!(request.method, HttpMethod::Get)
                && request.body.is_empty()
                && request.headers.iter().all(|(k, v)| {
                    k.eq_ignore_ascii_case("accept-encoding") && v.eq_ignore_ascii_case("identity")
                }),
            "TLS transport only serves sticker reads"
        );
        Self::approved_sticker_host(request)
    }

    #[cfg(test)]
    fn sticker_endpoint(&self, request: &HttpRequest) -> anyhow::Result<SocketAddr> {
        Ok(self
            .tcp
            .resolve(Self::sticker_request_host(request)?, 443)?)
    }

    fn upgrade_phone_sticker_url(&self, request: &mut HttpRequest) -> anyhow::Result<()> {
        if request.url.scheme() == "http" && request.url.host_str() == Some("vweixinf.tc.qq.com") {
            // Reject an invalid route before send() can fall through to its
            // general plain transport, even if the host was explicitly pinned.
            Self::approved_sticker_host(request)?;
        }
        if self.tcp.phone_regions.is_some()
            && request.url.scheme() == "http"
            && matches!(request.method, HttpMethod::Get)
            && !request.url.path().starts_with("/mmtls/")
            && Self::approved_sticker_host(request).is_ok()
        {
            request
                .url
                .set_scheme("https")
                .map_err(|()| EndpointError::NotApproved)?;
            Self::sticker_request_host(request)?;
            trace_phase(TraceStage::Route, TraceCause::HttpsUpgrade, 0);
        }
        Ok(())
    }

    fn original_http_sticker_host(request: &HttpRequest) -> anyhow::Result<&str> {
        anyhow::ensure!(
            request.url.scheme() == "http"
                && matches!(request.method, HttpMethod::Get)
                && request.body.is_empty()
                && matches!(request.headers.as_slice(), [(key, value)]
                    if key.eq_ignore_ascii_case("accept-encoding") && value.eq_ignore_ascii_case("identity")),
            EndpointError::NotApproved
        );
        let host = Self::approved_sticker_host(request)?;
        // New upstream hosts may be used over TLS, not via the legacy
        // plaintext retry. Keep the original exact host scope.
        anyhow::ensure!(
            matches!(
                host,
                "wxapp.tc.qq.com" | "snsvideo.c2c.wechat.com" | "vweixinf.tc.qq.com"
            ),
            EndpointError::NotApproved
        );
        Ok(host)
    }

    async fn legacy_sticker_address<F, R>(
        &self,
        request: &HttpRequest,
        current: &crate::stickers::StickerReadFence,
        resolve: F,
    ) -> anyhow::Result<SocketAddr>
    where
        F: FnOnce(String) -> R,
        R: std::future::Future<Output = anyhow::Result<Vec<SocketAddr>>>,
    {
        let host = Self::original_http_sticker_host(request)?;
        let phone = self
            .tcp
            .phone_regions
            .as_ref()
            .ok_or(EndpointError::NotApproved)?;
        phone.check_owner()?;
        anyhow::ensure!(current(), crate::stickers::ReadError::Cancelled);
        // This is a temporary per-request pin; never add it to the general
        // transport or persist it as an account endpoint.
        let answers = resolve(host.into()).await?;
        phone.check_owner()?;
        anyhow::ensure!(current(), crate::stickers::ReadError::Cancelled);
        if !(1..=32).contains(&answers.len())
            || !answers
                .iter()
                .all(|address| sticker_pin(host, *address, 80))
        {
            trace_phase(TraceStage::Route, TraceCause::Blocked, 0);
            anyhow::bail!(EndpointError::NotApproved);
        }
        Ok(answers[0])
    }

    async fn get_legacy_sticker(
        &self,
        request: HttpRequest,
        current: crate::stickers::StickerReadFence,
        deadline: Instant,
    ) -> anyhow::Result<HttpResponse> {
        let host = Self::original_http_sticker_host(&request)?;
        let wait = || deadline.saturating_duration_since(Instant::now());
        anyhow::ensure!(!wait().is_zero(), TransportError::Timeout);
        let remaining = wait();
        let address = self
            .legacy_sticker_address(&request, &current, |host| {
                resolve_public_route(host, 80, remaining)
            })
            .await?;
        let phone = self
            .tcp
            .phone_regions
            .as_ref()
            .ok_or(EndpointError::NotApproved)?;
        let alive = || current() && phone.owner_open.load(Ordering::Acquire);
        anyhow::ensure!(alive(), crate::stickers::ReadError::Cancelled);
        let remaining = wait();
        anyhow::ensure!(!remaining.is_zero(), TransportError::Timeout);
        let client = reqwest::Client::builder()
            .no_proxy()
            .http1_only()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .resolve(host, address)
            .timeout(remaining)
            .connect_timeout(remaining.min(ROUTE_CONNECT_LIMIT))
            .build()
            .map_err(|_| TransportError::Disconnected)?;
        // Exactly the original message URL. No cookies, account authorization,
        // proxy, forwarded response URL or caller-selected headers.
        let response = client
            .get(request.url.clone())
            .header("Accept-Encoding", "identity")
            .header("User-Agent", "Mozilla/5.0")
            .send()
            .await
            .map_err(|error| {
                let (stage, cause) =
                    classify_media_io(&error, error.is_connect(), error.is_timeout());
                trace_phase(stage, cause, 0);
                if error.is_timeout() {
                    TransportError::Timeout
                } else {
                    TransportError::Disconnected
                }
            })?;
        anyhow::ensure!(alive(), crate::stickers::ReadError::Cancelled);
        let (head, stream) = accept_media_response(
            &request,
            address,
            MediaResponse::Full(crate::stickers::MAX_WIRE_DOWNLOAD),
            response,
        )?;
        let mut body = Vec::new();
        if let Some((reply, cap)) = stream {
            read_media_body(reply, cap, |chunk| {
                anyhow::ensure!(alive(), crate::stickers::ReadError::Cancelled);
                body.extend_from_slice(chunk);
                Ok(())
            })
            .await?;
        }
        anyhow::ensure!(alive(), crate::stickers::ReadError::Cancelled);
        Ok(HttpResponse {
            status: head.status,
            headers: head.headers,
            body,
        })
    }

    async fn sticker_address<F, R>(
        &self,
        request: &HttpRequest,
        resolve: F,
    ) -> anyhow::Result<SocketAddr>
    where
        F: FnOnce(String) -> R,
        R: std::future::Future<Output = anyhow::Result<Vec<SocketAddr>>>,
    {
        // Check the full path, method and headers before DNS. This is never
        // a general HTTP fallback, nor does it add a pin to the account.
        let host = Self::sticker_request_host(request)?;
        let Some(phone) = &self.tcp.phone_regions else {
            return Ok(self.tcp.resolve(host, 443)?);
        };
        anyhow::ensure!(
            phone.owner_open.load(Ordering::Acquire),
            TransportError::Disconnected
        );
        if let Ok(pin) = self.tcp.resolve(host, 443) {
            anyhow::ensure!(sticker_pin(host, pin, 443), EndpointError::NotApproved);
            trace_phase(TraceStage::Route, TraceCause::Pinned, 0);
            return Ok(pin);
        }
        let answers = resolve(host.into()).await?;
        anyhow::ensure!(
            phone.owner_open.load(Ordering::Acquire),
            TransportError::Disconnected
        );
        anyhow::ensure!(
            (1..=32).contains(&answers.len())
                && answers.iter().all(|answer| sticker_pin(host, *answer, 443)),
            EndpointError::NotApproved
        );
        // DNS only selects the connection address; TLS still validates the
        // original name and checks the connected peer against this exact pin.
        Ok(answers[0])
    }

    fn tp_endpoint(&self, request: &HttpRequest) -> anyhow::Result<(SocketAddr, MediaResponse)> {
        let header = |name: &str| {
            let mut matches = request
                .headers
                .iter()
                .filter(|(key, _)| key.eq_ignore_ascii_case(name));
            let value = matches.next()?.1.as_str();
            matches.next().is_none().then_some(value)
        };
        anyhow::ensure!(
            matches!(request.method, HttpMethod::Get)
                && request.body.is_empty()
                && request.headers.len() == 4
                && header("accept-encoding") == Some("identity")
                && header("user-agent") == Some(TP_USER_AGENT),
            "TLS transport refused attachment request"
        );
        let invalid = || anyhow::anyhow!("Invalid attachment request headers");
        validate_tp_auth_key(header("authkey").ok_or_else(invalid)?)?;
        let (start, end) = header("range")
            .and_then(|value| value.strip_prefix("bytes="))
            .and_then(|range| range.split_once('-'))
            .filter(|(a, b)| {
                !a.is_empty()
                    && !b.is_empty()
                    && a.bytes().all(|c| c.is_ascii_digit())
                    && b.bytes().all(|c| c.is_ascii_digit())
            })
            .ok_or_else(invalid)?;
        let start: u64 = start.parse().map_err(|_| invalid())?;
        let end: u64 = end.parse().map_err(|_| invalid())?;
        anyhow::ensure!(
            end.checked_sub(start)
                .is_some_and(|span| span < TP_CHUNK_BYTES as u64),
            "Invalid attachment range"
        );
        let address = self.tcp.resolve(
            request.url.host_str().ok_or(EndpointError::NotApproved)?,
            443,
        )?;
        validate_tp_media_endpoint(&request.url, address)?;
        Ok((address, MediaResponse::Tp { first: start == 0 }))
    }
}

impl HttpTransport for MediaHttp {
    fn send<'a>(
        &'a self,
        mut request: HttpRequest,
    ) -> TransportFuture<'a, anyhow::Result<HttpResponse>> {
        let legacy = if self.tcp.phone_regions.is_some()
            && Self::original_http_sticker_host(&request).is_ok()
        {
            crate::stickers::legacy_http_scope().map(|scope| (request.clone(), scope))
        } else {
            None
        };
        let deadline = Instant::now() + request.timeout.min(MAX_CALL);
        if let Err(error) = self.upgrade_phone_sticker_url(&mut request) {
            return Box::pin(async { Err(error) });
        }
        if request.url.scheme() != "https" {
            if request.url.host_str().is_some_and(|host| {
                TP_MEDIA_HOSTS.contains(&host)
                    || wechat_ext_compat::media_ext::AVATAR_HOSTS.contains(&host)
            }) {
                return Box::pin(async { Err(EndpointError::NotApproved.into()) });
            }
            return self.plain.send(request);
        }
        Box::pin(async move {
            let host = request.url.host_str().ok_or(EndpointError::NotApproved)?;
            let (address, response) = if host == "finder.video.qq.com" {
                (
                    self.channels_endpoint(&request)?,
                    MediaResponse::Full(crate::channels_playback::MAX_BYTES),
                )
            } else if TP_MEDIA_HOSTS.contains(&host) {
                self.tp_endpoint(&request)?
            } else if wechat_ext_compat::media_ext::AVATAR_HOSTS.contains(&host) {
                (
                    self.avatar_endpoint(&request)?,
                    MediaResponse::Full(crate::avatars::MAX_SOURCE),
                )
            } else {
                let address = self
                    .sticker_address(&request, |host| {
                        resolve_public_route(host, 443, ROUTE_DNS_LIMIT)
                    })
                    .await
                    .map_err(|error| {
                        if crate::stickers::transport_error(&error)
                            == crate::stickers::ReadError::AddressNotApproved
                        {
                            trace_phase(TraceStage::Route, TraceCause::Blocked, 0);
                        }
                        error
                    })?;
                // Match the upstream CDN client only after the sticker URL
                // and caller headers have been admitted. Never accept a
                // caller-supplied UA or enable redirects.
                request
                    .headers
                    .push(("User-Agent".into(), "Mozilla/5.0".into()));
                let result = media_get(
                    &request,
                    host,
                    address,
                    MediaResponse::StickerHttps,
                    self.tcp.phone_regions.as_deref(),
                )
                .await;
                return complete_sticker_get(result, legacy, deadline, |original, scope, until| {
                    self.get_legacy_sticker(original, scope, until)
                })
                .await;
            };
            media_get(
                &request,
                host,
                address,
                response,
                self.tcp.phone_regions.as_deref(),
            )
            .await
        })
    }

    fn send_streaming<'a>(
        &'a self,
        request: HttpRequest,
        sink: &'a mut dyn HttpBodySink,
    ) -> TransportFuture<'a, anyhow::Result<HttpResponseHead>> {
        Box::pin(async move {
            if request.url.scheme() == "https"
                && request.url.host_str() == Some("finder.video.qq.com")
            {
                let address = self.channels_endpoint(&request)?;
                let (head, stream) = open_media_response(
                    &request,
                    "finder.video.qq.com",
                    address,
                    MediaResponse::Full(crate::channels_playback::MAX_BYTES),
                    self.tcp.phone_regions.as_deref(),
                )
                .await?;
                sink.head(&head)?;
                if let Some((reply, cap)) = stream {
                    read_media_body(reply, cap, |chunk| sink.chunk(chunk)).await?;
                }
                return Ok(head);
            }
            let response = self.send(request).await?;
            let head = HttpResponseHead {
                status: response.status,
                headers: response.headers,
            };
            sink.head(&head)?;
            if !response.body.is_empty() {
                sink.chunk(&response.body)?;
            }
            Ok(head)
        })
    }
}

#[derive(Clone, Copy)]
enum MediaResponse {
    Full(usize),
    StickerHttps,
    Tp { first: bool },
}

impl MediaResponse {
    fn allows_pin(self, host: &str, address: SocketAddr) -> bool {
        match self {
            Self::StickerHttps => sticker_pin(host, address, 443),
            _ => valid_public_pin(host, address, 443),
        }
    }

    fn body_limit(&self, status: u16) -> Option<usize> {
        match (self, status) {
            (Self::Full(cap), 200) => Some(*cap),
            (Self::StickerHttps, 200) => Some(crate::stickers::MAX_WIRE_DOWNLOAD),
            (Self::Tp { .. }, 206) => Some(TP_CHUNK_BYTES),
            // Some servers answer the first range with a complete 200.
            // Only accept that behavior for small files on mobile.
            (Self::Tp { first: true }, 200) => Some(2 * TP_CHUNK_BYTES),
            _ => None,
        }
    }
}

async fn media_get(
    request: &HttpRequest,
    host: &str,
    address: SocketAddr,
    response: MediaResponse,
    phone: Option<&PhoneRegions>,
) -> anyhow::Result<HttpResponse> {
    let (head, stream) = open_media_response(request, host, address, response, phone).await?;
    let mut body = Vec::new();
    if let Some((reply, cap)) = stream {
        read_media_body(reply, cap, |chunk| {
            body.extend_from_slice(chunk);
            Ok(())
        })
        .await?;
    }
    Ok(HttpResponse {
        status: head.status,
        headers: head.headers,
        body,
    })
}

/// The TLS path is never bypassed after an HTTP response, a policy error
/// or an integrity error. The grant is only constructed for original HTTP.
async fn complete_sticker_get<F, Fut>(
    result: anyhow::Result<HttpResponse>,
    legacy: Option<(HttpRequest, crate::stickers::StickerReadFence)>,
    deadline: Instant,
    send: F,
) -> anyhow::Result<HttpResponse>
where
    F: FnOnce(HttpRequest, crate::stickers::StickerReadFence, Instant) -> Fut,
    Fut: std::future::Future<Output = anyhow::Result<HttpResponse>>,
{
    if let (Err(error), Some((request, scope))) = (&result, legacy) {
        if error.downcast_ref::<MediaConnectFailure>().is_some()
            && scope()
            && Instant::now() < deadline
        {
            MediaHttp::original_http_sticker_host(&request)?;
            trace_phase(TraceStage::Route, TraceCause::HttpFallback, 0);
            return send(request, scope, deadline).await;
        }
    }
    result
}

type OpenMedia = (HttpResponseHead, Option<(reqwest::Response, usize)>);

#[derive(Debug)]
struct MediaConnectFailure;

impl std::fmt::Display for MediaConnectFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Media endpoint connection failed before response")
    }
}

async fn recover_media<T, F, D, R, A>(
    phone: &PhoneRegions,
    host: &str,
    saved: SocketAddr,
    wait: Duration,
    response: MediaResponse,
    open: F,
    resolve: R,
) -> anyhow::Result<T>
where
    F: Fn(SocketAddr, Duration) -> D,
    D: std::future::Future<Output = anyhow::Result<T>>,
    R: FnOnce(String, u16, Duration) -> A,
    A: std::future::Future<Output = anyhow::Result<Vec<SocketAddr>>>,
{
    phone.check_owner()?;
    let allows = |address| response.allows_pin(host, address);
    anyhow::ensure!(allows(saved), EndpointError::NotApproved);
    let end = Instant::now() + wait;
    let current = phone.route(host, saved);
    let current = if allows(current) { current } else { saved };
    let failure = match open(current, wait).await {
        Ok(value) => {
            phone.check_owner()?;
            return Ok(value);
        }
        Err(error) if error.downcast_ref::<MediaConnectFailure>().is_some() => error,
        Err(error) => return Err(error),
    };
    let remaining = || end.saturating_duration_since(Instant::now());
    if remaining().is_zero() {
        return Err(failure);
    }
    let replacement = phone
        .replacement(host, current, remaining(), allows, |host, port, wait| {
            trace_phase(TraceStage::DnsRefresh, TraceCause::Retry, 0);
            resolve(host, port, wait)
        })
        .await;
    if replacement.as_ref().err().is_some_and(|error| {
        crate::stickers::transport_error(error) == crate::stickers::ReadError::AddressNotApproved
    }) {
        trace_phase(TraceStage::Route, TraceCause::Blocked, 0);
    }
    let Some(next) = replacement? else {
        return Err(failure);
    };
    trace_phase(TraceStage::ConnectOrTls, TraceCause::Retry, 0);
    let value = open(next, remaining()).await?;
    phone.check_owner()?;
    phone.remember(host, next);
    Ok(value)
}

async fn open_media_response(
    request: &HttpRequest,
    host: &str,
    address: SocketAddr,
    response: MediaResponse,
    phone: Option<&PhoneRegions>,
) -> anyhow::Result<OpenMedia> {
    let wait = request.timeout.min(MAX_CALL);
    if let Some(phone) = phone {
        // Only this GET path can retry, before response/body consumers see
        // anything. It is not used for uploads, webhooks or external sites.
        recover_media(
            phone,
            host,
            address,
            wait,
            response,
            |pin, remaining| open_media_on_pin(request, host, pin, response, remaining, true),
            resolve_public_route,
        )
        .await
    } else {
        open_media_on_pin(request, host, address, response, wait, false).await
    }
}

fn classify_media_io(
    error: &(dyn std::error::Error + 'static),
    connecting: bool,
    timed_out: bool,
) -> (TraceStage, TraceCause) {
    let phase = if connecting {
        TraceStage::ConnectOrTls
    } else {
        TraceStage::Headers
    };
    if timed_out {
        return (phase, TraceCause::Timeout);
    }

    let mut next = Some(error);
    let mut socket = None;
    for _ in 0..12 {
        let Some(cause) = next else {
            break;
        };
        let io = cause.downcast_ref::<std::io::Error>();
        let tls = cause.downcast_ref::<rustls::Error>().or_else(|| {
            io.and_then(std::io::Error::get_ref)
                .and_then(|inner| inner.downcast_ref::<rustls::Error>())
        });
        if let Some(tls) = tls {
            return (
                TraceStage::Tls,
                match tls {
                    rustls::Error::InvalidCertificate(_)
                    | rustls::Error::NoCertificatesPresented => TraceCause::Certificate,
                    _ => TraceCause::Handshake,
                },
            );
        }
        if let Some(io) = io {
            use std::io::ErrorKind::*;
            socket = match io.kind() {
                ConnectionRefused => Some((TraceStage::Tcp, TraceCause::Refused)),
                AddrNotAvailable | NetworkUnreachable | HostUnreachable => {
                    Some((TraceStage::Tcp, TraceCause::Unreachable))
                }
                ConnectionReset | ConnectionAborted | BrokenPipe => {
                    Some((phase, TraceCause::Reset))
                }
                _ => socket,
            };
        }
        next = cause.source();
    }
    socket.unwrap_or((phase, TraceCause::Other))
}

async fn open_media_on_pin(
    request: &HttpRequest,
    host: &str,
    address: SocketAddr,
    response: MediaResponse,
    wait: Duration,
    recover: bool,
) -> anyhow::Result<OpenMedia> {
    anyhow::ensure!(!wait.is_zero(), TransportError::Timeout);
    let mut builder = reqwest::Client::builder()
        .use_rustls_tls()
        .https_only(true)
        .no_proxy()
        .http1_only()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .resolve(host, address)
        .timeout(wait);
    if recover {
        builder = builder.connect_timeout(wait.min(ROUTE_CONNECT_LIMIT));
    }
    let tls = builder.build().map_err(|_| {
        trace_phase(TraceStage::Client, TraceCause::Other, 0);
        TransportError::Disconnected
    })?;
    let mut get = tls.get(request.url.clone());
    if request.headers.is_empty() {
        get = get.header("Accept-Encoding", "identity");
    }
    for (key, value) in &request.headers {
        get = get.header(key, value);
    }
    let reply = get.send().await.map_err(|error| {
        let (stage, cause) = classify_media_io(&error, error.is_connect(), error.is_timeout());
        trace_phase(stage, cause, 0);
        let failure = anyhow::Error::new(if error.is_timeout() {
            TransportError::Timeout
        } else {
            TransportError::Disconnected
        });
        let failure = failure.context(MediaIoClassification(stage, cause));
        if error.is_connect() {
            failure.context(MediaConnectFailure)
        } else {
            failure
        }
    })?;
    accept_media_response(request, address, response, reply)
}

fn media_cdn_errno(headers: &reqwest::header::HeaderMap) -> Option<i32> {
    let mut parsed = None;
    for value in headers.get_all("x-errno") {
        let value = value.to_str().ok()?;
        if value.len() > 11 || value.is_empty() {
            return None;
        }
        let number: i32 = value.parse().ok()?;
        if parsed.is_some_and(|previous| previous != number) {
            return None;
        }
        parsed = Some(number);
    }
    parsed
}

fn accept_media_response(
    request: &HttpRequest,
    address: SocketAddr,
    response: MediaResponse,
    reply: reqwest::Response,
) -> anyhow::Result<OpenMedia> {
    if reply.remote_addr() != Some(address) {
        trace_phase(TraceStage::Route, TraceCause::Blocked, 0);
        anyhow::bail!(EndpointError::NotApproved);
    }
    let status = reply.status().as_u16();
    // Record accepted response headers here, not after its body succeeds.
    trace_phase(TraceStage::Headers, TraceCause::Ok, status);
    // Read no response body from a redirect or failure.
    let Some(limit) = response.body_limit(status) else {
        // Error diagnosis keeps only a bounded integer, never opaque headers,
        // redirect targets, signatures or the error body.
        let errno = media_cdn_errno(reply.headers());
        return Ok((
            HttpResponseHead {
                status,
                headers: errno
                    .map(|v| vec![("x-errno".into(), v.to_string())])
                    .unwrap_or_default(),
            },
            None,
        ));
    };
    let cap = request.max_response_bytes.min(limit);
    if reply.headers().len() > 64 {
        trace_phase(TraceStage::Headers, TraceCause::InvalidHeaders, 0);
        anyhow::bail!("TLS response too many headers");
    }
    if reply.content_length().is_some_and(|len| len > cap as u64) {
        trace_phase(TraceStage::Body, TraceCause::TooLarge, 0);
        anyhow::bail!(TransportError::ResponseTooLarge);
    }
    let mut header_bytes = 0;
    let mut headers = Vec::new();
    for (name, value) in reply.headers() {
        header_bytes += name.as_str().len() + value.as_bytes().len();
        if header_bytes > 32 * 1024 {
            trace_phase(TraceStage::Headers, TraceCause::InvalidHeaders, 0);
            anyhow::bail!("TLS response headers too large");
        }
        let value = value
            .to_str()
            .inspect_err(|_| trace_phase(TraceStage::Headers, TraceCause::InvalidHeaders, 0))?;
        headers.push((name.as_str().to_owned(), value.to_owned()));
    }
    Ok((HttpResponseHead { status, headers }, Some((reply, cap))))
}

// The session FFI runs these downloads on a current-thread runtime. Meter
// only bytes read under the exact download capability; uploads, sync and
// calls on other threads never share it.
thread_local! {
    static MEDIA_DOWNLINK: std::cell::RefCell<Option<Arc<std::sync::atomic::AtomicU64>>> =
        const { std::cell::RefCell::new(None) };
}

pub(crate) fn with_media_downlink<T>(
    counter: &Arc<std::sync::atomic::AtomicU64>,
    read: impl FnOnce() -> T,
) -> T {
    struct Reset(Option<Arc<std::sync::atomic::AtomicU64>>);
    impl Drop for Reset {
        fn drop(&mut self) {
            MEDIA_DOWNLINK.with(|slot| {
                slot.replace(self.0.take());
            });
        }
    }
    let _reset = Reset(MEDIA_DOWNLINK.with(|slot| slot.replace(Some(counter.clone()))));
    read()
}

fn record_media_downlink(bytes: usize) {
    MEDIA_DOWNLINK.with(|slot| {
        if let Some(counter) = slot.borrow().as_ref() {
            counter.fetch_add(bytes as u64, Ordering::Relaxed);
        }
    });
}

async fn read_media_body(
    mut reply: reqwest::Response,
    cap: usize,
    mut accept: impl FnMut(&[u8]) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    let mut received = 0usize;
    trace_phase(TraceStage::Body, TraceCause::Started, 0);
    while let Some(chunk) = reply.chunk().await.map_err(|error| {
        if error.is_timeout() {
            trace_phase(TraceStage::Body, TraceCause::Timeout, 0);
            TransportError::Timeout
        } else {
            trace_phase(TraceStage::Body, TraceCause::ReadFailed, 0);
            TransportError::Disconnected
        }
    })? {
        record_media_downlink(chunk.len());
        if chunk.len() > cap - received {
            trace_phase(TraceStage::Body, TraceCause::TooLarge, 0);
            anyhow::bail!(TransportError::ResponseTooLarge);
        }
        if !chunk.is_empty() {
            accept(&chunk)?;
            received += chunk.len();
        }
    }
    trace_phase(
        TraceStage::Body,
        if received == 0 {
            TraceCause::Empty
        } else {
            TraceCause::Ok
        },
        0,
    );
    Ok(())
}

fn is_fake_ip(address: SocketAddr) -> bool {
    matches!(address.ip(), IpAddr::V4(ip) if matches!(ip.octets(), [198, 18 | 19, _, _]))
}

async fn connect_phone_route<T, F, D, R, A>(
    phone: &PhoneRegions,
    host: &str,
    saved: SocketAddr,
    wait: Duration,
    dial: F,
    resolve: R,
) -> anyhow::Result<T>
where
    F: Fn(SocketAddr, Duration) -> D,
    D: std::future::Future<Output = anyhow::Result<T>>,
    R: FnOnce(String, u16, Duration) -> A,
    A: std::future::Future<Output = anyhow::Result<Vec<SocketAddr>>>,
{
    phone.check_owner()?;
    anyhow::ensure!(usable_login_address(saved, 80), EndpointError::NotApproved);
    let end = Instant::now() + wait;
    let current = phone.route(host, saved);
    if is_fake_ip(current) && !phone.has_recovery_entry(host, current.port()) {
        if let Ok(answers) = resolve(host.into(), current.port(), wait.min(ROUTE_DNS_LIMIT)).await {
            phone.check_owner()?;
            if (1..=32).contains(&answers.len())
                && answers
                    .iter()
                    .copied()
                    .all(|pin| usable_login_address(pin, 80))
            {
                let fresh = answers[0];
                phone.record_initial_route(host, fresh);
                let remaining = end.saturating_duration_since(Instant::now());
                let value = dial(fresh, remaining.min(ROUTE_CONNECT_LIMIT)).await?;
                phone.check_owner()?;
                return Ok(value);
            }
        }
        phone.check_owner()?;
        let remaining = end.saturating_duration_since(Instant::now());
        let value = dial(current, remaining.min(ROUTE_CONNECT_LIMIT)).await?;
        phone.check_owner()?;
        return Ok(value);
    }
    let failure = match dial(current, wait.min(ROUTE_CONNECT_LIMIT)).await {
        Ok(value) => {
            phone.check_owner()?;
            return Ok(value);
        }
        Err(error) => error,
    };
    let remaining = || end.saturating_duration_since(Instant::now());
    if remaining().is_zero() {
        return Err(failure);
    }
    let Some(next) = phone
        .replacement(
            host,
            current,
            remaining(),
            |pin| usable_login_address(pin, 80),
            resolve,
        )
        .await?
    else {
        return Err(failure);
    };
    // No account data has been written on either socket. Never retry a
    // failed write, read, or sent request here.
    let connection = dial(next, remaining().min(ROUTE_CONNECT_LIMIT)).await?;
    phone.check_owner()?;
    phone.remember(host, next);
    Ok(connection)
}

async fn dial_route(address: SocketAddr, wait: Duration) -> anyhow::Result<TcpStream> {
    anyhow::ensure!(!wait.is_zero(), TransportError::Timeout);
    let socket = timeout(wait, TcpStream::connect(address))
        .await
        .map_err(|_| TransportError::Timeout)?
        .map_err(|_| TransportError::Disconnected)?;
    socket
        .set_nodelay(true)
        .map_err(|_| TransportError::Disconnected)?;
    Ok(socket)
}

impl StreamTransport for ApprovedTcp {
    fn connect<'a>(
        &'a self,
        host: &'a str,
        port: u16,
        deadline: Duration,
    ) -> TransportFuture<'a, anyhow::Result<Box<dyn AsyncByteStream>>> {
        Box::pin(async move {
            if self.phone_regions.is_some()
                && port == 80
                && !matches!(host, "long.weixin.qq.com" | "short.weixin.qq.com")
                && self.resolve(host, port).is_err()
            {
                self.prepare_authenticated_region(host, host).await?;
            }
            let address = self.resolve(host, port)?;
            let wait = deadline.min(MAX_CALL);
            let socket = if let Some(phone) = &self.phone_regions {
                let admitted = port == 80
                    && (matches!(host, "long.weixin.qq.com" | "short.weixin.qq.com")
                        || phone
                            .pins
                            .lock()
                            .map_err(|_| EndpointError::InvalidRule)?
                            .contains_key(&(host.into(), port)));
                if admitted {
                    connect_phone_route(
                        phone,
                        host,
                        address,
                        wait,
                        dial_route,
                        resolve_public_route,
                    )
                    .await?
                } else {
                    dial_route(address, wait).await?
                }
            } else {
                dial_route(address, wait).await?
            };
            Ok(Box::new(NativeSocket(Some(socket))) as Box<dyn AsyncByteStream>)
        })
    }
}

impl ApprovedTcp {
    pub(crate) async fn prepare_authenticated_region(
        &self,
        long: &str,
        short: &str,
    ) -> anyhow::Result<()> {
        self.prepare_phone_regions(long, short, |host| async move {
            let answers = timeout(
                Duration::from_secs(4),
                tokio::net::lookup_host((host.as_str(), 80)),
            )
            .await
            .map_err(|_| TransportError::Timeout)?
            .map_err(|_| TransportError::Disconnected)?
            .take(33)
            .collect();
            Ok(answers)
        })
        .await
    }
}

struct NativeSocket(Option<TcpStream>);

impl AsyncByteStream for NativeSocket {
    fn read<'a>(
        &'a mut self,
        buf: &'a mut [u8],
        deadline: Duration,
    ) -> TransportFuture<'a, anyhow::Result<ReadOutcome>> {
        Box::pin(async move {
            anyhow::ensure!(
                !buf.is_empty() && buf.len() <= MAX_IO,
                "Invalid TCP read buffer"
            );
            let socket = self.0.as_mut().ok_or(TransportError::Disconnected)?;
            if deadline.is_zero() {
                return Ok(ReadOutcome::TimedOut);
            }
            // Tokio read is cancellation safe. A timeout can leave the
            // connection available for the next read.
            match timeout(deadline.min(MAX_CALL), socket.read(buf)).await {
                Err(_) => Ok(ReadOutcome::TimedOut),
                Ok(Ok(0)) => {
                    self.0.take();
                    Ok(ReadOutcome::Eof)
                }
                Ok(Ok(count)) => {
                    record_media_downlink(count);
                    Ok(ReadOutcome::Bytes(count))
                }
                Ok(Err(_)) => {
                    self.0.take();
                    Err(TransportError::Disconnected.into())
                }
            }
        })
    }

    fn write_all<'a>(
        &'a mut self,
        buf: &'a [u8],
        deadline: Duration,
    ) -> TransportFuture<'a, anyhow::Result<()>> {
        Box::pin(async move {
            anyhow::ensure!(buf.len() <= MAX_IO, "Invalid TCP write buffer");
            if deadline.is_zero() {
                return Err(TransportError::Timeout.into());
            }
            // Take ownership while writing. Cancellation, timeout, or a write
            // error drops the socket; a partial frame is never reused.
            let mut socket = self.0.take().ok_or(TransportError::Disconnected)?;
            timeout(deadline.min(MAX_CALL), socket.write_all(buf))
                .await
                .map_err(|_| TransportError::Timeout)?
                .map_err(|_| TransportError::Disconnected)?;
            self.0 = Some(socket);
            Ok(())
        })
    }

    fn close(&mut self) -> TransportFuture<'_, anyhow::Result<()>> {
        Box::pin(async move {
            self.0.take();
            Ok(())
        })
    }
}

async fn serve_once(listener: TcpListener, response: &[u8]) -> anyhow::Result<()> {
    let (mut conn, peer) = listener.accept().await?;
    anyhow::ensure!(
        peer.ip().is_loopback(),
        "Unexpected loopback diagnostic peer"
    );
    let mut request = Vec::with_capacity(512);
    let mut chunk = [0_u8; 128];
    while !request.ends_with(b"\r\n\r\n") {
        let count = conn.read(&mut chunk).await?;
        anyhow::ensure!(
            count > 0 && request.len() + count <= 1024,
            "Invalid diagnostic request"
        );
        request.extend_from_slice(&chunk[..count]);
    }
    anyhow::ensure!(
        request.starts_with(b"GET /health HTTP/1.1\r\n"),
        "Wrong diagnostic route"
    );
    conn.write_all(response).await?;
    Ok(())
}

/// Verify the exact TCP + upstream HTTP route over a short-lived local socket.
/// No external DNS, account, network configuration, or WeChat calls are used.
pub fn loopback_check() -> bool {
    if tokio::runtime::Handle::try_current().is_ok() {
        return false;
    }
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return false;
    };
    runtime.block_on(async {
        timeout(CHECK_TIMEOUT, async {
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
            let endpoint = listener.local_addr()?;
            let driver = ApprovedTcp::new([("127.0.0.1".into(), endpoint)])?.protocol();
            let worker = tokio::spawn(serve_once(
                listener,
                b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nOK",
            ));
            let result = driver
                .http
                .send(HttpRequest {
                    method: HttpMethod::Get,
                    url: format!("http://{endpoint}{CHECK_PATH}").parse()?,
                    headers: vec![],
                    body: vec![],
                    timeout: CHECK_TIMEOUT,
                    max_response_bytes: 2,
                })
                .await;
            let reply = match result {
                Ok(reply) => reply,
                Err(error) => {
                    worker.abort();
                    return Err(error);
                }
            };
            worker.await??;
            anyhow::ensure!(
                reply.status == 200 && reply.body == b"OK",
                "Wrong diagnostic response"
            );
            Ok::<(), anyhow::Error>(())
        })
        .await
        .is_ok_and(|result| result.is_ok())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_downlink_counts_only_bytes_inside_the_transfer_scope() {
        let first = Arc::new(std::sync::atomic::AtomicU64::new(0));
        let second = Arc::new(std::sync::atomic::AtomicU64::new(0));
        record_media_downlink(500);
        with_media_downlink(&first, || {
            record_media_downlink(5);
            with_media_downlink(&second, || record_media_downlink(7));
            record_media_downlink(8);
        });
        record_media_downlink(900);
        assert_eq!(first.load(Ordering::Relaxed), 13);
        assert_eq!(second.load(Ordering::Relaxed), 7);
    }

    #[test]
    fn phone_region_routes_are_learned_atomically_only_for_the_exact_authenticated_pair() {
        runtime().block_on(async {
            let initial = ApprovedTcp::new([
                ("long.weixin.qq.com".into(), "1.1.1.1:80".parse().unwrap()),
                ("short.weixin.qq.com".into(), "8.8.8.8:80".parse().unwrap()),
            ])
            .unwrap();
            let owner = Arc::new(AtomicBool::new(true));
            let phone = initial.clone().with_phone_regions(owner.clone());
            let long = "edge-west.login.apac.wechat.com";
            let short = "gateway-v2.cn.weixin.qq.com";
            assert!(!phone.permits(long, 80) && !phone.permits(short, 80));
            let no_dns = |_: String| -> std::future::Ready<anyhow::Result<Vec<SocketAddr>>> {
                panic!("this route must not resolve")
            };
            initial
                .prepare_phone_regions(long, short, no_dns)
                .await
                .unwrap();
            phone
                .prepare_phone_regions("long.weixin.qq.com", "short.weixin.qq.com", no_dns)
                .await
                .unwrap();
            for invalid in [
                "sglong.wechat.com.evil.test",
                "sglong.wechat.com.",
                "edge..wechat.com",
                "sglong.qq.com",
                "wechat.com",
                "127.0.0.1",
                "sglong.wechat.com:80",
                "https://long.weixin.qq.com",
                "fake@edge.wechat.com",
            ] {
                let err = phone
                    .prepare_phone_regions(invalid, short, no_dns)
                    .await
                    .unwrap_err();
                assert_eq!(
                    err.downcast_ref::<EndpointError>(),
                    Some(&EndpointError::NotApproved)
                );
                assert_eq!(
                    err.downcast_ref::<PhoneRegionBlock>(),
                    Some(&PhoneRegionBlock::Host)
                );
            }
            let dns_mixed = |host| async move {
                let mut answers = vec!["8.8.4.4:80".parse().unwrap()];
                if host == short {
                    answers.push("0.0.0.0:80".parse().unwrap());
                }
                Ok(answers)
            };
            let mixed = phone
                .prepare_phone_regions(long, short, dns_mixed)
                .await
                .unwrap_err();
            assert_eq!(
                mixed.downcast_ref::<PhoneRegionBlock>(),
                Some(&PhoneRegionBlock::DnsAddress)
            );
            assert!(!phone.permits(long, 80) && !phone.permits(short, 80));

            let dns = |host| async move {
                Ok(vec![if host == long {
                    "198.18.0.9:80"
                } else {
                    "10.10.0.8:80"
                }
                .parse()
                .unwrap()])
            };
            phone.prepare_phone_regions(long, short, dns).await.unwrap();
            assert_eq!(
                phone.clone().resolve(long, 80).unwrap(),
                "198.18.0.9:80".parse().unwrap()
            );
            assert_eq!(
                phone.resolve(short, 80).unwrap(),
                "10.10.0.8:80".parse().unwrap()
            );
            assert!(!initial.permits(long, 80) && !initial.permits(short, 80));
            assert!(!phone.permits(short, 443) && !phone.permits("hklong.wechat.com", 80));
            phone
                .prepare_phone_regions(long, short, no_dns)
                .await
                .unwrap();

            phone
                .prepare_phone_regions("szlong.weixin.qq.com", "szshort.weixin.qq.com", dns)
                .await
                .unwrap();
            phone
                .prepare_phone_regions("shlong.weixin.qq.com", "shshort.weixin.qq.com", dns)
                .await
                .unwrap();
            assert!(phone.permits("shshort.weixin.qq.com", 80));
            // The per-owner memory bound does not deny the third region.
            assert_eq!(
                phone
                    .phone_regions
                    .as_ref()
                    .unwrap()
                    .pins
                    .lock()
                    .unwrap()
                    .len(),
                6
            );
            owner.store(false, Ordering::Release);
            assert!(!phone.permits(short, 80));
            assert!(phone
                .prepare_phone_regions(long, short, no_dns)
                .await
                .is_err());
        });
    }

    #[test]
    fn phone_region_routes_discard_dns_results_if_owner_closes_during_resolution() {
        runtime().block_on(async {
            let owner = Arc::new(AtomicBool::new(true));
            let tcp =
                ApprovedTcp::new([("long.weixin.qq.com".into(), "8.8.8.8:80".parse().unwrap())])
                    .unwrap()
                    .with_phone_regions(owner.clone());
            let dns = |_: String| {
                let owner = owner.clone();
                async move {
                    owner.store(false, Ordering::Release);
                    Ok(vec!["8.8.4.4:80".parse().unwrap()])
                }
            };
            assert!(tcp
                .prepare_phone_regions("sglong.wechat.com", "sgshort.wechat.com", dns)
                .await
                .is_err());
            assert!(tcp
                .phone_regions
                .as_ref()
                .unwrap()
                .pins
                .lock()
                .unwrap()
                .is_empty());
        });
    }

    #[test]
    fn authenticated_direct_cdn_is_a_revocable_transfer_capability() {
        use std::sync::atomic::{AtomicBool, Ordering};
        let transport =
            ApprovedTcp::new([("service.example".into(), "192.0.2.10:80".parse().unwrap())])
                .unwrap()
                .protocol();
        let account = 1234;
        let config = CdnConfig {
            version: 1,
            uin: account,
            client_version: 1,
            client_os_type: "synthetic".into(),
            auth_key: b"synthetic".to_vec(),
            server_ips: vec![Ipv4Addr::new(8, 8, 8, 8); 2],
            front_id: 0,
            location: None,
        };
        let permitted = Arc::new(AtomicBool::new(true));
        let flag = permitted.clone();
        let live: CdnFence = Arc::new(move || flag.load(Ordering::Acquire));
        let binding = AuthenticatedCdnHttp::new(&config, &transport, live.clone()).unwrap();
        let request = |destination: &str, method| HttpRequest {
            method,
            url: reqwest::Url::parse(destination).unwrap(),
            headers: vec![],
            body: vec![1],
            timeout: Duration::from_secs(1),
            max_response_bytes: 1024,
        };
        let post = |url: &str| request(url, HttpMethod::Post);
        for path in [
            "/download",
            "/downloadbig",
            "/downloadstorage",
            "/uploadv3",
            "/cdn/1234/7/5/apply",
            "/cdn/1234/7/5/uploadblock",
            "/cdn/1234/7/5/fin",
            "/cdn/1234/7/5/complete",
        ] {
            assert!(
                binding.admits(&post(&format!("http://8.8.8.8:443{path}"))),
                "{path}"
            );
        }
        for url in [
            "http://1.1.1.1:443/download",
            "http://service.example:443/download",
            "http://8.8.8.8/download",
            "https://8.8.8.8:443/download",
            "http://user@8.8.8.8:443/download",
            "http://8.8.8.8:443/download?a=1",
            "http://8.8.8.8:443/download#a",
            "http://8.8.8.8:443/mmtls",
            "http://8.8.8.8:443/cdn/9999/7/5/complete",
            "http://8.8.8.8:443/cdn/1234/0/5/apply",
        ] {
            assert!(!binding.admits(&post(url)), "{url}");
        }
        let old = "http://8.8.8.8:443/download";
        assert!(!binding.admits(&request(old, HttpMethod::Get)));
        let mut rotated = config.clone();
        rotated.server_ips = vec!["1.1.1.1".parse().unwrap()];
        let next = AuthenticatedCdnHttp::new(&rotated, &transport, live.clone()).unwrap();
        assert!(!next.admits(&post(old)));
        assert!(!binding.admits(&post("http://1.1.1.1:443/download")));
        for ip in ["127.0.0.1", "192.168.1.1", "169.254.1.1", "100.64.0.1"] {
            rotated.server_ips = vec![ip.parse().unwrap()];
            assert!(AuthenticatedCdnHttp::new(&rotated, &transport, live.clone()).is_err());
        }
        permitted.store(false, Ordering::Release);
        assert!(!binding.admits(&post(old)));

        // Static integrator routes remain the original transport, while the
        // iPhone capability leaves it unchanged.
        let static_ = bind_cdn(config.clone(), Duration::from_secs(1), &transport, None).unwrap();
        let direct = bind_cdn(config, Duration::from_secs(1), &transport, Some(live)).unwrap();
        assert!(Arc::ptr_eq(&static_.http, &transport.http));
        assert!(!Arc::ptr_eq(&direct.http, &transport.http));
    }

    #[test]
    fn pinned_vweixinf_keeps_the_upstream_numeric_sticker_path_check() {
        let ip: SocketAddr = "8.8.8.8:443".parse().unwrap();
        let tcp = ApprovedTcp::new([("vweixinf.tc.qq.com".into(), ip)]).unwrap();
        let http = MediaHttp {
            plain: HttpOverStream::new(Arc::new(tcp.clone()), Arc::new(SystemClock::new())),
            tcp,
        };
        let mut request = HttpRequest {
            method: HttpMethod::Get,
            url: "https://vweixinf.tc.qq.com/251/20304/stodownload?material=synthetic"
                .parse()
                .unwrap(),
            timeout: Duration::from_secs(1),
            max_response_bytes: 32,
            body: vec![],
            headers: vec![("Accept-Encoding".into(), "identity".into())],
        };
        assert_eq!(http.sticker_endpoint(&request).unwrap(), ip);
        request.url.set_path("/251/not-a-number/stodownload");
        assert!(http.sticker_endpoint(&request).is_err());
        request.url.set_path("/251/20304/stodownload");
        request.headers.push(("Cookie".into(), "fixture".into()));
        assert!(http.sticker_endpoint(&request).is_err());
    }

    #[test]
    fn media_trace_splits_typed_socket_and_tls_failures_without_claiming_ambiguous_causes() {
        use std::io::{Error, ErrorKind};
        let refused = Error::new(
            ErrorKind::ConnectionRefused,
            "http://private.invalid/?secret",
        );
        assert!(matches!(
            classify_media_io(&refused, true, false),
            (TraceStage::Tcp, TraceCause::Refused)
        ));
        let certificate = Error::new(
            ErrorKind::InvalidData,
            rustls::Error::InvalidCertificate(rustls::CertificateError::UnknownIssuer),
        );
        assert!(matches!(
            classify_media_io(&certificate, true, false),
            (TraceStage::Tls, TraceCause::Certificate)
        ));
        let opaque = Error::other("opaque connector error");
        assert!(matches!(
            classify_media_io(&opaque, true, false),
            (TraceStage::ConnectOrTls, TraceCause::Other)
        ));
        assert!(matches!(
            classify_media_io(&opaque, false, true),
            (TraceStage::Headers, TraceCause::Timeout)
        ));
    }

    #[test]
    fn ios_channels_cover_requires_its_own_explicit_public_pin() {
        let public: SocketAddr = "8.8.8.8:443".parse().unwrap();
        let tcp = ApprovedTcp::new([
            ("cover.example".into(), public),
            ("account.example".into(), public),
            ("private.example".into(), "10.0.0.1:443".parse().unwrap()),
        ])
        .unwrap();
        assert!(tcp
            .channels_covers(
                &["private.example".into()],
                "account.example",
                "long.example"
            )
            .is_err());
        assert!(tcp
            .channels_covers(
                &["account.example".into()],
                "account.example",
                "long.example"
            )
            .is_err());
        let covers = tcp
            .channels_covers(&["cover.example".into()], "account.example", "long.example")
            .unwrap();
        let mut request = HttpRequest {
            method: HttpMethod::Get,
            url: "https://cover.example/opaque".parse().unwrap(),
            timeout: Duration::from_secs(1),
            max_response_bytes: 1024,
            body: vec![],
            headers: vec![("Accept-Encoding".into(), "identity".into())],
        };
        assert_eq!(covers.request_target(&request).unwrap(), public);
        assert!(!covers.permits("https://account.example/opaque"));
        assert!(!covers.permits("https://cover.example.invalid/opaque"));
        assert!(!covers.permits("http://cover.example/opaque"));
        request.headers.push(("Cookie".into(), "fixture".into()));
        assert!(covers.request_target(&request).is_err());
        assert!(
            MediaResponse::Full(crate::channels_playback::MAX_COVER_SOURCE)
                .body_limit(302)
                .is_none()
        );
        assert!(!crate::pictures::valid_channels_cover_source(b"<html/>"));
        let sanitized =
            crate::pictures::channels_cover_thumbnail(&crate::pictures::fixture_preview().unwrap())
                .unwrap();
        let image = wechat_ext_compat::still_image::inspect_still_image(&sanitized).unwrap();
        assert!(image.width <= 512 && image.height <= 512 && image.frames == 1);
    }

    fn runtime() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
    }

    #[test]
    fn ios_avatar_requires_approved_public_tls_and_no_extra_headers() {
        let host = "wx.qlogo.cn";
        let public = "8.8.8.8:443".parse().unwrap(); // Pure validation; never dialed.
        let driver = |name: &str, address| {
            let tcp = ApprovedTcp::new([(name.into(), address)]).unwrap();
            MediaHttp {
                plain: HttpOverStream::new(Arc::new(tcp.clone()), Arc::new(SystemClock::new())),
                tcp,
            }
        };
        let client = driver(host, public);
        let mut request = HttpRequest {
            method: HttpMethod::Get,
            url: format!("https://{host}/synthetic").parse().unwrap(),
            timeout: Duration::from_secs(1),
            max_response_bytes: usize::MAX,
            body: Vec::new(),
            headers: vec![("Accept-Encoding".into(), "identity".into())],
        };
        assert!(client.tcp.permits_avatar());
        assert_eq!(client.avatar_endpoint(&request).unwrap(), public);
        for blocked in [
            driver("other.example", public),
            driver(host, "10.0.0.1:443".parse().unwrap()),
        ] {
            assert!(!blocked.tcp.permits_avatar());
            assert!(blocked.avatar_endpoint(&request).is_err());
        }
        request.headers.push(("Cookie".into(), "synthetic".into()));
        assert!(client.avatar_endpoint(&request).is_err());
        request.headers.pop();
        request.url.set_scheme("http").unwrap();
        assert!(runtime().block_on(client.send(request)).is_err());
        assert_eq!(
            MediaResponse::Full(crate::avatars::MAX_SOURCE).body_limit(302),
            None
        );
    }

    #[test]
    fn enterprise_attachment_tls_requires_exact_pinned_route_and_bounded_responses() {
        let host = TP_MEDIA_HOSTS[0];
        let pinned: SocketAddr = "8.8.8.8:443".parse().unwrap(); // Never contacted.
        let driver = |host: &str, address| {
            let tcp = ApprovedTcp::new([(host.into(), address)]).unwrap();
            MediaHttp {
                plain: HttpOverStream::new(Arc::new(tcp.clone()), Arc::new(SystemClock::new())),
                tcp,
            }
        };
        let request = || HttpRequest {
            method: HttpMethod::Get,
            url: format!("https://{host}/file").parse().unwrap(),
            timeout: Duration::from_secs(1),
            max_response_bytes: usize::MAX,
            body: Vec::new(),
            headers: vec![
                ("Accept-Encoding".into(), "identity".into()),
                ("User-Agent".into(), TP_USER_AGENT.into()),
                ("authkey".into(), "fixture".into()),
                ("Range".into(), format!("bytes=0-{}", TP_CHUNK_BYTES - 1)),
            ],
        };
        let public = driver(host, pinned);
        let (address, first) = public.tp_endpoint(&request()).unwrap();
        assert_eq!(address, pinned);
        assert_eq!(first.body_limit(206), Some(TP_CHUNK_BYTES));
        assert_eq!(first.body_limit(200), Some(2 * TP_CHUNK_BYTES));
        assert_eq!(first.body_limit(302), None);
        assert_eq!(first.body_limit(403), None);
        let mut later = request();
        later.headers[3].1 = "bytes=524288-524303".into();
        let (_, later) = public.tp_endpoint(&later).unwrap();
        assert_eq!(later.body_limit(206), Some(TP_CHUNK_BYTES));
        assert_eq!(later.body_limit(200), None);
        assert_eq!(MediaResponse::Full(16).body_limit(206), None);

        let mut plain = request();
        plain.url.set_scheme("http").unwrap();
        assert!(runtime().block_on(public.send(plain)).is_err());
        for mutation in 0..5 {
            let mut rejected = request();
            match mutation {
                0 => rejected.method = HttpMethod::Post,
                1 => rejected.headers[2].0 = "Cookie".into(),
                2 => rejected.headers[3].1 = "bytes=0-524288".into(),
                3 => rejected.headers[3] = ("authkey".into(), "duplicate".into()),
                _ => rejected.url.set_fragment(Some("fragment")),
            }
            assert!(public.tp_endpoint(&rejected).is_err());
        }
        assert!(driver("elsewhere.example", pinned)
            .tp_endpoint(&request())
            .is_err());
        assert!(driver(host, "10.0.0.1:443".parse().unwrap())
            .tp_endpoint(&request())
            .is_err());
    }

    #[test]
    fn channels_tls_requires_an_explicit_public_endpoint_and_only_playback_headers() {
        let address: SocketAddr = "8.8.8.8:443".parse().unwrap(); // Never contacted.
        let request = |url: &str| HttpRequest {
            method: HttpMethod::Get,
            url: url.parse().unwrap(),
            timeout: Duration::from_secs(1),
            max_response_bytes: 16,
            body: Vec::new(),
            headers: vec![
                ("Accept-Encoding".into(), "identity".into()),
                ("User-Agent".into(), "synthetic".into()),
                ("Referer".into(), "https://channels.weixin.qq.com/".into()),
            ],
        };
        let driver = |address| {
            let tcp = ApprovedTcp::new([("finder.video.qq.com".into(), address)]).unwrap();
            MediaHttp {
                plain: HttpOverStream::new(Arc::new(tcp.clone()), Arc::new(SystemClock::new())),
                tcp,
            }
        };
        let url = "https://finder.video.qq.com/watch?token=example";
        let public = driver(address);
        assert_eq!(public.channels_endpoint(&request(url)).unwrap(), address);
        for rejected in [
            "http://finder.video.qq.com/watch",
            "https://finder.video.qq.com:444/watch",
            "https://finder.video.qq.com/watch#fragment",
            "https://user@finder.video.qq.com/watch",
            "https://wxapp.tc.qq.com/watch",
        ] {
            assert!(public.channels_endpoint(&request(rejected)).is_err());
        }
        let mut altered = request(url);
        altered.headers.push(("Cookie".into(), "refused".into()));
        assert!(public.channels_endpoint(&altered).is_err());
        assert!(driver("127.0.0.1:443".parse().unwrap())
            .channels_endpoint(&request(url))
            .is_err());
        assert!(driver("8.8.8.8:80".parse().unwrap())
            .channels_endpoint(&request(url))
            .is_err());
        assert!(public.sticker_endpoint(&request(url)).is_err());
    }

    #[test]
    fn sticker_tls_requires_an_explicit_host_and_port_binding() {
        let target: SocketAddr = "192.0.2.19:443".parse().unwrap();
        let tcp = ApprovedTcp::new([
            ("wxapp.tc.qq.com".into(), target),
            ("internal.example".into(), "192.0.2.20:443".parse().unwrap()),
            (
                "snsvideo.c2c.wechat.com".into(),
                "192.0.2.21:80".parse().unwrap(),
            ),
        ])
        .unwrap();
        let http = MediaHttp {
            plain: HttpOverStream::new(Arc::new(tcp.clone()), Arc::new(SystemClock::new())),
            tcp,
        };
        let request = |url: &str| HttpRequest {
            method: HttpMethod::Get,
            url: url.parse().unwrap(),
            headers: vec![("Accept-Encoding".into(), "identity".into())],
            body: vec![],
            timeout: Duration::from_secs(1),
            max_response_bytes: 256,
        };
        assert_eq!(
            http.sticker_endpoint(&request("https://wxapp.tc.qq.com/example"))
                .unwrap(),
            target
        );
        for invalid in [
            "https://internal.example/",
            "https://snsvideo.c2c.wechat.com/example",
            "https://wxapp.tc.qq.com:444/example",
            "https://user@wxapp.tc.qq.com/",
            "http://wxapp.tc.qq.com/",
        ] {
            assert!(
                http.sticker_endpoint(&request(invalid)).is_err(),
                "{invalid}"
            );
        }
        let mut invalid = request("https://wxapp.tc.qq.com/example");
        invalid
            .headers
            .push(("Authorization".into(), "synthetic value".into()));
        assert!(http.sticker_endpoint(&invalid).is_err());
    }

    #[test]
    fn phone_main_route_replaces_stale_pin_once_before_any_protocol_write() {
        let owner = Arc::new(AtomicBool::new(true));
        let tcp = ApprovedTcp::new([("short.weixin.qq.com".into(), "9.9.9.9:80".parse().unwrap())])
            .unwrap()
            .with_phone_regions(owner.clone());
        let phone = tcp.phone_regions.as_deref().unwrap();
        let host = "short.weixin.qq.com";
        let stale = tcp.resolve(host, 80).unwrap();
        let healthy = "198.18.0.42:80".parse().unwrap();
        let calls = std::cell::RefCell::new(Vec::new());
        let dial = |address, _| {
            calls.borrow_mut().push(address);
            std::future::ready(if address == healthy {
                Ok(address)
            } else {
                Err(TransportError::Disconnected.into())
            })
        };
        let rt = runtime();
        assert_eq!(
            rt.block_on(connect_phone_route(
                phone,
                host,
                stale,
                Duration::from_secs(10),
                dial,
                |name, port, _| async move {
                    assert_eq!((name.as_str(), port), (host, 80));
                    Ok(vec![stale, healthy])
                },
            ))
            .unwrap(),
            healthy
        );
        assert_eq!(calls.borrow().as_slice(), &[stale, healthy]);
        assert_eq!(
            tcp.resolve(host, 80).unwrap(),
            stale,
            "do not change stored routing"
        );
        assert_eq!(
            rt.block_on(connect_phone_route(
                phone,
                host,
                stale,
                Duration::from_secs(10),
                dial,
                |_, _, _| async { panic!("healthy pin must not resolve") },
            ))
            .unwrap(),
            healthy
        );
        assert_eq!(calls.borrow().as_slice(), &[stale, healthy, healthy]);
        assert!(rt
            .block_on(connect_phone_route(
                phone,
                host,
                stale,
                Duration::from_secs(10),
                |_, _| async { Err::<(), _>(TransportError::Timeout.into()) },
                |_, _, _| async { panic!("cooldown must avoid re-resolving") },
            ))
            .is_err());
        owner.store(false, Ordering::Release);
        assert!(rt
            .block_on(connect_phone_route(
                phone,
                host,
                stale,
                Duration::from_secs(10),
                |_, _| std::future::ready(Err::<(), _>(anyhow::anyhow!("revoked owner dialed"))),
                |_, _, _| async { panic!("revoked owner must not resolve") },
            ))
            .is_err());
    }

    #[test]
    fn phone_main_route_resolves_stale_fake_ip_before_dialing() {
        let owner = Arc::new(AtomicBool::new(true));
        let tcp = ApprovedTcp::new([(
            "long.weixin.qq.com".into(),
            "198.18.0.15:80".parse().unwrap(),
        )])
        .unwrap()
        .with_phone_regions(owner);
        let phone = tcp.phone_regions.as_deref().unwrap();
        let host = "long.weixin.qq.com";
        let saved = tcp.resolve(host, 80).unwrap();
        let fresh: SocketAddr = "198.18.1.76:80".parse().unwrap();
        let dialed = std::cell::RefCell::new(Vec::new());
        let dial = |address, _| {
            dialed.borrow_mut().push(address);
            std::future::ready(Ok(address))
        };
        let rt = runtime();
        assert_eq!(
            rt.block_on(connect_phone_route(
                phone,
                host,
                saved,
                Duration::from_secs(10),
                dial,
                |name, port, _| async move {
                    assert_eq!((name.as_str(), port), (host, 80));
                    Ok(vec![fresh])
                },
            ))
            .unwrap(),
            fresh
        );
        assert_eq!(
            rt.block_on(connect_phone_route(
                phone,
                host,
                saved,
                Duration::from_secs(10),
                dial,
                |_, _, _| async { panic!("recorded fresh route must not resolve again") },
            ))
            .unwrap(),
            fresh
        );
        assert_eq!(dialed.borrow().as_slice(), &[fresh, fresh]);
    }

    #[test]
    fn phone_media_route_retries_only_before_response_on_valid_replacement() {
        let tcp = ApprovedTcp::new([("wxapp.tc.qq.com".into(), "9.9.9.9:443".parse().unwrap())])
            .unwrap()
            .with_phone_regions(Arc::new(AtomicBool::new(true)));
        let phone = tcp.phone_regions.as_deref().unwrap();
        let host = "wxapp.tc.qq.com";
        let stale = tcp.resolve(host, 443).unwrap();
        let healthy = "1.1.1.1:443".parse().unwrap();
        let wait = Duration::from_secs(10);
        let rt = runtime();
        for error in [
            TransportError::ResponseTooLarge,
            TransportError::Disconnected,
        ] {
            assert!(rt
                .block_on(recover_media(
                    phone,
                    host,
                    stale,
                    wait,
                    MediaResponse::Full(256),
                    |_, _| async { Err::<(), _>(error.into()) },
                    |_, _, _| async {
                        panic!("only a pre-response connection failure can resolve")
                    },
                ))
                .is_err());
        }
        let calls = std::cell::Cell::new(0);
        let open = |address, _| {
            calls.set(calls.get() + 1);
            std::future::ready(if address == stale {
                Err(anyhow::Error::new(TransportError::Disconnected).context(MediaConnectFailure))
            } else {
                Ok(address)
            })
        };
        assert_eq!(
            rt.block_on(recover_media(
                phone,
                host,
                stale,
                wait,
                MediaResponse::Full(256),
                open,
                |name, port, _| async move {
                    assert_eq!((name.as_str(), port), (host, 443));
                    Ok(vec![healthy])
                },
            ))
            .unwrap(),
            healthy
        );
        assert_eq!(calls.get(), 2);
        assert!(rt
            .block_on(recover_media(
                phone,
                "snsvideo.c2c.wechat.com",
                stale,
                wait,
                MediaResponse::Full(256),
                open,
                |_, _, _| async { Ok(vec![healthy, "192.168.1.1:443".parse().unwrap()]) },
            ))
            .is_err());
        assert_eq!(calls.get(), 3, "never dial any reply in an unsafe DNS set");
    }

    #[test]
    fn phone_media_route_only_retries_and_reuses_fake_ip_for_sticker_https() {
        let host = "wxapp.tc.qq.com";
        let public = "9.9.9.9:443".parse().unwrap();
        let fake = "198.18.0.1:443".parse().unwrap();
        let tcp = ApprovedTcp::new([(host.into(), public)])
            .unwrap()
            .with_phone_regions(Arc::new(AtomicBool::new(true)));
        let phone = tcp.phone_regions.as_deref().unwrap();
        let wait = Duration::from_secs(10);
        let rt = runtime();
        let first = std::cell::Cell::new(true);
        let chosen = rt
            .block_on(recover_media(
                phone,
                host,
                public,
                wait,
                MediaResponse::StickerHttps,
                |pin, _| {
                    std::future::ready(if first.replace(false) {
                        assert_eq!(pin, public);
                        Err(anyhow::Error::new(TransportError::Disconnected)
                            .context(MediaConnectFailure))
                    } else {
                        Ok(pin)
                    })
                },
                |name, port, _| async move {
                    assert_eq!((name.as_str(), port), (host, 443));
                    Ok(vec![fake])
                },
            ))
            .unwrap();
        assert_eq!(chosen, fake);
        for (policy, expected) in [
            (MediaResponse::StickerHttps, fake),
            (MediaResponse::Full(256), public),
        ] {
            let chosen = rt
                .block_on(recover_media(
                    phone,
                    host,
                    public,
                    wait,
                    policy,
                    |pin, _| std::future::ready(Ok(pin)),
                    |_, _, _| async { panic!("successful routes do not retry DNS") },
                ))
                .unwrap();
            assert_eq!(chosen, expected);
        }
        assert!(rt
            .block_on(recover_media(
                phone,
                "finder.video.qq.com",
                public,
                wait,
                MediaResponse::Full(256),
                |pin, _| {
                    assert_eq!(pin, public);
                    async {
                        Err::<(), _>(
                            anyhow::Error::new(TransportError::Disconnected)
                                .context(MediaConnectFailure),
                        )
                    }
                },
                |_, _, _| async { Ok(vec![fake]) },
            ))
            .is_err());
    }

    #[test]
    fn legacy_sticker_fallback_is_one_exact_original_request_and_never_follows_a_response() {
        use std::cell::Cell;
        let rt = runtime();
        let request = |url: &str| HttpRequest {
            method: HttpMethod::Get,
            url: url.parse().unwrap(),
            headers: vec![("Accept-Encoding".into(), "identity".into())],
            body: vec![],
            timeout: Duration::from_secs(2),
            max_response_bytes: 271,
        };
        let connection_loss =
            || anyhow::Error::new(TransportError::Disconnected).context(MediaConnectFailure);
        let fence: crate::stickers::StickerReadFence = Arc::new(|| true);
        let deadline = Instant::now() + Duration::from_secs(2);
        let calls = Cell::new(0);
        for url in [
            "http://wxapp.tc.qq.com/fixture?id=mock",
            "http://snsvideo.c2c.wechat.com/fixture",
            "http://vweixinf.tc.qq.com/1/2/stodownload",
        ] {
            let copy = request(url);
            let result = rt
                .block_on(complete_sticker_get(
                    Err(connection_loss()),
                    Some((copy, fence.clone())),
                    deadline,
                    |original, current, _| {
                        calls.set(calls.get() + 1);
                        assert_eq!(original.url.as_str(), url);
                        assert_eq!(original.max_response_bytes, 271);
                        assert!(current());
                        async {
                            Ok(HttpResponse {
                                status: 200,
                                headers: vec![],
                                body: b"fixture".to_vec(),
                            })
                        }
                    },
                ))
                .unwrap();
            assert_eq!(result.status, 200);
        }
        assert_eq!(calls.get(), 3);
        let never = |_: HttpRequest, _: crate::stickers::StickerReadFence, _: Instant| async {
            panic!("must not issue a plaintext request")
        };
        let good = request("http://wxapp.tc.qq.com/fixture");
        let redirect = HttpResponse {
            status: 302,
            headers: vec![],
            body: vec![],
        };
        assert_eq!(
            rt.block_on(complete_sticker_get(
                Ok(redirect),
                Some((good.clone(), fence.clone())),
                deadline,
                never
            ))
            .unwrap()
            .status,
            302
        );
        for error in [
            EndpointError::NotApproved.into(),
            TransportError::ResponseTooLarge.into(),
            TransportError::Disconnected.into(),
        ] {
            assert!(rt
                .block_on(complete_sticker_get(
                    Err(error),
                    Some((good.clone(), fence.clone())),
                    deadline,
                    never
                ))
                .is_err());
        }
        assert!(rt
            .block_on(complete_sticker_get(
                Err(connection_loss()),
                Some((good.clone(), Arc::new(|| false))),
                deadline,
                never
            ))
            .is_err());
        assert!(rt
            .block_on(complete_sticker_get(
                Err(connection_loss()),
                Some((good, fence.clone())),
                Instant::now(),
                never
            ))
            .is_err());
        for url in [
            "https://wxapp.tc.qq.com/fixture",
            "http://wxapp.tc.qq.com:8080/fixture",
            "http://wxapp.tc.qq.com.example/fixture",
            "http://vweixinf.tc.qq.com/wrong",
            "http://mmbiz.qpic.cn/mmemoticon/synthetic/0",
            "http://extra.tc.qq.com/fixture",
        ] {
            assert!(rt
                .block_on(complete_sticker_get(
                    Err(connection_loss()),
                    Some((request(url), fence.clone())),
                    deadline,
                    never
                ))
                .is_err());
        }
    }

    #[test]
    fn legacy_sticker_plaintext_pin_allows_system_fake_ip_but_not_private_or_wrong_port() {
        let owner = Arc::new(AtomicBool::new(true));
        let tcp = ApprovedTcp::new([("wxapp.tc.qq.com".into(), "1.1.1.1:443".parse().unwrap())])
            .unwrap()
            .with_phone_regions(owner.clone());
        let http = MediaHttp {
            plain: HttpOverStream::new(Arc::new(tcp.clone()), Arc::new(SystemClock::new())),
            tcp,
        };
        let request = HttpRequest {
            method: HttpMethod::Get,
            url: "http://wxapp.tc.qq.com/fixture".parse().unwrap(),
            headers: vec![("Accept-Encoding".into(), "identity".into())],
            body: vec![],
            timeout: Duration::from_secs(2),
            max_response_bytes: 100,
        };
        let live: crate::stickers::StickerReadFence = Arc::new(|| true);
        let rt = runtime();
        let public: SocketAddr = "1.1.1.1:80".parse().unwrap();
        assert_eq!(
            rt.block_on(
                http.legacy_sticker_address(&request, &live, |_| async { Ok(vec![public]) })
            )
            .unwrap(),
            public
        );
        assert!(!http.tcp.permits("wxapp.tc.qq.com", 80));
        for ip in ["198.18.0.1:80", "198.19.255.254:80"] {
            let synthetic = ip.parse::<SocketAddr>().unwrap();
            assert_eq!(
                rt.block_on(http.legacy_sticker_address(&request, &live, |_| async {
                    Ok(vec![synthetic, public])
                }))
                .unwrap(),
                synthetic
            );
        }
        for blocked in [
            "127.0.0.1:80",
            "192.168.1.1:80",
            "[::1]:80",
            "198.18.0.1:443",
            "1.1.1.1:443",
        ] {
            assert!(rt
                .block_on(http.legacy_sticker_address(&request, &live, |_| async {
                    Ok(vec![public, blocked.parse().unwrap()])
                }))
                .is_err());
        }
        let mut with_cookie = request.clone();
        with_cookie
            .headers
            .push(("Cookie".into(), "fixture".into()));
        assert!(rt
            .block_on(http.legacy_sticker_address(&with_cookie, &live, |_| async {
                panic!("unexpected DNS on a request carrying credentials")
            }))
            .is_err());
        assert!(rt
            .block_on(http.legacy_sticker_address(&request, &live, |_| async {
                owner.store(false, Ordering::Release);
                Ok(vec![public])
            }))
            .is_err());
    }

    #[test]
    fn sticker_https_wire_cap_includes_padding_not_an_extra_plaintext_budget() {
        assert_eq!(
            MediaResponse::StickerHttps.body_limit(200),
            Some(crate::stickers::MAX_DOWNLOAD + 16)
        );
        assert_eq!(MediaResponse::StickerHttps.body_limit(206), None);
        assert_eq!(MediaResponse::StickerHttps.body_limit(302), None);
    }

    #[test]
    fn phone_sticker_cdn_accepts_system_fake_ip_only_for_approved_tls_routes() {
        let public: SocketAddr = "8.8.8.8:443".parse().unwrap(); // Never dialed.
        let owner = Arc::new(AtomicBool::new(true));
        let tcp = ApprovedTcp::new([("short.weixin.qq.com".into(), "9.9.9.9:80".parse().unwrap())])
            .unwrap()
            .with_phone_regions(owner.clone());
        let http = MediaHttp {
            plain: HttpOverStream::new(Arc::new(tcp.clone()), Arc::new(SystemClock::new())),
            tcp,
        };
        let req = |url: &str| HttpRequest {
            method: HttpMethod::Get,
            url: url.parse().unwrap(),
            headers: vec![("Accept-Encoding".into(), "identity".into())],
            body: vec![],
            timeout: Duration::from_secs(1),
            max_response_bytes: 256,
        };
        let mut new_cdn = req("http://mmbiz.qpic.cn/mmemoticon/synthetic/0");
        http.upgrade_phone_sticker_url(&mut new_cdn).unwrap();
        assert_eq!(new_cdn.url.scheme(), "https");
        assert_eq!(
            MediaHttp::sticker_request_host(&new_cdn).unwrap(),
            "mmbiz.qpic.cn"
        );
        let mut wrong_path = req("http://vweixinf.tc.qq.com/1/2/other");
        assert!(http.upgrade_phone_sticker_url(&mut wrong_path).is_err());
        let mut request = req("http://vweixinf.tc.qq.com/1/2/stodownload?id=fixture");
        http.upgrade_phone_sticker_url(&mut request).unwrap();
        assert_eq!(
            request.url.as_str(),
            "https://vweixinf.tc.qq.com/1/2/stodownload?id=fixture"
        );
        let rt = runtime();
        assert_eq!(
            rt.block_on(http.sticker_address(&request, |host| async move {
                assert_eq!(host, "vweixinf.tc.qq.com");
                Ok(vec![public])
            }))
            .unwrap(),
            public
        );
        assert!(!http.tcp.permits("vweixinf.tc.qq.com", 443)); // No profile mutation.
        for url in [
            "https://vweixinf.tc.qq.com/1/2/other",
            "https://wxapp.tc.qq.com.example/",
            "https://wxapp.tc.qq.com:444/media",
            "https://127.0.0.1/",
        ] {
            assert!(rt
                .block_on(http.sticker_address(&req(url), |_| async {
                    panic!("rejected destination must not reach DNS")
                }))
                .is_err());
        }
        for ip in ["198.18.0.1:443", "198.19.255.254:443"] {
            let synthetic: SocketAddr = ip.parse().unwrap();
            assert_eq!(
                rt.block_on(
                    http.sticker_address(&request, |_| async { Ok(vec![synthetic, public]) })
                )
                .unwrap(),
                synthetic
            );
        }
        for ip in [
            "10.0.0.1:443",
            "127.0.0.1:443",
            "169.254.0.1:443",
            "[::1]:443",
            "198.18.0.1:80",
        ] {
            let refused: SocketAddr = ip.parse().unwrap();
            assert_eq!(
                rt.block_on(
                    http.sticker_address(&request, |_| async { Ok(vec![public, refused]) })
                )
                .unwrap_err()
                .downcast_ref::<EndpointError>(),
                Some(&EndpointError::NotApproved)
            );
        }
        let mut with_cookie = req("http://wxapp.tc.qq.com/media");
        with_cookie
            .headers
            .push(("Cookie".into(), "fixture".into()));
        assert!(http.upgrade_phone_sticker_url(&mut with_cookie).is_err());
        assert!(rt
            .block_on(http.sticker_address(&request, |_| async {
                owner.store(false, Ordering::Release);
                Ok(vec![public])
            }))
            .is_err());
        assert!(MediaResponse::Full(256).body_limit(302).is_none());
    }

    #[test]
    fn local_network_diagnostic_uses_upstream_http_over_real_tcp() {
        assert!(loopback_check());
    }

    #[test]
    fn endpoint_scope_is_exact_and_refused_prior_to_connecting() {
        runtime().block_on(async {
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let address = listener.local_addr().unwrap();
            let driver = ApprovedTcp::new([("Allowed.test".into(), address)]).unwrap();
            assert!(driver.permits("allowed.TEST", address.port()));
            assert!(!driver.permits("other.test", address.port()));
            assert!(!driver.permits("allowed.test.", address.port()));
            assert!(!driver.permits("allowed.test", address.port().wrapping_add(1)));
            assert!(!driver.permits("127.0.0.1", address.port()));
            assert!(matches!(
                driver.connect("other.test", address.port(), CHECK_TIMEOUT).await,
                Err(error) if error.downcast_ref::<EndpointError>() == Some(&EndpointError::NotApproved)
            ));
            assert!(timeout(Duration::from_millis(20), listener.accept()).await.is_err());
            assert!(ApprovedTcp::new([("127.0.0.2".into(), address)]).is_err());
        });
    }

    #[test]
    fn http_does_not_follow_redirects_and_respects_body_budget() {
        runtime().block_on(async {
            let origin = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let other = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let big = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let from = origin.local_addr().unwrap();
            let to = other.local_addr().unwrap();
            let large = big.local_addr().unwrap();
            let transport = ApprovedTcp::new(
                [from, to, large].map(|addr| ("127.0.0.1".into(), addr)),
            ).unwrap().protocol();
            let request = |address| HttpRequest {
                method: HttpMethod::Get,
                url: format!("http://{address}/health").parse().unwrap(),
                headers: vec![],
                body: vec![],
                timeout: CHECK_TIMEOUT,
                max_response_bytes: 2,
            };
            let redirect = tokio::spawn(async move {
                let body = format!("HTTP/1.1 302 Found\r\nLocation: http://{to}/health\r\nContent-Length: 0\r\n\r\n");
                serve_once(origin, body.as_bytes()).await
            });
            assert_eq!(transport.http.send(request(from)).await.unwrap().status, 302);
            timeout(CHECK_TIMEOUT, redirect).await.unwrap().unwrap().unwrap();
            assert!(timeout(Duration::from_millis(20), other.accept()).await.is_err());

            let oversized = tokio::spawn(serve_once(
                big, b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nBIG",
            ));
            let err = transport.http.send(request(large)).await.unwrap_err();
            assert_eq!(err.downcast_ref::<TransportError>(), Some(&TransportError::ResponseTooLarge));
            timeout(CHECK_TIMEOUT, oversized).await.unwrap().unwrap().unwrap();
        });
    }

    #[test]
    fn read_timeout_eof_and_reconnection_are_distinct() {
        runtime().block_on(async {
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let target = listener.local_addr().unwrap();
            let driver = ApprovedTcp::new([("127.0.0.1".into(), target)]).unwrap();
            let mut client = driver
                .connect("127.0.0.1", target.port(), CHECK_TIMEOUT)
                .await
                .unwrap();
            let (mut peer, _) = timeout(CHECK_TIMEOUT, listener.accept())
                .await
                .unwrap()
                .unwrap();
            let mut byte = [0u8];
            assert_eq!(
                client
                    .read(&mut byte, Duration::from_millis(20))
                    .await
                    .unwrap(),
                ReadOutcome::TimedOut
            );
            peer.write_all(b"x").await.unwrap();
            assert_eq!(
                client.read(&mut byte, CHECK_TIMEOUT).await.unwrap(),
                ReadOutcome::Bytes(1)
            );
            assert_eq!(byte, [b'x']);
            drop(peer);
            assert_eq!(
                client.read(&mut byte, CHECK_TIMEOUT).await.unwrap(),
                ReadOutcome::Eof
            );
            assert!(client.write_all(b"no", CHECK_TIMEOUT).await.is_err());
            let mut next = driver
                .connect("127.0.0.1", target.port(), CHECK_TIMEOUT)
                .await
                .unwrap();
            let (mut peer, _) = timeout(CHECK_TIMEOUT, listener.accept())
                .await
                .unwrap()
                .unwrap();
            next.write_all(b"y", CHECK_TIMEOUT).await.unwrap();
            timeout(CHECK_TIMEOUT, peer.read_exact(&mut byte))
                .await
                .unwrap()
                .unwrap();
            assert_eq!(byte, [b'y']);
            next.close().await.unwrap();
        });
    }

    #[test]
    fn phone_shortlink_mmtls_post_is_never_upgraded_as_sticker() {
        let tcp = ApprovedTcp::new([
            (
                "short.weixin.qq.com".into(),
                "198.18.1.77:80".parse().unwrap(),
            ),
            ("wxapp.tc.qq.com".into(), "1.1.1.1:443".parse().unwrap()),
        ])
        .unwrap()
        .with_phone_regions(Arc::new(AtomicBool::new(true)));
        let clock = Arc::new(SystemClock::new());
        let streams = Arc::new(tcp.clone());
        let media = MediaHttp {
            tcp,
            plain: HttpOverStream::new(streams, clock),
        };
        for host in [
            "short.weixin.qq.com",
            "szshort.weixin.qq.com",
            "sgshort.wechat.com",
        ] {
            let mut rpc = HttpRequest {
                method: HttpMethod::Post,
                url: reqwest::Url::parse(&format!("http://{host}/mmtls/01020304")).unwrap(),
                headers: vec![("Upgrade".into(), "mmtls".into())],
                body: vec![1, 2, 3],
                timeout: Duration::from_secs(5),
                max_response_bytes: 1024,
            };
            media.upgrade_phone_sticker_url(&mut rpc).unwrap();
            assert_eq!(rpc.url.scheme(), "http", "{host}");
        }
        let mut sticker = HttpRequest {
            method: HttpMethod::Get,
            url: reqwest::Url::parse("http://wxapp.tc.qq.com/sticker").unwrap(),
            headers: vec![("Accept-Encoding".into(), "identity".into())],
            body: vec![],
            timeout: Duration::from_secs(5),
            max_response_bytes: 1024,
        };
        media.upgrade_phone_sticker_url(&mut sticker).unwrap();
        assert_eq!(sticker.url.scheme(), "https");
    }
}

#[cfg(test)]
mod moments_retry_tests {
    use super::*;
    #[test]
    fn moments_comparison_cdn_hosts_keep_pinned_address_boundaries() {
        for host in ["szzjwxsns.video.qq.com", "mmsns.c2c.wechat.com"] {
            assert!(wechat_ext_moments::media_url(&format!("https://{host}/synthetic")).is_ok());
            assert!(sticker_pin(host, "8.8.8.8:443".parse().unwrap(), 443));
            assert!(sticker_pin(host, "198.18.0.1:443".parse().unwrap(), 443));
            for address in [
                "127.0.0.1:443",
                "192.168.1.1:443",
                "169.254.0.1:443",
                "8.8.8.8:80",
                "[::1]:443",
            ] {
                assert!(!sticker_pin(host, address.parse().unwrap(), 443));
            }
        }
    }

    #[test]
    fn moments_decode_headers_reject_ambiguous_or_unbounded_modes() {
        let h = |values: &[(&str, &str)]| {
            values
                .iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect::<Vec<_>>()
        };
        assert_eq!(moments_crypto_hints(&[]), Some((false, None)));
        assert_eq!(
            moments_crypto_hints(&h(&[("X-Enc", "1")])),
            Some((true, None))
        );
        assert_eq!(
            moments_crypto_hints(&h(&[("X-encflag", "1"), ("X-enclen", "1024")])),
            Some((false, Some(1024)))
        );
        assert_eq!(
            moments_crypto_hints(&h(&[("x-enc", "1"), ("x-encflag", "1"), ("x-enclen", "8")])),
            Some((true, None))
        );
        for values in [
            vec![("x-enc", "2")],
            vec![("x-encflag", "1")],
            vec![("x-enc", "1"), ("x-enc", "0")],
            vec![("x-encflag", "1"), ("x-enclen", "-1")],
            vec![("x-encflag", "1"), ("x-enclen", "33554433")],
        ] {
            assert_eq!(moments_crypto_hints(&h(&values)), None);
        }
    }
    #[test]
    fn moments_cdn_errno_keeps_only_consistent_bounded_integers() {
        use reqwest::header::{HeaderMap, HeaderValue};
        let mut headers = HeaderMap::new();
        headers.append("x-errno", HeaderValue::from_static("-106"));
        headers.append("x-errno", HeaderValue::from_static("-106"));
        assert_eq!(media_cdn_errno(&headers), Some(-106));
        headers.append("x-errno", HeaderValue::from_static("7"));
        assert_eq!(media_cdn_errno(&headers), None);
        for value in ["", "2147483648", "token=private", "-106?secret"] {
            let mut headers = HeaderMap::new();
            headers.insert("x-errno", HeaderValue::from_str(value).unwrap());
            assert_eq!(media_cdn_errno(&headers), None);
        }
        let json = serde_json::to_string(&crate::moments_media::Failure::new("media_http", "http"))
            .unwrap();
        assert!(!json.contains("token"));
    }

    use std::sync::atomic::AtomicUsize;
    #[test]
    fn moments_retry_is_pre_header_connection_only_and_never_certificate_bypass() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .unwrap();
        let addresses = [
            "[2001:4860:4860::8888]:443".parse().unwrap(),
            "8.8.8.8:443".parse().unwrap(),
        ];
        for (kind, expected) in [(0, 2), (1, 1), (2, 1), (3, 1)] {
            let calls = AtomicUsize::new(0);
            let result = rt.block_on(moments_connect_failover(
                &addresses,
                Instant::now() + Duration::from_secs(1),
                |_, _| {
                    let call = calls.fetch_add(1, Ordering::SeqCst);
                    async move {
                        if call > 0 || kind == 3 {
                            return Ok(200u16);
                        }
                        let error = anyhow::Error::new(TransportError::Disconnected);
                        Err(match kind {
                            0 => error.context(MediaConnectFailure),
                            1 => error
                                .context(MediaIoClassification(
                                    TraceStage::Tls,
                                    TraceCause::Certificate,
                                ))
                                .context(MediaConnectFailure),
                            _ => error,
                        })
                    }
                },
            ));
            assert_eq!(calls.load(Ordering::SeqCst), expected);
            assert_eq!(result.is_ok(), kind == 0 || kind == 3);
        }
    }

    #[test]
    fn moments_route_admits_capped_valid_addresses_above_32() {
        let host = "shzjwxsns.video.qq.com";
        let mut answers: Vec<SocketAddr> = (1u8..=36)
            .map(|i| SocketAddr::new(IpAddr::V4(Ipv4Addr::new(14, 18, 175, i)), 443))
            .collect();
        answers.insert(0, "192.168.1.1:443".parse().unwrap());
        answers.insert(1, "127.0.0.1:443".parse().unwrap());
        answers.insert(2, "198.18.1.9:443".parse().unwrap());

        let admitted = admit_moments_addresses(host, answers);
        assert_eq!(admitted.len(), 32);
        assert!(admitted.contains(&"198.18.1.9:443".parse().unwrap()));
        assert!(!admitted.contains(&"192.168.1.1:443".parse().unwrap()));
        assert!(!admitted.contains(&"127.0.0.1:443".parse().unwrap()));
    }
}
