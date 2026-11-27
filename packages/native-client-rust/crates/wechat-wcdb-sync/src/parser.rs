//! WeChat 4.x WCDB native message content parser (modeled after `chatlog_alpha-private`'s
//! `internal/model/message.go` & `internal/model/message_v4.go`).
//!
//! Converts raw XML / prefixed WCDB `message_content` payloads for all major WeChat
//! message types (text, image, voice, video, emoji/sticker, card, location, VoIP,
//! system/recall, and type-49 appmsg subtypes such as link, file, quote, merge-forward,
//! mini-program, finder/channel, transfer, and red envelope) into clean human-readable text.

#[derive(
    Debug, Clone, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize, ts_rs::TS, schemars::JsonSchema,
)]
#[serde(rename_all = "camelCase")]
pub struct StickerMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub cdn_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub extern_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub encrypt_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub aes_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub tp_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub tp_auth_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub thumb_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub md5: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub height: Option<u32>,
}

#[derive(
    Debug, Clone, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize, ts_rs::TS, schemars::JsonSchema,
)]
#[serde(rename_all = "camelCase")]
pub struct ForwardRecordItem {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub sender: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub time: Option<String>,
    pub data_type: String,
    pub content: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub md5: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub thumb_md5: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub data_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub file_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(type = "number", optional = nullable)]
    pub file_size: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub data_fmt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub link_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub remote: Option<NativeRemoteMedia>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub children: Vec<ForwardRecordItem>,
}

#[derive(
    Debug, Clone, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize, ts_rs::TS, schemars::JsonSchema,
)]
#[serde(rename_all = "camelCase")]
pub struct ForwardRecord {
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub desc: Option<String>,
    #[serde(default)]
    pub items: Vec<ForwardRecordItem>,
}

/// One candidate WeChat CDN download tuple `(file_id, aes_key, file_type)`.
#[derive(
    Debug, Clone, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize, ts_rs::TS, schemars::JsonSchema,
)]
#[serde(rename_all = "camelCase")]
pub struct NativeCdnCandidate {
    pub file_id: String,
    pub aes_key: String,
    pub file_type: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(type = "number", optional = nullable)]
    pub expected_bytes: Option<u64>,
}

/// Remote CDN / Enterprise WeChat / Voice RPC download metadata extracted from native WCDB XML.
/// Stored in `wcdb_sync.sqlite` so the backend can fall back to `wechat-protocol` download when
/// a historical media file is not cached locally on disk.
#[derive(
    Debug, Clone, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize, ts_rs::TS, schemars::JsonSchema,
)]
#[serde(rename_all = "camelCase")]
pub struct NativeRemoteMedia {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub cdn_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub cdn_fallback_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub aes_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub fallback_aes_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub tp_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub tp_auth_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub file_type: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(type = "number", optional = nullable)]
    pub expected_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub voice_format: Option<u32>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub candidates: Vec<NativeCdnCandidate>,
}

#[derive(
    Debug, Clone, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize, ts_rs::TS, schemars::JsonSchema,
)]
#[serde(rename_all = "camelCase")]
pub struct NativeMediaInfo {
    /// One of "image", "video", "voice", "file".
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub md5: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub file_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(type = "number", optional = nullable)]
    pub file_size: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(type = "number", optional = nullable)]
    pub duration_secs: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub remote: Option<NativeRemoteMedia>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedNativeMessage {
    pub body: String,
    pub sender_override: Option<String>,
    pub app_message_type: Option<i32>,
    pub is_recalled: bool,
    pub sticker: Option<StickerMeta>,
    pub forward_record: Option<ForwardRecord>,
    pub media: Option<NativeMediaInfo>,
}

/// Validate WeChat sticker CDN URL (only `.tc.qq.com` / `.qpic.cn` over http/https).
pub fn is_safe_sticker_url(raw: &str) -> bool {
    let s = raw.trim();
    if s.is_empty() || s.len() > 8192 || s.contains('#') || s.contains('@') {
        return false;
    }
    let rest = if let Some(r) = s.strip_prefix("https://") {
        r
    } else if let Some(r) = s.strip_prefix("http://") {
        r
    } else {
        return false;
    };
    let host_port = rest.split('/').next().unwrap_or("");
    let (host, port) = match host_port.split_once(':') {
        Some((h, p)) => (h, Some(p)),
        None => (host_port, None),
    };
    if let Some(p) = port {
        if p != "80" && p != "443" {
            return false;
        }
    }
    let lower = host.to_ascii_lowercase();
    lower.ends_with(".tc.qq.com")
        || lower.ends_with(".qpic.cn")
        || lower.ends_with(".wechat.com")
        || lower.ends_with(".weixin.qq.com")
        || lower.ends_with(".gtimg.cn")
        || lower.ends_with(".myqcloud.com")
}

/// Strip `<sender>:\n` prefix on group chat messages when present.
pub fn split_chatroom_sender_prefix<'a>(
    content: &'a str,
    known_sender: Option<&str>,
) -> (Option<String>, &'a str) {
    let Some((prefix, rest)) = content.split_once(":\n") else {
        return (None, content);
    };
    let trimmed = prefix.trim();
    if trimmed.is_empty() || trimmed.len() > 128 || trimmed.contains('<') || trimmed.contains(' ') {
        return (None, content);
    }
    if let Some(expected) = known_sender.map(str::trim).filter(|s| !s.is_empty()) {
        if trimmed == expected {
            return (Some(trimmed.to_owned()), rest);
        }
        return (None, content);
    }
    if trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-' || b == b'@')
    {
        return (Some(trimmed.to_owned()), rest);
    }
    (None, content)
}

