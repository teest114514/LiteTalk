//! Read-only, foreground intake. Neither a notice nor its local correlation ID
//! is authority to ring, answer, dial, or reveal call transport data.

use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use wechat_ext_compat::call_system_message::{decode_system_control, DecodedCallControl};
use wechat_protocol::{
    calls::incoming::{ConferenceJoinContext, InviteNotification, NotificationPayload},
    wire::{decode_add_message, SyncBatch},
};

const NOTICE_SECONDS: u64 = 45;
const DIRECT_RING_SECONDS: u64 = 58;
const DIRECT_FRESH_SECONDS: u64 = 60;
// Outlast the freshness window, including future skew and whole-second rounding.
const DIRECT_REPLAY_GRACE: Duration = Duration::from_secs(10);
const MAX_EVENTS: usize = 16;
const MAX_OFFERS: usize = 64;

pub(crate) fn unix_seconds() -> Option<u64> {
    Some(SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs())
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Event {
    id: String,
    expires_at: u64,
    #[serde(flatten)]
    effect: Effect,
    #[serde(skip)]
    invite: Option<InviteNotification>,
    #[serde(skip)]
    conference: Option<ConferenceJoinContext>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    can_decline: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    can_answer: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    can_join: bool,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Effect {
    Voice {
        caller: String,
    },
    Video {
        caller: String,
    },
    Conference {
        caller: String,
        #[serde(rename = "groupId")]
        group_id: String,
    },
    ConferenceCancelled,
    Cancelled,
}

fn identity(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value == value.trim()
        && !value.chars().any(char::is_control)
        && !value.ends_with("@chatroom")
        && !value.ends_with("@im.chatroom")
}

fn group_identity(value: &str) -> bool {
    value
        .strip_suffix("@chatroom")
        .is_some_and(|prefix| identity(prefix) && !prefix.contains('@'))
        && value.len() <= 128
}

fn conference_effect(
    control: DecodedCallControl,
    group: &str,
    account: &str,
) -> Option<(u64, u64, Effect, Option<ConferenceJoinContext>)> {
    let sender = control
        .source_sender
        .filter(|sender| identity(sender) && sender != account)?;
    match control.payload {
        NotificationPayload::Invite(_) => {
            let context = control.carrier.conference_join_context().ok()?;
            if context.group_id != group
                || context.caller_username != sender
                || context.callee_username != account
            {
                return None;
            }
            Some((
                context.room_id,
                context.room_key,
                Effect::Conference {
                    caller: sender,
                    group_id: context.group_id.clone(),
                },
                Some(context),
            ))
        }
        NotificationPayload::Cancel(cancel)
            if control.conference.unknown_fields.is_empty() && cancel.unknown_fields.is_empty() =>
        {
            // Match the exact group and room, as the source can be another
            // participant. This can withdraw a notice, never act on a call.
            Some((
                cancel.room_id?,
                cancel.room_key?,
                Effect::ConferenceCancelled,
                None,
            ))
        }
        _ => None,
    }
}

pub(crate) fn events(
    batch: &SyncBatch,
    account: &str,
    started_at: u64,
    now: u64,
    nonce: &[u8; 32],
) -> Vec<Event> {
    let mut out = Vec::new();
    for command in batch.commands.iter().filter(|command| command.id == 5) {
        let Ok(message) = decode_add_message(&command.payload, account) else {
            continue;
        };
        let created = u64::from(message.created_at);
        let is_group = group_identity(&message.from);
        let fresh_until = created
            + if is_group {
                NOTICE_SECONDS
            } else {
                DIRECT_FRESH_SECONDS
            };
        if message.outgoing
            || message.to != account
            || message.from == account
            || message.message_type != 10002
            || (!is_group && !identity(&message.from))
            || created < started_at
            || created > now.saturating_add(5)
            || fresh_until <= now
        {
            continue;
        }
        let Ok(Some(control)) = decode_system_control(&message) else {
            continue;
        };
        if is_group {
            let Some((room, key, effect, conference)) =
                conference_effect(control, &message.from, account)
            else {
                continue;
            };
            if room == 0 || key == 0 {
                continue;
            }
            let mut scope = correlation_scope(
                b"XiaoeMei/conference-notice/v1",
                account,
                &message.from,
                room,
                key,
            );
            scope.update(nonce);
            if out.len() == MAX_EVENTS {
                return Vec::new();
            }
            out.push(Event {
                id: format!("{:x}", scope.finalize()),
                expires_at: fresh_until,
                effect,
                invite: None,
                conference,
                can_decline: false,
                can_answer: false,
                can_join: false,
            });
            continue;
        }
        let (room, key, member, effect, retained) = match control.payload {
            NotificationPayload::Invite(invite)
                if invite.app_id.as_deref() == Some("wechat")
                    && invite.sub_app_id.as_deref() == Some("voip-2p")
                    && invite.callee_username.as_deref() == Some(account)
                    && invite.wechat_group_id.as_ref().is_none_or(String::is_empty)
                    && invite.caller_openid.as_deref().is_some_and(identity)
                    && invite.callee_openid.as_deref().is_some_and(identity) =>
            {
                let Some(caller) = invite
                    .caller_username
                    .as_ref()
                    .filter(|caller| identity(caller) && caller.as_str() != account)
                else {
                    continue;
                };
                let effect = match invite.room_type {
                    Some(1) => Effect::Video {
                        caller: caller.clone(),
                    },
                    Some(2) => Effect::Voice {
                        caller: caller.clone(),
                    },
                    _ => continue,
                };
                (
                    invite.room_id,
                    invite.room_key,
                    invite.member_id,
                    effect,
                    Some(invite),
                )
            }
            NotificationPayload::Cancel(cancel) => (
                cancel.room_id,
                cancel.room_key,
                cancel.member_id,
                Effect::Cancelled,
                None,
            ),
            _ => continue,
        };
        let (Some(room), Some(key), Some(member)) = (room, key, member) else {
            continue;
        };
        if room == 0 || key == 0 {
            continue;
        }
        // An exact source/account and room tuple correlates a cancellation.
        // Never export the room key, OpenIDs, XML or raw protobuf.
        let mut scope = correlation_scope(
            b"XiaoeMei/incoming-notice/v1",
            account,
            &message.from,
            room,
            key,
        );
        scope.update(member.to_be_bytes());
        scope.update(nonce);
        let id = format!("{:x}", scope.finalize());
        if out.len() == MAX_EVENTS {
            // Do not publish a truncated batch with its matching cancel lost.
            return Vec::new();
        }
        out.push(Event {
            id,
            expires_at: now + DIRECT_RING_SECONDS,
            effect,
            invite: retained,
            conference: None,
            can_decline: false,
            can_answer: false,
            can_join: false,
        });
    }
    out
}

fn correlation_scope(domain: &[u8], account: &str, source: &str, room: u64, key: u64) -> Sha256 {
    let mut scope = Sha256::new();
    scope.update(domain);
    scope.update((account.len() as u64).to_be_bytes());
    scope.update(account.as_bytes());
    scope.update((source.len() as u64).to_be_bytes());
    scope.update(source.as_bytes());
    scope.update(room.to_be_bytes());
    scope.update(key.to_be_bytes());
    scope
}

pub(crate) struct DeclineOffer {
    pub invite: Arc<InviteNotification>,
    pub prepared: bool,
    pub deadline: Instant,
    pub current: Arc<AtomicBool>,
}

pub(crate) struct ConferenceOffer {
    pub context: ConferenceJoinContext,
    pub deadline: Instant,
    pub current: Arc<AtomicBool>,
}

struct Entry<T> {
    deadline: Instant,
    offer: Option<T>,
    current: Arc<AtomicBool>,
    prepared: bool,
}

fn withdraw<T>(entries: &mut HashMap<String, Entry<T>>, id: &str, deadline: Instant) {
    if let Some(entry) = entries.get_mut(id) {
        entry.current.store(false, Ordering::Release);
        entry.offer = None;
        entry.deadline = entry.deadline.max(deadline);
    } else if entries.len() < MAX_OFFERS {
        entries.insert(
            id.to_owned(),
            Entry {
                deadline,
                offer: None,
                current: Arc::new(AtomicBool::new(false)),
                prepared: false,
            },
        );
    }
}

/// Source receipts are kept only under the exact foreground generation.
/// Cancel and action attempts retain a tombstone, not a reusable request.
#[derive(Default)]
pub(crate) struct Offers {
    generation: u64,
    entries: HashMap<String, Entry<Arc<InviteNotification>>>,
    conferences: HashMap<String, Entry<ConferenceJoinContext>>,
}

impl Offers {
    pub(crate) fn observe(&mut self, generation: u64, now: u64, at: Instant, events: &mut [Event]) {
        if self.generation != generation {
            for (_, entry) in self.entries.drain() {
                entry.current.store(false, Ordering::Release);
            }
            for (_, entry) in self.conferences.drain() {
                entry.current.store(false, Ordering::Release);
            }
            self.generation = generation;
        }
        self.entries
            .retain(|_, entry| entry.deadline + DIRECT_REPLAY_GRACE > at);
        self.conferences.retain(|_, entry| entry.deadline > at);
        for event in events {
            let duration = Duration::from_secs(event.expires_at.saturating_sub(now));
            let deadline = at + duration;
            if deadline <= at {
                continue;
            }
            let (caller, room_type) = match &event.effect {
                Effect::Voice { caller } => (caller, 2),
                Effect::Video { caller } => (caller, 1),
                Effect::Cancelled => {
                    withdraw(&mut self.entries, &event.id, deadline);
                    continue;
                }
                Effect::ConferenceCancelled => {
                    withdraw(&mut self.conferences, &event.id, deadline);
                    continue;
                }
                Effect::Conference { group_id, caller } => {
                    if let Some(entry) = self.conferences.get(&event.id) {
                        event.can_join = entry.offer.as_ref().is_some_and(|offer| {
                            offer.group_id == *group_id && offer.caller_username == *caller
                        });
                    } else if self.conferences.len() < MAX_OFFERS {
                        if let Some(context) = event.conference.take() {
                            self.conferences.insert(
                                event.id.clone(),
                                Entry {
                                    deadline,
                                    offer: Some(context),
                                    current: Arc::new(AtomicBool::new(true)),
                                    prepared: false,
                                },
                            );
                            event.can_join = true;
                        }
                    }
                    continue;
                }
            };
            if let Some(entry) = self.entries.get(&event.id) {
                // A replay can neither renew the displayed deadline nor re-arm the owner.
                event.expires_at = now + entry.deadline.saturating_duration_since(at).as_secs();
                event.can_answer = event.expires_at > now
                    && entry.current.load(Ordering::Acquire)
                    && entry.offer.as_ref().is_some_and(|offer| {
                        offer.caller_username.as_deref() == Some(caller.as_str())
                            && offer.room_type == Some(room_type)
                    });
                event.can_decline = event.can_answer;
                continue;
            }
            if self.entries.len() >= MAX_OFFERS {
                continue;
            }
            let Some(offer) = event
                .invite
                .take()
                .filter(|invite| eligible(invite, caller))
            else {
                continue;
            };
            self.entries.insert(
                event.id.clone(),
                Entry {
                    deadline,
                    offer: Some(Arc::new(offer)),
                    current: Arc::new(AtomicBool::new(true)),
                    prepared: false,
                },
            );
            event.can_answer = true;
            event.can_decline = true;
        }
    }

    /// Reserve at most one preparation from the current page, without consuming
    /// the separately confirmed Answer or Reject intent.
    pub(crate) fn prepare(
        &mut self,
        events: &[Event],
        at: Instant,
    ) -> Option<(String, String, DeclineOffer)> {
        for event in events.iter().filter(|event| event.can_answer) {
            let Some(entry) = self.entries.get_mut(&event.id) else {
                continue;
            };
            if entry.prepared || entry.deadline <= at || !entry.current.load(Ordering::Acquire) {
                continue;
            }
            let Some(invite) = &entry.offer else { continue };
            let Some(caller) = invite.caller_username.clone() else {
                continue;
            };
            entry.prepared = true;
            return Some((
                event.id.clone(),
                caller,
                DeclineOffer {
                    invite: Arc::clone(invite),
                    deadline: entry.deadline,
                    current: entry.current.clone(),
                    prepared: true,
                },
            ));
        }
        None
    }

    pub(crate) fn clear_unsent_preparation(&mut self, id: &str) {
        if let Some(entry) = self.entries.get_mut(id) {
            entry.prepared = false;
        }
    }

    pub(crate) fn claim_conference(
        &mut self,
        generation: u64,
        id: &str,
        account: &str,
        group: &str,
        caller: &str,
        now: Instant,
    ) -> Option<ConferenceOffer> {
        if generation == 0 || self.generation != generation {
            return None;
        }
        let entry = self.conferences.get_mut(id)?;
        let context = entry.offer.as_ref()?;
        if entry.deadline <= now
            || !entry.current.load(Ordering::Acquire)
            || context.callee_username != account
            || context.group_id != group
            || context.caller_username != caller
        {
            return None;
        }
        Some(ConferenceOffer {
            context: entry.offer.take()?,
            deadline: entry.deadline,
            current: entry.current.clone(),
        })
    }

    #[cfg(test)]
    pub(crate) fn claim(
        &mut self,
        generation: u64,
        id: &str,
        caller: &str,
        now: Instant,
    ) -> Option<DeclineOffer> {
        self.claim_kind(generation, id, caller, 2, now)
    }

    pub(crate) fn claim_kind(
        &mut self,
        generation: u64,
        id: &str,
        caller: &str,
        room_type: u32,
        now: Instant,
    ) -> Option<DeclineOffer> {
        if generation == 0 || self.generation != generation {
            return None;
        }
        let entry = self.entries.get_mut(id)?;
        let invite = entry.offer.as_ref()?;
        if entry.deadline <= now
            || !entry.current.load(Ordering::Acquire)
            || invite.caller_username.as_deref() != Some(caller)
            || invite.room_type != Some(room_type)
        {
            return None;
        }
        Some(DeclineOffer {
            invite: entry.offer.take()?,
            prepared: entry.prepared,
            deadline: entry.deadline,
            current: entry.current.clone(),
        })
    }
}

fn eligible(invite: &InviteNotification, caller: &str) -> bool {
    matches!(invite.room_type, Some(1 | 2))
        && invite.unknown_fields.is_empty()
        && invite.member_id.is_some_and(|id| u16::try_from(id).is_ok())
        && invite
            .caller_member_id
            .is_none_or(|id| u16::try_from(id).is_ok() && Some(id) != invite.member_id)
        && invite.caller_openid != invite.callee_openid
        && invite.usernames.len() <= 2
        && invite
            .usernames
            .iter()
            .all(|name| name == caller || Some(name) == invite.callee_username.as_ref())
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{engine::general_purpose::STANDARD, Engine};

    use wechat_protocol::{protobuf as p, wire::SyncCommand};

    fn control(
        from: &str,
        to: &str,
        callee: &str,
        created: u64,
        member: u64,
        room_type: u64,
    ) -> SyncCommand {
        let cancel = room_type == 0;
        let mut fields = vec![p::uint(1, 171), p::uint(2, 593015), p::uint(3, member)];
        if !cancel {
            fields.extend([
                p::uint(4, room_type),
                p::bytes(5, b"private-open-caller"),
                p::bytes(6, b"private-open-callee"),
                p::bytes(7, b"peer"),
                p::bytes(8, callee.as_bytes()),
                p::bytes(10, b"wechat"),
                p::bytes(11, b"voip-2p"),
            ]);
        }
        let conference = p::message(&[
            p::uint(1, if cancel { 3 } else { 2 }),
            p::bytes(2, &p::message(&fields).unwrap()),
        ])
        .unwrap();
        let carrier = p::message(&[p::bytes(if cancel { 2 } else { 6 }, &conference)]).unwrap();
        let child = if cancel { "cancel" } else { "invite" };
        let xml = format!(
            "<sysmsg type='ilinkvoip'><voipmt><{child}>{}</{child}></voipmt></sysmsg>",
            STANDARD.encode(carrier),
        );
        control_message(from, to, created, &xml)
    }

    fn control_message(from: &str, to: &str, created: u64, xml: &str) -> SyncCommand {
        let str_field = |number, content: &str| {
            p::bytes(
                number,
                &p::message(&[p::bytes(1, content.as_bytes())]).unwrap(),
            )
        };
        let payload = p::message(&[
            p::uint(1, 1),
            str_field(2, from),
            str_field(3, to),
            p::uint(4, 10002),
            str_field(5, xml),
            p::uint(6, 0),
            p::uint(7, 0),
            p::bytes(8, &p::buffer(&[])),
            p::uint(9, created),
            p::uint(12, 42),
        ])
        .unwrap();
        SyncCommand { id: 5, payload }
    }

    fn group_control(
        from: &str,
        carrier_group: &str,
        sender: &str,
        callee: &str,
        created: u64,
        key: u64,
        cancel: bool,
    ) -> SyncCommand {
        // Same synthetic field shape as wechat-protocol's checked-in
        // conference_context_tests; this test changes the sync envelope.
        let mut fields = vec![p::uint(1, 42), p::uint(2, key), p::uint(3, 6)];
        if !cancel {
            fields.extend([
                p::uint(4, 1),
                p::bytes(5, b"private-open-caller"),
                p::bytes(6, b"private-open-callee"),
                p::bytes(7, b"peer"),
                p::bytes(8, callee.as_bytes()),
                p::bytes(10, b"wechat"),
                p::bytes(11, b"voip-mt"),
                p::bytes(13, carrier_group.as_bytes()),
            ]);
        }
        let envelope = p::message(&[
            p::uint(1, if cancel { 3 } else { 2 }),
            p::bytes(2, &p::message(&fields).unwrap()),
        ])
        .unwrap();
        let carrier = if cancel {
            p::message(&[p::bytes(2, &envelope)])
        } else {
            p::message(&[
                p::bytes(1, carrier_group.as_bytes()),
                p::uint(2, 42),
                p::bytes(3, b"private-entry-context"),
                p::bytes(4, b"private-open-caller"),
                p::bytes(5, b"private-open-callee"),
                p::bytes(6, &envelope),
                p::bytes(8, b"peer"),
            ])
        }
        .unwrap();
        let child = if cancel { "cancelinvite" } else { "invite" };
        let xml = format!(
            "{sender}:\n<sysmsg type='voipmt'><voipmt><{child}>{}</{child}></voipmt></sysmsg>",
            STANDARD.encode(carrier),
        );
        control_message(from, "self", created, &xml)
    }

    fn batch(commands: Vec<SyncCommand>) -> SyncBatch {
        SyncBatch {
            code: 0,
            flags: 0,
            commands,
            cursor: vec![],
            continuation: false,
        }
    }

    #[test]
    fn ios_conference_notices_bind_group_sender_and_account_without_exporting_entry_context() {
        let group = "test@chatroom";
        let other = "other@chatroom";
        let packet = batch(vec![
            group_control(group, group, "peer", "self", 100, 43, false),
            group_control(group, other, "peer", "self", 100, 43, false),
            group_control(group, group, "wrong-peer", "self", 100, 43, false),
            group_control(group, group, "peer", "someone", 100, 43, false),
            group_control(group, group, "peer", "self", 99, 43, false),
            group_control(group, group, "peer", "self", 109, 43, false),
            group_control(other, other, "peer", "self", 101, 43, true),
            group_control(group, group, "other-member", "self", 101, 44, true),
            group_control(group, group, "other-member", "self", 101, 43, true),
        ]);
        let mut received = events(&packet, "self", 100, 102, &[1; 32]);
        assert_eq!(received.len(), 4);
        assert_ne!(received[0].id, received[1].id);
        assert_ne!(received[0].id, received[2].id);
        assert_eq!(received[0].id, received[3].id);
        assert_eq!(received[3].effect, Effect::ConferenceCancelled);
        assert_ne!(
            received[0].id,
            events(&packet, "self", 100, 102, &[2; 32])[0].id
        );
        assert!(events(&packet, "someone", 100, 102, &[1; 32]).is_empty());
        assert!(events(&packet, "self", 100, 155, &[1; 32]).is_empty());
        let mut offers = Offers::default();
        let at = Instant::now();
        offers.observe(1, 102, at, &mut received);
        assert!(offers.entries.is_empty(), "not a direct call offer");
        let invite = serde_json::to_value(&received[0]).unwrap();
        assert_eq!(
            invite,
            serde_json::json!({
                "id": received[0].id, "expiresAt": 145,
                "kind": "conference", "groupId": group, "caller": "peer", "canJoin": true,
            })
        );
        assert_eq!(
            serde_json::to_value(&received[3]).unwrap(),
            serde_json::json!({
                "id": received[0].id, "expiresAt": 146, "kind": "conference_cancelled",
            })
        );
    }

    #[test]
    fn ios_conference_claim_is_single_use_and_exact_and_revoked_by_cancel() {
        let group = "test@chatroom";
        let at = Instant::now();
        let incoming = |cancel| {
            events(
                &batch(vec![group_control(
                    group, group, "peer", "self", 100, 43, cancel,
                )]),
                "self",
                100,
                100,
                &[1; 32],
            )
        };
        let mut notices = incoming(false);
        let id = notices[0].id.clone();
        let mut offers = Offers::default();
        offers.observe(1, 100, at, &mut notices);
        assert!(notices[0].can_join && !notices[0].can_answer);
        for (generation, account, room, caller) in [
            (2, "self", group, "peer"),
            (1, "other", group, "peer"),
            (1, "self", "other@chatroom", "peer"),
            (1, "self", group, "wrong"),
        ] {
            assert!(offers
                .claim_conference(generation, &id, account, room, caller, at)
                .is_none());
        }
        assert!(offers
            .claim_conference(1, &id, "self", group, "peer", at + Duration::from_secs(45))
            .is_none());
        let claim = offers
            .claim_conference(1, &id, "self", group, "peer", at)
            .unwrap();
        let mut replay = incoming(false);
        offers.observe(1, 100, at, &mut replay);
        assert!(!replay[0].can_join && claim.current.load(Ordering::Acquire));
        assert!(offers
            .claim_conference(1, &id, "self", group, "peer", at)
            .is_none());
        offers.observe(1, 100, at, &mut incoming(true));
        assert!(!claim.current.load(Ordering::Acquire));
        offers.observe(2, 100, at, &mut incoming(true));
        offers.observe(2, 100, at, &mut incoming(false));
        assert!(offers
            .claim_conference(2, &id, "self", group, "peer", at)
            .is_none());
    }

    #[test]
    fn ios_decline_is_exact_single_use_and_revoked_by_cancel_or_scope() {
        let at = Instant::now();
        let mut offers = Offers::default();
        let invite = || {
            events(
                &batch(vec![control("system", "self", "self", 100, 1, 2)]),
                "self",
                100,
                100,
                &[0; 32],
            )
        };
        let mut first = invite();
        let id = first[0].id.clone();
        offers.observe(1, 100, at, &mut first);
        assert!(first[0].can_decline);
        assert!(offers.claim(2, &id, "peer", at).is_none());
        assert!(offers.claim(1, &id, "other", at).is_none());
        assert!(offers
            .claim(1, &id, "peer", at + Duration::from_secs(58))
            .is_none());
        assert!(offers.claim(1, &id, "peer", at).is_some());
        let mut replay = invite();
        offers.observe(1, 101, at, &mut replay);
        assert!(!replay[0].can_decline);
        assert!(offers.claim(1, &id, "peer", at).is_none());

        let mut cancel = events(
            &batch(vec![control("system", "self", "self", 101, 1, 0)]),
            "self",
            100,
            101,
            &[0; 32],
        );
        offers.observe(3, 101, at, &mut invite());
        offers.observe(3, 101, at, &mut cancel);
        assert!(offers.claim(3, &id, "peer", at).is_none());
        offers.observe(4, 101, at, &mut invite());
        assert!(offers.claim(3, &id, "peer", at).is_none());
        assert!(offers.claim(4, &id, "peer", at).is_some());
    }

    #[test]
    fn ios_call_preparation_is_once_and_revoked_without_consuming_answer() {
        let at = Instant::now();
        let invite = || {
            events(
                &batch(vec![control("system", "self", "self", 100, 1, 2)]),
                "self",
                100,
                100,
                &[0; 32],
            )
        };
        let mut offers = Offers::default();
        let mut page = invite();
        offers.observe(1, 100, at, &mut page);
        let (id, caller, prepared) = offers.prepare(&page, at).unwrap();
        assert!(offers.prepare(&page, at).is_none());
        assert!(offers.claim(1, &id, &caller, at).unwrap().prepared);
        assert!(prepared.current.load(Ordering::Acquire));

        let mut cancel = events(
            &batch(vec![control("system", "self", "self", 101, 1, 0)]),
            "self",
            100,
            101,
            &[0; 32],
        );
        offers.observe(1, 101, at, &mut cancel);
        assert!(!prepared.current.load(Ordering::Acquire));
        assert!(offers.claim(1, &id, &caller, at).is_none());

        let mut page = invite();
        offers.observe(2, 100, at, &mut page);
        let (_, _, prepared) = offers.prepare(&page, at).unwrap();
        offers.observe(3, 100, at, &mut []);
        assert!(!prepared.current.load(Ordering::Acquire));
    }

    #[test]
    fn ios_call_video_may_answer_or_decline_but_cannot_claim_as_voice() {
        let at = Instant::now();
        let mut offers = Offers::default();
        let mut received = events(
            &batch(vec![control("system", "self", "self", 100, 1, 1)]),
            "self",
            100,
            100,
            &[0; 32],
        );
        let id = received[0].id.clone();
        offers.observe(1, 100, at, &mut received);
        assert!(received[0].can_answer && received[0].can_decline);
        assert!(offers.claim(1, &id, "peer", at).is_none());
        assert!(offers.claim_kind(1, &id, "wrong", 1, at).is_none());
        let offer = offers.claim_kind(1, &id, "peer", 1, at).unwrap();
        assert_eq!(offer.invite.room_type, Some(1));
        assert!(
            offers.claim_kind(1, &id, "peer", 1, at).is_none(),
            "Answer and Reject share one claim"
        );
        let mut cancel = events(
            &batch(vec![control("system", "self", "self", 101, 1, 0)]),
            "self",
            100,
            101,
            &[0; 32],
        );
        offers.observe(1, 101, at, &mut cancel);
        assert!(!offer.current.load(Ordering::Acquire));
    }

    #[test]
    fn direct_call_controls_are_fresh_scoped_and_export_no_room_material() {
        let packet = batch(vec![
            control("system", "self", "self", 100, 1, 2),
            control("system", "self", "self", 101, 1, 0),
            control("system", "self", "self", 101, 2, 0),
            control("other-system", "self", "self", 101, 1, 0),
            control("system", "self", "self", 101, 2, 1),
            control("system", "self", "other", 101, 1, 2),
            control("self", "someone", "self", 101, 1, 2),
            control("room@chatroom", "self", "self", 101, 1, 2),
            control("system", "self", "self", 99, 1, 2),
            control("system", "self", "self", 109, 1, 2),
        ]);
        let notices = events(&packet, "self", 100, 102, &[0; 32]);
        assert_eq!(notices.len(), 5);
        assert_eq!(notices[0].expires_at, 160);
        assert_eq!(
            notices[0].effect,
            Effect::Voice {
                caller: "peer".to_owned()
            }
        );
        assert_eq!(
            notices[4].effect,
            Effect::Video {
                caller: "peer".to_owned()
            }
        );
        assert_eq!(notices[1].effect, Effect::Cancelled);
        assert_eq!(notices[0].id, notices[1].id);
        assert_ne!(notices[0].id, notices[2].id);
        assert_ne!(notices[0].id, notices[3].id);
        assert_ne!(
            events(&packet, "self", 100, 102, &[1; 32])[0].id,
            notices[0].id
        );
        assert!(events(&packet, "self", 100, 169, &[0; 32]).is_empty());
        assert!(events(&packet, "other", 100, 102, &[0; 32]).is_empty());
        let json = serde_json::to_value(&notices[0]).unwrap();
        assert_eq!(json.as_object().unwrap().len(), 4);
        assert_eq!(json["kind"], "voice");
        assert_eq!(json["caller"], "peer");
        assert_eq!(json["expiresAt"], 160);

        let overfull = batch(
            (0..=MAX_EVENTS)
                .map(|i| control("system", "self", "self", 100, i as u64, 2))
                .collect(),
        );
        assert!(events(&overfull, "self", 100, 102, &[0; 32]).is_empty());
    }

    #[test]
    fn direct_offer_rings_from_receipt_and_replay_never_extends_it() {
        let packet = batch(vec![control("system", "self", "self", 100, 1, 2)]);
        assert!(events(&packet, "self", 100, 160, &[0; 32]).is_empty());
        let mut late = events(&packet, "self", 100, 159, &[0; 32]);
        assert_eq!(late[0].expires_at, 217);

        let at = Instant::now();
        let mut offers = Offers::default();
        let mut first = events(&packet, "self", 100, 100, &[0; 32]);
        offers.observe(1, 100, at, &mut first);
        let (id, _, prepared) = offers.prepare(&first, at).unwrap();
        assert_eq!(prepared.deadline, at + Duration::from_secs(58));
        let mut replay = events(&packet, "self", 100, 157, &[0; 32]);
        offers.observe(1, 157, at + Duration::from_secs(57), &mut replay);
        assert_eq!(replay[0].expires_at, 158);
        assert!(offers.prepare(&replay, at).is_none());
        offers.observe(1, 159, at + Duration::from_secs(59), &mut late);
        assert_eq!(late[0].expires_at, 159);
        assert!(offers
            .claim(1, &id, "peer", at + Duration::from_secs(59))
            .is_none());

        // A correlated cancel arriving during the final handoff can still revoke the owner.
        let mut cancel = events(
            &batch(vec![control("system", "self", "self", 158, 1, 0)]),
            "self",
            100,
            159,
            &[0; 32],
        );
        offers.observe(1, 159, at + Duration::from_secs(59), &mut cancel);
        assert!(!prepared.current.load(Ordering::Acquire));
    }
}
