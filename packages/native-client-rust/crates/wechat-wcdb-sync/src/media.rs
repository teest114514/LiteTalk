//! Local macOS WeChat 4.x media lookup (`hardlink/hardlink.db`) and `.dat` decryption,
//! modeled after `chatlog_alpha-private`'s `wcdb/media.go`, `model/media_v4.go`, and `pkg/util/dat2img`.

use crate::{
    keys::{discover_img_key_for_data_dir, load_all_keys_json, normalize_db_key},
    sync::open_wcdb_readonly,
};
use anyhow::{bail, Context, Result};
use openssl::symm::{Cipher, Crypter, Mode};
use rusqlite::params;
use std::{
    collections::BTreeMap,
    fs,
    io::{Read, Seek, SeekFrom},
    path::{Component, Path, PathBuf},
    process::{Command, Stdio},
    sync::{Mutex, OnceLock},
};
use zeroize::Zeroizing;

const V4_FORMAT1_HEADER: [u8; 6] = [0x07, 0x08, 0x56, 0x31, 0x08, 0x07];
pub(crate) const V4_FORMAT2_HEADER: [u8; 6] = [0x07, 0x08, 0x56, 0x32, 0x08, 0x07];
const V4_FORMAT1_AES_KEY: &[u8; 16] = b"cfcd208495d565ef";
const DEFAULT_V4_XOR_KEY: u8 = 0x37;
const MAX_MEDIA_BYTES: u64 = 50 * 1024 * 1024;

static XOR_KEY_CACHE: OnceLock<Mutex<BTreeMap<PathBuf, u8>>> = OnceLock::new();

fn xor_key_cache() -> &'static Mutex<BTreeMap<PathBuf, u8>> {
    XOR_KEY_CACHE.get_or_init(|| Mutex::new(BTreeMap::new()))
}

#[derive(Debug, Clone)]
pub struct LoadedNativeMedia {
    pub mime: String,
    pub bytes: Vec<u8>,
    pub file_name: Option<String>,
}

#[derive(Debug, Clone)]
struct HardlinkRow {
    _md5: String,
    hardlink_type: i64,
    file_name: String,
    file_size: i64,
    modify_time: i64,
    extra_buffer: Vec<u8>,
    dir1: String,
    dir2: String,
}

fn is_valid_md5(s: &str) -> bool {
    s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn escape_like_literal(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '!' | '%' | '_' => {
                out.push('!');
                out.push(ch);
            }
            _ => out.push(ch),
        }
    }
    out
}

fn image_dat_tier(name: &str) -> u8 {
    let lower = name.trim().to_ascii_lowercase();
    let base = lower.strip_suffix(".dat").unwrap_or(&lower);
    if base.ends_with("_h")
        || base.ends_with(".h")
        || base.ends_with("_hd")
        || base.ends_with(".hd")
    {
        4
    } else if base.ends_with("_b") || base.ends_with(".b") {
        3
    } else if base.ends_with("_t")
        || base.ends_with(".t")
        || base.ends_with("_thumb")
        || base.ends_with(".thumb")
    {
        1
    } else if lower.ends_with(".dat") {
        2
    } else {
        0
    }
}

fn video_name_tier(name: &str) -> u8 {
    let lower = name.trim().to_ascii_lowercase();
    if lower.ends_with(".mp4") {
        3
    } else if lower.ends_with(".mov")
        || lower.ends_with(".m4v")
        || lower.ends_with(".mkv")
        || lower.ends_with(".avi")
    {
        2
    } else if lower.ends_with(".jpg") || lower.ends_with(".jpeg") || lower.ends_with(".png") {
        1
    } else {
        0
    }
}

fn is_printable_utf8(raw: &[u8]) -> bool {
    if raw.is_empty() {
        return false;
    }
    let Ok(s) = std::str::from_utf8(raw) else {
        return false;
    };
    s.chars().all(|c| c >= ' ' && c != '\x7f')
}

fn push_alnum_tokens(s: &str, out: &mut Vec<String>) {
    let mut cur = String::new();
    for ch in s.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' {
            cur.push(ch);
        } else if !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
}

fn read_varint(buf: &[u8]) -> Option<(u64, usize)> {
    let mut val = 0u64;
    let mut shift = 0u32;
    for (idx, &b) in buf.iter().enumerate().take(10) {
        val |= ((b & 0x7f) as u64) << shift;
        if (b & 0x80) == 0 {
            return Some((val, idx + 1));
        }
        shift += 7;
    }
    None
}