/// Parse a raw native WCDB 4.x message payload into clean display text and metadata.
pub fn parse_native_message(
    base_type: i32,
    initial_sub_type: Option<i32>,
    raw_content: Option<&str>,
    known_sender: Option<&str>,
    is_chatroom: bool,
) -> ParsedNativeMessage {
    let raw = raw_content.unwrap_or("");
    let (sender_override, payload) = if is_chatroom {
        split_chatroom_sender_prefix(raw, known_sender)
    } else {
        (None, raw)
    };
    let trimmed = payload.trim();

    match base_type {
        // 1: Plain text
        1 => ParsedNativeMessage {
            body: payload.to_owned(),
            sender_override,
            app_message_type: initial_sub_type,
            is_recalled: false,
            sticker: None,
            forward_record: None,
            media: None,
        },
        // 3: Image
        3 => {
            let md5 = extract_attr(trimmed, "img", "md5")
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()));
            let mid_size = extract_attr(trimmed, "img", "length")
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|&n| n > 0);
            let hd_size = extract_attr(trimmed, "img", "hdlength")
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|&n| n > 0);
            let thumb_size = extract_attr(trimmed, "img", "cdnthumblength")
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|&n| n > 0);
            let file_size = hd_size.or(mid_size).or(thumb_size);
            let cdn_mid = non_empty_attr(trimmed, "img", "cdnmidimgurl");
            let cdn_big = non_empty_attr(trimmed, "img", "cdnbigimgurl");
            let cdn_hd = non_empty_attr(trimmed, "img", "cdnhdimgurl");
            let cdn_thumb = non_empty_attr(trimmed, "img", "cdnthumburl");
            let aes_key = normalize_hex_32(extract_attr(trimmed, "img", "aeskey"));
            let thumb_aes = normalize_hex_32(extract_attr(trimmed, "img", "cdnthumbaeskey"))
                .or_else(|| aes_key.clone());
            let tp_mid = non_empty_attr(trimmed, "img", "tpurl");
            let tp_hd = non_empty_attr(trimmed, "img", "tphdurl");
            let tp_thumb = non_empty_attr(trimmed, "img", "tpthumburl");
            let (tp_url, tp_aes) = if tp_mid.is_some() {
                (tp_mid, aes_key.clone())
            } else if tp_hd.is_some() {
                (tp_hd, aes_key.clone())
            } else if tp_thumb.is_some() {
                let t_key = normalize_hex_32(extract_attr(trimmed, "img", "tpthumbaeskey"))
                    .or_else(|| aes_key.clone());
                (tp_thumb, t_key)
            } else {
                (None, aes_key.clone())
            };
            let tp_auth_key = non_empty_attr(trimmed, "img", "tpauthkey");
            let mut candidates: Vec<NativeCdnCandidate> = Vec::new();
            let mut push_cand = |url: Option<String>, key: Option<String>, ft: u32, sz: Option<u64>| {
                if let (Some(file_id), Some(aes)) = (url, key) {
                    if !candidates.iter().any(|c| c.file_id == file_id && c.file_type == ft) {
                        candidates.push(NativeCdnCandidate {
                            file_id,
                            aes_key: aes,
                            file_type: ft,
                            expected_bytes: sz,
                        });
                    }
                }
            };
            push_cand(cdn_mid.clone(), aes_key.clone(), 2, mid_size);
            push_cand(cdn_big.clone(), aes_key.clone(), 1, hd_size);
            push_cand(cdn_hd.clone(), aes_key.clone(), 1, hd_size);
            push_cand(cdn_thumb.clone(), thumb_aes.clone(), 3, thumb_size);

            let primary = candidates.first().cloned();
            let fallback = candidates.get(1).cloned();
            let remote = if !candidates.is_empty() || tp_url.is_some() {
                Some(NativeRemoteMedia {
                    cdn_url: primary.as_ref().map(|c| c.file_id.clone()),
                    cdn_fallback_url: fallback.as_ref().map(|c| c.file_id.clone()),
                    aes_key: primary.as_ref().map(|c| c.aes_key.clone()).or(tp_aes),
                    fallback_aes_key: fallback.as_ref().map(|c| c.aes_key.clone()),
                    tp_url,
                    tp_auth_key,
                    file_type: primary.as_ref().map(|c| c.file_type).or(Some(2)),
                    expected_bytes: primary.as_ref().and_then(|c| c.expected_bytes).or(file_size),
                    voice_format: None,
                    candidates,
                })
            } else {
                None
            };
            ParsedNativeMessage {
                body: "[图片]".to_owned(),
                sender_override,
                app_message_type: initial_sub_type,
                is_recalled: false,
                sticker: None,
                forward_record: None,
                media: Some(NativeMediaInfo {
                    kind: "image".to_owned(),
                    md5,
                    file_name: None,
                    file_size,
                    duration_secs: None,
                    remote,
                }),
            }
        }
        // 34: Voice
        34 => {
            let duration_ms = extract_attr(trimmed, "voicemsg", "voicelength")
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|&ms| ms > 0);
            let duration_secs = duration_ms.map(|ms| ((ms + 500) / 1000).max(1));
            let byte_len = extract_attr(trimmed, "voicemsg", "length")
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|&n| n > 0);
            let voice_url = non_empty_attr(trimmed, "voicemsg", "voiceurl");
            let aes_key = normalize_hex_32(extract_attr(trimmed, "voicemsg", "aeskey"));
            let voice_format = extract_attr(trimmed, "voicemsg", "voiceformat")
                .and_then(|v| v.parse::<u32>().ok());
            let remote = if voice_url.is_some() || byte_len.is_some() {
                Some(NativeRemoteMedia {
                    cdn_url: voice_url,
                    cdn_fallback_url: None,
                    aes_key,
                    fallback_aes_key: None,
                    tp_url: None,
                    tp_auth_key: None,
                    file_type: Some(15),
                    expected_bytes: byte_len,
                    voice_format,
                    candidates: Vec::new(),
                })
            } else {
                None
            };
            let body = match duration_secs {
                Some(s) => format!("[语音 {s}\"]"),
                None => "[语音]".to_owned(),
            };
            ParsedNativeMessage {
                body,
                sender_override,
                app_message_type: initial_sub_type,
                is_recalled: false,
                sticker: None,
                forward_record: None,
                media: Some(NativeMediaInfo {
                    kind: "voice".to_owned(),
                    md5: None,
                    file_name: None,
                    file_size: byte_len,
                    duration_secs,
                    remote,
                }),
            }
        }
        // 42: Contact card
        42 => {
            let nickname = extract_attr(trimmed, "msg", "nickname").unwrap_or_default();
            let username = extract_attr(trimmed, "msg", "username").unwrap_or_default();
            let body = if !nickname.is_empty() {
                format!("[名片] {nickname}")
            } else if !username.is_empty() {
                format!("[名片] {username}")
            } else {
                "[名片]".to_owned()
            };
            ParsedNativeMessage {
                body,
                sender_override,
                app_message_type: initial_sub_type,
                is_recalled: false,
                sticker: None,
                forward_record: None,
                media: None,
            }
        }
        // 43: Video
        43 => {
            let secs = extract_attr(trimmed, "videomsg", "playlength")
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|&s| s > 0 && s <= 86_400);
            let md5 = extract_attr(trimmed, "videomsg", "rawmd5")
                .or_else(|| extract_attr(trimmed, "videomsg", "md5"))
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()));
            let file_size = extract_attr(trimmed, "videomsg", "length")
                .or_else(|| extract_attr(trimmed, "videomsg", "rawlength"))
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|&n| n > 0);
            let cdn_url = non_empty_attr(trimmed, "videomsg", "cdnvideourl");
            let raw_url = non_empty_attr(trimmed, "videomsg", "cdnrawvideourl");
            let aes_key = normalize_hex_32(extract_attr(trimmed, "videomsg", "aeskey"));
            let raw_aes = normalize_hex_32(extract_attr(trimmed, "videomsg", "cdnrawvideoaeskey"));
            let tp_url = non_empty_attr(trimmed, "videomsg", "tpvideourl");
            let tp_auth_key = non_empty_attr(trimmed, "videomsg", "tpauthkey");
            let (primary_url, primary_aes, fallback_url, fallback_aes) = if cdn_url.is_some() {
                (cdn_url, aes_key, raw_url, raw_aes)
            } else {
                (raw_url, raw_aes.or(aes_key), None, None)
            };
            let remote = if primary_url.is_some() || tp_url.is_some() {
                Some(NativeRemoteMedia {
                    cdn_url: primary_url,
                    cdn_fallback_url: fallback_url,
                    aes_key: primary_aes,
                    fallback_aes_key: fallback_aes,
                    tp_url,
                    tp_auth_key,
                    file_type: Some(4),
                    expected_bytes: file_size,
                    voice_format: None,
                    candidates: Vec::new(),
                })
            } else {
                None
            };
            let body = match secs {
                Some(s) => format!("[视频 {s}\"]"),
                None => "[视频]".to_owned(),
            };
            ParsedNativeMessage {
                body,
                sender_override,
                app_message_type: initial_sub_type,
                is_recalled: false,
                sticker: None,
                forward_record: None,
                media: Some(NativeMediaInfo {
                    kind: "video".to_owned(),
                    md5,
                    file_name: None,
                    file_size,
                    duration_secs: secs,
                    remote,
                }),
            }
        }
        // 47: Animated emoji / sticker (`<msg><emoji ... /></msg>`)
        47 => {
            let raw_cdn = extract_attr(trimmed, "emoji", "cdnurl").filter(|u| is_safe_sticker_url(u));
            let extern_url =
                extract_attr(trimmed, "emoji", "externurl").filter(|u| is_safe_sticker_url(u));
            let encrypt_url =
                extract_attr(trimmed, "emoji", "encrypturl").filter(|u| is_safe_sticker_url(u));
            let aes_key = normalize_hex_32(extract_attr(trimmed, "emoji", "aeskey"));
            let tp_url = non_empty_attr(trimmed, "emoji", "tpurl");
            let tp_auth_key = non_empty_attr(trimmed, "emoji", "tpauthkey");
            let cdn_url = raw_cdn.or_else(|| extern_url.clone());
            let thumb_url =
                extract_attr(trimmed, "emoji", "thumburl").filter(|u| is_safe_sticker_url(u));
            let md5 = extract_attr(trimmed, "emoji", "md5").filter(|s| !s.is_empty());
            let width = extract_attr(trimmed, "emoji", "width").and_then(|v| v.parse::<u32>().ok());
            let height =
                extract_attr(trimmed, "emoji", "height").and_then(|v| v.parse::<u32>().ok());
            let sticker = if cdn_url.is_some()
                || extern_url.is_some()
                || encrypt_url.is_some()
                || tp_url.is_some()
                || thumb_url.is_some()
                || md5.is_some()
            {
                Some(StickerMeta {
                    cdn_url,
                    extern_url,
                    encrypt_url,
                    aes_key,
                    tp_url,
                    tp_auth_key,
                    thumb_url,
                    md5,
                    width,
                    height,
                })
            } else {
                None
            };
            ParsedNativeMessage {
                body: "[动画表情]".to_owned(),
                sender_override,
                app_message_type: initial_sub_type,
                is_recalled: false,
                sticker,
                forward_record: None,
                media: None,
            }
        }
        // 48: Location
        48 => {
            let poiname = extract_attr(trimmed, "location", "poiname").unwrap_or_default();
            let label = extract_attr(trimmed, "location", "label").unwrap_or_default();
            let city = extract_attr(trimmed, "location", "cityname").unwrap_or_default();
            let parts: Vec<&str> = [poiname.as_str(), label.as_str(), city.as_str()]
                .into_iter()
                .map(str::trim)
                .filter(|s| !s.is_empty() && *s != "[位置]")
                .collect();
            let body = if parts.is_empty() {
                "[位置]".to_owned()
            } else {
                format!("[位置] {}", parts.join(" · "))
            };
            ParsedNativeMessage {
                body,
                sender_override,
                app_message_type: initial_sub_type,
                is_recalled: false,
                sticker: None,
                forward_record: None,
                media: None,
            }
        }
        // 50: VoIP call
        50 => {
            let msg = extract_tag_text(trimmed, "msg")
                .or_else(|| extract_tag_text(trimmed, "voipbubblemsg"))
                .map(|s| strip_tags(&s))
                .filter(|s| !s.is_empty());
            let body = match msg {
                Some(m) => format!("[语音/视频通话] {m}"),
                None => "[语音/视频通话]".to_owned(),
            };
            ParsedNativeMessage {
                body,
                sender_override,
                app_message_type: initial_sub_type,
                is_recalled: false,
                sticker: None,
                forward_record: None,
                media: None,
            }
        }
        // 49: AppMsg / Share / Quote / File / Transfer / Red Envelope / MiniProgram / Forward
        49 => parse_appmsg(trimmed, initial_sub_type, sender_override),
        // 10000 / 11000: System / Recall / Pat / Hongbao receipt
        10000 | 11000 => parse_system_message(trimmed, initial_sub_type, sender_override),
        // Other unknown types: avoid dumping raw XML blobs into chat bubbles
        _ => {
            let body = if trimmed.starts_with('<') {
                extract_tag_text(trimmed, "title")
                    .or_else(|| extract_tag_text(trimmed, "replacemsg"))
                    .filter(|s| !s.is_empty())
                    .map(|s| format!("[消息类型 {base_type}] {s}"))
                    .unwrap_or_else(|| format!("[暂不支持的消息类型 {base_type}]"))
            } else if trimmed.is_empty() {
                format!("[消息类型 {base_type}]")
            } else {
                payload.to_owned()
            };
            ParsedNativeMessage {
                body,
                sender_override,
                app_message_type: initial_sub_type,
                is_recalled: false,
                sticker: None,
                forward_record: None,
                media: None,
            }
        }
    }
}

