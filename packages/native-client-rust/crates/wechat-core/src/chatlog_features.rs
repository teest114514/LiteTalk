//! Recall content retention capture and group mention indexing in `wechat-core`.
use crate::{message_id, Core};
use anyhow::Result;
use serde_json::{json, Value};
use wechat_store::{MentionPage, MentionQuery, RecalledSnapshot};

impl Core {
    /// Capture the original message content right before recall projection clears
    /// the official profile row. Errors are non-fatal for the recall flow.
    pub(crate) fn capture_recalled_snapshot(
        &self,
        account: &str,
        thread_id: &str,
        server_id: &str,
    ) -> Result<bool> {
        let reader = self.profile_reader(account)?;
        let own = self.profile_username(account)?;
        let messages = reader.messages_by_server_id(thread_id, server_id, own.as_deref())?;
        let Some(msg) = messages.into_iter().next() else {
            return Ok(false);
        };
        if crate::recalls::official_recall(&msg).is_some() {
            return Ok(false);
        }
        let msg_id = message_id(&msg.id).ok();
        let created_at = Some(msg.create_time);
        let normalized = crate::profile::normalized_message(
            account,
            msg,
            own.as_deref(),
            reader.generation(),
        )?;
        let original_body = normalized["body"].as_str().map(str::to_owned);
        if original_body.as_deref() == Some(crate::recalls::RECALLED_BODY) {
            return Ok(false);
        }
        let snapshot = RecalledSnapshot {
            thread_id: thread_id.to_owned(),
            server_id: server_id.to_owned(),
            message_id: msg_id,
            sender_id: normalized["senderId"].as_str().map(str::to_owned),
            message_type: normalized["type"].as_i64().unwrap_or(0) as i32,
            app_message_type: normalized["appMessageType"].as_i64().map(|v| v as i32),
            original_body,
            original_quote: (!normalized["quote"].is_null()).then(|| normalized["quote"].clone()),
            original_link: (!normalized["link"].is_null()).then(|| normalized["link"].clone()),
            media_summary: normalized
                .get("media")
                .filter(|v| v.as_array().is_some_and(|a| !a.is_empty()))
                .cloned(),
            created_at,
            captured_at: chrono::Utc::now().to_rfc3339(),
        };
        let inserted = self.store.save_recalled_snapshot(account, &snapshot)?;
        if inserted {
            let _ = self.store.append_event(
                account,
                "recall.snapshot_captured",
                &json!({
                    "threadId": thread_id,
                    "serverId": server_id,
                    "messageId": snapshot.message_id,
                }),
            );
        }
        Ok(inserted)
    }

    /// Inspect a normalized message and index it into `mention_records` when it
    /// is an incoming group message mentioning this account or `@all`.
    pub fn index_normalized_mention(
        &self,
        account: &str,
        normalized: &Value,
        source: &str,
    ) -> Result<bool> {
        let Some(thread_id) = normalized["threadId"].as_str() else {
            return Ok(false);
        };
        if !thread_id.ends_with("@chatroom") {
            return Ok(false);
        }
        if normalized["direction"].as_str() == Some("outgoing") {
            return Ok(false);
        }
        let msg_type = normalized["type"].as_i64().unwrap_or(0);
        if msg_type <= 0 || msg_type >= 10000 {
            return Ok(false);
        }
        let mentions = &normalized["mentions"];
        if mentions["state"].as_str() != Some("known") {
            return Ok(false);
        }
        let is_direct = mentions["self"].as_bool() == Some(true);
        let is_all = mentions["all"].as_bool() == Some(true);
        let mention_kind = if is_direct {
            "direct"
        } else if is_all {
            "all"
        } else {
            return Ok(false);
        };
        let Some(server_id) = normalized["serverId"].as_str().filter(|s| !s.is_empty()) else {
            return Ok(false);
        };
        let message_id = normalized["id"].as_str();
        let sender_id = normalized["senderId"].as_str();
        let summary = normalized["body"].as_str().unwrap_or("");
        let created_at = normalized["createdAt"]
            .as_str()
            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
            .map(|dt| dt.timestamp())
            .unwrap_or_else(wechat_store::unix_seconds);

        self.store.upsert_mention_record(
            account,
            thread_id,
            server_id,
            message_id,
            sender_id,
            mention_kind,
            summary,
            created_at,
            source,
        )
    }

