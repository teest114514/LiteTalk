//! Verification envelopes are projected separately from chat messages. The
//! original authenticated packet is retained in the app's protected inbox
//! only while it can authorize the exact received request.
use crate::friends::{self, Outcome, Privacy};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use wechat_protocol::{wire, AcceptContactRequest, FriendMessage};

const MAX_PACKET: usize = 32 * 1024;
const MAX_PEERS: usize = 512;
const MAX_OPERATIONS: usize = 1024;
const MAX_AGE: u32 = 259_200;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Intent {
    pub(crate) account: String,
    pub(crate) peer: String,
    pub(crate) server_id: String,
    pub(crate) operation: String,
    pub(crate) packet: String,
    pub(crate) privacy: Option<Privacy>,
}

fn valid_id(id: &str) -> bool {
    id.parse::<u64>()
        .is_ok_and(|n| n > 0 && n.to_string() == id)
}

fn classify(message: &wire::AddMessage, account: &str) -> Option<(FriendMessage, bool, bool)> {
    if !matches!(message.message_type, 37 | 65)
        || (message.to != account && message.from != account)
        || message.peer.ends_with("@chatroom")
        || message.peer.ends_with("@im.chatroom")
    {
        return None;
    }
    let friend = wechat_protocol::decode_friend_message(message, account).ok()??;
    let peer = friends::target_key(&friend.row_username)?;
    if peer == account.to_lowercase() || !valid_id(&friend.server_id) || friend.timestamp == 0 {
        return None;
    }
    let incoming = !friend.sender && !message.outgoing && message.to == account;
    let actionable = incoming
        && matches!(friend.operation, 1 | 2 | 5)
        && friend.target.username == friend.row_username
        && !friend.target.ticket.trim().is_empty()
        && !message.raw.is_empty()
        && message.raw.len() <= MAX_PACKET;
    Some((friend, incoming, actionable))
}

