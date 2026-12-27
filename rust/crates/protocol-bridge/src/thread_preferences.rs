//! Select and verify WeChat's per-conversation flags. Raw contact bytes stay in Rust.
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    time::{Duration, Instant},
};
use wechat_ext_compat::contact_ops::ThreadPreferenceFlags;
use wechat_protocol::{wire::ContactRecord, AccountLease, GroupMutation};

#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Kind {
    Mute,
    Pin,
    Fold,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Intent {
    pub(crate) account: String,
    pub(crate) thread: String,
    pub(crate) operation: String,
    pub(crate) expected_version: String,
    kind: Kind,
    value: bool,
    require_unfold: bool,
}

pub(crate) fn valid_target(thread: &str, own: &str) -> bool {
    crate::group_management::valid_room(thread)
        || crate::contact_remark::valid_peer(thread, own)
        || crate::contact_remark::valid_business_peer(thread, own)
        || (!own.is_empty()
            && !thread.eq_ignore_ascii_case(own)
            && crate::native_session::directory_actions::enterprise(thread))
        || (!own.is_empty()
            && !thread.eq_ignore_ascii_case(own)
            && wechat_protocol::clawbot::is_clawbot_chat(thread)
            && thread.len() > 7
            && thread.len() <= 256
            && !thread.chars().any(|c| c.is_whitespace() || c.is_control()))
}

impl Intent {
    pub(crate) fn valid(&self, own: &str) -> bool {
        self.account == own
            && valid_target(&self.thread, own)
            && crate::text_send::client_id(self.operation.as_bytes()) != 0
            && self.expected_version.len() == 64
            && self
                .expected_version
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
            && (!self.require_unfold
                || ((self.thread.ends_with("@chatroom") || self.thread.ends_with("@openim"))
                    && self.kind == Kind::Pin
                    && self.value)
                || (self.kind == Kind::Mute && !self.value))
    }

    pub(crate) fn action(&self) -> GroupMutation {
        match self.kind {
            Kind::Mute => GroupMutation::Mute {
                thread_id: self.thread.clone(),
                muted: self.value,
            },
            Kind::Fold => GroupMutation::Fold {
                thread_id: self.thread.clone(),
                folded: self.value,
            },
            Kind::Pin => GroupMutation::Pin {
                thread_id: self.thread.clone(),
                pinned: self.value,
            },
        }
    }
}

pub(crate) struct Snapshot {
    thread: String,
    pub(crate) record: Option<ContactRecord>,
    pub(crate) version: String,
    flags: ThreadPreferenceFlags,
    can_pin: bool,
    can_mute: bool,
    can_fold: bool,
}

pub(crate) fn observe(
    record: ContactRecord,
    thread: &str,
    own: &str,
    joined: bool,
) -> Option<Snapshot> {
    if record.username != thread || !valid_target(thread, own) || record.raw.len() > 64 * 1024 {
        return None;
    }
    let group = thread.ends_with("@chatroom");
    if group {
        if !joined || wechat_protocol::protobuf::decode(&record.raw).is_err() {
            return None;
        }
    } else if crate::contact_remark::valid_business_peer(thread, own) {
        if wechat_ext_compat::contact_ops::primary_flags_covering(&record, 1)? & 1 == 0 {
            return None;
        }
    } else {
        crate::contact_remark::eligible_flags(&record, own)?;
    }
    let flags = wechat_ext_compat::contact_ops::thread_preference_flags(&record).ok()?;
    let can_fold = flags
        .group_folded
        .or(flags.direct_folded)
        .is_some_and(|folded| {
            (folded || flags.muted == Some(true))
                && wechat_protocol::contact_folding_requests(&record, !folded).is_ok()
        });
    let can_pin = flags.direct_folded != Some(true)
        && flags.pinned.is_some_and(|pinned| {
            wechat_protocol::contact_pinning_requests(&record, !pinned).is_ok()
        });
    let can_mute = flags.muted.is_some_and(|muted| {
        if group {
            flags.group_folded.is_some()
        } else {
            wechat_protocol::contact_notification_request(&record, !muted).is_ok()
        }
    });
    let mut basis = Sha256::new();
    basis.update(b"mobile-thread-preference-v1\0");
    basis.update(own.as_bytes());
    basis.update([0]);
    basis.update(&record.raw);
    Some(Snapshot {
        thread: thread.to_owned(),
        record: Some(record),
        version: format!("{:x}", basis.finalize()),
        flags,
        can_pin,
        can_mute,
        can_fold,
    })
}