    /// Backfill group mention records by scanning saved group threads in the local profile.
    pub fn backfill_mentions_from_profile(&self, account: &str, max_per_group: usize) -> Result<usize> {
        let reader = self.profile_reader(account)?;
        let own = self.profile_username(account)?;
        let groups = reader.groups(&wechat_profile::ListQuery {
            limit: Some(200),
            ..Default::default()
        })?;
        let mut indexed = 0usize;
        for group in groups.items {
            let page = reader.messages(&wechat_profile::MessageQuery {
                chat: Some(group.username.clone()),
                own_username: own.clone(),
                limit: Some(max_per_group.clamp(1, 200)),
                ..Default::default()
            })?;
            for msg in page.items {
                if let Ok(normalized) = crate::profile::normalized_message(
                    account,
                    msg,
                    own.as_deref(),
                    reader.generation(),
                ) {
                    if self.index_normalized_mention(account, &normalized, "agent")? {
                        indexed += 1;
                    }
                }
            }
        }
        Ok(indexed)
    }

    pub fn list_mentions(&self, account: &str, query: &MentionQuery) -> Result<MentionPage> {
        self.store.list_mention_records(account, query)
    }

    pub fn list_recalled_snapshots(
        &self,
        account: &str,
        thread_id: Option<&str>,
        limit: usize,
    ) -> Result<Vec<RecalledSnapshot>> {
        self.store.list_recalled_snapshots(account, thread_id, limit)
    }

    pub fn recalled_snapshot(
        &self,
        account: &str,
        thread_id: &str,
        server_id: &str,
    ) -> Result<Option<RecalledSnapshot>> {
        self.store.recalled_snapshot(account, thread_id, server_id)
    }

    /// Read raw message metadata & XML content from the account's own profile DB
    /// (used for sticker fallback when official media transfer fails or isn't cached).
    pub fn raw_message_content(
        &self,
        account: &str,
        message_id: &str,
    ) -> Result<Option<(i32, Option<String>, Option<String>, Option<String>)>> {
        let reader = self.profile_reader(account)?;
        let own = self.profile_username(account)?;
        let source = crate::source_message_id(message_id)?;
        let msg = reader.message(&source, own.as_deref())?;
        Ok(Some((
            msg.message_type as i32,
            msg.peer,
            msg.server_message_id,
            msg.content.text,
        )))
    }

    /// Download an uncached native WCDB historical media item (image, video, file, voice,
    /// or merged-forward attachment) via the active `wechat-protocol` CDN / TP / Voice RPC
    /// session, caching successful downloads under `accounts/<account>/agent/wcdb_media_cache/`.
    pub fn download_wcdb_remote_media(
        &self,
        account: &str,
        req: &WcdbRemoteMediaRequest,
    ) -> Result<WcdbRemoteMediaResult> {
        use std::fs;
        use wechat_protocol::media::{
            LargeCdnRoute, MediaDescriptor, MediaQuality, TpMediaDescriptor, VoiceCdnDescriptor,
        };

        let cache_dir = self
            .store
            .root
            .join("accounts")
            .join(account)
            .join("agent")
            .join("wcdb_media_cache");
        let safe_key: String = req
            .cache_key
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
            .take(96)
            .collect();
        let cache_path = (!safe_key.is_empty()).then(|| cache_dir.join(format!("{safe_key}.bin")));

        if let Some(ref path) = cache_path {
            if let Ok(bytes) = fs::read(path) {
                if !bytes.is_empty() {
                    let mime = sniff_wcdb_media_mime(&req.kind, req.file_name.as_deref(), &bytes);
                    return Ok(WcdbRemoteMediaResult { mime, bytes });
                }
            }
        }

        let decode_hex_16 = |raw: Option<&str>| -> Option<Vec<u8>> {
            let s = raw?.trim();
            if s.len() != 32 || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
                return None;
            }
            (0..32)
                .step_by(2)
                .map(|i| u8::from_str_radix(&s[i..i + 2], 16).ok())
                .collect()
        };

