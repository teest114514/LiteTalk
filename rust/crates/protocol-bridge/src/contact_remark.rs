//! Mobile remark admission and verified readback. No raw contact records or
//! flags are projected. The shared protocol builder copies the fresh record.
use crate::contact_guard::Guard;
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::time::Instant;
use wechat_protocol::{protobuf as p, wire::ContactRecord, AccountLease};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Intent {
    pub(crate) account: String,
    pub(crate) peer: String,
    pub(crate) operation: String,
    pub(crate) expected_version: String,
    pub(crate) desired: String,
}

pub(crate) fn valid_peer(peer: &str, own: &str) -> bool {
    wechat_protocol::ordinary_identity(peer).is_ok()
        && crate::friends::target_key(peer).is_some()
        && !peer.eq_ignore_ascii_case(own)
        && !peer.contains('@')
        && !peer.starts_with("gh_")
        && !matches!(
            peer,
            "filehelper"
                | "weixin"
                | "weibo"
                | "fmessage"
                | "floatbottle"
                | "medianote"
                | "qmessage"
                | "tmessage"
                | "masssendapp"
                | "newsapp"
                | "blogapp"
                | "qqmail"
                | "qqsync"
                | "lbsapp"
                | "shakeapp"
                | "brandsessionholder"
                | "brandservicesessionholder"
                | "appbrandcustomerservicemsg"
                | "service_officialaccounts"
                | "notifymessage"
                | "notification_messages"
                | "wa_app_kefu_message"
                | "wxzhifu"
        )
}

pub(crate) fn valid_remark(value: &str) -> bool {
    value.len() <= wechat_protocol::MAX_CONTACT_REMARK_BYTES
        && value == value.trim()
        && crate::friends::valid_greeting(value)
}

pub(crate) struct Observed {
    pub(crate) remark: String,
    pub(crate) version: String,
    pub(crate) profile: Value,
}

impl Observed {
    pub(crate) fn view(&self) -> Value {
        json!({"remark":self.remark, "version":self.version, "profile":self.profile})
    }
}

pub(crate) fn relationship_flags(record: &ContactRecord, own: &str) -> Option<u32> {
    flags_covering(record, own, u32::MAX)
}

// Full snapshots remain mandatory for mutations. A reader can require just
// the relationship bits it consumes, provided the server supplied those bits.
pub(crate) fn flags_covering(record: &ContactRecord, own: &str, required: u32) -> Option<u32> {
    if !valid_peer(&record.username, own) || record.raw.len() > 256 * 1024 {
        return None;
    }
    let fields = p::decode(&record.raw).ok()?;
    let flags = u32::try_from(p::scalar(&fields, 8).ok()?).ok()?;
    let verified_service = match p::optional(&fields, 24).ok()? {
        Some(p::Value::Varint(value)) => u32::try_from(*value).ok()? & 8 != 0,
        None => false,
        _ => return None,
    };
    if verified_service
        || (u32::try_from(p::scalar(&fields, 7).ok()?).ok()? & required) != required
        || wechat_protocol::controlled_contact_fields(&record.raw)
            .ok()?
            .contains(&8)
    {
        return None;
    }
    Some(flags)
}

pub(crate) fn eligible_flags(record: &ContactRecord, own: &str) -> Option<u32> {
    relationship_flags(record, own).filter(|flags| flags & 1 != 0)
}

pub(crate) fn observe(record: &ContactRecord, own: &str) -> Option<Observed> {
    let flags = eligible_flags(record, own)?;
    let remark = record.remark.clone()?;
    if !valid_remark(&remark) {
        return None;
    }
    // The upstream builder checks complete fields, the full flag mask and
    // field controls. No options are shown when the snapshot is incomplete.
    wechat_protocol::contact_remark_request(record, &remark).ok()?;
    let basis = serde_json::to_vec(&(
        "mobile-contact-remark-v1",
        own,
        &record.username,
        flags,
        &remark,
    ))
    .ok()?;
    Some(Observed {
        remark,
        version: format!("{:x}", Sha256::digest(basis)),
        profile: crate::directory::contact_view(record),
    })
}

#[derive(Default)]
pub(crate) struct State(Guard<String>);