fn safe_text(value: &str) -> String {
    value
        .chars()
        .filter(|c| {
            !c.is_control()
                && !matches!(c,
        '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
        .collect()
}

pub(crate) fn project(message: &wire::AddMessage, account: &str) -> Option<Value> {
    let (friend, incoming, actionable) = classify(message, account)?;
    Some(json!({
        "peer":friend.row_username, "serverID":friend.server_id, "timestamp":friend.timestamp,
        "greeting":safe_text(&friend.content), "incoming":incoming, "eligible":actionable,
        "sourceHash":format!("{:x}", Sha256::digest(&message.raw)),
        "protectedPacket":actionable.then(|| STANDARD.encode(&message.raw))
    }))
}

pub(crate) fn packet_target(intent: &Intent, now: u32) -> Option<AcceptContactRequest> {
    if intent.packet.is_empty()
        || intent.packet.len() > MAX_PACKET.div_ceil(3) * 4
        || !valid_id(&intent.server_id)
    {
        return None;
    }
    let raw = STANDARD.decode(&intent.packet).ok()?;
    if raw.len() > MAX_PACKET {
        return None;
    }
    let msg = wire::decode_add_message(&raw, &intent.account).ok()?;
    let (friend, _, actionable) = classify(&msg, &intent.account)?;
    let at = friend.timestamp;
    if !actionable
        || friend.server_id != intent.server_id
        || friend.row_username != intent.peer
        || at > now
        || now - at > MAX_AGE
    {
        return None;
    }
    Some(AcceptContactRequest {
        target: friend.target,
        privacy: intent.privacy.as_ref().and_then(Privacy::settings),
    })
}

#[derive(Default)]
pub(crate) struct Attempts {
    peers: HashSet<String>,
    operations: HashSet<String>,
}

impl Attempts {
    pub(crate) fn admit(
        &mut self,
        account: &str,
        intent: &Intent,
        now: u32,
    ) -> Result<(String, AcceptContactRequest), Outcome> {
        if account != intent.account
            || crate::text_send::client_id(intent.operation.as_bytes()) == 0
        {
            return Err(Outcome::NotSubmitted);
        }
        let key = friends::target_key(&intent.peer).ok_or(Outcome::NotSubmitted)?;
        let target = packet_target(intent, now).ok_or(Outcome::NotSubmitted)?;
        if self.peers.contains(&key) || self.operations.contains(&intent.operation) {
            return Err(Outcome::NeedsReview);
        }
        if self.peers.len() >= MAX_PEERS || self.operations.len() >= MAX_OPERATIONS {
            return Err(Outcome::NotSubmitted);
        }
        self.operations.insert(intent.operation.clone());
        self.peers.insert(key.clone());
        Ok((key, target))
    }

    pub(crate) fn finish(&mut self, key: &str, outcome: Outcome) {
        if matches!(outcome, Outcome::Rejected | Outcome::NotSubmitted) {
            self.peers.remove(key);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn packet(sender: &str, to: &str, who: &str, opcode: u32, at: u32, id: u64) -> Vec<u8> {
        let xml = format!(
            r#"<msg fromusername="{who}" opcode="{opcode}" scene="3" ticket="fixture-private" content="hello"/>"#
        );
        crate::fixture_message_kind(sender, to, &xml, id, at, 37)
    }

    #[test]
    fn incoming_friend_rows_do_not_turn_into_conversation_or_expose_a_ticket_field() {
        let accepted = packet("fmessage", crate::DEMO_ACCOUNT, "the_peer", 2, 200, 101);
        let closure = packet("fmessage", crate::DEMO_ACCOUNT, "the_peer", 3, 201, 102);
        let outgoing = packet(
            crate::DEMO_ACCOUNT,
            "the_peer",
            crate::DEMO_ACCOUNT,
            2,
            202,
            103,
        );
        let page = crate::pack_sync(&[(5, accepted), (5, closure), (5, outgoing)], 1, 0).unwrap();
        let projected = crate::decode_page(&page, &[], crate::DEMO_ACCOUNT).unwrap();
        let value: Value = serde_json::from_slice(&projected).unwrap();
        assert_eq!(value["messages"], json!([]));
        assert_eq!(value["deferred"], json!([]));
        assert_eq!(value["friendRequests"].as_array().unwrap().len(), 3);
        let rows = &value["friendRequests"];
        assert_eq!(rows[0]["peer"], "the_peer");
        assert_eq!(rows[0]["eligible"], true);
        assert_eq!(rows[0]["greeting"], "hello");
        assert_eq!(rows[0]["protectedPacket"].as_str().unwrap().len() % 4, 0);
        assert_eq!(rows[1]["protectedPacket"], Value::Null);
        assert_eq!(rows[2]["incoming"], false);
        assert!(!value.to_string().contains("fixture-private"));
    }

    #[test]
    fn incoming_friend_target_checks_scope_and_expiry_before_preserving_ticket() {
        let full = u64::MAX - 15;
        let now = 1_700_000_000;
        let op = "550e8400-e29b-41d4-a716-446655440009";
        let make = |packet| Intent {
            account: "self".into(),
            peer: "peer".into(),
            server_id: full.to_string(),
            operation: op.into(),
            packet: STANDARD.encode(packet),
            privacy: None,
        };
        let good = || make(packet("fmessage", "self", "peer", 2, now, full));
        assert_eq!(
            packet_target(&good(), now).unwrap().target.ticket,
            "fixture-private"
        );
        assert!(packet_target(&good(), now + MAX_AGE).is_some());
        assert!(packet_target(&good(), now + MAX_AGE + 1).is_none());
        assert!(packet_target(&good(), now - 1).is_none());
        assert!(packet_target(
            &Intent {
                peer: "other".into(),
                ..good()
            },
            now
        )
        .is_none());
        assert!(packet_target(
            &Intent {
                account: "other".into(),
                ..good()
            },
            now
        )
        .is_none());
        assert!(packet_target(
            &Intent {
                server_id: (full - 1).to_string(),
                ..good()
            },
            now
        )
        .is_none());
        assert!(packet_target(&make(packet("self", "peer", "self", 2, now, full)), now).is_none());
        assert!(
            packet_target(&make(packet("fmessage", "self", "peer", 3, now, full)), now).is_none()
        );
    }
}