        let mut last_err: Option<anyhow::Error> = None;
        let mut downloaded: Option<Vec<u8>> = None;

        // 1. Voice: CDN (filetype=15) -> CGI downloadvoice (cgi=128) fallback.
        if req.kind == "voice" {
            if let (Some(file_id), Some(aes_key)) = (
                req.cdn_url.as_deref().filter(|s| !s.is_empty()),
                decode_hex_16(req.aes_key_hex.as_deref()),
            ) {
                let descriptor = VoiceCdnDescriptor {
                    file_id: file_id.to_owned(),
                    aes_key,
                    expected_bytes: req.expected_bytes,
                };
                match (|| -> Result<Vec<u8>> {
                    let mut state = self.account_state(account)?;
                    let cdn = self
                        .account_upstream(account)?
                        .media_transport_route(&mut state, None)?;
                    self.save_state(account, &state)?;
                    cdn.download_voice_cdn(&descriptor, &|_, _| Ok(()))
                })() {
                    Ok(bytes) if !bytes.is_empty() => downloaded = Some(bytes),
                    Ok(_) => {}
                    Err(e) => last_err = Some(e),
                }
            }

            if downloaded.is_none() {
                if let (Some(srv_id), Some(length)) = (
                    req.server_id.as_deref().and_then(|s| s.parse::<u64>().ok()),
                    req.expected_bytes
                        .and_then(|n| u32::try_from(n).ok())
                        .filter(|&n| n > 0 && n <= 16 * 1024 * 1024),
                ) {
                    match (|| -> Result<Vec<u8>> {
                        let mut state = self.account_state(account)?;
                        let mut renewed = false;
                        let mut buf = Vec::new();
                        let mut empty_streak = 0u8;
                        for _ in 0..256 {
                            if buf.len() >= length as usize {
                                break;
                            }
                            let res = self.account_upstream(account)?.download_voice(
                                &mut state,
                                srv_id,
                                length,
                                buf.len() as u32,
                            );
                            self.save_state(account, &state)?;
                            match res {
                                Ok(chunk) => {
                                    if chunk.bytes.is_empty() {
                                        empty_streak += 1;
                                        if empty_streak >= 3 {
                                            break;
                                        }
                                        continue;
                                    }
                                    empty_streak = 0;
                                    buf.extend_from_slice(&chunk.bytes);
                                    if buf.len() > 16 * 1024 * 1024 {
                                        anyhow::bail!("unsupported_voice_size");
                                    }
                                }
                                Err(err) if !renewed && crate::media::is_media_auth_rejected(&err) => {
                                    state = self
                                        .account_upstream(account)?
                                        .renew_session(&state, "agent-wechat media")?;
                                    self.save_state(account, &state)?;
                                    renewed = true;
                                }
                                Err(err) => return Err(err),
                            }
                        }
                        anyhow::ensure!(!buf.is_empty(), "media_expired");
                        Ok(buf)
                    })() {
                        Ok(bytes) => downloaded = Some(bytes),
                        Err(e) => last_err = Some(e),
                    }
                }
            }
        } else {
            let quality_from_ft = |ft: Option<u32>, expected: Option<u64>| match ft {
                Some(1) => MediaQuality::Original,
                Some(2) => MediaQuality::Standard,
                Some(3) => MediaQuality::Thumbnail,
                Some(4) => MediaQuality::Video,
                Some(7) => MediaQuality::LargeFile,
                Some(5) => MediaQuality::File,
                _ => match req.kind.as_str() {
                    "image" => MediaQuality::Standard,
                    "video" => MediaQuality::Video,
                    _ => {
                        if expected.unwrap_or(0) > 25 * 1024 * 1024 {
                            MediaQuality::LargeFile
                        } else {
                            MediaQuality::File
                        }
                    }
                },
            };
            let quality = quality_from_ft(req.file_type, req.expected_bytes);

            // 2. Enterprise WeChat (WeCom) TpHttp path if present.
            if let (Some(tp_url), Some(tp_auth), Some(aes_key)) = (
                req.tp_url.as_deref().filter(|s| !s.is_empty()),
                req.tp_auth_key.as_deref().filter(|s| !s.is_empty()),
                decode_hex_16(req.aes_key_hex.as_deref()),
            ) {
                let descriptor = TpMediaDescriptor {
                    url: tp_url.to_owned(),
                    auth_key: tp_auth.to_owned(),
                    aes_key,
                    quality,
                    expected_bytes: if req.kind == "image" {
                        None
                    } else {
                        req.expected_bytes
                    },
                    expected_md5: None,
                    strict_size: false,
                    expires_at: None,
                };
                match wechat_protocol::media::fetch_tp_media(&descriptor, &|_, _| Ok(())) {
                    Ok(media) if !media.bytes.is_empty() => downloaded = Some(media.bytes),
                    Ok(_) => {}
                    Err(e) => last_err = Some(e),
                }
            }

            // 3. Standard WeChat CDN path: try all ordered candidates (e.g. mid -> big/hd -> thumb),
            // falling back to legacy (cdn_url, cdn_fallback_url) if `candidates` is empty.
            if downloaded.is_none() {
                let mut attempts: Vec<(String, Vec<u8>, MediaQuality, Option<u64>)> = Vec::new();
                if !req.candidates.is_empty() {
                    for cand in &req.candidates {
                        if !cand.file_id.is_empty() {
                            if let Some(key) = decode_hex_16(Some(&cand.aes_key_hex)) {
                                let q = quality_from_ft(Some(cand.file_type), cand.expected_bytes);
                                attempts.push((cand.file_id.clone(), key, q, cand.expected_bytes));
                            }
                        }
                    }
                } else {
                    if let (Some(url), Some(key)) = (
                        req.cdn_url.as_deref().filter(|s| !s.is_empty()),
                        decode_hex_16(req.aes_key_hex.as_deref()),
                    ) {
                        attempts.push((url.to_owned(), key, quality, req.expected_bytes));
                    }
                    if let (Some(url), Some(key)) = (
                        req.cdn_fallback_url.as_deref().filter(|s| !s.is_empty()),
                        decode_hex_16(
                            req.fallback_aes_key_hex
                                .as_deref()
                                .or(req.aes_key_hex.as_deref()),
                        ),
                    ) {
                        let fb_quality = if req.kind == "image" {
                            MediaQuality::Thumbnail
                        } else {
                            quality
                        };
                        attempts.push((url.to_owned(), key, fb_quality, None));
                    }
                }

                let mut renewed = false;
                for (file_id, aes_key, q, cand_expected) in attempts {
                    let effective_expected = if req.kind == "image" {
                        // Images use strict_size=false and WeChat CDN may transcode/substitute
                        // formats; omit expected_bytes so an oversize hdlength never trips the
                        // 25 MiB pre-flight bound on a mid/thumb download.
                        None
                    } else {
                        cand_expected.or(req.expected_bytes)
                    };
                    let route = if q == MediaQuality::LargeFile {
                        Some(LargeCdnRoute::Download)
                    } else if q == MediaQuality::Video
                        && effective_expected.is_some_and(|n| n > 25 * 1024 * 1024)
                    {
                        Some(LargeCdnRoute::VideoDownload)
                    } else {
                        None
                    };
                    let descriptor = MediaDescriptor {
                        file_id,
                        aes_key,
                        quality: q,
                        expected_bytes: effective_expected,
                        expected_md5: None,
                        strict_size: false,
                        expires_at: None,
                    };
                    let attempt_result = loop {
                        let res = (|| -> Result<Vec<u8>> {
                            let mut state = self.account_state(account)?;
                            let cdn = self
                                .account_upstream(account)?
                                .media_transport_route(&mut state, route)?;
                            self.save_state(account, &state)?;
                            let media = cdn.download(&descriptor, &|_, _| Ok(()))?;
                            Ok(media.bytes)
                        })();
                        match res {
                            Err(err) if !renewed && crate::media::is_media_auth_rejected(&err) => {
                                if let Ok(state) = self.account_state(account) {
                                    if let Ok(fresh) = self
                                        .account_upstream(account)?
                                        .renew_session(&state, "agent-wechat media")
                                    {
                                        let _ = self.save_state(account, &fresh);
                                        renewed = true;
                                        continue;
                                    }
                                }
                                break Err(err);
                            }
                            other => break other,
                        }
                    };
                    match attempt_result {
                        Ok(bytes) if !bytes.is_empty() => {
                            downloaded = Some(bytes);
                            break;
                        }
                        Ok(_) => {}
                        Err(e) => last_err = Some(e),
                    }
                }
            }
        }

