use crate::guarded_client::NativeClientGuardedExt;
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
    source: Option<wechat_ext_moments::MomentMediaSource>,
    channels: Option<(
        wechat_protocol::ChannelsPost,
        wechat_protocol::NativeClient,
        wechat_protocol::transport::ProtocolTransport,
    )>,
    comment_emoji: Option<(
        wechat_ext_moments::MomentCommentEmoji,
        wechat_protocol::NativeClient,
        Arc<dyn wechat_protocol::transport::HttpTransport>,
    )>,
    preview: bool,
    lease: wechat_protocol::AccountLease,
}
impl Job {
    pub fn new(
        source: wechat_ext_moments::MomentMediaSource,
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
        emoji: wechat_ext_moments::MomentCommentEmoji,
        client: wechat_protocol::NativeClient,
        http: Arc<dyn wechat_protocol::transport::HttpTransport>,
        lease: wechat_protocol::AccountLease,
        profile: HttpProfile,
    ) -> Self {
        Self {
            profile,
            source: None,
            channels: None,
            comment_emoji: Some((emoji, client, http)),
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
        if let Some((emoji, client, http)) = &self.comment_emoji {
            let fetch_emoji = fetch_comment_emoji(emoji, client, http.as_ref(), &current);
            let result = tokio::select! {
                reply = fetch_emoji => reply?,
                () = async { while current() { tokio::time::sleep(std::time::Duration::from_millis(60)).await; } } => return Err(SessionError::Terminal.into()),
            };
            if !current() {
                return Err(SessionError::Terminal.into());
            }
            return Ok(result);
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
                .and_then(|s| wechat_ext_moments::media_url(s.url()).ok())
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

fn decode_comment_emoji_bytes(bytes: Vec<u8>) -> Option<(Vec<u8>, &'static str)> {
    if bytes.starts_with(b"wxgf") {
        return display(bytes, true);
    }
    if crate::stickers::valid_image(&bytes, false) {
        return Some((bytes, "sticker"));
    }
    display(bytes, true)
}

fn decrypt_comment_emoji_candidates(
    ciphertext: &[u8],
    aes_hex: &str,
) -> Option<(Vec<u8>, &'static str)> {
    let key = crate::moments::decode_hex_bytes(aes_hex, 16)?;
    if key.len() != 16 {
        return None;
    }
    if let Ok(plain) = wechat_protocol::crypto::cbc_decrypt(ciphertext, &key) {
        if let Some(decoded) = decode_comment_emoji_bytes(plain) {
            return Some(decoded);
        }
    }
    {
        use aes::cipher::{block_padding::Pkcs7, BlockDecryptMut, KeyIvInit};
        type Aes128CbcDec = cbc::Decryptor<aes::Aes128>;
        if let Ok(dec) = Aes128CbcDec::new_from_slices(&key, &[0u8; 16]) {
            if let Ok(plain) = dec.decrypt_padded_vec_mut::<Pkcs7>(ciphertext) {
                if let Some(decoded) = decode_comment_emoji_bytes(plain) {
                    return Some(decoded);
                }
            }
        }
    }
    {
        use aes::cipher::{BlockDecrypt, KeyInit};
        if !ciphertext.is_empty() && ciphertext.len().is_multiple_of(16) {
            if let Ok(cipher) = aes::Aes128::new_from_slice(&key) {
                let mut buf = ciphertext.to_vec();
                for chunk in buf.as_chunks_mut::<16>().0 {
                    cipher.decrypt_block(aes::Block::from_mut_slice(chunk));
                }
                if let Some(&pad) = buf.last() {
                    let pad_len = pad as usize;
                    if (1..=16).contains(&pad_len) && buf.len() >= pad_len {
                        let end = buf.len() - pad_len;
                        if buf[end..].iter().all(|&b| b as usize == pad_len) {
                            buf.truncate(end);
                            if let Some(decoded) = decode_comment_emoji_bytes(buf) {
                                return Some(decoded);
                            }
                        }
                    }
                }
            }
        }
    }
    decode_comment_emoji_bytes(ciphertext.to_vec())
}

async fn fetch_emoji_http_bytes(
    raw_url: &str,
    http: &dyn wechat_protocol::transport::HttpTransport,
) -> Result<Vec<u8>, Failure> {
    use wechat_protocol::transport::{HttpMethod, HttpRequest};
    let mut candidates = vec![raw_url.to_owned()];
    if let Some(rest) = raw_url.strip_prefix("http://") {
        candidates.push(format!("https://{rest}"));
    } else if let Some(rest) = raw_url.strip_prefix("https://") {
        candidates.push(format!("http://{rest}"));
    }
    let mut last_error = Failure::new("media_no_source", "url");
    for candidate in candidates {
        let parsed = wechat_ext_compat::media_ext::validate_ios_sticker_url(&candidate)
            .or_else(|_| wechat_ext_moments::media_url(&candidate));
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
                max_response_bytes: 8 * 1024 * 1024,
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
        if response.body.is_empty() {
            last_error = Failure::new("media_decode", "decode");
            continue;
        }
        return Ok(response.body);
    }
    Err(last_error)
}

async fn try_emoji_sources(
    url: Option<&str>,
    encrypt_url: Option<&str>,
    aes_key: Option<&str>,
    extern_url: Option<&str>,
    thumb_url: Option<&str>,
    http: &dyn wechat_protocol::transport::HttpTransport,
    current: &impl Fn() -> bool,
) -> Result<(Vec<u8>, &'static str), Failure> {
    let mut candidates: Vec<(&str, Option<&str>)> = Vec::new();
    if let Some(u) = url {
        candidates.push((u, None));
    }
    if let (Some(enc_url), Some(key)) = (encrypt_url, aes_key) {
        candidates.push((enc_url, Some(key)));
    }
    if let Some(ext_url) = extern_url {
        candidates.push((ext_url, aes_key));
    }
    if let Some(thumb) = thumb_url {
        candidates.push((thumb, None));
    }
    let mut last_error = Failure::new("media_no_source", "url");
    for (raw_url, maybe_aes) in candidates {
        if !current() {
            return Err(SessionError::Terminal.into());
        }
        let body = match fetch_emoji_http_bytes(raw_url, http).await {
            Ok(bytes) => bytes,
            Err(err) => {
                last_error = err;
                continue;
            }
        };
        let decoded = if let Some(hex_key) = maybe_aes {
            decrypt_comment_emoji_candidates(&body, hex_key)
                .or_else(|| decode_comment_emoji_bytes(body))
        } else {
            decode_comment_emoji_bytes(body)
        };
        if let Some(result) = decoded {
            return Ok(result);
        }
        last_error = Failure::new("media_decode", "decode");
    }
    Err(last_error)
}

async fn fetch_comment_emoji(
    emoji: &wechat_ext_moments::MomentCommentEmoji,
    client: &wechat_protocol::NativeClient,
    http: &dyn wechat_protocol::transport::HttpTransport,
    current: &impl Fn() -> bool,
) -> Result<(Vec<u8>, &'static str), Failure> {
    let first_err = match try_emoji_sources(
        emoji.url(),
        emoji.encrypt_url(),
        emoji.aes_key(),
        emoji.extern_url(),
        emoji.thumb_url(),
        http,
        current,
    )
    .await
    {
        Ok(result) => return Ok(result),
        Err(err) => err,
    };

    if !current() {
        return Err(SessionError::Terminal.into());
    }

    let valid_md5 =
        emoji.md5.len() == 32 && emoji.md5.bytes().all(|b| b.is_ascii_hexdigit());
    if valid_md5 {
        if let Ok(req) = wechat_protocol::custom_stickers::custom_sticker_metadata_request(
            std::slice::from_ref(&emoji.md5),
        ) {
            if let Ok(Ok(raw)) = tokio::time::timeout(
                std::time::Duration::from_secs(15),
                client.custom_stickers_raw(&req),
            )
            .await
            {
                if let Ok(page) = wechat_protocol::custom_stickers::decode_custom_stickers(&raw) {
                    if let Some(meta) = page
                        .metadata
                        .iter()
                        .find(|m| m.id.eq_ignore_ascii_case(&emoji.md5))
                    {
                        let item = wechat_protocol::protobuf::decode(&meta.raw).ok();
                        let field_str = |num: u32| -> Option<String> {
                            let fields = item.as_ref()?;
                            let bytes =
                                wechat_protocol::protobuf::optional_data(fields, num).ok()??;
                            std::str::from_utf8(bytes)
                                .ok()
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(str::to_owned)
                        };
                        let fresh_url = meta
                            .original_url
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty());
                        let fresh_thumb = meta
                            .thumbnail_url
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty());
                        let fresh_enc = field_str(5);
                        let fresh_aes = field_str(6);
                        let fresh_ext = field_str(8);
                        if let Ok(result) = try_emoji_sources(
                            fresh_url,
                            fresh_enc.as_deref(),
                            fresh_aes.as_deref(),
                            fresh_ext.as_deref(),
                            fresh_thumb,
                            http,
                            current,
                        )
                        .await
                        {
                            return Ok(result);
                        }
                    }
                }
            }
        }
    }

    Err(first_err)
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
            "/../../../Fixtures/sample.mp4"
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
        let bytes = include_bytes!("../../../../Fixtures/static.wxgf").to_vec();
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
        let post = wechat_ext_moments::decode_post(&raw, "fixture_self").unwrap();
        let source = post.media[0].material(false).unwrap();
        let original = include_bytes!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../Fixtures/sample.mp4"
        ))
        .to_vec();
        for full in [false, true] {
            let mut cipher = original.clone();
            let count = if full {
                cipher.len()
            } else {
                cipher.len().min(1024)
            };
            wechat_ext_moments::crypto_helpers::sns_xor(&mut cipher[..count], 1);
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
        wechat_ext_moments::crypto_helpers::sns_xor(&mut cipher, 1);
        source.decode(&mut cipher, true, None).unwrap();
        assert_eq!(cipher, plain);
        assert_eq!(display(cipher, true).unwrap().1, "image");
    }