fn parse_appmsg(
    xml: &str,
    initial_sub_type: Option<i32>,
    sender_override: Option<String>,
) -> ParsedNativeMessage {
    let appmsg_block = extract_tag_inner(xml, "appmsg").unwrap_or(xml);
    let sub_type = extract_tag_text(appmsg_block, "type")
        .and_then(|s| s.parse::<i32>().ok())
        .or(initial_sub_type)
        .unwrap_or(0);

    let title = extract_tag_text(appmsg_block, "title").unwrap_or_default();
    let des = extract_tag_text(appmsg_block, "des").unwrap_or_default();
    let url = extract_tag_text(appmsg_block, "url").unwrap_or_default();
    let source_name = extract_tag_text(appmsg_block, "sourcedisplayname").unwrap_or_default();

    let body = match sub_type {
        // 1, 4, 5: Link / Rich text share
        1 | 4 | 5 => {
            if !title.is_empty() && !url.is_empty() {
                format!("[链接] {title}\n{url}")
            } else if !title.is_empty() && !des.is_empty() {
                format!("[链接] {title} — {des}")
            } else if !title.is_empty() {
                format!("[链接] {title}")
            } else {
                "[链接]".to_owned()
            }
        }
        // 6: File
        6 => {
            if !title.is_empty() {
                format!("[文件] {title}")
            } else {
                "[文件]".to_owned()
            }
        }
        // 8: GIF sticker
        8 => "[GIF表情]".to_owned(),
        // 17: Realtime location sharing
        17 => {
            if !title.is_empty() {
                format!("[实时位置共享] {title}")
            } else {
                "[实时位置共享]".to_owned()
            }
        }
        // 19: Merged forward
        19 => {
            if !title.is_empty() {
                format!("[合并转发] {title}")
            } else {
                "[合并转发]".to_owned()
            }
        }
        // 24: Note
        24 => {
            if !title.is_empty() {
                format!("[笔记] {title}")
            } else {
                "[笔记]".to_owned()
            }
        }
        // 33, 36: Mini Program
        33 | 36 => {
            let label = if !source_name.is_empty() && !title.is_empty() && source_name != title {
                format!("{source_name}：{title}")
            } else if !title.is_empty() {
                title.clone()
            } else {
                source_name.clone()
            };
            if !label.is_empty() {
                format!("[小程序] {label}")
            } else {
                "[小程序]".to_owned()
            }
        }
        // 51: Finder / Video Channel
        51 => {
            let desc = extract_tag_inner(appmsg_block, "finderFeed")
                .and_then(|b| extract_tag_text(b, "desc"))
                .unwrap_or_else(|| title.clone());
            let clean = desc.replace('\n', " ");
            if !clean.trim().is_empty() {
                format!("[视频号] {}", clean.trim())
            } else {
                "[视频号]".to_owned()
            }
        }
        // 57: Quote / Reply
        57 => {
            let refer_block = extract_tag_inner(appmsg_block, "refermsg");
            let refer_line = refer_block.map(|rb| {
                let display_name = extract_tag_text(rb, "displayname").unwrap_or_default();
                let refer_type = extract_tag_text(rb, "type")
                    .and_then(|v| v.parse::<i32>().ok())
                    .unwrap_or(1);
                let refer_content = extract_tag_text(rb, "content").unwrap_or_default();
                let refer_summary = if refer_type == 1 {
                    refer_content
                } else {
                    parse_native_message(refer_type, None, Some(&refer_content), None, false).body
                };
                let compact = truncate_chars(refer_summary.trim(), 80);
                if display_name.is_empty() {
                    format!("「引用: {compact}」")
                } else {
                    format!("「引用 {display_name}: {compact}」")
                }
            });
            match (refer_line, title.trim().is_empty()) {
                (Some(r), false) => format!("{r}\n{}", title.trim()),
                (Some(r), true) => r,
                (None, false) => title.trim().to_owned(),
                (None, true) => "[引用消息]".to_owned(),
            }
        }
        // 62: Pat
        62 => {
            let tpl = extract_tag_text(appmsg_block, "template")
                .or_else(|| extract_tag_text(appmsg_block, "templete"))
                .filter(|s| !s.is_empty());
            tpl.or_else(|| (!title.is_empty()).then_some(title.clone()))
                .unwrap_or_else(|| "[拍一拍]".to_owned())
        }
        // 63: Finder Live
        63 => {
            let desc = extract_tag_inner(appmsg_block, "finderLive")
                .and_then(|b| extract_tag_text(b, "desc"))
                .unwrap_or_else(|| title.clone());
            if !desc.trim().is_empty() {
                format!("[视频号直播] {}", desc.trim())
            } else {
                "[视频号直播]".to_owned()
            }
        }
        // 74: File uploading
        74 => {
            if !title.is_empty() {
                format!("[文件发送中] {title}")
            } else {
                "[文件发送中]".to_owned()
            }
        }
        // 87: Chatroom notice
        87 => {
            if !title.is_empty() {
                format!("[群公告] {title}")
            } else {
                "[群公告]".to_owned()
            }
        }
        // 92: Music
        92 => {
            if !title.is_empty() {
                format!("[音乐] {title}")
            } else {
                "[音乐]".to_owned()
            }
        }
        // 2000: WeChat Transfer
        2000 => {
            let wcpay = extract_tag_inner(appmsg_block, "wcpayinfo").unwrap_or(appmsg_block);
            let pay_sub_type = extract_tag_text(wcpay, "paysubtype")
                .and_then(|v| v.parse::<i32>().ok())
                .unwrap_or(0);
            let fee_desc = extract_tag_text(wcpay, "feedesc").unwrap_or_default();
            let memo = extract_tag_text(wcpay, "pay_memo").unwrap_or_default();
            let dir = match pay_sub_type {
                1 | 7 => "发送 ",
                3 | 5 => "接收 ",
                4 => "退还 ",
                _ => "",
            };
            let memo_suffix = if memo.is_empty() {
                String::new()
            } else {
                format!(" ({memo})")
            };
            format!("[转账|{dir}{fee_desc}]{memo_suffix}")
        }
        // 2001, 2003: Red Envelope / Cover
        2001 | 2003 => {
            let wcpay = extract_tag_inner(appmsg_block, "wcpayinfo").unwrap_or(appmsg_block);
            let env_title = extract_tag_text(wcpay, "receivertitle")
                .filter(|s| !s.is_empty())
                .or_else(|| extract_tag_text(wcpay, "sendertitle").filter(|s| !s.is_empty()))
                .or_else(|| (!title.is_empty()).then_some(title.clone()))
                .unwrap_or_default();
            let label = if sub_type == 2003 { "红包封面" } else { "红包" };
            if env_title.is_empty() {
                format!("[{label}]")
            } else {
                format!("[{label}] {env_title}")
            }
        }
        _ => {
            if !title.is_empty() {
                format!("[分享] {title}")
            } else {
                "[分享消息]".to_owned()
            }
        }
    };

    let forward_record = if sub_type == 19 || sub_type == 24 {
        parse_forward_record(appmsg_block, &title, &des)
    } else {
        None
    };

    let media = if sub_type == 6 {
        let attach = extract_tag_inner(appmsg_block, "appattach");
        let md5 = extract_tag_text(appmsg_block, "md5")
            .or_else(|| attach.and_then(|a| extract_tag_text(a, "emoticonmd5")))
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()));
        let file_size = attach
            .and_then(|a| extract_tag_text(a, "totallen"))
            .and_then(|v| v.trim().parse::<u64>().ok())
            .filter(|&n| n > 0);
        let cdn_url = attach
            .and_then(|a| extract_tag_text(a, "cdnattachurl"))
            .filter(|s| !s.is_empty());
        let aes_key = normalize_hex_32(attach.and_then(|a| extract_tag_text(a, "aeskey")));
        let tp_url = attach
            .and_then(|a| extract_tag_text(a, "tpurl"))
            .filter(|s| !s.is_empty());
        let tp_auth_key = attach
            .and_then(|a| extract_tag_text(a, "tpauthkey"))
            .filter(|s| !s.is_empty());
        let file_type = if file_size.unwrap_or(0) > 25 * 1024 * 1024 {
            Some(7u32)
        } else {
            Some(5u32)
        };
        let remote = if cdn_url.is_some() || tp_url.is_some() {
            Some(NativeRemoteMedia {
                cdn_url,
                cdn_fallback_url: None,
                aes_key,
                fallback_aes_key: None,
                tp_url,
                tp_auth_key,
                file_type,
                expected_bytes: file_size,
                voice_format: None,
                candidates: Vec::new(),
            })
        } else {
            None
        };
        Some(NativeMediaInfo {
            kind: "file".to_owned(),
            md5,
            file_name: (!title.is_empty()).then(|| title.clone()),
            file_size,
            duration_secs: None,
            remote,
        })
    } else {
        None
    };

    ParsedNativeMessage {
        body,
        sender_override,
        app_message_type: (sub_type > 0).then_some(sub_type),
        is_recalled: false,
        sticker: None,
        forward_record,
        media,
    }
}