/// Extract printable alphanumeric/underscore directory tokens from WeChat 4.x `extra_buffer`
/// (either plain UTF-8 or protobuf length-delimited fields), matching `MediaV4.extraBufferParts`.
fn extra_buffer_parts(raw: &[u8]) -> Vec<String> {
    if raw.is_empty() {
        return Vec::new();
    }
    let mut parts = Vec::new();
    if is_printable_utf8(raw) {
        if let Ok(s) = std::str::from_utf8(raw) {
            push_alnum_tokens(s, &mut parts);
        }
        return parts;
    }
    let mut pos = 0usize;
    while pos < raw.len() {
        let Some((tag, n)) = read_varint(&raw[pos..]) else {
            break;
        };
        pos += n;
        let wire_type = tag & 0x07;
        match wire_type {
            0 => {
                let Some((_, vn)) = read_varint(&raw[pos..]) else {
                    break;
                };
                pos += vn;
            }
            1 => {
                if pos + 8 > raw.len() {
                    break;
                }
                pos += 8;
            }
            2 => {
                let Some((len, ln)) = read_varint(&raw[pos..]) else {
                    break;
                };
                pos += ln;
                let len = len as usize;
                if pos + len > raw.len() {
                    break;
                }
                let slice = &raw[pos..pos + len];
                if is_printable_utf8(slice) {
                    if let Ok(s) = std::str::from_utf8(slice) {
                        push_alnum_tokens(s, &mut parts);
                    }
                }
                pos += len;
            }
            5 => {
                if pos + 4 > raw.len() {
                    break;
                }
                pos += 4;
            }
            _ => break,
        }
    }
    parts
}

fn is_safe_rel_component(s: &str) -> bool {
    if s.is_empty() || s.contains('/') || s.contains('\\') || s.contains('\0') {
        return false;
    }
    let mut comps = Path::new(s).components();
    matches!(comps.next(), Some(Component::Normal(_))) && comps.next().is_none()
}

fn reconstruct_media_rel_path(kind: &str, row: &HardlinkRow) -> Option<PathBuf> {
    if !is_safe_rel_component(&row.file_name) {
        return None;
    }
    let extra = extra_buffer_parts(&row.extra_buffer);
    match kind {
        "image" => {
            if !is_safe_rel_component(&row.dir1) || !is_safe_rel_component(&row.dir2) {
                return None;
            }
            if row.hardlink_type == 4 && !extra.is_empty() && is_safe_rel_component(&extra[0]) {
                Some(
                    PathBuf::from("msg")
                        .join("attach")
                        .join(&row.dir1)
                        .join(&row.dir2)
                        .join("Rec")
                        .join(&extra[0])
                        .join("Img")
                        .join(&row.file_name),
                )
            } else {
                Some(
                    PathBuf::from("msg")
                        .join("attach")
                        .join(&row.dir1)
                        .join(&row.dir2)
                        .join("Img")
                        .join(&row.file_name),
                )
            }
        }
        "video" => {
            if !is_safe_rel_component(&row.dir1) {
                return None;
            }
            if row.hardlink_type == 5
                && !extra.is_empty()
                && is_safe_rel_component(&row.dir2)
                && is_safe_rel_component(&extra[0])
            {
                Some(
                    PathBuf::from("msg")
                        .join("attach")
                        .join(&row.dir1)
                        .join(&row.dir2)
                        .join("Rec")
                        .join(&extra[0])
                        .join("V")
                        .join(&row.file_name),
                )
            } else {
                Some(
                    PathBuf::from("msg")
                        .join("video")
                        .join(&row.dir1)
                        .join(&row.file_name),
                )
            }
        }
        "file" => {
            if !is_safe_rel_component(&row.dir1) {
                return None;
            }
            if row.hardlink_type == 6
                && !extra.is_empty()
                && is_safe_rel_component(&row.dir2)
                && is_safe_rel_component(&extra[0])
            {
                let sub = if Path::new(&row.file_name).extension().is_none() {
                    "Dat"
                } else {
                    "F"
                };
                let mut p = PathBuf::from("msg")
                    .join("attach")
                    .join(&row.dir1)
                    .join(&row.dir2)
                    .join("Rec")
                    .join(&extra[0])
                    .join(sub);
                if extra.len() > 1 && is_safe_rel_component(&extra[1]) {
                    p = p.join(&extra[1]);
                }
                Some(p.join(&row.file_name))
            } else {
                Some(
                    PathBuf::from("msg")
                        .join("file")
                        .join(&row.dir1)
                        .join(&row.file_name),
                )
            }
        }
        _ => None,
    }
}

