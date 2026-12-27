//! Narrow app-message display projection. This does not follow links or
//! reuse received XML as an outgoing message.

use roxmltree::{Document, Node, ParsingOptions};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use wechat_ext_compat::xml_read::{child, leaf};
use wechat_protocol::channels_card::{parse_channels_post_card, ChannelsPostCard};
use wechat_protocol::music_card::{SUBTYPE_MUSIC, SUBTYPE_MUSIC_VIDEO};
use wechat_protocol::wire::AddMessage;

pub(super) const CHANNELS_POST: u32 = wechat_protocol::channels_card::CHANNELS_POST_SUBTYPE as u32;

fn field(node: Node<'_, '_>, name: &str) -> Option<String> {
    child(node, name).and_then(leaf)
}

fn id(raw: &str) -> Option<String> {
    let raw = raw.trim();
    let positive = raw.parse::<u64>().ok().filter(|&n| n > 0)?;
    (positive.to_string() == raw).then(|| raw.into())
}

// Existing message envelope and payment rules only support these rooms.
// Presentation uses the broader upstream peer family, not this authorization test.
fn group(name: &str) -> bool {
    name.ends_with("@chatroom") || name.ends_with("@im.chatroom")
}

/// The desktop exposes plain 10000/11000 notices. Controls such as 10002
/// remain on the typed recall/call paths; never show their XML as text.
pub(crate) fn plain_system_notice(message: &AddMessage, account: &str) -> Option<String> {
    if !matches!(message.message_type, 10000 | 11000)
        || message.peer == account
        || (message.from != account && message.to != account)
        || message
            .peer
            .chars()
            .any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    let text = message.content_text.as_deref()?;
    if text.trim().is_empty()
        || text.len() > 16 * 1024
        || text.chars().any(|c| {
            (c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
                || matches!(
                    c,
                    '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
                )
        })
    {
        return None;
    }
    if !text.contains(['<', '>']) {
        return Some(text.to_owned());
    }
    linked_plain_notice(text)
}

/// Extract readable text from a plain notice containing only HTTP/HTTPS anchor
/// tags (e.g. `Tap <a href="https://...">Learn More</a>.`). Any other tag,
/// app-internal link (`weixin://`), or unclosed tag returns `None`.
fn linked_plain_notice(content: &str) -> Option<String> {
    let mut out = String::with_capacity(content.len());
    let mut rest = content;
    let mut saw_tag = false;
    let mut open_anchor = false;
    while let Some(lt) = rest.find('<') {
        out.push_str(&rest[..lt]);
        let after_lt = &rest[lt + 1..];
        let gt = after_lt.find('>')?;
        let tag = &after_lt[..gt];
        if tag.contains('<') {
            return None;
        }
        let lower = tag.to_ascii_lowercase();
        if lower == "/a" {
            if !open_anchor {
                return None;
            }
            open_anchor = false;
        } else if lower.starts_with("a href=\"https://") || lower.starts_with("a href=\"http://") {
            if open_anchor || !tag.ends_with('"') {
                return None;
            }
            open_anchor = true;
            saw_tag = true;
        } else {
            return None;
        }
        rest = &after_lt[gt + 1..];
    }
    if open_anchor || !saw_tag || rest.contains('>') {
        return None;
    }
    out.push_str(rest);
    let trimmed = out.trim();
    (!trimmed.is_empty() && !trimmed.contains(['<', '>'])).then(|| trimmed.to_owned())
}

fn bounded_xml(text: &str) -> Option<Document<'_>> {
    if text.len() > 128 * 1024 {
        return None;
    }
    let document = Document::parse_with_options(
        text,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 1024,
            ..Default::default()
        },
    )
    .ok()?;
    document
        .descendants()
        .all(|n| n.ancestors().take(34).count() <= 32)
        .then_some(document)
}

pub(super) fn message_xml<'a>(message: &'a AddMessage, account: &str) -> Option<Document<'a>> {
    let text = message.content_text.as_deref()?;
    if let Some(doc) = bounded_xml(text) {
        return Some(doc);
    }
    // Permit the known incoming group envelope, not arbitrary text preceding
    // XML. Never use envelope text or embedded metadata to search other threads.
    if !message.outgoing
        && group(&message.from)
        && message.from == message.peer
        && message.to == account
        && text.len() <= 128 * 1024 + 514
    {
        let (sender, xml) = text.split_once(":\n")?;
        if !sender.is_empty()
            && sender.len() <= 512
            && !group(sender)
            && !sender.chars().any(|c| c.is_whitespace() || c.is_control())
            && message.sender_id.as_deref().is_none_or(|id| id == sender)
        {
            return bounded_xml(xml);
        }
    }
    None
}

fn has_notice_url(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    lower.contains("//")
        || lower.contains("www.")
        || ["http:", "https:", "weixin:", "wxpay:", "mailto:", "tel:", "data:", "javascript:"]
            .into_iter()
            .any(|scheme| {
                lower.match_indices(scheme).any(|(offset, _)| {
                    (offset == 0
                        || !matches!(lower.as_bytes()[offset - 1], b'a'..=b'z' | b'0'..=b'9' | b'+' | b'.' | b'-'))
                        && lower[offset + scheme.len()..].chars().next().is_some_and(|c| !c.is_whitespace())
                })
            })
}

/// Type 50 is a display record, not a ringing signal. Only account-bound
/// digests leave the parser; never persist raw call IDs, keys, relay or XML.
pub(crate) struct CallRow {
    pub display: serde_json::Value,
    pub timestamp: u32,
    pub unread: bool,
}

fn map_call_wording_type(code: u64) -> Option<&'static str> {
    match code {
        0x0 | 0x1000 => Some("not_connected"),
        0x1100 => Some("unsupported_by_peer"),
        0x1200 => Some("canceled"),
        0x1201 => Some("canceled_by_peer"),
        0x1300 => Some("declined"),
        0x1301 => Some("declined_by_peer"),
        0x1400 => Some("busy"),
        0x1401 => Some("busy_peer"),
        0x1500 => Some("not_answered"),
        0x1501 => Some("not_answered_by_peer"),
        0x1600 | 0x3001 => Some("answered_elsewhere"),
        0x2000 | 0x2001 => Some("ended"),
        0x3000 => Some("declined_elsewhere"),
        0x10000 => Some("connected"),
        _ => None,
    }
}

fn parse_call_mmss_duration(raw: &str) -> Option<u32> {
    let parts: Vec<&str> = raw.trim().split(':').collect();
    match parts.as_slice() {
        [m, s] => {
            let mins = m.parse::<u32>().ok()?;
            let secs = s.parse::<u32>().ok().filter(|&x| x < 60)?;
            let total = mins.saturating_mul(60).saturating_add(secs);
            (total > 0).then_some(total)
        }
        [h, m, s] => {
            let hrs = h.parse::<u32>().ok()?;
            let mins = m.parse::<u32>().ok().filter(|&x| x < 60)?;
            let secs = s.parse::<u32>().ok().filter(|&x| x < 60)?;
            let total = hrs
                .saturating_mul(3600)
                .saturating_add(mins.saturating_mul(60))
                .saturating_add(secs);
            (total > 0).then_some(total)
        }
        _ => None,
    }
}

fn infer_call_outcome_and_duration(detail: &str, outgoing: bool) -> (Option<&'static str>, Option<u32>) {
    let trimmed = detail.trim();
    if let Some(rest) = trimmed
        .strip_prefix("通话时长")
        .or_else(|| trimmed.strip_prefix("Duration"))
        .or_else(|| trimmed.strip_prefix("Call duration"))
    {
        if let Some(secs) = parse_call_mmss_duration(rest) {
            return (Some("connected"), Some(secs));
        }
    }
    let lower = trimmed.to_ascii_lowercase();
    let outcome = match trimmed {
        "对方已挂断" => Some("ended"),
        "通话中断" => Some("interrupted"),
        "通话已结束" | "语音通话已经结束" | "视频通话已经结束" => Some("ended"),
        "对方已取消" => Some("canceled_by_peer"),
        "已取消" => Some(if outgoing { "canceled" } else { "canceled_by_peer" }),
        "对方已拒绝" => Some("declined_by_peer"),
        "已拒绝" => Some(if outgoing { "declined_by_peer" } else { "declined" }),
        "对方无应答" => Some("not_answered_by_peer"),
        "未接听" | "暂未接通" => Some(if outgoing { "not_answered_by_peer" } else { "not_answered" }),
        "对方忙线中" => Some("busy_peer"),
        "忙线未接听" => Some("busy"),
        "已在其他设备接听" => Some("answered_elsewhere"),
        "已在其他设备拒绝" => Some("declined_elsewhere"),
        "对方不支持" => Some("unsupported_by_peer"),
        _ => match lower.as_str() {
            "call canceled by other user" | "canceled by other user" => Some("canceled_by_peer"),
            "canceled" | "cancelled" => Some(if outgoing { "canceled" } else { "canceled_by_peer" }),
            "declined by other user" | "call declined by other user" => Some("declined_by_peer"),
            "declined" => Some(if outgoing { "declined_by_peer" } else { "declined" }),
            "not answered" | "no answer" => Some(if outgoing { "not_answered_by_peer" } else { "not_answered" }),
            "busy" => Some(if outgoing { "busy_peer" } else { "busy" }),
            "call ended" => Some("ended"),
            "answered on another device" => Some("answered_elsewhere"),
            "declined on another device" => Some("declined_elsewhere"),
            _ => None,
        },
    };
    (outcome, None)
}

fn strip_xml_prolog_local(text: &str) -> &str {
    let trimmed = text.trim();
    if let Some(rest) = trimmed.strip_prefix("<?xml") {
        if let Some(end) = rest.find("?>") {
            return rest[end + 2..].trim_start();
        }
    }
    trimmed
}

pub(crate) fn call_history(message: &AddMessage, account: &str) -> Option<CallRow> {
    use serde_json::json;
    use wechat_protocol::protobuf as p;
    if message.message_type != 50
        || message.peer == account
        || (message.from != account && message.to != account)
        || message
            .peer
            .chars()
            .any(|c| c.is_control() || c.is_whitespace())
        || message.content.len() > 64 * 1024
    {
        return None;
    }
    let wrapped_fallback: Option<String>;
    let doc = if let Some(d) = message_xml(message, account) {
        d
    } else {
        let raw = message.content_text.as_deref()?;
        let body = if !message.outgoing && group(&message.from) && message.from == message.peer && message.to == account {
            raw.split_once(":\n").map(|(_, rest)| rest).unwrap_or(raw)
        } else {
            raw
        };
        let stripped = strip_xml_prolog_local(body);
        if !(stripped.starts_with("<voipinvitemsg")
            || stripped.starts_with("<voipextinfo")
            || stripped.starts_with("<voiplocalinfo"))
        {
            return None;
        }
        wrapped_fallback = Some(format!("<_voip_root>{stripped}</_voip_root>"));
        bounded_xml(wrapped_fallback.as_deref()?)?
    };
    let root = doc.root_element();
    if root.tag_name().namespace().is_some() {
        return None;
    }
    let mut display = json!({"detail":null});
    let mut timestamp = message.created_at;
    let mut unread = false;
    let (bubble, voip_local) = match root.tag_name().name() {
        "voipmsg" if root.attribute("type") == Some("VoIPBubbleMsg") => {
            (child(root, "VoIPBubbleMsg")?, None)
        }
        "voipmsg" => (
            child(root, "voipbubblemsg").or_else(|| child(root, "VoIPBubbleMsg"))?,
            None,
        ),
        "msg" if child(root, "voipmsg").is_some() => {
            let vm = child(root, "voipmsg")?;
            (
                child(vm, "VoIPBubbleMsg").or_else(|| child(vm, "voipbubblemsg"))?,
                None,
            )
        }
        "msg" if child(root, "VoIPBubbleMsg").is_some() => (child(root, "VoIPBubbleMsg")?, None),
        "msg" | "_voip_root" if child(root, "voipinvitemsg").is_some() || child(root, "voiplocalinfo").is_some() => {
            let inv = child(root, "voipinvitemsg");
            let loc = child(root, "voiplocalinfo");
            (inv.or(loc)?, loc)
        }
        "voipbubblemsg" | "VoIPBubbleMsg" | "msg" | "voipinvitemsg" => (root, None),
        "voiplocalinfo" => (root, Some(root)),
        _ => return None,
    };
    let legacy = bubble.has_tag_name("voipinvitemsg");
    let numeric_on = |node: Node<'_, '_>, key: &str| {
        let text = field(node, key)?;
        let text = text.trim();
        if let Some(hex) = text.strip_prefix("0x").or_else(|| text.strip_prefix("0X")) {
            u64::from_str_radix(hex, 16).ok()
        } else {
            text.parse::<u64>().ok()
        }
    };
    let numeric = |key| numeric_on(bubble, key);
    let room = numeric("roomid").filter(|v| *v > 0);
    let invite = if numeric("business") == Some(1) {
        numeric("inviteid64")
    } else {
        numeric("inviteid").filter(|v| u32::try_from(*v).is_ok())
    }
    .filter(|v| *v > 0);
    if legacy && voip_local.is_none() {
        let now = crate::call_notifications::unix_seconds()?;
        if room.is_none() || now.saturating_sub(u64::from(message.created_at)) < 61 {
            return None;
        }
    }
    if bubble.has_tag_name("VoIPBubbleMsg")
        && (room.is_none() && invite.is_none() || group(&message.peer))
    {
        return None;
    }
    let kind = if legacy {
        numeric("invite_type").or_else(|| numeric("invitetype"))
    } else {
        numeric("room_type")
    };
    if let Some(kind) = kind {
        display["video"] = json!(kind == 0);
    }
    if room.is_some() || invite.is_some() {
        let fingerprints: Vec<_> = [("invite", invite), ("room", room)]
            .into_iter()
            .filter_map(|(k, v)| {
                let id = v?;
                let input = format!("call-bubble-v1\0{account}\0{}\0{k}\0{id}", message.peer);
                Some(format!("{:x}", Sha256::digest(input.as_bytes())))
            })
            .collect();
        display["fingerprints"] = json!(fingerprints);
        if let Some(created) = numeric("timestamp")
            .and_then(|ms| u32::try_from(ms / 1000).ok())
            .filter(|s| *s != 0)
        {
            timestamp = created;
        }
        let missed = !message.outgoing && ((legacy && voip_local.is_none()) || numeric("red_dot").is_some_and(|v| v != 0));
        display["missed"] = json!(missed);
        let allow =
            p::decode(&message.raw)
                .ok()
                .is_some_and(|fields| match p::optional(&fields, 15) {
                    Ok(None) => true,
                    Ok(Some(p::Value::Varint(value))) => value & 1 == 0,
                    _ => false,
                });
        unread = missed && allow;
    }
    let detail_raw = if let Some(loc) = voip_local {
        child(loc, "display_content")
            .and_then(leaf)
            .or_else(|| child(loc, "diaplay_content").and_then(leaf))
    } else if legacy {
        None
    } else {
        child(bubble, "msg").and_then(leaf).or_else(|| leaf(bubble))
    };
    let clean_detail = detail_raw.and_then(|text| {
        let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
        (!text.is_empty() && text.len() <= 512 && !text.contains(['<', '>']) && !has_notice_url(&text) &&
            !text.chars().any(|c| c.is_control() || matches!(
                c, '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
            ))).then_some(text)
    });
    let wording_outcome = voip_local
        .and_then(|loc| numeric_on(loc, "wording_type"))
        .or_else(|| numeric("wording_type"))
        .and_then(map_call_wording_type);
    let xml_duration = voip_local
        .and_then(|loc| numeric_on(loc, "duration"))
        .or_else(|| numeric("duration"))
        .and_then(|d| u32::try_from(d).ok())
        .filter(|&d| d > 0);
    let (inferred_outcome, inferred_duration) = clean_detail
        .as_deref()
        .map(|d| infer_call_outcome_and_duration(d, message.outgoing))
        .unwrap_or((None, None));
    let duration_secs = xml_duration.or(inferred_duration);
    let mut outcome = wording_outcome.or(inferred_outcome);
    if duration_secs.is_some() && outcome == Some("interrupted") {
        outcome = Some("connected");
    }
    display["detail"] = json!(clean_detail);
    if let Some(outcome) = outcome {
        display["outcome"] = json!(outcome);
    }
    if let Some(duration_secs) = duration_secs {
        display["durationSeconds"] = json!(duration_secs);
    }
    Some(CallRow {
        display,
        timestamp,
        unread,
    })
}

/// A missing restriction is allowed; a malformed, duplicated, nested or
/// nonzero restriction is not. Never let an outer zero mask a Mini Program prohibition.
pub(crate) fn permitted_app_type(msg: &AddMessage, account: &str) -> Option<u32> {
    if msg.message_type != 49 || (msg.from != account && msg.to != account) {
        return None;
    }
    let Some(doc) = message_xml(msg, account) else {
        // Some complete records exceed the small general card parser's node or byte limit.
        // The larger parser may attest history subtypes only, not other app messages.
        let raw = msg.content_text.as_deref()?;
        let xml = group_sender(msg, account)
            .filter(|s| msg.sender_id.as_deref().is_none_or(|id| id == *s))
            .and_then(|s| raw.strip_prefix(s)?.strip_prefix(":\n"))
            .unwrap_or(raw);
        return crate::forward_record::record_type(xml);
    };
    let root = doc.root_element();
    let app = if root.has_tag_name("msg") {
        child(root, "appmsg")?
    } else if root.has_tag_name("appmsg") {
        root
    } else {
        return None;
    };
    checked_app_type(app)
}

pub(super) fn checked_app_type(app: Node<'_, '_>) -> Option<u32> {
    for name in ["disableforward", "weappinfo"] {
        if app
            .children()
            .filter(|n| n.is_element() && n.tag_name().name() == name)
            .count()
            > 1
        {
            return None;
        }
    }
    // Check every direct restriction in either policy location, including namespaced or ambiguous fields.
    for parent in std::iter::once(app).chain(
        app.children()
            .filter(|n| n.is_element() && n.tag_name().name() == "weappinfo"),
    ) {
        let mut flags = parent
            .children()
            .filter(|n| n.is_element() && n.tag_name().name() == "disableforward");
        if let Some(flag) = flags.next() {
            if flags.next().is_some()
                || flag.tag_name().namespace().is_some()
                || !matches!(
                    leaf(flag)?.trim().to_ascii_lowercase().as_str(),
                    "" | "0" | "false"
                )
            {
                return None;
            }
        }
    }
    field(app, "type")?.trim().parse().ok().filter(|n| *n > 0)
}

pub(crate) fn static_card(
    message: &AddMessage,
    account: &str,
) -> Option<(&'static str, &'static str, serde_json::Value)> {
    use wechat_protocol::location::parse_static_location;
    let safe = |value: &str| {
        !value.chars().any(|c| matches!(
            c, '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
        ))
    };
    if message.message_type == 49 {
        let doc = message_xml(message, account)?;
        let app = link_app(doc.root_element())?;
        if field(app, "type")?.trim() == "50" {
            let card = wechat_ext_compat::channels_card::parse_channels_contact_card(app)?;
            if !safe(&card.username) || !card.nickname.as_deref().is_none_or(safe) {
                return None;
            }
            return Some((
                "视频号名片",
                "attachedContact",
                serde_json::json!({
                    "username": card.username,
                    "nickname": card.nickname,
                    "avatarURL": card.avatar,
                    "authIconType": if card.verified { 1 } else { 0 },
                    "certInfo": card.cert_info,
                    "cardKind": "channels",
                    "canAddFriend": false,
                }),
            ));
        }
        return None;
    }
    if !matches!(message.message_type, 42 | 48 | 66 | 67)
        || (message.from != account && message.to != account)
    {
        return None;
    }
    let raw = message.content_text.as_deref()?;
    let content = group_sender(message, account)
        .filter(|sender| message.sender_id.as_deref().is_none_or(|id| id == *sender))
        .and_then(|sender| raw.strip_prefix(sender)?.strip_prefix(":\n"))
        .unwrap_or(raw);
    if matches!(message.message_type, 42 | 66 | 67) {
        use base64::{engine::general_purpose::STANDARD, Engine};
        let (card, ticket) =
            wechat_ext_compat::message_cards::parse_shared_contact_ticket(content)?;
        if !safe(&card.username) || !card.nickname.as_deref().is_none_or(safe) {
            return None;
        }
        let mut value = serde_json::to_value(&card).ok()?;
        if let Some(offer) =
            crate::forward_contact::Contact::from_card(message.message_type, content, &card)
        {
            value["forwardInfo"] = serde_json::to_value(offer).ok()?;
        }
        if card.can_add_friend && (message.message_type == 42 || card.username.ends_with("@openim"))
        {
            if let Some(obj) = value.as_object_mut() {
                obj.insert("hasTicket".into(), serde_json::json!(ticket.is_some()));
                if !message.raw.is_empty() && message.raw.len() <= crate::pictures::MAX_PACKET {
                    obj.insert(
                        "protectedPacket".into(),
                        serde_json::json!(STANDARD.encode(&message.raw)),
                    );
                }
            }
        }
        return Some(("联系人名片", "attachedContact", value));
    }
    let pin = parse_static_location(content)?;
    if [
        pin.name.as_deref(),
        pin.address.as_deref(),
        pin.map_type.as_deref(),
        pin.poi_id.as_deref(),
    ]
    .into_iter()
    .flatten()
    .any(|value| !safe(value))
    {
        return None;
    }
    let card = serde_json::json!({
        "latitude":pin.latitude, "longitude":pin.longitude, "name":pin.name,
        "address":pin.address, "scale":pin.scale, "mapType":pin.map_type,
        "poiId":pin.poi_id, "coordinateSystem":"unknown"
    });
    Some(("位置", "attachedLocation", card))
}

pub(crate) fn group_sender<'a>(message: &'a AddMessage, account: &str) -> Option<&'a str> {
    if message.outgoing
        || !group(&message.from)
        || message.to != account
        || message.from != message.peer
    {
        return None;
    }
    let (candidate, _) = message.content_text.as_deref()?.split_once(":\n")?;
    crate::text_send::member_identity(candidate).then_some(candidate)
}

/// Only a direct, unique atuserlist in the authenticated source is valid.
pub(crate) fn mention_ids(message: &AddMessage) -> Option<Vec<String>> {
    if !wechat_ext_compat::peer_identity::is_group_peer(&message.peer) {
        return None;
    }
    let doc = bounded_xml(std::str::from_utf8(message.msgsource.as_deref()?).ok()?)?;
    let root = doc.root_element();
    if root.tag_name().name() != "msgsource" || root.tag_name().namespace().is_some() {
        return None;
    }
    let list = field(root, "atuserlist")?;
    let ids: Vec<_> = list
        .split(',')
        .map(str::trim)
        .filter(|id| !id.is_empty())
        .collect();
    if ids.is_empty()
        || ids.len() > 128
        || ids
            .iter()
            .any(|id| *id != "notify@all" && !crate::text_send::member_identity(id))
    {
        return None;
    }
    let unique: std::collections::BTreeSet<_> = ids.into_iter().collect();
    Some(unique.into_iter().map(str::to_owned).collect())
}