    #[test]
    fn comment_emoji_skips_undecodable_wxgf_and_falls_back_to_plain_or_thumb() {
        assert!(decode_comment_emoji_bytes(b"wxgf-invalid-or-animated".to_vec()).is_none());

        let still_wxgf = include_bytes!("../../../../Fixtures/static.wxgf").to_vec();
        let (jpeg, kind) = decode_comment_emoji_bytes(still_wxgf).unwrap();
        assert_eq!(kind, "image");
        assert!(image::load_from_memory(&jpeg).is_ok());

        let img = image::DynamicImage::new_rgb8(16, 16);
        let mut png = Cursor::new(Vec::new());
        img.write_to(&mut png, image::ImageFormat::Png).unwrap();
        let png = png.into_inner();
        let (out, kind) = decode_comment_emoji_bytes(png.clone()).unwrap();
        assert_eq!(kind, "sticker");
        assert_eq!(out, png);
    }

    #[test]
    fn comment_emoji_aes_decrypt_supports_zero_iv_and_ecb() {
        use aes::cipher::{block_padding::Pkcs7, BlockEncrypt, BlockEncryptMut, KeyInit, KeyIvInit};

        let img = image::DynamicImage::new_rgb8(16, 16);
        let mut png = Cursor::new(Vec::new());
        img.write_to(&mut png, image::ImageFormat::Png).unwrap();
        let plain = png.into_inner();

        let key_hex = "000102030405060708090a0b0c0d0e0f";
        let key: [u8; 16] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];

        // 1. Zero-IV CBC
        type Aes128CbcEnc = cbc::Encryptor<aes::Aes128>;
        let cbc_zero = Aes128CbcEnc::new_from_slices(&key, &[0u8; 16])
            .unwrap()
            .encrypt_padded_vec_mut::<Pkcs7>(&plain);
        let (dec_cbc, kind_cbc) = decrypt_comment_emoji_candidates(&cbc_zero, key_hex).unwrap();
        assert_eq!(kind_cbc, "sticker");
        assert_eq!(dec_cbc, plain);

        // 2. ECB with PKCS7 padding
        let pad = 16 - (plain.len() % 16);
        let mut ecb_buf = plain.clone();
        ecb_buf.resize(plain.len() + pad, pad as u8);
        let cipher = aes::Aes128::new_from_slice(&key).unwrap();
        for chunk in ecb_buf.as_chunks_mut::<16>().0 {
            cipher.encrypt_block(aes::Block::from_mut_slice(chunk));
        }
        let (dec_ecb, kind_ecb) = decrypt_comment_emoji_candidates(&ecb_buf, key_hex).unwrap();
        assert_eq!(kind_ecb, "sticker");
        assert_eq!(dec_ecb, plain);
    }
}