impl State {
    pub(crate) fn forget(&mut self) {
        self.0.forget();
    }

    pub(crate) fn observe(
        &mut self,
        peer: &str,
        live: &Observed,
        lease: AccountLease,
        now: Instant,
    ) {
        self.0
            .observe(peer, &live.version, &live.remark, lease, now);
    }

    pub(crate) fn admit(
        &mut self,
        intent: &Intent,
        own: &str,
        now: Instant,
    ) -> Result<AccountLease, &'static str> {
        if intent.account != own || !valid_peer(&intent.peer, own) || !valid_remark(&intent.desired)
        {
            return Err("not_submitted");
        }
        self.0.admit(
            &intent.peer,
            &intent.expected_version,
            &intent.operation,
            now,
        )
    }

    pub(crate) fn hold(&mut self, intent: Intent) {
        self.0.hold(intent.peer, intent.desired, None);
    }

    pub(crate) fn is_held(&self, peer: &str) -> bool {
        self.0.is_held(peer)
    }
}

pub(crate) fn outcome(status: &str, observed: Option<&Observed>, approval: bool) -> Value {
    json!({"status":status, "observed":observed.map(Observed::view), "approvalRequired":approval})
}

#[cfg(test)]
pub(crate) fn fixture_record(
    peer: &str,
    remark: &str,
    flags: u32,
    unknown: &[u8],
) -> ContactRecord {
    let sk = |n, text: &str| p::bytes(n, &p::bytes(1, text.as_bytes()));
    let raw = p::message(&[
        sk(1, peer),
        sk(2, "Fixture nickname"),
        sk(3, "F"),
        sk(4, "fixture"),
        p::uint(5, 0),
        p::bytes(6, &p::buffer(b"")),
        p::uint(7, u32::MAX.into()),
        p::uint(8, flags.into()),
        p::uint(9, 0),
        sk(10, remark),
        sk(11, "old"),
        sk(12, "old"),
        p::uint(13, 0),
        p::uint(14, 0),
        p::bytes(123, unknown),
    ])
    .unwrap();
    wechat_protocol::wire::decode_contact_record(&raw).unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remark_versions_cover_privacy_and_current_value_without_exporting_raw() {
        let observed = |remark, flags, extra| {
            observe(&fixture_record("peer", remark, flags, extra), "self").unwrap()
        };
        let original = observed("Old", 0x803, b"opaque not for Swift");
        let changed_opaque = observed("Old", 0x803, b"changed in a fresh lookup");
        assert_eq!(original.version, changed_opaque.version);
        assert_ne!(original.version, observed("New", 0x803, b"opaque").version);
        assert_ne!(
            original.version,
            observed("Old", 0x810803, b"opaque").version
        );
        assert_ne!(
            original.version,
            observe(&fixture_record("peer", "Old", 0x803, b"opaque"), "other")
                .unwrap()
                .version
        );
        assert_eq!(original.view()["profile"]["displayName"], "Old");
        assert!(!original.view().to_string().contains("opaque"));
        assert_eq!(
            observed("", 1, b"").view()["profile"]["displayName"],
            "Fixture nickname"
        );
    }

    #[test]
    fn remark_requires_ordinary_friend_and_complete_flags() {
        for peer in [
            "self",
            "filehelper",
            "peer@chatroom",
            "peer@openim",
            "gh_service",
            "bad\nid",
        ] {
            assert!(
                observe(&fixture_record(peer, "", 1, b""), "self").is_none(),
                "{peer}"
            );
        }
        assert!(observe(&fixture_record("peer", "", 0, b""), "self").is_none());
        let mut verified = fixture_record("peer", "Old", 1, b"");
        verified.raw.extend(p::uint(24, 8));
        assert!(observe(&verified, "self").is_none());
        let incomplete =
            wechat_protocol::wire::decode_contact_record(&p::bytes(1, &p::bytes(1, b"peer")))
                .unwrap();
        assert!(observe(&incomplete, "self").is_none());
        assert!(valid_remark("") && valid_remark("新备注"));
        assert!(!valid_remark("x\ny") && !valid_remark(" padded"));
    }
}
