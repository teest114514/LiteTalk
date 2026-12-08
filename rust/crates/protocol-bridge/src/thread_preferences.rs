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
    crate::group_management::valid_room(thread) || crate::contact_remark::valid_peer(thread, own)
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
                || (self.thread.ends_with("@chatroom")
                    && ((self.kind == Kind::Pin && self.value)
                        || (self.kind == Kind::Mute && !self.value))))
    }

    pub(crate) fn action(&self) -> GroupMutation {
        match self.kind {
            Kind::Mute => GroupMutation::Mute {
                thread_id: self.thread.clone(),
                muted: self.value,
            },
            Kind::Pin => GroupMutation::Pin {
                thread_id: self.thread.clone(),
                pinned: self.value,
            },
        }
    }
}

pub(crate) struct Snapshot {
    pub(crate) record: ContactRecord,
    pub(crate) version: String,
    flags: ThreadPreferenceFlags,
    can_pin: bool,
    can_mute: bool,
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
        if !joined
            || wechat_protocol::protobuf::scalar(
                &wechat_protocol::protobuf::decode(&record.raw).ok()?,
                8,
            )
            .ok()?
                & 2
                == 0
        {
            return None;
        }
    } else {
        crate::contact_remark::eligible_flags(&record, own)?;
    }
    let flags = wechat_ext_compat::contact_ops::thread_preference_flags(&record).ok()?;
    let can_pin = flags
        .pinned
        .is_some_and(|pinned| wechat_protocol::contact_pinning_requests(&record, !pinned).is_ok());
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
        record,
        version: format!("{:x}", basis.finalize()),
        flags,
        can_pin,
        can_mute,
    })
}

impl Snapshot {
    pub(crate) fn view(&self) -> Value {
        json!({"thread":self.record.username,"version":self.version,
            "pinned":self.flags.pinned,"muted":self.flags.muted,"groupFolded":self.flags.group_folded,
            "canPin":self.can_pin,"canMute":self.can_mute})
    }

    fn flag(&self, kind: Kind) -> Option<bool> {
        match kind {
            Kind::Pin => self.flags.pinned,
            Kind::Mute => self.flags.muted,
        }
    }

    pub(crate) fn matches(&self, intent: &Intent) -> bool {
        self.record.username == intent.thread
            && self.flag(intent.kind) == Some(intent.value)
            && (!intent.require_unfold || self.flags.group_folded == Some(false))
    }

    pub(crate) fn permits(&self, intent: &Intent) -> bool {
        let needs_unfold = self.flags.group_folded == Some(true)
            && match intent.kind {
                Kind::Pin => intent.value,
                Kind::Mute => !intent.value,
            };
        self.record.username == intent.thread
            && self.flag(intent.kind) == Some(!intent.value)
            && needs_unfold == intent.require_unfold
            && match intent.kind {
                Kind::Pin => self.can_pin,
                Kind::Mute => self.can_mute,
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
        let thread = &view.record.username;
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