pub(crate) struct QuoteProjection {
    pub body: String,
    pub target: String,
    pub excerpt: Option<serde_json::Value>,
    pub forward_ref: Option<serde_json::Value>,
}

/// Names and IDs in received quote XML never authorize cross-thread lookups.
/// With a same-thread binding, retain a small, inert excerpt from the parent.
pub(crate) fn quote(message: &AddMessage, account: &str) -> Option<QuoteProjection> {
    if message.message_type != 49 {
        return None;
    }
    let doc = message_xml(message, account)?;
    let (body, target_id, kind, reference, from) = quote_fields(&doc, message, account)?;
    let mut excerpt = from.as_deref().and_then(|from| {
        if message.from == account || message.to == account {
            quote_excerpt(reference, kind, from)
        } else {
            None
        }
    });
    if let (Some(view), Some(from)) = (&mut excerpt, from.as_deref()) {
        if let Some(content) = quote_content(reference, from) {
            match kind {
                3 => {
                    if let Some(offer) = crate::pictures::embedded_offer(&message.raw, &content) {
                        view["image"] = offer;
                    }
                }
                47 | 49 if view["kind"] == "sticker" => {
                    if let Some(offer) =
                        crate::stickers::embedded_offer(&message.raw, &content, kind)
                    {
                        view["sticker"] = offer;
                    }
                }
                _ => {}
            }
        }
    }
    let forward_ref = (|| {
        let from = from.as_deref()?;
        let content = quote_content(reference, from)?;
        if kind == 49 {
            let doc = bounded_xml(&content)?;
            let app = link_app(doc.root_element())?;
            // Private, payment, system and forward-disabled cards cannot reappear via a quote.
            if !matches!(
                checked_app_type(app)?,
                1 | SUBTYPE_MUSIC | 4 | 5 | 6 | 8 | 19 | 24 | 33 | 36 | CHANNELS_POST | 57 | 63
            ) {
                return None;
            }
        }
        if content.contains("XME1:") || content.contains(".xmepriv") {
            return None;
        }
        let display_name = field(reference, "displayname").unwrap_or_default();
        if display_name.len() > 256
            || display_name.chars().any(char::is_control)
            || excerpt.is_none()
        {
            return None;
        }
        // Store only provenance, not a second copy of the quoted content. Use
        // the retained, read-authorized excerpt at the time the user confirms.
        Some(serde_json::json!({"id":target_id,"type":kind,"name":display_name}))
    })();
    Some(QuoteProjection {
        forward_ref,
        body,
        target: target_id,
        excerpt,
    })
}

type QuoteFields<'a, 'i> = (String, String, u32, Node<'a, 'i>, Option<String>);

fn quote_fields<'a, 'i>(
    doc: &'a Document<'i>,
    message: &AddMessage,
    account: &str,
) -> Option<QuoteFields<'a, 'i>> {
    let root = doc.root_element();
    if root.tag_name().name() != "msg" || root.tag_name().namespace().is_some() {
        return None;
    }
    let app = child(root, "appmsg")?;
    if field(app, "type")?.trim() != "57" {
        return None;
    }
    let body = field(app, "title")?;
    if body.trim().is_empty() || body.len() > 16 * 1024 || body.contains('\0') {
        return None;
    }
    let reference = child(app, "refermsg")?;
    let kind = field(reference, "type")?.trim().parse::<u32>().ok()?;
    if kind == 0 {
        return None;
    }
    let target_id = id(&field(reference, "svrid")?)?;
    if message.server_message_id.as_deref() == Some(&target_id) {
        return None;
    }

    let from_nodes: Vec<_> = reference
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == "fromusr")
        .collect();
    let from = if !from_nodes.is_empty() {
        let from = field(reference, "fromusr")?;
        if from != account && from != message.peer {
            return None;
        }
        Some(from)
    } else {
        None
    };
    Some((body, target_id, kind, reference, from))
}

/// Derive media only from the authenticated parent, never another message,
/// an unbound quote, or a client-supplied XML fragment.
pub(crate) fn quoted_media_content(
    message: &AddMessage,
    account: &str,
    expected_kind: u32,
) -> Option<String> {
    if message.message_type != 49
        || (message.from != account && message.to != account)
        || message.raw.len() > crate::pictures::MAX_PACKET
        || message.server_message_id.is_none()
    {
        return None;
    }
    let doc = message_xml(message, account)?;
    let (_, _, kind, reference, from) = quote_fields(&doc, message, account)?;
    if kind != expected_kind {
        return None;
    }
    quote_content(reference, &from?)
}

fn quote_content(reference: Node<'_, '_>, from: &str) -> Option<String> {
    let raw = field(reference, "content")?;
    let sender = if wechat_ext_compat::peer_identity::is_group_peer(from) {
        field(reference, "chatusr").filter(|name| crate::text_send::member_identity(name))
    } else {
        Some(from.to_owned())
    };
    if let Some(content) = sender
        .as_ref()
        .and_then(|id| raw.strip_prefix(id)?.strip_prefix(":\n"))
    {
        return Some(content.to_owned());
    }
    Some(raw)
}

fn quote_excerpt(reference: Node<'_, '_>, kind: u32, from: &str) -> Option<serde_json::Value> {
    let content = quote_content(reference, from)?;
    let mut link = None;
    let (label, text) = match kind {
        1 => ("text", Some(content.clone())),
        3 | 47 => {
            let inner = bounded_xml(&content)?;
            let root = inner.root_element();
            if root.tag_name().name() != "msg" || root.tag_name().namespace().is_some() {
                return None;
            }
            let (tag, label) = if kind == 3 {
                ("img", "image")
            } else {
                ("emoji", "sticker")
            };
            child(root, tag)?;
            (label, None)
        }
        42 | 66 | 67 => {
            let card = wechat_ext_compat::message_cards::parse_shared_contact(&content)?;
            ("contact", card.nickname)
        }
        48 => {
            let pin = wechat_protocol::location::parse_static_location(&content)?;
            ("location", pin.name.or(pin.address))
        }
        49 => {
            let inner = bounded_xml(&content)?;
            let app = link_app(inner.root_element())?;
            let subtype = field(app, "type")?.trim().parse::<u32>().ok()?;
            let (label, text) = match subtype {
                1 | 57 | 74 => ("text", field(app, "title")),
                SUBTYPE_MUSIC | 4 | 5 | SUBTYPE_MUSIC_VIDEO => {
                    link = web_link_view(app, None, subtype, true, None);
                    ("link", field(app, "title").or_else(|| field(app, "des")))
                }
                6 => ("file", field(app, "title")),
                8 => ("sticker", None),
                19 => (
                    "forwarded",
                    field(app, "title").or_else(|| field(app, "des")),
                ),
                CHANNELS_POST => ("channels", field(child(app, "finderFeed")?, "desc")),
                87 => ("text", field(app, "textannouncement")),
                _ => return None,
            };
            (label, text)
        }
        _ => return None,
    };
    let text = text
        .as_deref()
        .map(str::trim)
        .filter(|value| safe_link_text(value, 16 * 1024) && !value.contains(['<', '>']));
    if label == "text" && text.is_none() {
        return None;
    }
    let clipped = text.map(|value| {
        let mut end = value.len().min(1024);
        while !value.is_char_boundary(end) {
            end -= 1;
        }
        &value[..end]
    });
    let mut view = serde_json::json!({
        "kind": label,
        "text": clipped,
        "truncated": text.zip(clipped).is_some_and(|(full, shown)| full.len() > shown.len()),
    });
    if label == "text" {
        if let Some(partial) = parse_partial_quote_from_reference(reference) {
            if let Some(resolved) = partial.resolve(&content) {
                view["partialText"] = serde_json::json!(resolved.text);
                view["partialTruncatedBefore"] = serde_json::json!(resolved.truncated_before);
                view["partialTruncatedAfter"] = serde_json::json!(resolved.truncated_after);
            }
        }
    }
    if let Some(link) = link {
        view["link"] = link;
    }
    Some(view)
}

fn escape_xml_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
    }
    out
}

fn parse_partial_quote_from_reference(
    reference: Node<'_, '_>,
) -> Option<wechat_protocol::quote_send::PartialQuoteText> {
    let node = child(reference, "partialtext")?;
    let start = field(node, "start")?;
    let end = field(node, "end")?;
    let start_index = field(node, "startindex")?;
    let end_index = field(node, "endindex")?;
    let quote_md5 = field(node, "quotemd5")?;
    let xml = format!(
        "<partialtext><start>{}</start><end>{}</end><startindex>{}</startindex><endindex>{}</endindex><quotemd5>{}</quotemd5></partialtext>",
        escape_xml_text(&start),
        escape_xml_text(&end),
        escape_xml_text(&start_index),
        escape_xml_text(&end_index),
        escape_xml_text(&quote_md5),
    );
    wechat_protocol::quote_send::PartialQuoteText::parse_xml(&xml)
}

/// Hand the complete, already scoped document to the upstream reader.
/// Only older iOS envelopes omit the outer msg element.
fn channels_card(doc: &Document<'_>) -> Option<ChannelsPostCard> {
    let root = doc.root_element();
    if root.tag_name().name() == "appmsg" && root.tag_name().namespace().is_none() {
        let app = doc.input_text().get(root.range())?;
        parse_channels_post_card(&format!("<msg>{app}</msg>"))
    } else {
        parse_channels_post_card(doc.input_text())
    }
}

/// An app message may display metadata but never fetch the URL or thumbnail.
pub(crate) fn channels_post(
    message: &AddMessage,
    account: &str,
) -> Option<wechat_protocol::ChannelsPost> {
    if message.message_type != 49 {
        return None;
    }
    channels_card(&message_xml(message, account)?)?.video
}

pub(crate) fn cover_sources(finder: Node<'_, '_>) -> Vec<String> {
    let Some(media) = child(finder, "mediaList").and_then(|list| child(list, "media")) else {
        return vec![];
    };
    ["coverUrl", "thumbUrl"]
        .into_iter()
        .filter_map(|name| {
            let raw = field(media, name)?;
            let url = wechat_protocol::media::validate_link_thumbnail_url(raw.trim()).ok()?;
            (url.scheme() == "https").then(|| url.to_string())
        })
        .collect()
}

pub(crate) fn channels_cover_sources(message: &AddMessage, account: &str) -> Option<Vec<String>> {
    let doc = message_xml(message, account)?;
    let app = link_app(doc.root_element())?;
    if message.message_type != 49
        || !matches!(field(app, "type")?.trim().parse::<u32>().ok()?, 51 | 71 | 106 | 129)
    {
        return None;
    }
    Some(cover_sources(child(app, "finderFeed")?))
}

pub(super) fn link_app<'a, 'b>(root: roxmltree::Node<'a, 'b>) -> Option<roxmltree::Node<'a, 'b>> {
    if root.tag_name().namespace().is_some() {
        return None;
    }
    match root.tag_name().name() {
        "msg" => child(root, "appmsg"),
        "appmsg" => Some(root),
        _ => None,
    }
}

fn card_text(node: Node<'_, '_>, name: &str, limit: usize) -> Option<String> {
    let value = field(node, name)?;
    let value = value.trim();
    safe_link_text(value, limit).then(|| value.to_owned())
}

fn readonly_card_text(node: Node<'_, '_>, name: &str, limit: usize) -> Option<String> {
    let text = card_text(node, name, limit)?;
    (!text.contains(['<', '>']) && !has_notice_url(&text))
        .then(|| text.split_whitespace().collect::<Vec<_>>().join(" "))
}

fn readonly_card_summary(
    label: &str,
    values: impl IntoIterator<Item = Option<String>>,
) -> Option<String> {
    let mut lines = vec![label.to_owned()];
    for text in values.into_iter().flatten() {
        if !lines.contains(&text) {
            lines.push(text);
        }
    }
    (lines.len() > 1).then(|| lines.join("\n"))
}

pub(crate) fn group_note(
    message: &AddMessage,
    account: &str,
) -> Option<(String, serde_json::Value)> {
    if message.message_type != 49 {
        return None;
    }
    let doc = message_xml(message, account)?;
    let app = link_app(doc.root_element())?;
    if field(app, "type")?.trim() != "53" {
        return None;
    }
    let raw_title = field(app, "title");
    let summary = wechat_ext_compat::group_notes::summarize_group_note(app, raw_title.as_deref())?;
    let body = raw_title
        .filter(|t| !t.trim().is_empty())
        .unwrap_or_else(|| {
            let title = summary.title.as_deref().unwrap_or("接龙");
            let entries: Vec<&str> = summary.entries.iter().map(|e| e.text.as_str()).collect();
            wechat_ext_compat::group_notes::render_group_note_title(
                title,
                summary.format.as_deref(),
                entries,
                summary.extra.as_deref(),
            )
        });
    let value = serde_json::to_value(&summary).ok()?;
    Some((body, value))
}

/// Only describe the original chat record. An expiry control, the device
/// clock, or a URL in the message cannot update a payment from this projection.
fn readonly_payment(
    app: Node<'_, '_>,
    subtype: i32,
    message: &AddMessage,
    account: &str,
) -> Option<String> {
    let pay = child(app, "wcpayinfo")?;
    match subtype {
        2000 => {
            let status = match field(pay, "paysubtype")?.trim().parse::<i32>().ok()? {
                0 | 1 | 7 => "等待收款",
                2 => "已过期",
                3 => "已收款",
                4 => "已拒收",
                5 => "已收款（延迟到账）",
                _ => return None,
            };
            let payer = non_empty_field(pay, "payer_username");
            let receiver = non_empty_field(pay, "receiver_username");
            let party_bound = !group(&message.peer)
                && match (payer.as_deref(), receiver.as_deref()) {
                    (Some(a), Some(b)) => direct_payment_parties(a, b, account, &message.peer),
                    _ => true,
                };
            let amount = readonly_card_text(pay, "feedesc", 64);
            Some(if party_bound {
                match amount {
                    Some(amount) => format!("转账 {amount}\n原消息状态：{status}"),
                    None => format!("转账消息\n原消息状态：{status}"),
                }
            } else {
                "转账消息".into()
            })
        }
        2001 => match field(pay, "sceneid")?.trim().parse::<i32>().ok()? {
            1001 => Some("群收款消息".into()),
            1002..=1005 => Some("红包消息".into()),
            _ => None,
        },
        _ => None,
    }
}

fn non_empty_field(node: Node<'_, '_>, name: &str) -> Option<String> {
    field(node, name)
        .map(|v| v.trim().to_owned())
        .filter(|v| !v.is_empty())
}

/// Real direct transfers often leave both party tags empty.
fn direct_parties_ok(
    pay: Node<'_, '_>,
    account: &str,
    peer: &str,
) -> (bool, Option<String>, Option<String>) {
    let payer = non_empty_field(pay, "payer_username");
    let receiver = non_empty_field(pay, "receiver_username");
    let ok = group(peer)
        || match (payer.as_deref(), receiver.as_deref()) {
            (Some(p), Some(r)) => direct_payment_parties(p, r, account, peer),
            _ => true,
        };
    (ok, payer, receiver)
}

fn payment_identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 256
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b))
}

fn payment_fingerprint(
    account: &str,
    thread: &str,
    kind: &str,
    identifier: &str,
) -> Option<String> {
    if !payment_identifier(identifier) {
        return None;
    }
    let mut hash = Sha256::new();
    hash.update(b"LiteTalk payment projection v1");
    for part in [account, thread, kind, identifier] {
        hash.update((part.len() as u64).to_be_bytes());
        hash.update(part.as_bytes());
    }
    Some(format!("{:x}", hash.finalize()))
}

fn payment_evidence_for_thread(
    message: &AddMessage,
    thread: &str,
    key: String,
    kind: &str,
    status: u8,
    receive: Option<u8>,
) -> Option<serde_json::Value> {
    let id = id(message.server_message_id.as_deref()?)?;
    if message.created_at == 0 {
        return None;
    }
    Some(serde_json::json!({
        "thread":thread, "key":key, "sourceID":id, "sequence":message.server_sequence,
        "stamp":message.created_at, "kind":kind, "status":status, "receive":receive
    }))
}

fn payment_evidence(
    message: &AddMessage,
    key: String,
    kind: &str,
    status: u8,
    receive: Option<u8>,
) -> Option<serde_json::Value> {
    payment_evidence_for_thread(message, &message.peer, key, kind, status, receive)
}

fn direct_payment_parties(payer: &str, receiver: &str, account: &str, peer: &str) -> bool {
    (payer == account && receiver == peer) || (payer == peer && receiver == account)
}

/// Tags for accepted chat records. Signed links and raw payment identifiers
/// are never projected to Swift or used to make a request.
pub(crate) fn payment_binding(
    message: &AddMessage,
    account: &str,
    subtype: u32,
) -> Option<(&'static str, String, Option<serde_json::Value>)> {
    let doc = message_xml(message, account)?;
    let app = link_app(doc.root_element())?;
    let pay = child(app, "wcpayinfo")?;
    let tag = |kind, value, update| Some((kind, value, update));
    match subtype {
        2000 => {
            if !direct_parties_ok(pay, account, &message.peer).0 {
                return None;
            }
            let key = payment_fingerprint(
                account,
                &message.peer,
                "transfer",
                non_empty_field(pay, "transferid")?.as_str(),
            )?;
            let update = match field(pay, "paysubtype")?.trim().parse::<u8>().ok()? {
                state @ 2..=6 => payment_evidence(message, key.clone(), "transfer", state, None),
                _ => None,
            };
            tag("paymentKey", key, update)
        }
        2001 => match field(pay, "sceneid")?.trim().parse::<u32>().ok()? {
            1001 => {
                let aa = child(pay, "newaa").or_else(|| child(app, "newaa"));
                if let Some(bill_no) = aa
                    .and_then(|node| non_empty_field(node, "billno"))
                    .or_else(|| non_empty_field(pay, "billno"))
                    .or_else(|| {
                        field(pay, "nativeurl")
                            .and_then(|u| reqwest::Url::parse(u.trim()).ok())
                            .and_then(|u| {
                                u.query_pairs()
                                    .find(|(k, _)| k == "billno")
                                    .map(|(_, v)| v.into_owned())
                            })
                            .filter(|v| !v.is_empty())
                    })
                {
                    if let Some(key) = payment_fingerprint(account, &message.peer, "groupAA", &bill_no) {
                        return tag("paymentKey", key, None);
                    }
                }
                let role = if message.outgoing {
                    "creator"
                } else {
                    let aa = aa?;
                    let mut listed = false;
                    let mut own = false;
                    for name in ["payerlist", "customize_payerlist"] {
                        if let Some(list) = field(aa, name).filter(|value| value.len() <= 16_384) {
                            for entry in list.split([',', ';', '\n']) {
                                let party = entry
                                    .split_once(':')
                                    .map_or(entry, |(party, _)| party)
                                    .trim();
                                if wechat_protocol::ordinary_identity(party).is_ok() {
                                    listed = true;
                                    own |= party == account;
                                }
                            }
                        }
                    }
                    if own {
                        "payer"
                    } else if listed {
                        "notInvolved"
                    } else {
                        return None;
                    }
                };
                tag("paymentRole", role.into(), None)
            }
            1002..=1005 => {
                let (identifier, _) = red_packet_ids(field(pay, "nativeurl")?.trim())?;
                let key = payment_fingerprint(account, &message.peer, "redPacket", &identifier)?;
                tag("paymentKey", key, None)
            }
            _ => None,
        },
        _ => None,
    }
}

pub(crate) fn payment_card(
    message: &AddMessage,
    account: &str,
    subtype: u32,
) -> Option<serde_json::Value> {
    use base64::{engine::general_purpose::STANDARD, Engine};
    let doc = message_xml(message, account)?;
    let app = link_app(doc.root_element())?;
    let pay = child(app, "wcpayinfo")?;
    let packet = (!message.raw.is_empty() && message.raw.len() <= crate::pictures::MAX_PACKET)
        .then(|| STANDARD.encode(&message.raw));
    let clean = |node: Node<'_, '_>, name: &str, max: usize| readonly_card_text(node, name, max);
    let ts = |name: &str| {
        field(pay, name)
            .and_then(|v| v.trim().parse::<u64>().ok())
            .filter(|&v| v > 0)
    };
    match subtype {
        2000 => {
            let (valid, payer, receiver) = direct_parties_ok(pay, account, &message.peer);
            if !valid {
                return None;
            }
            // A group member can see other people's transfers. An incomplete
            // group card must not become an obligation of this account.
            let direction = match (payer.as_deref(), receiver.as_deref()) {
                (Some(p), Some(r)) if p == account && r != account => "sent",
                (Some(p), Some(r)) if r == account && p != account => "received",
                (None, None) if !group(&message.peer) => {
                    if message.outgoing {
                        "sent"
                    } else {
                        "received"
                    }
                }
                _ => "unknown",
            };
            let initial_status = field(pay, "paysubtype")
                .and_then(|v| v.trim().parse::<u8>().ok())
                .unwrap_or(1);
            let amount_text = clean(pay, "feedesc", 64);
            let title = clean(pay, "pay_memo", 256).or_else(|| {
                if message.outgoing {
                    clean(pay, "sendertitle", 256)
                } else {
                    clean(pay, "receivertitle", 256)
                }
            });
            let subtitle = if message.outgoing {
                clean(pay, "senderdes", 256).or_else(|| Some("你发起了一笔转账".into()))
            } else {
                clean(pay, "receiverdes", 256).or_else(|| Some("请收款".into()))
            };
            Some(serde_json::json!({
                "kind": "transfer",
                "amountText": amount_text,
                "title": title,
                "subtitle": subtitle,
                "initialStatus": initial_status,
                "transferDirection": direction,
                "beginTime": ts("begintransfertime"),
                "invalidTime": ts("invalidtime"),
                "protectedPacket": packet,
            }))
        }
        2001 => match field(pay, "sceneid")?.trim().parse::<u32>().ok()? {
            1001 => {
                let aa = child(pay, "newaa").or_else(|| child(app, "newaa"));
                let mut payer_count = 0usize;
                let mut own = false;
                if let Some(aa) = aa {
                    for name in ["payerlist", "customize_payerlist"] {
                        if let Some(list) = field(aa, name).filter(|v| v.len() <= 16_384) {
                            for entry in list.split([',', ';', '\n']) {
                                let party = entry.split_once(':').map_or(entry, |(p, _)| p).trim();
                                if !party.is_empty() && party.len() <= 256 {
                                    payer_count += 1;
                                    own |= party == account;
                                }
                            }
                        }
                    }
                }
                let role = if message.outgoing {
                    "creator"
                } else if own {
                    "payer"
                } else {
                    "notInvolved"
                };
                let title = clean(app, "title", 256)
                    .or_else(|| clean(pay, "sendertitle", 256))
                    .or_else(|| clean(pay, "receivertitle", 256));
                let subtitle =
                    clean(pay, "scenetext", 256).or_else(|| clean(pay, "senderdes", 256));
                Some(serde_json::json!({
                    "kind": "groupAA",
                    "title": title,
                    "subtitle": subtitle,
                    "groupAARole": role,
                    "payerCount": payer_count,
                    "invalidTime": ts("invalidtime"),
                    "protectedPacket": packet,
                }))
            }
            1002..=1005 => {
                let title = if message.outgoing {
                    clean(pay, "sendertitle", 256).or_else(|| clean(pay, "receivertitle", 256))
                } else {
                    clean(pay, "receivertitle", 256).or_else(|| clean(pay, "sendertitle", 256))
                };
                let subtitle = clean(pay, "scenetext", 256).or_else(|| {
                    if message.outgoing {
                        clean(pay, "senderdes", 256)
                    } else {
                        clean(pay, "receiverdes", 256)
                    }
                });
                let exclusive_receiver = non_empty_field(pay, "exclusive_recv_username");
                Some(serde_json::json!({
                    "kind": "redPacket",
                    "title": title,
                    "subtitle": subtitle,
                    "invalidTime": ts("invalidtime"),
                    "protectedPacket": packet,
                    "exclusiveReceiver": exclusive_receiver,
                }))
            }
            _ => None,
        },
        _ => None,
    }
}

