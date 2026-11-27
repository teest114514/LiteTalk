//! Verified projection of a friend's privacy flags for one known contact.
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use wechat_protocol::{
    wire::ContactRecord, ContactPrivacyReply, ContactPrivacySettings, ServiceRejected,
};

pub(crate) type State = crate::contact_guard::Guard<ContactPrivacySettings>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Intent {
    pub(crate) account: String,
    pub(crate) peer: String,
    pub(crate) operation: String,
    pub(crate) expected_version: String,
    pub(crate) desired: ContactPrivacySettings,
}

pub(crate) struct Observed {
    pub(crate) peer: String,
    pub(crate) version: String,
    pub(crate) settings: ContactPrivacySettings,
}

impl Observed {
    pub(crate) fn view(&self) -> Value {
        json!({"peer":self.peer, "version":self.version, "settings":self.settings})
    }
}

pub(crate) fn observe(record: &ContactRecord, own: &str) -> Option<Observed> {
    let flags = crate::contact_remark::eligible_flags(record, own)?;
    let settings = ContactPrivacySettings::from_contact_flags(flags);
    // Only the three controlled choices and membership matter: updates are
    // per mask and never re-send unrelated directory fields.
    let basis =
        serde_json::to_vec(&("mobile-contact-privacy-v1", own, &record.username, settings)).ok()?;
    Some(Observed {
        peer: record.username.clone(),
        version: format!("{:x}", Sha256::digest(basis)),
        settings,
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Receipt {
    Accepted,
    Partial(ContactPrivacySettings),
    Rejected,
    Unknown,
    AuthorizationEnded,
}

pub(crate) fn classify(
    receipt: &ContactPrivacyReply,
    mut before: ContactPrivacySettings,
    desired: ContactPrivacySettings,
) -> Receipt {
    let has_code = |code| receipt.service_code == code || receipt.item_codes.contains(&code);
    if has_code(ServiceRejected::SESSION_REJECTED) {
        return Receipt::AuthorizationEnded;
    }
    if has_code(-433) {
        return Receipt::Unknown;
    }
    if receipt.accepted {
        return Receipt::Accepted;
    }
    if receipt.partial || receipt.item_codes.contains(&0) {
        // The shared decoder returns validated echoes in the builder's
        // changed-item order. An old GetContact projection must not unlock
        // this peer until the acknowledged changes appear in a full read.
        let changes = [
            (&mut before.chats_only, desired.chats_only),
            (&mut before.hide_my_posts, desired.hide_my_posts),
            (&mut before.hide_their_posts, desired.hide_their_posts),
        ];
        let mut codes = receipt.item_codes.iter();
        for (old, new) in changes {
            if *old != new {
                match codes.next() {
                    Some(0) => *old = new,
                    Some(_) => {}
                    None => return Receipt::Unknown,
                }
            }
        }
        if codes.next().is_some() {
            return Receipt::Unknown;
        }
        Receipt::Partial(before)
    } else {
        Receipt::Rejected
    }
}

pub(crate) fn outcome(status: &str, observed: Option<&Observed>, approval: bool) -> Value {
    result(status, observed, approval, None)
}

pub(crate) fn result(
    status: &str,
    observed: Option<&Observed>,
    approval: bool,
    partial: Option<ContactPrivacySettings>,
) -> Value {
    json!({"status":status, "observed":observed.map(Observed::view),
        "approvalRequired":approval, "partialTarget":partial})
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::contact_remark::fixture_record;

    #[test]
    fn privacy_view_requires_full_flags_but_does_not_depend_on_the_remark() {
        let value = |flags, remark| {
            observe(&fixture_record("peer", remark, flags, b"opaque"), "self").unwrap()
        };
        let before = value(1, "First");
        assert_eq!(before.version, value(0x801, "Unrelated").version);
        assert_ne!(before.version, value(0x101, "First").version);
        assert_eq!(
            value(0x810101, "First").settings,
            ContactPrivacySettings {
                chats_only: true,
                hide_my_posts: true,
                hide_their_posts: true
            }
        );
        assert!(observe(&fixture_record("peer", "First", 0, b""), "self").is_none());
        assert!(observe(&fixture_record("filehelper", "First", 1, b""), "self").is_none());
        let view = before.view().to_string();
        assert!(!view.contains("opaque") && !view.contains("First"));
    }

    #[test]
    fn correlated_partial_result_can_only_set_verified_changed_flags() {
        let before = ContactPrivacySettings {
            hide_my_posts: true,
            ..ContactPrivacySettings::default()
        };
        let wanted = ContactPrivacySettings {
            chats_only: true,
            hide_their_posts: true,
            ..ContactPrivacySettings::default()
        };
        let reply = |item_codes, service_code, partial| ContactPrivacyReply {
            accepted: false,
            service_code,
            item_codes,
            partial,
        };
        assert_eq!(
            classify(&reply(vec![0, 9, 0], 0, true), before, wanted),
            Receipt::Partial(ContactPrivacySettings {
                chats_only: true,
                hide_my_posts: true,
                hide_their_posts: true
            })
        );
        assert_eq!(
            classify(&reply(vec![0, -433, 0], 0, true), before, wanted),
            Receipt::Unknown
        );
        assert_eq!(
            classify(&reply(vec![0], 0, true), before, wanted),
            Receipt::Unknown
        );
        assert_eq!(
            classify(&reply(vec![], -13, false), before, wanted),
            Receipt::AuthorizationEnded
        );
        assert_eq!(
            classify(&reply(vec![1, 2, 3], 0, false), before, wanted),
            Receipt::Rejected
        );
    }
}
