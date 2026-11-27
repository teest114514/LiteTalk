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

    pub(crate) fn finish(self) -> Option<Value> {
        if Some(self.bytes.len() as u32) != self.total {
            return None;
        }
        let result = forwarded::expanded(&self.bytes)?;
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