fn red_packet_ids(native_url: &str) -> Option<(String, Option<String>)> {
    let parsed = reqwest::Url::parse(native_url).ok()?;
    if native_url.len() > 4096
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.scheme() != "wxpay"
        || parsed.host_str().is_none()
        || parsed.fragment().is_some()
    {
        return None;
    }
    let mut send_id = None;
    let mut channel_id = None;
    for (key, value) in parsed.query_pairs() {
        let slot = match key.as_ref() {
            "sendid" => &mut send_id,
            "channelid" => &mut channel_id,
            _ => continue,
        };
        if slot.is_some() || value.is_empty() {
            return None;
        }
        *slot = Some(value.into_owned());
    }
    Some((send_id?, channel_id))
}

pub(crate) fn extract_red_packet_params(
    packet: &[u8],
    account: &str,
    peer: &str,
    msg_id: &str,
) -> Option<(String, String, String, String)> {
    let msg = wechat_protocol::wire::decode_add_message(packet, account).ok()?;
    if msg.peer != peer
        || msg.server_message_id.as_deref() != Some(msg_id)
        || msg.message_type != 49
    {
        return None;
    }
    let doc = message_xml(&msg, account)?;
    let app = link_app(doc.root_element())?;
    if field(app, "type")?.trim() != "2001" {
        return None;
    }
    let pay = child(app, "wcpayinfo")?;
    let scene: u32 = field(pay, "sceneid")?.trim().parse().ok()?;
    // Like upstream, other scenes remain display-only, never actionable.
    if scene != 1002 || msg_id.parse::<u64>().ok()? == 0 || peer == account {
        return None;
    }
    let native_url = field(pay, "nativeurl")?.trim().to_owned();
    let (send_id, channel_id) = red_packet_ids(&native_url)?;
    let key = payment_fingerprint(account, peer, "redPacket", &send_id)?;
    Some((send_id, channel_id?, native_url, key))
}

pub(crate) fn extract_transfer_params(
    packet: &[u8],
    account: &str,
    peer: &str,
    msg_id: &str,
) -> Option<(String, String, u64, String, Option<String>, String)> {
    let msg = wechat_protocol::wire::decode_add_message(packet, account).ok()?;
    if msg.peer != peer
        || msg.server_message_id.as_deref() != Some(msg_id)
        || msg.message_type != 49
    {
        return None;
    }
    let doc = message_xml(&msg, account)?;
    let app = link_app(doc.root_element())?;
    if field(app, "type")?.trim() != "2000" {
        return None;
    }
    let pay = child(app, "wcpayinfo")?;
    let (ok, payer, receiver) = direct_parties_ok(pay, account, peer);
    if !ok {
        return None;
    }
    let transfer_id = non_empty_field(pay, "transferid")?;
    let trans_id = non_empty_field(pay, "transcationid")
        .or_else(|| non_empty_field(pay, "transactionid"))
        .unwrap_or_else(|| transfer_id.clone());
    let invalid_time = field(pay, "invalidtime")
        .and_then(|v| v.trim().parse::<u64>().ok())
        .unwrap_or(0);
    let transfer_attach = non_empty_field(pay, "transfer_attach");
    let key = payment_fingerprint(account, peer, "transfer", &transfer_id)?;
    let other_party = match (payer, receiver) {
        (Some(p), Some(r)) => {
            if p == account {
                r
            } else {
                p
            }
        }
        _ if !group(peer) => peer.to_owned(),
        _ => group_sender(&msg, account)
            .map(str::to_owned)
            .unwrap_or_else(|| msg.from.clone()),
    };
    Some((
        trans_id,
        transfer_id,
        invalid_time,
        other_party,
        transfer_attach,
        key,
    ))
}

pub(crate) fn extract_group_aa_params(
    packet: &[u8],
    account: &str,
    peer: &str,
    msg_id: &str,
) -> Option<(String, String, Option<String>, Option<u32>, String)> {
    let msg = wechat_protocol::wire::decode_add_message(packet, account).ok()?;
    if msg.peer != peer
        || msg.server_message_id.as_deref() != Some(msg_id)
        || msg.message_type != 49
    {
        return None;
    }
    let doc = message_xml(&msg, account)?;
    let app = link_app(doc.root_element())?;
    if field(app, "type")?.trim() != "2001" {
        return None;
    }
    let pay = child(app, "wcpayinfo")?;
    if field(pay, "sceneid")?.trim().parse::<u32>().ok()? != 1001 {
        return None;
    }
    let aa = child(pay, "newaa").or_else(|| child(app, "newaa"));
    let mut bill_no = aa
        .and_then(|node| non_empty_field(node, "billno"))
        .or_else(|| non_empty_field(pay, "billno"));
    let mut sign = aa
        .and_then(|node| non_empty_field(node, "sign"))
        .or_else(|| non_empty_field(pay, "sign"));
    let mut ver = aa
        .and_then(|node| field(node, "ver"))
        .or_else(|| field(pay, "ver"))
        .and_then(|v| v.trim().parse::<u32>().ok());
    if let Some(native_url) = field(pay, "nativeurl") {
        if let Ok(parsed) = reqwest::Url::parse(native_url.trim()) {
            for (k, v) in parsed.query_pairs() {
                if v.is_empty() {
                    continue;
                }
                match k.as_ref() {
                    "billno" if bill_no.is_none() => bill_no = Some(v.into_owned()),
                    "sign" if sign.is_none() => sign = Some(v.into_owned()),
                    "ver" if ver.is_none() => ver = v.parse::<u32>().ok(),
                    _ => {}
                }
            }
        }
    }
    let bill_no = bill_no?;
    let key = payment_fingerprint(account, peer, "groupAA", &bill_no)?;
    Some((bill_no, peer.to_owned(), sign, ver, key))
}

fn percent_decode_utf8(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len().min(128 * 1024));
    let mut i = 0;
    while i < bytes.len() && out.len() < 128 * 1024 {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < bytes.len() => {
                let hex_byte = |c: u8| -> Option<u8> {
                    match c {
                        b'0'..=b'9' => Some(c - b'0'),
                        b'a'..=b'f' => Some(c - b'a' + 10),
                        b'A'..=b'F' => Some(c - b'A' + 10),
                        _ => None,
                    }
                };
                if let (Some(hi), Some(lo)) = (hex_byte(bytes[i + 1]), hex_byte(bytes[i + 2])) {
                    out.push((hi << 4) | lo);
                    i += 3;
                } else {
                    out.push(b'%');
                    i += 1;
                }
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn sanitize_payment_notice_text(raw: &str) -> Option<(String, bool)> {
    let has_hongbao_icon = raw.contains("SystemMessages_HongbaoIcon")
        || raw.contains("weixinhongbao")
        || raw.contains("红包");
    let mut plain = String::with_capacity(raw.len().min(4096));
    let mut in_tag = false;
    for ch in raw.chars() {
        if ch == '<' {
            in_tag = true;
            continue;
        }
        if ch == '>' {
            in_tag = false;
            continue;
        }
        if !in_tag {
            plain.push(ch);
        }
    }
    let unescaped = plain
        .replace("&amp;", "&")
        .replace("&lt;", "")
        .replace("&gt;", "")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&nbsp;", " ");
    let mut cleaned = String::with_capacity(unescaped.len());
    let mut prev_space = false;
    for ch in unescaped.chars() {
        if matches!(ch, '<' | '>')
            || (ch.is_control() && !matches!(ch, '\n' | '\r' | '\t'))
            || matches!(ch, '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        {
            continue;
        }
        if ch == ' ' {
            if !prev_space && !cleaned.is_empty() {
                cleaned.push(' ');
            }
            prev_space = true;
        } else {
            prev_space = false;
            cleaned.push(ch);
        }
    }
    let trimmed = cleaned.trim().to_owned();
    if trimmed.is_empty() || trimmed.len() > 16 * 1024 {
        return None;
    }
    Some((trimmed, has_hongbao_icon))
}

fn extract_query_param(raw: &str, key: &str) -> Option<String> {
    let needle = format!("{key}=");
    let start = raw.find(&needle)? + needle.len();
    let rest = &raw[start..];
    let end = rest
        .find(['&', '"', '\'', '<', ' ', '\n', '\r'])
        .unwrap_or(rest.len());
    let val = rest[..end].trim();
    (!val.is_empty() && payment_identifier(val)).then(|| val.to_owned())
}

pub(crate) fn payment_system_notice(
    message: &AddMessage,
    account: &str,
) -> Option<(String, String, u32, Option<serde_json::Value>)> {
    if matches!(message.message_type, 10000 | 11000) {
        if message.peer == account
            || (message.from != account && message.to != account)
            || message.peer.is_empty()
            || message.peer.chars().any(|c| c.is_control() || c.is_whitespace())
        {
            return None;
        }
        let raw = message.content_text.as_deref()?;
        if !raw.contains('<') {
            return None;
        }
        let is_payment = raw.contains("_wc_custom_link_")
            || raw.contains("SystemMessages_HongbaoIcon")
            || raw.contains("weixinhongbao")
            || raw.contains("weixinnewaa")
            || raw.contains("wcpay")
            || raw.contains("remittance")
            || raw.contains("红包")
            || raw.contains("转账")
            || raw.contains("群收款")
            || raw.contains("零钱");
        if !is_payment {
            return None;
        }
        let (mut body, has_hb) = sanitize_payment_notice_text(raw)?;
        if has_hb && !body.starts_with("🧧") {
            body = format!("🧧 {body}");
        }
        let mut update = None;
        let is_self_claim = body.contains("你领取了") || body.contains("You claimed");
        let is_exhausted = body.contains("已被领完") || body.contains("已领完");
        let is_direct_peer_claim = !group(&message.peer)
            && (body.contains("领取了你的红包")
                || body.contains("领取了你的")
                || body.contains("claimed your Red Packet"));
        if raw.contains("weixinhongbao") || raw.contains("sendid=") {
            if let Some(send_id) = extract_query_param(raw, "sendid")
                .or_else(|| extract_query_param(&percent_decode_utf8(raw), "sendid"))
            {
                if let Some(key) = payment_fingerprint(account, &message.peer, "redPacket", &send_id) {
                    let received = if is_self_claim { 2 } else { 0 };
                    if is_exhausted {
                        update = payment_evidence(message, key, "redPacket", 4, Some(received));
                    } else if is_direct_peer_claim {
                        update = payment_evidence(message, key, "redPacket", 4, Some(0));
                    } else if is_self_claim {
                        update = payment_evidence(message, key, "redPacket", 3, Some(2));
                    }
                }
            }
        } else if raw.contains("weixinnewaa") || raw.contains("billno=") {
            if let Some(bill_no) = extract_query_param(raw, "billno") {
                if let Some(key) = payment_fingerprint(account, &message.peer, "groupAA", &bill_no) {
                    if body.contains("已收齐") {
                        update = payment_evidence(message, key, "groupAA", 2, None);
                    } else if body.contains("已停止") || body.contains("已关闭") {
                        update = payment_evidence(message, key, "groupAA", 3, None);
                    } else if body.contains("已过期") {
                        update = payment_evidence(message, key, "groupAA", 4, None);
                    } else if body.starts_with("你已向") || body.contains("你已完成") {
                        update = payment_evidence(message, key, "groupAA", 1, Some(2));
                    }
                }
            }
        }
        return Some((message.peer.clone(), body, 10_000, update));
    }

    if message.message_type == 10002 {
        if message.peer == account || message.outgoing || message.to != account {
            return None;
        }
        let doc = message_xml(message, account)?;
        let root = doc.root_element();
        if root.tag_name().name() != "sysmsg" || root.attribute("type") != Some("paymsg") {
            return None;
        }
        let pay = child(root, "paymsg")?;
        let pay_type = field(pay, "PayMsgType")?.trim().parse::<u32>().ok()?;
        if !matches!(pay_type, 14 | 19 | 21) {
            return None;
        }
        let encoded = field(pay, "appmsgcontent")?;
        let decoded = percent_decode_utf8(encoded.trim());
        let target_thread = non_empty_field(pay, "tousername")
            .filter(|t| t != account && !t.chars().any(|c| c.is_whitespace() || c.is_control()))
            .unwrap_or_else(|| message.peer.clone());

        let (mut body, has_hb) = if let Some(inner_doc) = bounded_xml(&decoded) {
            if let Some(app) = link_app(inner_doc.root_element()) {
                let info = child(app, "wcpayinfo");
                let text = info
                    .and_then(|n| non_empty_field(n, "receivertitle").or_else(|| non_empty_field(n, "des")))
                    .or_else(|| non_empty_field(app, "des"))
                    .or_else(|| non_empty_field(app, "title"))?;
                sanitize_payment_notice_text(&text)?
            } else {
                sanitize_payment_notice_text(&decoded)?
            }
        } else {
            sanitize_payment_notice_text(&decoded)?
        };
        if pay_type == 14 && (has_hb || !body.starts_with("🧧")) {
            body = format!("🧧 {body}");
        }
        let mut update = None;
        let is_self_claim = body.contains("你领取了") || body.contains("You claimed");
        let is_exhausted = body.contains("已被领完") || body.contains("已领完");
        let is_direct_peer_claim = !group(&target_thread)
            && (body.contains("领取了你的红包")
                || body.contains("领取了你的")
                || body.contains("claimed your Red Packet"));
        if pay_type == 14 {
            if let Some(send_id) = extract_query_param(&decoded, "sendid") {
                if let Some(key) = payment_fingerprint(account, &target_thread, "redPacket", &send_id) {
                    let received = if is_self_claim { 2 } else { 0 };
                    if is_exhausted {
                        update = payment_evidence_for_thread(
                            message,
                            &target_thread,
                            key,
                            "redPacket",
                            4,
                            Some(received),
                        );
                    } else if is_direct_peer_claim {
                        update = payment_evidence_for_thread(
                            message,
                            &target_thread,
                            key,
                            "redPacket",
                            4,
                            Some(0),
                        );
                    } else if is_self_claim {
                        update = payment_evidence_for_thread(
                            message,
                            &target_thread,
                            key,
                            "redPacket",
                            3,
                            Some(2),
                        );
                    }
                }
            }
        } else if let Some(bill_no) = extract_query_param(&decoded, "billno") {
            if let Some(key) = payment_fingerprint(account, &target_thread, "groupAA", &bill_no) {
                if body.contains("已收齐") {
                    update = payment_evidence(message, key, "groupAA", 2, None);
                } else if body.contains("已停止") || body.contains("已关闭") {
                    update = payment_evidence(message, key, "groupAA", 3, None);
                }
            }
        }
        return Some((target_thread, body, 10_000, update));
    }
    None
}

pub(crate) fn payment_update(message: &AddMessage, account: &str) -> Option<serde_json::Value> {
    if message.message_type != 10002
        || message.peer == account
        || message.peer.is_empty()
        || message.outgoing
        || message.from != message.peer
        || message.to != account
        || message
            .peer
            .chars()
            .any(|c| c.is_whitespace() || c.is_control())
    {
        return None;
    }
    let doc = message_xml(message, account)?;
    let root = doc.root_element();
    if root.tag_name().name() != "sysmsg"
        || root.tag_name().namespace().is_some()
        || root.attribute("type") != Some("paymsg")
    {
        return None;
    }
    let pay = child(root, "paymsg")?;
    let number = |name| field(pay, name)?.trim().parse::<u8>().ok();
    match number("PayMsgType")? {
        kind @ (25 | 45) if !group(&message.peer) => {
            let from = field(pay, "fromusername")?;
            let to = field(pay, "tousername");
            if (kind == 45 && number("transfer_msg_type")? != 0)
                || !to.as_ref().map_or(from == message.peer, |to| {
                    direct_payment_parties(&from, to, account, &message.peer)
                })
            {
                return None;
            }
            let key = payment_fingerprint(
                account,
                &message.peer,
                "transfer",
                field(pay, "transferid")?.trim(),
            )?;
            let state = number("paysubtype").filter(|s| (2..=6).contains(s)).unwrap_or(2);
            payment_evidence(message, key, "transfer", state, None)
        }
        15 | 22 if !group(&message.peer) => {
            let from = field(pay, "fromusername")?;
            let to = field(pay, "tousername");
            if !to.as_ref().map_or(from == message.peer, |to| {
                direct_payment_parties(&from, to, account, &message.peer)
            }) {
                return None;
            }
            let decoded = percent_decode_utf8(field(pay, "appmsgcontent")?.trim());
            let inner_doc = bounded_xml(&decoded)?;
            let app = link_app(inner_doc.root_element())?;
            let info = child(app, "wcpayinfo")?;
            let transfer_id = non_empty_field(info, "transferid")?;
            let state = field(info, "paysubtype")?.trim().parse::<u8>().ok()?;
            if !(2..=6).contains(&state) {
                return None;
            }
            let key = payment_fingerprint(account, &message.peer, "transfer", &transfer_id)?;
            payment_evidence(message, key, "transfer", state, None)
        }
        18 => {
            let decoded = percent_decode_utf8(field(pay, "appmsgcontent")?.trim());
            let inner_doc = bounded_xml(&decoded)?;
            let app = link_app(inner_doc.root_element())?;
            let info = child(app, "wcpayinfo")?;
            let aa = child(info, "newaa").or_else(|| child(app, "newaa"))?;
            let bill_no = non_empty_field(aa, "billno")?;
            let state = field(aa, "state")
                .or_else(|| field(aa, "aastate"))
                .and_then(|s| s.trim().parse::<u8>().ok())
                .filter(|s| (1..=4).contains(s))?;
            let key = payment_fingerprint(account, &message.peer, "groupAA", &bill_no)?;
            payment_evidence(message, key, "groupAA", state, None)
        }
        70 => {
            number("HbType")?;
            let raw_state = number("HbStatus")?;
            let receive = number("ReceiveStatus")?;
            if raw_state < 2 || raw_state > 6 || (raw_state == 2 && receive != 2) || receive > 2 {
                return None;
            }
            let state = if raw_state == 2 { 3 } else { raw_state };
            let key = payment_fingerprint(
                account,
                &message.peer,
                "redPacket",
                field(pay, "SendId")?.trim(),
            )?;
            payment_evidence(message, key, "redPacket", state, Some(receive))
        }
        _ => None,
    }
}

/// Only a validated chat app-message envelope can produce a summary or
/// placeholder. Do not classify unread, recall or other sync controls here.
fn push_rich_card_summary(
    label: &str,
    parts: impl IntoIterator<Item = Option<String>>,
) -> Option<String> {
    let mut lines = vec![label.to_owned()];
    for part in parts {
        if let Some(p) = part.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty()) {
            if !lines.iter().any(|existing| existing == &p) {
                lines.push(p);
            }
        }
    }
    Some(lines.join("\n"))
}

pub(crate) fn application_preview(
    message: &AddMessage,
    account: &str,
) -> Option<(u32, Option<String>)> {
    if message.message_type != 49
        || message.peer == account
        || (message.from != account && message.to != account)
        || message.peer.is_empty()
        || message.peer.len() > 512
        || message
            .peer
            .chars()
            .any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    let doc = message_xml(message, account)?;
    let app = link_app(doc.root_element())?;
    let subtype = field(app, "type")?.trim().parse::<i32>().ok()?;
    if subtype <= 0 {
        return None;
    }
    let text = |name| card_text(app, name, 16 * 1024);
    let summary = match subtype {
        1 => text("title"),
        10 | 13 => push_rich_card_summary(
            "商品分享",
            [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 1024)],
        ),
        15 => push_rich_card_summary(
            "表情专辑",
            [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 1024)],
        ),
        16 => push_rich_card_summary(
            "微信卡券",
            [
                readonly_card_text(app, "title", 512),
                readonly_card_text(app, "sourcedisplayname", 256),
            ],
        ),
        17 => text("title").map(|text| format!("实时位置共享\n{text}")),
        21 => werun_rank_summary(app, account),
        24 => readonly_card_summary(
            "笔记",
            [
                readonly_card_text(app, "title", 512),
                readonly_card_text(app, "des", 1024),
            ],
        ),
        33 | 36 | 44 | 46 | 48 => child(app, "weappinfo").and_then(|info| {
            readonly_card_summary(
                "小程序",
                [
                    readonly_card_text(app, "title", 512),
                    readonly_card_text(app, "sourcedisplayname", 256)
                        .or_else(|| readonly_card_text(info, "sourcedisplayname", 256)),
                    readonly_card_text(app, "des", 1024),
                ],
            )
        }),
        34 => child(app, "giftcard_info")
            .and_then(|gc| {
                push_rich_card_summary(
                    "微信礼品卡",
                    [
                        readonly_card_text(gc, "app_name", 256)
                            .or_else(|| readonly_card_text(app, "title", 512)),
                        readonly_card_text(gc, "send_digest", 512)
                            .or_else(|| readonly_card_text(gc, "recv_digest", 512))
                            .or_else(|| readonly_card_text(app, "des", 1024)),
                    ],
                )
            })
            .or_else(|| {
                push_rich_card_summary(
                    "微信礼品卡",
                    [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 1024)],
                )
            }),
        59 | 72 => child(app, "finderTopic")
            .and_then(|tp| {
                push_rich_card_summary(
                    "视频号话题",
                    [
                        readonly_card_text(tp, "topic", 512)
                            .or_else(|| readonly_card_text(app, "title", 512)),
                        readonly_card_text(tp, "desc", 512),
                    ],
                )
            })
            .or_else(|| {
                push_rich_card_summary(
                    "视频号话题",
                    [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 512)],
                )
            }),
        63 | 77 | 88 | 89 | 95 => child(app, "finderLive").and_then(|live| {
            push_rich_card_summary(
                "视频号直播",
                [
                    readonly_card_text(live, "desc", 512)
                        .or_else(|| readonly_card_text(app, "title", 512)),
                    readonly_card_text(live, "nickname", 256)
                        .or_else(|| readonly_card_text(live, "bizNickname", 256)),
                ],
            )
        }),
        73 => push_rich_card_summary(
            "视频号专栏",
            [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 512)],
        ),
        74 => text("title").map(|text| format!("文件上传通知\n{text}")),
        82 => child(app, "finderLiveProductShare")
            .and_then(|prod| {
                push_rich_card_summary(
                    "微信小店",
                    [
                        readonly_card_text(prod, "productTitle", 512)
                            .or_else(|| readonly_card_text(app, "title", 512)),
                        readonly_card_text(prod, "sellingPriceWording", 128)
                            .or_else(|| readonly_card_text(prod, "sellingPrice", 128)),
                    ],
                )
            })
            .or_else(|| {
                push_rich_card_summary(
                    "微信小店",
                    [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 512)],
                )
            }),
        87 => text("textannouncement").map(|text| format!("群公告\n{text}")),
        92 => {
            let ting = child(app, "tingListenItem");
            push_rich_card_summary(
                "听一听 · 音乐",
                [
                    ting.and_then(|n| readonly_card_text(n, "title", 512))
                        .or_else(|| readonly_card_text(app, "title", 512)),
                    ting.and_then(|n| readonly_card_text(n, "author", 256))
                        .or_else(|| readonly_card_text(app, "des", 512)),
                ],
            )
        }
        93 => push_rich_card_summary(
            "听一听 · 歌单",
            [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 512)],
        ),
        94 | 111 => child(app, "finderShopWindowShare")
            .and_then(|shop| {
                push_rich_card_summary(
                    "视频号橱窗",
                    [
                        readonly_card_text(shop, "nickname", 256)
                            .or_else(|| readonly_card_text(app, "title", 512)),
                        readonly_card_text(shop, "shopDescription", 512)
                            .or_else(|| readonly_card_text(shop, "saleWording", 256)),
                    ],
                )
            })
            .or_else(|| {
                push_rich_card_summary(
                    "视频号橱窗",
                    [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 512)],
                )
            }),
        96 => child(app, "finderOrder")
            .and_then(|ord| {
                push_rich_card_summary(
                    "微信小店订单",
                    [
                        readonly_card_text(ord, "products", 512)
                            .or_else(|| readonly_card_text(app, "title", 512)),
                        readonly_card_text(ord, "newStateWording", 256)
                            .or_else(|| readonly_card_text(ord, "stateWording", 256)),
                    ],
                )
            })
            .or_else(|| {
                push_rich_card_summary(
                    "微信小店订单",
                    [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 512)],
                )
            }),
        97 | 101 | 105 => child(app, "finderCollection")
            .and_then(|col| {
                push_rich_card_summary(
                    "视频号合集",
                    [
                        readonly_card_text(col, "title", 512)
                            .or_else(|| readonly_card_text(app, "title", 512)),
                        readonly_card_text(col, "collectionDesc", 512)
                            .or_else(|| readonly_card_text(col, "nickname", 256)),
                    ],
                )
            })
            .or_else(|| {
                push_rich_card_summary(
                    "视频号合集",
                    [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 512)],
                )
            }),
        104 | 118 => push_rich_card_summary(
            "听一听 · 一起听",
            [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 512)],
        ),
        2000 | 2001 => readonly_payment(app, subtype, message, account),
        k if crate::forward_app::public_fallback(k as u32) => {
            crate::forward_app::fallback_from_node(app)
                .map(|s| {
                    let text = s
                        .fields
                        .get("title")
                        .or(s.fields.get("des"))
                        .or(s.fields.get("url"))
                        .expect("validated public field");
                    format!("应用消息\n{}", text.chars().take(512).collect::<String>())
                })
                .or_else(|| {
                    readonly_card_summary(
                        "应用卡片",
                        [readonly_card_text(app, "title", 512), readonly_card_text(app, "des", 512)],
                    )
                })
        }
        40 => None,
        _ => None,
    };
    let summary = summary.and_then(|s| clean_push_text(&s, 16 * 1024));
    Some((subtype as u32, summary))
}