/// Command 400 and lookup 881 carry a full flag word (and a separate
/// extension word). Do not reinterpret a WeCom contact as a ModContact.
pub(crate) fn wecom(thread: &str, own: &str, flag: u32, ext: u32) -> Option<Snapshot> {
    if !valid_target(thread, own) || !thread.ends_with("@openim") || flag & 1 == 0 {
        return None;
    }
    let mut hash = Sha256::new();
    hash.update(b"ios-wecom-preference-v1\0");
    hash.update(own.as_bytes());
    hash.update([0]);
    hash.update(thread.as_bytes());
    hash.update(flag.to_le_bytes());
    hash.update(ext.to_le_bytes());
    let muted = flag & 0x200 != 0;
    let folded = ext & 0x80 != 0;
    Some(Snapshot {
        thread: thread.to_owned(),
        record: None,
        version: format!("{:x}", hash.finalize()),
        flags: ThreadPreferenceFlags {
            pinned: Some(flag & 0x800 != 0),
            muted: Some(muted),
            direct_folded: Some(folded),
            group_folded: None,
        },
        can_pin: true,
        can_mute: true,
        can_fold: muted || folded,
    })
}

/// WeChat ClawBot (`@weclaw`) contacts live on `bypgetcontact` / `bypoplog`
/// and support pinning and muting independently of ordinary oplog contacts.
pub(crate) fn clawbot(record: ContactRecord, thread: &str, own: &str) -> Option<Snapshot> {
    if record.username != thread
        || !valid_target(thread, own)
        || !wechat_protocol::clawbot::is_clawbot_chat(thread)
        || record.raw.len() > 64 * 1024
    {
        return None;
    }
    let parsed = wechat_ext_compat::contact_ops::thread_preference_flags(&record).ok();
    let pinned = parsed.as_ref().and_then(|f| f.pinned).unwrap_or(false);
    let muted = parsed.as_ref().and_then(|f| f.muted).unwrap_or(false);
    let mut hash = Sha256::new();
    hash.update(b"ios-clawbot-preference-v1\0");
    hash.update(own.as_bytes());
    hash.update([0]);
    hash.update(thread.as_bytes());
    hash.update([0]);
    hash.update(&record.raw);
    Some(Snapshot {
        thread: thread.to_owned(),
        record: None,
        version: format!("{:x}", hash.finalize()),
        flags: ThreadPreferenceFlags {
            pinned: Some(pinned),
            muted: Some(muted),
            direct_folded: None,
            group_folded: None,
        },
        can_pin: true,
        can_mute: true,
        can_fold: false,
    })
}

impl Snapshot {
    pub(crate) fn clawbot_request(
        &self,
        state: &wechat_protocol::AccountState,
        intent: &Intent,
    ) -> anyhow::Result<wechat_protocol::ContactRpc> {
        use wechat_protocol::clawbot::{setting_request, ClawBotChatSetting};
        anyhow::ensure!(
            self.record.is_none()
                && wechat_protocol::clawbot::is_clawbot_chat(&self.thread)
                && self.permits(intent),
            "wrong ClawBot preference"
        );
        let setting = match intent.kind {
            Kind::Pin => ClawBotChatSetting::Pin,
            Kind::Mute => ClawBotChatSetting::Mute,
            Kind::Fold => anyhow::bail!("ClawBot chats cannot be folded"),
        };
        setting_request(state, &self.thread, setting, intent.value)
    }

    pub(crate) fn wecom_requests(
        &self,
        intent: &Intent,
    ) -> anyhow::Result<Vec<wechat_protocol::ContactRpc>> {
        use wechat_protocol::openim::{oplog_request, OpenImOplog::*};
        anyhow::ensure!(
            self.record.is_none() && self.permits(intent),
            "wrong WeCom preference"
        );
        let username = self.thread.clone();
        let on = intent.value;
        let mut ops = Vec::with_capacity(2);
        if intent.require_unfold {
            ops.push(SetMsgFold {
                username: username.clone(),
                on: false,
            });
        }
        ops.push(match intent.kind {
            Kind::Mute => SetMute {
                username: username.clone(),
                on,
            },
            Kind::Pin => SetTop {
                username: username.clone(),
                on,
            },
            Kind::Fold => SetMsgFold {
                username: username.clone(),
                on,
            },
        });
        if intent.kind == Kind::Fold && on && self.flags.pinned == Some(true) {
            ops.push(SetTop {
                username,
                on: false,
            });
        }
        ops.iter().map(oplog_request).collect()
    }

