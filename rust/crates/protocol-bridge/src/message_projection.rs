//! Narrow app-message display projection. This does not follow links or
//! reuse received XML as an outgoing message.

use roxmltree::{Document, Node, ParsingOptions};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use wechat_protocol::wire::AddMessage;

fn child<'a, 'i>(node: Node<'a, 'i>, name: &str) -> Option<Node<'a, 'i>> {
    let mut matches = node
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == name);
    let first = matches.next()?;
    (matches.next().is_none() && first.tag_name().namespace().is_none()).then_some(first)
}

fn leaf(node: Node<'_, '_>) -> Option<String> {
    (!node.children().any(|n| n.is_element())).then(|| {
        node.children()
            .filter(|n| n.is_text())
            .filter_map(|n| n.text())
            .collect()
    })
}

fn field(node: Node<'_, '_>, name: &str) -> Option<String> {
    child(node, name).and_then(leaf)
}

fn id(raw: &str) -> Option<String> {
    let raw = raw.trim();
    let positive = raw.parse::<u64>().ok().filter(|&n| n > 0)?;
    (positive.to_string() == raw).then(|| raw.into())
}

fn group(name: &str) -> bool {
    name.ends_with("@chatroom") || name.ends_with("@im.chatroom")
}

/// The desktop exposes plain 10000/11000 notices. Controls such as 10002
/// remain on the typed recall/call paths; never show their XML as text.
pub(crate) fn plain_system_notice<'a>(message: &'a AddMessage, account: &str) -> Option<&'a str> {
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
    (!text.trim().is_empty()
        && text.len() <= 16 * 1024
        && !text.contains(['<', '>'])
        && !text.chars().any(|c| {
            (c.is_control() && !matches!(c, '\n' | '\r' | '\t')) ||
                matches!(c, '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })).then_some(text)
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

/// Type 50 is stored call history, not an incoming-call control. Keep only
/// the optional human-readable leaf, never XML, signaling or relay fields.
pub(crate) fn call_history(message: &AddMessage, account: &str) -> Option<serde_json::Value> {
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
    let doc = message_xml(message, account)?;
    let root = doc.root_element();
    if root.tag_name().namespace().is_some() {
        return None;
    }
    let description = |bubble| child(bubble, "msg").and_then(leaf).or_else(|| leaf(bubble));
    let detail = match root.tag_name().name() {
        "voipmsg" => child(root, "voipbubblemsg").and_then(description),
        "voipbubblemsg" => description(root),
        "msg" => leaf(root),
        _ => return None,
    };
    let detail = detail.and_then(|text| {
        let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
        (!text.is_empty() && text.len() <= 512 && !text.contains(['<', '>']) && !has_notice_url(&text) &&
            !text.chars().any(|c| c.is_control() || matches!(
                c, '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
            ))).then_some(text)
    });
    Some(serde_json::json!({"detail":detail}))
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
    use wechat_ext_compat::message_cards::parse_static_location;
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
        if message.message_type == 42 && card.can_add_friend {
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
    let mut card = serde_json::to_value(pin).ok()?;
    card["coordinateSystem"] = "unknown".into();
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
    if !group(&message.peer) {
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
                1 | 3 | 4 | 5 | 6 | 8 | 19 | 24 | 33 | 36 | 51 | 57 | 63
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
    let sender = if group(from) {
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
            let pin = wechat_ext_compat::message_cards::parse_static_location(&content)?;
            ("location", pin.name.or(pin.address))
        }
        49 => {
            let inner = bounded_xml(&content)?;
            let app = link_app(inner.root_element())?;
            let subtype = field(app, "type")?.trim().parse::<u32>().ok()?;
            let (label, text) = match subtype {
                1 | 57 | 74 => ("text", field(app, "title")),
                3..=5 | 76 => {
                    link = web_link_view(app, None, subtype as u8, true, None);
                    ("link", field(app, "title").or_else(|| field(app, "des")))
                }
                6 => ("file", field(app, "title")),
                8 => ("sticker", None),
                19 => (
                    "forwarded",
                    field(app, "title").or_else(|| field(app, "des")),
                ),
                51 => ("channels", field(child(app, "finderFeed")?, "desc")),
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
    if let Some(link) = link {
        view["link"] = link;
    }
    Some(view)
}

/// An app message may display metadata but never fetch the URL or thumbnail.
pub(crate) fn channels_post(
    message: &AddMessage,
    account: &str,
) -> Option<wechat_protocol::ChannelsPost> {
    let doc = message_xml(message, account)?;
    let root = doc.root_element();
    let app = link_app(root)?;
    if field(app, "type")?.trim().parse::<u8>().ok()? != 51 {
        return None;
    }
    wechat_ext_compat::channels_ext::from_video_feed(child(app, "finderFeed")?)
}

fn cover_sources(finder: Node<'_, '_>) -> Vec<String> {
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
    if message.message_type != 49 || field(app, "type")?.trim().parse::<u8>().ok()? != 51 {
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

fn payment_evidence(
    message: &AddMessage,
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
        "thread":message.peer, "key":key, "sourceID":id, "sequence":message.server_sequence,
        "stamp":message.created_at, "kind":kind, "status":status, "receive":receive
    }))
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
                state @ 2..=5 => payment_evidence(message, key.clone(), "transfer", state, None),
                _ => None,
            };
            tag("paymentKey", key, update)
        }
        2001 => match field(pay, "sceneid")?.trim().parse::<u32>().ok()? {
            1001 => {
                let role = if message.outgoing {
                    "creator"
                } else {
                    let aa = child(pay, "newaa").or_else(|| child(app, "newaa"))?;
                    let mut listed = false;
                    let mut own = false;
                    for name in ["payerlist", "customize_payerlist"] {
                        if let Some(list) = field(aa, name).filter(|value| value.len() <= 16_384) {
                            for entry in list.split([',', ';', '\n']) {
                                let party = entry
                                    .split_once(':')
                                    .map_or(entry, |(party, _)| party)
                                    .trim();
                                if !party.is_empty()
                                    && party.len() <= 256
                                    && !party.chars().any(|c| c.is_whitespace() || c.is_control())
                                {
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
                let raw = field(pay, "nativeurl")?;
                if raw.len() > 8192 {
                    return None;
                }
                let parsed = reqwest::Url::parse(raw.trim()).ok()?;
                if parsed.scheme() != "wxpay"
                    || !parsed.username().is_empty()
                    || parsed.password().is_some()
                    || parsed.fragment().is_some()
                {
                    return None;
                }
                let mut identifiers = parsed.query_pairs().filter(|(key, _)| key == "sendid");
                let (_, identifier) = identifiers.next()?;
                if identifiers.next().is_some() {
                    return None;
                }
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
            if !direct_parties_ok(pay, account, &message.peer).0 {
                return None;
            }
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
                Some(serde_json::json!({
                    "kind": "redPacket",
                    "title": title,
                    "subtitle": subtitle,
                    "invalidTime": ts("invalidtime"),
                    "protectedPacket": packet,
                }))
            }
            _ => None,
        },
        _ => None,
    }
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
    if !(1002..=1005).contains(&scene) {
        return None;
    }
    let native_url = field(pay, "nativeurl")?.trim().to_owned();
    let parsed = reqwest::Url::parse(&native_url).ok();
    let send_id = parsed
        .as_ref()
        .filter(|u| u.scheme() == "wxpay")
        .and_then(|u| {
            u.query_pairs()
                .find(|(k, _)| k == "sendid")
                .map(|(_, v)| v.into_owned())
        })
        .or_else(|| {
            field(pay, "paymsgid")
                .map(|v| v.trim().to_owned())
                .filter(|v| !v.is_empty())
        })?;
    let channel_id = parsed
        .as_ref()
        .and_then(|u| {
            u.query_pairs()
                .find(|(k, _)| k == "channelid")
                .map(|(_, v)| v.into_owned())
        })
        .unwrap_or_else(|| "1".into());
    let key = payment_fingerprint(account, peer, "redPacket", &send_id)?;
    Some((send_id, channel_id, native_url, key))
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
            payment_evidence(message, key, "transfer", 2, None)
        }
        70 => {
            number("HbType")?;
            let state = number("HbStatus")?;
            let receive = number("ReceiveStatus")?;
            if !(3..=6).contains(&state) || receive > 2 {
                return None;
            }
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
        17 => text("title").map(|text| format!("实时位置共享\n{text}")),
        24 => readonly_card_summary(
            "笔记",
            [
                readonly_card_text(app, "title", 512),
                readonly_card_text(app, "des", 1024),
            ],
        ),
        33 | 36 => child(app, "weappinfo").and_then(|info| {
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
        63 => child(app, "finderLive").and_then(|live| {
            readonly_card_summary(
                "视频号直播",
                [
                    readonly_card_text(live, "desc", 512),
                    readonly_card_text(live, "nickname", 256)
                        .or_else(|| readonly_card_text(live, "bizNickname", 256)),
                ],
            )
        }),
        k if crate::forward_app::public_fallback(k as u32) => {
            crate::forward_app::fallback_from_node(app).map(|s| {
                let text = s
                    .fields
                    .get("title")
                    .or(s.fields.get("des"))
                    .or(s.fields.get("url"))
                    .expect("validated public field");
                format!("应用消息\n{}", text.chars().take(512).collect::<String>())
            })
        }
        74 => text("title").map(|text| format!("文件上传通知\n{text}")),
        87 => text("textannouncement").map(|text| format!("群公告\n{text}")),
        2000 | 2001 => readonly_payment(app, subtype, message, account),
        _ => None,
    };
    Some((subtype as u32, summary))
}

/// Ordinary and quoted web cards use the same address validation. The
/// embedded form cannot advertise an image, carry media, or trigger a fetch.
fn web_link_view(
    app: Node<'_, '_>,
    root: Option<Node<'_, '_>>,
    subtype: u8,
    embedded: bool,
    raw_xml: Option<&str>,
) -> Option<serde_json::Value> {
    let kind = match subtype {
        3 | 76 => "music",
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
        let app_name = root
            .and_then(|r| child(r, "appinfo"))
            .and_then(|info| card_text(info, "appname", 256))
            .or_else(|| source.clone());
        if source.is_none() {
            source = app_name.clone();
        }
        let app_id = app
            .attribute("appid")
            .map(str::trim)
            .filter(|v| safe_link_text(v, 64))
            .map(str::to_owned);
        let data_url = card_text(app, "dataurl", 8192)
            .and_then(|v| canonical_web(&v))
            .or_else(|| card_text(app, "streamdataurl", 8192).and_then(|v| canonical_web(&v)));
        let low_data_url = card_text(app, "lowdataurl", 8192).and_then(|v| canonical_web(&v));
        let low_url = card_text(app, "lowurl", 8192).and_then(|v| canonical_web(&v));
        let cover_url = card_text(app, "songalbumurl", 8192)
            .and_then(|v| canonical_web(&v))
            .or_else(|| {
                music_item
                    .and_then(|n| card_text(n, "mvCoverUrl", 8192))
                    .and_then(|v| canonical_web(&v))
            })
            .or_else(|| card_text(app, "thumburl", 8192).and_then(|v| canonical_web(&v)));
        let singer = music_item
            .and_then(|n| card_text(n, "mvSingerName", 1024))
            .or_else(|| summary.clone());
        let album = music_item.and_then(|n| card_text(n, "mvAlbumName", 1024));
        let mid = music_item.and_then(|n| card_text(n, "mid", 256));
        let duration_ms = music_item
            .and_then(|n| card_text(n, "musicDuration", 16))
            .and_then(|v| v.parse::<u32>().ok())
            .filter(|v| *v > 0);
        let genre = music_item.and_then(|n| card_text(n, "mvMusicGenre", 256));
        let issue_date = music_item.and_then(|n| card_text(n, "mvIssueDate", 128));
        let identification = music_item.and_then(|n| card_text(n, "mvIdentification", 256));
        let ext_info = music_item.and_then(|n| card_text(n, "mvExtInfo", 2048));
        let lyric = card_text(app, "songlyric", 8192);
        let mv_object_id = music_item.and_then(|n| card_text(n, "mvObjectId", 256));
        let mv_nonce_id = music_item.and_then(|n| card_text(n, "mvNonceId", 256));
        let mv_maker_nickname =
            music_item.and_then(|n| card_text(n, "mvMakerFinderNickname", 256));
        let mv_operation_url = music_item
            .and_then(|n| card_text(n, "mvOperationUrl", 8192))
            .and_then(|v| canonical_web(&v));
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
            "subtype": u32::from(subtype),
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
    let subtype = field(app, "type")?.trim().parse::<u8>().ok()?;
    if matches!(subtype, 3..=5 | 76) {
        return web_link_view(app, Some(root), subtype, false, message.content_text.as_deref());
    }
    let text = card_text;
    let (kind, node, title, url, duration, description_field, source_field) = match subtype {
        51 => {
            // The outer title/URL are an upgrade notice, not the post.
            let finder = child(app, "finderFeed")?;
            let duration = child(finder, "mediaList")
                .and_then(|list| child(list, "media"))
                .and_then(|item| text(item, "videoPlayDuration", 10))
                .and_then(|value| value.parse::<u32>().ok())
                .filter(|value| *value > 0);
            (
                "channels",
                finder,
                None::<String>,
                None::<String>,
                duration,
                "desc",
                "nickname",
            )
        }
        _ => return None,
    };
    let desc = text(node, description_field, 16_384);
    let source = text(node, source_field, 1024);
    let retain_channels = kind == "channels"
        && !message.raw.is_empty()
        && message.raw.len() <= crate::channels_playback::MAX_PACKET;
    let has_cover = retain_channels && !cover_sources(node).is_empty();
    let channels_packet = (retain_channels
        && wechat_ext_compat::channels_ext::from_video_feed(node).is_some())
    .then(|| base64::Engine::encode(&base64::engine::general_purpose::STANDARD, &message.raw));
    let cover_packet = (has_cover && channels_packet.is_none())
        .then(|| base64::Engine::encode(&base64::engine::general_purpose::STANDARD, &message.raw));
    if title.is_none()
        && desc.is_none()
        && url.is_none()
        && source.is_none()
        && channels_packet.is_none()
        && cover_packet.is_none()
    {
        return None;
    }
    let mut view = serde_json::json!({
        "kind": kind, "title": title, "summary": desc, "url": url,
        "source": source, "durationSeconds": duration, "channelsPacket":channels_packet
    });
    if kind == "channels" {
        view["hasChannelsCover"] = serde_json::json!(has_cover);
        if let Some(packet) = cover_packet {
            view["channelsCoverPacket"] = serde_json::json!(packet);
        }
    }
    Some(view)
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
    if !(scheme.eq_ignore_ascii_case("https") || scheme.eq_ignore_ascii_case("http"))
        || authority.starts_with('/')
        || authority.split(['/', '?', '#']).next()?.contains('@')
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
    (!trimmed.is_empty()
        && trimmed.len() <= 256
        && !trimmed.chars().any(|c| c.is_control() || c.is_whitespace()))
    .then(|| trimmed.to_owned())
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
    if id.is_empty()
        || id.len() > 256
        || id.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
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
        !group_id.is_empty()
            && group_id.len() <= 256
            && !group_id
                .chars()
                .any(|c| c.is_control() || c.is_whitespace() || matches!(c, '<' | '>' | '&' | '"' | '\'')),
        "Invalid media group id"
    );
    anyhow::ensure!((2..=10_000).contains(&count), "Invalid media group count");
    Ok(format!(
        "<extcommoninfo><groupinfo><type>1</type><id>{group_id}</id><count>{count}</count></groupinfo></extcommoninfo>"
    ))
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
        let room_pkt =
            crate::fixture_message_kind("room@chatroom", "self", &room_body, 33, 3, 3);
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
}