/// Extract structured rich card display data for WeChat `<appmsg><type>N</type>` messages.
pub(crate) fn rich_app_card(message: &AddMessage, account: &str) -> Option<serde_json::Value> {
    if message.message_type != 49
        || message.peer == account
        || (message.from != account && message.to != account)
    {
        return None;
    }
    let doc = message_xml(message, account)?;
    let app = link_app(doc.root_element())?;
    let subtype = field(app, "type")?.trim().parse::<u32>().ok()?;
    if subtype == 0 || subtype == 40 {
        return None;
    }
    let txt = |node: Node<'_, '_>, key: &str, max: usize| -> Option<String> {
        card_text(node, key, max).and_then(|v| clean_push_text(&v, max))
    };
    let web = |node: Node<'_, '_>, key: &str| -> Option<String> {
        card_text(node, key, 8192).and_then(|v| canonical_web(&v))
    };
    let img = |node: Node<'_, '_>, key: &str| -> Option<String> {
        card_text(node, key, 8192).and_then(|v| canonical_thumbnail(&v).or_else(|| canonical_web(&v)))
    };

    let app_title = txt(app, "title", 1024);
    let app_des = txt(app, "des", 4096);
    let app_source = txt(app, "sourcedisplayname", 512)
        .or_else(|| child(app, "appinfo").and_then(|ai| txt(ai, "appname", 512)));
    let app_thumb = img(app, "thumburl").or_else(|| img(app, "cdnthumburl"));
    let app_url = web(app, "url");

    let card = match subtype {
        92 => {
            let ting = child(app, "tingListenItem");
            let music = child(app, "musicShareItem");
            let title = ting.and_then(|n| txt(n, "title", 1024)).or(app_title);
            let subtitle = ting.and_then(|n| txt(n, "author", 512)).or(app_des);
            let cover = music
                .and_then(|n| img(n, "mvCoverUrl"))
                .or(app_thumb);
            let listen_id = ting.and_then(|n| txt(n, "listenId", 256));
            let category_id = ting.and_then(|n| txt(n, "categoryId", 256));
            serde_json::json!({
                "kind": "tingTrack",
                "badge": "听一听 · 音乐",
                "title": title,
                "subtitle": subtitle,
                "source": app_source,
                "coverUrl": cover,
                "url": app_url,
                "listenId": listen_id,
                "categoryId": category_id,
            })
        }
        93 => {
            let ting = child(app, "tingCategoryItem");
            let category_id = ting.and_then(|n| txt(n, "categoryId", 256));
            serde_json::json!({
                "kind": "tingPlaylist",
                "badge": "听一听 · 歌单",
                "title": app_title,
                "subtitle": app_des,
                "source": app_source,
                "coverUrl": app_thumb,
                "url": app_url,
                "categoryId": category_id,
            })
        }
        104 | 118 => {
            let ting = child(app, "tingChatRoomItem");
            let category_id = ting.and_then(|n| txt(n, "categoryId", 256));
            let extra = ting
                .and_then(|n| txt(n, "listenCount", 64))
                .map(|c| format!("{c}人在听"));
            serde_json::json!({
                "kind": "tingRoom",
                "badge": "听一听 · 一起听",
                "title": app_title,
                "subtitle": app_des,
                "source": app_source,
                "extra": extra,
                "coverUrl": app_thumb,
                "url": app_url,
                "categoryId": category_id,
            })
        }
        63 | 77 | 88 | 89 | 95 => {
            let live = child(app, "finderLive");
            let live_status = live.and_then(|n| txt(n, "liveStatus", 32).or_else(|| txt(n, "finderLiveStatus", 32)));
            let status_text = match live_status.as_deref() {
                Some("1") => Some("直播中".to_owned()),
                Some("2") => Some("已结束".to_owned()),
                _ => None,
            };
            serde_json::json!({
                "kind": "finderLive",
                "badge": "视频号直播",
                "title": live.and_then(|n| txt(n, "desc", 1024)).or(app_title),
                "subtitle": live.and_then(|n| txt(n, "nickname", 512).or_else(|| txt(n, "bizNickname", 512))).or(app_source),
                "statusText": status_text,
                "coverUrl": live.and_then(|n| img(n, "coverUrl")).or(app_thumb),
                "avatarUrl": live.and_then(|n| img(n, "headUrl").or_else(|| img(n, "bizHeadUrl"))),
                "url": app_url,
            })
        }
        59 | 72 => {
            let tp = child(app, "finderTopic");
            serde_json::json!({
                "kind": "finderTopic",
                "badge": "视频号话题",
                "title": tp.and_then(|n| txt(n, "topic", 1024)).or(app_title),
                "subtitle": tp.and_then(|n| txt(n, "desc", 1024)).or(app_des),
                "extra": tp.and_then(|n| txt(n, "location", 512)),
                "coverUrl": tp.and_then(|n| img(n, "iconUrl")).or(app_thumb),
                "url": app_url,
            })
        }
        73 => serde_json::json!({
            "kind": "finderColumn",
            "badge": "视频号专栏",
            "title": app_title,
            "subtitle": app_des,
            "source": app_source,
            "coverUrl": app_thumb,
            "url": app_url,
        }),
        82 => {
            let prod = child(app, "finderLiveProductShare");
            serde_json::json!({
                "kind": "product",
                "badge": "微信小店",
                "title": prod.and_then(|n| txt(n, "productTitle", 1024)).or(app_title),
                "subtitle": prod.and_then(|n| txt(n, "platformName", 512)).or(app_source),
                "price": prod.and_then(|n| txt(n, "sellingPriceWording", 128).or_else(|| txt(n, "sellingPrice", 128))),
                "coverUrl": prod.and_then(|n| img(n, "coverUrl")).or(app_thumb),
                "avatarUrl": prod.and_then(|n| img(n, "platformHeadImg")),
                "weappAppID": prod.and_then(|n| txt(n, "appId", 64)),
                "weappPath": prod.and_then(|n| txt(n, "pagePath", 1024)),
                "url": app_url,
            })
        }
        94 | 111 => {
            let shop = child(app, "finderShopWindowShare");
            serde_json::json!({
                "kind": "shop",
                "badge": "视频号橱窗",
                "title": shop.and_then(|n| txt(n, "nickname", 512)).or(app_title),
                "subtitle": shop.and_then(|n| txt(n, "shopDescription", 1024).or_else(|| txt(n, "saleWording", 512))).or(app_des),
                "avatarUrl": shop.and_then(|n| img(n, "avatar")).or(app_thumb),
                "weappAppID": shop.and_then(|n| txt(n, "appId", 64)),
                "weappUsername": shop.and_then(|n| txt(n, "appUsername", 256)),
                "weappPath": shop.and_then(|n| txt(n, "path", 1024)),
                "url": app_url,
            })
        }
        96 => {
            let ord = child(app, "finderOrder");
            serde_json::json!({
                "kind": "order",
                "badge": "微信小店订单",
                "title": ord.and_then(|n| txt(n, "products", 1024)).or(app_title),
                "subtitle": ord.and_then(|n| txt(n, "newStateWording", 512).or_else(|| txt(n, "stateWording", 512))).or(app_des),
                "price": ord.and_then(|n| txt(n, "newPriceWording", 128).or_else(|| txt(n, "priceWording", 128))),
                "coverUrl": ord.and_then(|n| img(n, "productImageURL")).or(app_thumb),
                "weappAppID": ord.and_then(|n| txt(n, "appID", 64)),
                "weappPath": ord.and_then(|n| txt(n, "path", 1024)),
                "url": app_url,
            })
        }
        97 | 101 | 105 => {
            let col = child(app, "finderCollection");
            let extra = col
                .and_then(|n| txt(n, "feedCount", 32))
                .map(|c| format!("共 {c} 集"));
            serde_json::json!({
                "kind": "finderCollection",
                "badge": "视频号合集",
                "title": col.and_then(|n| txt(n, "title", 1024)).or(app_title),
                "subtitle": col.and_then(|n| txt(n, "collectionDesc", 1024)).or_else(|| col.and_then(|n| txt(n, "nickname", 512))).or(app_des),
                "extra": extra,
                "coverUrl": col.and_then(|n| img(n, "thumbUrl")).or(app_thumb),
                "url": app_url,
            })
        }
        10 | 13 => serde_json::json!({
            "kind": "product",
            "badge": "商品分享",
            "title": app_title,
            "subtitle": app_des,
            "source": app_source,
            "coverUrl": app_thumb,
            "url": app_url,
        }),
        15 => serde_json::json!({
            "kind": "stickerPack",
            "badge": "表情专辑",
            "title": app_title,
            "subtitle": app_des,
            "source": app_source,
            "coverUrl": app_thumb,
            "url": app_url,
        }),
        16 => serde_json::json!({
            "kind": "coupon",
            "badge": "微信卡券",
            "title": app_title,
            "subtitle": app_des,
            "source": app_source,
            "coverUrl": app_thumb,
            "url": app_url,
        }),
        24 => serde_json::json!({
            "kind": "note",
            "badge": "收藏笔记",
            "title": app_title,
            "subtitle": app_des,
            "source": app_source,
            "coverUrl": app_thumb,
        }),
        34 => {
            let gc = child(app, "giftcard_info");
            serde_json::json!({
                "kind": "giftCard",
                "badge": "微信礼品卡",
                "title": gc.and_then(|n| txt(n, "app_name", 512)).or(app_title),
                "subtitle": gc.and_then(|n| txt(n, "send_digest", 1024)).or_else(|| gc.and_then(|n| txt(n, "recv_digest", 1024))).or(app_des),
                "coverUrl": gc.and_then(|n| img(n, "background_pic_url")).or(app_thumb),
                "url": app_url,
            })
        }
        17 => serde_json::json!({
            "kind": "liveLocation",
            "badge": "实时位置共享",
            "title": app_title,
            "subtitle": app_des,
        }),
        87 => serde_json::json!({
            "kind": "announcement",
            "badge": "群公告",
            "title": txt(app, "textannouncement", 4096).or(app_title),
            "subtitle": app_des,
        }),
        _ => {
            if app_title.is_none() && app_des.is_none() && app_url.is_none() {
                return None;
            }
            let badge = app_source.clone().unwrap_or_else(|| "应用卡片".to_owned());
            serde_json::json!({
                "kind": "appCard",
                "badge": badge,
                "title": app_title,
                "subtitle": app_des,
                "source": app_source,
                "coverUrl": app_thumb,
                "url": app_url,
            })
        }
    };
    let has_content = [
        "title",
        "subtitle",
        "source",
        "price",
        "statusText",
        "extra",
        "coverUrl",
        "avatarUrl",
        "url",
        "listenId",
        "categoryId",
        "weappAppID",
        "weappUsername",
    ]
    .iter()
    .any(|k| card.get(*k).is_some_and(|v| !v.is_null()));
    has_content.then_some(card)
}

/// Extract structured Mini Program launch context from a chat `<appmsg>` (`type` 33 or 36).
pub(crate) fn mini_program_launch_info(
    message: &AddMessage,
    account: &str,
) -> Option<serde_json::Value> {
    if message.message_type != 49 {
        return None;
    }
    let doc = message_xml(message, account)?;
    let app = link_app(doc.root_element())?;
    let subtype = field(app, "type")?.trim().parse::<i32>().ok()?;
    if !matches!(subtype, 33 | 36 | 44 | 46 | 48) {
        return None;
    }
    if wechat_ext_compat::peer_identity::ambiguous_group_peer(&message.peer) {
        return None;
    }
    let is_group = wechat_ext_compat::peer_identity::is_group_peer(&message.peer);
    let ctx = wechat_ext_miniprogram::MiniProgramLaunchContext::from_chat_appmsg(
        app,
        Some(&message.peer),
        is_group,
        Some(account),
    )?;
    serde_json::to_value(ctx).ok()
}

struct ParsedWeRunRankCard {
    rank_title: String,
    rank_display: String,
    score_title: String,
    score_display: String,
    champion_title: Option<String>,
    champion_username: Option<String>,
    champion_nickname: Option<String>,
    rank_id: Option<String>,
    thumb_url: Option<String>,
}

fn first_child<'a, 'i>(node: Node<'a, 'i>, name: &str) -> Option<Node<'a, 'i>> {
    node.children()
        .find(|n| n.is_element() && n.tag_name().name() == name && n.tag_name().namespace().is_none())
}

fn first_text(node: Node<'_, '_>, name: &str, max: usize) -> Option<String> {
    let target = first_child(node, name)?;
    if target.children().any(|n| n.is_element()) {
        return None;
    }
    let raw: String = target.children().filter(|n| n.is_text()).filter_map(|n| n.text()).collect();
    let trimmed = raw.trim();
    safe_link_text(trimmed, max).then(|| trimmed.to_owned())
}

#[derive(Default)]
struct WeRunRankListEntry {
    username: Option<String>,
    nickname: Option<String>,
    rank_title: Option<String>,
    rank_display: Option<String>,
    score_title: Option<String>,
    score_display: Option<String>,
}

fn parse_werun_rank_appmsg(app: Node<'_, '_>, account: &str) -> Option<ParsedWeRunRankCard> {
    let hw = first_child(app, "hardwareinfo")
        .or_else(|| first_child(app, "hardware"))
        .or_else(|| {
            app.parent()
                .and_then(|root| first_child(root, "hardwareinfo").or_else(|| first_child(root, "hardware")))
        });
    let msg_node = hw.and_then(|h| first_child(h, "messagenodeinfo"));
    let rank_view = hw.and_then(|h| first_child(h, "rankview"));
    let champion_info = rank_view.and_then(|r| first_child(r, "championinfo"));
    let rank_info = msg_node
        .and_then(|m| first_child(m, "rankinfo"))
        .or_else(|| rank_view.and_then(|r| first_child(r, "rankinfo")))
        .or_else(|| hw.and_then(|h| first_child(h, "rankinfo")))
        .or_else(|| first_child(app, "rankinfo"));

    let safe_opt = |node: Option<Node<'_, '_>>, name: &str, max: usize| -> Option<String> {
        node.and_then(|n| first_text(n, name, max))
    };

    // Parse <rankview><rankinfolist><rankinfo> entries as verified from +[WCDeviceUtil parseDeviceRankMessageXML:].
    let mut list_entries: Vec<WeRunRankListEntry> = Vec::new();
    if let Some(ril) = rank_view.and_then(|rv| first_child(rv, "rankinfolist")) {
        for ri in ril
            .children()
            .filter(|n| n.is_element() && n.tag_name().name() == "rankinfo")
        {
            let rn = first_child(ri, "rank");
            let sn = first_child(ri, "score");
            list_entries.push(WeRunRankListEntry {
                username: first_text(ri, "username", 128),
                nickname: first_text(ri, "nickname", 128),
                rank_title: rn.and_then(|r| first_text(r, "ranktitle", 64))
                    .or_else(|| first_text(ri, "ranktitle", 64)),
                rank_display: rn.and_then(|r| first_text(r, "rankdisplay", 64))
                    .or_else(|| first_text(ri, "rankdisplay", 64))
                    .or_else(|| rn.and_then(|r| first_text(r, "ranknum", 64)))
                    .or_else(|| first_text(ri, "ranknum", 64)),
                score_title: sn.and_then(|s| first_text(s, "scoretitle", 64))
                    .or_else(|| first_text(ri, "scoretitle", 64)),
                score_display: sn.and_then(|s| first_text(s, "scoredisplay", 64))
                    .or_else(|| first_text(ri, "scoredisplay", 64))
                    .or_else(|| sn.and_then(|s| first_text(s, "score", 64)))
                    .or_else(|| first_text(ri, "score", 64)),
            });
        }
    }

    let my_entry = list_entries
        .iter()
        .find(|e| {
            !account.is_empty()
                && e.username
                    .as_deref()
                    .is_some_and(|u| u.eq_ignore_ascii_case(account))
        })
        .or_else(|| {
            if list_entries.len() == 1 && list_entries[0].username.is_none() {
                list_entries.first()
            } else {
                None
            }
        });
    let champ_entry = list_entries
        .iter()
        .find(|e| e.rank_display.as_deref() == Some("1"))
        .or_else(|| list_entries.first());

    let rank_node = rank_info.and_then(|ri| first_child(ri, "rank"));
    let score_node = rank_info.and_then(|ri| first_child(ri, "score"));

    let rank_title = safe_opt(rank_node, "ranktitle", 64)
        .or_else(|| safe_opt(rank_info, "ranktitle", 64))
        .or_else(|| my_entry.and_then(|e| e.rank_title.clone()))
        .unwrap_or_else(|| "名次".to_owned());
    let rank_display = safe_opt(rank_node, "rankdisplay", 64)
        .or_else(|| safe_opt(rank_info, "rankdisplay", 64))
        .or_else(|| safe_opt(rank_node, "ranknum", 64))
        .or_else(|| safe_opt(rank_info, "ranknum", 64))
        .or_else(|| my_entry.and_then(|e| e.rank_display.clone()))
        .unwrap_or_default();
    let score_title = safe_opt(score_node, "scoretitle", 64)
        .or_else(|| safe_opt(rank_info, "scoretitle", 64))
        .or_else(|| my_entry.and_then(|e| e.score_title.clone()))
        .unwrap_or_else(|| "步数".to_owned());
    let score_display = safe_opt(score_node, "scoredisplay", 64)
        .or_else(|| safe_opt(rank_info, "scoredisplay", 64))
        .or_else(|| safe_opt(score_node, "score", 64))
        .or_else(|| safe_opt(rank_info, "score", 64))
        .or_else(|| my_entry.and_then(|e| e.score_display.clone()))
        .unwrap_or_default();

    let champion_title = safe_opt(msg_node, "tipdisplay", 512)
        .or_else(|| safe_opt(msg_node, "title", 512))
        .or_else(|| safe_opt(Some(app), "title", 512))
        .or_else(|| safe_opt(Some(app), "des", 512));
    let champion_username = safe_opt(msg_node, "championusername", 128)
        .or_else(|| safe_opt(rank_view, "championusername", 128))
        .or_else(|| safe_opt(rank_info, "championusername", 128))
        .or_else(|| safe_opt(msg_node, "displayusername", 128))
        .or_else(|| safe_opt(rank_view, "displayusername", 128))
        .or_else(|| safe_opt(rank_info, "displayusername", 128))
        .or_else(|| safe_opt(hw, "championusername", 128))
        .or_else(|| safe_opt(hw, "displayusername", 128))
        .or_else(|| champ_entry.and_then(|e| e.username.clone()));
    let champion_nickname = champ_entry
        .and_then(|e| e.nickname.clone())
        .or_else(|| safe_opt(champion_info, "nickname", 128))
        .or_else(|| safe_opt(msg_node, "championnickname", 128));
    let rank_id = safe_opt(rank_info, "rankid", 256)
        .or_else(|| safe_opt(rank_view, "rankid", 256))
        .or_else(|| safe_opt(msg_node, "rankid", 256))
        .or_else(|| safe_opt(hw, "rankid", 256));
    let thumb_url = safe_opt(msg_node, "thumburl", 2048)
        .or_else(|| safe_opt(champion_info, "coverimgurl", 2048))
        .or_else(|| safe_opt(Some(app), "thumburl", 2048))
        .and_then(|u| canonical_web(&u));

    if rank_display.is_empty() && score_display.is_empty() && champion_title.is_none() {
        return None;
    }

    Some(ParsedWeRunRankCard {
        rank_title,
        rank_display,
        score_title,
        score_display,
        champion_title,
        champion_username,
        champion_nickname,
        rank_id,
        thumb_url,
    })
}