/// Parse `<recorditem>` (CDATA or XML-escaped `<recordinfo>`) for merged forward (sub_type=19)
/// and note (sub_type=24) messages, modeled after `chatlog_alpha-private`'s `RecordInfo`.
fn parse_forward_record(
    appmsg_block: &str,
    fallback_title: &str,
    fallback_des: &str,
) -> Option<ForwardRecord> {
    let raw_record = extract_tag_text(appmsg_block, "recorditem")
        .filter(|s| !s.is_empty())
        .or_else(|| {
            extract_tag_inner(appmsg_block, "recordinfo")
                .map(|s| format!("<recordinfo>{s}</recordinfo>"))
        });
    let Some(record_xml) = raw_record else {
        if !fallback_title.is_empty() || !fallback_des.is_empty() {
            let items: Vec<ForwardRecordItem> = fallback_des
                .lines()
                .map(str::trim)
                .filter(|l| !l.is_empty())
                .map(|line| {
                    if let Some((sender, content)) =
                        line.split_once(':').or_else(|| line.split_once('：'))
                    {
                        ForwardRecordItem {
                            sender: Some(sender.trim().to_owned()),
                            data_type: "1".to_owned(),
                            content: content.trim().to_owned(),
                            ..Default::default()
                        }
                    } else {
                        ForwardRecordItem {
                            data_type: "1".to_owned(),
                            content: line.to_owned(),
                            ..Default::default()
                        }
                    }
                })
                .collect();
            return Some(ForwardRecord {
                title: if fallback_title.is_empty() {
                    "聊天记录".to_owned()
                } else {
                    fallback_title.to_owned()
                },
                desc: (!fallback_des.is_empty()).then(|| fallback_des.to_owned()),
                items,
            });
        }
        return None;
    };

    let info_inner = extract_tag_inner_balanced(&record_xml, "recordinfo").unwrap_or(&record_xml);
    let title = extract_tag_text(info_inner, "title")
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            if fallback_title.is_empty() {
                "聊天记录".to_owned()
            } else {
                fallback_title.to_owned()
            }
        });
    let desc = extract_tag_text(info_inner, "desc")
        .filter(|s| !s.is_empty())
        .or_else(|| (!fallback_des.is_empty()).then(|| fallback_des.to_owned()));
    let items = parse_recordinfo_items(info_inner, 0);
    Some(ForwardRecord { title, desc, items })
}