fn query_hardlink_rows(
    native_data_dir: &Path,
    keys_file: &Path,
    kind: &str,
    md5: &str,
) -> Result<Vec<HardlinkRow>> {
    let table = match kind {
        "image" => "image_hardlink_info_v4",
        "video" => "video_hardlink_info_v4",
        "file" => "file_hardlink_info_v4",
        _ => bail!("unsupported media kind: {kind}"),
    };
    let keys = load_all_keys_json(keys_file)?;
    let hardlink_key = normalize_db_key("hardlink/hardlink.db");
    let Some(key_hex) = keys.get(&hardlink_key) else {
        return Ok(Vec::new());
    };
    let db_path = native_data_dir
        .join("db_storage")
        .join("hardlink")
        .join("hardlink.db");
    if !db_path.is_file() {
        return Ok(Vec::new());
    }
    let db = open_wcdb_readonly(&db_path, key_hex)?;
    let sql = format!(
        "SELECT f.md5, f.type AS hardlink_type, f.file_name, f.file_size, f.modify_time, \
                f.extra_buffer, IFNULL(d1.username, '') AS dir1, IFNULL(d2.username, '') AS dir2 \
         FROM {table} f \
         LEFT JOIN dir2id d1 ON d1.rowid = f.dir1 \
         LEFT JOIN dir2id d2 ON d2.rowid = f.dir2 \
         WHERE f.md5 = ?1 OR f.file_name LIKE ?2 ESCAPE '!'"
    );
    let like_pat = format!("{}%", escape_like_literal(md5));
    let mut stmt = db.prepare(&sql)?;
    let rows = stmt.query_map(params![md5, like_pat], |r| {
        let extra = match r.get::<_, rusqlite::types::Value>(5)? {
            rusqlite::types::Value::Blob(b) => b,
            rusqlite::types::Value::Text(s) => s.into_bytes(),
            _ => Vec::new(),
        };
        Ok(HardlinkRow {
            _md5: r.get::<_, String>(0).unwrap_or_default(),
            hardlink_type: r.get::<_, i64>(1).unwrap_or(0),
            file_name: r.get::<_, String>(2).unwrap_or_default(),
            file_size: r.get::<_, i64>(3).unwrap_or(0),
            modify_time: r.get::<_, i64>(4).unwrap_or(0),
            extra_buffer: extra,
            dir1: r.get::<_, String>(6).unwrap_or_default(),
            dir2: r.get::<_, String>(7).unwrap_or_default(),
        })
    })?;
    let mut list: Vec<HardlinkRow> = rows.flatten().collect();
    list.sort_by(|a, b| {
        let tier_a = match kind {
            "image" => image_dat_tier(&a.file_name),
            "video" => video_name_tier(&a.file_name),
            _ => 0,
        };
        let tier_b = match kind {
            "image" => image_dat_tier(&b.file_name),
            "video" => video_name_tier(&b.file_name),
            _ => 0,
        };
        tier_b
            .cmp(&tier_a)
            .then_with(|| b.file_size.cmp(&a.file_size))
            .then_with(|| b.modify_time.cmp(&a.modify_time))
    });
    Ok(list)
}

fn sniff_renderable_image_mime(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        Some("image/jpeg")
    } else if bytes.starts_with(&[0x89, b'P', b'N', b'G']) {
        Some("image/png")
    } else if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        Some("image/gif")
    } else if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        Some("image/webp")
    } else if bytes.starts_with(b"BM") {
        Some("image/bmp")
    } else {
        None
    }
}

fn scan_xor_key_in_dir(dir: &Path, remaining_budget: &mut usize) -> Option<u8> {
    if *remaining_budget == 0 {
        return None;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return None;
    };
    for entry in entries.flatten() {
        if *remaining_budget == 0 {
            return None;
        }
        let path = entry.path();
        if path.is_dir() {
            if let Some(found) = scan_xor_key_in_dir(&path, remaining_budget) {
                return Some(found);
            }
            continue;
        }
        *remaining_budget = remaining_budget.saturating_sub(1);
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !name.ends_with("_t.dat") {
            continue;
        }
        let Ok(meta) = fs::metadata(&path) else {
            continue;
        };
        if meta.len() < 17 {
            continue;
        }
        let Ok(mut f) = fs::File::open(&path) else {
            continue;
        };
        let mut header = [0u8; 15];
        if f.read_exact(&mut header).is_err() {
            continue;
        }
        if header[..6] != V4_FORMAT1_HEADER && header[..6] != V4_FORMAT2_HEADER {
            continue;
        }
        let xor_len = u32::from_le_bytes(header[10..14].try_into().unwrap()) as u64;
        let data_len = meta.len().saturating_sub(15);
        if xor_len < 2 || xor_len > data_len {
            continue;
        }
        if f.seek(SeekFrom::End(-2)).is_err() {
            continue;
        }
        let mut tail = [0u8; 2];
        if f.read_exact(&mut tail).is_err() {
            continue;
        }
        let k0 = tail[0] ^ 0xFF;
        let k1 = tail[1] ^ 0xD9;
        if k0 == k1 {
            return Some(k0);
        }
    }
    None
}

fn account_xor_key(native_data_dir: &Path) -> u8 {
    if let Ok(cache) = xor_key_cache().lock() {
        if let Some(&k) = cache.get(native_data_dir) {
            return k;
        }
    }
    let mut budget = 600usize;
    let attach_dir = native_data_dir.join("msg").join("attach");
    let key = scan_xor_key_in_dir(&attach_dir, &mut budget).unwrap_or(DEFAULT_V4_XOR_KEY);
    if let Ok(mut cache) = xor_key_cache().lock() {
        if cache.len() >= 16 {
            cache.clear();
        }
        cache.insert(native_data_dir.to_path_buf(), key);
    }
    key
}