fn werun_rank_summary(app: Node<'_, '_>, account: &str) -> Option<String> {
    let parsed = parse_werun_rank_appmsg(app, account)?;
    let mut parts = Vec::new();
    if !parsed.rank_display.is_empty() {
        parts.push(format!("{} {}", parsed.rank_title, parsed.rank_display));
    }
    if !parsed.score_display.is_empty() {
        parts.push(format!("{} {}", parsed.score_title, parsed.score_display));
    }
    if let Some(title) = parsed.champion_title {
        parts.push(title);
    }
    if parts.is_empty() {
        Some("微信运动排行榜".to_owned())
    } else {
        Some(parts.join(" · "))
    }
}

pub(crate) fn werun_rank_card(message: &AddMessage, account: &str) -> Option<serde_json::Value> {
    if message.message_type != 49 {
        return None;
    }
    let doc = message_xml(message, account)?;
    let app = link_app(doc.root_element())?;
    let subtype = field(app, "type")?.trim().parse::<i32>().ok()?;
    if subtype != 21 {
        return None;
    }
    let parsed = parse_werun_rank_appmsg(app, account)?;
    Some(serde_json::json!({
        "rankTitle": parsed.rank_title,
        "rankDisplay": parsed.rank_display,
        "scoreTitle": parsed.score_title,
        "scoreDisplay": parsed.score_display,
        "championTitle": parsed.champion_title,
        "championUsername": parsed.champion_username,
        "championNickname": parsed.champion_nickname,
        "rankId": parsed.rank_id,
        "thumbUrl": parsed.thumb_url,
    }))
}

/// Ordinary and quoted web cards use the same address validation. The
/// embedded form cannot advertise an image, carry media, or trigger a fetch.
fn web_link_view(
    app: Node<'_, '_>,
    root: Option<Node<'_, '_>>,
    subtype: u32,
    embedded: bool,
    raw_xml: Option<&str>,
) -> Option<serde_json::Value> {
    let kind = match subtype {
        SUBTYPE_MUSIC | SUBTYPE_MUSIC_VIDEO => "music",
        4 => "video",
        5 => "link",
        _ => return None,
    };
    let limit = if embedded { 1024 } else { 16_384 };
    let title = card_text(app, "title", limit);
    let summary = card_text(app, "des", limit);
    let mut source = card_text(app, "sourcedisplayname", if embedded { 256 } else { 1024 });
    let url = card_text(app, "url", 8192).and_then(|value| canonical_web(&value));
    if (embedded && url.is_none())
        || (kind != "music"
            && title.is_none()
            && summary.is_none()
            && source.is_none()
            && url.is_none())
    {
        return None;
    }
    let music = if kind == "music" && !embedded {
        let music_item = child(app, "musicShareItem");
        let card = wechat_protocol::music_card::parse_music_card(root?.document().input_text())?;
        let bounded = |v: Option<String>, limit| v.filter(|s| safe_link_text(s, limit));
        let web = |v: Option<String>| v.as_deref().and_then(canonical_web);
        let app_name = bounded(card.app_name, 256).or_else(|| source.clone());
        if source.is_none() {
            source = app_name.clone();
        }
        let app_id = bounded(card.app_id, 64);
        let data_url = web(card.data_url)
            .or_else(|| card_text(app, "streamdataurl", 8192).and_then(|v| canonical_web(&v)));
        let low_data_url = web(card.low_data_url);
        let low_url = web(card.low_url);
        let cover_url = web(card.cover_url)
            .or_else(|| web(music_item.and_then(|n| card_text(n, "mvCoverUrl", 8192))))
            .or_else(|| web(card.thumbnail_url));
        let singer = bounded(card.singer, 1024).or_else(|| summary.clone());
        let album = bounded(card.album, 1024);
        let mid = bounded(card.mid, 256);
        let duration_ms = card.duration;
        let genre = music_item.and_then(|n| card_text(n, "mvMusicGenre", 256));
        let issue_date = music_item.and_then(|n| card_text(n, "mvIssueDate", 128));
        let identification = music_item.and_then(|n| card_text(n, "mvIdentification", 256));
        let ext_info = music_item.and_then(|n| card_text(n, "mvExtInfo", 2048));
        let lyric = bounded(card.lyric, 8192);
        let mv_object_id = bounded(card.mv_object_id, 256);
        let mv_nonce_id = bounded(card.mv_nonce_id, 256);
        let mv_maker_nickname = bounded(card.mv_maker_nickname, 256);
        let mv_operation_url = web(card.mv_operation_url);
        if title.is_none()
            && singer.is_none()
            && url.is_none()
            && data_url.is_none()
            && cover_url.is_none()
        {
            return None;
        }
        let bounded_raw_xml = raw_xml
            .map(str::trim)
            .filter(|s| !s.is_empty() && s.len() <= 32 * 1024 && !s.contains('\0'));
        Some(serde_json::json!({
            "subtype": subtype,
            "singer": singer,
            "album": album,
            "coverURL": cover_url,
            "dataURL": data_url,
            "lowDataURL": low_data_url,
            "lowURL": low_url,
            "appID": app_id,
            "appName": app_name,
            "mid": mid,
            "durationMS": duration_ms,
            "genre": genre,
            "issueDate": issue_date,
            "identification": identification,
            "extInfo": ext_info,
            "lyric": lyric,
            "mvObjectID": mv_object_id,
            "mvNonceID": mv_nonce_id,
            "mvMakerNickname": mv_maker_nickname,
            "mvOperationURL": mv_operation_url,
            "rawXML": bounded_raw_xml,
        }))
    } else {
        if title.is_none() && summary.is_none() && source.is_none() && url.is_none() {
            return None;
        }
        None
    };
    let mut view = serde_json::json!({
        "kind": kind, "title": title, "summary": summary, "url": url, "source": source,
        "durationSeconds": null, "channelsPacket": null,
    });
    if let Some(music) = music {
        view["music"] = music;
    }
    Some(view)
}

pub(crate) fn link_card(message: &AddMessage, account: &str) -> Option<serde_json::Value> {
    if message.message_type != 49 {
        return None;
    }
    let doc = message_xml(message, account)?;
    let root = doc.root_element();
    let app = link_app(root)?;
    let subtype = field(app, "type")?.trim().parse::<u32>().ok()?;
    if matches!(subtype, SUBTYPE_MUSIC | 4 | 5 | SUBTYPE_MUSIC_VIDEO) {
        return web_link_view(
            app,
            Some(root),
            subtype,
            false,
            message.content_text.as_deref(),
        );
    }
    if !matches!(subtype, 51 | 71 | 106 | 129) {
        return None;
    }
    // Ignore the outer upgrade notice. Upstream owns the publisher, post
    // description, duration and single-video evidence, not the Swift packet.
    let finder = child(app, "finderFeed")?;
    let card = channels_card(&doc);
    let desc = card
        .as_ref()
        .and_then(|c| c.description.as_deref())
        .map(str::to_owned)
        .or_else(|| {
            card_text(finder, "desc", 16_384).or_else(|| card_text(app, "title", 16_384))
        })
        .filter(|v| safe_link_text(v, 16_384));
    let source = card
        .as_ref()
        .and_then(|c| c.publisher.as_deref())
        .map(str::to_owned)
        .or_else(|| {
            card_text(finder, "nickname", 1024)
                .or_else(|| card_text(finder, "bizNickname", 1024))
        })
        .filter(|v| safe_link_text(v, 1024));
    let duration = card.as_ref().and_then(|c| c.duration_seconds);
    let retain =
        !message.raw.is_empty() && message.raw.len() <= crate::channels_playback::MAX_PACKET;
    let video = retain && card.as_ref().is_some_and(|c| c.video.is_some());
    // A cover-only card is valid on iOS, and thumbUrl can be HTTPS even
    // when the first coverUrl is not. Never emit either locator to Swift.
    let has_cover = retain
        && (card
            .as_ref()
            .and_then(|c| c.cover_url.as_deref())
            .is_some_and(|url| url.starts_with("https://"))
            || !cover_sources(finder).is_empty());
    if desc.is_none() && source.is_none() && !video && !has_cover {
        return None;
    }
    let packet =
        || base64::Engine::encode(&base64::engine::general_purpose::STANDARD, &message.raw);
    let mut view = serde_json::json!({
        "kind":"channels","title":null,"summary":desc,"url":null,
        "source":source,"durationSeconds":duration,"channelsPacket":video.then(packet),
        "hasChannelsCover":has_cover
    });
    if has_cover && !video {
        view["channelsCoverPacket"] = serde_json::json!(packet());
    }
    Some(view)
}

fn bounded_service_xml(text: &str) -> Option<Document<'_>> {
    if text.len() > 256 * 1024 {
        return None;
    }
    let document = Document::parse_with_options(
        text,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 4096,
            ..Default::default()
        },
    )
    .ok()?;
    document
        .descendants()
        .all(|n| n.ancestors().take(34).count() <= 32)
        .then_some(document)
}

fn service_message_xml<'a>(message: &'a AddMessage, account: &str) -> Option<Document<'a>> {
    let text = message.content_text.as_deref()?;
    if let Some(doc) = bounded_service_xml(text) {
        return Some(doc);
    }
    if !message.outgoing
        && group(&message.from)
        && message.from == message.peer
        && message.to == account
        && text.len() <= 256 * 1024 + 514
    {
        let (sender, xml) = text.split_once(":\n")?;
        if !sender.is_empty()
            && sender.len() <= 512
            && !group(sender)
            && !sender.chars().any(|c| c.is_whitespace() || c.is_control())
            && message.sender_id.as_deref().is_none_or(|id| id == sender)
        {
            return bounded_service_xml(xml);
        }
    }
    None
}

fn clean_push_text(raw: &str, max: usize) -> Option<String> {
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    let cleaned: String = normalized
        .trim()
        .chars()
        .filter(|&c| {
            !(c.is_control() && !matches!(c, '\n' | '\t'))
                && !matches!(
                    c,
                    '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
                )
        })
        .collect();
    if cleaned.trim().is_empty() {
        return None;
    }
    let clipped = if cleaned.len() > max {
        let mut end = max;
        while end > 0 && !cleaned.is_char_boundary(end) {
            end -= 1;
        }
        cleaned[..end].trim_end().to_owned()
    } else {
        cleaned
    };
    safe_link_text(&clipped, max).then_some(clipped)
}

fn push_field(node: Node<'_, '_>, name: &str, max: usize) -> Option<String> {
    field(node, name).and_then(|v| clean_push_text(&v, max))
}

fn extract_words(node: Node<'_, '_>, max: usize) -> Option<String> {
    let words: Vec<String> = node
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == "word")
        .filter_map(|w| leaf(w).and_then(|s| clean_push_text(&s, max)))
        .collect();
    if !words.is_empty() {
        return clean_push_text(&words.join(" "), max);
    }
    push_field(node, "word", max).or_else(|| leaf(node).and_then(|s| clean_push_text(&s, max)))
}

fn push_line_pair(line: Node<'_, '_>) -> Option<String> {
    let key = child(line, "key")
        .and_then(|k| extract_words(k, 256))
        .or_else(|| push_field(line, "title", 256));
    let value = child(line, "value")
        .and_then(|v| extract_words(v, 1024))
        .or_else(|| push_field(line, "desc", 1024))
        .or_else(|| push_field(line, "content", 1024));
    match (key, value) {
        (Some(k), Some(v)) => {
            let trimmed_k = k.trim_end_matches(|c| c == ':' || c == '：');
            if trimmed_k.is_empty() {
                Some(v)
            } else {
                Some(format!("{trimmed_k}：{v}"))
            }
        }
        (Some(k), None) => Some(k),
        (None, Some(v)) => Some(v),
        (None, None) => None,
    }
}

fn push_summary_line(lines: &mut Vec<String>, bytes: &mut usize, line: String) {
    if lines.contains(&line) {
        return;
    }
    let added = line.len() + usize::from(!lines.is_empty());
    if *bytes + added <= 16_000 {
        *bytes += added;
        lines.push(line);
    }
}

fn push_line_pair_rich(line: Node<'_, '_>) -> Option<(Option<String>, Option<String>, Option<String>)> {
    let key = child(line, "key")
        .and_then(|k| extract_words(k, 256))
        .or_else(|| push_field(line, "title", 256));
    let val_node = child(line, "value");
    let value = val_node
        .and_then(|v| extract_words(v, 1024))
        .or_else(|| push_field(line, "desc", 1024))
        .or_else(|| push_field(line, "content", 1024));
    let color = val_node
        .and_then(|v| push_field(v, "color", 32))
        .or_else(|| push_field(line, "color", 32));
    if key.is_none() && value.is_none() {
        None
    } else {
        Some((key, value, color))
    }
}

/// Project official/service account pushes (`1048625`, `285212721`, `318767153`, `536870961`,
/// or `49` with `<template_header>` / `<template_detail>` / `<mmreader><category><item>` / `<notify_msg>`).
pub(crate) fn service_push_card(
    message: &AddMessage,
    account: &str,
) -> Option<serde_json::Value> {
    if !matches!(
        message.message_type,
        49 | 1048625 | 285212721 | 318767153 | 536870961
    ) || message.peer == account
        || (message.from != account && message.to != account)
        || message.peer.is_empty()
        || message.peer.len() > 512
        || message
            .peer
            .chars()
            .any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    let doc = service_message_xml(message, account)?;
    let app = link_app(doc.root_element())?;
    let mmreader = child(app, "mmreader");
    let template_header = mmreader
        .and_then(|m| child(m, "template_header"))
        .or_else(|| child(app, "template_header"));
    let template_detail = mmreader
        .and_then(|m| child(m, "template_detail"))
        .or_else(|| child(app, "template_detail"));
    let notify_msg = mmreader
        .and_then(|m| child(m, "notify_msg").or_else(|| child(m, "photo_notify_msg")));
    let category = mmreader.and_then(|m| child(m, "category"));
    let items: Vec<Node<'_, '_>> = category
        .map(|cat| {
            cat.children()
                .filter(|n| n.is_element() && n.tag_name().name() == "item")
                .take(16)
                .collect()
        })
        .unwrap_or_default();

    if message.message_type == 49
        && template_header.is_none()
        && template_detail.is_none()
        && notify_msg.is_none()
        && items.is_empty()
    {
        return None;
    }

    let source = mmreader
        .and_then(|m| child(m, "publisher"))
        .and_then(|p| push_field(p, "nickname", 1024))
        .or_else(|| {
            template_header.and_then(|h| {
                push_field(h, "display_name", 1024).or_else(|| push_field(h, "nickname", 1024))
            })
        })
        .or_else(|| {
            notify_msg.and_then(|n| {
                push_field(n, "display_name", 1024).or_else(|| push_field(n, "nickname", 1024))
            })
        })
        .or_else(|| category.and_then(|c| push_field(c, "name", 1024)))
        .or_else(|| push_field(app, "sourcedisplayname", 1024));

    let mut summary_lines: Vec<String> = Vec::new();
    let mut summary_bytes: usize = 0;

    let mut tpl_topline_key: Option<String> = None;
    let mut tpl_topline_val: Option<String> = None;
    let mut tpl_topline_color: Option<String> = None;
    let mut tpl_topline_strike: Option<String> = None;
    let mut tpl_lines: Vec<serde_json::Value> = Vec::new();
    let mut tpl_actions: Vec<serde_json::Value> = Vec::new();
    let mut tpl_first_data: Option<String> = None;
    let mut tpl_middle_tip: Option<String> = None;
    let mut tpl_footer: Option<String> = None;

    let push_action = |actions: &mut Vec<serde_json::Value>,
                       word: Option<String>,
                       url: Option<String>,
                       hint_word: Option<String>,
                       weapp_username: Option<String>,
                       weapp_path: Option<String>,
                       weapp_appid: Option<String>,
                       ting_cid: Option<String>,
                       ting_title: Option<String>| {
        if actions.len() >= 8 || word.is_none() {
            return;
        }
        if url.is_none() && weapp_username.is_none() && weapp_appid.is_none() && ting_cid.is_none() {
            return;
        }
        actions.push(serde_json::json!({
            "word": word,
            "url": url,
            "hintWord": hint_word,
            "weappUsername": weapp_username,
            "weappPath": weapp_path,
            "weappAppID": weapp_appid,
            "tingCategoryId": ting_cid,
            "tingTitle": ting_title,
        }));
    };

    let (title, url) = if template_header.is_some() || template_detail.is_some() {
        let title = template_header
            .and_then(|h| push_field(h, "title", 16_384))
            .or_else(|| push_field(app, "title", 16_384))
            .or_else(|| template_header.and_then(|h| push_field(h, "first_data", 16_384)))
            .or_else(|| items.first().and_then(|item| push_field(*item, "title", 16_384)));

        if let Some(first_data) = template_header.and_then(|h| push_field(h, "first_data", 4096)) {
            tpl_first_data = Some(first_data.clone());
            if title.as_deref() != Some(first_data.as_str()) {
                push_summary_line(&mut summary_lines, &mut summary_bytes, first_data);
            }
        }
        if let Some(h) = template_header {
            let h_url = card_text(h, "header_jump_url", 8192).and_then(|v| canonical_web(&v));
            let h_wu = push_field(h, "weapp_username", 256);
            let h_wp = push_field(h, "weapp_path", 1024);
            if h_url.is_some() || h_wu.is_some() {
                push_action(
                    &mut tpl_actions,
                    Some("查看服务详情".to_owned()),
                    h_url,
                    None,
                    h_wu,
                    h_wp,
                    None,
                    None,
                    None,
                );
            }
        }
        let mut op_url: Option<String> = None;
        if let Some(detail) = template_detail {
            if let Some(lc) = child(detail, "line_content") {
                if let Some(top_node) = child(lc, "topline") {
                    if let Some((tk, tv, tc)) = push_line_pair_rich(top_node) {
                        tpl_topline_key = tk;
                        tpl_topline_val = tv;
                        tpl_topline_color = tc;
                    }
                    tpl_topline_strike = child(top_node, "value")
                        .and_then(|v| push_field(v, "strikethrough_word", 256));
                    if let Some(topline) = push_line_pair(top_node) {
                        push_summary_line(&mut summary_lines, &mut summary_bytes, topline);
                    }
                }
                if let Some(lines) = child(lc, "lines").or_else(|| child(lc, "new_lines")) {
                    for line in lines
                        .children()
                        .filter(|n| n.is_element() && n.tag_name().name() == "line")
                        .take(32)
                    {
                        if let Some((lk, lv, lc_color)) = push_line_pair_rich(line) {
                            tpl_lines.push(serde_json::json!({
                                "key": lk,
                                "value": lv,
                                "color": lc_color,
                            }));
                        }
                        if let Some(text) = push_line_pair(line) {
                            push_summary_line(&mut summary_lines, &mut summary_bytes, text);
                        }
                    }
                }
            }
            tpl_middle_tip = push_field(detail, "top_msg_content", 1024)
                .or_else(|| {
                    child(detail, "middle_tips_with_background")
                        .and_then(|m| push_field(m, "text", 1024))
                })
                .or_else(|| push_field(detail, "pay_recepit_middle_tips_word", 1024));
            tpl_footer = push_field(detail, "footer_wording", 512)
                .or_else(|| push_field(detail, "pay_recepit_detail_word", 512));

            let pay_url = card_text(detail, "pay_recepit_detail_url", 8192).and_then(|v| canonical_web(&v));
            let pay_word = push_field(detail, "pay_recepit_detail_word", 256);
            let pay_wu = push_field(detail, "weapp_username", 256);
            let pay_wp = push_field(detail, "weapp_path", 1024);
            if pay_url.is_some() || pay_wu.is_some() {
                push_action(
                    &mut tpl_actions,
                    pay_word.or_else(|| Some("查看账单".to_owned())),
                    pay_url.clone(),
                    None,
                    pay_wu,
                    pay_wp,
                    None,
                    None,
                    None,
                );
            }

            if let Some(opitems) = child(detail, "opitems") {
                for op in opitems
                    .children()
                    .filter(|n| n.is_element() && n.tag_name().name() == "opitem")
                    .take(8)
                {
                    let jump_mp = child(op, "jump_miniprogram");
                    let ow = push_field(op, "word", 512);
                    let ou = card_text(op, "url", 8192).and_then(|v| canonical_web(&v));
                    let oh = push_field(op, "hint_word", 256);
                    let owu = push_field(op, "weapp_username", 256)
                        .or_else(|| jump_mp.and_then(|m| push_field(m, "username", 256)));
                    let owp = push_field(op, "weapp_path", 1024)
                        .or_else(|| jump_mp.and_then(|m| push_field(m, "pagepath", 1024)));
                    let owa = push_field(op, "weapp_appid", 64)
                        .or_else(|| push_field(op, "appid", 64))
                        .or_else(|| jump_mp.and_then(|m| push_field(m, "appid", 64)));
                    let otc = push_field(op, "ting_category_id", 256).or_else(|| push_field(op, "category_id", 256));
                    let ott = push_field(op, "ting_title", 512);
                    if op_url.is_none() {
                        op_url = ou.clone();
                    }
                    push_action(&mut tpl_actions, ow, ou, oh, owu, owp, owa, otc, ott);
                }
            }
            if tpl_lines.is_empty() && summary_lines.is_empty() {
                let extra_desc = push_field(detail, "content", 4096)
                    .or_else(|| push_field(detail, "desc", 4096))
                    .or_else(|| template_header.and_then(|h| push_field(h, "desc", 4096)))
                    .or_else(|| template_header.and_then(|h| push_field(h, "content", 4096)));
                if let Some(extra) = extra_desc {
                    if tpl_first_data.is_none() {
                        tpl_first_data = Some(extra.clone());
                    }
                    if title.as_deref() != Some(extra.as_str()) {
                        push_summary_line(&mut summary_lines, &mut summary_bytes, extra);
                    }
                }
            }
        }
        if summary_lines.is_empty() {
            if let Some(fallback) = push_field(app, "des", 4096).or_else(|| {
                items.first().and_then(|item| {
                    push_field(*item, "digest", 4096).or_else(|| push_field(*item, "summary", 4096))
                })
            }) {
                if title.as_deref() != Some(fallback.as_str()) {
                    push_summary_line(&mut summary_lines, &mut summary_bytes, fallback);
                }
            }
        }
        if summary_lines.is_empty() {
            for act in &tpl_actions {
                if let Some(word) = act.get("word").and_then(|v| v.as_str()).map(str::to_owned) {
                    push_summary_line(&mut summary_lines, &mut summary_bytes, word);
                    break;
                }
            }
        }
        let url = card_text(app, "url", 8192)
            .and_then(|v| canonical_web(&v))
            .or(op_url)
            .or_else(|| {
                items
                    .first()
                    .and_then(|item| card_text(*item, "url", 8192))
                    .and_then(|v| canonical_web(&v))
            });
        if tpl_actions.is_empty() && url.is_none() {
            let mp_node = child(app, "weappinfo")
                .or_else(|| template_detail.and_then(|d| child(d, "miniprogram")));
            if let Some(mp) = mp_node {
                let mu = push_field(mp, "username", 256);
                let ma = push_field(mp, "appid", 64);
                let mp_path = push_field(mp, "pagepath", 1024);
                if mu.is_some() || ma.is_some() {
                    push_action(
                        &mut tpl_actions,
                        Some("查看详情".to_owned()),
                        None,
                        None,
                        mu,
                        mp_path,
                        ma,
                        None,
                        None,
                    );
                }
            }
        }
        (title, url)
    } else if let Some(first) = items.first().copied() {
        let title = push_field(first, "title", 16_384)
            .or_else(|| push_field(app, "title", 16_384))
            .or_else(|| {
                category
                    .and_then(|c| child(c, "topnew"))
                    .and_then(|t| push_field(t, "digest", 16_384))
            });
        if let Some(digest) = push_field(first, "digest", 4096)
            .or_else(|| push_field(first, "summary", 4096))
            .or_else(|| push_field(app, "des", 4096))
        {
            if title.as_deref() != Some(digest.as_str()) {
                push_summary_line(&mut summary_lines, &mut summary_bytes, digest);
            }
        }
        for item in items.iter().skip(1) {
            if let Some(extra_title) = push_field(*item, "title", 512) {
                push_summary_line(
                    &mut summary_lines,
                    &mut summary_bytes,
                    format!("• {extra_title}"),
                );
            }
        }
        let url = card_text(first, "url", 8192)
            .and_then(|v| canonical_web(&v))
            .or_else(|| card_text(app, "url", 8192).and_then(|v| canonical_web(&v)));
        (title, url)
    } else if let Some(nm) = notify_msg {
        let title = push_field(nm, "title", 16_384).or_else(|| push_field(app, "title", 16_384));
        if let Some(d) = push_field(nm, "digest", 4096)
            .or_else(|| push_field(nm, "content", 4096))
            .or_else(|| push_field(app, "des", 4096))
        {
            if title.as_deref() != Some(d.as_str()) {
                push_summary_line(&mut summary_lines, &mut summary_bytes, d);
            }
        }
        let url = card_text(nm, "url", 8192)
            .and_then(|v| canonical_web(&v))
            .or_else(|| card_text(app, "url", 8192).and_then(|v| canonical_web(&v)));
        (title, url)
    } else {
        let title = push_field(app, "title", 16_384);
        if let Some(des) = push_field(app, "des", 4096) {
            if title.as_deref() != Some(des.as_str()) {
                push_summary_line(&mut summary_lines, &mut summary_bytes, des);
            }
        }
        let url = card_text(app, "url", 8192).and_then(|v| canonical_web(&v));
        (title, url)
    };

    let summary = (!summary_lines.is_empty()).then(|| summary_lines.join("\n"));
    if title.is_none() && summary.is_none() && url.is_none() && source.is_none() {
        return None;
    }

    let mut out = serde_json::json!({
        "kind": "notice",
        "title": title,
        "summary": summary,
        "url": url,
        "source": source,
        "durationSeconds": null,
        "channelsPacket": null,
    });

    if template_header.is_some() || template_detail.is_some() || notify_msg.is_some() {
        let icon_url = template_header
            .and_then(|h| {
                card_text(h, "icon_url", 4096)
                    .or_else(|| card_text(h, "shortcut_icon_url", 4096))
            })
            .and_then(|v| canonical_thumbnail(&v).or_else(|| canonical_web(&v)));
        let display_name = template_header
            .and_then(|h| push_field(h, "display_name", 512).or_else(|| push_field(h, "nickname", 512)))
            .or_else(|| source.clone());
        let display_name_desc = template_header.and_then(|h| push_field(h, "display_name_desc", 512));
        let pub_time = template_header
            .and_then(|h| push_field(h, "pub_time", 32))
            .and_then(|s| s.parse::<u32>().ok());
        out["templateCard"] = serde_json::json!({
            "iconUrl": icon_url,
            "displayName": display_name,
            "displayNameDesc": display_name_desc,
            "pubTime": pub_time,
            "firstData": tpl_first_data,
            "toplineKey": tpl_topline_key,
            "toplineValue": tpl_topline_val,
            "toplineColor": tpl_topline_color,
            "toplineStrike": tpl_topline_strike,
            "lines": tpl_lines,
            "middleTip": tpl_middle_tip,
            "footerText": tpl_footer,
            "actions": tpl_actions,
        });
    } else if !items.is_empty() {
        let articles: Vec<serde_json::Value> = items
            .iter()
            .take(10)
            .filter_map(|item| {
                let it_title = push_field(*item, "title", 1024)?;
                let it_digest = push_field(*item, "digest", 2048)
                    .or_else(|| push_field(*item, "summary", 2048));
                let it_url = card_text(*item, "url", 8192).and_then(|v| canonical_web(&v));
                let it_cover = ["cover_235_1", "cover", "cover_1_1", "right_cover_url"]
                    .into_iter()
                    .find_map(|tag| card_text(*item, tag, 8192))
                    .and_then(|v| canonical_thumbnail(&v).or_else(|| canonical_web(&v)));
                let it_pub = push_field(*item, "pub_time", 32)
                    .and_then(|s| s.parse::<u32>().ok());
                Some(serde_json::json!({
                    "title": it_title,
                    "digest": it_digest,
                    "url": it_url,
                    "coverUrl": it_cover,
                    "pubTime": it_pub,
                }))
            })
            .collect();
        if !articles.is_empty() {
            out["readerArticles"] = serde_json::Value::Array(articles);
        }
    }

    Some(out)
}

