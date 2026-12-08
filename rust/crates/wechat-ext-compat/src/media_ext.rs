//! Non-upstream media URL validation & download helpers.

use anyhow::{ensure, Result};
use md5::{Digest, Md5};
use std::time::Duration;
use wechat_media::{inspect_image, ImageInspection};
use wechat_protocol::media::{AsyncDownloadSink, CdnClient, DownloadReceipt, MediaDescriptor};
use wechat_protocol::transport::{Clock, HttpMethod, HttpRequest, HttpTransport, TransportError};

const STICKER_HOSTS: &[&str] = &[
    "wxapp.tc.qq.com",
    "sticker.weixin.qq.com",
    "emoji.qpic.cn",
    "vweixinthumb.tc.qq.com",
    "shmmsns.qpic.cn",
    "mmsns.qpic.cn",
];

fn allowed_sticker_source(url: &url::Url, extra_suffixes: &[&str]) -> bool {
    let Some(host) = url.host_str() else {
        return false;
    };
    let lower = host.to_ascii_lowercase();
    STICKER_HOSTS.contains(&lower.as_str())
        || [".qpic.cn", ".tc.qq.com", ".tc.qq.com.cn", ".wechat.com"]
            .iter()
            .chain(extra_suffixes.iter())
            .any(|suffix| lower.ends_with(suffix) && lower.len() > suffix.len())
}

/// Validate an iOS sticker resource, including `.weixin.qq.com` and `.qlogo.cn`.
pub fn validate_ios_sticker_url(value: &str) -> Result<url::Url> {
    ensure!(
        value.len() <= 8192 && !value.chars().any(|c| c.is_control()),
        "sticker_source_not_allowed"
    );
    let url = url::Url::parse(value).map_err(|_| anyhow::anyhow!("sticker_source_not_allowed"))?;
    ensure!(
        ["http", "https"].contains(&url.scheme())
            && allowed_sticker_source(&url, &[".weixin.qq.com", ".qlogo.cn"])
            && url.username().is_empty()
            && url.password().is_none()
            && url.fragment().is_none()
            && url
                .port()
                .is_none_or(|p| p == if url.scheme() == "https" { 443 } else { 80 }),
        "sticker_source_not_allowed"
    );
    Ok(url)
}

/// Fetch an iOS sticker original using the mobile host policy and MD5/image checks.
pub async fn fetch_ios_sticker_original_async(
    url: &str,
    expected_md5: &str,
    http: &dyn HttpTransport,
    mut progress: impl FnMut(u64, Option<u64>) -> Result<()>,
) -> Result<(Vec<u8>, ImageInspection)> {
    let parsed = validate_ios_sticker_url(url)?;
    ensure!(
        expected_md5.len() == 32 && expected_md5.bytes().all(|b| b.is_ascii_hexdigit()),
        "sticker_metadata_invalid"
    );
    progress(0, None)?;
    let response = http
        .send(HttpRequest {
            method: HttpMethod::Get,
            url: parsed,
            headers: vec![("Accept-Encoding".into(), "identity".into())],
            body: Vec::new(),
            timeout: Duration::from_secs(20),
            max_response_bytes: 16 * 1024 * 1024,
        })
        .await
        .map_err(|error| {
            if matches!(
                error.downcast_ref::<TransportError>(),
                Some(TransportError::ResponseTooLarge)
            ) {
                anyhow::anyhow!("sticker_response_too_large")
            } else if matches!(
                error.downcast_ref::<TransportError>(),
                Some(TransportError::DestinationNotAllowed)
            ) {
                anyhow::anyhow!("sticker_source_dns_not_public")
            } else {
                error.context("sticker_fetch_failed")
            }
        })?;
    ensure!(
        response.status == 200,
        "sticker_http_status_{}",
        response.status
    );
    ensure!(
        response
            .header_values("content-encoding")
            .into_iter()
            .all(|v| v.trim().eq_ignore_ascii_case("identity")),
        "sticker_content_encoding_refused"
    );
    if let Some(length) = response
        .header("content-length")
        .and_then(|v| v.trim().parse::<u64>().ok())
    {
        ensure!(length <= 16 * 1024 * 1024, "sticker_response_too_large");
        ensure!(
            response.body.len() as u64 == length,
            "media_integrity_failed"
        );
    }
    ensure!(
        response.body.len() <= 16 * 1024 * 1024,
        "sticker_response_too_large"
    );
    progress(response.body.len() as u64, None)?;
    let digest: [u8; 16] = Md5::digest(&response.body).into();
    ensure!(
        hex::encode(digest).eq_ignore_ascii_case(expected_md5),
        "media_integrity_failed"
    );
    let inspection = inspect_image(&response.body)?;
    Ok((response.body, inspection))
}