fn decrypt_aes_128_ecb_strict(ciphertext: &[u8], key: &[u8; 16]) -> Result<Vec<u8>> {
    if ciphertext.is_empty() {
        return Ok(Vec::new());
    }
    if ciphertext.len() % 16 != 0 {
        bail!("AES ciphertext length {} is not a multiple of 16", ciphertext.len());
    }
    let mut crypter = Crypter::new(Cipher::aes_128_ecb(), Mode::Decrypt, key, None)?;
    crypter.pad(false);
    let mut out = vec![0u8; ciphertext.len() + 16];
    let mut count = crypter.update(ciphertext, &mut out)?;
    count += crypter.finalize(&mut out[count..])?;
    out.truncate(count);
    if out.is_empty() {
        bail!("AES decrypted output is empty");
    }
    let pad = *out.last().unwrap() as usize;
    if pad == 0 || pad > 16 || pad > out.len() {
        bail!("invalid PKCS7 padding length: {pad}");
    }
    if !out[out.len() - pad..].iter().all(|&b| b as usize == pad) {
        bail!("invalid PKCS7 padding bytes");
    }
    out.truncate(out.len() - pad);
    Ok(out)
}

pub(crate) fn v4_payload_lengths(data: &[u8]) -> Result<(usize, usize)> {
    if data.len() < 15 {
        bail!("V4 dat payload too short");
    }
    let aes_size = u32::from_le_bytes(data[6..10].try_into().unwrap()) as usize;
    let xor_size = u32::from_le_bytes(data[10..14].try_into().unwrap()) as usize;
    let aligned_aes = (aes_size / 16 * 16)
        .checked_add(16)
        .context("invalid V4 AES section size")?;
    let payload_len = data.len() - 15;
    if payload_len < aligned_aes {
        bail!("V4 dat file shorter than declared AES section");
    }
    if payload_len - aligned_aes < xor_size {
        bail!("V4 dat file shorter than declared XOR tail");
    }
    Ok((aligned_aes, xor_size))
}

/// Decrypt a WeChat 4.x V4 `.dat` payload using explicit 16-byte AES key and 1-byte XOR key.
pub(crate) fn decrypt_v4_dat_payload(
    data: &[u8],
    aes_key: &[u8; 16],
    xor_key: u8,
) -> Result<Vec<u8>> {
    let (aligned_aes, xor_size) = v4_payload_lengths(data)?;
    let file_data = &data[15..];
    let aes_part = &file_data[..aligned_aes];
    let remaining = &file_data[aligned_aes..];
    let aes_plain = decrypt_aes_128_ecb_strict(aes_part, aes_key)?;
    let raw_len = remaining.len() - xor_size;
    let raw_middle = &remaining[..raw_len];
    let xor_tail = &remaining[raw_len..];

    let mut out = Vec::with_capacity(aes_plain.len() + raw_middle.len() + xor_tail.len());
    out.extend_from_slice(&aes_plain);
    out.extend_from_slice(raw_middle);
    for &b in xor_tail {
        out.push(b ^ xor_key);
    }
    Ok(out)
}

fn convert_wxgf_to_image(data: &[u8]) -> Option<(&'static str, Vec<u8>)> {
    if data.len() < 15 || &data[..4] != b"wxgf" {
        return None;
    }
    // 1. Find largest NAL partition and convert via ffmpeg if available.
    let header_len = data[4] as usize;
    if header_len < data.len() {
        let mut best: Option<(usize, usize)> = None;
        for pat in [&[0u8, 0, 0, 1][..], &[0u8, 0, 1][..]] {
            let mut offset = 0usize;
            while header_len + offset < data.len() {
                let hay = &data[header_len + offset..];
                let Some(rel) = hay.windows(pat.len()).position(|w| w == pat) else {
                    break;
                };
                let abs = header_len + offset + rel;
                if abs < 4 {
                    offset += rel + 1;
                    continue;
                }
                let len = u32::from_be_bytes(data[abs - 4..abs].try_into().unwrap()) as usize;
                if len == 0 || abs + len > data.len() {
                    offset += rel + 1;
                    continue;
                }
                if best.is_none_or(|(_, bl)| len > bl) {
                    best = Some((abs, len));
                }
                offset += rel + len;
            }
            if best.is_some() {
                break;
            }
        }
        if let Some((start, len)) = best {
            let slice = &data[start..start + len];
            for bin in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "ffmpeg"] {
                if let Ok(mut child) = Command::new(bin)
                    .args(["-i", "-", "-vframes", "1", "-c:v", "mjpeg", "-q:v", "4", "-f", "image2", "-"])
                    .stdin(Stdio::piped())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .spawn()
                {
                    if let Some(mut stdin) = child.stdin.take() {
                        use std::io::Write;
                        let _ = stdin.write_all(slice);
                    }
                    if let Ok(out) = child.wait_with_output() {
                        if out.status.success() && out.stdout.starts_with(&[0xFF, 0xD8, 0xFF]) {
                            return Some(("image/jpeg", out.stdout));
                        }
                    }
                }
            }
        }
    }
    // 2. Fallback: extract embedded standard image header if present.
    for (sig, mime) in [
        (&[0xFFu8, 0xD8, 0xFF][..], "image/jpeg"),
        (&[0x89u8, 0x50, 0x4E, 0x47][..], "image/png"),
        (&[0x47u8, 0x49, 0x46, 0x38][..], "image/gif"),
    ] {
        if let Some(idx) = data.windows(sig.len()).position(|w| w == sig) {
            return Some((mime, data[idx..].to_vec()));
        }
    }
    None
}