    pub(crate) fn view(&self) -> Value {
        json!({"thread":self.thread,"version":self.version,
            "pinned":self.flags.pinned,"muted":self.flags.muted,"groupFolded":self.flags.group_folded,
            "directFolded":self.flags.direct_folded,"canFold":self.can_fold,
            "canPin":self.can_pin,"canMute":self.can_mute})
    }

    fn flag(&self, kind: Kind) -> Option<bool> {
        match kind {
            Kind::Pin => self.flags.pinned,
            Kind::Mute => self.flags.muted,
            Kind::Fold => self.flags.group_folded.or(self.flags.direct_folded),
        }
    }

    pub(crate) fn matches(&self, intent: &Intent) -> bool {
        self.thread == intent.thread
            && self.flag(intent.kind) == Some(intent.value)
            && (!intent.require_unfold || self.flag(Kind::Fold) == Some(false))
            && (intent.kind != Kind::Fold
                || !intent.value
                || (self.flags.pinned == Some(false) && self.flags.muted == Some(true)))
    }

    pub(crate) fn permits(&self, intent: &Intent) -> bool {
        let needs_unfold = self.flag(Kind::Fold) == Some(true)
            && match intent.kind {
                Kind::Pin => intent.value,
                Kind::Mute => !intent.value,
                Kind::Fold => false,
            };
        self.thread == intent.thread
            && self.flag(intent.kind) == Some(!intent.value)
            && needs_unfold == intent.require_unfold
            && match intent.kind {
                Kind::Pin => self.can_pin,
                Kind::Mute => self.can_mute,
                Kind::Fold => self.can_fold,
            }
    }
}

#[derive(Default)]
pub(crate) struct State {
    proof: Option<(String, String, AccountLease, Instant)>,
    seen: HashSet<String>,
    held: HashMap<String, Intent>,
}

impl State {
    pub(crate) fn forget(&mut self) {
        self.proof = None;
    }

    pub(crate) fn observed(&mut self, view: &Snapshot, lease: AccountLease) {
        let thread = &view.thread;
        if self
            .held
            .get(thread)
            .is_some_and(|wanted| view.matches(wanted))
        {
            self.held.remove(thread);
        }
        self.proof = Some((thread.clone(), view.version.clone(), lease, Instant::now()));
    }

    pub(crate) fn admit(&mut self, input: &Intent) -> Result<AccountLease, &'static str> {
        if self.held.contains_key(&input.thread) || self.seen.contains(&input.operation) {
            return Err("needs_review");
        }
        let Some((id, version, lease, observed_at)) = self.proof.take() else {
            return Err("not_submitted");
        };
        if id != input.thread
            || version != input.expected_version
            || !lease.current()
            || observed_at.elapsed() > Duration::from_secs(300)
            || self.seen.len() >= 512
        {
            return Err("not_submitted");
        }
        self.seen.insert(input.operation.clone());
        Ok(lease)
    }

    pub(crate) fn hold(&mut self, input: Intent) {
        self.forget();
        self.held.insert(input.thread.clone(), input);
    }
}

pub(crate) fn outcome(
    input: &Intent,
    status: &str,
    snapshot: Option<&Snapshot>,
    approval: bool,
) -> Value {
    json!({"status":status, "operation":input.operation, "approvalRequired":approval,
        "observed":snapshot.map(Snapshot::view)})
}

#[cfg(test)]
mod fold_tests {
    use super::*;
    use wechat_protocol::protobuf as p;

    #[test]
    fn wecom_thread_preference_uses_wecom_oplog_and_compares_both_flag_words() {
        let id = "user@openim";
        let read = |flag, ext| wecom(id, "own", flag, ext).unwrap();
        assert!(wecom(id, "own", 0, 0).is_none());
        assert!(wecom("u@openim@openim", "own", 1, 0).is_none());
        let snapshot = read(0xa01, 0);
        let mut intent = Intent {
            account: "own".into(),
            thread: id.into(),
            operation: "55555555-5555-4555-8555-555555555555".into(),
            expected_version: snapshot.version.clone(),
            kind: Kind::Fold,
            value: true,
            require_unfold: false,
        };
        let types = |v: &Snapshot, i: &Intent| {
            v.wecom_requests(i)
                .unwrap()
                .iter()
                .map(|r| {
                    assert_eq!(r.cgi, 806);
                    p::scalar(&p::decode(&r.body).unwrap(), 1).unwrap()
                })
                .collect::<Vec<_>>()
        };
        assert_eq!(types(&snapshot, &intent), [17, 1]);
        assert!(read(1, 0).wecom_requests(&intent).is_err());
        assert!(!read(0xa01, 0x80).matches(&intent));
        let folded = read(0x201, 0x80);
        assert!(folded.matches(&intent));
        intent.kind = Kind::Mute;
        intent.value = false;
        intent.require_unfold = true;
        assert_eq!(types(&folded, &intent), [17, 5]);
        intent.kind = Kind::Pin;
        intent.value = true;
        assert_eq!(types(&folded, &intent), [17, 1]);
    }