/// Validate a shared link URL before exposing it to the UI.
pub fn validate_shared_link_url(value: &str) -> Result<url::Url> {
    ensure!(
        !value.is_empty() && value.len() <= 8192 && !value.chars().any(|c| c.is_control()),
        "link_source_not_allowed"
    );
    let url = url::Url::parse(value).map_err(|_| anyhow::anyhow!("link_source_not_allowed"))?;
    ensure!(
        matches!(url.scheme(), "http" | "https")
            && url.host_str().is_some()
            && url.username().is_empty()
            && url.password().is_none(),
        "link_source_not_allowed"
    );
    Ok(url)
}

/// Download a verified JPEG image through upstream `CdnClient`.
pub async fn download_verified_jpeg_to_async(
    cdn: &CdnClient,
    descriptor: &MediaDescriptor,
    http: &dyn HttpTransport,
    clock: &dyn Clock,
    progress: impl FnMut(u64, Option<u64>) -> Result<()>,
    sink: &mut (impl AsyncDownloadSink + ?Sized),
) -> Result<DownloadReceipt> {
    cdn.download_to_with_progress_async(descriptor, http, clock, progress, sink)
        .await
}

pub const AVATAR_HOSTS: &[&str] = &[
    "wx.qlogo.cn",
    "mmhead.c2c.wechat.com",
    "mmhead.hk.wechat.com",
    "wework.qpic.cn",
];

pub const TP_CHUNK_BYTES: usize = 512 * 1024;
pub const TP_USER_AGENT: &str = "MicroMessenger Client";
const CHANNELS_VIDEO_HOST: &str = "finder.video.qq.com";

pub fn is_public_ip(ip: std::net::IpAddr) -> bool {
    match ip {
        std::net::IpAddr::V4(v4) => {
            !(v4.is_private()
                || v4.is_loopback()
                || v4.is_link_local()
                || v4.is_multicast()
                || v4.is_broadcast()
                || v4.is_documentation()
                || v4.is_unspecified()
                || (v4.octets()[0] == 100 && (64..=127).contains(&v4.octets()[1]))
                || (v4.octets()[0] == 192 && v4.octets()[1] == 0 && v4.octets()[2] == 0)
                || (v4.octets()[0] == 198 && matches!(v4.octets()[1], 18 | 19)))
        }
        std::net::IpAddr::V6(v6) => {
            !(v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                || v6.to_ipv4_mapped().is_some()
                || (v6.segments()[0] & 0xfe00) == 0xfc00
                || (v6.segments()[0] & 0xffc0) == 0xfe80)
        }
    }
}

pub fn validate_pinned_link_thumbnail(
    value: &str,
    address: std::net::SocketAddr,
) -> Result<url::Url> {
    let url = validate_shared_link_url(value)?;
    ensure!(
        url.fragment().is_none() && url.port().is_none(),
        "link_thumbnail_source_not_allowed"
    );
    ensure!(
        url.scheme() == "https"
            && address.port() == 443
            && is_public_ip(address.ip())
            && !matches!(address, std::net::SocketAddr::V6(v6) if v6.scope_id() != 0),
        "link_thumbnail_endpoint_not_allowed"
    );
    Ok(url)
}

pub fn validate_avatar_endpoint(url: &url::Url, address: std::net::SocketAddr) -> Result<()> {
    ensure!(
        matches!(url.scheme(), "http" | "https")
            && url.host_str().is_some_and(|h| AVATAR_HOSTS.contains(&h))
            && url.username().is_empty()
            && url.password().is_none()
            && url.fragment().is_none()
            && url.port().is_none(),
        "avatar_source_not_allowed"
    );
    ensure!(
        url.scheme() == "https"
            && address.port() == 443
            && is_public_ip(address.ip())
            && !matches!(address, std::net::SocketAddr::V6(v6) if v6.scope_id() != 0),
        "avatar_endpoint_not_allowed"
    );
    Ok(())
}

pub fn validate_tp_media_endpoint(url: &url::Url, address: std::net::SocketAddr) -> Result<()> {
    ensure!(
        url.scheme() == "https"
            && url.host_str().is_some()
            && url.username().is_empty()
            && url.password().is_none()
            && url.port().is_none()
            && url.fragment().is_none()
            && address.port() == 443
            && is_public_ip(address.ip()),
        "tp_media_source_not_allowed"
    );
    Ok(())
}

pub fn validate_channels_video_endpoint(
    url: &url::Url,
    address: std::net::SocketAddr,
) -> Result<()> {
    ensure!(
        url.scheme() == "https"
            && url.host_str() == Some(CHANNELS_VIDEO_HOST)
            && url.username().is_empty()
            && url.password().is_none()
            && url.port().is_none()
            && url.fragment().is_none()
            && address.port() == 443
            && is_public_ip(address.ip()),
        "channels_video_endpoint_not_allowed"
    );
    Ok(())
}