pub(crate) fn safe_link_text(value: &str, max: usize) -> bool {
    !value.is_empty() && value.len() <= max &&
        !value.chars().any(|c| (c.is_control() && !matches!(c, '\n' | '\t')) ||
            matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'))
}

/// Require an explicit origin. Keep the ASCII/IDNA host chosen by the same
/// upstream parser used for sending; Swift separately checks before opening.
pub(crate) fn canonical_web(value: &str) -> Option<String> {
    if value
        .chars()
        .any(|c| c.is_whitespace() || c.is_control() || c == '\\')
    {
        return None;
    }
    let (scheme, authority) = value.split_once("://")?;
    let host_part = authority.split(['/', '?', '#']).next()?;
    if !(scheme.eq_ignore_ascii_case("https") || scheme.eq_ignore_ascii_case("http"))
        || authority.starts_with('/')
        || host_part.contains('@')
        || host_part.contains('%')
    {
        return None;
    }
    let parsed = wechat_ext_compat::media_ext::validate_shared_link_url(value).ok()?;
    if parsed.port() == Some(0) {
        return None;
    }
    let url = parsed.to_string();
    (url.len() <= 8192).then_some(url)
}

pub(crate) fn canonical_thumbnail(value: &str) -> Option<String> {
    let canonical = canonical_web(value)?;
    wechat_protocol::media::validate_link_thumbnail_url(&canonical).ok()?;
    Some(canonical)
}

/// Validate only the syntax of an optional preview URL; never resolves an
/// address or downloads the image.
/// # Safety
/// The input must be readable for the declared length.
#[no_mangle]
pub unsafe extern "C" fn xm_share_thumbnail_valid(data: *const u8, len: usize) -> u8 {
    let result = unsafe { crate::checked_bytes(data, len, 8192) }
        .and_then(|bytes| std::str::from_utf8(bytes).ok())
        .and_then(canonical_thumbnail);
    u8::from(result.is_some())
}

/// Accept a recognized wire recall only when it names the same thread as the
/// authenticated message. The command's own AddMsg ID is never used as target.
pub(crate) fn recall(message: &AddMessage, account: &str) -> Option<String> {
    if message.message_type != 10002 {
        return None;
    }
    let doc = message_xml(message, account)?;
    let root = doc.root_element();
    if root.tag_name().name() != "sysmsg"
        || root.tag_name().namespace().is_some()
        || root.attribute("type") != Some("revokemsg")
        || root.children().filter(|n| n.is_element()).count() != 1
    {
        return None;
    }
    let revoke = child(root, "revokemsg")?;
    let mut fields = HashSet::new();
    for node in revoke.children().filter(|n| n.is_element()) {
        let name = node.tag_name().name();
        if node.tag_name().namespace().is_some()
            || !fields.insert(name)
            || !matches!(
                name,
                "session" | "newmsgid" | "msgid" | "replacemsg" | "revoketime" | "announcement_id"
            )
            || leaf(node).is_none()
        {
            return None;
        }
    }
    if fields.contains("announcement_id") {
        let announcement = child(revoke, "announcement_id")?;
        if announcement.attributes().len() != 0
            || !leaf(announcement)?.is_empty()
            || fields.contains("revoketime")
        {
            return None;
        }
    }
    let thread = field(revoke, "session")?;
    if thread != message.peer
        || thread.is_empty()
        || thread.len() > 512
        || thread.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return None;
    }
    id(&field(revoke, "newmsgid")?)
}

/// The projection couldn't apply a recall-shaped notification. Do not
/// include the related thread's originals in a new outbound quote until
/// the notification is understood.
pub(crate) fn possible_recall(message: &AddMessage) -> bool {
    matches!(message.message_type, 10000 | 10002)
        && message
            .content
            .windows(b"revokemsg".len())
            .any(|piece| piece == b"revokemsg")
}

fn clean_pat_text(raw: &str, max_len: usize) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.len() > max_len
        || trimmed.contains(['<', '>'])
        || has_notice_url(trimmed)
        || trimmed.chars().any(|c| {
            (c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
                || matches!(
                    c,
                    '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
                )
        })
    {
        return None;
    }
    Some(trimmed.to_owned())
}

fn clean_pat_id(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    wechat_protocol::ordinary_identity(trimmed).ok()?;
    Some(trimmed.to_owned())
}

fn render_pat_fallback(
    template: &str,
    from_user: &str,
    patted_user: &str,
    account: &str,
) -> String {
    let from_label = if from_user == account {
        "我"
    } else {
        from_user
    };
    let patted_label = if patted_user == account {
        "我"
    } else {
        patted_user
    };
    let mut rendered = template
        .replace(&format!("${{{from_user}}}"), from_label)
        .replace(&format!("${{{patted_user}}}"), patted_label);
    while let Some(start) = rendered.find("${") {
        if let Some(rel_end) = rendered[start + 2..].find('}') {
            let inner = rendered[start + 2..start + 2 + rel_end].to_owned();
            rendered.replace_range(start..start + 2 + rel_end + 1, &inner);
        } else {
            break;
        }
    }
    rendered
}

/// Project both `type = 10002` (`<sysmsg type="pat">`) and `type = 49` (`subtype = 62` `<patMsg>`)
/// pat notices into a structured `patNotice` + fallback `body`.
pub(crate) fn pat_notice(
    message: &AddMessage,
    account: &str,
) -> Option<(u32, String, serde_json::Value)> {
    if !matches!(message.message_type, 10002 | 49)
        || message.peer == account
        || message.peer.is_empty()
        || (message.from != account && message.to != account)
        || message
            .peer
            .chars()
            .any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    let doc = message_xml(message, account)?;
    let root = doc.root_element();
    if root.tag_name().namespace().is_some() {
        return None;
    }

    if message.message_type == 10002 {
        if root.tag_name().name() != "sysmsg" || root.attribute("type") != Some("pat") {
            return None;
        }
        let pat = child(root, "pat")?;
        let from_user = clean_pat_id(&field(pat, "fromusername")?)?;
        let patted_user = clean_pat_id(&field(pat, "pattedusername")?)?;
        let suffix = field(pat, "patsuffix").and_then(|v| clean_pat_text(&v, 512));
        let template = field(pat, "template")
            .and_then(|v| clean_pat_text(&v, 2048))
            .unwrap_or_else(|| {
                if let Some(s) = &suffix {
                    format!("\"${{{from_user}}}\" 拍了拍 \"${{{patted_user}}}\" {s}")
                } else {
                    format!("\"${{{from_user}}}\" 拍了拍 \"${{{patted_user}}}\"")
                }
            });
        let body = render_pat_fallback(&template, &from_user, &patted_user, account);
        return Some((
            10002,
            body,
            serde_json::json!({
                "fromUser": from_user,
                "pattedUser": patted_user,
                "template": template,
                "patSuffix": suffix,
            }),
        ));
    }

    let app = link_app(root)?;
    if field(app, "type")?.trim() != "62" {
        return None;
    }
    let pat_msg = child(app, "patMsg")?;
    let records = child(pat_msg, "records")?;
    let record = records
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == "record")
        .last()?;
    let from_user = clean_pat_id(&field(record, "fromUser")?)?;
    let patted_user = clean_pat_id(&field(record, "pattedUser")?)?;
    let template = field(record, "template")
        .and_then(|v| clean_pat_text(&v, 2048))
        .unwrap_or_else(|| format!("\"${{{from_user}}}\" 拍了拍 \"${{{patted_user}}}\""));
    let body = render_pat_fallback(&template, &from_user, &patted_user, account);
    Some((
        62,
        body,
        serde_json::json!({
            "fromUser": from_user,
            "pattedUser": patted_user,
            "template": template,
            "patSuffix": serde_json::Value::Null,
        }),
    ))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct MediaGroupInfo {
    pub(crate) group_type: u32,
    pub(crate) id: String,
    pub(crate) count: Option<u32>,
}

pub(crate) fn media_group_from_doc(doc: &Document<'_>) -> Option<MediaGroupInfo> {
    let root = doc.root_element();
    if root.tag_name().name() != "msg" || root.tag_name().namespace().is_some() {
        return None;
    }
    let ext = child(root, "extcommoninfo")?;
    let group = child(ext, "groupinfo")?;
    let raw_id = field(group, "id")?;
    let id = raw_id.trim();
    wechat_protocol::ordinary_identity(id).ok()?;
    let group_type = field(group, "type")
        .and_then(|s| s.trim().parse::<u32>().ok())
        .unwrap_or(1);
    let count = field(group, "count")
        .and_then(|s| s.trim().parse::<u32>().ok())
        .filter(|&n| (2..=10_000).contains(&n));
    Some(MediaGroupInfo {
        group_type,
        id: id.to_owned(),
        count,
    })
}

pub(crate) fn format_ext_common_info_group_xml(
    group_id: &str,
    count: u32,
) -> anyhow::Result<String> {
    anyhow::ensure!(
        wechat_protocol::ordinary_identity(group_id).is_ok()
            && !group_id.contains(['<', '>', '&', '"', '\'']),
        "Invalid media group id"
    );
    anyhow::ensure!((2..=10_000).contains(&count), "Invalid media group count");
    Ok(format!(
        "<extcommoninfo><groupinfo><type>1</type><id>{group_id}</id><count>{count}</count></groupinfo></extcommoninfo>"
    ))
}

pub(crate) fn format_ext_common_info_xml(
    group: Option<(&str, u32)>,
    quote: Option<wechat_protocol::media_send::MediaQuote>,
) -> anyhow::Result<Option<String>> {
    if group.is_none() && quote.is_none() {
        return Ok(None);
    }
    let mut inner = String::new();
    if let Some(q) = quote {
        let rendered = q.to_string();
        if let Some(stripped) = rendered
            .strip_prefix("<extcommoninfo>")
            .and_then(|s| s.strip_suffix("</extcommoninfo>"))
        {
            inner.push_str(stripped);
        }
    }
    if let Some((group_id, count)) = group {
        let group_xml = format_ext_common_info_group_xml(group_id, count)?;
        if let Some(stripped) = group_xml
            .strip_prefix("<extcommoninfo>")
            .and_then(|s| s.strip_suffix("</extcommoninfo>"))
        {
            inner.push_str(stripped);
        }
    }
    Ok((!inner.is_empty()).then(|| format!("<extcommoninfo>{inner}</extcommoninfo>")))
}

/// Extract `<extcommoninfo><refermsg><svrid>` on incoming/synced image (3), voice (34),
/// video (43/62), or sticker (47) messages.
pub(crate) fn media_quote_server_id(message: &AddMessage, account: &str) -> Option<String> {
    let payload_tag = match message.message_type {
        3 => "img",
        34 => "voicemsg",
        43 | 62 => "videomsg",
        47 => "emoji",
        _ => return None,
    };
    let doc = message_xml(message, account)?;
    let root = doc.root_element();
    if root.tag_name().name() != "msg" || root.tag_name().namespace().is_some() {
        return None;
    }
    child(root, payload_tag)?;
    let ext = child(root, "extcommoninfo")?;
    let refer = child(ext, "refermsg")?;
    let target_id = id(&field(refer, "svrid")?)?;
    if message.server_message_id.as_deref() == Some(&target_id) {
        return None;
    }
    Some(target_id)
}