        let Some(mut bytes) = downloaded else {
            if let Some(err) = last_err {
                let code = crate::media::classify_error(&err);
                if code == "auth_required" {
                    anyhow::bail!("auth_required");
                }
                let text = err.to_string();
                if matches!(code.as_str(), "media_expired" | "media_service_rejected")
                    || text.contains("HTTP status 404")
                    || text.contains("HTTP status 403")
                    || text.contains("HTTP status 410")
                    || text.contains("CDN download returned")
                    || text.contains("retcode")
                {
                    anyhow::bail!("media_expired");
                }
                return Err(err);
            }
            anyhow::bail!("media_not_found");
        };

        // Post-process WXGF images & SILK voice for direct browser playback.
        if req.kind == "image" && bytes.starts_with(b"wxgf") {
            if let Ok(decoded) = wechat_media::wxgf_preview(&bytes) {
                bytes = decoded.bytes;
            }
        } else if req.kind == "voice" {
            let normalized = crate::media::voice::normalize_encoded_voice(bytes, req.voice_format);
            if wechat_protocol::silk::is_silk(&normalized) {
                let pcm = wechat_protocol::silk::decode(&normalized)?;
                bytes = wechat_protocol::silk::wav(&pcm)?;
            } else {
                bytes = normalized;
            }
        }