fn parse_recordinfo_items(recordinfo_inner: &str, depth: usize) -> Vec<ForwardRecordItem> {
    if depth >= 3 {
        return Vec::new();
    }
    let datalist =
        extract_tag_inner_balanced(recordinfo_inner, "datalist").unwrap_or(recordinfo_inner);
    let blocks = extract_top_level_elements(datalist, "dataitem");
    let mut items = Vec::with_capacity(blocks.len());
    for block in blocks {
        let data_type =
            extract_attr(block, "dataitem", "datatype").unwrap_or_else(|| "1".to_owned());
        let data_id = extract_attr(block, "dataitem", "dataid").filter(|s| !s.is_empty());
        let sender = extract_tag_text(block, "sourcename").filter(|s| !s.is_empty());
        let time = extract_tag_text(block, "sourcetime").filter(|s| !s.is_empty());
        let datadesc = extract_tag_text(block, "datadesc").unwrap_or_default();
        let datatitle = extract_tag_text(block, "datatitle").unwrap_or_default();
        let link = extract_tag_text(block, "link").unwrap_or_default();
        let stream_web_url = extract_tag_text(block, "streamweburl").unwrap_or_default();
        let md5 = extract_tag_text(block, "fullmd5")
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()));
        let thumb_md5 = extract_tag_text(block, "thumbfullmd5")
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()));
        let file_size = extract_tag_text(block, "datasize")
            .and_then(|s| s.trim().parse::<u64>().ok())
            .filter(|&v| v > 0);
        let data_fmt = extract_tag_text(block, "datafmt").filter(|s| !s.is_empty());
        let file_name = (!datatitle.is_empty()).then(|| datatitle.clone());
        let link_url = if !link.is_empty() {
            Some(link.clone())
        } else if !stream_web_url.is_empty() {
            Some(stream_web_url.clone())
        } else {
            None
        };
        let remote = match data_type.as_str() {
            "2" | "3" | "4" | "8" => {
                let cdn_url = extract_tag_text(block, "cdndataurl").filter(|s| !s.is_empty());
                let aes_key = normalize_hex_32(extract_tag_text(block, "cdndatakey"));
                let thumb_url = extract_tag_text(block, "cdnthumburl").filter(|s| !s.is_empty());
                let thumb_key = normalize_hex_32(extract_tag_text(block, "cdnthumbkey"))
                    .or_else(|| aes_key.clone());
                let tp_url = extract_tag_text(block, "tpdataurl")
                    .or_else(|| extract_tag_text(block, "tpthumburl"))
                    .filter(|s| !s.is_empty());
                let tp_auth_key = extract_tag_text(block, "tpauthkey").filter(|s| !s.is_empty());
                let ft = match data_type.as_str() {
                    "2" => Some(2u32),
                    "3" => Some(15u32),
                    "4" => Some(4u32),
                    "8" => Some(if file_size.unwrap_or(0) > 25 * 1024 * 1024 { 7 } else { 5 }),
                    _ => None,
                };
                let mut candidates = Vec::new();
                if data_type == "2" {
                    if let (Some(u), Some(k)) = (cdn_url.clone(), aes_key.clone()) {
                        candidates.push(NativeCdnCandidate {
                            file_id: u.clone(),
                            aes_key: k.clone(),
                            file_type: 2,
                            expected_bytes: file_size,
                        });
                        candidates.push(NativeCdnCandidate {
                            file_id: u,
                            aes_key: k,
                            file_type: 1,
                            expected_bytes: file_size,
                        });
                    }
                    if let (Some(u), Some(k)) = (thumb_url.clone(), thumb_key.clone()) {
                        candidates.push(NativeCdnCandidate {
                            file_id: u,
                            aes_key: k,
                            file_type: 3,
                            expected_bytes: None,
                        });
                    }
                }
                let (primary_url, primary_key, fallback_url, fallback_key) = if cdn_url.is_some() {
                    (cdn_url, aes_key, thumb_url, thumb_key)
                } else {
                    (thumb_url, thumb_key, None, None)
                };
                if primary_url.is_some() || tp_url.is_some() || !candidates.is_empty() {
                    Some(NativeRemoteMedia {
                        cdn_url: primary_url,
                        cdn_fallback_url: fallback_url,
                        aes_key: primary_key,
                        fallback_aes_key: fallback_key,
                        tp_url,
                        tp_auth_key,
                        file_type: ft,
                        expected_bytes: file_size,
                        voice_format: None,
                        candidates,
                    })
                } else {
                    None
                }
            }
            _ => None,
        };

        let mut children = Vec::new();
        let content = match data_type.as_str() {
            "1" | "" => {
                if !datadesc.is_empty() {
                    datadesc
                } else if !datatitle.is_empty() {
                    datatitle
                } else {
                    continue;
                }
            }
            "2" => "[图片]".to_owned(),
            "3" => "[语音]".to_owned(),
            "4" => "[视频]".to_owned(),
            "5" => {
                if !datatitle.is_empty() && !link.is_empty() {
                    format!("[链接] {datatitle}\n{link}")
                } else if !datatitle.is_empty() {
                    format!("[链接] {datatitle}")
                } else if !link.is_empty() {
                    format!("[链接] {link}")
                } else {
                    "[链接]".to_owned()
                }
            }
            "6" => {
                let poiname = extract_attr(block, "location", "poiname").unwrap_or_default();
                let label = extract_attr(block, "location", "label").unwrap_or_default();
                let parts: Vec<&str> = [poiname.as_str(), label.as_str()]
                    .into_iter()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .collect();
                if parts.is_empty() {
                    "[位置]".to_owned()
                } else {
                    format!("[位置] {}", parts.join(" · "))
                }
            }
            "8" => {
                if data_fmt.as_deref() == Some(".htm")
                    || datatitle.ends_with(".htm")
                    || datatitle.ends_with(".html")
                {
                    continue;
                }
                if !datatitle.is_empty() {
                    format!("[文件] {datatitle}")
                } else {
                    "[文件]".to_owned()
                }
            }
            "17" => {
                if let Some(nested_xml) = extract_tag_inner_balanced(block, "recordxml") {
                    let nested_info =
                        extract_tag_inner_balanced(nested_xml, "recordinfo").unwrap_or(nested_xml);
                    children = parse_recordinfo_items(nested_info, depth + 1);
                }
                if !datatitle.is_empty() {
                    format!("[合并转发] {datatitle}")
                } else {
                    "[合并转发]".to_owned()
                }
            }
            "22" => {
                if !datadesc.is_empty() {
                    format!("[视频号] {datadesc}")
                } else {
                    "[视频号]".to_owned()
                }
            }
            "23" => {
                if !datadesc.is_empty() {
                    format!("[视频号直播] {datadesc}")
                } else {
                    "[视频号直播]".to_owned()
                }
            }
            "32" => {
                if !datatitle.is_empty() {
                    format!("[音乐] {datatitle}")
                } else {
                    "[音乐]".to_owned()
                }
            }
            "37" => "[动画表情]".to_owned(),
            _ => {
                if !datadesc.is_empty() {
                    datadesc
                } else if !datatitle.is_empty() {
                    datatitle
                } else {
                    format!("[消息类型 {data_type}]")
                }
            }
        };

        items.push(ForwardRecordItem {
            sender,
            time,
            data_type,
            content,
            md5,
            thumb_md5,
            data_id,
            file_name,
            file_size,
            data_fmt,
            link_url,
            remote,
            children,
        });
    }
    items
}