pub(crate) fn media_group_from_packet(payload: &[u8], account: &str) -> Option<MediaGroupInfo> {
    if payload.is_empty() || payload.len() > crate::pictures::MAX_PACKET {
        return None;
    }
    let msg = wechat_protocol::wire::decode_add_message(payload, account).ok()?;
    if msg.message_type == 3 {
        crate::pictures::group_info(&msg, account)
    } else if matches!(msg.message_type, 43 | 62) {
        crate::videos::group_info(&msg, account)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make(xml: &str, kind: u64) -> AddMessage {
        let packet = crate::fixture_message_kind("peer", "self", xml, 31, 1, kind);
        wechat_protocol::wire::decode_add_message(&packet, "self").unwrap()
    }

    #[test]
    fn quote_excerpt_requires_same_thread_and_projects_only_display_fields() {
        let xml = "<msg><appmsg><type>57</type><title>Comment &amp; more</title><refermsg><type>1</type><svrid>30</svrid><fromusr>peer</fromusr><content>Example &amp; reply</content></refermsg></appmsg></msg>";
        let result = quote(&make(xml, 49), "self").unwrap();
        assert_eq!(result.body, "Comment & more");
        assert_eq!(result.target, "30");
        assert_eq!(
            result.excerpt,
            Some(serde_json::json!({
                "kind":"text", "text":"Example & reply", "truncated":false
            }))
        );
        assert!(quote(
            &make(&xml.replace("<fromusr>peer</fromusr>", ""), 49),
            "self"
        )
        .unwrap()
        .excerpt
        .is_none());
        let card = xml.replace("<type>1</type>", "<type>66</type>").replace(
            "Example &amp; reply",
            "<![CDATA[<msg username='wxid_fixture' nickname='Shared name' bigheadimgurl='https://private.invalid'/>]]>",
        );
        assert_eq!(
            quote(&make(&card, 49), "self").unwrap().excerpt,
            Some(serde_json::json!({"kind":"contact", "text":"Shared name", "truncated":false}))
        );
        let image = xml
            .replace("<type>1</type>", "<type>3</type>")
            .replace("Example &amp; reply", "<![CDATA[<msg><img cdnurl=\"https://private.invalid\" aeskey=\"private-key\"/></msg>]]>");
        assert_eq!(
            quote(&make(&image, 49), "self").unwrap().excerpt,
            Some(serde_json::json!({"kind":"image", "text":null, "truncated":false}))
        );
        let image = image.replace(
            "cdnurl=\"https://private.invalid\" aeskey=\"private-key\"",
            "cdnthumburl=\"opaque_thumb\" cdnthumbaeskey=\"0123456789abcdef0123456789abcdef\" cdnthumblength=\"100\"",
        );
        let image = make(&image, 49);
        let projected = quote(&image, "self").unwrap().excerpt.unwrap();
        assert_eq!(
            projected["image"]["variants"],
            serde_json::json!(["thumbnail"])
        );
        assert!(!projected.to_string().contains("opaque_thumb"));
        assert!(crate::pictures::plan_for(
            &image.raw,
            "self",
            "peer",
            "31",
            crate::pictures::Variant::Thumbnail
        )
        .is_some());
        assert!(crate::pictures::plan_for(
            &image.raw,
            "self",
            "peer",
            "30",
            crate::pictures::Variant::Thumbnail
        )
        .is_none());
        assert!(crate::pictures::plan_for(
            &image.raw,
            "self",
            "foreign",
            "31",
            crate::pictures::Variant::Thumbnail
        )
        .is_none());
        assert!(crate::pictures::plan_for(
            &image.raw,
            "self",
            "peer",
            "31",
            crate::pictures::Variant::Original
        )
        .is_none());
        let sticker = xml.replace("<type>1</type>", "<type>47</type>").replace(
            "Example &amp; reply",
            "<![CDATA[<msg><emoji cdnurl=\"https://wxapp.tc.qq.com/fixture\" len=\"100\" md5=\"0123456789abcdef0123456789abcdef\"/></msg>]]>",
        );
        let sticker = make(&sticker, 49);
        let result = quote(&sticker, "self").unwrap().excerpt.unwrap();
        assert_eq!(
            result["sticker"]["digest"],
            "0123456789abcdef0123456789abcdef"
        );
        assert!(crate::stickers::descriptor_for(&sticker.raw, "self", "peer", "31").is_some());
        assert!(crate::stickers::descriptor_for(&sticker.raw, "self", "peer", "30").is_none());
        let longer = xml.replace("Example &amp; reply", &"你好".repeat(400));
        let truncated = quote(&make(&longer, 49), "self").unwrap().excerpt.unwrap();
        assert_eq!(truncated["truncated"], true);
        assert_eq!(truncated["text"].as_str().unwrap().len(), 1023);
        let link = xml.replace("<type>1</type>", "<type>49</type>").replace(
            "Example &amp; reply",
            "<![CDATA[<msg><appmsg><type>5</type><title>Link preview</title><url>https://example.invalid/embedded?q=one&amp;v=two</url><thumburl>https://private.invalid/no-fetch</thumburl></appmsg></msg>]]>",
        );
        let view = quote(&make(&link, 49), "self").unwrap().excerpt.unwrap();
        assert_eq!(view["kind"], "link");
        assert_eq!(view["text"], "Link preview");
        assert_eq!(
            view["link"]["url"],
            "https://example.invalid/embedded?q=one&v=two"
        );
        assert!(!view.to_string().contains("private.invalid"));
        for unsafe_url in [
            "javascript:alert(1)",
            "file:///private/file",
            "https://user:secret@example.invalid/",
        ] {
            let replacement = link.replace(
                "https://example.invalid/embedded?q=one&amp;v=two",
                unsafe_url,
            );
            let view = quote(&make(&replacement, 49), "self")
                .unwrap()
                .excerpt
                .unwrap();
            assert_eq!(view["text"], "Link preview");
            assert!(view.get("link").is_none());
        }
        let duplicate = link.replace("</url>", "</url><url>https://changed.invalid/</url>");
        assert!(quote(&make(&duplicate, 49), "self")
            .unwrap()
            .excerpt
            .unwrap()
            .get("link")
            .is_none());
        assert!(quote(
            &make(&xml.replace("<fromusr>peer", "<fromusr>foreign"), 49),
            "self"
        )
        .is_none());
        assert!(quote(&make(&xml.replace("<svrid>30", "<svrid>31"), 49), "self").is_none());
        assert!(quote(
            &make(&xml.replace("</svrid>", "</svrid><svrid>2</svrid>"), 49),
            "self"
        )
        .is_none());
        assert!(quote(&make(&format!("<!DOCTYPE msg>{xml}"), 49), "self").is_none());
    }

    #[test]
    fn group_envelope_and_mentions_keep_authoritative_boundaries() {
        let packet = crate::fixture_message("r@chatroom", "self", "member:\nhi", 32, 1);
        let mut message = wechat_protocol::wire::decode_add_message(&packet, "self").unwrap();
        assert_eq!(group_sender(&message, "self"), Some("member"));
        assert_eq!(group_sender(&message, "foreign"), None);
        message.msgsource = Some(
            b"<msgsource><atuserlist><![CDATA[self,member]]></atuserlist></msgsource>".to_vec(),
        );
        assert_eq!(
            mention_ids(&message),
            Some(vec!["member".into(), "self".into()])
        );
        let mut enterprise = message.clone();
        enterprise.peer = "r@qy_g".into();
        enterprise.from = enterprise.peer.clone();
        assert_eq!(mention_ids(&enterprise), mention_ids(&message));
        assert!(group_sender(&enterprise, "self").is_none());
        assert!(!crate::text_send::member_identity(&enterprise.peer));
        enterprise.peer = "r@qy_g.extra".into();
        assert!(mention_ids(&enterprise).is_none());
        message.msgsource =
            Some(b"<msgsource><quote><atuserlist>self</atuserlist></quote></msgsource>".to_vec());
        assert!(mention_ids(&message).is_none());
        message.msgsource = Some(
            b"<msgsource><atuserlist>self</atuserlist><atuserlist>member</atuserlist></msgsource>"
                .to_vec(),
        );
        assert!(mention_ids(&message).is_none());
    }

    #[test]
    fn recall_never_accepts_foreign_session_or_ambiguous_id() {
        let xml = "<sysmsg type='revokemsg'><revokemsg><session>peer</session><newmsgid>30</newmsgid></revokemsg></sysmsg>";
        assert_eq!(recall(&make(xml, 10002), "self"), Some("30".into()));
        assert!(recall(&make(&xml.replace("peer", "elsewhere"), 10002), "self").is_none());
        assert!(recall(
            &make(
                &xml.replace("</newmsgid>", "</newmsgid><newmsgid>2</newmsgid>"),
                10002
            ),
            "self"
        )
        .is_none());
        assert!(recall(&make(xml, 10000), "self").is_none());
    }

    #[test]
    fn direct_transfer_with_empty_party_tags_projects_card_binding_and_params() {
        let pending_xml = concat!(
            "<msg><appmsg><type>2000</type><title>微信转账</title>",
            "<wcpayinfo>",
            "<paysubtype>1</paysubtype>",
            "<feedesc><![CDATA[￥1.00]]></feedesc>",
            "<transcationid><![CDATA[tx_1001]]></transcationid>",
            "<transferid><![CDATA[tf_2002]]></transferid>",
            "<invalidtime>1760000000</invalidtime>",
            "<begintransfertime>1759913600</begintransfertime>",
            "<pay_memo><![CDATA[午饭]]></pay_memo>",
            "<payer_username></payer_username>",
            "<receiver_username></receiver_username>",
            "</wcpayinfo></appmsg></msg>"
        );
        let settled_xml =
            pending_xml.replace("<paysubtype>1</paysubtype>", "<paysubtype>3</paysubtype>");
        let pending_packet = crate::fixture_message_kind("peer", "self", pending_xml, 31, 100, 49);
        let pending_msg =
            wechat_protocol::wire::decode_add_message(&pending_packet, "self").unwrap();
        let settled_packet = crate::fixture_message_kind("peer", "self", &settled_xml, 32, 200, 49);
        let settled_msg =
            wechat_protocol::wire::decode_add_message(&settled_packet, "self").unwrap();

        let card = payment_card(&pending_msg, "self", 2000).unwrap();
        assert_eq!(card["kind"], "transfer");
        assert_eq!(card["amountText"], "￥1.00");
        assert_eq!(card["title"], "午饭");
        assert_eq!(card["initialStatus"], 1);
        assert!(card["protectedPacket"]
            .as_str()
            .is_some_and(|s| !s.is_empty()));

        let (field_p, key_p, upd_p) = payment_binding(&pending_msg, "self", 2000).unwrap();
        assert_eq!(field_p, "paymentKey");
        assert!(upd_p.is_none());

        let (field_s, key_s, upd_s) = payment_binding(&settled_msg, "self", 2000).unwrap();
        assert_eq!(field_s, "paymentKey");
        assert_eq!(key_p, key_s);
        let upd_s = upd_s.unwrap();
        assert_eq!(upd_s["status"], 3);
        assert_eq!(upd_s["kind"], "transfer");

        let (trans_id, transfer_id, invalid_time, other_party, transfer_attach, param_key) =
            extract_transfer_params(&pending_packet, "self", "peer", "31").unwrap();
        assert_eq!(trans_id, "tx_1001");
        assert_eq!(transfer_id, "tf_2002");
        assert_eq!(invalid_time, 1760000000);
        assert_eq!(other_party, "peer");
        assert_eq!(transfer_attach, None);
        assert_eq!(param_key, key_p);
    }

    #[test]
    fn channels_contact_card_projects_channels_kind_without_add_friend() {
        let xml = concat!(
            "<msg><appmsg><type>50</type>",
            "<findernamecard>",
            "<username>v2_060000231003b20faec8@finder</username>",
            "<nickname>示例视频号</nickname>",
            "<avatar>https://wx.qlogo.cn/finder/avatar</avatar>",
            "<auth_icon>1</auth_icon>",
            "<auth_job>官方认证</auth_job>",
            "</findernamecard></appmsg></msg>"
        );
        let msg = make(xml, 49);
        let (body, field, value) = static_card(&msg, "self").unwrap();
        assert_eq!(body, "视频号名片");
        assert_eq!(field, "attachedContact");
        assert_eq!(value["cardKind"], "channels");
        assert_eq!(value["canAddFriend"], false);
        assert_eq!(value["nickname"], "示例视频号");
        assert_eq!(value["authIconType"], 1);
    }

    #[test]
    fn group_note_projects_and_rebuilds_xml() {
        let entries = [wechat_ext_compat::group_notes::StoredNoteEntry {
            user: "self".into(),
            time: "1700000000".into(),
            text: "Alice".into(),
        }];
        let draft = wechat_ext_compat::group_notes::GroupNoteDraft {
            title: "周五聚餐",
            format: Some("姓名"),
            extra: None,
            author: "self",
            note_id: "note_1",
            starts: true,
            entries: &entries,
        };
        let (xml, rendered) = wechat_ext_compat::group_notes::build_group_note_xml("self", &draft);
        assert!(rendered.contains("周五聚餐"));
        let full_xml = format!("<msg>{xml}</msg>");
        let msg = make(&full_xml, 49);
        let (body, note) = group_note(&msg, "self").unwrap();
        assert!(body.contains("1. Alice"));
        assert_eq!(note["noteId"], "note_1");
        assert_eq!(note["entries"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn upload_notice_and_overwrite_new_msg_id_project_in_sync_page() {
        let notice_xml = "<msg><appmsg><type>74</type><title>report.pdf</title><appattach><totallen>4096</totallen></appattach></appmsg></msg>";
        let file_xml = "<msg><appmsg><type>130</type><title>report.pdf</title><appattach><totallen>4096</totallen><overwrite_newmsgid>801</overwrite_newmsgid><cdnattachurl>30570201</cdnattachurl><aeskey>000102030405060708090a0b0c0d0e0f</aeskey></appattach></appmsg></msg>";
        let pat_xml = "<sysmsg type=\"pat\"><pat><fromusername>self</fromusername><pattedusername>peer</pattedusername></pat></sysmsg>";
        let packet = crate::pack_sync(
            &[
                (
                    5,
                    crate::fixture_message_kind("peer", "self", notice_xml, 801, 100, 49),
                ),
                (
                    5,
                    crate::fixture_message_kind("peer", "self", file_xml, 802, 101, 49),
                ),
                (
                    5,
                    crate::fixture_message_kind("peer", "self", pat_xml, 803, 102, 10002),
                ),
            ],
            1,
            0,
        )
        .unwrap();
        let projected: serde_json::Value =
            serde_json::from_slice(&crate::decode_page(&packet, &[], "self").unwrap()).unwrap();
        let msgs = projected["messages"].as_array().unwrap();
        assert_eq!(msgs.len(), 3);
        assert_eq!(msgs[0]["attachedFile"]["uploading"], true);
        assert_eq!(msgs[1]["overwriteNewMsgId"], "801");
        assert_eq!(msgs[2]["countsAsUnread"], false);
        assert_eq!(msgs[2]["recallWindowSeconds"], 120);
        assert_eq!(msgs[2]["outgoing"], true);

        let recall_xml = "<sysmsg type='revokemsg'><revokemsg><session>peer</session><newmsgid>801</newmsgid></revokemsg></sysmsg>";
        let recall = |id| {
            (
                5,
                crate::fixture_message_kind("peer", "self", recall_xml, id, 103, 10002),
            )
        };
        let packet = crate::pack_sync(
            &[
                recall(804),
                (
                    5,
                    crate::fixture_message_kind("peer", "self", file_xml, 802, 101, 49),
                ),
                recall(805),
                recall(806),
            ],
            2,
            0,
        )
        .unwrap();
        let page: serde_json::Value =
            serde_json::from_slice(&crate::decode_page(&packet, &[], "self").unwrap()).unwrap();
        assert_eq!(page["recallOffsets"], serde_json::json!([0, 1, 1]));
        assert_eq!(page["recalls"].as_array().unwrap().len(), 3);
    }

    #[test]
    fn music_card_type3_and_type76_roundtrip_and_reject_invalid() {
        let fields_t3 = crate::text_send::MusicCardFields {
            subtype: 3,
            title: "Fixture Song".into(),
            url: "https://example.invalid/song/1".into(),
            singer: Some("Fixture Artist".into()),
            album: Some("Fixture Album".into()),
            cover_url: Some("https://example.invalid/cover.jpg".into()),
            data_url: Some("https://example.invalid/audio.mp3".into()),
            low_data_url: Some("https://example.invalid/audio_low.mp3".into()),
            low_url: Some("https://example.invalid/song_low/1".into()),
            app_id: Some("wx5aa333606550dfd5".into()),
            app_name: Some("QQ音乐".into()),
            mid: Some("00123456".into()),
            duration_ms: Some(245_000),
            genre: Some("Pop".into()),
            issue_date: Some("2025-01-01".into()),
            identification: Some("id_1".into()),
            ext_info: Some("ext_1".into()),
            lyric: Some("[00:00.00]Fixture".into()),
            mv_object_id: None,
            mv_nonce_id: None,
            mv_maker_nickname: None,
            mv_operation_url: None,
        };
        let xml_t3 = fields_t3.build("self").expect("valid type 3 music xml");
        let full_t3 = format!("<msg>{xml_t3}</msg>");
        let msg_t3 = make(&full_t3, 49);
        let card_t3 = link_card(&msg_t3, "self").expect("type 3 music projection");
        assert_eq!(card_t3["kind"], "music");
        assert_eq!(card_t3["title"], "Fixture Song");
        assert_eq!(card_t3["source"], "QQ音乐");
        assert_eq!(card_t3["music"]["subtype"], 3);
        assert_eq!(card_t3["music"]["singer"], "Fixture Artist");
        assert_eq!(card_t3["music"]["album"], "Fixture Album");
        assert_eq!(
            card_t3["music"]["coverURL"],
            "https://example.invalid/cover.jpg"
        );
        assert_eq!(
            card_t3["music"]["dataURL"],
            "https://example.invalid/audio.mp3"
        );
        assert_eq!(card_t3["music"]["appID"], "wx5aa333606550dfd5");
        assert_eq!(card_t3["music"]["appName"], "QQ音乐");
        assert_eq!(card_t3["music"]["durationMS"], 245_000);
        assert_eq!(card_t3["music"]["mid"], "00123456");
        assert_eq!(card_t3["music"]["genre"], "Pop");
        assert_eq!(card_t3["music"]["extInfo"], "ext_1");
        let raw_xml = card_t3["music"]["rawXML"].as_str().unwrap();
        assert!(raw_xml.contains("<songalbumurl>https://example.invalid/cover.jpg</songalbumurl>"));
        assert!(raw_xml.contains("<dataurl>https://example.invalid/audio.mp3</dataurl>"));

        let fields_t76 = crate::text_send::MusicCardFields {
            subtype: 76,
            title: "MV Song".into(),
            url: "https://example.invalid/mv/2".into(),
            singer: Some("MV Singer".into()),
            album: None,
            cover_url: Some("https://example.invalid/mv_cover.jpg".into()),
            data_url: None,
            low_data_url: None,
            low_url: None,
            app_id: Some("wx8dd6ecd81906fd84".into()),
            app_name: Some("网易云音乐".into()),
            mid: None,
            duration_ms: Some(180_000),
            genre: None,
            issue_date: None,
            identification: None,
            ext_info: None,
            lyric: None,
            mv_object_id: Some("obj_123".into()),
            mv_nonce_id: Some("nonce_456".into()),
            mv_maker_nickname: Some("Creator".into()),
            mv_operation_url: Some("https://example.invalid/op".into()),
        };
        let xml_t76 = fields_t76.build("self").expect("valid type 76 music xml");
        let full_t76 = format!("<msg>{xml_t76}</msg>");
        let msg_t76 = make(&full_t76, 49);
        let card_t76 = link_card(&msg_t76, "self").expect("type 76 music projection");
        assert_eq!(card_t76["kind"], "music");
        assert_eq!(card_t76["music"]["subtype"], 76);
        assert_eq!(card_t76["music"]["mvObjectID"], "obj_123");
        assert_eq!(card_t76["music"]["mvNonceID"], "nonce_456");
        assert_eq!(card_t76["music"]["mvMakerNickname"], "Creator");
        assert_eq!(
            card_t76["music"]["mvOperationURL"],
            "https://example.invalid/op"
        );

        let mut bad_subtype = fields_t3;
        bad_subtype.subtype = 5;
        assert!(bad_subtype.build("self").is_none());
        let mut bad_url = bad_subtype;
        bad_url.subtype = 3;
        bad_url.url = "javascript:alert(1)".into();
        assert!(bad_url.build("self").is_none());
    }

    #[test]
    fn media_group_parses_image_and_video_extcommoninfo_and_group_chat_envelope() {
        let img_xml = "<msg><img cdnmidimgurl=\"opaque-img\" aeskey=\"000102030405060708090a0b0c0d0e0f\" length=\"1200\"/><extcommoninfo><groupinfo><type>1</type><id>grp-001</id><count>43</count></groupinfo></extcommoninfo></msg>";
        let img_pkt = crate::fixture_message_kind("peer", "self", img_xml, 31, 1, 3);
        let img_info = media_group_from_packet(&img_pkt, "self").expect("image groupinfo");
        assert_eq!(img_info.group_type, 1);
        assert_eq!(img_info.id, "grp-001");
        assert_eq!(img_info.count, Some(43));

        let vid_xml = "<msg><videomsg cdnvideourl=\"opaque-vid\" aeskey=\"01010101010101010101010101010101\" length=\"200\" playlength=\"5\"/><extcommoninfo><groupinfo><type>1</type><id>grp-001</id><count>43</count></groupinfo></extcommoninfo></msg>";
        let vid_pkt = crate::fixture_message_kind("peer", "self", vid_xml, 32, 2, 43);
        let vid_info = media_group_from_packet(&vid_pkt, "self").expect("video groupinfo");
        assert_eq!(vid_info, img_info);

        let room_body = format!("member1:\n{img_xml}");
        let room_pkt = crate::fixture_message_kind("room@chatroom", "self", &room_body, 33, 3, 3);
        let room_info = media_group_from_packet(&room_pkt, "self").expect("room groupinfo");
        assert_eq!(room_info, img_info);

        let plain_img = "<msg><img cdnmidimgurl=\"opaque-img\" aeskey=\"000102030405060708090a0b0c0d0e0f\" length=\"1200\"/></msg>";
        let plain_pkt = crate::fixture_message_kind("peer", "self", plain_img, 34, 4, 3);
        assert!(media_group_from_packet(&plain_pkt, "self").is_none());

        let empty_id_xml = "<msg><img cdnmidimgurl=\"opaque-img\" aeskey=\"000102030405060708090a0b0c0d0e0f\" length=\"1200\"/><extcommoninfo><groupinfo><type>1</type><id>   </id><count>3</count></groupinfo></extcommoninfo></msg>";
        let empty_id_pkt = crate::fixture_message_kind("peer", "self", empty_id_xml, 35, 5, 3);
        assert!(media_group_from_packet(&empty_id_pkt, "self").is_none());

        let sync_batch = wechat_protocol::wire::SyncBatch {
            commands: vec![
                wechat_protocol::wire::SyncCommand {
                    id: 5,
                    payload: img_pkt,
                },
                wechat_protocol::wire::SyncCommand {
                    id: 5,
                    payload: vid_pkt,
                },
                wechat_protocol::wire::SyncCommand {
                    id: 5,
                    payload: plain_pkt,
                },
            ],
            code: 0,
            flags: 0,
            cursor: vec![],
            continuation: false,
        };
        let bytes = crate::project_batch(sync_batch, "self").expect("sync batch json");
        let batch: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(batch["messages"][0]["imageGroupID"], "grp-001");
        assert_eq!(batch["messages"][0]["imageGroupCount"], 43);
        assert_eq!(batch["messages"][1]["imageGroupID"], "grp-001");
        assert_eq!(batch["messages"][1]["imageGroupCount"], 43);
        assert!(batch["messages"][2]["imageGroupID"].is_null());
        assert!(batch["messages"][2]["imageGroupCount"].is_null());
    }

    #[test]
    fn service_push_318767153_template_projects_title_lines_source_and_url() {
        let xml = r#"<msg><appmsg appid="" sdkver="0"><title>安全提醒</title><des>登录提醒</des><type>0</type><url>https://mp.weixin.qq.com/s/security-1</url><mmreader><publisher><nickname>微信官号助手</nickname></publisher><template_header><title>账号登录提醒</title><display_name>微信官号助手</display_name><first_data>你的微信账号刚刚在新设备登录</first_data></template_header><template_detail><line_content><topline><key><word>登录时间</word></key><value><word>2026-12-15 13:10</word></value></topline><lines><line><key><word>登录设备：</word></key><value><word>iPhone 16 Pro</word></value></line><line><key><word>登录地点</word></key><value><word>上海</word></value></line></lines></line_content><opitems><opitem><word>查看详情</word><url>https://mp.weixin.qq.com/s/detail-1</url></opitem></opitems></template_detail></mmreader></appmsg></msg>"#;
        let pkt = crate::fixture_message_kind("weixinguanhaozhushou", "self", xml, 91, 1, 318767153);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        let card = service_push_card(&msg, "self").expect("318767153 template card");
        assert_eq!(card["kind"], "notice");
        assert_eq!(card["title"], "账号登录提醒");
        assert_eq!(card["source"], "微信官号助手");
        assert_eq!(card["url"], "https://mp.weixin.qq.com/s/security-1");
        let summary = card["summary"].as_str().unwrap();
        assert!(summary.contains("你的微信账号刚刚在新设备登录"));
        assert!(summary.contains("登录时间：2026-12-15 13:10"));
        assert!(summary.contains("登录设备：iPhone 16 Pro"));
        assert!(summary.contains("登录地点：上海"));

        let sync_batch = wechat_protocol::wire::SyncBatch {
            commands: vec![wechat_protocol::wire::SyncCommand { id: 5, payload: pkt }],
            code: 0,
            flags: 0,
            cursor: vec![],
            continuation: false,
        };
        let bytes = crate::project_batch(sync_batch, "self").unwrap();
        let batch: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(batch["messages"][0]["body"], "链接卡片");
        assert_eq!(batch["messages"][0]["attachedLink"]["kind"], "notice");
        assert!(batch["messages"][0]["forwardAppType"].is_null());
    }

    #[test]
    fn service_push_285212721_multi_article_projects_headlines_and_url() {
        let xml = r#"<msg><appmsg><title>今日推送</title><type>0</type><mmreader><publisher><nickname>官方服务号</nickname></publisher><category count="3"><item><title>头条文章</title><digest>这是头条摘要</digest><url>https://mp.weixin.qq.com/s/head-1</url></item><item><title>次条消息</title><url>https://mp.weixin.qq.com/s/sub-2</url></item><item><title>第三条消息</title><url>https://mp.weixin.qq.com/s/sub-3</url></item></category></mmreader></appmsg></msg>"#;
        let pkt = crate::fixture_message_kind("gh_service_123", "self", xml, 92, 2, 285212721);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        let card = service_push_card(&msg, "self").expect("285212721 multi-article card");
        assert_eq!(card["kind"], "notice");
        assert_eq!(card["title"], "头条文章");
        assert_eq!(card["source"], "官方服务号");
        assert_eq!(card["url"], "https://mp.weixin.qq.com/s/head-1");
        let summary = card["summary"].as_str().unwrap();
        assert!(summary.contains("这是头条摘要"));
        assert!(summary.contains("• 次条消息"));
        assert!(summary.contains("• 第三条消息"));
    }

    #[test]
    fn service_push_type49_mmreader_type0_projects_without_affecting_ordinary_links() {
        let mm_xml = r#"<msg><appmsg><type>0</type><mmreader><template_header><title>服务变更通知</title></template_header><template_detail><line_content><lines><line><key><word>状态</word></key><value><word>已生效</word></value></line></lines></line_content><opitems><opitem><url>https://mp.weixin.qq.com/s/op-1</url></opitem></opitems></template_detail></mmreader></appmsg></msg>"#;
        let mm_pkt = crate::fixture_message_kind("weixinguanhaozhushou", "self", mm_xml, 93, 3, 49);
        let mm_msg = wechat_protocol::wire::decode_add_message(&mm_pkt, "self").unwrap();
        let mm_card = service_push_card(&mm_msg, "self").expect("type 49 mmreader notice");
        assert_eq!(mm_card["kind"], "notice");
        assert_eq!(mm_card["url"], "https://mp.weixin.qq.com/s/op-1");

        let link_xml = r#"<msg><appmsg><title>普通网页</title><des>说明</des><type>5</type><url>https://example.invalid/page</url></appmsg></msg>"#;
        let link_pkt = crate::fixture_message_kind("peer", "self", link_xml, 94, 4, 49);
        let link_msg = wechat_protocol::wire::decode_add_message(&link_pkt, "self").unwrap();
        assert!(service_push_card(&link_msg, "self").is_none());
        let normal_card = link_card(&link_msg, "self").expect("ordinary type 5 link");
        assert_eq!(normal_card["kind"], "link");
    }

    #[test]
    fn service_push_bank_header_and_appmsg_des_url_projects_template_summary_and_url() {
        let xml = r#"<msg><appmsg><title>动账通知</title><des>您的尾号3098账户支出21.25元</des><type>0</type><url>https://wap.psbc.com/detail?id=1</url><mmreader><template_header><display_name>中国邮政储蓄银行</display_name><title>交易提醒</title></template_header><template_detail><opitems><opitem><word>查看详情</word></opitem></opitems></template_detail></mmreader></appmsg></msg>"#;
        let pkt = crate::fixture_message_kind("gh_psbc", "self", xml, 96, 6, 49);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        let card = service_push_card(&msg, "self").expect("bank push card");
        assert_eq!(card["title"], "交易提醒");
        assert_eq!(card["url"], "https://wap.psbc.com/detail?id=1");
        assert!(card["summary"].as_str().unwrap_or("").contains("支出21.25元"));
        assert_eq!(card["templateCard"]["displayName"], "中国邮政储蓄银行");

        let mp_xml = r#"<msg><appmsg><title>服务提醒</title><type>0</type><weappinfo><username>gh_bank@app</username><appid>wx1234567890abcdef</appid><pagepath>pages/bill/index</pagepath></weappinfo><mmreader><template_header><display_name>中国邮政储蓄银行</display_name><title>电子回单</title></template_header><template_detail><content>点击查看电子回单明细</content></template_detail></mmreader></appmsg></msg>"#;
        let mp_pkt = crate::fixture_message_kind("gh_psbc", "self", mp_xml, 97, 7, 49);
        let mp_msg = wechat_protocol::wire::decode_add_message(&mp_pkt, "self").unwrap();
        let mp_card = service_push_card(&mp_msg, "self").expect("weapp fallback card");
        assert_eq!(mp_card["templateCard"]["actions"][0]["word"], "查看详情");
        assert_eq!(mp_card["templateCard"]["actions"][0]["weappUsername"], "gh_bank@app");
    }

    #[test]
    fn werun_type49_subtype21_projects_rank_card() {
        let xml = r#"<msg><appmsg appid="" sdkver="0"><title>张瑞婕 夺得 12月15日排行榜冠军</title><type>21</type><hardware><messagenodeinfo><rankid>rank_1215</rankid><rankinfo><rank><ranktitle>名次</ranktitle><rankdisplay>36</rankdisplay></rank><score><scoretitle>步数</scoretitle><scoredisplay>843</scoredisplay></score></rankinfo></messagenodeinfo><rankview><championusername>wxid_champ</championusername></rankview></hardware></appmsg></msg>"#;
        let pkt = crate::fixture_message_kind("gh_43f2581f6fd6", "self", xml, 95, 5, 49);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        let (subtype, summary) = application_preview(&msg, "self").expect("appmsg preview");
        assert_eq!(subtype, 21);
        assert!(summary.as_deref().unwrap_or("").contains("名次 36"));
        let card = werun_rank_card(&msg, "self").expect("werun rank card");
        assert_eq!(card["rankTitle"], "名次");
        assert_eq!(card["rankDisplay"], "36");
        assert_eq!(card["scoreTitle"], "步数");
        assert_eq!(card["scoreDisplay"], "843");
        assert_eq!(card["championTitle"], "张瑞婕 夺得 12月15日排行榜冠军");
        assert_eq!(card["championUsername"], "wxid_champ");
        assert_eq!(card["rankId"], "rank_1215");
    }

    #[test]
    fn werun_type49_subtype21_projects_native_8081_hardwareinfo_xml() {
        let xml = r#"<msg><appmsg appid="" sdkver="0"><title>夺得12月15日排行榜冠军</title><type>21</type><hardwareinfo><messagenodeinfo><rankinfo><rankid>rank_8081</rankid><rank><ranktitle>名次</ranktitle><rankdisplay>36</rankdisplay></rank><score><scoretitle>步数</scoretitle><scoredisplay>843</scoredisplay></score></rankinfo><tipdisplay>夺得12月15日排行榜冠军</tipdisplay><championusername>wxid_champ</championusername></messagenodeinfo></hardwareinfo></appmsg></msg>"#;
        let pkt = crate::fixture_message_kind("gh_43f2581f6fd6", "self", xml, 96, 5, 49);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        let (subtype, summary) = application_preview(&msg, "self").expect("appmsg preview");
        assert_eq!(subtype, 21);
        assert!(summary.as_deref().unwrap_or("").contains("名次 36"));
        let card = werun_rank_card(&msg, "self").expect("werun rank card");
        assert_eq!(card["rankTitle"], "名次");
        assert_eq!(card["rankDisplay"], "36");
        assert_eq!(card["scoreTitle"], "步数");
        assert_eq!(card["scoreDisplay"], "843");
        assert_eq!(card["championTitle"], "夺得12月15日排行榜冠军");
        assert_eq!(card["championUsername"], "wxid_champ");
        assert_eq!(card["rankId"], "rank_8081");
    }

    #[test]
    fn werun_type49_subtype21_extracts_rankview_rankinfolist_and_champion_nickname() {
        let xml = r#"<msg><appmsg appid="" sdkver="0"><title>夺得12月16日排行榜冠军</title><type>21</type><hardwareinfo><messagenodeinfo><tipdisplay>夺得12月16日排行榜冠军</tipdisplay></messagenodeinfo><rankview><rankid>rank_rv_1216</rankid><rankinfolist><rankinfo><username>wxid_champ2</username><nickname>张瑞婕</nickname><rank><ranktitle>名次</ranktitle><rankdisplay>1</rankdisplay></rank><score><scoretitle>步数</scoretitle><scoredisplay>12888</scoredisplay></score></rankinfo><rankinfo><username>self</username><nickname>Me</nickname><rank><ranktitle>名次</ranktitle><rankdisplay>14</rankdisplay></rank><score><scoretitle>步数</scoretitle><scoredisplay>2667</scoredisplay></score></rankinfo></rankinfolist><championinfo><coverimgurl>https://cdn.example/cover.jpg</coverimgurl></championinfo></rankview></hardwareinfo></appmsg></msg>"#;
        let pkt = crate::fixture_message_kind("gh_43f2581f6fd6", "self", xml, 97, 5, 49);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        let (subtype, summary) = application_preview(&msg, "self").expect("appmsg preview");
        assert_eq!(subtype, 21);
        assert!(summary.as_deref().unwrap_or("").contains("名次 14"));
        let card = werun_rank_card(&msg, "self").expect("werun rank card");
        assert_eq!(card["rankDisplay"], "14");
        assert_eq!(card["scoreDisplay"], "2667");
        assert_eq!(card["championUsername"], "wxid_champ2");
        assert_eq!(card["championNickname"], "张瑞婕");
        assert_eq!(card["rankId"], "rank_rv_1216");
        assert_eq!(card["thumbUrl"], "https://cdn.example/cover.jpg");
    }

    #[test]
    fn linked_plain_notice_extracts_sentence_and_rejects_unsafe_tags() {
        let restricted = "Your account has been restricted. Tap <a href=\"https://security.wechat.com/x\">Learn More</a>.";
        let pkt = crate::fixture_message_kind("123@chatroom", "self", restricted, 200, 1, 10000);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        assert_eq!(
            plain_system_notice(&msg, "self").as_deref(),
            Some("Your account has been restricted. Tap Learn More.")
        );
        for bad in [
            "You recalled <a href=\"weixin://revoke_edit\">Edit</a>",
            "<sysmsg type=\"x\"><a href=\"https://y\">z</a></sysmsg>",
            "text <img src=\"x\"/> <a href=\"https://y\">z</a>",
            "text <a href=\"https://y\"",
            "<a href=\"https://y\"></a>",
        ] {
            let pkt = crate::fixture_message_kind("123@chatroom", "self", bad, 201, 2, 10000);
            let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
            assert_eq!(plain_system_notice(&msg, "self"), None, "{bad}");
        }
    }

    #[test]
    fn template_and_group_pin_system_notices_project_cleanly() {
        let pin_xml = "<sysmsg type=\"mmchatroomtopmsg\"><mmchatroomtopmsg><op>1</op><nickname>Alice</nickname><username>wxid_a</username></mmchatroomtopmsg></sysmsg>";
        let pkt = crate::fixture_message_kind("123@chatroom", "self", pin_xml, 202, 3, 10002);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        assert_eq!(
            template_system_notice(&msg, "self").as_deref(),
            Some("\"Alice\" 置顶了一条消息")
        );

        let tmpl_xml = "<sysmsg type=\"sysmsgtemplate\"><sysmsgtemplate><content_template type=\"tmpl_type_profile\"><template>$username$ 邀请 $names$ 加入了群聊</template><link_list><link name=\"username\" type=\"link_profile\"><memberlist><member><nickname>Bob</nickname></member></memberlist></link><link name=\"names\" type=\"link_profile\"><separator>、</separator><memberlist><member><nickname>Carol</nickname></member><member><nickname>Dave</nickname></member></memberlist></link></link_list></content_template></sysmsgtemplate></sysmsg>";
        let pkt = crate::fixture_message_kind("123@chatroom", "self", tmpl_xml, 203, 4, 10002);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        assert_eq!(
            template_system_notice(&msg, "self").as_deref(),
            Some("Bob 邀请 Carol、Dave 加入了群聊")
        );

        let other_xml = "<sysmsg type=\"sysmsgtemplate\"><sysmsgtemplate><content_template type=\"unknown\"><pc_plain>群公告已更新</pc_plain></content_template></sysmsgtemplate></sysmsg>";
        let pkt = crate::fixture_message_kind("123@chatroom", "self", other_xml, 204, 5, 10002);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        assert_eq!(
            template_system_notice(&msg, "self").as_deref(),
            Some("群公告已更新")
        );
    }

    #[test]
    fn security_check_and_due_reminder_cards_parse() {
        let sec_xml = "<sysmsg type=\"secmsg\"><secmsg><chatname>wxid_peer</chatname><newmsgid>9988</newmsgid><bubble_type>1</bubble_type><risk_file_flag>2</risk_file_flag><risk_warning_url>https://security.wechat.com/warn</risk_warning_url></secmsg></sysmsg>";
        let pkt = crate::fixture_message_kind("wxid_peer", "self", sec_xml, 205, 6, 10002);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        let sec = security_check_notice(&msg, "self").expect("secmsg");
        assert_eq!(sec["threadID"], "wxid_peer");
        assert_eq!(sec["serverID"], "9988");
        assert_eq!(sec["bubbleType"], 1);
        assert_eq!(sec["riskFileFlag"], 2);

        let rem_xml = "<msg><appmsg><title>回复合同</title><type>5</type><mmreader><template_detail><line_content><topline><value><word>消息提醒</word></value></topline><lines><line><key><word>时间</word></key><value><word>2026-12-28 09:00</word></value></line></lines></line_content></template_detail></mmreader><extinfo><schedule_username>wxid_peer</schedule_username><schedule_newmsgid>7766</schedule_newmsgid><schedule_content>记得确认</schedule_content></extinfo></appmsg></msg>";
        let pkt = crate::fixture_message_kind("notifymessage", "self", rem_xml, 206, 7, 49);
        let msg = wechat_protocol::wire::decode_add_message(&pkt, "self").unwrap();
        let (summary, due) = due_reminder_card(&msg, "self").expect("due reminder");
        assert!(summary.contains("提醒"));
        assert_eq!(due["threadID"], "wxid_peer");
        assert_eq!(due["serverID"], "7766");
        assert_eq!(due["text"], "记得确认");
        assert_eq!(due["scheduledTime"], "2026-12-28 09:00");
    }
}

/// Project `<sysmsg type="mmchatroomtopmsg">` and `<sysmsg type="sysmsgtemplate">`
/// system notices into non-unread readable sentences (aligned with upstream #1525).
pub(crate) fn template_system_notice(message: &AddMessage, account: &str) -> Option<String> {
    if message.message_type != 10002 {
        return None;
    }
    let doc = message_xml(message, account)?;
    let root = doc.root_element();
    if root.tag_name().name() != "sysmsg" || root.tag_name().namespace().is_some() {
        return None;
    }
    match root.attribute("type") {
        Some("mmchatroomtopmsg") => {
            let notice = child(root, "mmchatroomtopmsg")?;
            let op = field(notice, "op")?.trim().parse::<i32>().ok()?;
            if op == 0 {
                return None;
            }
            let pinned = op == 1;
            let username = field(notice, "username").unwrap_or_default();
            let nickname = field(notice, "nickname").unwrap_or_default();
            if username == account {
                return Some(
                    if pinned {
                        "你置顶了一条消息"
                    } else {
                        "你移除了置顶消息"
                    }
                    .to_owned(),
                );
            }
            let name = [nickname.as_str(), username.as_str()]
                .into_iter()
                .find(|s| !s.trim().is_empty())?;
            Some(if pinned {
                format!("\"{name}\" 置顶了一条消息")
            } else {
                format!("\"{name}\" 移除了置顶消息")
            })
        }
        Some("sysmsgtemplate") => {
            let body = child(root, "sysmsgtemplate")?;
            let tmpl = child(body, "content_template")?;
            let tmpl_type = tmpl.attribute("type").unwrap_or("");
            let expand = matches!(
                tmpl_type,
                "tmpl_type_profile"
                    | "tmpl_type_profilewithrevoke"
                    | "tmpl_type_profilewithrevokeqrcode"
            );
            let has_markup = |t: &str| t.contains("_wc_custom_link_") || t.contains('<');
            if !expand {
                let pc_plain = field(tmpl, "pc_plain")?;
                let trimmed = pc_plain.trim();
                return (!trimmed.is_empty() && trimmed.len() <= 16 * 1024 && !has_markup(trimmed))
                    .then(|| trimmed.to_owned());
            }
            let raw_tmpl = field(tmpl, "template")?;
            if raw_tmpl.trim().is_empty() || raw_tmpl.len() > 16 * 1024 || has_markup(&raw_tmpl) {
                return None;
            }
            let mut links = std::collections::BTreeMap::<String, String>::new();
            if let Some(link_list) = child(tmpl, "link_list") {
                for link in link_list
                    .children()
                    .filter(|n| n.is_element() && n.tag_name().name() == "link")
                {
                    let Some(name) = link.attribute("name").map(str::trim).filter(|s| !s.is_empty())
                    else {
                        continue;
                    };
                    let replacement = match link.attribute("type") {
                        Some("link_plain") => field(link, "plain").unwrap_or_default(),
                        Some("link_profile") => {
                            let sep = field(link, "separator").unwrap_or_default();
                            let names: Vec<String> = child(link, "memberlist")
                                .into_iter()
                                .flat_map(|ml| ml.children())
                                .filter(|n| n.is_element() && n.tag_name().name() == "member")
                                .filter_map(|member| {
                                    field(member, "nickname")
                                        .filter(|s| !s.trim().is_empty())
                                        .or_else(|| {
                                            field(member, "username")
                                                .filter(|s| !s.trim().is_empty())
                                        })
                                })
                                .collect();
                            names.join(&sep)
                        }
                        Some("link_history") => field(link, "title").unwrap_or_default(),
                        _ => String::new(),
                    };
                    links.insert(name.to_owned(), replacement);
                }
            }
            let mut out = String::with_capacity(raw_tmpl.len());
            let mut rest = raw_tmpl.as_str();
            while let Some(start) = rest.find('$') {
                out.push_str(&rest[..start]);
                let after = &rest[start + 1..];
                let Some(end) = after.find('$') else {
                    out.push('$');
                    rest = after;
                    continue;
                };
                let key = &after[..end];
                let is_name = key.bytes().enumerate().all(|(i, b)| {
                    if i == 0 {
                        b.is_ascii_alphabetic() || b == b'_'
                    } else {
                        b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-')
                    }
                });
                if !key.is_empty() && is_name {
                    let val = links.get(key)?;
                    out.push_str(val);
                    rest = &after[end + 1..];
                } else {
                    out.push('$');
                    rest = after;
                }
            }
            out.push_str(rest);
            let trimmed = out.trim();
            (!trimmed.is_empty() && trimmed.len() <= 16 * 1024).then(|| trimmed.to_owned())
        }
        _ => None,
    }
}

/// Parse `<sysmsg type="secmsg">` safety check metadata (aligned with upstream #1545).
pub(crate) fn security_check_notice(
    message: &AddMessage,
    account: &str,
) -> Option<serde_json::Value> {
    if message.message_type != 10002 {
        return None;
    }
    let doc = message_xml(message, account)?;
    let root = doc.root_element();
    if root.tag_name().name() != "sysmsg"
        || root.tag_name().namespace().is_some()
        || root.attribute("type") != Some("secmsg")
    {
        return None;
    }
    let sec = child(root, "secmsg")?;
    let server_id = field(sec, "newmsgid").and_then(|s| id(&s))?;
    let thread_id = field(sec, "chatname")
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| message.peer.clone());
    if thread_id.is_empty()
        || thread_id.len() > 512
        || thread_id.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return None;
    }
    let mut out = serde_json::json!({
        "threadID": thread_id,
        "serverID": server_id,
    });
    for (xml_key, json_key) in [
        ("bubble_type", "bubbleType"),
        ("preview_type", "previewType"),
        ("fr_type", "frType"),
        ("risk_file_flag", "riskFileFlag"),
        ("fold_reduce", "foldReduce"),
        ("block_range", "blockRange"),
        ("unread_media_expired", "unreadMediaExpired"),
    ] {
        if let Some(val) = field(sec, xml_key).and_then(|s| s.trim().parse::<i64>().ok()) {
            out[json_key] = serde_json::json!(val);
        }
    }
    for (xml_key, json_key) in [
        ("risk_file_md5_list", "riskFileMd5List"),
        ("risk_warning_url", "riskWarningUrl"),
    ] {
        if let Some(val) = field(sec, xml_key).filter(|s| !s.trim().is_empty() && s.len() <= 2048) {
            out[json_key] = serde_json::json!(val.trim());
        }
    }
    Some(out)
}

/// Parse due message-reminder notification cards (`type = 49, subtype = 5`,
/// aligned with upstream #1520). Favorite reminders (`schedule_favid > 0`) are skipped.
pub(crate) fn due_reminder_card(
    message: &AddMessage,
    account: &str,
) -> Option<(String, serde_json::Value)> {
    if message.message_type != 49 {
        return None;
    }
    let doc = message_xml(message, account)?;
    let app = link_app(doc.root_element())?;
    if field(app, "type")?.trim() != "5" {
        return None;
    }
    let is_delivery_thread = matches!(
        message.peer.as_str(),
        "notifymessage" | "weixin" | "newsapp" | "service_notification"
    );
    let schedule_container = doc.descendants().find(|n| {
        n.is_element()
            && (child(*n, "schedule_newmsgid").is_some()
                || child(*n, "schedule_username").is_some()
                || child(*n, "schedule_content").is_some())
    });
    let container = schedule_container?;
    if !is_delivery_thread && child(container, "schedule_username").is_none() {
        return None;
    }
    if let Some(fav_id) = field(container, "schedule_favid")
        .and_then(|s| s.trim().parse::<u64>().ok())
    {
        if fav_id > 0 {
            return None;
        }
    }
    let target_thread = field(container, "schedule_username")
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty() && s.len() <= 256 && !s.chars().any(|c| c.is_control() || c.is_whitespace()))?;
    let target_server_id = field(container, "schedule_newmsgid").and_then(|s| id(&s))?;
    let title = field(app, "title").unwrap_or_default();
    let text = field(container, "schedule_content").unwrap_or_default();
    let scheduled_time = doc
        .descendants()
        .find(|n| {
            n.is_element()
                && n.tag_name().name() == "line"
                && child(*n, "key")
                    .and_then(|k| field(k, "word"))
                    .is_some_and(|w| {
                        let wl = w.to_ascii_lowercase();
                        w.contains("时间") || wl.contains("time")
                    })
        })
        .and_then(|line| child(line, "value").and_then(|v| field(v, "word")));
    let summary = if !text.trim().is_empty() {
        format!("消息提醒：{text}")
    } else if !title.trim().is_empty() {
        format!("消息提醒：{title}")
    } else {
        "消息提醒".to_owned()
    };
    let mut payload = serde_json::json!({
        "threadID": target_thread,
        "serverID": target_server_id,
    });
    if !title.trim().is_empty() {
        payload["title"] = serde_json::json!(title.trim());
    }
    if !text.trim().is_empty() {
        payload["text"] = serde_json::json!(text.trim());
    }
    if let Some(t) = scheduled_time.filter(|s| !s.trim().is_empty()) {
        payload["scheduledTime"] = serde_json::json!(t.trim());
    }
    Some((summary, payload))
}