    #[test]
    fn thread_preference_fold_requires_mute_and_verifies_unpin() {
        let read = |flags, second| {
            let mut contact = crate::contact_remark::fixture_record("peer", "", flags, b"");
            contact.raw.extend(p::uint(82, u64::MAX));
            contact.raw.extend(p::uint(83, second));
            observe(contact, "peer", "own", false).unwrap()
        };
        let start = read(0xa01, 0);
        let action = Intent {
            account: "own".into(),
            thread: "peer".into(),
            operation: "55555555-5555-4555-8555-555555555555".into(),
            expected_version: start.version.clone(),
            kind: Kind::Fold,
            value: true,
            require_unfold: false,
        };
        assert!(start.permits(&action));
        assert!(!read(1, 0).permits(&action));
        assert!(!read(0xa01, 0x80).matches(&action));
        assert!(read(0x201, 0x80).matches(&action));
        assert!(matches!(
            action.action(),
            GroupMutation::Fold { folded: true, .. }
        ));
    }

    #[test]
    fn clawbot_thread_preference_builds_bypoplog_and_verifies_pin_and_mute() {
        assert!(valid_target("bot@weclaw", "own"));
        assert!(!valid_target("@weclaw", "own"));
        assert!(!valid_target("bot@weclaw", "bot@weclaw"));
        let options = wechat_protocol::NativeOptions::default();
        let state = wechat_protocol::AccountState {
            schema: 1,
            device: wechat_protocol::DeviceProfile::generate("synthetic-device".into()).unwrap(),
            uin: 1,
            own_username: "own".into(),
            cookie: vec![],
            session_key: vec![0; 16],
            request_key: vec![],
            response_key: vec![],
            auto_auth_key: vec![],
            key_info: vec![],
            database_password: vec![],
            auth_snapshot: wechat_protocol::AuthSnapshot::default(),
            long_host: options.long_host,
            short_host: options.short_host,
        };
        let initial = clawbot(
            crate::contact_remark::fixture_record("bot@weclaw", "Bot", 0, b""),
            "bot@weclaw",
            "own",
        )
        .unwrap();
        let pin_intent = Intent {
            account: "own".into(),
            thread: "bot@weclaw".into(),
            operation: "66666666-6666-4666-8666-666666666666".into(),
            expected_version: initial.version.clone(),
            kind: Kind::Pin,
            value: true,
            require_unfold: false,
        };
        assert!(initial.permits(&pin_intent));
        let rpc = initial.clawbot_request(&state, &pin_intent).unwrap();
        assert_eq!(rpc.cgi, 12607);
        assert_eq!(rpc.path, "/cgi-bin/micromsg-bin/bypoplog");

        let pinned = clawbot(
            crate::contact_remark::fixture_record("bot@weclaw", "Bot", 0x800, b""),
            "bot@weclaw",
            "own",
        )
        .unwrap();
        assert!(pinned.matches(&pin_intent));

        let mute_intent = Intent {
            account: "own".into(),
            thread: "bot@weclaw".into(),
            operation: "77777777-7777-4777-8777-777777777777".into(),
            expected_version: pinned.version.clone(),
            kind: Kind::Mute,
            value: true,
            require_unfold: false,
        };
        assert!(pinned.permits(&mute_intent));
        let mute_rpc = pinned.clawbot_request(&state, &mute_intent).unwrap();
        assert_eq!(mute_rpc.cgi, 12607);
        assert_eq!(mute_rpc.path, "/cgi-bin/micromsg-bin/bypoplog");
        let muted = clawbot(
            crate::contact_remark::fixture_record("bot@weclaw", "Bot", 0xA00, b""),
            "bot@weclaw",
            "own",
        )
        .unwrap();
        assert!(muted.matches(&mute_intent));

        let fold_intent = Intent {
            account: "own".into(),
            thread: "bot@weclaw".into(),
            operation: "88888888-8888-4888-8888-888888888888".into(),
            expected_version: muted.version.clone(),
            kind: Kind::Fold,
            value: true,
            require_unfold: false,
        };
        assert!(!muted.permits(&fold_intent));
    }
}