fn try_decode_legacy_v3_xor(data: &[u8]) -> Option<(&'static str, Vec<u8>)> {
    if data.len() < 4 {
        return None;
    }
    let magics: &[(&[u8], &str)] = &[
        (&[0xFF, 0xD8, 0xFF], "image/jpeg"),
        (&[0x89, 0x50, 0x4E, 0x47], "image/png"),
        (b"GIF8", "image/gif"),
    ];
    for &(magic, mime) in magics {
        let key = data[0] ^ magic[0];
        if magic.iter().enumerate().all(|(i, &m)| (data[i] ^ key) == m) {
            let decoded: Vec<u8> = data.iter().map(|&b| b ^ key).collect();
            return Some((mime, decoded));
        }
    }
    None
}

/// Decode a local WeChat 4.x `.dat` or plain image file into browser-renderable image bytes.
pub fn decode_wechat_image(
    raw: &[u8],
    native_data_dir: &Path,
) -> Result<(&'static str, Vec<u8>)> {
    decode_wechat_image_with_key(raw, native_data_dir, None, None)
}

fn image_aes_key(key: &str) -> Result<Zeroizing<[u8; 16]>> {
    let prefix = key
        .as_bytes()
        .get(..16)
        .context("image key must contain at least 16 bytes")?;
    let mut array = Zeroizing::new([0; 16]);
    array.copy_from_slice(prefix);
    Ok(array)
}

fn infer_jpeg_xor(raw: &[u8], xor_size: usize) -> Option<u8> {
    if xor_size < 2 || raw.len() < 17 {
        return None;
    }
    let k0 = raw[raw.len() - 2] ^ 0xFF;
    let k1 = raw[raw.len() - 1] ^ 0xD9;
    (k0 == k1).then_some(k0)
}

pub(crate) fn image_template_verifies(raw: &[u8], img_key: &str, xor_key: Option<u8>) -> bool {
    let Ok(aes_key) = image_aes_key(img_key) else {
        return false;
    };
    let Ok((_, xor_size)) = v4_payload_lengths(raw) else {
        return false;
    };
    let Some(xor) = xor_key
        .or_else(|| infer_jpeg_xor(raw, xor_size))
        .or_else(|| (xor_size == 0).then_some(0))
    else {
        return false;
    };
    let Ok(plain) = decrypt_v4_dat_payload(raw, &aes_key, xor) else {
        return false;
    };
    if plain.starts_with(&[0xFF, 0xD8, 0xFF]) {
        return plain.ends_with(&[0xFF, 0xD9]);
    }
    (xor_size == 0 || xor_key.is_some())
        && (sniff_renderable_image_mime(&plain).is_some() || plain.starts_with(b"wxgf"))
}

/// Decode a local image, using a supplied key before consulting the local configuration.
pub fn decode_wechat_image_with_key(
    raw: &[u8],
    native_data_dir: &Path,
    explicit_img_key: Option<&str>,
    explicit_xor_key: Option<u8>,
) -> Result<(&'static str, Vec<u8>)> {
    if let Some(mime) = sniff_renderable_image_mime(raw) {
        return Ok((mime, raw.to_vec()));
    }
    if raw.len() >= 15 && (raw[..6] == V4_FORMAT1_HEADER || raw[..6] == V4_FORMAT2_HEADER) {
        let is_format2 = raw[..6] == V4_FORMAT2_HEADER;
        let aes_key = if !is_format2 {
            Zeroizing::new(*V4_FORMAT1_AES_KEY)
        } else if let Some(key) = explicit_img_key {
            image_aes_key(key)?
        } else {
            let Some(img_key) = discover_img_key_for_data_dir(native_data_dir) else {
                bail!("WeChat V4 Format 2 image requires a locally supplied image key");
            };
            image_aes_key(&img_key)?
        };

        let (_, xor_size) = v4_payload_lengths(raw)?;
        let xor_key = explicit_xor_key
            .filter(|_| is_format2)
            .or_else(|| infer_jpeg_xor(raw, xor_size))
            .unwrap_or_else(|| {
                if xor_size == 0 {
                    0
                } else {
                    account_xor_key(native_data_dir)
                }
            });
        let decrypted = decrypt_v4_dat_payload(raw, &aes_key, xor_key)?;
        if let Some(mime) = sniff_renderable_image_mime(&decrypted) {
            return Ok((mime, decrypted));
        }
        if decrypted.starts_with(b"wxgf") {
            if let Some((mime, img)) = convert_wxgf_to_image(&decrypted) {
                return Ok((mime, img));
            }
        }
        bail!("decrypted V4 dat payload is not a recognized image format");
    }
    if let Some(decoded) = try_decode_legacy_v3_xor(raw) {
        return Ok(decoded);
    }
    bail!("unrecognized WeChat image format")
}

