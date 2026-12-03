//! One verified discovery at a time. The account ticket stays private to
//! Rust, expires and is consumed only for the exact confirmed peer.
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    time::{Duration, Instant},
};
use wechat_protocol::{
    AccountLease, ContactPrivacySettings, ContactRequestTarget, ContactSearchResult,
    SendContactRequest,
};

const MAX_PEERS: usize = 512;
const MAX_OPERATIONS: usize = 1024;
const VALIDITY: Duration = Duration::from_secs(600);

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Intent {
    pub(crate) account: String,
    pub(crate) peer: String,
    pub(crate) reference: String,
    pub(crate) operation: String,
    pub(crate) greeting: String,
    pub(crate) privacy: Option<Privacy>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Privacy {
    chats_only: bool,
    hide_my_posts: bool,
    hide_their_posts: bool,
}

impl Privacy {
    pub(crate) fn settings(&self) -> Option<ContactPrivacySettings> {
        (self.chats_only || self.hide_my_posts || self.hide_their_posts).then_some(
            ContactPrivacySettings {
                chats_only: self.chats_only,
                hide_my_posts: self.hide_my_posts,
                hide_their_posts: self.hide_their_posts,
            },
        )
    }
}

struct Discovery {
    reference: String,
    target: ContactRequestTarget,
    fresh_until: Instant,
    lease: AccountLease,
}

#[derive(Default)]
pub(crate) struct Friends {
    discovery: Option<Discovery>,
    attempted: HashSet<String>,
    operations: HashSet<String>,
}

pub(crate) fn valid_query(value: &str) -> bool {
    (1..=512).contains(&value.len())
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
}

fn safe_id(value: &str) -> bool {
    (1..=512).contains(&value.len()) && !value.chars().any(|c|
        c.is_whitespace() || c.is_control() ||
        matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'))
}

pub(crate) fn target_key(value: &str) -> Option<String> {
    let inner = value.strip_suffix("@stranger").unwrap_or(value);
    (safe_id(value) && !inner.is_empty() && !inner.contains('@')).then(|| inner.to_lowercase())
}

pub(crate) fn valid_greeting(value: &str) -> bool {
    value.len() <= 4096 && !value.chars().any(|c|
        c.is_control() || matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'))
}

impl Friends {
    pub(crate) fn clear_discovery(&mut self) {
        self.discovery = None;
    }

    pub(crate) fn remember(
        &mut self,
        account: &str,
        result: ContactSearchResult,
        lease: AccountLease,
        now: Instant,
    ) -> anyhow::Result<Value> {
        self.clear_discovery();
        let target = result.target;
        anyhow::ensure!(
            lease.current() && valid_query(&result.query) && safe_id(&target.username),
            "Invalid discovery result"
        );
        let can_request = target_key(&target.username)
            .is_some_and(|peer| peer != account.to_lowercase() && !self.attempted.contains(&peer))
            && !target.ticket.trim().is_empty()
            && target.scene == 3
            && self.attempted.len() < MAX_PEERS
            && self.operations.len() < MAX_OPERATIONS;
        let reference = if can_request {
            Some(URL_SAFE_NO_PAD.encode(wechat_protocol::crypto::random::<24>()?))
        } else {
            None
        };
        let display = json!({
            "query":result.query,
            "peer":target.username,
            "reference":reference,
            "validForSeconds": if reference.is_some() { VALIDITY.as_secs() } else { 0 },
        });
        if let Some(reference) = reference {
            self.discovery = Some(Discovery {
                reference,
                target,
                fresh_until: now + VALIDITY,
                lease,
            });
        }
        Ok(display)
    }

    pub(crate) fn remember_contact_card(
        &mut self,
        account: &str,
        target: ContactRequestTarget,
        display_query: String,
        lease: AccountLease,
        now: Instant,
    ) -> anyhow::Result<Value> {
        self.clear_discovery();
        anyhow::ensure!(
            lease.current() && safe_id(&target.username),
            "Invalid contact card target"
        );
        let can_request = target_key(&target.username)
            .is_some_and(|peer| peer != account.to_lowercase() && !self.attempted.contains(&peer))
            && !target.ticket.trim().is_empty()
            && matches!(target.scene, 3 | 17)
            && self.attempted.len() < MAX_PEERS
            && self.operations.len() < MAX_OPERATIONS;
        let reference = if can_request {
            Some(URL_SAFE_NO_PAD.encode(wechat_protocol::crypto::random::<24>()?))
        } else {
            None
        };
        let display = json!({
            "query": display_query,
            "peer": target.username,
            "reference": reference,
            "validForSeconds": if reference.is_some() { VALIDITY.as_secs() } else { 0 },
        });
        if let Some(reference) = reference {
            self.discovery = Some(Discovery {
                reference,
                target,
                fresh_until: now + VALIDITY,
                lease,
            });
        }
        Ok(display)
    }

    pub(crate) fn admit(
        &mut self,
        account: &str,
        intent: Intent,
        now: Instant,
    ) -> Result<(String, SendContactRequest, AccountLease), Outcome> {
        let Some(key) = target_key(&intent.peer) else {
            return Err(Outcome::NotSubmitted);
        };
        if account != intent.account
            || key == account.to_lowercase()
            || crate::text_send::client_id(intent.operation.as_bytes()) == 0
            || !valid_greeting(&intent.greeting)
        {
            return Err(Outcome::NotSubmitted);
        }
        if self.attempted.contains(&key) || self.operations.contains(&intent.operation) {
            return Err(Outcome::NeedsReview);
        }
        let Some(found) = self.discovery.as_ref() else {
            return Err(Outcome::NotSubmitted);
        };
        if found.reference != intent.reference
            || found.target.username != intent.peer
            || now >= found.fresh_until
            || !found.lease.current()
            || self.attempted.len() >= MAX_PEERS
            || self.operations.len() >= MAX_OPERATIONS
        {
            return Err(Outcome::NotSubmitted);
        }
        let found = self.discovery.take().ok_or(Outcome::NotSubmitted)?;
        self.attempted.insert(key.clone());
        self.operations.insert(intent.operation);
        Ok((
            key,
            SendContactRequest {
                target: found.target,
                message: intent.greeting,
                privacy: intent.privacy.and_then(|choice| choice.settings()),
            },
            found.lease,
        ))
    }

    pub(crate) fn finish(&mut self, key: &str, outcome: Outcome) {
        // A proved rejection or local failure permits a new lookup and manual
        // confirmation. An uncertain or accepted request never replays.
        if matches!(outcome, Outcome::Rejected | Outcome::NotSubmitted) {
            self.attempted.remove(key);
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Outcome {
    Accepted,
    Rejected,
    NotSubmitted,
    NeedsReview,
    AuthorizationEnded,
}

impl Outcome {
    pub(crate) fn kind(self) -> &'static str {
        match self {
            Self::Accepted => "friend_request_accepted",
            Self::Rejected => "rejected",
            Self::NotSubmitted => "not_submitted",
            Self::NeedsReview | Self::AuthorizationEnded => "needs_review",
        }
    }
}