        if let Some(ref path) = cache_path {
            if wechat_platform::private_dir(&cache_dir).is_ok() {
                let _ = fs::write(path, &bytes);
            }
        }

        let mime = sniff_wcdb_media_mime(&req.kind, req.file_name.as_deref(), &bytes);
        Ok(WcdbRemoteMediaResult { mime, bytes })
    }
}

#[derive(Debug, Clone)]
pub struct WcdbRemoteCdnCandidate {
    pub file_id: String,
    pub aes_key_hex: String,
    pub file_type: u32,
    pub expected_bytes: Option<u64>,
}

#[derive(Debug, Clone)]
pub struct WcdbRemoteMediaRequest {
    pub kind: String,
    pub cache_key: String,
    pub server_id: Option<String>,
    pub file_name: Option<String>,
    pub cdn_url: Option<String>,
    pub cdn_fallback_url: Option<String>,
    pub aes_key_hex: Option<String>,
    pub fallback_aes_key_hex: Option<String>,
    pub tp_url: Option<String>,
    pub tp_auth_key: Option<String>,
    pub file_type: Option<u32>,
    pub expected_bytes: Option<u64>,
    pub voice_format: Option<u32>,
    pub candidates: Vec<WcdbRemoteCdnCandidate>,
}

#[derive(Debug, Clone)]
pub struct WcdbRemoteMediaResult {
    pub mime: String,
    pub bytes: Vec<u8>,
}

#[derive(Debug, Clone, Default)]
pub struct StickerFetchRequest {
    pub md5: Option<String>,
    pub plain_urls: Vec<String>,
    pub encrypt_url: Option<String>,
    pub aes_key_hex: Option<String>,
    pub tp_url: Option<String>,
    pub tp_auth_key: Option<String>,
}

fn sniff_renderable_sticker_mime(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        Some("image/gif")
    } else if bytes.starts_with(&[0x89, b'P', b'N', b'G']) {
        Some("image/png")
    } else if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        Some("image/jpeg")
    } else if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        Some("image/webp")
    } else {
        None
    }
}

fn decode_hex_16_key(raw: &str) -> Option<Vec<u8>> {
    let s = raw.trim();
    if s.len() != 32 || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    (0..32)
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).ok())
        .collect()
}