/// Extract inner XML of the first balanced `<tag ...>...</tag>` (handles nested same-named tags).
fn extract_tag_inner_balanced<'a>(xml: &'a str, tag: &str) -> Option<&'a str> {
    let elem = extract_top_level_elements(xml, tag).into_iter().next()?;
    let open_end = elem.find('>')?;
    let close_tag = format!("</{tag}>");
    let content_end = elem.rfind(&close_tag)?;
    if open_end + 1 <= content_end {
        Some(&elem[open_end + 1..content_end])
    } else {
        None
    }
}

/// Extract all top-level `<tag ...>...</tag>` elements at depth 0 (safe for nested same-named tags).
fn extract_top_level_elements<'a>(xml: &'a str, tag: &str) -> Vec<&'a str> {
    let open_pat = format!("<{tag}");
    let close_pat = format!("</{tag}>");
    let mut results = Vec::new();
    let mut pos = 0;
    let bytes = xml.as_bytes();

    while pos < xml.len() {
        let Some(rel_open) = xml[pos..].find(&open_pat) else {
            break;
        };
        let start = pos + rel_open;
        let after_name = start + open_pat.len();
        if !matches!(
            bytes.get(after_name).copied(),
            Some(b'>' | b' ' | b'\t' | b'\n' | b'\r' | b'/')
        ) {
            pos = after_name;
            continue;
        }
        let Some(rel_gt) = xml[after_name..].find('>') else {
            break;
        };
        let gt_pos = after_name + rel_gt;
        if bytes.get(gt_pos.saturating_sub(1)) == Some(&b'/') {
            pos = gt_pos + 1;
            continue;
        }

        let mut depth = 1usize;
        let mut scan = gt_pos + 1;
        let mut elem_end = None;
        while scan < xml.len() && depth > 0 {
            let next_open = xml[scan..].find(&open_pat).map(|r| scan + r);
            let next_close = xml[scan..].find(&close_pat).map(|r| scan + r);
            match (next_open, next_close) {
                (Some(o), Some(c)) if o < c => {
                    let after = o + open_pat.len();
                    if matches!(
                        bytes.get(after).copied(),
                        Some(b'>' | b' ' | b'\t' | b'\n' | b'\r' | b'/')
                    ) {
                        if let Some(rg) = xml[after..].find('>') {
                            let gp = after + rg;
                            if bytes.get(gp.saturating_sub(1)) != Some(&b'/') {
                                depth += 1;
                            }
                            scan = gp + 1;
                            continue;
                        }
                    }
                    scan = after;
                }
                (_, Some(c)) => {
                    depth -= 1;
                    scan = c + close_pat.len();
                    if depth == 0 {
                        elem_end = Some(scan);
                    }
                }
                _ => break,
            }
        }
        if let Some(end) = elem_end {
            results.push(&xml[start..end]);
            pos = end;
        } else {
            break;
        }
    }
    results
}

