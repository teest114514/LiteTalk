//! Read-only mobile projection. The selected authenticated AddMsg supplies the
//! same-account peer and full server ID; raw nested attachment paths never
//! become mobile fetch targets.
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use wechat_media::forwarded::{self, ForwardedPreview, MAX_FORWARDED_XML_BYTES};
use wechat_protocol::{wire, AppAttachChunk, AppAttachRequest};

pub(crate) const MAX_PACKET: usize = 32 * 1024;
pub(crate) const MAX_CHUNKS: usize = 256;

fn preview(message: &wire::AddMessage, account: &str) -> Option<ForwardedPreview> {
    if message.message_type != 49 || (message.from != account && message.to != account) {
        return None;
    }
    let raw = message.content_text.as_deref()?;
    let text = crate::message_projection::group_sender(message, account)
        .and_then(|sender| raw.strip_prefix(sender)?.strip_prefix(":\n"))
        .unwrap_or(raw);
    forwarded::preview(text)
}

fn visible(value: Option<String>) -> Option<String> {
    value.map(|value| {
        value.chars().filter(|&c| {
            (!c.is_control() || matches!(c, '\t' | '\n')) &&
                !matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        }).collect::<String>()
    }).filter(|value| !value.trim().is_empty())
}

fn valid_peer(peer: &str) -> bool {
    !peer.is_empty()
        && peer.len() <= 512
        && !peer.chars().any(|c| c.is_control() || c.is_whitespace())
}

pub(crate) fn project(message: &wire::AddMessage, account: &str) -> Option<Value> {
    let item = preview(message, account)?;
    let has_locator = item.download.is_some()
        && valid_peer(&message.peer)
        && !message.raw.is_empty()
        && message.raw.len() <= MAX_PACKET;
    Some(json!({
        "title":visible(item.title),
        "summary":visible(item.summary),
        "transcript":visible(item.transcript),
        "truncated":item.truncated,
        "locatorHash":has_locator.then(|| format!("{:x}", Sha256::digest(&message.raw))),
        "protectedPacket":has_locator.then(|| STANDARD.encode(&message.raw)),
    }))
}

pub(crate) fn request_for(
    packet: &[u8],
    account: &str,
    peer: &str,
    id: &str,
) -> Option<AppAttachRequest> {
    if packet.is_empty() || packet.len() > MAX_PACKET || !valid_peer(peer) {
        return None;
    }
    let server_message_id = id
        .parse::<u64>()
        .ok()
        .filter(|n| *n != 0 && n.to_string() == id)?;
    let msg = wire::decode_add_message(packet, account).ok()?;
    if msg.peer != peer || msg.server_message_id.as_deref() != Some(id) {
        return None;
    }
    let download = preview(&msg, account)?.download?;
    Some(AppAttachRequest {
        app_id: download.app_id,
        sdk_version: download.sdk_version,
        media_id: download.media_id,
        username: peer.into(),
        total_length: download.total_length,
        start_pos: 0,
        app_type: 40,
        server_message_id,
    })
}

#[derive(Default)]
pub(crate) struct Transfer {
    bytes: Vec<u8>,
    total: Option<u32>,
}

impl Transfer {
    /// Checks evolving bounds even when the authoritative first size differs
    /// from the hint. The shared wire decoder already checks each frame.
    pub(crate) fn take(
        &mut self,
        request: &mut AppAttachRequest,
        chunk: AppAttachChunk,
    ) -> Option<bool> {
        if self.total.is_some_and(|n| n != chunk.total_length)
            || chunk.total_length == 0
            || chunk.total_length as usize > MAX_FORWARDED_XML_BYTES
            || chunk.start_pos != request.start_pos
            || chunk.start_pos as usize != self.bytes.len()
            || chunk.bytes.is_empty()
            || chunk.next_pos as usize != self.bytes.len().checked_add(chunk.bytes.len())?
            || chunk.next_pos > chunk.total_length
            || chunk.complete != (chunk.next_pos == chunk.total_length)
        {
            return None;
        }
        self.total = Some(chunk.total_length);
        self.bytes.extend_from_slice(&chunk.bytes);
        request.total_length = chunk.total_length;
        request.start_pos = chunk.next_pos;
        Some(chunk.complete)
    }