/// Convert raw sticker bytes (GIF/PNG/JPEG/WEBP, WXGF, or AES-128-CBC/ECB encrypted)
/// into a browser-renderable `(mime, bytes)` pair.
pub fn decode_sticker_bytes(raw: &[u8], aes_key_hex: Option<&str>) -> Option<(&'static str, Vec<u8>)> {
    if raw.is_empty() {
        return None;
    }
    if let Some(mime) = sniff_renderable_sticker_mime(raw) {
        return Some((mime, raw.to_vec()));
    }
    if raw.starts_with(b"wxgf") {
        if let Ok(decoded) = wechat_media::wxgf_preview(raw) {
            if let Some(mime) = sniff_renderable_sticker_mime(&decoded.bytes) {
                return Some((mime, decoded.bytes));
            }
        }
        return None;
    }
    // Try AES-128-CBC (WeChat `encrypturl` standard: IV == key, PKCS7) and AES-128-ECB fallback.
    if let Some(key) = aes_key_hex.and_then(decode_hex_16_key) {
        use openssl::symm::{decrypt, Cipher};
        for decrypted in [
            decrypt(Cipher::aes_128_cbc(), &key, Some(&key), raw).ok(),
            decrypt(Cipher::aes_128_ecb(), &key, None, raw).ok(),
        ]
        .into_iter()
        .flatten()
        {
            if let Some(mime) = sniff_renderable_sticker_mime(&decrypted) {
                return Some((mime, decrypted));
            }
            if decrypted.starts_with(b"wxgf") {
                if let Ok(decoded) = wechat_media::wxgf_preview(&decrypted) {
                    if let Some(mime) = sniff_renderable_sticker_mime(&decoded.bytes) {
                        return Some((mime, decoded.bytes));
                    }
                }
            }
        }
    }
    None
}

fn curl_download_sticker(url: &str) -> Option<Vec<u8>> {
    let trimmed = url.trim();
    if trimmed.is_empty() {
        return None;
    }
    let out = std::process::Command::new("/usr/bin/curl")
        .args([
            "-fsSL",
            "-A",
            "Mozilla/5.0",
            "--max-time",
            "15",
            "--max-filesize",
            "10485760",
            "--",
            trimmed,
        ])
        .output()
        .ok()?;
    if !out.status.success() || out.stdout.is_empty() {
        return None;
    }
    Some(out.stdout)
}