fn parse_system_message(
    raw: &str,
    initial_sub_type: Option<i32>,
    sender_override: Option<String>,
) -> ParsedNativeMessage {
    let is_recalled = raw.contains("revokemsg") || raw.contains("撤回了一条消息");
    if is_recalled {
        let notice = extract_tag_text(raw, "replacemsg")
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                let cleaned = strip_tags(raw);
                if cleaned.is_empty() {
                    "消息已撤回".to_owned()
                } else {
                    cleaned
                }
            });
        return ParsedNativeMessage {
            body: notice,
            sender_override,
            app_message_type: initial_sub_type,
            is_recalled: true,
            sticker: None,
            forward_record: None,
            media: None,
        };
    }

    let cleaned = if raw.contains('<') {
        let stripped = strip_tags(raw);
        if stripped.is_empty() {
            "[系统消息]".to_owned()
        } else {
            stripped
        }
    } else if raw.is_empty() {
        "[系统消息]".to_owned()
    } else {
        raw.to_owned()
    };

    ParsedNativeMessage {
        body: cleaned,
        sender_override,
        app_message_type: initial_sub_type,
        is_recalled: false,
        sticker: None,
        forward_record: None,
        media: None,
    }
}

/// Extract inner XML slice between `<tag ...>` and `</tag>`.
fn extract_tag_inner<'a>(xml: &'a str, tag: &str) -> Option<&'a str> {
    let open_prefix = format!("<{tag}");
    let mut search_from = 0;
    while let Some(rel_start) = xml[search_from..].find(&open_prefix) {
        let start = search_from + rel_start;
        let after_name = start + open_prefix.len();
        let next_byte = xml.as_bytes().get(after_name).copied();
        if !matches!(next_byte, Some(b'>' | b' ' | b'\t' | b'\n' | b'\r' | b'/')) {
            search_from = after_name;
            continue;
        }
        let open_end = xml[after_name..].find('>')? + after_name;
        if xml.as_bytes().get(open_end.saturating_sub(1)) == Some(&b'/') {
            return None;
        }
        let content_start = open_end + 1;
        let close_tag = format!("</{tag}>");
        let close_rel = xml[content_start..].find(&close_tag)?;
        return Some(&xml[content_start..content_start + close_rel]);
    }
    None
}

fn non_empty_attr(xml: &str, tag: &str, attr: &str) -> Option<String> {
    extract_attr(xml, tag, attr)
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
}

fn normalize_hex_32(raw: Option<String>) -> Option<String> {
    raw.map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()))
}

/// Extract text inside `<tag>...</tag>`, unwrapping CDATA and HTML entities.
fn extract_tag_text(xml: &str, tag: &str) -> Option<String> {
    let inner = extract_tag_inner(xml, tag)?.trim();
    let unwrapped = inner
        .strip_prefix("<![CDATA[")
        .and_then(|s| s.strip_suffix("]]>"))
        .unwrap_or(inner);
    Some(unescape_xml(unwrapped.trim()))
}

/// Extract an attribute value `attr="value"` or `attr = "value"` on `<tag ...>`,
/// enforcing exact tag-name boundaries so `<img` never matches `<imgdatahash>`.
fn extract_attr(xml: &str, tag: &str, attr: &str) -> Option<String> {
    let open_prefix = format!("<{tag}");
    let attr_lower = attr.to_ascii_lowercase();
    let mut search_from = 0usize;
    while let Some(rel_start) = xml[search_from..].find(&open_prefix) {
        let start = search_from + rel_start;
        let after_name = start + open_prefix.len();
        let next_byte = xml.as_bytes().get(after_name).copied();
        if !matches!(next_byte, Some(b'>' | b' ' | b'\t' | b'\n' | b'\r' | b'/')) {
            search_from = after_name;
            continue;
        }
        let Some(rel_end) = xml[after_name..].find('>') else {
            break;
        };
        let tag_end = after_name + rel_end;
        let header = &xml[after_name..tag_end];
        let lower_header = header.to_ascii_lowercase();

        let mut pos = 0;
        while let Some(rel) = lower_header[pos..].find(&attr_lower) {
            let idx = pos + rel;
            let before_ok = idx == 0
                || matches!(
                    lower_header.as_bytes()[idx - 1],
                    b' ' | b'\t' | b'\n' | b'\r'
                );
            let after_idx = idx + attr_lower.len();
            pos = after_idx;
            if !before_ok {
                continue;
            }
            let rest = header[after_idx..].trim_start();
            let Some(after_eq) = rest.strip_prefix('=') else {
                continue;
            };
            let after_eq = after_eq.trim_start();
            let Some(quote) = after_eq.as_bytes().first().copied() else {
                continue;
            };
            if quote != b'"' && quote != b'\'' {
                continue;
            }
            let value_start = &after_eq[1..];
            if let Some(end) = value_start.find(quote as char) {
                return Some(unescape_xml(&value_start[..end]));
            }
        }
        search_from = tag_end + 1;
    }
    None
}

