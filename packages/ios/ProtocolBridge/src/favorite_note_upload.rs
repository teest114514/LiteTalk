//! Favorites storage transport. No redirects, refresh, alternate
//! hosts, retries, plaintext, chat uploads, or automatic sends.
use anyhow::{ensure, Result};
use rustls::{pki_types::ServerName, ClientConfig, RootCertStore};
use std::{
    future::Future,
    net::{Ipv4Addr, SocketAddr},
    sync::{
        atomic::{AtomicBool, AtomicU32, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::TcpStream,
    time::{sleep, timeout},
};
use tokio_rustls::TlsConnector;
use wechat_protocol::favorites::{
    FavoriteReadRoute, FavoriteSafeRoute, FavoriteStorageDocumentPacket,
    FavoriteStorageOriginalUpload, FavoriteStorageThumbnailUpload, MixedNoteDocument,
    MixedNoteOriginalUpload, MixedNoteThumbnailUpload, NoteDocumentUpload, TextNoteDocument,
};
use wechat_protocol::{
    crypto,
    media::{pack_cdn, CdnConfig, CdnFields},
};
use zeroize::{Zeroize, Zeroizing};

const MAX_HEADER: usize = 8 * 1024;
const MAX_REPLY: usize = 64 * 1024;
const DEADLINE: Duration = Duration::from_secs(12);
static NEXT_SEQUENCE: AtomicU32 = AtomicU32::new(1);

#[derive(Clone, Copy)]
pub(super) enum Operation<'a> {
    Upload(&'a FavoriteSafeRoute),
    Download(&'a FavoriteReadRoute),
}

impl<'a> Operation<'a> {
    fn selector(self) -> [u32; 4] {
        match self {
            Self::Upload(route) => [2, 10, route.filetype(), 1],
            Self::Download(route) => [2, 10, route.filetype(), 2],
        }
    }

    fn sni(self) -> &'static str {
        "wxapp.tc.qq.com"
    }

    fn config(self) -> &'a CdnConfig {
        match self {
            Self::Upload(route) => route.config(),
            Self::Download(route) => route.config(),
        }
    }

    fn matched(self) -> [u32; 4] {
        match self {
            Self::Upload(route) => route.matched_predicates(),
            Self::Download(route) => route.matched_predicates(),
        }
    }
}

pub(super) async fn submit(
    route: &FavoriteSafeRoute,
    document: &TextNoteDocument,
    data_id: &str,
    current: &impl Fn() -> bool,
    body_started: &AtomicBool,
) -> Result<NoteDocumentUpload> {
    let sequence = next_sequence()?;
    let packet = FavoriteStorageDocumentPacket::prepare_safe_document(document, sequence, route)?;
    send_document(
        route,
        prepare_document(route, packet, document.html(), data_id)?,
        current,
        body_started,
    )
    .await
}

pub(super) struct PreparedDocument {
    packet: FavoriteStorageDocumentPacket,
    body: Zeroizing<Vec<u8>>,
}

pub(super) fn prepare_mixed_body(
    route: &FavoriteSafeRoute,
    document: &MixedNoteDocument,
    data_id: &str,
) -> Result<PreparedDocument> {
    let packet =
        FavoriteStorageDocumentPacket::prepare_safe_mixed(document, next_sequence()?, route)?;
    prepare_document(route, packet, document.html(), data_id)
}

pub(super) fn prepare_revision_body(
    route: &FavoriteSafeRoute,
    edited_html: &[u8],
    new_data_id: &str,
) -> Result<PreparedDocument> {
    let packet = FavoriteStorageDocumentPacket::prepare_safe_revision_html(
        edited_html,
        next_sequence()?,
        route,
    )?;
    prepare_document(route, packet, edited_html, new_data_id)
}

pub(super) async fn send_document(
    route: &FavoriteSafeRoute,
    prepared: PreparedDocument,
    current: &impl Fn() -> bool,
    body_started: &AtomicBool,
) -> Result<NoteDocumentUpload> {
    let PreparedDocument { packet, body } = prepared;
    let response = scoped(current, async {
        let (ip, mut tls) = connect(Operation::Upload(route)).await?;
        exchange(&mut tls, ip, &body, current, body_started).await
    })
    .await?;
    packet.accept_reply(route.config().version, &response)
}

fn prepare_document(
    route: &FavoriteSafeRoute,
    packet: FavoriteStorageDocumentPacket,
    html: &[u8],
    data_id: &str,
) -> Result<PreparedDocument> {
    ensure!(
        route.filetype() == 10001
            && data_id.len() == 32
            && data_id
                .bytes()
                .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f')),
        "Invalid favorite note document identity"
    );
    let filekey = lower_md5(format!("{data_id}{}_data", lower_md5(html)).as_bytes());
    let body = storage_request(route, packet.payload_fields(), &filekey, task_id()?)?;
    Ok(PreparedDocument { packet, body })
}

fn task_id() -> Result<u64> {
    Ok(u64::from_ne_bytes(crypto::random::<8>()?))
}

fn storage_request(
    route: &FavoriteSafeRoute,
    mut fields: CdnFields,
    filekey: &str,
    task_id: u64,
) -> Result<Zeroizing<Vec<u8>>> {
    for (name, value) in [
        ("taskid", task_id.to_string()),
        ("filekey", filekey.to_owned()),
        ("wxchattype", "0".into()),
        ("acceptdupack", "1".into()),
        ("enablehit", "0".into()),
        ("existancecheck", "0".into()),
        ("lastretcode", "0".into()),
        ("cli-quic-flag", "0".into()),
        ("isstorevideo", "0".into()),
        ("largesvideo", "0".into()),
        ("sourceflag", "0".into()),
        ("advideoflag", "0".into()),
        ("hasthumb", "0".into()),
        ("thumbtotalsize", "0".into()),
        ("rawthumbsize", "0".into()),
        ("rawthumbmd5", String::new()),
    ] {
        fields.insert(name.to_owned(), value.into_bytes());
    }
    pack_for_route(Operation::Upload(route), fields)
}

trait MediaPacketState {
    type Receipt;
    fn key(&self) -> &str;
    fn packet(&mut self, route: &FavoriteSafeRoute, seq: u32) -> Result<CdnFields>;
    fn acknowledge(
        &mut self,
        route: &FavoriteSafeRoute,
        reply: &[u8],
    ) -> Result<Option<Self::Receipt>>;
}

macro_rules! media_state {
    ($upload:ty, $receipt:ty) => {
        impl MediaPacketState for $upload {
            type Receipt = $receipt;
            fn key(&self) -> &str {
                self.filekey()
            }
            fn packet(&mut self, route: &FavoriteSafeRoute, seq: u32) -> Result<CdnFields> {
                self.begin_packet(route, seq)
            }
            fn acknowledge(
                &mut self,
                route: &FavoriteSafeRoute,
                reply: &[u8],
            ) -> Result<Option<Self::Receipt>> {
                self.accept_packet(route, reply)
            }
        }
    };
}

media_state!(FavoriteStorageOriginalUpload<'_>, MixedNoteOriginalUpload);
media_state!(FavoriteStorageThumbnailUpload<'_>, MixedNoteThumbnailUpload);

pub(super) async fn send_media(
    route: &FavoriteSafeRoute,
    original: FavoriteStorageOriginalUpload<'_>,
    thumb: FavoriteStorageThumbnailUpload<'_>,
    current: &impl Fn() -> bool,
    body_started: &AtomicBool,
) -> Result<(MixedNoteOriginalUpload, MixedNoteThumbnailUpload)> {
    let original = send_packets(route, original, current, body_started).await?;
    let thumb = send_packets(route, thumb, current, body_started).await?;
    Ok((original, thumb))
}

/// Send the checked PDF original on the same bounded safe packet lane, with
/// no thumbnail task or retry. Only the terminal receipt is returned.
pub(super) async fn send_pdf(
    route: &FavoriteSafeRoute,
    original: FavoriteStorageOriginalUpload<'_>,
    current: &impl Fn() -> bool,
    body_started: &AtomicBool,
) -> Result<MixedNoteOriginalUpload> {
    ensure!(
        route.filetype() == 10001 && original.dimensions() == (0, 0),
        "Invalid favorite PDF storage profile"
    );
    send_packets(route, original, current, body_started).await
}

async fn send_packets<S: MediaPacketState>(
    route: &FavoriteSafeRoute,
    mut state: S,
    current: &impl Fn() -> bool,
    body_started: &AtomicBool,
) -> Result<S::Receipt> {
    scoped_timeout(current, Duration::from_secs(150), async {
        let task_id = task_id()?;
        let (ip, mut tls) = connect(Operation::Upload(route)).await?;
        // No retry or next socket after a partially dispatched task. One
        // validated pending range at a time on this TLS connection.
        for _ in 0..=256 {
            ensure!(current(), "Favorite upload scope ended");
            let fields = state.packet(route, next_sequence()?)?;
            let packet = storage_request(route, fields, state.key(), task_id)?;
            let ack = scoped_timeout(
                current,
                Duration::from_secs(20),
                exchange(&mut tls, ip, &packet, current, body_started),
            )
            .await?;
            if let Some(receipt) = state.acknowledge(route, &ack)? {
                return Ok(receipt);
            }
        }
        anyhow::bail!("Favorite upload has no terminal acknowledgement within the block budget")
    })
    .await
}

pub(super) fn next_sequence() -> Result<u32> {
    NEXT_SEQUENCE
        .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |n| {
            Some(n.checked_add(1).unwrap_or(1))
        })
        .map_err(|_| anyhow::anyhow!("Favorite request sequence unavailable"))
}

pub(super) fn pack_for_route(
    operation: Operation<'_>,
    mut fields: CdnFields,
) -> Result<Zeroizing<Vec<u8>>> {
    let config = operation.config();
    let location = config
        .location
        .ok_or_else(|| anyhow::anyhow!("Favorite safe route has no location fields"))?;
    let rulekey = |[protocol, scene, file, direction]: [u32; 4]| {
        format!("{protocol}_{scene}_{file}_{direction}_-1")
    };
    for (name, value) in [
        ("ver", config.version.to_string()),
        ("weixinnum", config.uin.to_string()),
        ("province", location.province.to_string()),
        ("city", location.city.to_string()),
        ("isp", location.isp.to_string()),
        ("clientversion", config.client_version.to_string()),
        ("clientostype", config.client_os_type.clone()),
        ("rulekey", rulekey(operation.matched())),
        ("expectrulekey", rulekey(operation.selector())),
        ("nettype", "0".into()), // interface not declared by this transport
    ] {
        fields.insert(name.to_owned(), value.into_bytes());
    }
    fields.insert("authkey".to_owned(), config.auth_key.clone());
    let body = pack_cdn(&fields);
    if let Some(mut key) = fields.remove("authkey") {
        key.zeroize();
    }
    Ok(Zeroizing::new(body?))
}

pub(super) fn lower_md5(bytes: &[u8]) -> String {
    lower_hex(&crypto::md5(bytes))
}

pub(super) fn lower_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &byte in bytes {
        out.push(char::from(HEX[usize::from(byte >> 4)]));
        out.push(char::from(HEX[usize::from(byte & 15)]));
    }
    out
}

fn front(config: &CdnConfig) -> Result<Ipv4Addr> {
    config.validate()?;
    config
        .server_ips
        .first()
        .copied()
        .ok_or_else(|| anyhow::anyhow!("Favorite TLS front is absent"))
}

pub(super) async fn connect(
    operation: Operation<'_>,
) -> Result<(Ipv4Addr, tokio_rustls::client::TlsStream<TcpStream>)> {
    connect_tls(operation, matches!(operation, Operation::Upload(_))).await
}

pub(super) async fn connect_http_read(
    route: &FavoriteReadRoute,
) -> Result<(Ipv4Addr, tokio_rustls::client::TlsStream<TcpStream>)> {
    connect_tls(Operation::Download(route), true).await
}

async fn connect_tls(
    operation: Operation<'_>,
    http: bool,
) -> Result<(Ipv4Addr, tokio_rustls::client::TlsStream<TcpStream>)> {
    let ip = front(operation.config())?;
    let destination = SocketAddr::from((ip, 443));
    let socket = TcpStream::connect(destination).await?;
    ensure!(
        socket.peer_addr()? == destination,
        "Favorite CDN peer changed"
    );
    let mut config =
        ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()?
            .with_root_certificates(RootCertStore::from_iter(
                webpki_roots::TLS_SERVER_ROOTS.iter().cloned(),
            ))
            .with_no_client_auth();
    if http {
        config.alpn_protocols = vec![b"http/1.1".to_vec()];
    }
    let tls = TlsConnector::from(Arc::new(config))
        .connect(ServerName::try_from(operation.sni())?, socket)
        .await?;
    ensure!(
        tls.get_ref()
            .1
            .alpn_protocol()
            .is_none_or(|p| http && p == b"http/1.1"),
        "Unsupported favorite TLS application protocol"
    );
    Ok((ip, tls))
}

pub(super) async fn scoped<T>(
    current: &impl Fn() -> bool,
    work: impl Future<Output = Result<T>>,
) -> Result<T> {
    scoped_timeout(current, DEADLINE, work).await
}

pub(super) async fn scoped_timeout<T>(
    current: &impl Fn() -> bool,
    deadline: Duration,
    work: impl Future<Output = Result<T>>,
) -> Result<T> {
    ensure!(current(), "Favorite storage scope ended");
    let cancel = async {
        loop {
            sleep(Duration::from_millis(20)).await;
            if !current() {
                return;
            }
        }
    };
    let result = tokio::select! {
        biased;
        _ = cancel => anyhow::bail!("Favorite storage scope ended"),
        outcome = timeout(deadline, work) => outcome?,
    }?;
    ensure!(current(), "Favorite storage scope ended");
    Ok(result)
}

async fn exchange<T: AsyncRead + AsyncWrite + Unpin>(
    connection: &mut T,
    ip: Ipv4Addr,
    body: &[u8],
    current: &impl Fn() -> bool,
    body_started: &AtomicBool,
) -> Result<Zeroizing<Vec<u8>>> {
    let header = format!(
        "POST /uploadstorage HTTP/1.1\r\nAccept: */*\r\nContent-Type: application/octet-stream\r\nHost: {ip}\r\nUser-Agent: MicroMessenger Client\r\nContent-Length: {}\r\n\r\n",
        body.len()
    );
    ensure!(current(), "Favorite upload scope ended");
    connection.write_all(header.as_bytes()).await?;
    ensure!(current(), "Favorite upload scope ended");
    body_started.store(true, Ordering::Release);
    connection.write_all(body).await?;
    connection.flush().await?;
    read_response(connection).await
}

async fn read_response(connection: &mut (impl AsyncRead + Unpin)) -> Result<Zeroizing<Vec<u8>>> {
    read_response_bounded(connection, MAX_REPLY, None).await
}

pub(super) async fn exchange_storage_read(
    connection: &mut (impl AsyncRead + AsyncWrite + Unpin),
    ip: Ipv4Addr,
    sequence: u32,
    body: &[u8],
    limit: usize,
    current: &impl Fn() -> bool,
) -> Result<Zeroizing<Vec<u8>>> {
    let header = format!(
        "POST /downloadstorage HTTP/1.1\r\nAccept: */*\r\nContent-Type: application/octet-stream\r\nHost: {ip}\r\nUser-Agent: MicroMessenger Client\r\nC-Seq: {sequence}\r\nContent-Length: {}\r\n\r\n",
        body.len()
    );
    ensure!(current(), "Favorite read scope ended");
    connection.write_all(header.as_bytes()).await?;
    ensure!(current(), "Favorite read scope ended");
    connection.write_all(body).await?;
    connection.flush().await?;
    read_response_bounded(connection, limit, Some(sequence)).await
}

async fn read_response_bounded(
    connection: &mut (impl AsyncRead + Unpin),
    limit: usize,
    sequence: Option<u32>,
) -> Result<Zeroizing<Vec<u8>>> {
    let mut raw = Zeroizing::new(Vec::with_capacity(1024));
    let mut buffer = Zeroizing::new([0u8; 1024]);
    let mut cursor = 0usize;
    let split = loop {
        if let Some(index) = raw[cursor..].windows(4).position(|p| p == b"\r\n\r\n") {
            break cursor + index;
        }
        ensure!(raw.len() < MAX_HEADER, "Favorite HTTP header exceeds limit");
        cursor = raw.len().saturating_sub(3);
        let count = connection.read(buffer.as_mut()).await?;
        ensure!(count != 0, "Incomplete favorite HTTP header");
        raw.extend_from_slice(&buffer[..count]);
    };
    ensure!(
        split + 4 <= MAX_HEADER,
        "Favorite HTTP header exceeds limit"
    );
    let count = response_meta(std::str::from_utf8(&raw[..split])?, limit, sequence)?;
    let mut body = Zeroizing::new(raw[split + 4..].to_vec());
    ensure!(body.len() <= count, "Unexpected favorite HTTP data");
    let prefix = body.len();
    body.resize(count, 0);
    connection.read_exact(&mut body[prefix..]).await?;
    Ok(body)
}

#[cfg(test)]
fn response_length(header: &str) -> Result<usize> {
    response_meta(header, MAX_REPLY, None)
}

fn response_meta(header: &str, limit: usize, sequence: Option<u32>) -> Result<usize> {
    let mut lines = header.split("\r\n");
    let mut status = lines.next().unwrap_or_default().splitn(3, ' ');
    ensure!(
        matches!(status.next(), Some("HTTP/1.1" | "HTTP/1.0")) && status.next() == Some("200"),
        "Favorite storage HTTP response rejected"
    );
    let mut count = None;
    let mut errno = false;
    let mut encoding = false;
    let mut echoed = false;
    for line in lines {
        let (name, value) = line
            .split_once(':')
            .ok_or_else(|| anyhow::anyhow!("Malformed favorite HTTP header"))?;
        let value = value.trim_matches([' ', '\t']);
        ensure!(
            !name.is_empty()
                && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
                && !value.bytes().any(|b| b.is_ascii_control() && b != b'\t'),
            "Malformed favorite HTTP header"
        );
        if name.eq_ignore_ascii_case("Content-Length") {
            ensure!(count.is_none(), "Duplicate favorite HTTP length");
            let len: usize = value.parse()?;
            ensure!(
                (1..=limit).contains(&len) && value == len.to_string(),
                "Invalid favorite HTTP length"
            );
            count = Some(len);
        } else if name.eq_ignore_ascii_case("Transfer-Encoding")
            || name.eq_ignore_ascii_case("Location")
        {
            anyhow::bail!("Unsupported favorite HTTP response control");
        } else if name.eq_ignore_ascii_case("Content-Encoding") {
            ensure!(
                !encoding && value.eq_ignore_ascii_case("identity"),
                "Unsupported favorite HTTP encoding"
            );
            encoding = true;
        } else if name.eq_ignore_ascii_case("X-Errno") {
            ensure!(!errno && value == "0", "Favorite HTTP storage error");
            errno = true;
        } else if name.eq_ignore_ascii_case("C-Seq") {
            if let Some(sequence) = sequence {
                ensure!(
                    !echoed && value == sequence.to_string(),
                    "Favorite HTTP sequence mismatch"
                );
                echoed = true;
            }
        }
    }
    count.ok_or_else(|| anyhow::anyhow!("Missing favorite HTTP length"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::duplex;

    #[test]
    fn favorites_note_http_requires_one_bounded_non_redirected_reply() {
        assert_eq!(
            response_length("HTTP/1.1 200 OK\r\nContent-Length: 9\r\nX-Errno: 0").unwrap(),
            9
        );
        for head in [
            "HTTP/1.1 302 Moved\r\nContent-Length: 9",
            "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nLocation: /other",
            "HTTP/1.1 200 OK\r\nContent-Length: 65537",
            "HTTP/1.1 200 OK\r\nContent-Length: 09",
            "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nContent-Length: 9",
            "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nTransfer-Encoding: chunked",
            "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nX-Errno: -1",
            "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nContent-Encoding: gzip",
        ] {
            assert!(response_length(head).is_err(), "{head}");
        }
    }

    #[tokio::test]
    async fn favorites_note_http_checks_scope_and_marks_only_body_handoff() {
        let (mut client, mut server) = duplex(512);
        let body_started = AtomicBool::new(false);
        let ip = Ipv4Addr::new(8, 8, 4, 4);
        assert!(
            exchange(&mut client, ip, b"fixture", &|| false, &body_started)
                .await
                .is_err()
        );
        assert!(!body_started.load(Ordering::Acquire));
        let (mut revoked_client, mut revoked_server) = duplex(512);
        let checks = AtomicU32::new(0);
        assert!(exchange(
            &mut revoked_client,
            ip,
            b"fixture",
            &|| checks.fetch_add(1, Ordering::Relaxed) == 0,
            &body_started,
        )
        .await
        .is_err());
        assert!(!body_started.load(Ordering::Acquire));
        drop(revoked_client);
        let mut only_header = String::new();
        revoked_server
            .read_to_string(&mut only_header)
            .await
            .unwrap();
        assert!(only_header.ends_with("\r\n\r\n"));
        assert!(!only_header.contains("fixture"));
        let writer = async {
            let mut raw = Vec::new();
            while !raw.ends_with(b"\r\n\r\n") {
                raw.push(server.read_u8().await.unwrap());
            }
            let header = std::str::from_utf8(&raw).unwrap();
            assert!(header.starts_with("POST /uploadstorage HTTP/1.1\r\n"));
            assert!(header.contains("\r\nHost: 8.8.4.4\r\n"));
            assert!(!header.contains("C-Seq"));
            let mut body = [0; 7];
            server.read_exact(&mut body).await.unwrap();
            assert_eq!(&body, b"fixture");
            assert!(body_started.load(Ordering::Acquire));
            server
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r")
                .await
                .unwrap();
            server.write_all(b"\n\r\n").await.unwrap();
            server.write_all(b"a").await.unwrap();
            server.write_all(b"bc").await.unwrap();
        };
        let (reply, ()) = tokio::join!(
            exchange(&mut client, ip, b"fixture", &|| true, &body_started),
            writer
        );
        assert_eq!(reply.unwrap().as_slice(), b"abc");
    }
}
