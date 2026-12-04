use crate::native_session::SessionError;
use serde::Deserialize;
use std::io::Cursor;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};

/// Fixed classifications and an optional domain/status only. No URL, response
/// body, query, cookie, account or socket address is carried across FFI.
#[derive(Debug, serde::Serialize)]
pub(crate) struct Failure {
    pub code: &'static str,
    pub stage: &'static str,
    pub host: Option<String>,
    pub http_status: Option<u16>,
    pub cdn_errno: Option<i32>,
}
impl Failure {
    pub fn new(code: &'static str, stage: &'static str) -> Self {
        Self {
            code,
            stage,
            host: None,
            http_status: None,
            cdn_errno: None,
        }
    }
}
impl From<SessionError> for Failure {
    fn from(error: SessionError) -> Self {
        match error {
            SessionError::Terminal => Self::new("cancelled", "cancelled"),
            SessionError::MediaStorage => Self::new("media_storage", "storage"),
            SessionError::MediaFormat => Self::new("media_format", "format"),
            SessionError::MediaLimit => Self::new("media_limit", "limit"),
            _ => Self::new("media_unavailable", "local"),
        }
    }
}

/// CDN headers derived from the accepted session's platform profile, not UI input.
#[derive(Clone)]
pub(crate) struct HttpProfile {
    pub version: u32,
    pub os: String,
}
impl HttpProfile {
    pub fn headers(&self, sequence: u32) -> Option<Vec<(String, String)>> {
        if sequence == 0
            || self.os.is_empty()
            || self.os.len() > 128
            || !self.os.bytes().all(|b| b.is_ascii_graphic() || b == b' ')
        {
            return None;
        }
        Some(vec![
            ("Accept-Encoding".into(), "identity".into()),
            ("User-Agent".into(), "MicroMessenger Client".into()),
            ("C-Seq".into(), sequence.to_string()),
            ("X-TaskId".into(), sequence.to_string()),
            ("X-Client-Os".into(), self.os.clone()),
            ("X-Client-Version".into(), format!("{:X}", self.version)),
        ])
    }
}