/// Decode named (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`) and numeric (`&#x20;`, `&#x0A;`, `&#10;`) XML entities.
pub fn unescape_xml(s: &str) -> String {
    if !s.contains('&') {
        return s.to_owned();
    }
    let mut out = String::with_capacity(s.len());
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'&' {
            if let Some(rel_semi) = s[i + 1..].find(';') {
                if rel_semi > 0 && rel_semi <= 16 {
                    let entity = &s[i + 1..i + 1 + rel_semi];
                    let decoded: Option<char> = match entity {
                        "amp" => Some('&'),
                        "lt" => Some('<'),
                        "gt" => Some('>'),
                        "quot" => Some('"'),
                        "apos" => Some('\''),
                        _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                            u32::from_str_radix(&entity[2..], 16).ok().and_then(char::from_u32)
                        }
                        _ if entity.starts_with('#') => {
                            entity[1..].parse::<u32>().ok().and_then(char::from_u32)
                        }
                        _ => None,
                    };
                    if let Some(ch) = decoded {
                        out.push(ch);
                        i += rel_semi + 2;
                        continue;
                    }
                }
            }
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn strip_tags(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut in_tag = false;
    for ch in raw.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => in_tag = false,
            _ if !in_tag => out.push(ch),
            _ => {}
        }
    }
    let unescaped = unescape_xml(&out);
    unescaped.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    let mut chars = s.chars();
    let taken: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{taken}…")
    } else {
        taken
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_emoji_sticker_xml_cleanly() {
        let xml = r#"<msg><emoji fromusername = "wxid_sender" tousername = "wxid_self" type="2" md5="0123456789abcdef0123456789abcdef" len = "511668"></emoji></msg>"#;
        let parsed = parse_native_message(47, None, Some(xml), None, false);
        assert_eq!(parsed.body, "[动画表情]");
        assert!(!parsed.is_recalled);
    }

    #[test]
    fn parses_quote_transfer_voice_location_and_recall() {
        let quote_xml = r#"<msg><appmsg><title>好的收到</title><type>57</type><refermsg><type>1</type><displayname>Alice</displayname><content>明天上午开会</content></refermsg></appmsg></msg>"#;
        let q = parse_native_message(49, Some(57), Some(quote_xml), None, false);
        assert_eq!(q.body, "「引用 Alice: 明天上午开会」\n好的收到");
        assert_eq!(q.app_message_type, Some(57));

        let pay_xml = r#"<msg><appmsg><type>2000</type><wcpayinfo><paysubtype>1</paysubtype><feedesc>￥88.00</feedesc><pay_memo>午饭</pay_memo></wcpayinfo></appmsg></msg>"#;
        let p = parse_native_message(49, Some(2000), Some(pay_xml), None, false);
        assert_eq!(p.body, "[转账|发送 ￥88.00] (午饭)");

        let voice_xml = r#"<msg><voicemsg voicelength="6200" /></msg>"#;
        let v = parse_native_message(34, None, Some(voice_xml), None, false);
        assert_eq!(v.body, "[语音 6\"]");

        let loc_xml = r#"<msg><location x="28.0" y="116.0" poiname="人民广场" label="市中心" /></msg>"#;
        let l = parse_native_message(48, None, Some(loc_xml), None, false);
        assert_eq!(l.body, "[位置] 人民广场 · 市中心");

        let recall_xml = r#"<sysmsg type="revokemsg"><revokemsg><replacemsg><![CDATA["Alice"撤回了一条消息]]></replacemsg></revokemsg></sysmsg>"#;
        let r = parse_native_message(10000, None, Some(recall_xml), None, false);
        assert!(r.is_recalled);
        assert_eq!(r.body, "\"Alice\"撤回了一条消息");
    }

    #[test]
    fn strips_chatroom_sender_prefix() {
        let raw = "wxid_alice:\n大家好";
        let p = parse_native_message(1, None, Some(raw), Some("wxid_alice"), true);
        assert_eq!(p.sender_override.as_deref(), Some("wxid_alice"));
        assert_eq!(p.body, "大家好");
    }

    #[test]
    fn parses_forward_record_entities_and_image_md5() {
        let xml = r#"<msg><appmsg><title>明明就的聊天记录</title><type>19</type><recorditem>&lt;recordinfo&gt;&lt;title&gt;明明就的聊天记录&lt;/title&gt;&lt;datalist count=&quot;2&quot;&gt;&lt;dataitem datatype=&quot;2&quot; dataid=&quot;img1&quot;&gt;&lt;sourcename&gt;明明就&lt;/sourcename&gt;&lt;sourcetime&gt;2026-11-26&amp;#x20;07:25:56&lt;/sourcetime&gt;&lt;fullmd5&gt;0123456789abcdef0123456789abcdef&lt;/fullmd5&gt;&lt;thumbfullmd5&gt;fedcba9876543210fedcba9876543210&lt;/thumbfullmd5&gt;&lt;/dataitem&gt;&lt;dataitem datatype=&quot;1&quot;&gt;&lt;sourcename&gt;明明就&lt;/sourcename&gt;&lt;sourcetime&gt;2026-11-26&amp;#x20;07:28:59&lt;/sourcetime&gt;&lt;datadesc&gt;第一行&amp;#x0A;第二行&lt;/datadesc&gt;&lt;/dataitem&gt;&lt;/datalist&gt;&lt;/recordinfo&gt;</recorditem></appmsg></msg>"#;
        let parsed = parse_native_message(49, Some(19), Some(xml), None, false);
        let fwd = parsed.forward_record.expect("should parse forward record");
        assert_eq!(fwd.items.len(), 2);
        assert_eq!(fwd.items[0].time.as_deref(), Some("2026-11-26 07:25:56"));
        assert_eq!(fwd.items[0].data_type, "2");
        assert_eq!(
            fwd.items[0].md5.as_deref(),
            Some("0123456789abcdef0123456789abcdef")
        );
        assert_eq!(
            fwd.items[0].thumb_md5.as_deref(),
            Some("fedcba9876543210fedcba9876543210")
        );
        assert_eq!(fwd.items[1].time.as_deref(), Some("2026-11-26 07:28:59"));
        assert_eq!(fwd.items[1].content, "第一行\n第二行");
    }
}
