//! Protocol-bridge dispatcher for Tier 1 & Tier 2 mobile extension features.

use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};

use base64::{engine::general_purpose::STANDARD, Engine};
use serde::Deserialize;
use serde_json::{json, Value};
use wechat_ext_compat::{
    cat1_ext, ecosystem_ext, group_advanced, location_ext, openim_ext, profile_ext,
    status_notify_ext, voice_trans,
};
use wechat_protocol::wire;

use crate::guarded_client::NativeClientGuardedExt;
use crate::native_session::{classify, NativeSession, SessionError};

#[derive(Debug)]
pub(crate) enum MobileFeatureError {
    Session(SessionError),
    Detail(String),
}

fn classify_mobile_error(error: anyhow::Error) -> MobileFeatureError {
    if wechat_ext_rpc::is_session_rejected_any(&error) || wechat_protocol::is_session_rejected(&error)
    {
        return MobileFeatureError::Session(SessionError::ServiceRequiresApproval);
    }
    if let Some(rej) = wechat_ext_rpc::ExtensionServiceRejected::find(&error) {
        let top = error.to_string();
        let rej_str = rej.to_string();
        let detail = if top != rej_str && !top.trim().is_empty() {
            format!("{} (ret={}: {})", rej.service.label(), rej.code, top.trim())
        } else {
            format!("{} (ret={})", rej.service.label(), rej.code)
        };
        return MobileFeatureError::Detail(detail.chars().take(180).collect());
    }
    if let Some(rej) = wechat_protocol::ServiceRejected::find(&error) {
        return MobileFeatureError::Detail(
            format!("{} (ret={})", rej.service.label(), rej.code)
                .chars()
                .take(180)
                .collect(),
        );
    }
    for cause in error.chain() {
        let msg = cause.to_string();
        if msg.contains("Unsupported native route") {
            return MobileFeatureError::Detail("本地路由未开放 (Unsupported native route)".into());
        }
        if msg.starts_with("Native shortlink HTTP status ") {
            return MobileFeatureError::Detail(format!("网络请求失败 ({msg})"));
        }
    }
    let fallback = classify(anyhow::anyhow!(error.to_string()));
    if matches!(fallback, SessionError::TransportUnavailable) {
        return MobileFeatureError::Detail("网络连接中断或超时，请重试".into());
    }
    let summary = error
        .to_string()
        .lines()
        .next()
        .unwrap_or("请求失败")
        .trim()
        .to_owned();
    let msg = if summary.is_empty() {
        "请求失败".into()
    } else {
        summary.chars().take(160).collect()
    };
    MobileFeatureError::Detail(msg)
}

const FINDER_VIDEO_MAX_BYTES: usize = 1024 * 1024 * 1024;
const FINDER_VIDEO_CACHE_MAX_BYTES: u64 = 512 * 1024 * 1024;
const FINDER_VIDEO_PREFIX_LEN: usize = 131_072;

fn normalize_finder_video_url(media_url: &str) -> Result<reqwest::Url, MobileFeatureError> {
    let mut url = reqwest::Url::parse(media_url.trim())
        .map_err(|_| MobileFeatureError::Detail("视频地址无效".into()))?;
    if !matches!(url.scheme(), "http" | "https") || !url.username().is_empty() || url.password().is_some() {
        return Err(MobileFeatureError::Detail("视频地址无效".into()));
    }
    let Some(host) = url.host_str().map(str::to_ascii_lowercase) else {
        return Err(MobileFeatureError::Detail("视频地址不受信任".into()));
    };
    let trusted = host == "qq.com"
        || host.ends_with(".qq.com")
        || host.ends_with(".wechat.com")
        || host.ends_with(".weixin.qq.com")
        || host.ends_with(".gtimg.com")
        || host.ends_with(".qpic.cn")
        || host.ends_with(".myqcloud.com")
        || host.ends_with(".qcloudcdn.com");
    if !trusted {
        return Err(MobileFeatureError::Detail("视频地址不受信任".into()));
    }
    if host == "wxapp.tc.qq.com" {
        let _ = url.set_host(Some("finder.video.qq.com"));
    }
    let _ = url.set_scheme("https");
    Ok(url)
}

fn looks_like_mp4_header(bytes: &[u8]) -> bool {
    bytes.len() >= 12
        && matches!(
            &bytes[4..8],
            b"ftyp" | b"moov" | b"mdat" | b"wide" | b"free" | b"skip" | b"styp" | b"pdin" | b"uuid"
        )
}

fn looks_like_playable_video_container(bytes: &[u8]) -> bool {
    if looks_like_mp4_header(bytes) {
        return true;
    }
    bytes.len() >= 16
        && (bytes.starts_with(b"FLV\x01")
            || bytes.starts_with(&[0x1a, 0x45, 0xdf, 0xa3])
            || (bytes[0] == 0x47 && bytes.get(188) == Some(&0x47)))
}

fn looks_like_html_or_text_error(bytes: &[u8]) -> bool {
    let sample = &bytes[..bytes.len().min(96)];
    let trimmed = std::str::from_utf8(sample)
        .ok()
        .map(|s| s.trim_start().to_ascii_lowercase());
    trimmed.is_some_and(|s| {
        s.starts_with("<html")
            || s.starts_with("<!doc")
            || s.starts_with("<?xml")
            || s.starts_with("{\"err")
            || s.starts_with("error")
    })
}

fn decrypt_and_validate_finder_prefix(prefix: &mut [u8], key: Option<u64>) -> Result<(), MobileFeatureError> {
    if prefix.len() < 256 {
        return Err(MobileFeatureError::Detail("视频内容为空".into()));
    }
    if let Some(seed) = key {
        if !looks_like_mp4_header(prefix) {
            let stream = wechat_media::channels::channels_prefix_keystream(seed);
            wechat_media::channels::apply_channels_prefix(prefix, 0, &stream);
        }
    }
    if looks_like_html_or_text_error(prefix) || !looks_like_playable_video_container(prefix) {
        return Err(MobileFeatureError::Detail("视频解密校验失败（链接可能已过期）".into()));
    }
    Ok(())
}

fn prune_temp_media_cache(dir: &std::path::Path, max_total_bytes: u64, allowed_exts: &[&str]) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    let mut files: Vec<(std::path::PathBuf, u64, std::time::SystemTime)> = Vec::new();
    let mut total: u64 = 0;
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(ext) = path.extension().and_then(|s| s.to_str()) else {
            continue;
        };
        if ext == "part" {
            let _ = std::fs::remove_file(&path);
            continue;
        }
        if !allowed_exts.iter().any(|allowed| ext.eq_ignore_ascii_case(allowed)) {
            continue;
        }
        if let Ok(meta) = entry.metadata() {
            let len = meta.len();
            let modified = meta.modified().unwrap_or(std::time::UNIX_EPOCH);
            total = total.saturating_add(len);
            files.push((path, len, modified));
        }
    }
    if total <= max_total_bytes {
        return;
    }
    files.sort_by_key(|(_, _, t)| *t);
    for (path, len, _) in files {
        if total <= max_total_bytes {
            break;
        }
        if std::fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(len);
        }
    }
}

fn prune_finder_video_cache(dir: &std::path::Path, max_total_bytes: u64) {
    prune_temp_media_cache(dir, max_total_bytes, &["mp4"]);
}

fn finder_video_http_client() -> Result<&'static reqwest::Client, MobileFeatureError> {
    static CLIENT: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
    if let Some(client) = CLIENT.get() {
        return Ok(client);
    }
    let built = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(45))
        .redirect(reqwest::redirect::Policy::limited(5))
        .build()
        .map_err(|e| MobileFeatureError::Detail(e.to_string()))?;
    Ok(CLIENT.get_or_init(|| built))
}

/// Download a Finder (视频号) MP4, decrypt its ISAAC64-XOR prefix when a `decode_key` is given,
/// and return a local temporary file path playable by AVPlayer.
async fn prepare_finder_video(media_url: &str, decode_key: Option<&str>) -> Result<String, MobileFeatureError> {
    use std::io::Write;

    let url = normalize_finder_video_url(media_url)?;
    let normalized_str = url.as_str().to_owned();
    let key = decode_key
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| s.parse::<u64>().ok())
        .filter(|k| *k != 0);
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in normalized_str
        .as_bytes()
        .iter()
        .chain(decode_key.unwrap_or("").as_bytes())
    {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    let dir = std::env::temp_dir().join("xm-finder-cache");
    std::fs::create_dir_all(&dir).map_err(|e| MobileFeatureError::Detail(format!("无法创建缓存目录: {e}")))?;
    let path = dir.join(format!("{hash:016x}.mp4"));
    if path.metadata().map(|m| m.len() > 1024).unwrap_or(false) {
        let mut head = [0u8; 256];
        let valid_cached = std::fs::File::open(&path)
            .and_then(|mut f| std::io::Read::read(&mut f, &mut head))
            .map(|n| looks_like_playable_video_container(&head[..n]))
            .unwrap_or(false);
        if valid_cached {
            return Ok(path.to_string_lossy().into_owned());
        }
        let _ = std::fs::remove_file(&path);
    }
    prune_finder_video_cache(&dir, FINDER_VIDEO_CACHE_MAX_BYTES);
    let client = finder_video_http_client()?;
    let mut resp = client
        .get(url)
        .header("Accept-Encoding", "identity")
        .header("User-Agent", "MicroMessenger/8.0.81 CFNetwork Darwin")
        .header("Referer", "https://channels.weixin.qq.com/")
        .send()
        .await
        .map_err(|e| MobileFeatureError::Detail(format!("视频下载失败: {e}")))?;
    if !resp.status().is_success() {
        return Err(MobileFeatureError::Detail(format!("视频下载失败 ({})", resp.status().as_u16())));
    }
    if let Some(x_errno) = resp
        .headers()
        .get("x-errno")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|v| !v.is_empty() && *v != "0")
    {
        return Err(MobileFeatureError::Detail(format!("视频下载受限 (x-errno={x_errno})")));
    }
    if resp.content_length().is_some_and(|l| l as usize > FINDER_VIDEO_MAX_BYTES) {
        return Err(MobileFeatureError::Detail("视频文件过大".into()));
    }
    let tmp = path.with_extension("part");
    let _ = std::fs::remove_file(&tmp);
    let mut prefix: Vec<u8> = Vec::with_capacity(FINDER_VIDEO_PREFIX_LEN.min(131_072));
    let mut writer: Option<std::io::BufWriter<std::fs::File>> = None;
    let mut total_bytes: usize = 0;

    while let Some(chunk) = resp
        .chunk()
        .await
        .map_err(|e| {
            drop(writer.take());
            let _ = std::fs::remove_file(&tmp);
            MobileFeatureError::Detail(format!("视频下载失败: {e}"))
        })?
    {
        total_bytes = total_bytes.saturating_add(chunk.len());
        if total_bytes > FINDER_VIDEO_MAX_BYTES {
            drop(writer.take());
            let _ = std::fs::remove_file(&tmp);
            return Err(MobileFeatureError::Detail("视频文件过大".into()));
        }
        if let Some(w) = writer.as_mut() {
            if let Err(e) = w.write_all(&chunk) {
                drop(writer.take());
                let _ = std::fs::remove_file(&tmp);
                return Err(MobileFeatureError::Detail(format!("写入失败: {e}")));
            }
            continue;
        }
        let need = FINDER_VIDEO_PREFIX_LEN.saturating_sub(prefix.len());
        let take = need.min(chunk.len());
        prefix.extend_from_slice(&chunk[..take]);
        if prefix.len() >= FINDER_VIDEO_PREFIX_LEN {
            decrypt_and_validate_finder_prefix(&mut prefix, key)?;
            let file = std::fs::File::create(&tmp).map_err(|e| MobileFeatureError::Detail(format!("写入失败: {e}")))?;
            let mut w = std::io::BufWriter::with_capacity(256 * 1024, file);
            if let Err(e) = w.write_all(&prefix).and_then(|_| w.write_all(&chunk[take..])) {
                drop(w);
                let _ = std::fs::remove_file(&tmp);
                return Err(MobileFeatureError::Detail(format!("写入失败: {e}")));
            }
            prefix.clear();
            writer = Some(w);
        }
    }

    if writer.is_none() {
        decrypt_and_validate_finder_prefix(&mut prefix, key)?;
        let file = std::fs::File::create(&tmp).map_err(|e| MobileFeatureError::Detail(format!("写入失败: {e}")))?;
        let mut w = std::io::BufWriter::with_capacity(256 * 1024, file);
        if let Err(e) = w.write_all(&prefix) {
            drop(w);
            let _ = std::fs::remove_file(&tmp);
            return Err(MobileFeatureError::Detail(format!("写入失败: {e}")));
        }
        writer = Some(w);
    }

    if let Some(mut w) = writer {
        if let Err(e) = w.flush() {
            drop(w);
            let _ = std::fs::remove_file(&tmp);
            return Err(MobileFeatureError::Detail(format!("写入失败: {e}")));
        }
    }
    std::fs::rename(&tmp, &path).map_err(|e| {
        let _ = std::fs::remove_file(&tmp);
        MobileFeatureError::Detail(format!("写入失败: {e}"))
    })?;
    Ok(path.to_string_lossy().into_owned())
}

pub(crate) fn finder_prefix_keystream_info(
    media_url: &str,
    decode_key: Option<&str>,
) -> Result<Value, MobileFeatureError> {
    use base64::Engine as _;

    let url = normalize_finder_video_url(media_url)?;
    let key = decode_key
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| s.parse::<u64>().ok())
        .filter(|k| *k != 0);
    let keystream_b64 = key.map(|seed| {
        let stream = wechat_media::channels::channels_prefix_keystream(seed);
        let mut zeros = vec![0u8; 131_072];
        wechat_media::channels::apply_channels_prefix(&mut zeros, 0, &stream);
        base64::engine::general_purpose::STANDARD.encode(&zeros)
    });
    Ok(json!({
        "finderVideo": {
            "normalizedUrl": url.as_str(),
            "keystreamBase64": keystream_b64,
        }
    }))
}

const EMOJI_SEARCH_MAX_BYTES: usize = 4 * 1024 * 1024 + 16;
const EMOJI_SEARCH_CACHE_MAX_BYTES: u64 = 64 * 1024 * 1024;
const EMOJI_CACHE_EXTS: &[&str] = &["gif", "png", "jpg", "wxgf"];

fn emoji_search_http_client() -> Result<&'static reqwest::Client, MobileFeatureError> {
    static CLIENT: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
    if let Some(client) = CLIENT.get() {
        return Ok(client);
    }
    let built = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(30))
        .redirect(reqwest::redirect::Policy::limited(3))
        .build()
        .map_err(|e| MobileFeatureError::Detail(e.to_string()))?;
    Ok(CLIENT.get_or_init(|| built))
}

fn emoji_url_allowed(url: &reqwest::Url) -> bool {
    matches!(url.scheme(), "https" | "http")
        && matches!(
            url.host(),
            Some(url::Host::Domain(domain))
                if !domain.eq_ignore_ascii_case("localhost") && !domain.ends_with(".local")
        )
}

fn detected_emoji_ext(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        Some("gif")
    } else if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("png")
    } else if bytes.starts_with(&[0xff, 0xd8, 0xff]) {
        Some("jpg")
    } else if bytes.starts_with(b"wxgf") {
        Some("wxgf")
    } else if bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP") {
        Some("webp")
    } else {
        None
    }
}

const EMOJI_WEBP_MAX_DIM: u32 = 4096;
const EMOJI_WEBP_MAX_ALLOC_BYTES: u64 = 64 * 1024 * 1024;