/// Frozen account-owned source. Network I/O never holds the session-state lock.
pub(crate) struct Job {
    profile: HttpProfile,
    source: Option<wechat_protocol::moments::MomentMediaSource>,
    channels: Option<(
        wechat_protocol::ChannelsPost,
        wechat_protocol::NativeClient,
        wechat_protocol::transport::ProtocolTransport,
    )>,
    comment_emoji: Option<(
        wechat_protocol::moments::MomentCommentEmoji,
        Arc<dyn wechat_protocol::transport::HttpTransport>,
    )>,
    preview: bool,
    lease: wechat_protocol::AccountLease,
}
impl Job {
    pub fn new(
        source: wechat_protocol::moments::MomentMediaSource,
        preview: bool,
        lease: wechat_protocol::AccountLease,
        profile: HttpProfile,
    ) -> Self {
        Self {
            profile,
            source: Some(source),
            channels: None,
            comment_emoji: None,
            preview,
            lease,
        }
    }
    pub fn channels(
        post: wechat_protocol::ChannelsPost,
        client: wechat_protocol::NativeClient,
        transport: wechat_protocol::transport::ProtocolTransport,
        lease: wechat_protocol::AccountLease,
        profile: HttpProfile,
    ) -> Self {
        Self {
            source: None,
            channels: Some((post, client, transport)),
            comment_emoji: None,
            preview: false,
            lease,
            profile,
        }
    }
    pub fn comment_emoji(
        emoji: wechat_protocol::moments::MomentCommentEmoji,
        http: Arc<dyn wechat_protocol::transport::HttpTransport>,
        lease: wechat_protocol::AccountLease,
        profile: HttpProfile,
    ) -> Self {
        Self {
            profile,
            source: None,
            channels: None,
            comment_emoji: Some((emoji, http)),
            preview: false,
            lease,
        }
    }
    pub fn current(&self) -> bool {
        self.lease.current()
    }
    pub async fn run(
        &self,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
    ) -> Result<(Vec<u8>, &'static str), Failure> {
        let lease = self.lease.clone();
        let current = move || {
            lease.current()
                && allowed.load(Ordering::Acquire)
                && scope.load(Ordering::Acquire)
                && transfer.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal.into());
        }
        let cap = if self.preview {
            MAX_IMAGE_SOURCE
        } else {
            MAX_BYTES
        };
        let fetch = async {
            if let Some((post, client, transport)) = &self.channels {
                let fence_current = current.clone();
                let fence = move || {
                    anyhow::ensure!(fence_current(), "Moments Channels scope ended");
                    Ok(())
                };
                let page = client.channels_page_guarded(post, fence.clone()).await?;
                let ticket = client.channels_ticket_guarded(fence.clone()).await?;
                let material = client
                    .channels_media_guarded(post, &ticket, &page, fence.clone())
                    .await?;
                drop((page, ticket));
                let video = wechat_protocol::media::fetch_channels_video_async(
                    &material,
                    MAX_BYTES,
                    transport.http.as_ref(),
                    |_, _| fence(),
                )
                .await?;
                fence()?;
                Ok::<_, anyhow::Error>(video.bytes)
            } else {
                anyhow::bail!("Missing Channels capability")
            }
        };
        if let Some((emoji, http)) = &self.comment_emoji {
            let fetch_emoji = fetch_comment_emoji(emoji, http.as_ref());
            let bytes = tokio::select! {
                reply = fetch_emoji => reply?,
                () = async { while current() { tokio::time::sleep(std::time::Duration::from_millis(60)).await; } } => return Err(SessionError::Terminal.into()),
            };
            if !current() {
                return Err(SessionError::Terminal.into());
            }
            if bytes.starts_with(b"wxgf") {
                return display(bytes, true)
                    .ok_or_else(|| Failure::from(SessionError::MediaFormat));
            }
            if crate::stickers::valid_image(&bytes, false) {
                return Ok((bytes, "sticker"));
            }
            return display(bytes, true).ok_or_else(|| Failure::from(SessionError::MediaFormat));
        }
        let read = async {
            if self.channels.is_some() {
                tokio::time::timeout(std::time::Duration::from_secs(90), fetch)
                    .await
                    .map_err(|_| Failure::new("media_transport", "body"))?
                    .map_err(|_| Failure::new("media_channels", "resolve"))
            } else if let Some(source) = &self.source {
                crate::native_transport::moments_get(source, cap, &self.profile).await
            } else {
                Err(Failure::new("media_no_source", "url"))
            }
        };
        let bytes = tokio::select! {
            reply=read=>reply?,
            ()=async{while current(){tokio::time::sleep(std::time::Duration::from_millis(60)).await;}}=>return Err(SessionError::Terminal.into()),
        };
        if !current() {
            return Err(SessionError::Terminal.into());
        }
        let output = display(bytes, self.preview).ok_or_else(|| {
            let mut failure = Failure::from(SessionError::MediaFormat);
            failure.host = self
                .source
                .as_ref()
                .and_then(|s| wechat_protocol::moments::media_url(s.url()).ok())
                .and_then(|u| u.domain().map(str::to_owned));
            failure
        })?;
        if !current() {
            return Err(SessionError::Terminal.into());
        }
        Ok(output)
    }
}

pub(crate) const MAX_BYTES: usize = 32 * 1024 * 1024;
pub(crate) const MAX_IMAGE_SOURCE: usize = 12 * 1024 * 1024;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Input {
    pub account: String,
    pub generation: u64,
    pub post: String,
    pub version: String,
    pub index: u32,
    pub preview: bool,
    #[serde(default)]
    pub comment_index: Option<u32>,
    #[serde(default)]
    pub comment_kind: Option<String>,
}

async fn fetch_comment_emoji(
    emoji: &wechat_protocol::moments::MomentCommentEmoji,
    http: &dyn wechat_protocol::transport::HttpTransport,
) -> Result<Vec<u8>, Failure> {
    use wechat_protocol::transport::{HttpMethod, HttpRequest};
    let mut candidates: Vec<(&str, Option<&str>)> = Vec::new();
    if let (Some(enc_url), Some(aes_key)) = (emoji.encrypt_url(), emoji.aes_key()) {
        candidates.push((enc_url, Some(aes_key)));
    }
    if let Some(url) = emoji.url() {
        candidates.push((url, None));
    }
    if let Some(ext_url) = emoji.extern_url() {
        candidates.push((ext_url, None));
    }
    if let Some(thumb) = emoji.thumb_url() {
        candidates.push((thumb, None));
    }
    let mut last_error = Failure::new("media_no_source", "url");
    for (raw_url, aes_hex) in candidates {
        let parsed = wechat_protocol::media::validate_ios_sticker_url(raw_url)
            .or_else(|_| wechat_protocol::moments::media_url(raw_url));
        let Ok(url) = parsed else {
            continue;
        };
        let host = url.host_str().map(str::to_owned);
        let resp = http
            .send(HttpRequest {
                method: HttpMethod::Get,
                url,
                headers: vec![("Accept-Encoding".into(), "identity".into())],
                body: Vec::new(),
                timeout: std::time::Duration::from_secs(20),
                max_response_bytes: 4 * 1024 * 1024,
            })
            .await;
        let Ok(response) = resp else {
            let mut f = Failure::new("media_transport", "connect");
            f.host = host;
            last_error = f;
            continue;
        };
        if response.status != 200 {
            let mut f = Failure::new("media_http", "http");
            f.host = host;
            f.http_status = Some(response.status);
            last_error = f;
            continue;
        }
        let mut body = response.body;
        if let Some(hex_key) = aes_hex {
            let Some(key) = crate::moments::decode_hex_bytes(hex_key, 16) else {
                last_error = Failure::new("media_decode", "decode");
                continue;
            };
            if key.len() != 16 {
                last_error = Failure::new("media_decode", "decode");
                continue;
            }
            let Ok(decrypted) = wechat_protocol::crypto::cbc_decrypt(&body, &key) else {
                last_error = Failure::new("media_decode", "decode");
                continue;
            };
            body = decrypted;
        }
        return Ok(body);
    }
    Err(last_error)
}