    pub(crate) fn assemble(self) -> Option<Vec<u8>> {
        (Some(self.bytes.len() as u32) == self.total).then_some(self.bytes)
    }

    pub(crate) fn finish(self) -> Option<Value> {
        let bytes = self.assemble()?;
        let result = forwarded::expanded(&bytes)?;
        Some(json!({
            "transcript":visible(result.transcript)?,
            "truncated":result.truncated,
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const STUB: &str = "<msg><appmsg appid='fixture'><type>40</type><realinnertype>19</realinnertype><title>Archive</title></appmsg></msg>";

    #[test]
    fn forwarded_card_scopes_locator_to_account_thread_and_full_server_id() {
        let id = u64::MAX - 10;
        let packet = crate::fixture_message_kind("peer", "self", STUB, id, 1, 49);
        let add = wire::decode_add_message(&packet, "self").unwrap();
        let card = project(&add, "self").unwrap();
        let request = request_for(&packet, "self", "peer", &id.to_string()).unwrap();
        assert_eq!(request.server_message_id, id);
        assert_eq!(request.app_type, 40);
        assert_eq!(request.total_length, 0);
        assert_eq!(request.app_id, "fixture");
        assert_eq!(card["protectedPacket"], STANDARD.encode(&packet));
        assert!(request_for(&packet, "self", "other", &id.to_string()).is_none());
        assert!(request_for(&packet, "foreign", "peer", &id.to_string()).is_none());
        assert!(request_for(&packet, "self", "peer", &(id - 1).to_string()).is_none());
        assert!(request_for(&packet, "self", "peer", &format!("0{id}")).is_none());
        let group_xml = format!("member:\n{STUB}");
        let group = crate::fixture_message_kind("room@chatroom", "self", &group_xml, 10, 1, 49);
        assert!(request_for(&group, "self", "room@chatroom", "10").is_some());
        let inline = include_str!(
            "../../../native-client-rust/crates/wechat-media/tests/fixtures/merged-forward.xml"
        );
        let packet = crate::fixture_message_kind("peer", "self", inline, 12, 1, 49);
        let card = project(&wire::decode_add_message(&packet, "self").unwrap(), "self").unwrap();
        assert_eq!(card["protectedPacket"], Value::Null);
        assert!(card["transcript"]
            .as_str()
            .unwrap()
            .contains("Bob: [Photo]"));
    }

    #[test]
    fn forwarded_transfer_enforces_offsets_completion_and_type() {
        let packet = crate::fixture_message_kind("peer", "self", STUB, 101, 1, 49);
        let mut req = request_for(&packet, "self", "peer", "101").unwrap();
        let fixture = include_bytes!(
            "../../../native-client-rust/crates/wechat-media/tests/fixtures/merged-forward.xml"
        );
        let size = fixture.len() as u32;
        let mut transfer = Transfer::default();
        let part = |start: u32, end: u32, total: u32| AppAttachChunk {
            start_pos: start,
            next_pos: end,
            total_length: total,
            complete: end == total,
            bytes: fixture[start as usize..end as usize].to_vec(),
        };
        assert_eq!(transfer.take(&mut req, part(1, 60, size)), None);
        assert_eq!(transfer.take(&mut req, part(0, 60, size)), Some(false));
        assert_eq!(req.start_pos, 60);
        assert_eq!(transfer.take(&mut req, part(60, size, size + 1)), None);
        assert_eq!(transfer.take(&mut req, part(60, size, size)), Some(true));
        let result = transfer.finish().unwrap();
        assert!(result["transcript"]
            .as_str()
            .unwrap()
            .starts_with("Alice: First forwarded text"));
        assert!(result.get("protectedPacket").is_none());
    }
}

fn expansion_child<'a, 'i>(
    node: roxmltree::Node<'a, 'i>,
    name: &str,
) -> Option<Option<roxmltree::Node<'a, 'i>>> {
    let mut values = node
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == name);
    let found = values.next();
    (values.next().is_none() && found.is_none_or(|n| n.tag_name().namespace().is_none()))
        .then_some(found)
}
fn expansion_leaf<'a, 'i>(node: roxmltree::Node<'a, 'i>) -> Option<&'a str> {
    (!node.children().any(|n| n.is_element())).then(|| node.text().unwrap_or(""))
}

/// An authenticated type-40 AddMsg is the only source of an expansion
/// locator. The chat/server identity is rechecked on every request.
pub(crate) fn expansion_request(
    message: &wire::AddMessage,
    own: &str,
) -> Option<(AppAttachRequest, Option<u32>)> {
    if message.message_type != 49
        || (message.from != own && message.to != own)
        || !valid_peer(&message.peer)
        || message.peer == own
        || message.raw.len() > MAX_PACKET
    {
        return None;
    }
    let raw = message.content_text.as_deref()?;
    let xml = crate::message_projection::group_sender(message, own)
        .and_then(|sender| raw.strip_prefix(sender)?.strip_prefix(":\n"))
        .unwrap_or(raw);
    if raw.contains('\0') {
        return None;
    }
    let doc = roxmltree::Document::parse_with_options(
        xml,
        roxmltree::ParsingOptions {
            allow_dtd: false,
            nodes_limit: 1024,
            ..Default::default()
        },
    )
    .ok()?;
    if doc
        .descendants()
        .any(|node| node.ancestors().take(34).count() > 32)
    {
        return None;
    }
    let root = doc.root_element();
    if !root.has_tag_name("msg") || root.tag_name().namespace().is_some() {
        return None;
    }
    let app = expansion_child(root, "appmsg")??;
    if expansion_leaf(expansion_child(app, "type")??)?.trim() != "40" {
        return None;
    }
    if expansion_child(app, "recorditem")?.is_some_and(|n| {
        n.children().any(|node| {
            node.is_element() || node.text().is_some_and(|value| !value.trim().is_empty())
        })
    }) {
        return None;
    }
    let expected = match expansion_child(app, "realinnertype")? {
        Some(node) => Some(
            expansion_leaf(node)?
                .trim()
                .parse::<u32>()
                .ok()
                .filter(|v| (1..=i32::MAX as u32).contains(v) && *v != 40)?,
        ),
        None => None,
    };
    let app_id = app.attribute("appid").unwrap_or_default();
    let sdk_version = app
        .attribute("sdkver")
        .map(str::parse::<u32>)
        .transpose()
        .ok()?
        .unwrap_or_default();
    let (media_id, total_length) = match expansion_child(app, "appattach")? {
        Some(meta) => {
            let media = match expansion_child(meta, "attachid")? {
                Some(n) => expansion_leaf(n)?,
                None => "",
            };
            let total = match expansion_child(meta, "totallen")? {
                Some(n) => expansion_leaf(n)?.trim().parse::<u32>().ok()?,
                None => 0,
            };
            (media, total)
        }
        None => ("", 0),
    };
    if app_id.len() > 512
        || media_id.len() > 2048
        || total_length as usize > MAX_FORWARDED_XML_BYTES
    {
        return None;
    }
    Some((
        AppAttachRequest {
            app_id: app_id.into(),
            sdk_version,
            media_id: media_id.into(),
            username: message.peer.clone(),
            total_length,
            start_pos: 0,
            app_type: 40,
            server_message_id: message
                .server_message_id
                .as_deref()?
                .parse::<u64>()
                .ok()
                .filter(|id| *id > 0)?,
        },
        expected,
    ))
}

/// Rebuild only the content field of that same verified message. Feed the
/// body back through the normal card checks instead of returning raw XML.
pub(crate) fn expanded_message(
    message: &wire::AddMessage,
    own: &str,
    expected: Option<u32>,
    data: &[u8],
) -> Option<Value> {
    use wechat_protocol::protobuf as p;
    let mut xml = std::str::from_utf8(data)
        .ok()?
        .trim_start_matches('\u{feff}')
        .trim();
    if xml.starts_with("<?xml") {
        xml = xml.split_once("?>")?.1.trim_start();
    }
    if xml.contains('\0') {
        return None;
    }
    let wrapped = if xml.starts_with("<appmsg") {
        format!("<msg>{xml}</msg>")
    } else {
        xml.to_owned()
    };
    let doc = roxmltree::Document::parse_with_options(
        &wrapped,
        roxmltree::ParsingOptions {
            allow_dtd: false,
            nodes_limit: 4096,
            ..Default::default()
        },
    )
    .ok()?;
    if doc
        .descendants()
        .any(|node| node.ancestors().take(34).count() > 32)
    {
        return None;
    }
    let root = doc.root_element();
    if !root.has_tag_name("msg") || root.tag_name().namespace().is_some() {
        return None;
    }
    let ty = expansion_child(expansion_child(root, "appmsg")??, "type")??;
    if ty.children().any(|n| n.is_element()) {
        return None;
    }
    let subtype = ty.text()?.trim().parse::<u32>().ok()?;
    if subtype == 0 || subtype == 40 || expected.is_some_and(|v| v != subtype) {
        return None;
    }
    let sender = crate::message_projection::group_sender(message, own);
    let content = if let Some(sender) = sender {
        format!("{sender}:\n{wrapped}")
    } else {
        wrapped
    };
    let mut fields = p::decode(&message.raw).ok()?;
    let mut content_fields = fields.iter_mut().filter(|field| field.number == 5);
    let old = content_fields.next()?;
    if content_fields.next().is_some() {
        return None;
    }
    old.value = p::Value::Bytes(p::bytes(1, content.as_bytes()));
    let parts = fields
        .into_iter()
        .map(|f| match f.value {
            p::Value::Varint(value) => p::uint(f.number, value),
            p::Value::Bytes(value) => p::bytes(f.number, &value),
            p::Value::Fixed64(value) => {
                [p::varint(u64::from(f.number) * 8 + 1), value.to_vec()].concat()
            }
            p::Value::Fixed32(value) => {
                [p::varint(u64::from(f.number) * 8 + 5), value.to_vec()].concat()
            }
        })
        .collect::<Vec<_>>();
    let cmd = wire::SyncCommand {
        id: 5,
        payload: p::message(&parts).ok()?,
    };
    let (mut messages, ..) = crate::project_commands(vec![cmd], own)?;
    if messages.len() != 1 {
        return None;
    }
    let result = messages.pop()?;
    if result["applicationMessage"]["placeholder"] == true
        || (subtype == 19 && result["attachedForward"]["transcript"].as_str().is_none())
    {
        return None;
    }
    Some(result)
}

#[cfg(test)]
mod big_xml_checks {
    use super::*;
    #[test]
    fn large_card_expansion_preserves_the_exact_message_and_subtype() {
        let raw = crate::fixture_message_kind(
            "peer",
            "self",
            "<msg><appmsg><type>40</type><realinnertype>5</realinnertype></appmsg></msg>",
            18446744073709551615,
            777,
            49,
        );
        let source = wire::decode_add_message(&raw, "self").unwrap();
        let (request, expected) = expansion_request(&source, "self").unwrap();
        assert_eq!(request.server_message_id, u64::MAX);
        assert_eq!(request.username, "peer");
        assert_eq!(expected, Some(5));
        assert!(expansion_request(&source, "other").is_none());
        let body = b"<appmsg><type>5</type><title>Verified title</title><url>https://example.org/story</url></appmsg>";
        let card = expanded_message(&source, "self", expected, body).unwrap();
        assert_eq!(card["id"], u64::MAX.to_string());
        assert_eq!(card["threadID"], "peer");
        assert_eq!(card["timestamp"], 777);
        assert_eq!(card["attachedLink"]["title"], "Verified title");
        assert!(expanded_message(&source, "self", Some(4), body).is_none());
        assert!(expanded_message(
            &source,
            "self",
            expected,
            b"<!DOCTYPE msg><msg><appmsg><type>5</type></appmsg></msg>"
        )
        .is_none());
    }
}
