//! Project a confirmed relationship only. Neither lookup rejection nor a
//! failed request acknowledges a deletion; DelContact is relationship-only.
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use wechat_protocol::{wire::ContactRecord, GroupMutationReply, ServiceRejected};

pub(crate) type State = crate::contact_guard::Guard<bool>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Intent {
    pub(crate) account: String,
    pub(crate) peer: String,
    pub(crate) operation: String,
    pub(crate) expected_version: String,
}

pub(crate) struct Observed {
    pub(crate) peer: String,
    pub(crate) version: String,
    pub(crate) member: bool,
}

impl Observed {
    pub(crate) fn view(&self) -> Value {
        json!({"peer":self.peer, "version":self.version, "member":self.member})
    }
}

pub(crate) fn observe(record: &ContactRecord, own: &str) -> Option<Observed> {
    let member = crate::contact_remark::relationship_flags(record, own)? & 1 != 0;
    let basis = serde_json::to_vec(&(
        "mobile-contact-membership-v1",
        own,
        &record.username,
        member,
    ))
    .ok()?;
    Some(Observed {
        peer: record.username.clone(),
        version: format!("{:x}", Sha256::digest(basis)),
        member,
    })
}

pub(crate) fn event(bytes: &[u8], own: &str) -> Option<String> {
    if bytes.is_empty() || bytes.len() > 4096 {
        return None;
    }
    let peer = wechat_ext_compat::contact_labels::decode_deleted_contact(bytes).ok()?;
    crate::contact_remark::valid_peer(&peer, own).then_some(peer)
}

pub(crate) fn outcome(status: &str, observed: Option<&Observed>, approval: bool) -> Value {
    json!({"status":status, "observed":observed.map(Observed::view), "approvalRequired":approval})
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Receipt {
    Accepted,
    Rejected,
    Unknown,
    AuthorizationEnded,
}

pub(crate) fn receipt(value: &GroupMutationReply) -> Receipt {
    let auth = ServiceRejected::SESSION_REJECTED;
    if value.service_code == auth || value.command_results.contains(&auth) {
        Receipt::AuthorizationEnded
    } else if value.uncertain {
        Receipt::Unknown
    } else if value.accepted {
        Receipt::Accepted
    } else {
        Receipt::Rejected
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::contact_remark::fixture_record;
    use wechat_protocol::protobuf as p;

    #[test]
    fn contact_removal_requires_exact_membership_and_preserves_history_projection() {
        let observed = observe(&fixture_record("peer", "Old", 0x803, b""), "self").unwrap();
        let removed = observe(&fixture_record("peer", "Old", 0x802, b""), "self").unwrap();
        assert!(observed.member && !removed.member);
        assert_ne!(observed.version, removed.version);
        assert_eq!(
            observed.version,
            observe(
                &fixture_record("peer", "Different name", 0x103, b"opaque"),
                "self"
            )
            .unwrap()
            .version
        );
        assert!(observe(&fixture_record("filehelper", "", 1, b""), "self").is_none());

        let del = p::bytes(1, &p::bytes(1, b"peer"));
        let message =
            crate::fixture_message_kind("peer", crate::DEMO_ACCOUNT, "old text", 31, 10, 1);
        let packet = crate::pack_sync(&[(5, message), (4, del)], 1, 0).unwrap();
        let page = crate::decode_page(&packet, &[], crate::DEMO_ACCOUNT).unwrap();
        let page: Value = serde_json::from_slice(&page).unwrap();
        assert_eq!(page["contactRemovals"], json!(["peer"]));
        assert_eq!(page["recalls"], json!([]));
        assert_eq!(page["messages"][0]["body"], "old text");
        assert!(event(&p::bytes(1, &p::bytes(1, b"room@chatroom")), "self").is_none());
        assert!(event(&[0xff], "self").is_none());
    }

    #[test]
    fn contact_removal_acknowledgement_separates_ambiguous_and_rejected() {
        let command = |service_code, accepted, uncertain| GroupMutationReply {
            service_code,
            command_results: vec![],
            group_id: None,
            name: None,
            name_initials: None,
            name_pinyin: None,
            members: vec![],
            declared_count: None,
            accepted,
            uncertain,
        };
        assert_eq!(receipt(&command(0, true, false)), Receipt::Accepted);
        assert_eq!(receipt(&command(-433, false, true)), Receipt::Unknown);
        assert_eq!(
            receipt(&command(-13, false, false)),
            Receipt::AuthorizationEnded
        );
        assert_eq!(receipt(&command(-4, false, false)), Receipt::Rejected);
    }
}