fn sniff_file_mime(file_name: &str, kind: &str) -> &'static str {
    let lower = file_name.to_ascii_lowercase();
    if kind == "video" || lower.ends_with(".mp4") {
        "video/mp4"
    } else if lower.ends_with(".mov") {
        "video/quicktime"
    } else if lower.ends_with(".pdf") {
        "application/pdf"
    } else if lower.ends_with(".txt") || lower.ends_with(".log") {
        "text/plain; charset=utf-8"
    } else if lower.ends_with(".jpg") || lower.ends_with(".jpeg") {
        "image/jpeg"
    } else if lower.ends_with(".png") {
        "image/png"
    } else {
        "application/octet-stream"
    }
}

fn query_hardlink_rows_by_name(
    native_data_dir: &Path,
    keys_file: &Path,
    kind: &str,
    file_name: &str,
    file_size: Option<u64>,
) -> Result<Vec<HardlinkRow>> {
    let table = match kind {
        "image" => "image_hardlink_info_v4",
        "video" => "video_hardlink_info_v4",
        "file" => "file_hardlink_info_v4",
        _ => bail!("unsupported media kind: {kind}"),
    };
    let keys = load_all_keys_json(keys_file)?;
    let hardlink_key = normalize_db_key("hardlink/hardlink.db");
    let Some(key_hex) = keys.get(&hardlink_key) else {
        return Ok(Vec::new());
    };
    let db_path = native_data_dir
        .join("db_storage")
        .join("hardlink")
        .join("hardlink.db");
    if !db_path.is_file() {
        return Ok(Vec::new());
    }
    let db = open_wcdb_readonly(&db_path, key_hex)?;
    let mut sql = format!(
        "SELECT f.md5, f.type AS hardlink_type, f.file_name, f.file_size, f.modify_time, \
                f.extra_buffer, IFNULL(d1.username, '') AS dir1, IFNULL(d2.username, '') AS dir2 \
         FROM {table} f \
         LEFT JOIN dir2id d1 ON d1.rowid = f.dir1 \
         LEFT JOIN dir2id d2 ON d2.rowid = f.dir2 \
         WHERE f.file_name = ?1"
    );
    let mut values: Vec<rusqlite::types::Value> = vec![file_name.to_owned().into()];
    if let Some(sz) = file_size.filter(|&s| s > 0) {
        sql.push_str(" AND f.file_size = ?2");
        values.push((sz as i64).into());
    }
    sql.push_str(" ORDER BY f.modify_time DESC LIMIT 8");
    let mut stmt = db.prepare(&sql)?;
    let rows = stmt.query_map(rusqlite::params_from_iter(values.iter()), |r| {
        let extra = match r.get::<_, rusqlite::types::Value>(5)? {
            rusqlite::types::Value::Blob(b) => b,
            rusqlite::types::Value::Text(s) => s.into_bytes(),
            _ => Vec::new(),
        };
        Ok(HardlinkRow {
            _md5: r.get::<_, String>(0).unwrap_or_default(),
            hardlink_type: r.get::<_, i64>(1).unwrap_or(0),
            file_name: r.get::<_, String>(2).unwrap_or_default(),
            file_size: r.get::<_, i64>(3).unwrap_or(0),
            modify_time: r.get::<_, i64>(4).unwrap_or(0),
            extra_buffer: extra,
            dir1: r.get::<_, String>(6).unwrap_or_default(),
            dir2: r.get::<_, String>(7).unwrap_or_default(),
        })
    })?;
    Ok(rows.flatten().collect())
}