/// Convert a bounded image to display JPEG, or retain a verified MP4. No
/// unverified remote locator or externally-referencing asset reaches Swift.
pub(crate) fn display(bytes: Vec<u8>, preview: bool) -> Option<(Vec<u8>, &'static str)> {
    use image::{ImageDecoder, ImageFormat};
    if bytes.is_empty() || bytes.len() > MAX_BYTES {
        return None;
    }
    let image = if let Ok(
        format @ (ImageFormat::Jpeg | ImageFormat::Png | ImageFormat::WebP | ImageFormat::Gif),
    ) = image::guess_format(&bytes)
    {
        if bytes.len() > MAX_IMAGE_SOURCE {
            return None;
        }
        let mut reader = image::ImageReader::with_format(Cursor::new(&bytes), format);
        let mut limits = image::Limits::default();
        limits.max_image_width = Some(16384);
        limits.max_image_height = Some(16384);
        limits.max_alloc = Some(160 * 1024 * 1024);
        reader.limits(limits);
        let mut decoder = reader.into_decoder().ok()?;
        let (w, h) = decoder.dimensions();
        if w == 0 || h == 0 || u64::from(w) * u64::from(h) > 32_000_000 {
            return None;
        }
        let orientation = decoder
            .orientation()
            .unwrap_or(image::metadata::Orientation::NoTransforms);
        let mut image = image::DynamicImage::from_decoder(decoder).ok()?;
        image.apply_orientation(orientation);
        Some(image)
    } else if bytes.starts_with(b"wxgf") && bytes.len() <= MAX_IMAGE_SOURCE {
        #[cfg(any(target_os = "ios", all(target_os = "macos", test)))]
        {
            crate::pictures::decode_wxgf(&bytes)
        }
        #[cfg(not(any(target_os = "ios", all(target_os = "macos", test))))]
        {
            None
        }
    } else {
        None
    };
    if let Some(image) = image {
        for edge in if preview { [320, 256] } else { [1600, 1024] } {
            let image = image.thumbnail(edge, edge);
            let mut output = Vec::new();
            image::codecs::jpeg::JpegEncoder::new_with_quality(&mut output, 82)
                .encode_image(&image)
                .ok()?;
            if output.len() <= if preview { 192 * 1024 } else { 1024 * 1024 } {
                return Some((output, "image"));
            }
        }
        return None;
    }
    if !preview && wechat_media::inspect_video_container(&bytes).ok() == Some("video/mp4") {
        Some((bytes, "video"))
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn moments_media_display_converts_supported_stills_and_bounds_preview() {
        use image::GenericImageView;
        for format in [
            image::ImageFormat::Png,
            image::ImageFormat::WebP,
            image::ImageFormat::Gif,
        ] {
            let image = image::DynamicImage::new_rgb8(900, 600);
            let mut bytes = Cursor::new(Vec::new());
            image.write_to(&mut bytes, format).unwrap();
            let (jpeg, kind) = display(bytes.into_inner(), true).unwrap();
            assert_eq!(kind, "image");
            assert!(jpeg.len() <= 192 * 1024);
            let decoded = image::load_from_memory(&jpeg).unwrap();
            let (w, h) = decoded.dimensions();
            assert!(w <= 320 && h <= 320);
        }
        assert!(display(vec![], false).is_none());
        assert!(display(b"<html>not media</html>".to_vec(), false).is_none());
    }
    #[test]
    fn moments_media_control_cannot_import_urls_or_truncate_indices() {
        let value = serde_json::json!({"account":"fixture","generation":1,"post":"100","version":"x","index":0,"preview":true,"url":"https://mmsns.qpic.cn/arbitrary"});
        assert!(serde_json::from_value::<Input>(value).is_err());
        let value = serde_json::json!({"account":"fixture","generation":1,"post":"100","version":"x","index":u64::MAX,"preview":true});
        assert!(serde_json::from_value::<Input>(value).is_err());
    }
    #[test]
    fn moments_media_movie_is_retained_only_for_explicit_open() {
        let bytes = include_bytes!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../native-client-rust/crates/wechat-simulator/fixtures/sample.mp4"
        ))
        .to_vec();
        assert!(display(bytes.clone(), true).is_none());
        let (result, kind) = display(bytes.clone(), false).unwrap();
        assert_eq!(kind, "video");
        assert_eq!(result, bytes);
    }
    #[test]
    fn moments_media_http_headers_use_session_profile_and_no_credentials() {
        let profile = HttpProfile {
            version: 0xF2745F1A,
            os: "fixture-os".into(),
        };
        let headers = profile.headers(7).unwrap();
        assert_eq!(
            headers,
            vec![
                ("Accept-Encoding".into(), "identity".into()),
                ("User-Agent".into(), "MicroMessenger Client".into()),
                ("C-Seq".into(), "7".into()),
                ("X-TaskId".into(), "7".into()),
                ("X-Client-Os".into(), "fixture-os".into()),
                ("X-Client-Version".into(), "F2745F1A".into()),
            ]
        );
        assert!(profile.headers(0).is_none());
        for os in ["", "bad\r\nCookie: secret", "非法"] {
            assert!(HttpProfile {
                version: 1,
                os: os.into()
            }
            .headers(1)
            .is_none());
        }
    }
    #[test]
    fn moments_media_wxgf_reuses_native_still_decoder_and_rejects_malformed_data() {
        let bytes = include_bytes!(
            "../../../native-client-rust/crates/wechat-media/tests/fixtures/static.wxgf"
        )
        .to_vec();
        for preview in [true, false] {
            let (jpeg, kind) = display(bytes.clone(), preview).unwrap();
            assert_eq!(kind, "image");
            assert!(image::load_from_memory(&jpeg).is_ok());
        }
        assert!(display(b"wxgf-invalid".to_vec(), true).is_none());
    }
    #[test]
    fn moments_sns_parameters_and_decryption_feed_verified_image_and_video_display() {
        let xml = r#"<TimeLineObject><ContentObject><mediaList><media><type>6</type><enc key="1">1</enc><url>https://shzjwxsns.video.qq.com/fixture.mp4</url></media></mediaList></ContentObject></TimeLineObject>"#;
        let raw = wechat_protocol::protobuf::message(&[
            wechat_protocol::protobuf::uint(1, 100),
            wechat_protocol::protobuf::bytes(2, b"fixture_publisher"),
            wechat_protocol::protobuf::bytes(5, &wechat_protocol::protobuf::buffer(xml.as_bytes())),
        ])
        .unwrap();
        let post = wechat_protocol::moments::decode_post(&raw, "fixture_self").unwrap();
        let source = post.media[0].material(false).unwrap();
        let original = include_bytes!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../native-client-rust/crates/wechat-simulator/fixtures/sample.mp4"
        ))
        .to_vec();
        for full in [false, true] {
            let mut cipher = original.clone();
            let count = if full {
                cipher.len()
            } else {
                cipher.len().min(1024)
            };
            wechat_media::channels::sns_xor(&mut cipher[..count], 1);
            source
                .decode(&mut cipher, full, (!full).then_some(count))
                .unwrap();
            assert_eq!(cipher, original);
            assert!(display(cipher.clone(), true).is_none());
            let (video, kind) = display(cipher, false).unwrap();
            assert_eq!(kind, "video");
            assert_eq!(video, original);
        }
        let image = image::DynamicImage::new_rgb8(30, 20);
        let mut plain = Cursor::new(Vec::new());
        image.write_to(&mut plain, image::ImageFormat::Png).unwrap();
        let plain = plain.into_inner();
        let mut cipher = plain.clone();
        wechat_media::channels::sns_xor(&mut cipher, 1);
        source.decode(&mut cipher, true, None).unwrap();
        assert_eq!(cipher, plain);
        assert_eq!(display(cipher, true).unwrap().1, "image");
    }
}
