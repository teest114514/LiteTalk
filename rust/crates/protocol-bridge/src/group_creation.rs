//! Mobile admission and receipt projection; wire formats stay in wechat-protocol.
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashSet};
use wechat_protocol::{wire::ContactLookup, GroupMutation, GroupMutationReply, ServiceRejected};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Intent {
    pub(crate) account: String,
    pub(crate) operation: String,
    pub(crate) members: Vec<String>,
    pub(crate) name: Option<String>,
}

pub(crate) fn valid_display(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 512
        && value.trim() == value
        && !value.chars().any(|c| {
            c.is_control() || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
}

impl Intent {
    pub(crate) fn valid(&self, own: &str) -> bool {
        self.account == own
            && crate::text_send::client_id(self.operation.as_bytes()) != 0
            && self.name.as_deref().is_none_or(valid_display)
            && GroupMutation::Create {
                members: self.members.clone(),
                name: self.name.clone(),
            }
            .validate(own)
            .is_ok()
            && self
                .members
                .iter()
                .all(|peer| crate::contact_remark::valid_peer(peer, own))
            && self
                .members
                .iter()
                .map(|m| m.to_ascii_lowercase())
                .collect::<HashSet<_>>()
                .len()
                == self.members.len()
    }

    pub(crate) fn membership_key(&self) -> BTreeSet<String> {
        self.members
            .iter()
            .map(|id| id.to_ascii_lowercase())
            .collect()
    }
}

#[derive(Default)]
pub(crate) struct State {
    operations: HashSet<String>,
    pub(crate) held: HashSet<BTreeSet<String>>,
}

impl State {
    pub(crate) fn admit(&mut self, intent: &Intent) -> bool {
        !self.held.contains(&intent.membership_key())
            && self.operations.len() < 512
            && self.operations.insert(intent.operation.clone())
    }
}

pub(crate) fn exact_friends(lookup: &ContactLookup, requested: &[String], own: &str) -> bool {
    lookup.contacts.len() == requested.len()
        && (lookup.results.is_empty()
            || (lookup.results.len() == requested.len()
                && lookup.results.iter().all(|&code| code == 0)))
        && requested.iter().all(|peer| {
            lookup.contacts.iter().any(|record| {
                record.username == *peer
                    && crate::contact_remark::eligible_flags(record, own).is_some()
            })
        })
}

pub(crate) fn outcome(intent: &Intent, status: &str, approval: bool) -> Value {
    json!({"operation":intent.operation,"status":status,"approvalRequired":approval})
}

pub(crate) fn receipt(intent: &Intent, reply: GroupMutationReply) -> Value {
    if reply.service_code == ServiceRejected::SESSION_REJECTED {
        return outcome(intent, "needs_review", true);
    }
    if reply.uncertain || (!reply.accepted && reply.group_id.is_some()) {
        return outcome(intent, "needs_review", false);
    }
    if !reply.accepted {
        return outcome(intent, "rejected", false);
    }
    let Some(room) = reply.group_id.filter(|room| {
        room.strip_suffix("@chatroom")
            .is_some_and(|id| !id.is_empty() && !id.contains('@'))
            && wechat_protocol::ordinary_identity(room).is_ok()
            && valid_display(room)
    }) else {
        return outcome(intent, "needs_review", false);
    };
    let name = reply
        .name
        .map(|name| name.trim().to_owned())
        .filter(|name| valid_display(name));
    // An accepted room is not an acknowledgment that every invitee joined.
    json!({"operation":intent.operation,"status":"created","approvalRequired":false,
          "roomID":room,"name":name,"reportedMembers":reply.members.len()})
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::contact_remark::fixture_record;

    pub(crate) fn intent() -> Intent {
        Intent {
            account: "fixture_account".into(),
            operation: "550e8400-e29b-41d4-a716-446655440099".into(),
            members: vec!["alice".into(), "bob".into()],
            name: Some("试验群".into()),
        }
    }

    #[test]
    fn fresh_group_preflight_requires_an_exact_ordinary_friend_set() {
        let input = intent();
        assert!(input.valid(&input.account));
        let contact = |id, flags| fixture_record(id, "", flags, b"");
        let lookup = |contacts, results| ContactLookup { contacts, results };
        let verified = || vec![contact("bob", 1), contact("alice", 3)];
        assert!(exact_friends(
            &lookup(verified(), vec![]),
            &input.members,
            &input.account
        ));
        assert!(exact_friends(
            &lookup(verified(), vec![0, 0]),
            &input.members,
            &input.account
        ));
        for invalid in [
            lookup(verified(), vec![0, 1]),
            lookup(vec![contact("alice", 1)], vec![]),
            lookup(vec![contact("alice", 1), contact("alice", 1)], vec![]),
            lookup(vec![contact("alice", 1), contact("bob", 2)], vec![]),
            lookup(vec![contact("alice", 1), contact("uninvited", 1)], vec![]),
        ] {
            assert!(!exact_friends(&invalid, &input.members, &input.account));
        }
    }

    #[test]
    fn ambiguous_creation_holds_the_member_set_without_granting_a_room() {
        let input = intent();
        let mut state = State::default();
        assert!(state.admit(&input));
        assert!(!state.admit(&input));
        let reply = |service_code, accepted, uncertain, id: Option<&str>| GroupMutationReply {
            service_code,
            command_results: vec![],
            group_id: id.map(str::to_owned),
            name: Some("群聊".into()),
            name_initials: None,
            name_pinyin: None,
            members: vec![],
            declared_count: Some(2),
            accepted,
            uncertain,
        };
        for (code, accepted, uncertain, id, approval) in [
            (-433, false, true, Some("r@chatroom"), false),
            (-13, false, false, None, true),
            (0, true, false, Some("r@other@chatroom"), false),
            (0, true, false, Some("@chatroom"), false),
            (-4, false, false, Some("r@chatroom"), false),
        ] {
            let value = receipt(&input, reply(code, accepted, uncertain, id));
            assert_eq!(value["status"], "needs_review");
            assert_eq!(value["approvalRequired"], approval);
            assert!(value.get("roomID").is_none());
        }
        let accepted = receipt(&input, reply(0, true, false, Some("r@chatroom")));
        assert_eq!(accepted["status"], "created");
        assert_eq!(accepted["roomID"], "r@chatroom");
        assert_eq!(accepted["reportedMembers"], 0);
        assert_eq!(
            receipt(&input, reply(-4, false, false, None))["status"],
            "rejected"
        );
        state.held.insert(input.membership_key());
        let renamed = Intent {
            name: None,
            members: vec!["BOB".into(), "alice".into()],
            operation: "550e8400-e29b-41d4-a716-446655440100".into(),
            ..input
        };
        assert!(!state.admit(&renamed));
    }
}