fn read_first_valid_row(
    native_data_dir: &Path,
    kind: &str,
    rows: &[HardlinkRow],
    explicit_img_key: Option<&str>,
    explicit_xor_key: Option<u8>,
) -> Option<LoadedNativeMedia> {
    for row in rows {
        let Some(rel) = reconstruct_media_rel_path(kind, row) else {
            continue;
        };
        let full_path = native_data_dir.join(&rel);
        let Ok(meta) = fs::metadata(&full_path) else {
            continue;
        };
        if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_MEDIA_BYTES {
            continue;
        }
        let Ok(raw_bytes) = fs::read(&full_path) else {
            continue;
        };
        if kind == "image" {
            if let Ok((mime, decoded)) = decode_wechat_image_with_key(
                &raw_bytes,
                native_data_dir,
                explicit_img_key,
                explicit_xor_key,
            ) {
                return Some(LoadedNativeMedia {
                    mime: mime.to_owned(),
                    bytes: decoded,
                    file_name: Some(row.file_name.clone()),
                });
            }
        } else {
            let mime = sniff_file_mime(&row.file_name, kind).to_owned();
            return Some(LoadedNativeMedia {
                mime,
                bytes: raw_bytes,
                file_name: Some(row.file_name.clone()),
            });
        }
    }
    None
}

/// Locate and load a local native WeChat 4.x media file (`image`, `video`, or `file`)
/// by its MD5 (with optional `thumb_md5` and `file_name`+`file_size` fallback) from `hardlink/hardlink.db`.
pub fn load_native_media(
    native_data_dir: &Path,
    keys_file: &Path,
    kind: &str,
    md5: Option<&str>,
    thumb_md5: Option<&str>,
    file_name: Option<&str>,
    file_size: Option<u64>,
) -> Result<Option<LoadedNativeMedia>> {
    load_native_media_with_img_key(
        native_data_dir,
        keys_file,
        kind,
        md5,
        thumb_md5,
        file_name,
        file_size,
        None,
        None,
    )
}

/// Locate and load native media, using a supplied image key for V4 Format 2 files.
#[allow(clippy::too_many_arguments)]
pub fn load_native_media_with_img_key(
    native_data_dir: &Path,
    keys_file: &Path,
    kind: &str,
    md5: Option<&str>,
    thumb_md5: Option<&str>,
    file_name: Option<&str>,
    file_size: Option<u64>,
    explicit_img_key: Option<&str>,
    explicit_xor_key: Option<u8>,
) -> Result<Option<LoadedNativeMedia>> {
    let mut candidates = Vec::new();
    for raw in [md5, thumb_md5].into_iter().flatten() {
        let norm = raw.trim().to_ascii_lowercase();
        if is_valid_md5(&norm) && !candidates.contains(&norm) {
            candidates.push(norm);
        }
    }

    for candidate_md5 in candidates {
        let rows = query_hardlink_rows(native_data_dir, keys_file, kind, &candidate_md5)
            .with_context(|| format!("failed to query hardlink.db for {kind} {candidate_md5}"))?;
        if let Some(loaded) = read_first_valid_row(
            native_data_dir,
            kind,
            &rows,
            explicit_img_key,
            explicit_xor_key,
        ) {
            return Ok(Some(loaded));
        }
    }

    if let Some(name) = file_name.map(str::trim).filter(|s| !s.is_empty()) {
        let rows = query_hardlink_rows_by_name(native_data_dir, keys_file, kind, name, file_size)?;
        if let Some(loaded) = read_first_valid_row(
            native_data_dir,
            kind,
            &rows,
            explicit_img_key,
            explicit_xor_key,
        ) {
            return Ok(Some(loaded));
        }
        if file_size.is_some() {
            let rows = query_hardlink_rows_by_name(native_data_dir, keys_file, kind, name, None)?;
            if let Some(loaded) = read_first_valid_row(
                native_data_dir,
                kind,
                &rows,
                explicit_img_key,
                explicit_xor_key,
            ) {
                return Ok(Some(loaded));
            }
        }
    }

    Ok(None)
}