impl Core {
    /// Fetch and decode an animated sticker with full fallback support:
    /// 1. Local disk cache (`wcdb_media_cache/sticker_<md5>.bin`)
    /// 2. Plain HTTP URLs (`cdnurl`, `externurl`, `thumburl`) with WXGF & AES decryption support
    /// 3. Encrypted HTTP URL (`encrypturl` + `aeskey`) with AES-128-CBC/ECB + WXGF decoding
    /// 4. Enterprise WeChat `tpurl` + `tpauthkey` + `aeskey`
    pub fn fetch_and_decode_sticker(
        &self,
        account: &str,
        req: &StickerFetchRequest,
    ) -> Option<(&'static str, Vec<u8>)> {
        let cache_dir = self
            .store
            .root
            .join("accounts")
            .join(account)
            .join("agent")
            .join("wcdb_media_cache");
        let cache_path = req
            .md5
            .as_deref()
            .map(|m| m.trim().to_ascii_lowercase())
            .filter(|m| m.len() == 32 && m.bytes().all(|b| b.is_ascii_hexdigit()))
            .map(|m| cache_dir.join(format!("sticker_{m}.bin")));

        if let Some(ref path) = cache_path {
            if let Ok(bytes) = std::fs::read(path) {
                if let Some(mime) = sniff_renderable_sticker_mime(&bytes) {
                    return Some((mime, bytes));
                }
            }
        }

        let save_cache = |bytes: &[u8]| {
            if let Some(ref path) = cache_path {
                if wechat_platform::private_dir(&cache_dir).is_ok() {
                    let _ = std::fs::write(path, bytes);
                }
            }
        };

        // 1. Plain URLs (cdnurl, externurl, thumburl) - may return GIF/PNG/WEBP, WXGF, or AES ciphertext.
        for url in &req.plain_urls {
            if let Some(raw) = curl_download_sticker(url) {
                if let Some((mime, decoded)) =
                    decode_sticker_bytes(&raw, req.aes_key_hex.as_deref())
                {
                    save_cache(&decoded);
                    return Some((mime, decoded));
                }
            }
        }

        // 2. Encrypted URL (`encrypturl` + `aeskey`).
        if let Some(ref enc_url) = req.encrypt_url {
            if let Some(raw) = curl_download_sticker(enc_url) {
                if let Some((mime, decoded)) =
                    decode_sticker_bytes(&raw, req.aes_key_hex.as_deref())
                {
                    save_cache(&decoded);
                    return Some((mime, decoded));
                }
            }
        }

        // 3. Enterprise WeChat (`tpurl` + `tpauthkey` + `aeskey`).
        if let (Some(tp_url), Some(tp_auth), Some(aes_key)) = (
            req.tp_url.as_deref().filter(|s| !s.is_empty()),
            req.tp_auth_key.as_deref().filter(|s| !s.is_empty()),
            req.aes_key_hex.as_deref().and_then(decode_hex_16_key),
        ) {
            let desc = wechat_protocol::media::TpMediaDescriptor {
                url: tp_url.to_owned(),
                auth_key: tp_auth.to_owned(),
                aes_key,
                quality: wechat_protocol::media::MediaQuality::Thumbnail,
                expected_bytes: None,
                expected_md5: None,
                strict_size: false,
                expires_at: None,
            };
            if let Ok(media) = wechat_protocol::media::fetch_tp_media(&desc, &|_, _| Ok(())) {
                if let Some((mime, decoded)) = decode_sticker_bytes(&media.bytes, None) {
                    save_cache(&decoded);
                    return Some((mime, decoded));
                }
            }
        }

        None
    }
}

fn sniff_wcdb_media_mime(kind: &str, file_name: Option<&str>, bytes: &[u8]) -> String {
    if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        return "image/jpeg".to_owned();
    }
    if bytes.starts_with(&[0x89, b'P', b'N', b'G']) {
        return "image/png".to_owned();
    }
    if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        return "image/gif".to_owned();
    }
    if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        return "image/webp".to_owned();
    }
    if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WAVE" {
        return "audio/wav".to_owned();
    }
    if bytes.starts_with(b"ID3") || (bytes.len() >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0) {
        return "audio/mpeg".to_owned();
    }
    if bytes.starts_with(b"OggS") {
        return "audio/ogg".to_owned();
    }
    if kind == "video" || (bytes.len() >= 8 && &bytes[4..8] == b"ftyp") {
        return "video/mp4".to_owned();
    }
    if let Some(name) = file_name {
        let lower = name.to_ascii_lowercase();
        if lower.ends_with(".pdf") {
            return "application/pdf".to_owned();
        }
        if lower.ends_with(".txt") || lower.ends_with(".log") {
            return "text/plain; charset=utf-8".to_owned();
        }
    }
    "application/octet-stream".to_owned()
}

#[cfg(test)]
mod sticker_decode_tests {
    use super::*;

    #[test]
    fn decodes_raw_and_aes_cbc_encrypted_gif_stickers() {
        let gif = b"GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff!\xf9\x04\x01\x00\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00;";
        let (mime, out) = decode_sticker_bytes(gif, None).unwrap();
        assert_eq!(mime, "image/gif");
        assert_eq!(out, gif);

        let key_hex = "0123456789abcdef0123456789abcdef";
        let key = decode_hex_16_key(key_hex).unwrap();
        let encrypted =
            openssl::symm::encrypt(openssl::symm::Cipher::aes_128_cbc(), &key, Some(&key), gif)
                .unwrap();
        assert!(decode_sticker_bytes(&encrypted, None).is_none());
        let (mime2, out2) = decode_sticker_bytes(&encrypted, Some(key_hex)).unwrap();
        assert_eq!(mime2, "image/gif");
        assert_eq!(out2, gif);
    }
}