#[derive(Debug)]
enum EmojiReadError {
    TooLarge,
    Transport,
}

async fn read_emoji_response_bounded(
    mut resp: reqwest::Response,
    max_bytes: usize,
) -> Result<Vec<u8>, EmojiReadError> {
    if resp.content_length().is_some_and(|l| l > max_bytes as u64) {
        return Err(EmojiReadError::TooLarge);
    }
    let cap = resp
        .content_length()
        .map(|l| (l as usize).min(max_bytes))
        .unwrap_or(0)
        .min(256 * 1024);
    let mut out = Vec::with_capacity(cap);
    while let Some(chunk) = resp.chunk().await.map_err(|_| EmojiReadError::Transport)? {
        if out.len().saturating_add(chunk.len()) > max_bytes {
            return Err(EmojiReadError::TooLarge);
        }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

fn decode_webp_to_png_bounded(raw: &[u8]) -> Result<Vec<u8>, String> {
    let mut reader = image::ImageReader::with_format(
        std::io::Cursor::new(raw),
        image::ImageFormat::WebP,
    );
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(EMOJI_WEBP_MAX_DIM);
    limits.max_image_height = Some(EMOJI_WEBP_MAX_DIM);
    limits.max_alloc = Some(EMOJI_WEBP_MAX_ALLOC_BYTES);
    reader.limits(limits);
    let img = reader.decode().map_err(|e| format!("WebP 解码失败: {e}"))?;
    let mut png = Vec::new();
    img.write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
        .map_err(|e| format!("PNG 编码失败: {e}"))?;
    Ok(png)
}

async fn prepare_emoji_sticker(
    md5: Option<&str>,
    url: Option<&str>,
    encrypt_url: Option<&str>,
    aes_key: Option<&str>,
    thumb_url: Option<&str>,
    extern_url: Option<&str>,
) -> Result<String, MobileFeatureError> {
    let md5_s = md5.unwrap_or("").trim();
    let aes_s = aes_key.unwrap_or("").trim();
    let candidates: [(&str, Option<&str>, Option<&str>); 4] = [
        ("url", url, None),
        ("encrypt", encrypt_url, (!aes_s.is_empty()).then_some(aes_s)),
        ("extern", extern_url, (!aes_s.is_empty()).then_some(aes_s)),
        ("thumb", thumb_url, None),
    ];

    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for part in [md5_s, url.unwrap_or(""), encrypt_url.unwrap_or(""), aes_s, extern_url.unwrap_or(""), thumb_url.unwrap_or("")] {
        hash ^= 0xff;
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        for &b in part.as_bytes() {
            hash ^= u64::from(b);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
    let dir = std::env::temp_dir().join("xm-emoji-search-cache");
    std::fs::create_dir_all(&dir).map_err(|e| MobileFeatureError::Detail(format!("无法创建表情缓存目录: {e}")))?;

    for ext in ["gif", "png", "jpg", "wxgf"] {
        let cached = dir.join(format!("{hash:016x}.{ext}"));
        if cached.metadata().map(|m| m.len() > 32).unwrap_or(false) {
            return Ok(cached.to_string_lossy().into_owned());
        }
    }

    prune_temp_media_cache(&dir, EMOJI_SEARCH_CACHE_MAX_BYTES, EMOJI_CACHE_EXTS);
    let client = emoji_search_http_client()?;

    let mut last_err: Option<String> = None;
    for (_, raw_opt, key_opt) in candidates {
        let Some(raw_url) = raw_opt.map(str::trim).filter(|s| !s.is_empty()) else {
            continue;
        };
        let Ok(parsed) = reqwest::Url::parse(raw_url) else {
            continue;
        };
        if !emoji_url_allowed(&parsed) {
            continue;
        }
        let resp = match client
            .get(parsed)
            .header("User-Agent", "MicroMessenger/8.0.81 CFNetwork Darwin")
            .send()
            .await
        {
            Ok(r) => r,
            Err(e) => {
                last_err = Some(format!("表情下载失败: {e}"));
                continue;
            }
        };
        if !resp.status().is_success() {
            last_err = Some(format!("表情下载失败 ({})", resp.status().as_u16()));
            continue;
        }
        if resp.content_length().is_some_and(|l| l as usize > EMOJI_SEARCH_MAX_BYTES) {
            last_err = Some("表情文件过大".into());
            continue;
        }
        let raw_bytes = match read_emoji_response_bounded(resp, EMOJI_SEARCH_MAX_BYTES).await {
            Ok(b) if !b.is_empty() => b,
            Ok(_) => continue,
            Err(EmojiReadError::TooLarge) => {
                last_err = Some("表情文件过大".into());
                continue;
            }
            Err(EmojiReadError::Transport) => continue,
        };

        let resolved: Option<Vec<u8>> = if crate::stickers::valid_original(&raw_bytes) {
            Some(raw_bytes)
        } else if let Some(key) = key_opt.and_then(crate::stickers::aes_key) {
            crate::stickers::decrypt_variants(&raw_bytes, &key, true, |plain| {
                crate::stickers::valid_original(&plain).then_some(plain)
            })
        } else {
            None
        };

        let Some(mut final_bytes) = resolved else {
            last_err = Some("表情格式不支持或解密失败".into());
            continue;
        };
        let Some(mut ext) = detected_emoji_ext(&final_bytes) else {
            continue;
        };
        if ext == "webp" {
            let Ok(png) = decode_webp_to_png_bounded(&final_bytes) else {
                last_err = Some("表情图片尺寸超限或解码失败".into());
                continue;
            };
            final_bytes = png;
            ext = "png";
        }
        prune_temp_media_cache(
            &dir,
            EMOJI_SEARCH_CACHE_MAX_BYTES.saturating_sub(final_bytes.len() as u64),
            EMOJI_CACHE_EXTS,
        );
        let out_path = dir.join(format!("{hash:016x}.{ext}"));
        let tmp = out_path.with_extension("part");
        std::fs::write(&tmp, &final_bytes).map_err(|e| MobileFeatureError::Detail(format!("写入失败: {e}")))?;
        if let Err(e) = std::fs::rename(&tmp, &out_path) {
            let _ = std::fs::remove_file(&tmp);
            return Err(MobileFeatureError::Detail(format!("写入失败: {e}")));
        }
        return Ok(out_path.to_string_lossy().into_owned());
    }

    Err(MobileFeatureError::Detail(
        last_err.unwrap_or_else(|| "找不到可下载的表情地址".into()),
    ))
}

#[derive(Debug, Deserialize)]
#[serde(tag = "feature", rename_all = "snake_case")]
pub(crate) enum MobileFeatureCommand {
    PersonalQrcode {
        #[serde(default)]
        style: u32,
        #[serde(default)]
        reset: bool,
        #[serde(default)]
        current_url: Option<String>,
    },
    VoiceTranscribe {
        voice_id: String,
        #[serde(default)]
        msg_id: u32,
        #[serde(default)]
        new_msg_id: u64,
        #[serde(default)]
        from_user: String,
        #[serde(default)]
        to_user: String,
        #[serde(default)]
        scene: i32,
        #[serde(default = "default_sample_rate")]
        sample_rate: i32,
        #[serde(default)]
        encoded_base64: Option<String>,
    },
    TranslateText {
        text: String,
        #[serde(default)]
        chat_room_id: Option<String>,
        #[serde(default = "default_lang")]
        target_lang: String,
        #[serde(default = "default_u32_one")]
        scene: u32,
        #[serde(default)]
        client_msg_id: Option<u32>,
    },
    SendLocation {
        recipient: String,
        latitude: f64,
        longitude: f64,
        #[serde(default = "default_scale")]
        scale: i32,
        name: String,
        #[serde(default)]
        address: String,
        #[serde(default)]
        poi_id: Option<String>,
        #[serde(default)]
        operation_id: Option<String>,
    },
    GetPoiList {
        latitude: f64,
        longitude: f64,
        #[serde(default)]
        keyword: String,
    },
    TrackRoomEnter {
        chat_name: String,
    },
    TrackRoomRefresh {
        track_room_id: String,
        latitude: f64,
        longitude: f64,
        #[serde(default)]
        heading: f64,
        #[serde(default)]
        refresh_type: i32,
    },
    TrackRoomExit {
        track_room_id: String,
    },
    ChatroomTopMsg {
        room: String,
        pin: bool,
        #[serde(default)]
        new_msg_id: u64,
        #[serde(default = "default_u32_one")]
        msg_type: u32,
        #[serde(default)]
        summary: String,
        #[serde(default)]
        sender: String,
        #[serde(default)]
        create_time: u32,
        #[serde(default)]
        msg_str_id: String,
        #[serde(default)]
        client_buf_base64: Option<String>,
    },
    ChatroomTopMsgDetail {
        room: String,
        #[serde(default)]
        top_ids: Vec<u32>,
    },
    SetChatroomAdmin {
        room: String,
        usernames: Vec<String>,
        add: bool,
    },
    TransferChatroomOwner {
        room: String,
        new_owner: String,
    },
    ModChatroomAccessVerify {
        room: String,
        require_approval: bool,
    },
    GetOwnProfile,
    ModOwnProfile {
        #[serde(default)]
        nickname: Option<String>,
        #[serde(default)]
        signature: Option<String>,
        #[serde(default)]
        sex: Option<i32>,
        #[serde(default)]
        country: Option<String>,
        #[serde(default)]
        province: Option<String>,
        #[serde(default)]
        city: Option<String>,
    },
    ModPatSuffix {
        suffix: String,
    },
    UploadHdHeadImg {
        #[serde(alias = "image_base64")]
        jpeg_base64: String,
    },
    GetOnlineInfo {
        #[serde(default = "default_lang")]
        language: String,
    },
    ExtDeviceAction {
        op: String,
        #[serde(default)]
        uuid: Option<String>,
        #[serde(default)]
        device_type: u32,
        #[serde(default)]
        client_version: u32,
        #[serde(default)]
        device_id_base64: Option<String>,
        #[serde(default)]
        enabled: bool,
    },
    BizProfileV2 {
        biz_username: String,
        #[serde(default)]
        offset_base64: Option<String>,
        #[serde(default = "default_page_size")]
        page_size: u32,
    },
    BizMenuClick {
        biz_username: String,
        #[serde(default)]
        button_id: u32,
        #[serde(default)]
        key: String,
        #[serde(default = "default_u32_one")]
        click_type: u32,
    },
    BizFollow {
        biz_username: String,
        follow: bool,
    },
    GlobalWebSearch {
        #[serde(default)]
        query: String,
        #[serde(default = "default_search_cat")]
        category: String,
        #[serde(default)]
        offset: u32,
        #[serde(default)]
        cursor: Option<String>,
        #[serde(default)]
        filter: Option<String>,
    },
    TextStatusIcons,
    TextStatusHistories,
    TextStatusPublish {
        icon_id: String,
        #[serde(default)]
        icon_label: Option<String>,
        #[serde(default)]
        description: String,
        #[serde(default)]
        existing_id: Option<String>,
        #[serde(default)]
        background_id: Option<String>,
        #[serde(default)]
        poi_name: Option<String>,
        #[serde(default)]
        longitude: Option<f64>,
        #[serde(default)]
        latitude: Option<f64>,
    },
    TextStatusClear {
        #[serde(default)]
        existing_id: Option<String>,
    },
    TingAction {
        op: String,
        #[serde(default)]
        listen_id: Option<String>,
        #[serde(default)]
        category_id: Option<String>,
        #[serde(default)]
        query: Option<String>,
        #[serde(default)]
        search_type: Option<u32>,
        #[serde(default)]
        session_buffer_base64: Option<String>,
        #[serde(default)]
        cancel_like: bool,
        #[serde(default)]
        item_type: Option<u32>,
        #[serde(default)]
        title: Option<String>,
        #[serde(default)]
        author: Option<String>,
        #[serde(default)]
        web_url: Option<String>,
        #[serde(default)]
        recommend_info_base64: Option<String>,
        #[serde(default)]
        top_listen_ids: Vec<String>,
        #[serde(default)]
        category_type: Option<u32>,
        #[serde(default)]
        list_type: Option<u32>,
        #[serde(default)]
        jump_category_id: Option<String>,
        #[serde(default)]
        discover_line_id: Option<String>,
        #[serde(default)]
        discover_id: Option<String>,
        #[serde(default)]
        user_config: Option<ecosystem_ext::TingUserConfig>,
    },
    FinderAction {
        op: String,
        #[serde(default)]
        query: Option<String>,
        #[serde(default)]
        username: Option<String>,
        #[serde(default)]
        object_id: Option<u64>,
        #[serde(default)]
        nonce_id: Option<String>,
        #[serde(default)]
        last_buffer_base64: Option<String>,
        #[serde(default)]
        offset: u32,
    },
    WerunRank {
        #[serde(default)]
        rank_id: Option<String>,
    },
    #[serde(rename = "werun_profile", alias = "we_run_profile")]
    WerunProfile {
        #[serde(default)]
        username: Option<String>,
    },
    WerunLike {
        username: String,
        #[serde(default)]
        rank_id: Option<String>,
        like: bool,
    },
    CardPackList,
    MigrationInspectQr {
        raw_uri: String,
    },
    MigrationResolveQr {
        raw_uri: String,
    },
    MigrationStart {
        ticket_id: String,
        staging_dir: String,
    },
    MigrationPoll,
    MigrationCancel,
    MigrationAcceptMobile {
        #[serde(default)]
        phone_ip: String,
        #[serde(default)]
        contact_name: String,
        #[serde(default)]
        scene: u32,
        #[serde(default)]
        pc_name: String,
        #[serde(default)]
        wifi_name: String,
        #[serde(default)]
        local_ips: Vec<String>,
        staging_dir: String,
    },
    MigrationNotifyStop {
        #[serde(default)]
        code: u64,
        #[serde(default)]
        server_id: String,
    },
    MarkConversationUnread {
        peer: String,
        #[serde(default)]
        client_msg_id: Option<String>,
    },
    GroupAaDetail {
        peer: String,
        msg_id: String,
        packet_base64: String,
    },
    FinderExtAction {
        op: String,
        #[serde(default)]
        object_id: Option<u64>,
        #[serde(default)]
        nonce_id: Option<String>,
        #[serde(default)]
        username: Option<String>,
        #[serde(default)]
        content: Option<String>,
        #[serde(default)]
        topic: Option<String>,
        #[serde(default)]
        tab_type: u32,
        #[serde(default)]
        cancel: bool,
        #[serde(default)]
        last_buffer_base64: Option<String>,
    },
    TextStatusFriendsGet {
        #[serde(default)]
        usernames: Vec<String>,
    },
    TextStatusSocial {
        op: String,
        #[serde(default)]
        status_id: Option<String>,
        #[serde(default)]
        topic_id: Option<String>,
        #[serde(default)]
        username: Option<String>,
        #[serde(default)]
        cancel: bool,
    },
    EmojiStoreAction {
        op: String,
        #[serde(default)]
        query: Option<String>,
        #[serde(default)]
        product_id: Option<String>,
        #[serde(default)]
        chat_id: Option<String>,
        #[serde(default)]
        req_type: u32,
        #[serde(default)]
        cursor_base64: Option<String>,
        #[serde(default)]
        session_id: Option<String>,
    },
    TingAdvancedAction {
        op: String,
        #[serde(default)]
        listen_id: Option<String>,
        #[serde(default)]
        category_id: Option<String>,
        #[serde(default)]
        name: Option<String>,
        #[serde(default)]
        content: Option<String>,
        #[serde(default)]
        comment_id: Option<String>,
        #[serde(default)]
        reply_to: Option<String>,
        #[serde(default)]
        cancel: bool,
    },
    #[serde(rename = "ringback_action", alias = "ring_back_action")]
    RingBackAction {
        op: String,
        #[serde(default)]
        query: Option<String>,
        #[serde(default)]
        ring_id: Option<String>,
        #[serde(default)]
        ring_type: u32,
        #[serde(default)]
        finder_nonce_id: Option<String>,
        #[serde(default)]
        username: Option<String>,
        #[serde(default)]
        start_ts: u32,
        #[serde(default)]
        end_ts: u32,
        #[serde(default)]
        offset: u32,
        #[serde(default)]
        cli_min_seq: u64,
        #[serde(default)]
        is_sender: bool,
    },
    ChatRoomExtraAction {
        op: String,
        room: String,
        #[serde(default)]
        title: Option<String>,
        #[serde(default)]
        todo_id: Option<String>,
        #[serde(default)]
        usernames: Vec<String>,
        #[serde(default)]
        ticket: Option<String>,
        #[serde(default)]
        qrcode: Option<String>,
        #[serde(default)]
        enabled: bool,
    },
    MsgRemindAction {
        op: String,
        #[serde(default)]
        chat_name: Option<String>,
        #[serde(default)]
        title: Option<String>,
        #[serde(default)]
        desc: Option<String>,
        #[serde(default)]
        trigger_time: u32,
        #[serde(default)]
        new_msg_id: u64,
        #[serde(default)]
        msg_ids: Vec<u64>,
    },
    ContactDeepRemark {
        op: String,
        username: String,
        #[serde(default)]
        description: Option<String>,
        #[serde(default)]
        phones: Vec<String>,
        #[serde(default)]
        image_base64: Option<String>,
    },
    SnsExtraAction {
        op: String,
        #[serde(default)]
        tag_id: Option<u64>,
        #[serde(default)]
        tag_name: Option<String>,
        #[serde(default)]
        members: Vec<String>,
        #[serde(default)]
        feed_id: Option<u64>,
        #[serde(default)]
        op_type: u32,
        #[serde(default)]
        username: Option<String>,
        #[serde(default)]
        query: Option<String>,
        #[serde(default)]
        cover_base64: Option<String>,
        #[serde(default)]
        max_feed_id: Option<u64>,
    },
    FavStarAction {
        fav_id: u32,
        #[serde(default = "default_true")]
        star: bool,
    },
    #[serde(rename = "werun_ext_action", alias = "we_run_ext_action")]
    WeRunExtAction {
        op: String,
        #[serde(default)]
        username: Option<String>,
        #[serde(default)]
        cover_url: Option<String>,
        #[serde(default)]
        motto: Option<String>,
        #[serde(default)]
        flag: u32,
        #[serde(default)]
        follow: bool,
        #[serde(default)]
        begin_time: Option<u32>,
        #[serde(default)]
        end_time: Option<u32>,
        #[serde(default)]
        step_count: Option<u32>,
    },
    RcptInfoAction {
        op: String,
        #[serde(default)]
        node: Option<cat1_ext::RcptAddressNode>,
        #[serde(default)]
        raw_text: Option<String>,
    },
    PrivacySwitchAction {
        op: String,
        #[serde(default)]
        enabled: bool,
        #[serde(default)]
        function_id: u32,
        #[serde(default)]
        bit_mask: u64,
        #[serde(default)]
        bit_val: u64,
        #[serde(default)]
        begin_min: u32,
        #[serde(default)]
        end_min: u32,
        #[serde(default)]
        username: Option<String>,
        #[serde(default)]
        sns_flag: u32,
        #[serde(default)]
        sns_bgimg_id: String,
        #[serde(default)]
        sns_bgobject_id: u64,
        #[serde(default)]
        sns_flag_ex: u32,
    },
    LightToolAction {
        op: String,
        #[serde(default)]
        text: Option<String>,
    },
    FinderPrepareVideo {
        media_url: String,
        #[serde(default)]
        decode_key: Option<String>,
    },
    FinderPrefixKeystream {
        media_url: String,
        #[serde(default)]
        decode_key: Option<String>,
    },
    PrepareEmojiSticker {
        #[serde(default)]
        md5: Option<String>,
        #[serde(default)]
        url: Option<String>,
        #[serde(default)]
        encrypt_url: Option<String>,
        #[serde(default)]
        aes_key: Option<String>,
        #[serde(default)]
        thumb_url: Option<String>,
        #[serde(default)]
        extern_url: Option<String>,
    },
    ContactPrivacyGet {
        username: String,
    },
    ContactPrivacySet {
        username: String,
        #[serde(default)]
        chats_only: bool,
        #[serde(default)]
        hide_my_posts: bool,
        #[serde(default)]
        hide_their_posts: bool,
    },
    ContactPrivacyBatchGet {
        #[serde(default)]
        usernames: Vec<String>,
    },
    ContactBlockSet {
        username: String,
        blocked: bool,
    },
    ContactStarSet {
        username: String,
        starred: bool,
    },
    BizSearch {
        query: String,
        #[serde(default)]
        offset: u32,
    },
    ContactLabelManage {
        op: String,
        #[serde(default)]
        name: Option<String>,
        #[serde(default)]
        label_id: Option<u32>,
        #[serde(default)]
        label_ids: Vec<u32>,
        #[serde(default)]
        usernames: Vec<String>,
        #[serde(default)]
        add_to_label: bool,
    },
    OpenimChatroomAction {
        op: String,
        room: String,
        #[serde(default)]
        members: Vec<String>,
        #[serde(default)]
        desc_or_qrcode: Option<String>,
        #[serde(default)]
        inviter: Option<String>,
        #[serde(default)]
        ticket: Option<String>,
    },
    ExtDeviceLoginConfirm {
        op: String,
        login_url: String,
        #[serde(default)]
        sync_msg: bool,
        #[serde(default)]
        enable_auto_login: bool,
    },
    WebTranslateH5 {
        #[serde(default)]
        url: String,
        sources: Vec<String>,
        #[serde(default)]
        from_lang: String,
        #[serde(default)]
        to_lang: String,
    },
    BizListenArticle {
        url: String,
    },
    MassSend {
        to_usernames: Vec<String>,
        #[serde(default)]
        text: String,
        #[serde(default)]
        image_base64: Option<String>,
    },
    ForcePushAction {
        action: String,
        #[serde(default)]
        username: Option<String>,
        #[serde(default)]
        force_push_id: Option<String>,
        #[serde(default)]
        duration_secs: Option<i32>,
        #[serde(default)]
        desc: Option<String>,
    },
    FacingChatroomAction {
        op_code: u32,
        #[serde(default)]
        password: String,
        longitude: f32,
        latitude: f32,
        #[serde(default)]
        precision: Option<i32>,
        #[serde(default)]
        ticket: Option<String>,
    },
    RadarSearchAction {
        op_code: u32,
        longitude: f32,
        latitude: f32,
        #[serde(default)]
        precision: Option<i32>,
    },
    MobileContactsAction {
        action: String,
        #[serde(default)]
        mobiles: Vec<String>,
        #[serde(default)]
        md5: Option<String>,
    },
    FavSpaceInfo,
    SubscribeMsgAction {
        action: String,
        biz_username: String,
        #[serde(default)]
        is_open: Option<bool>,
    },
    InvoiceTitleAction {
        action: String,
        #[serde(default)]
        item: Option<cat1_ext::InvoiceTitleItem>,
        #[serde(default)]
        group_id: Option<u32>,
    },
    MomentsCommentEmoji {
        object_id: u64,
        publisher: String,
        #[serde(default)]
        own_display_name: Option<String>,
        #[serde(default)]
        content: String,
        emoji_md5: String,
        #[serde(default)]
        emoji_desc: String,
    },
    #[serde(rename = "topstory_action", alias = "top_story_action")]
    TopStoryAction {
        op: String,
        #[serde(default)]
        channel: Option<String>,
        #[serde(default)]
        offset: Option<u32>,
        #[serde(default)]
        last_buffer_base64: Option<String>,
        #[serde(default)]
        doc_id: Option<String>,
        #[serde(default)]
        doc_url: Option<String>,
        #[serde(default)]
        title: Option<String>,
        #[serde(default)]
        content: Option<String>,
        #[serde(default)]
        object_buffer: Option<String>,
        #[serde(default)]
        comment_id: Option<String>,
        #[serde(default)]
        reply_id: Option<String>,
        #[serde(default)]
        sub_reply_id: Option<String>,
        #[serde(default)]
        usernames: Vec<String>,
        #[serde(default)]
        block_type: Option<u32>,
        #[serde(default)]
        version: Option<u64>,
        #[serde(default)]
        action: Option<u32>,
        #[serde(default)]
        op_type: Option<u32>,
        #[serde(default)]
        scene: Option<u32>,
    },
    #[serde(rename = "clawbot_sync")]
    ClawBotSync {
        #[serde(default)]
        position_base64: Option<String>,
    },
    #[serde(rename = "clawbot_contacts")]
    ClawBotContacts {
        #[serde(default)]
        chats: Vec<String>,
    },
    #[serde(rename = "clawbot_chat_setting")]
    ClawBotChatSetting {
        chat: String,
        setting: String,
        #[serde(default)]
        enabled: bool,
    },
}

impl NativeSession {
    /// Build per-contact label assignments, adding or removing one label id.
    async fn label_assignments_for<F: Fn() -> anyhow::Result<()>>(
        &self,
        users: &[String],
        label_id: u32,
        add: bool,
        guard: &F,
    ) -> Result<Vec<wechat_protocol::contact_labels::ContactLabelAssignment>, MobileFeatureError> {
        let mut out = Vec::new();
        for raw in users.iter().take(100) {
            let u = raw.trim().to_owned();
            if u.is_empty() || u.contains('@') || u.chars().any(char::is_whitespace) {
                continue;
            }
            let reply = self
                .client
                .lookup_contacts_guarded(&[u.clone()], guard)
                .await
                .map_err(classify_mobile_error)?;
            let Some(record) = crate::directory::one_contact(reply, &u) else { continue };
            let mut ids = wechat_ext_compat::contact_labels::label_ids(&record).unwrap_or_default();
            if add {
                if !ids.contains(&label_id) && ids.len() < 256 {
                    ids.push(label_id);
                }
            } else {
                ids.retain(|&x| x != label_id);
            }
            out.push(wechat_protocol::contact_labels::ContactLabelAssignment {
                username: u,
                label_ids: ids,
            });
        }
        Ok(out)
    }
}

fn default_true() -> bool {
    true
}

fn default_sample_rate() -> i32 {
    16000
}
fn default_lang() -> String {
    "zh_CN".to_owned()
}
fn default_u32_one() -> u32 {
    1
}
fn default_scale() -> i32 {
    16
}
fn default_page_size() -> u32 {
    10
}
fn default_search_cat() -> String {
    "all".to_owned()
}

pub(crate) fn decode_mobile_command(feature: &str, params: Value) -> Result<MobileFeatureCommand, SessionError> {
    let mut obj = match params {
        Value::Object(map) => map,
        Value::Null => serde_json::Map::new(),
        _ => return Err(SessionError::InvalidPage),
    };
    obj.insert("feature".to_owned(), Value::String(feature.to_owned()));
    serde_json::from_value(Value::Object(obj)).map_err(|_| SessionError::InvalidPage)
}

impl NativeSession {
    pub(crate) async fn run_mobile_feature(
        &self,
        cmd: MobileFeatureCommand,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<Value, MobileFeatureError> {
        if let MobileFeatureCommand::MigrationInspectQr { raw_uri } = &cmd {
            let summary = ecosystem_ext::inspect_migration_qr(raw_uri);
            return Ok(json!({ "migrationQr": summary }));
        }

        self.ensure_identity().map_err(MobileFeatureError::Session)?;
        let lease = self
            .client
            .account_lease()
            .map_err(|e| MobileFeatureError::Session(classify(e)))?;
        let current = move || {
            lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(MobileFeatureError::Session(SessionError::Terminal));
        }
        let guard = {
            let c = current.clone();
            move || -> anyhow::Result<()> {
                anyhow::ensure!(c(), "Mobile feature scope ended");
                Ok(())
            }
        };

        match cmd {
            MobileFeatureCommand::PersonalQrcode {
                style,
                reset,
                current_url,
            } => {
                use wechat_protocol::own_profile::OwnQrCodeStyle;
                guard().map_err(classify_mobile_error)?;
                let target_style = if style == 0 || style == 994 {
                    OwnQrCodeStyle::Colorful
                } else {
                    OwnQrCodeStyle::Classic
                };
                let mut qr = self
                    .client
                    .own_qr_code(target_style, reset, current_url.as_deref())
                    .await
                    .map_err(classify_mobile_error)?;
                if qr.url.is_none() && qr.image.is_empty() && target_style != OwnQrCodeStyle::Classic {
                    guard().map_err(classify_mobile_error)?;
                    qr = self
                        .client
                        .own_qr_code(OwnQrCodeStyle::Classic, reset, current_url.as_deref())
                        .await
                        .map_err(classify_mobile_error)?;
                }
                let footer = (!qr.footer.trim().is_empty()).then_some(qr.footer);
                Ok(json!({
                    "personalQrCode": {
                        "imageBase64": STANDARD.encode(&qr.image),
                        "style": qr.style,
                        "footerWording": footer,
                        "qrcodeUrl": qr.url,
                    }
                }))
            }
            MobileFeatureCommand::VoiceTranscribe {
                voice_id,
                msg_id,
                new_msg_id,
                from_user,
                to_user,
                scene,
                sample_rate,
                encoded_base64,
            } => {
                let decoded_bytes = match encoded_base64 {
                    Some(ref b64) if !b64.trim().is_empty() => Some(
                        STANDARD
                            .decode(b64.trim())
                            .map_err(|_| MobileFeatureError::Session(SessionError::InvalidPage))?,
                    ),
                    _ => None,
                };
                let res = voice_trans::transcribe_voice_with_client(
                    &self.client,
                    voice_trans::VoiceTransInput {
                        voice_id: &voice_id,
                        msg_id,
                        new_msg_id,
                        from_user: &from_user,
                        to_user: &to_user,
                        scene,
                        sample_rate,
                        encoded_bytes: decoded_bytes.as_deref(),
                    },
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "voiceTranscript": res }))
            }
            MobileFeatureCommand::TranslateText {
                text,
                chat_room_id,
                target_lang,
                scene: _,
                client_msg_id,
            } => {
                guard().map_err(classify_mobile_error)?;
                let lang = target_lang.trim();
                let cid = client_msg_id.filter(|&id| id != 0).unwrap_or_else(|| {
                    let mut h: u32 = 2166136261;
                    for b in text.as_bytes() {
                        h ^= u32::from(*b);
                        h = h.wrapping_mul(16777619);
                    }
                    h.max(1)
                });
                let reply = self
                    .client
                    .translate_texts(
                        &[wechat_protocol::msg_translate::TranslateTextInput {
                            client_msg_id: cid,
                            text: text.clone(),
                            chat_room_id: chat_room_id.filter(|r| !r.is_empty()),
                        }],
                        lang,
                    )
                    .await
                    .map_err(classify_mobile_error)?;
                let fallback_lang = if lang.is_empty() { "zh_CN" } else { lang };
                let resolved_lang = reply
                    .target_lang
                    .unwrap_or_else(|| fallback_lang.to_owned());
                let item = reply
                    .items
                    .iter()
                    .find(|r| r.client_msg_id == cid)
                    .cloned()
                    .or_else(|| reply.items.into_iter().next())
                    .ok_or_else(|| MobileFeatureError::Detail("translate_empty_reply".into()))?;
                if item.ret != 0 && item.text.trim().is_empty() {
                    return Err(MobileFeatureError::Detail(format!(
                        "翻译失败，请检查目标语言或文本长度 (ret={})",
                        item.ret
                    )));
                }
                Ok(json!({
                    "translatedText": {
                        "clientMsgId": item.client_msg_id,
                        "translatedText": item.text,
                        "ret": item.ret,
                        "brandWording": item.credit,
                        "targetLang": resolved_lang,
                        "canReTrans": false,
                    }
                }))
            }
            MobileFeatureCommand::SendLocation {
                recipient,
                latitude,
                longitude,
                scale,
                name,
                address,
                poi_id,
                operation_id,
            } => {
                let created_at = wire::unix_time().map_err(classify_mobile_error)?;
                let op = operation_id
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| format!("loc-{created_at}-{recipient}"));
                let client_id = wire::client_message_id(op.as_bytes()).max(1);
                let (reply, xml) = location_ext::send_static_location_guarded(
                    &self.rpc,
                    &recipient,
                    latitude,
                    longitude,
                    scale,
                    &name,
                    &address,
                    poi_id.as_deref(),
                    client_id,
                    created_at,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({
                    "locationSend": {
                        "accepted": reply.accepted,
                        "serverId": reply.server_message_id.unwrap_or_default(),
                        "xml": xml,
                    }
                }))
            }
            MobileFeatureCommand::GetPoiList {
                latitude,
                longitude,
                keyword,
            } => {
                let res = location_ext::get_poi_list_guarded(
                    &self.rpc,
                    latitude,
                    longitude,
                    &keyword,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "poiList": res }))
            }
            MobileFeatureCommand::TrackRoomEnter { chat_name } => {
                let room_id = location_ext::enter_track_room_guarded(&self.rpc, &chat_name, guard)
                    .await
                    .map_err(classify_mobile_error)?;
                Ok(json!({ "trackRoomId": room_id }))
            }
            MobileFeatureCommand::TrackRoomRefresh {
                track_room_id,
                latitude,
                longitude,
                heading,
                refresh_type,
            } => {
                let ts = wire::unix_time().map_err(classify_mobile_error)?;
                let state = location_ext::refresh_track_room_guarded(
                    &self.rpc,
                    &track_room_id,
                    latitude,
                    longitude,
                    heading,
                    ts,
                    refresh_type,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "trackRoomState": state }))
            }
            MobileFeatureCommand::TrackRoomExit { track_room_id } => {
                let destroyed =
                    location_ext::exit_track_room_guarded(&self.rpc, &track_room_id, guard)
                        .await
                        .map_err(classify_mobile_error)?;
                Ok(json!({ "trackRoomExited": true, "destroyed": destroyed }))
            }
            MobileFeatureCommand::ChatroomTopMsg {
                room,
                pin,
                new_msg_id,
                msg_type,
                summary,
                sender,
                create_time: _,
                msg_str_id: _,
                client_buf_base64: _,
            } => {
                guard().map_err(classify_mobile_error)?;
                let change = if pin {
                    wechat_protocol::GroupPinChange::Pin {
                        server_id: new_msg_id,
                        message_type: msg_type,
                        summary,
                        sender,
                    }
                } else {
                    wechat_protocol::GroupPinChange::Unpin {
                        server_id: new_msg_id,
                    }
                };
                let raw = self
                    .client
                    .group_pin_change_raw(&room, &change)
                    .await
                    .map_err(classify_mobile_error)?;
                wechat_protocol::decode_group_pin_change(&raw).map_err(classify_mobile_error)?;
                Ok(json!({ "topId": 0u32, "pinned": pin }))
            }
            MobileFeatureCommand::ChatroomTopMsgDetail { room, top_ids } => {
                if top_ids.is_empty() {
                    guard().map_err(classify_mobile_error)?;
                    let raw = self
                        .client
                        .group_detail_raw(&room)
                        .await
                        .map_err(classify_mobile_error)?;
                    let pins =
                        wechat_protocol::decode_group_pins(&raw).map_err(classify_mobile_error)?;
                    let items: Vec<group_advanced::ChatRoomTopMsgSummary> = pins
                        .into_iter()
                        .map(|pin| group_advanced::ChatRoomTopMsgSummary {
                            top_id: pin.id,
                            new_msg_id: pin.server_id,
                            msg_type: pin.message_type,
                            summary: pin.summary,
                            sender: pin.sender,
                            create_time: 0,
                            op_user_name: pin.pinned_by,
                            client_buf_base64: None,
                        })
                        .collect();
                    Ok(json!({ "topMessages": items }))
                } else {
                    let items = group_advanced::fetch_chatroom_top_msg_detail_guarded(
                        &self.rpc, &room, &top_ids, guard,
                    )
                    .await
                    .map_err(classify_mobile_error)?;
                    Ok(json!({ "topMessages": items }))
                }
            }
            MobileFeatureCommand::SetChatroomAdmin {
                room,
                usernames,
                add,
            } => {
                let state = self
                    .client
                    .export_account_state()
                    .map_err(classify_mobile_error)?;
                for user in &usernames {
                    guard().map_err(classify_mobile_error)?;
                    let req =
                        wechat_protocol::group_administrator_request(&state, &room, user, add)
                            .map_err(classify_mobile_error)?;
                    let raw = self
                        .client
                        .group_mutation_raw(&req)
                        .await
                        .map_err(classify_mobile_error)?;
                    wechat_protocol::decode_group_administration(&req, &raw)
                        .map_err(classify_mobile_error)?;
                }
                Ok(json!({ "ok": true }))
            }
            MobileFeatureCommand::TransferChatroomOwner { room, new_owner } => {
                group_advanced::transfer_chatroom_owner_guarded(
                    &self.rpc,
                    &room,
                    &new_owner,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "ok": true }))
            }
            MobileFeatureCommand::ModChatroomAccessVerify {
                room,
                require_approval,
            } => {
                guard().map_err(classify_mobile_error)?;
                let req = wechat_protocol::group_join_approval_request(&room, require_approval)
                    .map_err(classify_mobile_error)?;
                let raw = self
                    .client
                    .group_mutation_raw(&req)
                    .await
                    .map_err(classify_mobile_error)?;
                wechat_protocol::decode_group_administration(&req, &raw)
                    .map_err(classify_mobile_error)?;
                Ok(json!({ "ok": true }))
            }
            MobileFeatureCommand::GetOwnProfile => {
                let info = profile_ext::fetch_own_profile_guarded(&self.rpc, guard)
                    .await
                    .map_err(classify_mobile_error)?;
                Ok(json!({ "ownProfile": info }))
            }
            MobileFeatureCommand::ModOwnProfile {
                nickname,
                signature,
                sex,
                country,
                province,
                city,
            } => {
                use wechat_protocol::own_profile::{
                    signature_display_units, OwnProfileGender, OwnProfileOplog,
                    MAX_NICKNAME_BYTES, MAX_SIGNATURE_UNITS,
                };
                let mut ops = Vec::new();
                if let Some(nick) = nickname.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    if nick.len() > MAX_NICKNAME_BYTES {
                        return Err(MobileFeatureError::Detail("昵称过长".into()));
                    }
                    ops.push(OwnProfileOplog::Nickname(nick.to_owned()));
                }
                if let Some(sig) = signature.as_deref().map(str::trim) {
                    if signature_display_units(sig) > MAX_SIGNATURE_UNITS {
                        return Err(MobileFeatureError::Detail(
                            "个性签名不能超过 60 个字符（30 个汉字）".into(),
                        ));
                    }
                    ops.push(OwnProfileOplog::Signature(sig.to_owned()));
                }
                if sex.is_some() || country.is_some() || province.is_some() || city.is_some() {
                    guard().map_err(classify_mobile_error)?;
                    let current = self
                        .client
                        .own_profile()
                        .await
                        .map_err(classify_mobile_error)?;
                    let gender = match sex {
                        Some(v) if v >= 0 => OwnProfileGender::from_wire(v as u32),
                        _ => current.gender,
                    };
                    let target_country = country
                        .as_deref()
                        .map(str::trim)
                        .map(str::to_owned)
                        .unwrap_or(current.country);
                    let target_province = province
                        .as_deref()
                        .map(str::trim)
                        .map(str::to_owned)
                        .unwrap_or(current.province);
                    let target_city = city
                        .as_deref()
                        .map(str::trim)
                        .map(str::to_owned)
                        .unwrap_or(current.city);
                    let preserved_sig = signature
                        .as_deref()
                        .map(str::trim)
                        .map(str::to_owned)
                        .unwrap_or(current.signature);
                    ops.push(OwnProfileOplog::PersonCard {
                        gender,
                        country: target_country,
                        province: target_province,
                        city: target_city,
                        signature: preserved_sig,
                        personal_card: current.personal_card,
                    });
                }
                if ops.is_empty() {
                    return Err(MobileFeatureError::Detail("没有需要保存的资料修改".into()));
                }
                guard().map_err(classify_mobile_error)?;
                let reply = self
                    .client
                    .update_own_profile_oplogs(&ops)
                    .await
                    .map_err(classify_mobile_error)?;
                if reply.service_code != 0 || reply.command_results.iter().any(|&code| code != 0) {
                    let msg = reply
                        .error_messages
                        .into_iter()
                        .find(|m| !m.trim().is_empty())
                        .unwrap_or_else(|| format!("保存资料失败 (ret={})", reply.service_code));
                    return Err(MobileFeatureError::Detail(msg));
                }
                Ok(json!({ "ok": true }))
            }
            MobileFeatureCommand::ModPatSuffix { suffix } => {
                use wechat_protocol::own_profile::{OwnProfileOplog, MAX_PAT_SUFFIX_BYTES};
                let trimmed = suffix.trim();
                if trimmed.len() > MAX_PAT_SUFFIX_BYTES {
                    return Err(MobileFeatureError::Detail(
                        "拍一拍后缀不能超过 16 字节（约 5 个汉字或 16 个英文字符）".into(),
                    ));
                }
                guard().map_err(classify_mobile_error)?;
                let reply = self
                    .client
                    .update_own_profile_oplogs(&[OwnProfileOplog::PatSuffix(trimmed.to_owned())])
                    .await
                    .map_err(classify_mobile_error)?;
                if reply.service_code != 0 || reply.command_results.iter().any(|&code| code != 0) {
                    let msg = reply
                        .error_messages
                        .into_iter()
                        .find(|m| !m.trim().is_empty())
                        .unwrap_or_else(|| format!("修改拍一拍失败 (ret={})", reply.service_code));
                    return Err(MobileFeatureError::Detail(msg));
                }
                Ok(json!({ "ok": true }))
            }
            MobileFeatureCommand::UploadHdHeadImg { jpeg_base64 } => {
                let bytes = STANDARD
                    .decode(jpeg_base64.trim())
                    .map_err(|_| MobileFeatureError::Session(SessionError::InvalidPage))?;
                if bytes.is_empty() || bytes.len() > wechat_media::MAX_PROFILE_IMAGE_INPUT_BYTES {
                    return Err(MobileFeatureError::Detail("头像图片大小超过 10 MiB 限制".into()));
                }
                let prepared = wechat_media::prepare_avatar_image(&bytes)
                    .map_err(classify_mobile_error)?;
                guard().map_err(classify_mobile_error)?;
                let uploaded = match self.client.upload_own_avatar(&prepared.bytes).await {
                    Ok(res) => res,
                    Err(err)
                        if wechat_protocol::ServiceRejected::find(&err)
                            .is_some_and(|r| r.code == -2) =>
                    {
                        let legacy = wechat_media::prepare_legacy_avatar_jpeg(&bytes)
                            .map_err(classify_mobile_error)?;
                        guard().map_err(classify_mobile_error)?;
                        self.client
                            .upload_own_avatar(&legacy.bytes)
                            .await
                            .map_err(classify_mobile_error)?
                    }
                    Err(err) => return Err(classify_mobile_error(err)),
                };
                Ok(json!({
                    "bigHeadImgUrl": uploaded.big_head_img_url,
                    "smallHeadImgUrl": uploaded.small_head_img_url,
                }))
            }
            MobileFeatureCommand::GetOnlineInfo { language } => {
                let info = profile_ext::fetch_online_info_guarded(&self.rpc, &language, guard)
                    .await
                    .map_err(classify_mobile_error)?;
                Ok(json!({ "onlineDevices": info }))
            }
            MobileFeatureCommand::ExtDeviceAction {
                op,
                uuid,
                device_type,
                client_version,
                device_id_base64,
                enabled,
            } => {
                match op.as_str() {
                    "info" => {
                        let detail = profile_ext::fetch_ext_device_info_guarded(
                            &self.rpc,
                            uuid.as_deref().unwrap_or(""),
                            guard,
                        )
                        .await
                        .map_err(classify_mobile_error)?;
                        Ok(json!({ "ok": true, "extDeviceInfo": detail }))
                    }
                    "logout" => {
                        profile_ext::logout_ext_device_guarded(
                            &self.rpc,
                            device_type,
                            client_version,
                            uuid.as_deref(),
                            guard,
                        )
                        .await
                        .map_err(classify_mobile_error)?;
                        Ok(json!({ "ok": true }))
                    }
                    "lock" | "unlock" => {
                        profile_ext::control_ext_device_lock_guarded(
                            &self.rpc,
                            op == "lock",
                            device_type,
                            uuid.as_deref(),
                            guard,
                        )
                        .await
                        .map_err(classify_mobile_error)?;
                        Ok(json!({ "ok": true }))
                    }
                    "autologin" => {
                        let dev_id = match device_id_base64 {
                            Some(ref b64) if !b64.trim().is_empty() => Some(
                                STANDARD
                                    .decode(b64.trim())
                                    .map_err(|_| MobileFeatureError::Session(SessionError::InvalidPage))?,
                            ),
                            _ => None,
                        };
                        profile_ext::oplog_ext_device_auto_login_guarded(
                            &self.rpc,
                            dev_id.as_deref(),
                            client_version,
                            uuid.as_deref(),
                            enabled,
                            guard,
                        )
                        .await
                        .map_err(classify_mobile_error)?;
                        Ok(json!({ "ok": true }))
                    }
                    "mute" => {
                        profile_ext::set_online_push_mute_guarded(&self.rpc, enabled, guard)
                            .await
                            .map_err(classify_mobile_error)?;
                        Ok(json!({ "ok": true }))
                    }
                    _ => Err(MobileFeatureError::Session(SessionError::InvalidPage)),
                }
            }
            MobileFeatureCommand::BizProfileV2 {
                biz_username,
                offset_base64,
                page_size,
            } => {
                let offset = match offset_base64 {
                    Some(ref b64) if !b64.trim().is_empty() => STANDARD
                        .decode(b64.trim())
                        .map_err(|_| MobileFeatureError::Session(SessionError::InvalidPage))?,
                    _ => Vec::new(),
                };
                let profile = ecosystem_ext::fetch_biz_profile_v2_guarded(
                    &self.rpc,
                    &biz_username,
                    &offset,
                    page_size,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "bizProfile": profile }))
            }
            MobileFeatureCommand::BizMenuClick {
                biz_username,
                button_id,
                key,
                click_type: _,
            } => {
                guard().map_err(classify_mobile_error)?;
                self.client
                    .click_official_account_menu(&biz_username, button_id, &key)
                    .await
                    .map_err(classify_mobile_error)?;
                Ok(json!({ "ok": true }))
            }
            MobileFeatureCommand::BizFollow {
                biz_username,
                follow,
            } => {
                let subscribed =
                    ecosystem_ext::set_biz_follow_guarded(&self.rpc, &biz_username, follow, guard)
                        .await
                        .map_err(classify_mobile_error)?;
                Ok(json!({
                    "bizFollow": {
                        "username": biz_username,
                        "isSubscribed": subscribed,
                    }
                }))
            }
            MobileFeatureCommand::GlobalWebSearch { query, category, offset, cursor, filter } => {
                let reply = ecosystem_ext::global_web_search_ext_guarded(
                    &self.rpc,
                    &query,
                    &category,
                    offset,
                    cursor.as_deref(),
                    filter.as_deref(),
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "webSearch": reply }))
            }
            MobileFeatureCommand::TextStatusIcons => {
                guard().map_err(classify_mobile_error)?;
                let catalog = self
                    .client
                    .fetch_text_status_icons(None)
                    .await
                    .map_err(classify_mobile_error)?;
                let icons: Vec<ecosystem_ext::TextStatusIconItem> = catalog
                    .groups
                    .into_iter()
                    .flat_map(|g| {
                        let gname = g.name;
                        g.icons.into_iter().map(move |ic| ecosystem_ext::TextStatusIconItem {
                            icon_id: ic.id,
                            label: ic.label,
                            group_name: if ic.group_name.is_empty() {
                                gname.clone()
                            } else {
                                ic.group_name
                            },
                        })
                    })
                    .collect();
                Ok(json!({
                    "textStatus": ecosystem_ext::TextStatusReply {
                        icons,
                        histories: vec![],
                        published_status_id: None,
                    }
                }))
            }
            MobileFeatureCommand::TextStatusHistories => {
                guard().map_err(classify_mobile_error)?;
                let entries = self
                    .client
                    .fetch_text_status_histories(50)
                    .await
                    .map_err(classify_mobile_error)?;
                let histories: Vec<ecosystem_ext::TextStatusRecord> = entries
                    .into_iter()
                    .map(|e| ecosystem_ext::TextStatusRecord {
                        status_id: e.status_id,
                        icon_id: e.icon_id,
                        topic_title: (!e.icon_label.is_empty()).then_some(e.icon_label),
                        description: e.text,
                        create_time: e.create_time,
                        liked_count: 0,
                    })
                    .collect();
                Ok(json!({
                    "textStatus": ecosystem_ext::TextStatusReply {
                        icons: vec![],
                        histories,
                        published_status_id: None,
                    }
                }))
            }
            MobileFeatureCommand::TextStatusPublish {
                icon_id,
                icon_label,
                description,
                existing_id,
                background_id,
                poi_name,
                longitude,
                latitude,
            } => {
                let has_poi = poi_name.as_deref().is_some_and(|s| !s.trim().is_empty())
                    || longitude.is_some()
                    || latitude.is_some();
                if has_poi {
                    let reply = ecosystem_ext::mod_text_status_ext_guarded(
                        &self.rpc,
                        &icon_id,
                        icon_label.as_deref(),
                        &description,
                        false,
                        existing_id.as_deref(),
                        background_id.as_deref(),
                        poi_name.as_deref(),
                        longitude,
                        latitude,
                        guard,
                    )
                    .await
                    .map_err(classify_mobile_error)?;
                    Ok(json!({ "textStatus": reply }))
                } else {
                    guard().map_err(classify_mobile_error)?;
                    let now_unix = wire::unix_time().map_err(classify_mobile_error)?;
                    let entry = self
                        .client
                        .publish_text_status(&wechat_protocol::text_status::PublishTextStatusInput {
                            icon_id,
                            icon_label: icon_label.unwrap_or_default(),
                            text: description,
                            visibility: wechat_protocol::text_status::TextStatusVisibility::Everyone,
                            existing_id,
                            background_id,
                            now_unix,
                            client_msg_id: None,
                        })
                        .await
                        .map_err(classify_mobile_error)?;
                    Ok(json!({
                        "textStatus": ecosystem_ext::TextStatusReply {
                            icons: vec![],
                            histories: vec![],
                            published_status_id: (!entry.status_id.is_empty()).then_some(entry.status_id),
                        }
                    }))
                }
            }
            MobileFeatureCommand::TextStatusClear { existing_id } => {
                guard().map_err(classify_mobile_error)?;
                let mut target_id = existing_id.unwrap_or_default().trim().to_owned();
                if target_id.is_empty() {
                    if let Ok(prof) = profile_ext::fetch_own_profile_guarded(&self.rpc, &guard).await {
                        if let Some(tid) = prof.text_status_id {
                            target_id = tid;
                        }
                    }
                }
                if target_id.is_empty() {
                    if let Ok(hist) = self.client.fetch_text_status_histories(5).await {
                        if let Some(first) = hist.first() {
                            target_id = first.status_id.clone();
                        }
                    }
                }
                if !target_id.is_empty() {
                    guard().map_err(classify_mobile_error)?;
                    self.client
                        .clear_text_status(&target_id)
                        .await
                        .map_err(classify_mobile_error)?;
                }
                Ok(json!({
                    "textStatus": ecosystem_ext::TextStatusReply {
                        icons: vec![],
                        histories: vec![],
                        published_status_id: None,
                    }
                }))
            }
            MobileFeatureCommand::TingAction {
                op,
                listen_id,
                category_id,
                query,
                search_type,
                session_buffer_base64,
                cancel_like,
                item_type,
                title,
                author,
                web_url,
                recommend_info_base64,
                top_listen_ids,
                category_type,
                list_type,
                jump_category_id,
                discover_line_id,
                discover_id,
                user_config,
            } => {
                let reply = ecosystem_ext::ting_action_guarded(
                    &self.rpc,
                    ecosystem_ext::TingActionInput {
                        op: &op,
                        listen_id: listen_id.as_deref(),
                        category_id: category_id.as_deref(),
                        query: query.as_deref(),
                        search_type,
                        session_buffer_base64: session_buffer_base64.as_deref(),
                        cancel_like,
                        item_type,
                        title: title.as_deref(),
                        author: author.as_deref(),
                        web_url: web_url.as_deref(),
                        recommend_info_base64: recommend_info_base64.as_deref(),
                        top_listen_ids: &top_listen_ids,
                        category_type,
                        list_type,
                        jump_category_id: jump_category_id.as_deref(),
                        discover_line_id: discover_line_id.as_deref(),
                        discover_id: discover_id.as_deref(),
                        user_config,
                    },
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "ting": reply }))
            }
            MobileFeatureCommand::FinderAction {
                op,
                query,
                username,
                object_id,
                nonce_id,
                last_buffer_base64,
                offset,
            } => {
                let reply = ecosystem_ext::finder_action_guarded(
                    &self.rpc,
                    &op,
                    query.as_deref(),
                    username.as_deref(),
                    object_id,
                    nonce_id.as_deref(),
                    last_buffer_base64.as_deref(),
                    offset,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "finder": reply }))
            }
            MobileFeatureCommand::WerunRank { rank_id } => {
                let reply = ecosystem_ext::fetch_werun_rank_guarded(&self.rpc, rank_id.as_deref(), guard)
                    .await
                    .map_err(classify_mobile_error)?;
                Ok(json!({
                    "werunRank": reply.entries,
                    "werunMeta": {
                        "rankId": reply.rank_id,
                        "championCoverUrl": reply.champion_cover_url,
                        "championMotto": reply.champion_motto,
                        "donationUrl": reply.donation_url,
                        "myCoverUrl": reply.my_cover_url,
                    }
                }))
            }
            MobileFeatureCommand::WerunProfile { username } => {
                let profile = ecosystem_ext::fetch_werun_user_profile_guarded(
                    &self.rpc,
                    username.as_deref().unwrap_or(""),
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "werunProfile": profile }))
            }
            MobileFeatureCommand::WerunLike {
                username,
                rank_id,
                like,
            } => {
                ecosystem_ext::like_werun_friend_guarded(
                    &self.rpc,
                    &username,
                    rank_id.as_deref(),
                    like,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "ok": true }))
            }
            MobileFeatureCommand::CardPackList => {
                let cards = ecosystem_ext::fetch_card_pack_guarded(&self.rpc, guard)
                    .await
                    .map_err(classify_mobile_error)?;
                Ok(json!({ "cardPack": cards }))
            }
            MobileFeatureCommand::MarkConversationUnread {
                peer,
                client_msg_id,
            } => {
                guard().map_err(classify_mobile_error)?;
                let peer_trimmed = peer.trim().to_owned();
                let cid = client_msg_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| s.chars().take(128).collect::<String>())
                    .unwrap_or_else(|| {
                        let now_ms = std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .map(|d| d.as_millis())
                            .unwrap_or(0);
                        format!("markunread_{now_ms}")
                    });
                let notif = wechat_protocol::SessionMarkNotification {
                    peer_username: peer_trimmed,
                    mark: wechat_protocol::SessionMark::Unread,
                    client_message_id: cid,
                };
                if wechat_protocol::clawbot::is_clawbot_chat(&notif.peer_username) {
                    self.client
                        .notify_clawbot_mark(&notif)
                        .await
                        .map_err(classify_mobile_error)?;
                } else {
                    self.client
                        .notify_session_mark(&notif)
                        .await
                        .map_err(classify_mobile_error)?;
                }
                Ok(json!({ "ok": true }))
            }
            MobileFeatureCommand::GroupAaDetail {
                peer,
                msg_id,
                packet_base64,
            } => {
                let packet = STANDARD
                    .decode(packet_base64.trim())
                    .map_err(|_| MobileFeatureError::Detail("无效的群收款报文".into()))?;
                let own = self
                    .client
                    .export_account_state()
                    .map_err(|e| MobileFeatureError::Session(classify(e)))?
                    .own_username
                    .clone();
                let (bill_no, group_id, sign, ver, payment_key) =
                    crate::message_projection::extract_group_aa_params(&packet, &own, &peer, &msg_id)
                        .ok_or_else(|| MobileFeatureError::Detail("无法解析群收款单号".into()))?;
                let detail = wechat_ext_payments::PaymentRpcClient::new(&self.rpc)
                    .guarded_group_aa_detail(
                        &bill_no,
                        &group_id,
                        1,
                        sign.as_deref(),
                        ver,
                        guard,
                    )
                    .await
                    .map_err(classify_mobile_error)?;
                let mut val = serde_json::to_value(&detail)
                    .map_err(|_| MobileFeatureError::Detail("群收款数据编码失败".into()))?;
                val["paymentKey"] = json!(payment_key);
                Ok(json!({ "groupAaDetail": val }))
            }
            MobileFeatureCommand::FinderExtAction {
                op,
                object_id,
                nonce_id,
                username,
                content,
                topic,
                tab_type,
                cancel,
                last_buffer_base64,
            } => {
                let reply = cat1_ext::finder_ext_action_guarded(
                    &self.rpc,
                    cat1_ext::FinderExtInput {
                        op: &op,
                        object_id,
                        nonce_id: nonce_id.as_deref(),
                        username: username.as_deref(),
                        content: content.as_deref(),
                        topic: topic.as_deref(),
                        tab_type,
                        cancel,
                        last_buffer_base64: last_buffer_base64.as_deref(),
                    },
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "finderExt": reply }))
            }
            MobileFeatureCommand::TextStatusFriendsGet { usernames } => {
                let list = ecosystem_ext::fetch_friends_text_statuses_guarded(
                    &self.rpc,
                    &usernames,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "friendTextStatuses": list }))
            }
            MobileFeatureCommand::TextStatusSocial {
                op,
                status_id,
                topic_id,
                username,
                cancel,
            } => {
                let reply = cat1_ext::text_status_social_guarded(
                    &self.rpc,
                    &op,
                    status_id.as_deref(),
                    topic_id.as_deref(),
                    username.as_deref(),
                    cancel,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "textStatusSocial": reply }))
            }
            MobileFeatureCommand::EmojiStoreAction {
                op,
                query,
                product_id,
                chat_id,
                req_type,
                cursor_base64,
                session_id,
            } => {
                let reply = cat1_ext::emoji_store_action_with_chat_guarded(
                    &self.rpc,
                    &op,
                    query.as_deref(),
                    product_id.as_deref(),
                    chat_id.as_deref(),
                    req_type,
                    cursor_base64.as_deref(),
                    session_id.as_deref(),
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "emojiStore": reply }))
            }
            MobileFeatureCommand::TingAdvancedAction {
                op,
                listen_id,
                category_id,
                name,
                content,
                comment_id,
                reply_to,
                cancel,
            } => {
                let reply = cat1_ext::ting_advanced_action_ext_guarded(
                    &self.rpc,
                    &op,
                    listen_id.as_deref(),
                    category_id.as_deref(),
                    name.as_deref(),
                    content.as_deref(),
                    comment_id.as_deref(),
                    reply_to.as_deref(),
                    cancel,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "tingAdvanced": reply }))
            }
            MobileFeatureCommand::RingBackAction {
                op,
                query,
                ring_id,
                ring_type,
                finder_nonce_id,
                username,
                start_ts,
                end_ts,
                offset,
                cli_min_seq,
                is_sender,
            } => {
                let is_resolve = op == "resolve_finder";
                let reply = cat1_ext::ringback_action_guarded(
                    &self.rpc,
                    cat1_ext::RingBackActionInput {
                        op: &op,
                        query: query.as_deref(),
                        ring_id: ring_id.as_deref(),
                        ring_type,
                        finder_nonce_id: finder_nonce_id.as_deref(),
                        username: username.as_deref(),
                        start_ts,
                        end_ts,
                        offset,
                        cli_min_seq,
                        is_sender,
                    },
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                if is_resolve {
                    if let Some(media_url) = reply.items.first().and_then(|i| i.audio_url.as_deref()) {
                        let path = prepare_finder_video(media_url, reply.decode_key.as_deref()).await?;
                        return Ok(json!({ "ringBack": reply, "finderVideo": { "localPath": path } }));
                    }
                }
                Ok(json!({ "ringBack": reply }))
            }
            MobileFeatureCommand::ChatRoomExtraAction {
                op,
                room,
                title,
                todo_id,
                usernames,
                ticket,
                qrcode,
                enabled,
            } => {
                let reply = cat1_ext::chatroom_extra_action_guarded(
                    &self.rpc,
                    &op,
                    &room,
                    title.as_deref(),
                    todo_id.as_deref(),
                    &usernames,
                    ticket.as_deref(),
                    qrcode.as_deref(),
                    enabled,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "chatRoomExtra": reply, "ok": true }))
            }
            MobileFeatureCommand::MsgRemindAction {
                op,
                chat_name,
                title,
                desc,
                trigger_time,
                new_msg_id,
                msg_ids,
            } => {
                let chat = chat_name.unwrap_or_default().trim().to_owned();
                let t = title.unwrap_or_default().trim().to_owned();
                let d = desc.unwrap_or_default().trim().to_owned();
                let reply = match op.as_str() {
                    "set" => {
                        guard().map_err(classify_mobile_error)?;
                        let text = if !t.is_empty() { t } else { d };
                        let id = self
                            .client
                            .create_message_reminder(
                                &wechat_protocol::message_reminders::MessageReminderInput {
                                    chat,
                                    server_message_id: new_msg_id,
                                    text,
                                    remind_at: trigger_time,
                                },
                            )
                            .await
                            .map_err(classify_mobile_error)?;
                        cat1_ext::MsgRemindReply {
                            items: Vec::new(),
                            remind_id: Some(id),
                            revoked_count: 0,
                        }
                    }
                    "clear" => {
                        cat1_ext::msg_remind_clear_guarded(&self.rpc, guard)
                            .await
                            .map_err(classify_mobile_error)?;
                        cat1_ext::MsgRemindReply {
                            items: Vec::new(),
                            remind_id: None,
                            revoked_count: 0,
                        }
                    }
                    "batch_revoke" => {
                        guard().map_err(classify_mobile_error)?;
                        let now = wire::unix_time().map_err(classify_mobile_error)?;
                        let req = wechat_protocol::BatchMessageRecall {
                            peer_username: chat,
                            server_ids: msg_ids.iter().map(|id| id.to_string()).collect(),
                            requested_at: now,
                        };
                        let results = self
                            .client
                            .recall_messages(&req)
                            .await
                            .map_err(classify_mobile_error)?;
                        let revoked_count = results
                            .into_iter()
                            .filter(|r| r.as_ref().is_some_and(|ok| ok.accepted))
                            .count() as u32;
                        cat1_ext::MsgRemindReply {
                            items: Vec::new(),
                            remind_id: None,
                            revoked_count,
                        }
                    }
                    _ => {
                        guard().map_err(classify_mobile_error)?;
                        let reminders = self
                            .client
                            .message_reminders()
                            .await
                            .map_err(classify_mobile_error)?;
                        let items = reminders
                            .into_iter()
                            .map(|r| cat1_ext::MsgRemindItem {
                                remind_id: r.id,
                                trigger_time: r.remind_at,
                                title: r.text,
                                desc: r.chat_name.unwrap_or_default(),
                                chat_name: r.chat,
                                new_msg_id: r.server_message_id,
                            })
                            .collect();
                        cat1_ext::MsgRemindReply {
                            items,
                            remind_id: None,
                            revoked_count: 0,
                        }
                    }
                };
                Ok(json!({ "msgRemind": reply }))
            }
            MobileFeatureCommand::ContactDeepRemark {
                op,
                username,
                description,
                phones,
                image_base64,
            } => {
                let uname = username.trim().to_owned();
                let reply = match op.as_str() {
                    "mod_desc" => {
                        let desc = description.unwrap_or_default().trim().to_owned();
                        let req = wechat_protocol::contact_description_request(&uname, &desc)
                            .map_err(classify_mobile_error)?;
                        let body = req.body;
                        let cgi = req.cgi;
                        let path = req.path;
                        self.rpc
                            .call_cgi_guarded(
                                |_| Ok((cgi, std::borrow::Cow::Owned(path), body)),
                                |_, raw| {
                                    let f = wechat_protocol::protobuf::decode(raw)?;
                                    let ret = wechat_protocol::protobuf::base_code(&f)?;
                                    if ret != 0 {
                                        return Err(wechat_protocol::ServiceRejected::new(
                                            wechat_protocol::Service::Contact,
                                            ret,
                                        )
                                        .into());
                                    }
                                    Ok(())
                                },
                                guard,
                            )
                            .await
                            .map_err(classify_mobile_error)?;
                        cat1_ext::ContactDeepRemarkReply {
                            card_img_url: None,
                            ok: true,
                        }
                    }
                    "mod_phones" => cat1_ext::contact_mod_phones_guarded(
                        &self.rpc,
                        &uname,
                        &phones,
                        guard,
                    )
                    .await
                    .map_err(classify_mobile_error)?,
                    "upload_card_img" => {
                        let raw_img = match image_base64 {
                            Some(ref b64) if !b64.trim().is_empty() => STANDARD
                                .decode(b64.trim())
                                .map_err(|_| MobileFeatureError::Session(SessionError::InvalidPage))?,
                            _ => {
                                return Err(MobileFeatureError::Detail("missing_image_bytes".into()))
                            }
                        };
                        let prepared = wechat_media::prepare_contact_remark_image(&raw_img)
                            .map_err(classify_mobile_error)?;
                        let state = self
                            .client
                            .export_account_state()
                            .map_err(classify_mobile_error)?;
                        let cid = format!(
                            "ci_{}",
                            std::time::SystemTime::now()
                                .duration_since(std::time::UNIX_EPOCH)
                                .map(|d| d.as_millis())
                                .unwrap_or(0)
                        );
                        let mut offset = 0usize;
                        let mut card_url = None;
                        while offset < prepared.bytes.len() {
                            let req = wechat_protocol::contact_remark_image_piece_request(
                                &state,
                                &uname,
                                &cid,
                                &prepared.bytes,
                                offset,
                            )
                            .map_err(classify_mobile_error)?;
                            let (cgi, path, body) = (req.cgi, req.path, req.body);
                            let piece_reply = self
                                .rpc
                                .call_cgi_guarded(
                                    |_| Ok((cgi, std::borrow::Cow::Owned(path), body)),
                                    |_, raw| {
                                        wechat_protocol::decode_contact_remark_image_piece(raw)
                                    },
                                    &guard,
                                )
                                .await
                                .map_err(classify_mobile_error)?;
                            if let Some(u) = piece_reply.url {
                                card_url = Some(u);
                            }
                            let step = wechat_protocol::CONTACT_REMARK_IMAGE_PIECE_BYTES;
                            let next = usize::try_from(piece_reply.start_pos).unwrap_or(offset + step);
                            offset = if next > offset && next <= prepared.bytes.len() {
                                next
                            } else {
                                (offset + step).min(prepared.bytes.len())
                            };
                        }
                        cat1_ext::ContactDeepRemarkReply {
                            card_img_url: card_url,
                            ok: true,
                        }
                    }
                    "delete_card_img" => {
                        let state = self
                            .client
                            .export_account_state()
                            .map_err(classify_mobile_error)?;
                        let req =
                            wechat_protocol::delete_contact_remark_image_request(&state, &uname)
                                .map_err(classify_mobile_error)?;
                        let (cgi, path, body) = (req.cgi, req.path, req.body);
                        self.rpc
                            .call_cgi_guarded(
                                |_| Ok((cgi, std::borrow::Cow::Owned(path), body)),
                                |_, raw| wechat_protocol::decode_contact_remark_image_delete(raw),
                                guard,
                            )
                            .await
                            .map_err(classify_mobile_error)?;
                        cat1_ext::ContactDeepRemarkReply {
                            card_img_url: None,
                            ok: true,
                        }
                    }
                    _ => {
                        return Err(MobileFeatureError::Detail(
                            "unsupported_contact_deep_remark_op".into(),
                        ))
                    }
                };
                Ok(json!({ "contactDeepRemark": reply, "ok": true }))
            }
            MobileFeatureCommand::SnsExtraAction {
                op,
                tag_id,
                tag_name,
                members,
                feed_id,
                op_type,
                username,
                query,
                cover_base64,
                max_feed_id,
            } => {
                let cov = match cover_base64 {
                    Some(ref b64) if !b64.trim().is_empty() => Some(
                        STANDARD
                            .decode(b64.trim())
                            .map_err(|_| MobileFeatureError::Session(SessionError::InvalidPage))?,
                    ),
                    _ => None,
                };
                if op == "update_cover" {
                    let bytes = cov.as_deref().filter(|b| !b.is_empty()).ok_or_else(|| {
                        MobileFeatureError::Detail("请选择要上传的封面图片".into())
                    })?;
                    let (cover_url, cover_object_id) = self
                        .moments_update_cover(bytes, current.clone())
                        .await
                        .map_err(classify_mobile_error)?;
                    return Ok(json!({
                        "snsExtra": {
                            "tags": [],
                            "bgmTitles": [],
                            "withTaCount": 0,
                            "ok": true,
                            "coverUrl": cover_url,
                            "coverObjectId": cover_object_id,
                        },
                        "ok": true
                    }));
                }
                if op == "sticky" || op == "unsticky" {
                    let fid = feed_id.ok_or_else(|| {
                        MobileFeatureError::Detail("missing_feed_id".into())
                    })?;
                    guard().map_err(classify_mobile_error)?;
                    self.client
                        .moments_pin(fid, op == "sticky")
                        .await
                        .map_err(classify_mobile_error)?;
                    return Ok(json!({
                        "snsExtra": {
                            "tags": [],
                            "bgmTitles": [],
                            "withTaCount": 0,
                            "ok": true,
                        },
                        "ok": true
                    }));
                }
                let reply = cat1_ext::sns_extra_action_ext_guarded(
                    &self.rpc,
                    &op,
                    tag_id,
                    tag_name.as_deref(),
                    &members,
                    feed_id,
                    op_type,
                    username.as_deref(),
                    query.as_deref(),
                    cov.as_deref(),
                    max_feed_id,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "snsExtra": reply, "ok": true }))
            }
            MobileFeatureCommand::FavStarAction { fav_id, star } => {
                guard().map_err(classify_mobile_error)?;
                self.client
                    .favorites_star(fav_id, star)
                    .await
                    .map_err(classify_mobile_error)?;
                Ok(json!({ "favStar": star, "ok": true }))
            }
            MobileFeatureCommand::WeRunExtAction {
                op,
                username,
                cover_url,
                motto,
                flag,
                follow,
                begin_time,
                end_time,
                step_count,
            } => {
                let reply = cat1_ext::werun_ext_action_ext_guarded(
                    &self.rpc,
                    &op,
                    username.as_deref(),
                    cover_url.as_deref(),
                    motto.as_deref(),
                    flag,
                    follow,
                    begin_time,
                    end_time,
                    step_count,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "werunExt": reply, "ok": true }))
            }
            MobileFeatureCommand::RcptInfoAction {
                op,
                node,
                raw_text,
            } => {
                let reply = cat1_ext::rcpt_info_action_guarded(
                    &self.rpc,
                    &op,
                    node,
                    raw_text.as_deref(),
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "rcptInfo": reply }))
            }
            MobileFeatureCommand::PrivacySwitchAction {
                op,
                enabled,
                function_id,
                bit_mask,
                bit_val,
                begin_min,
                end_min,
                username,
                sns_flag,
                sns_bgimg_id,
                sns_bgobject_id,
                sns_flag_ex,
            } => {
                let ok = cat1_ext::privacy_switch_action_ext_guarded(
                    &self.rpc,
                    &op,
                    enabled,
                    function_id,
                    bit_mask,
                    bit_val,
                    begin_min,
                    end_min,
                    username.as_deref(),
                    sns_flag,
                    &sns_bgimg_id,
                    sns_bgobject_id,
                    sns_flag_ex,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "ok": ok }))
            }
            MobileFeatureCommand::LightToolAction { op, text } => {
                let reply = if op == "lang_detect" {
                    let txt = text.as_deref().unwrap_or("").trim();
                    if txt.is_empty() {
                        return Err(MobileFeatureError::Detail("missing_text".into()));
                    }
                    guard().map_err(classify_mobile_error)?;
                    let res = self
                        .client
                        .detect_text_language(txt)
                        .await
                        .map_err(classify_mobile_error)?;
                    cat1_ext::LightToolReply {
                        detected_lang: res.detected_lang,
                        suggestions: Vec::new(),
                        covers: Vec::new(),
                        story: None,
                    }
                } else {
                    cat1_ext::light_tool_action_guarded(&self.rpc, &op, text.as_deref(), guard)
                        .await
                        .map_err(classify_mobile_error)?
                };
                Ok(json!({ "lightTool": reply }))
            }
            MobileFeatureCommand::FinderPrepareVideo { media_url, decode_key } => {
                let path = prepare_finder_video(&media_url, decode_key.as_deref()).await?;
                Ok(json!({ "finderVideo": { "localPath": path } }))
            }
            MobileFeatureCommand::FinderPrefixKeystream { media_url, decode_key } => {
                finder_prefix_keystream_info(&media_url, decode_key.as_deref())
            }
            MobileFeatureCommand::PrepareEmojiSticker {
                md5,
                url,
                encrypt_url,
                aes_key,
                thumb_url,
                extern_url,
            } => {
                let path = prepare_emoji_sticker(
                    md5.as_deref(),
                    url.as_deref(),
                    encrypt_url.as_deref(),
                    aes_key.as_deref(),
                    thumb_url.as_deref(),
                    extern_url.as_deref(),
                )
                .await?;
                Ok(json!({ "preparedEmoji": { "localPath": path } }))
            }
            MobileFeatureCommand::ContactPrivacyGet { username } => {
                let state = cat1_ext::contact_privacy_get_guarded(&self.rpc, &username, guard)
                    .await
                    .map_err(classify_mobile_error)?;
                Ok(json!({ "contactPrivacy": state }))
            }
            MobileFeatureCommand::ContactPrivacySet {
                username,
                chats_only,
                hide_my_posts,
                hide_their_posts,
            } => {
                let state = cat1_ext::contact_privacy_set_guarded(
                    &self.rpc,
                    &username,
                    chats_only,
                    hide_my_posts,
                    hide_their_posts,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "contactPrivacy": state }))
            }
            MobileFeatureCommand::ContactPrivacyBatchGet { usernames } => {
                let batch = cat1_ext::contact_privacy_batch_get_guarded(&self.rpc, &usernames, guard)
                    .await
                    .map_err(classify_mobile_error)?;
                Ok(json!({ "contactPrivacyBatch": batch }))
            }
            MobileFeatureCommand::ContactBlockSet { username, blocked } => {
                let user = username.trim().to_owned();
                let own_account = self
                    .client
                    .export_account_state()
                    .map(|s| s.own_username.clone())
                    .unwrap_or_default();
                if user.is_empty()
                    || user.len() > 128
                    || user.chars().any(char::is_whitespace)
                    || user.ends_with("@chatroom")
                    || user.ends_with("@im.chatroom")
                    || (!own_account.is_empty() && user == own_account)
                {
                    return Err(MobileFeatureError::Session(SessionError::InvalidPage));
                }
                let final_blocked = if user.ends_with("@openim") {
                    let rpc = wechat_protocol::openim::oplog_request(
                        &wechat_protocol::openim::OpenImOplog::SetBlackList {
                            username: user.clone(),
                            on: blocked,
                        },
                    )
                    .map_err(classify_mobile_error)?;
                    let raw = self
                        .client
                        .contact_rpc_raw_guarded(&rpc, guard)
                        .await
                        .map_err(classify_mobile_error)?;
                    if wechat_protocol::protobuf::base_code(
                        &wechat_protocol::protobuf::decode(&raw).map_err(classify_mobile_error)?,
                    )
                    .map_err(classify_mobile_error)?
                        != 0
                    {
                        return Err(MobileFeatureError::Session(SessionError::Rejected));
                    }
                    match self.client.lookup_openim_contact_raw(&user, None, None).await {
                        Ok(detail_raw) => wechat_ext_compat::openim_ext::decode_openim_contact_detail(
                            &detail_raw,
                            &user,
                        )
                        .ok()
                        .and_then(|d| d.contact_type)
                        .map(|flag| flag & wechat_protocol::ContactMark::Block.bit() != 0)
                        .unwrap_or(blocked),
                        Err(_) => blocked,
                    }
                } else {
                    let reply = self
                        .client
                        .lookup_contacts_guarded(&[user.clone()], &guard)
                        .await
                        .map_err(classify_mobile_error)?;
                    let record = crate::directory::one_contact(reply, &user)
                        .ok_or(MobileFeatureError::Session(SessionError::InvalidPage))?;
                    if let Some(rpc) = wechat_protocol::contact_mark_request(
                        &record,
                        wechat_protocol::ContactMark::Block,
                        blocked,
                    )
                    .map_err(classify_mobile_error)?
                    {
                        let raw = self
                            .client
                            .contact_rpc_raw_guarded(&rpc, &guard)
                            .await
                            .map_err(classify_mobile_error)?;
                        let shape = wechat_protocol::GroupRpc {
                            cgi: rpc.cgi,
                            path: rpc.path.clone(),
                            body: Vec::new(),
                            opcode: Some(2),
                        };
                        let res = wechat_protocol::decode_group_mutation(&shape, &raw, &[])
                            .map_err(classify_mobile_error)?;
                        if res.uncertain || !res.accepted {
                            return Err(MobileFeatureError::Session(SessionError::Rejected));
                        }
                    }
                    match self.client.lookup_contacts_guarded(&[user.clone()], &guard).await {
                        Ok(readback) => crate::directory::one_contact(readback, &user)
                            .and_then(|entry| {
                                let bit = wechat_protocol::ContactMark::Block.bit();
                                wechat_ext_compat::contact_ops::primary_flags_covering(&entry, bit)
                                    .map(|f| f & bit != 0)
                            })
                            .unwrap_or(blocked),
                        Err(_) => blocked,
                    }
                };
                Ok(json!({
                    "contactBlock": {
                        "username": user,
                        "blocked": final_blocked
                    }
                }))
            }
            MobileFeatureCommand::ContactStarSet { username, starred } => {
                let user = username.trim().to_owned();
                let own_account = self
                    .client
                    .export_account_state()
                    .map(|s| s.own_username.clone())
                    .unwrap_or_default();
                if user.is_empty()
                    || user.len() > 128
                    || user.chars().any(char::is_whitespace)
                    || user.ends_with("@chatroom")
                    || user.ends_with("@im.chatroom")
                    || (!own_account.is_empty() && user == own_account)
                {
                    return Err(MobileFeatureError::Session(SessionError::InvalidPage));
                }
                let final_starred = if user.ends_with("@openim") {
                    let rpc = wechat_protocol::openim::oplog_request(
                        &wechat_protocol::openim::OpenImOplog::SetStar {
                            username: user.clone(),
                            on: starred,
                        },
                    )
                    .map_err(classify_mobile_error)?;
                    let raw = self
                        .client
                        .contact_rpc_raw_guarded(&rpc, &guard)
                        .await
                        .map_err(classify_mobile_error)?;
                    if wechat_protocol::protobuf::base_code(
                        &wechat_protocol::protobuf::decode(&raw).map_err(classify_mobile_error)?,
                    )
                    .map_err(classify_mobile_error)?
                        != 0
                    {
                        return Err(MobileFeatureError::Session(SessionError::Rejected));
                    }
                    starred
                } else {
                    let reply = self
                        .client
                        .lookup_contacts_guarded(&[user.clone()], &guard)
                        .await
                        .map_err(classify_mobile_error)?;
                    let record = crate::directory::one_contact(reply, &user)
                        .ok_or(MobileFeatureError::Session(SessionError::InvalidPage))?;
                    if let Some(rpc) = wechat_protocol::contact_mark_request(
                        &record,
                        wechat_protocol::ContactMark::Star,
                        starred,
                    )
                    .map_err(classify_mobile_error)?
                    {
                        let raw = self
                            .client
                            .contact_rpc_raw_guarded(&rpc, &guard)
                            .await
                            .map_err(classify_mobile_error)?;
                        let shape = wechat_protocol::GroupRpc {
                            cgi: rpc.cgi,
                            path: rpc.path.clone(),
                            body: Vec::new(),
                            opcode: Some(2),
                        };
                        let res = wechat_protocol::decode_group_mutation(&shape, &raw, &[])
                            .map_err(classify_mobile_error)?;
                        if res.uncertain || !res.accepted {
                            return Err(MobileFeatureError::Session(SessionError::Rejected));
                        }
                    }
                    match self.client.lookup_contacts_guarded(&[user.clone()], &guard).await {
                        Ok(readback) => crate::directory::one_contact(readback, &user)
                            .and_then(|entry| {
                                let bit = wechat_protocol::ContactMark::Star.bit();
                                wechat_ext_compat::contact_ops::primary_flags_covering(&entry, bit)
                                    .map(|f| f & bit != 0)
                            })
                            .unwrap_or(starred),
                        Err(_) => starred,
                    }
                };
                Ok(json!({ "contactStar": { "username": user, "starred": final_starred } }))
            }
            MobileFeatureCommand::BizSearch { query, offset } => {
                let reply =
                    ecosystem_ext::search_biz_accounts_guarded(&self.rpc, &query, offset, &guard)
                        .await
                        .map_err(classify_mobile_error)?;
                Ok(json!({ "webSearch": reply }))
            }
            MobileFeatureCommand::ContactLabelManage {
                op,
                name,
                label_id,
                label_ids,
                usernames,
                add_to_label,
            } => {
                use wechat_protocol::contact_labels as labels;
                let state = self
                    .client
                    .export_account_state()
                    .map_err(classify_mobile_error)?;
                let rejected = |raw: &[u8]| -> Result<(), MobileFeatureError> {
                    let f = wechat_protocol::protobuf::decode(raw).map_err(classify_mobile_error)?;
                    if wechat_protocol::protobuf::base_code(&f).map_err(classify_mobile_error)? != 0 {
                        return Err(MobileFeatureError::Session(SessionError::Rejected));
                    }
                    Ok(())
                };
                match op.as_str() {
                    "create" => {
                        let clean = name.as_deref().unwrap_or("").trim().to_owned();
                        labels::validate_label_name(&clean).map_err(classify_mobile_error)?;
                        let rpc = labels::add_labels_request(&state, &[clean.as_str()])
                            .map_err(classify_mobile_error)?;
                        let raw = self
                            .client
                            .contact_rpc_raw_guarded(&rpc, &guard)
                            .await
                            .map_err(classify_mobile_error)?;
                        rejected(&raw)?;
                        if !usernames.is_empty() {
                            let all = wechat_ext_compat::contact_labels::fetch_contact_labels_guarded(
                                &self.rpc, &guard,
                            )
                            .await
                            .map_err(classify_mobile_error)?;
                            if let Some(created) = all.iter().find(|l| l.name == clean) {
                                let assignments = self
                                    .label_assignments_for(&usernames, created.id, true, &guard)
                                    .await?;
                                if !assignments.is_empty() {
                                    let arpc = labels::modify_contact_labels_request(&state, &assignments)
                                        .map_err(classify_mobile_error)?;
                                    let araw = self
                                        .client
                                        .contact_rpc_raw_guarded(&arpc, &guard)
                                        .await
                                        .map_err(classify_mobile_error)?;
                                    rejected(&araw)?;
                                }
                            }
                        }
                        Ok(json!({ "ok": true }))
                    }
                    "rename" => {
                        let id = label_id.ok_or(MobileFeatureError::Session(SessionError::InvalidPage))?;
                        let clean = name.as_deref().unwrap_or("").trim().to_owned();
                        labels::validate_label_name(&clean).map_err(classify_mobile_error)?;
                        let rpc = labels::rename_label_request(
                            &state,
                            &labels::ContactLabel { id, name: clean },
                        )
                        .map_err(classify_mobile_error)?;
                        let raw = self
                            .client
                            .contact_rpc_raw_guarded(&rpc, &guard)
                            .await
                            .map_err(classify_mobile_error)?;
                        rejected(&raw)?;
                        Ok(json!({ "ok": true }))
                    }
                    "delete" => {
                        let mut ids = label_ids;
                        if let Some(id) = label_id {
                            if !ids.contains(&id) {
                                ids.push(id);
                            }
                        }
                        if ids.is_empty() {
                            return Err(MobileFeatureError::Session(SessionError::InvalidPage));
                        }
                        let rpc = labels::delete_labels_request(&state, &ids)
                            .map_err(classify_mobile_error)?;
                        let raw = self
                            .client
                            .contact_rpc_raw_guarded(&rpc, &guard)
                            .await
                            .map_err(classify_mobile_error)?;
                        rejected(&raw)?;
                        Ok(json!({ "ok": true }))
                    }
                    "set_members" => {
                        let id = label_id.ok_or(MobileFeatureError::Session(SessionError::InvalidPage))?;
                        let assignments = self
                            .label_assignments_for(&usernames, id, add_to_label, &guard)
                            .await?;
                        if assignments.is_empty() {
                            return Err(MobileFeatureError::Session(SessionError::InvalidPage));
                        }
                        let rpc = labels::modify_contact_labels_request(&state, &assignments)
                            .map_err(classify_mobile_error)?;
                        let raw = self
                            .client
                            .contact_rpc_raw_guarded(&rpc, &guard)
                            .await
                            .map_err(classify_mobile_error)?;
                        rejected(&raw)?;
                        Ok(json!({ "ok": true }))
                    }
                    _ => Err(MobileFeatureError::Session(SessionError::InvalidPage)),
                }
            }
            MobileFeatureCommand::OpenimChatroomAction {
                op,
                room,
                members,
                desc_or_qrcode,
                inviter,
                ticket,
            } => {
                let reply = openim_ext::openim_chatroom_action_guarded(
                    &self.rpc,
                    &op,
                    &room,
                    &members,
                    desc_or_qrcode.as_deref(),
                    inviter.as_deref(),
                    ticket.as_deref(),
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                let ok = reply.ok;
                Ok(json!({ "openimChatroom": reply, "ok": ok }))
            }
            MobileFeatureCommand::ExtDeviceLoginConfirm {
                op,
                login_url,
                sync_msg,
                enable_auto_login,
            } => {
                let reply = profile_ext::ext_device_login_confirm_guarded(
                    &self.rpc,
                    &op,
                    &login_url,
                    sync_msg,
                    enable_auto_login,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                let ok = reply.ok;
                Ok(json!({ "extDeviceLoginConfirm": reply, "ok": ok }))
            }
            MobileFeatureCommand::WebTranslateH5 {
                url,
                sources,
                from_lang,
                to_lang,
            } => {
                let reply = cat1_ext::web_translate_h5_guarded(
                    &self.rpc,
                    &url,
                    &sources,
                    &from_lang,
                    &to_lang,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "webTranslateH5": reply, "ok": true }))
            }
            MobileFeatureCommand::BizListenArticle { url } => {
                let reply = cat1_ext::biz_listen_article_guarded(&self.rpc, &url, guard)
                    .await
                    .map_err(classify_mobile_error)?;
                let ok = reply.ok;
                Ok(json!({ "bizListenArticle": reply, "ok": ok }))
            }
            MobileFeatureCommand::MassSend {
                to_usernames,
                text,
                image_base64,
            } => {
                let decoded_img = match image_base64.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    Some(b64) => Some(
                        STANDARD
                            .decode(b64)
                            .map_err(|_| MobileFeatureError::Session(SessionError::InvalidPage))?,
                    ),
                    None => None,
                };
                let reply = cat1_ext::mass_send_ext_guarded(
                    &self.rpc,
                    &to_usernames,
                    &text,
                    decoded_img.as_deref(),
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                let ok = reply.ok;
                Ok(json!({ "massSend": reply, "ok": ok }))
            }
            MobileFeatureCommand::ForcePushAction {
                action,
                username,
                force_push_id,
                duration_secs,
                desc,
            } => {
                let reply = cat1_ext::force_push_action_ext_guarded(
                    &self.rpc,
                    &action,
                    username.as_deref(),
                    force_push_id.as_deref(),
                    duration_secs,
                    desc.as_deref(),
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                let ok = reply.ok;
                Ok(json!({ "forcePush": reply, "ok": ok }))
            }
            MobileFeatureCommand::FacingChatroomAction {
                op_code,
                password,
                longitude,
                latitude,
                precision,
                ticket,
            } => {
                let reply = cat1_ext::facing_chatroom_action_ext_guarded(
                    &self.rpc,
                    op_code,
                    &password,
                    longitude,
                    latitude,
                    precision,
                    ticket.as_deref(),
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                let ok = reply.ok;
                Ok(json!({ "facingChatroom": reply, "ok": ok }))
            }
            MobileFeatureCommand::RadarSearchAction {
                op_code,
                longitude,
                latitude,
                precision,
            } => {
                let reply = cat1_ext::radar_search_action_ext_guarded(
                    &self.rpc,
                    op_code,
                    longitude,
                    latitude,
                    precision,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                let ok = reply.ok;
                Ok(json!({ "radarSearch": reply, "ok": ok }))
            }
            MobileFeatureCommand::MobileContactsAction {
                action,
                mobiles,
                md5,
            } => {
                let reply = cat1_ext::mobile_contacts_action_ext_guarded(
                    &self.rpc,
                    &action,
                    &mobiles,
                    md5.as_deref(),
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                let ok = reply.ok;
                Ok(json!({ "mobileContacts": reply, "ok": ok }))
            }
            MobileFeatureCommand::FavSpaceInfo => {
                let reply = cat1_ext::fav_space_info_ext_guarded(&self.rpc, guard)
                    .await
                    .map_err(classify_mobile_error)?;
                let ok = reply.ok;
                Ok(json!({ "favSpace": reply, "ok": ok }))
            }
            MobileFeatureCommand::SubscribeMsgAction {
                action,
                biz_username,
                is_open,
            } => {
                let reply = if action.trim() == "get" {
                    guard().map_err(classify_mobile_error)?;
                    let res = self
                        .client
                        .official_account_notices(
                            biz_username.trim(),
                            wechat_protocol::official_accounts::SubscribeMsgReadAction::Settings,
                        )
                        .await
                        .map_err(classify_mobile_error)?;
                    cat1_ext::SubscribeMsgReply {
                        ok: true,
                        is_open: res.is_open,
                        notify_switch_status: res
                            .notify_switch_status
                            .unwrap_or(if res.is_open { 1 } else { 0 }),
                        items: res
                            .items
                            .into_iter()
                            .map(|it| cat1_ext::SubscribeMsgItemSummary {
                                template_id: it.template_id,
                                title: it.title,
                                setting_status: it.setting_status,
                                is_open: it.is_open,
                                is_ban: it.is_ban,
                            })
                            .collect(),
                        detail: None,
                    }
                } else {
                    cat1_ext::subscribe_msg_action_ext_guarded(
                        &self.rpc,
                        &action,
                        &biz_username,
                        is_open,
                        guard,
                    )
                    .await
                    .map_err(classify_mobile_error)?
                };
                let ok = reply.ok;
                Ok(json!({ "subscribeMsg": reply, "ok": ok }))
            }
            MobileFeatureCommand::InvoiceTitleAction {
                action,
                item,
                group_id,
            } => {
                let reply = cat1_ext::invoice_title_action_ext_guarded(
                    &self.rpc,
                    &action,
                    item.as_ref(),
                    group_id,
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                let ok = reply.ok;
                Ok(json!({ "invoiceTitle": reply, "ok": ok }))
            }
            MobileFeatureCommand::MomentsCommentEmoji {
                object_id,
                publisher,
                own_display_name,
                content,
                emoji_md5,
                emoji_desc,
            } => {
                let mut display = own_display_name
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .unwrap_or_default();
                if display.is_empty() {
                    if let Ok(profile) = profile_ext::fetch_own_profile_guarded(&self.rpc, &guard).await {
                        display = if !profile.nickname.trim().is_empty() {
                            profile.nickname
                        } else {
                            profile.username
                        };
                    }
                }
                if display.is_empty() {
                    display = self
                        .client
                        .export_account_state()
                        .map_err(classify_mobile_error)?
                        .own_username
                        .clone();
                }
                let created_at = wire::unix_time().map_err(classify_mobile_error)?;
                let sequence = crate::moments::reserve_sequence()
                    .ok_or_else(|| MobileFeatureError::Detail("评论序列不可用".into()))?;
                let post = wechat_ext_moments::MomentsRpcClient::new(&self.rpc)
                    .moments_emoji_comment_guarded(
                        object_id,
                        publisher,
                        display,
                        content,
                        emoji_md5,
                        emoji_desc,
                        created_at,
                        sequence,
                        guard,
                    )
                    .await
                    .map_err(classify_mobile_error)?;
                Ok(json!({ "ok": true, "post": post }))
            }
            MobileFeatureCommand::TopStoryAction {
                op,
                channel,
                offset,
                last_buffer_base64,
                doc_id,
                doc_url,
                title,
                content,
                object_buffer,
                comment_id,
                reply_id,
                sub_reply_id,
                usernames,
                block_type,
                version,
                action,
                op_type,
                scene,
            } => {
                let reply = ecosystem_ext::topstory_action_guarded(
                    &self.rpc,
                    ecosystem_ext::TopStoryActionInput {
                        op: &op,
                        channel: channel.as_deref(),
                        offset,
                        last_buffer_base64: last_buffer_base64.as_deref(),
                        doc_id: doc_id.as_deref(),
                        doc_url: doc_url.as_deref(),
                        title: title.as_deref(),
                        content: content.as_deref(),
                        object_buffer: object_buffer.as_deref(),
                        comment_id: comment_id.as_deref(),
                        reply_id: reply_id.as_deref(),
                        sub_reply_id: sub_reply_id.as_deref(),
                        usernames: &usernames,
                        block_type,
                        version,
                        action,
                        op_type,
                        scene,
                    },
                    guard,
                )
                .await
                .map_err(classify_mobile_error)?;
                Ok(json!({ "topStory": reply }))
            }
            MobileFeatureCommand::ClawBotSync { position_base64 } => {
                guard().map_err(classify_mobile_error)?;
                let position = match position_base64.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    Some(encoded) => STANDARD
                        .decode(encoded)
                        .map_err(|_| MobileFeatureError::Detail("无效的 ClawBot 同步游标".into()))?,
                    None => Vec::new(),
                };
                let page = self
                    .client
                    .clawbot_sync(&position)
                    .await
                    .map_err(classify_mobile_error)?;
                let own_username = self
                    .client
                    .export_account_state()
                    .map_err(|e| MobileFeatureError::Session(classify(e)))?
                    .own_username
                    .clone();
                let commands: Vec<wire::SyncCommand> = page
                    .messages
                    .into_iter()
                    .map(|payload| wire::SyncCommand { id: 5, payload })
                    .collect();
                let (
                    messages,
                    recalls,
                    deferred,
                    _quote_blocked,
                    _friend_requests,
                    _contact_removals,
                    _group_departures,
                    _moment_read,
                    _moment_feed_read,
                    read_cutoffs,
                    _contact_hints,
                    _sticker_library_changed,
                    _payment_updates,
                    read_controls,
                    recall_offsets,
                    _migration_events,
                    _own_profile_updates,
                    security_checks,
                ) = crate::project_commands(commands, &own_username)
                    .map_err(|code| MobileFeatureError::Detail(format!("ClawBot 消息解析失败 ({code})")))?;
                Ok(json!({
                    "clawbotSync": {
                        "positionBase64": STANDARD.encode(&page.position),
                        "hasMore": page.more,
                        "messages": messages,
                        "recalls": recalls,
                        "recallOffsets": recall_offsets,
                        "deferred": deferred,
                        "readCutoffs": read_cutoffs,
                        "readControls": read_controls,
                        "securityChecks": security_checks,
                        "skippedCount": page.skipped.len(),
                    }
                }))
            }
            MobileFeatureCommand::ClawBotContacts { chats } => {
                let mut seen = std::collections::BTreeSet::new();
                let valid: Vec<String> = chats
                    .into_iter()
                    .map(|id| id.trim().to_owned())
                    .filter(|id| wechat_protocol::clawbot::is_clawbot_chat(id) && seen.insert(id.clone()))
                    .collect();
                if valid.is_empty() {
                    return Ok(json!({ "clawbotContacts": [] }));
                }
                let state = self
                    .client
                    .export_account_state()
                    .map_err(|e| MobileFeatureError::Session(classify(e)))?;
                let mut out = Vec::new();
                for chunk in valid.chunks(wechat_protocol::clawbot::CONTACT_LIMIT) {
                    guard().map_err(classify_mobile_error)?;
                    let rpc = wechat_protocol::clawbot::contacts_request(&state, chunk)
                        .map_err(classify_mobile_error)?;
                    let raw = self
                        .client
                        .contact_rpc_raw(&rpc)
                        .await
                        .map_err(classify_mobile_error)?;
                    let records = wechat_protocol::clawbot::decode_contacts_response(&raw)
                        .map_err(classify_mobile_error)?;
                    for record in records {
                        let flags = wechat_ext_compat::contact_ops::thread_preference_flags(&record).ok();
                        let pinned = flags.as_ref().and_then(|f| f.pinned);
                        let muted = flags.as_ref().and_then(|f| f.muted);
                        out.push(json!({
                            "username": record.username,
                            "nickname": record.nickname,
                            "remark": record.remark,
                            "alias": record.alias,
                            "avatarUrl": record.large_avatar_url.or(record.small_avatar_url),
                            "pinned": pinned,
                            "muted": muted,
                        }));
                    }
                }
                Ok(json!({ "clawbotContacts": out }))
            }
            MobileFeatureCommand::ClawBotChatSetting {
                chat,
                setting,
                enabled,
            } => {
                guard().map_err(classify_mobile_error)?;
                let chat_id = chat.trim().to_owned();
                let kind = match setting.trim().to_ascii_lowercase().as_str() {
                    "pin" => wechat_protocol::clawbot::ClawBotChatSetting::Pin,
                    "mute" => wechat_protocol::clawbot::ClawBotChatSetting::Mute,
                    _ => return Err(MobileFeatureError::Detail("不支持的 ClawBot 设置项".into())),
                };
                let state = self
                    .client
                    .export_account_state()
                    .map_err(|e| MobileFeatureError::Session(classify(e)))?;
                let rpc = wechat_protocol::clawbot::setting_request(&state, &chat_id, kind, enabled)
                    .map_err(classify_mobile_error)?;
                let raw = self
                    .client
                    .contact_rpc_raw(&rpc)
                    .await
                    .map_err(classify_mobile_error)?;
                let fields = wechat_protocol::protobuf::decode(&raw)
                    .map_err(classify_mobile_error)?;
                let code = wechat_protocol::protobuf::base_code(&fields)
                    .map_err(classify_mobile_error)?;
                if code != 0 {
                    return Err(classify_mobile_error(
                        wechat_protocol::ServiceRejected::new(
                            wechat_protocol::Service::ClawBot,
                            code,
                        )
                        .into(),
                    ));
                }
                Ok(json!({ "ok": true }))
            }
            MobileFeatureCommand::MigrationInspectQr { .. }
            | MobileFeatureCommand::MigrationResolveQr { .. }
            | MobileFeatureCommand::MigrationStart { .. }
            | MobileFeatureCommand::MigrationPoll
            | MobileFeatureCommand::MigrationCancel
            | MobileFeatureCommand::MigrationAcceptMobile { .. }
            | MobileFeatureCommand::MigrationNotifyStop { .. } => unreachable!(),
        }
    }

    pub(crate) async fn resolve_migration_qr_guarded(
        &self,
        raw_uri: &str,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<ecosystem_ext::ResolvedConnectInfo, MobileFeatureError> {
        self.ensure_identity().map_err(MobileFeatureError::Session)?;
        let lease = self
            .client
            .account_lease()
            .map_err(|e| MobileFeatureError::Session(classify(e)))?;
        let guard = move || -> anyhow::Result<()> {
            anyhow::ensure!(
                lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire),
                "Mobile feature scope ended"
            );
            Ok(())
        };
        guard().map_err(|_| MobileFeatureError::Session(SessionError::Terminal))?;
        ecosystem_ext::resolve_migration_connect_info(&self.rpc, raw_uri, guard)
            .await
            .map_err(classify_mobile_error)
    }

    pub(crate) async fn create_migration_server_guarded(
        &self,
        addrs: &[ecosystem_ext::ConnectInfoEndpoint],
        pc_name: &str,
        wifi_name: &str,
        scene: u32,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<ecosystem_ext::CreatedMigrationServerTicket, MobileFeatureError> {
        self.ensure_identity().map_err(MobileFeatureError::Session)?;
        let lease = self
            .client
            .account_lease()
            .map_err(|e| MobileFeatureError::Session(classify(e)))?;
        let guard = move || -> anyhow::Result<()> {
            anyhow::ensure!(
                lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire),
                "Mobile feature scope ended"
            );
            Ok(())
        };
        guard().map_err(|_| MobileFeatureError::Session(SessionError::Terminal))?;
        ecosystem_ext::create_migration_pc_server_session(
            &self.rpc,
            addrs,
            pc_name,
            wifi_name,
            scene,
            guard,
        )
        .await
        .map_err(classify_mobile_error)
    }

    pub(crate) async fn send_migration_stop_notify_guarded(
        &self,
        code: u64,
        server_id: Option<&str>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
    ) -> Result<(), MobileFeatureError> {
        self.ensure_identity().map_err(MobileFeatureError::Session)?;
        let lease = self
            .client
            .account_lease()
            .map_err(|e| MobileFeatureError::Session(classify(e)))?;
        let guard = move || -> anyhow::Result<()> {
            anyhow::ensure!(
                lease.current() && allowed.load(Ordering::Acquire) && scope.load(Ordering::Acquire),
                "Mobile feature scope ended"
            );
            Ok(())
        };
        guard().map_err(|_| MobileFeatureError::Session(SessionError::Terminal))?;
        status_notify_ext::send_migration_status_notify_guarded(&self.rpc, code, server_id, guard)
            .await
            .map_err(classify_mobile_error)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wechat_ext_rpc::{ExtensionService, ExtensionServiceRejected};

    #[test]
    fn classify_mobile_error_surfaces_diagnostics_and_preserves_session_auth() {
        let auth_err = anyhow::Error::new(ExtensionServiceRejected::new(
            ExtensionService::Profile,
            -13,
        ));
        assert!(matches!(
            classify_mobile_error(auth_err),
            MobileFeatureError::Session(SessionError::ServiceRequiresApproval)
        ));

        let biz_err = anyhow::Error::new(ExtensionServiceRejected::new(
            ExtensionService::Ecosystem,
            -1,
        ))
        .context("invalid param");
        match classify_mobile_error(biz_err) {
            MobileFeatureError::Detail(msg) => {
                assert!(msg.contains("-1"), "missing ret code in {msg}");
                assert!(msg.contains("invalid param"), "missing err msg in {msg}");
            }
            other => panic!("unexpected variant: {other:?}"),
        }

        let route_err = anyhow::anyhow!("Unsupported native route");
        match classify_mobile_error(route_err) {
            MobileFeatureError::Detail(msg) => assert!(msg.contains("Unsupported native route")),
            other => panic!("unexpected variant: {other:?}"),
        }
    }

    #[test]
    fn finder_video_url_normalization_and_mp4_header_detection() {
        let norm = normalize_finder_video_url("http://wxapp.tc.qq.com/251/20302/stodownload?encfilekey=123")
            .expect("trusted host should normalize");
        assert_eq!(norm.scheme(), "https");
        assert_eq!(norm.host_str(), Some("finder.video.qq.com"));
        assert!(normalize_finder_video_url("https://evil.example.com/a.mp4").is_err());

        assert!(looks_like_mp4_header(b"\x00\x00\x00\x18ftypisom\x00\x00\x02\x00"));
        assert!(!looks_like_mp4_header(b"<html><body>403</body></html>"));
        assert!(looks_like_html_or_text_error(b"  <html>Forbidden</html>"));

        assert_eq!(FINDER_VIDEO_MAX_BYTES, 1024 * 1024 * 1024);
        let mut plain_prefix = vec![0u8; 512];
        plain_prefix[..12].copy_from_slice(b"\x00\x00\x00\x18ftypisom");
        assert!(decrypt_and_validate_finder_prefix(&mut plain_prefix, Some(123456)).is_ok());

        let mut encrypted = vec![0u8; 512];
        encrypted[..12].copy_from_slice(b"\x00\x00\x00\x18ftypisom");
        let stream = wechat_media::channels::channels_prefix_keystream(987654);
        wechat_media::channels::apply_channels_prefix(&mut encrypted, 0, &stream);
        assert!(decrypt_and_validate_finder_prefix(&mut encrypted, Some(987654)).is_ok());
        assert!(looks_like_mp4_header(&encrypted));

        let mut html_err = b"<html><body>expired</body></html>".to_vec();
        html_err.resize(512, b' ');
        assert!(decrypt_and_validate_finder_prefix(&mut html_err, None).is_err());
    }

    #[test]
    fn finder_prefix_keystream_info_normalizes_and_derives_keystream_without_network() {
        use base64::Engine as _;

        let with_key = finder_prefix_keystream_info(
            "http://wxapp.tc.qq.com/251/20302/stodownload?encfilekey=abc",
            Some("987654"),
        )
        .expect("trusted host with key");
        assert_eq!(
            with_key["finderVideo"]["normalizedUrl"],
            "https://finder.video.qq.com/251/20302/stodownload?encfilekey=abc"
        );
        let b64 = with_key["finderVideo"]["keystreamBase64"]
            .as_str()
            .expect("base64 keystream");
        let raw = base64::engine::general_purpose::STANDARD
            .decode(b64)
            .expect("valid base64");
        assert_eq!(raw.len(), 131_072);

        let no_key = finder_prefix_keystream_info(
            "https://finder.video.qq.com/video.mp4",
            Some("0"),
        )
        .expect("zero key ok");
        assert!(no_key["finderVideo"]["keystreamBase64"].is_null());

        assert!(finder_prefix_keystream_info("https://evil.example.com/a.mp4", None).is_err());
    }

    #[test]
    fn decode_webp_to_png_bounded_accepts_valid_webp_and_rejects_oversized_dimensions() {
        let small = image::RgbaImage::from_pixel(16, 16, image::Rgba([12, 34, 56, 255]));
        let mut valid_webp = Vec::new();
        image::DynamicImage::ImageRgba8(small)
            .write_to(&mut std::io::Cursor::new(&mut valid_webp), image::ImageFormat::WebP)
            .expect("encode small webp");
        let png = decode_webp_to_png_bounded(&valid_webp).expect("valid small webp decodes");
        assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));

        // Craft a minimal lossy VP8L WebP header advertising 16384x16384 (exceeding EMOJI_WEBP_MAX_DIM = 4096).
        let w_minus_1: u32 = 16384 - 1;
        let h_minus_1: u32 = 16384 - 1;
        let bits: u32 = (w_minus_1 & 0x3FFF) | ((h_minus_1 & 0x3FFF) << 14);
        let vp8l_payload = [
            0x2F,
            (bits & 0xFF) as u8,
            ((bits >> 8) & 0xFF) as u8,
            ((bits >> 16) & 0xFF) as u8,
            ((bits >> 24) & 0xFF) as u8,
            0x00,
        ];
        let mut bomb_webp = Vec::new();
        bomb_webp.extend_from_slice(b"RIFF");
        let riff_size: u32 = 4 + 8 + vp8l_payload.len() as u32;
        bomb_webp.extend_from_slice(&riff_size.to_le_bytes());
        bomb_webp.extend_from_slice(b"WEBPVP8L");
        bomb_webp.extend_from_slice(&(vp8l_payload.len() as u32).to_le_bytes());
        bomb_webp.extend_from_slice(&vp8l_payload);
        assert!(decode_webp_to_png_bounded(&bomb_webp).is_err());
    }
}