/// Locate and load a local native WeChat 4.x voice message (`VoiceInfo.voice_data`)
/// by `server_id` across `db_storage/message/media_*.db` shards.
pub fn load_native_voice(
    native_data_dir: &Path,
    keys_file: &Path,
    server_id: &str,
) -> Result<Option<Vec<u8>>> {
    use rusqlite::OptionalExtension;
    let server_id = server_id.trim();
    if server_id.is_empty() || !server_id.bytes().all(|b| b.is_ascii_digit()) {
        return Ok(None);
    }
    let keys = load_all_keys_json(keys_file)?;
    let msg_dir = native_data_dir.join("db_storage").join("message");
    let Ok(entries) = fs::read_dir(&msg_dir) else {
        return Ok(None);
    };
    let mut shards = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let lower = name.to_ascii_lowercase();
        if let Some(rest) = lower.strip_prefix("media_").and_then(|s| s.strip_suffix(".db")) {
            if !rest.is_empty() && rest.bytes().all(|b| b.is_ascii_digit()) {
                shards.push((normalize_db_key(&format!("message/{name}")), path));
            }
        }
    }
    shards.sort_by(|a, b| a.0.cmp(&b.0));
    for (rel, db_path) in shards {
        let Some(key_hex) = keys.get(&rel) else {
            continue;
        };
        let Ok(db) = open_wcdb_readonly(&db_path, key_hex) else {
            continue;
        };
        let data: Option<Vec<u8>> = db
            .query_row(
                "SELECT voice_data FROM VoiceInfo WHERE CAST(svr_id AS TEXT) = ?1 LIMIT 1",
                [server_id],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten();
        if let Some(bytes) = data.filter(|b| !b.is_empty()) {
            return Ok(Some(bytes));
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reconstructs_forward_record_image_path_from_protobuf_extra() {
        // Protobuf field 1 (tag 0x0a), len 16, ASCII "0123456789abcdef"
        let mut extra = vec![0x0a, 16];
        extra.extend_from_slice(b"0123456789abcdef");
        let row = HardlinkRow {
            _md5: "a".repeat(32),
            hardlink_type: 4,
            file_name: "0".to_owned(),
            file_size: 1234,
            modify_time: 100,
            extra_buffer: extra,
            dir1: "b".repeat(32),
            dir2: "2026-11".to_owned(),
        };
        let rel = reconstruct_media_rel_path("image", &row).unwrap();
        assert_eq!(
            rel,
            PathBuf::from("msg/attach")
                .join("b".repeat(32))
                .join("2026-11/Rec/0123456789abcdef/Img/0")
        );
    }

    #[test]
    fn decrypts_v4_format1_dat_jpeg_roundtrip() {
        let jpeg = synthetic_jpeg();
        let dat = synthetic_v4_dat(&V4_FORMAT1_HEADER, V4_FORMAT1_AES_KEY, &jpeg, 0x5a);
        let tmp = tempfile::tempdir().unwrap();
        let (mime, decoded) = decode_wechat_image(&dat, tmp.path()).unwrap();
        assert_eq!(mime, "image/jpeg");
        assert_eq!(decoded, jpeg);
    }

    fn synthetic_jpeg() -> Vec<u8> {
        let mut jpeg = vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10];
        jpeg.extend_from_slice(&[0x42; 30]);
        jpeg.extend_from_slice(&[0xFF, 0xD9]);
        jpeg
    }

    fn synthetic_v4_dat(header: &[u8; 6], key: &[u8; 16], plain: &[u8], xor: u8) -> Vec<u8> {
        let aes_plain = &plain[..16];
        let encrypted =
            openssl::symm::encrypt(Cipher::aes_128_ecb(), key, None, aes_plain).unwrap();
        let middle = &plain[16..plain.len() - 4];
        let xor_tail: Vec<u8> = plain[plain.len() - 4..].iter().map(|&b| b ^ xor).collect();
        let mut dat = Vec::new();
        dat.extend_from_slice(header);
        dat.extend_from_slice(&(aes_plain.len() as u32).to_le_bytes());
        dat.extend_from_slice(&(xor_tail.len() as u32).to_le_bytes());
        dat.push(0);
        dat.extend_from_slice(&encrypted);
        dat.extend_from_slice(middle);
        dat.extend_from_slice(&xor_tail);
        dat
    }

    #[test]
    fn saved_image_key_checks_and_decodes_a_v4_format2_sample() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("native");
        fs::create_dir(&dir).unwrap();
        let key = "synthetic-key-01";
        let xor = 0x5a;
        let jpeg = synthetic_jpeg();
        let dat = synthetic_v4_dat(
            &V4_FORMAT2_HEADER,
            key.as_bytes().try_into().unwrap(),
            &jpeg,
            xor,
        );
        fs::write(dir.join("sample_t.dat"), &dat).unwrap();
        crate::image_key::save_image_key(tmp.path(), "test", &dir, key, Some(xor), "local")
            .unwrap();
        let record = crate::image_key::load_saved_image_key(tmp.path(), "test").unwrap();
        let sample = crate::image_key::find_v4_image_template(&dir).unwrap();
        assert!(image_template_verifies(
            &sample,
            &record.img_key,
            record.xor_key
        ));
        assert!(image_template_verifies(&sample, &record.img_key, None));
        assert!(!image_template_verifies(
            &sample,
            &record.img_key,
            Some(0x33)
        ));
        assert!(!image_template_verifies(
            &sample,
            "wrong-sample-key",
            Some(xor)
        ));
        let (mime, decoded) =
            decode_wechat_image_with_key(&dat, &dir, Some(&record.img_key), record.xor_key)
                .unwrap();
        assert_eq!(mime, "image/jpeg");
        assert_eq!(decoded, jpeg);
    }

    #[test]
    fn supplied_xor_key_decodes_an_image_without_jpeg_tail() {
        let tmp = tempfile::tempdir().unwrap();
        let key = b"synthetic-key-01";
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        png.extend_from_slice(&[0x42; 24]);
        let dat = synthetic_v4_dat(&V4_FORMAT2_HEADER, key, &png, 0x5a);
        let result = decode_wechat_image_with_key(
            &dat,
            tmp.path(),
            Some(std::str::from_utf8(key).unwrap()),
            Some(0x5a),
        )
        .unwrap();
        assert_eq!(result, ("image/png", png));
    }
}
