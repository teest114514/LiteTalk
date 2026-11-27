//! One foreground, explicitly confirmed direct voice call. The upstream
//! caller/callee engines own signaling and the media worker owns relay and Opus.
//! Authenticated Strategy candidates are either pre-pinned by a trusted
//! profile or explicitly confirmed on the phone for this single call.

use crate::{
    call_audio::{self, CallAudioMedia, CaptureFrame, XMCallAudioPort},
    call_notifications::{ConferenceOffer, DeclineOffer},
    call_signaling::app_authority,
    call_video::{self, XMCallVideoPort},
};
use anyhow::{ensure, Context, Result};
use serde::Serialize;
use std::{
    cell::Cell,
    collections::BTreeSet,
    net::{IpAddr, Ipv4Addr, SocketAddr, UdpSocket},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use wechat_calls::{
    native_media::{
        run_direct_media_with_video, DirectMediaHost, DirectMediaOptions, DirectVideoTx,
        MediaMetric,
    },
    session::{
        independent_video_parameters, independent_voice_parameters, CallLiveSyncInterrupted,
        CallRpcNotSubmitted, IncomingPhase, NativeIncomingSession, NativePersonalSession,
        NegotiatedMedia, PersonalPhase, PersonalTransport, RemoteExitReason, RemoteTermination,
        SyncProgress, TaskIds,
    },
};
use wechat_protocol::{
    calls::{
        app_session::AppAuthority,
        audio_packet::MediaEpoch,
        host_policy::{is_teardown_request, CallHostRoute},
        personal::CallMediaMode,
        signaling::{CallOperation, CommonRequest},
        video_packet::ReassembledVideoFrame,
        voice_offer::{VideoOfferOptions, VoiceOffer},
    },
    crypto, protobuf as p, AccountLease, AccountState, NativeClient,
};

mod conference;
pub(crate) mod conference_video;

type RelayCandidate = (usize, usize, SocketAddr);

#[derive(Clone, Default)]
pub(crate) struct RelayRules {
    pins: Arc<BTreeSet<SocketAddr>>,
    phone_review: bool,
}

impl RelayRules {
    pub(crate) fn new(addresses: Vec<SocketAddr>) -> Option<Self> {
        if addresses.len() > 32 {
            return None;
        }
        let count = addresses.len();
        let mut rules = BTreeSet::new();
        for address in addresses {
            let ip = address.ip();
            if address.port() == 0
                || ip.is_unspecified()
                || ip.is_multicast()
                || ip == IpAddr::V4(Ipv4Addr::BROADCAST)
                || matches!(address, SocketAddr::V6(v6) if v6.scope_id() != 0 || v6.ip().to_ipv4_mapped().is_some())
                || !rules.insert(address)
            {
                return None;
            }
        }
        debug_assert_eq!(rules.len(), count);
        Some(Self { pins: Arc::new(rules), phone_review: false })
    }

    pub(crate) fn phone_review() -> Self {
        Self { phone_review: true, ..Self::default() }
    }

    pub(crate) fn empty(&self) -> bool {
        self.pins.is_empty() && !self.phone_review
    }
    fn eligible(&self, endpoint: SocketAddr) -> bool {
        if !self.phone_review {
            return self.pins.contains(&endpoint);
        }
        endpoint.port() != 0 &&
            !matches!(endpoint, SocketAddr::V6(v6) if v6.scope_id() != 0 || v6.flowinfo() != 0) &&
            wechat_protocol::media::validate_pinned_link_thumbnail(
                "https://relay.example/", SocketAddr::new(endpoint.ip(), 443)
            ).is_ok()
    }

    fn select(
        &self,
        candidates: &[RelayCandidate],
    ) -> Option<RelayCandidate> {
        candidates
            .iter()
            .copied()
            .find(|(_, _, endpoint)| self.eligible(*endpoint))
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct RelayReviewView {
    id: String,
    endpoint: String,
}

struct RelayReview {
    candidate: RelayCandidate,
    id: String,
    until: Instant,
    approved: bool,
    consumed: bool,
}

#[derive(Default)]
struct RelayGate(Option<RelayReview>);

impl RelayGate {
    fn prepare(&mut self, candidate: RelayCandidate, now: Instant) -> Result<bool> {
        if self.0.is_none() {
            let id = crypto::random::<16>()?.iter().map(|byte| format!("{byte:02x}")).collect();
            self.0 = Some(RelayReview {
                candidate, id, until: now + Duration::from_secs(15), approved: false, consumed: false,
            });
        }
        let review = self.0.as_mut().context("Missing call relay approval")?;
        ensure!(review.candidate == candidate && now < review.until && !review.consumed,
                "Call relay review expired or changed");
        if !review.approved { return Ok(false); }
        review.consumed = true;
        Ok(true)
    }

    fn view(&self, now: Instant) -> Option<RelayReviewView> {
        let review = self.0.as_ref()?;
        (!review.approved && !review.consumed && now < review.until)
            .then(|| RelayReviewView { id: review.id.clone(), endpoint: review.candidate.2.to_string() })
    }

    fn approve(&mut self, id: &str, endpoint: SocketAddr, now: Instant) -> bool {
        let Some(review) = self.0.as_mut().filter(|item| {
            !item.approved && !item.consumed && item.id == id && item.candidate.2 == endpoint && now < item.until
        }) else { return false; };
        review.approved = true;
        true
    }

    fn wakes_waiter(&self, now: Instant) -> bool {
        self.0.as_ref().is_some_and(|item| !item.consumed && (item.approved || now >= item.until))
    }
}

#[cfg(test)]
#[test]
fn ios_phone_relay_review_requires_one_exact_current_public_route() {
    let relay: SocketAddr = "8.8.8.8:4000".parse().unwrap();
    let alternate: SocketAddr = "1.1.1.1:4000".parse().unwrap();
    let rules = RelayRules::phone_review();
    for refused in ["10.0.0.1:4000", "127.0.0.1:4000", "100.64.1.2:4000", "192.0.2.1:4000",
                    "[::ffff:8.8.8.8]:4000", "[fe80::1]:4000", "8.8.8.8:0"] {
        assert!(rules.select(&[(0, 0, refused.parse().unwrap())]).is_none());
    }
    let chosen = rules.select(&[(0, 0, "10.0.0.1:4000".parse().unwrap()), (1, 2, relay), (1, 3, alternate)]).unwrap();
    assert_eq!(chosen, (1, 2, relay));
    let pinned = RelayRules::new(vec![alternate]).unwrap();
    assert_eq!(pinned.select(&[chosen, (1, 3, alternate)]), Some((1, 3, alternate)));
    let now = Instant::now();
    let mut gate = RelayGate::default();
    assert!(!gate.prepare(chosen, now).unwrap());
    assert!(!gate.wakes_waiter(now));
    let request = gate.view(now).unwrap();
    assert_eq!(request.endpoint, relay.to_string());
    assert!(!gate.approve("different", relay, now) && !gate.approve(&request.id, alternate, now));
    assert!(gate.prepare((1, 3, alternate), now).is_err(), "never fall back to a second route");
    assert!(gate.approve(&request.id, relay, now));
    assert!(gate.wakes_waiter(now));
    assert!(!gate.approve(&request.id, relay, now) && gate.view(now).is_none());
    assert!(gate.prepare(chosen, now).unwrap());
    assert!(!gate.wakes_waiter(now));
    assert!(gate.prepare(chosen, now).is_err(), "one use only");
    let mut expired = RelayGate::default();
    assert!(!expired.prepare(chosen, now).unwrap());
    let prompt = expired.view(now).unwrap();
    let expiry = now + Duration::from_secs(15);
    assert!(expired.wakes_waiter(expiry));
    assert!(!expired.approve(&prompt.id, relay, expiry) && expired.view(expiry).is_none());
    assert!(expired.prepare(chosen, expiry).is_err());
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Phase {
    Connecting,
    Ringing,
    Ready,
    Ending,
    Ended,
    NotSubmitted,
    PeerBusy,
    PeerDeclined,
    NoAnswer,
    RelayUnavailable,
    Unconfirmed,
}

impl Phase {
    pub(crate) fn terminal(self) -> bool {
        matches!(
            self,
            Self::Ended
                | Self::NotSubmitted
                | Self::RelayUnavailable
                | Self::Unconfirmed
                | Self::PeerBusy
                | Self::PeerDeclined
                | Self::NoAnswer
        )
    }
}

#[derive(Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct RosterView {
    group_members: Option<Vec<RosterMember>>,
    peer_microphone_muted: Option<bool>,
    peer_camera_enabled: Option<bool>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct RosterMember {
    member_id: u16,
    contact_id: String,
    membership: &'static str,
    microphone_enabled: Option<bool>,
    camera_enabled: Option<bool>,
}

impl RosterView {
    fn conference(members: Vec<wechat_calls::session::ConferenceMember>, account: &str) -> Self {
        let members = members
            .into_iter()
            .filter_map(|member| {
                if member.username == account
                    || !crate::group_creation::valid_display(&member.username)
                    || member.username.len() > 128
                {
                    return None;
                }
                let membership = match member.status {
                    1 => "joined",
                    2 | 3 => "invited",
                    _ => return None,
                };
                Some(RosterMember {
                    member_id: member.member_id,
                    contact_id: member.username,
                    membership,
                    microphone_enabled: (member.status == 1)
                        .then_some(member.microphone_enabled)
                        .flatten(),
                    camera_enabled: (member.status == 1)
                        .then_some(member.camera_enabled)
                        .flatten(),
                })
            })
            .take(128)
            .collect();
        Self {
            group_members: Some(members),
            ..Default::default()
        }
    }
}

struct Shared {
    stop: AtomicBool,
    mutation: AtomicBool,
    phase: Mutex<Phase>,
    audio: Mutex<Option<Box<XMCallAudioPort>>>,
    video: Mutex<Option<Box<XMCallVideoPort>>>,
    camera: Mutex<Option<Arc<call_video::Camera>>>,
    media_gate: Mutex<Option<CallAudioMedia>>,
    audio_open: Arc<AtomicBool>,
    invitations: Mutex<Option<conference::InvitationSummary>>,
    conference_video: Mutex<Option<Arc<conference_video::XMConferenceVideo>>>,
    invite_queue: Mutex<conference::InviteQueue>,
    roster: Mutex<RosterView>,
    relay_gate: Mutex<RelayGate>,
}

impl Shared {
    fn relay_review_wakes_waiter(&self) -> bool {
        self.relay_gate.lock().is_ok_and(|gate| gate.wakes_waiter(Instant::now()))
    }

    fn authorize_relay(&self, rules: &RelayRules, candidates: &[RelayCandidate]) -> Result<Option<RelayCandidate>> {
        let selected = rules.select(candidates).context("No eligible call relay")?;
        if !rules.phone_review { return Ok(Some(selected)); }
        let mut gate = self.relay_gate.lock().map_err(|_| anyhow::anyhow!("Relay gate unavailable"))?;
        ensure!(self.audio_open.load(Ordering::Acquire) && !self.stop.load(Ordering::Acquire));
        Ok(gate.prepare(selected, Instant::now())?.then_some(selected))
    }

    fn publish_roster(&self, view: RosterView) {
        if let Ok(mut roster) = self.roster.lock() {
            if self.audio_open.load(Ordering::Acquire) {
                *roster = view;
            }
        }
    }

    fn phase(&self) -> Phase {
        self.phase.lock().map(|p| *p).unwrap_or(Phase::Unconfirmed)
    }
    fn publish(&self, phase: Phase) {
        if let Ok(mut current) = self.phase.lock() {
            if !current.terminal()
                && (!matches!(phase, Phase::Ready | Phase::Ringing | Phase::Connecting)
                    || !self.stop.load(Ordering::Acquire))
            {
                *current = phase;
            }
        }
    }
    fn silence(&self) {
        self.audio_open.store(false, Ordering::Release);
        if let Ok(mut gate) = self.relay_gate.lock() { *gate = RelayGate::default(); }
        if let Ok(mut roster) = self.roster.lock() {
            *roster = RosterView::default();
        }
        if let Ok(mut grid) = self.conference_video.lock() {
            if let Some(grid) = grid.take() {
                grid.close();
            }
        }
        if let Ok(mut camera) = self.camera.lock() {
            if let Some(camera) = camera.take() {
                camera.stop();
            }
        }
        if let Ok(mut gate) = self.media_gate.lock() {
            if let Some(media) = gate.take() {
                media.close();
            }
        }
        if let Ok(mut audio) = self.audio.lock() {
            audio.take();
        }
        if let Ok(mut video) = self.video.lock() {
            video.take();
        }
    }
    fn finish(&self, phase: Phase) {
        self.silence();
        self.publish(phase);
    }
    fn pending_camera(&self) -> Option<(Arc<call_video::Camera>, call_video::CameraIntent)> {
        let camera = self.camera.lock().ok()?.as_ref()?.clone();
        let intent = camera.next()?;
        Some((camera, intent))
    }
}

pub(crate) struct VoiceCall {
    pub(crate) id: String,
    pub(crate) generation: u64,
    pub(crate) video: bool,
    group: Option<String>,
    shared: Arc<Shared>,
    worker: JoinHandle<()>,
}

impl VoiceCall {
    pub(crate) fn can_enter_picture_in_picture(&self) -> bool {
        self.video && self.phase() == Phase::Ready && !self.shared.stop.load(Ordering::Acquire)
            && self.shared.invite_queue.lock().is_ok_and(|queue| queue.idle_for_handoff())
    }

    pub(crate) fn relay_review(&self) -> Option<RelayReviewView> {
        if !matches!(self.phase(), Phase::Connecting | Phase::Ringing)
            || !self.shared.audio_open.load(Ordering::Acquire) { return None; }
        self.shared.relay_gate.lock().ok()?.view(Instant::now())
    }

    pub(crate) fn approve_relay(&self, ticket: &str, endpoint: SocketAddr) -> bool {
        if !matches!(self.phase(), Phase::Connecting | Phase::Ringing) { return false; }
        self.shared.relay_gate.lock().is_ok_and(|mut gate| {
            self.shared.audio_open.load(Ordering::Acquire) && !self.shared.stop.load(Ordering::Acquire)
                && gate.approve(ticket, endpoint, Instant::now())
        })
    }

    pub(crate) fn roster(&self) -> Option<RosterView> {
        if !matches!(self.phase(), Phase::Ringing | Phase::Ready)
            || !self.shared.audio_open.load(Ordering::Acquire)
        {
            return None;
        }
        let roster = self.shared.roster.lock().ok()?;
        self.shared
            .audio_open
            .load(Ordering::Acquire)
            .then(|| roster.clone())
    }

    pub(crate) fn invitation_summary(&self) -> Option<conference::InvitationSummary> {
        *self.shared.invitations.lock().ok()?
    }

    pub(crate) fn invite_result(&self) -> Option<conference::InviteReceipt> {
        self.shared.invite_queue.lock().ok()?.receipt.clone()
    }

    pub(crate) fn queue_invite(&self, group: &str, id: String, members: Vec<String>) -> bool {
        self.group.as_deref() == Some(group)
            && self.phase() == Phase::Ready
            && !self.shared.stop.load(Ordering::Acquire)
            && self.shared.audio_open.load(Ordering::Acquire)
            && self
                .shared
                .invite_queue
                .lock()
                .is_ok_and(|mut queue| queue.enqueue(id, members))
    }

    pub(crate) fn phase(&self) -> Phase {
        let phase = self.shared.phase();
        if self.worker.is_finished() && !phase.terminal() {
            Phase::Unconfirmed
        } else {
            phase
        }
    }
    pub(crate) fn stop(&self) {
        self.shared.stop.store(true, Ordering::Release);
        self.shared.silence();
        self.shared.publish(Phase::Ending);
    }
    pub(crate) fn take_audio(&self) -> Option<Box<XMCallAudioPort>> {
        if self.phase() != Phase::Ready || !self.shared.audio_open.load(Ordering::Acquire) {
            return None;
        }
        self.shared.audio.lock().ok()?.take()
    }
    pub(crate) fn busy(&self) -> bool {
        !self.worker.is_finished() || self.phase() == Phase::Unconfirmed
    }
    pub(crate) fn take_video(&self) -> Option<Box<XMCallVideoPort>> {
        if self.phase() != Phase::Ready || !self.shared.audio_open.load(Ordering::Acquire) {
            return None;
        }
        self.shared.video.lock().ok()?.take()
    }

    pub(crate) fn take_conference_video(&self) -> Option<Box<conference_video::XMConferenceVideo>> {
        if self.phase() != Phase::Ready || !self.shared.audio_open.load(Ordering::Acquire) {
            return None;
        }
        Some(self.shared.conference_video.lock().ok()?.as_ref()?.handle())
    }
}

impl Drop for VoiceCall {
    fn drop(&mut self) {
        self.stop();
    }
}

struct Owner {
    account: Arc<AtomicBool>,
    foreground: Arc<AtomicBool>,
    lease: AccountLease,
    offer_current: Arc<AtomicBool>,
    offer_deadline: Instant,
    joined: AtomicBool,
    shared: Arc<Shared>,
}

impl Owner {
    fn current(&self) -> bool {
        self.account.load(Ordering::Acquire)
            && self.foreground.load(Ordering::Acquire)
            && self.lease.current()
    }
    fn progressing(&self) -> bool {
        self.current()
            && !self.shared.stop.load(Ordering::Acquire)
            && (self.joined.load(Ordering::Acquire)
                || (self.offer_current.load(Ordering::Acquire)
                    && Instant::now() < self.offer_deadline))
    }
}

pub(crate) fn start(
    client: NativeClient,
    account: String,
    id: String,
    caller: String,
    generation: u64,
    account_open: Arc<AtomicBool>,
    foreground: Arc<AtomicBool>,
    offer: DeclineOffer,
    rules: RelayRules,
) -> Result<VoiceCall> {
    ensure!(
        matches!(offer.invite.room_type, Some(1 | 2))
            && offer.invite.caller_username.as_deref() == Some(caller.as_str())
    );
    let deadline = offer.deadline;
    let active = offer.current.clone();
    spawn(
        client,
        account,
        id,
        generation,
        account_open,
        foreground,
        Start::Incoming { offer, caller },
        rules,
        active,
        deadline,
    )
}

pub(crate) fn dial(
    client: NativeClient,
    account: String,
    id: String,
    peer: String,
    confirmed: &str,
    video: bool,
    generation: u64,
    account_open: Arc<AtomicBool>,
    foreground: Arc<AtomicBool>,
    rules: RelayRules,
) -> Result<VoiceCall> {
    ensure!(
        dial_target(&account, &peer, confirmed),
        "Unconfirmed call recipient"
    );
    spawn(
        client,
        account,
        id,
        generation,
        account_open,
        foreground,
        Start::Outgoing { peer, video },
        rules,
        Arc::new(AtomicBool::new(true)),
        Instant::now() + Duration::from_secs(55),
    )
}

pub(crate) fn join_conference(
    client: NativeClient,
    account: String,
    id: String,
    generation: u64,
    account_open: Arc<AtomicBool>,
    foreground: Arc<AtomicBool>,
    offer: ConferenceOffer,
    video: bool,
    rules: RelayRules,
) -> Result<VoiceCall> {
    ensure!(offer.context.callee_username == account);
    let deadline = offer.deadline;
    let active = offer.current.clone();
    spawn(
        client,
        account,
        id,
        generation,
        account_open,
        foreground,
        Start::Conference(conference::Entry::Join { offer, video }),
        rules,
        active,
        deadline,
    )
}

pub(crate) fn create_conference(
    client: NativeClient,
    account: String,
    id: String,
    generation: u64,
    account_open: Arc<AtomicBool>,
    foreground: Arc<AtomicBool>,
    group: String,
    invitees: Vec<String>,
    video: bool,
    rules: RelayRules,
) -> Result<VoiceCall> {
    ensure!(conference_targets(&account, &group, &invitees));
    spawn(
        client,
        account,
        id,
        generation,
        account_open,
        foreground,
        Start::Conference(conference::Entry::Create {
            group,
            invitees,
            video,
        }),
        rules,
        Arc::new(AtomicBool::new(true)),
        Instant::now() + Duration::from_secs(55),
    )
}

pub(crate) fn conference_targets(account: &str, group: &str, invitees: &[String]) -> bool {
    conference::valid_targets(account, group, invitees)
}

pub(crate) fn dial_target(account: &str, peer: &str, confirmed: &str) -> bool {
    peer == confirmed && crate::contact_remark::valid_peer(peer, account)
}

enum Start {
    Conference(conference::Entry),
    Incoming { offer: DeclineOffer, caller: String },
    Outgoing { peer: String, video: bool },
}

fn spawn(
    client: NativeClient,
    account: String,
    id: String,
    generation: u64,
    account_open: Arc<AtomicBool>,
    foreground: Arc<AtomicBool>,
    intent: Start,
    rules: RelayRules,
    offer_current: Arc<AtomicBool>,
    offer_deadline: Instant,
) -> Result<VoiceCall> {
    ensure!(!rules.empty() && generation != 0);
    let lease = client.account_lease()?;
    let state = client.export_account_state()?;
    ensure!(state.own_username == account);
    let video = match &intent {
        Start::Incoming { offer, .. } => offer.invite.room_type == Some(1),
        Start::Outgoing { video, .. } => *video,
        Start::Conference(entry) => entry.video(),
    };
    let (group, queue) = match &intent {
        Start::Conference(entry) => (Some(entry.group().to_owned()), entry.invite_queue()),
        _ => (None, conference::InviteQueue::default()),
    };
    let shared = Arc::new(Shared {
        stop: AtomicBool::new(false),
        mutation: AtomicBool::new(false),
        phase: Mutex::new(Phase::Connecting),
        audio: Mutex::new(None),
        video: Mutex::new(None),
        camera: Mutex::new(None),
        media_gate: Mutex::new(None),
        audio_open: Arc::new(AtomicBool::new(true)),
        invitations: Mutex::new(None),
        conference_video: Mutex::new(None),
        invite_queue: Mutex::new(queue),
        roster: Mutex::new(RosterView::default()),
        relay_gate: Mutex::new(RelayGate::default()),
    });
    let owner = Arc::new(Owner {
        account: account_open,
        foreground,
        lease,
        offer_current,
        offer_deadline,
        joined: AtomicBool::new(false),
        shared: shared.clone(),
    });
    ensure!(owner.progressing());
    let worker = thread::Builder::new()
        .name("xiaomei-voice-call".into())
        .spawn(move || {
            let result = voice_worker(owner.clone(), client, state, intent, generation, rules);
            let phase = result.unwrap_or_else(|_| {
                if owner.shared.mutation.load(Ordering::Acquire) {
                    Phase::Unconfirmed
                } else {
                    Phase::NotSubmitted
                }
            });
            owner.shared.finish(phase);
        })?;
    Ok(VoiceCall {
        id,
        generation,
        video,
        group,
        shared,
        worker,
    })
}

struct Signaling<'a> {
    client: &'a NativeClient,
    runtime: tokio::runtime::Runtime,
    owner: Arc<Owner>,
    step: Cell<u8>,
    outgoing: bool,
    av_revision: Cell<Option<u32>>,
}

fn is_join(route: CallHostRoute, request: &[u8]) -> Result<bool> {
    transfer_is(route, request, CallOperation::Join)
}

fn transfer_is(route: CallHostRoute, request: &[u8], operation: CallOperation) -> Result<bool> {
    if route != CallHostRoute::Transfer {
        return Ok(false);
    }
    let common = CommonRequest::decode(request)?;
    let Some(body) = common.body else {
        return Ok(false);
    };
    let fields = p::decode(&body)?;
    Ok(common.unknown_fields.is_empty()
        && p::scalar(&fields, 2)? == u64::from(operation.command_id())
        && p::optional_data(&fields, 3)? == Some(b"wechat")
        && p::optional_data(&fields, 4)? == Some(operation.path().as_bytes()))
}

fn admit_route(
    outgoing: bool,
    step: u8,
    route: CallHostRoute,
    request: &[u8],
) -> Result<Option<bool>> {
    // The boolean denotes teardown: allow a single verified cancel/exit after
    // a local stop, but never after account revocation.
    Ok(match (outgoing, step, route) {
        (_, 0, CallHostRoute::AppAuth)
        | (true, 1, CallHostRoute::Invite)
        | (false, 1, CallHostRoute::RingingAck) => Some(false),
        (false, 2, CallHostRoute::Transfer) if is_join(route, request)? => Some(false),
        (true, 2, CallHostRoute::LiveSync) | (false, 3, CallHostRoute::LiveSync) => Some(false),
        (true, 2, CallHostRoute::Cancel) => Some(true),
        (true, 2, CallHostRoute::Transfer) | (false, 3, CallHostRoute::Transfer)
            if is_teardown_request(route, request)? =>
        {
            Some(true)
        }
        _ => None,
    })
}

impl PersonalTransport for Signaling<'_> {
    fn call_rpc(
        &self,
        state: &mut AccountState,
        route: CallHostRoute,
        request: &[u8],
    ) -> Result<Vec<u8>> {
        let step = self.step.get();
        let switch = if step == (if self.outgoing { 2 } else { 3 })
            && self.owner.joined.load(Ordering::Acquire)
            && transfer_is(route, request, CallOperation::SwitchAv)?
        {
            self.owner
                .shared
                .pending_camera()
                .filter(|(_, intent)| self.av_revision.get() == Some(intent.revision))
        } else {
            None
        };
        let exit = if switch.is_some() {
            false
        } else {
            admit_route(self.outgoing, step, route, request)?
                .ok_or_else(|| anyhow::anyhow!("Unexpected iOS call action"))?
        };
        if !(if exit {
            self.owner.current()
        } else {
            self.owner.progressing()
        }) {
            return Err(CallRpcNotSubmitted.into());
        }
        if route != CallHostRoute::LiveSync && switch.is_none() {
            self.step.set(step + 1);
        }
        let permit = self.owner.clone();
        let before = move || {
            if !(if exit {
                permit.current()
            } else {
                permit.progressing()
            }) {
                return Err(CallRpcNotSubmitted.into());
            }
            if let Some((camera, intent)) = switch {
                if !camera
                    .next()
                    .is_some_and(|next| next.revision == intent.revision)
                {
                    return Err(CallRpcNotSubmitted.into());
                }
            }
            if matches!(
                route,
                CallHostRoute::Transfer
                    | CallHostRoute::RingingAck
                    | CallHostRoute::Invite
                    | CallHostRoute::Cancel
            ) {
                permit.shared.mutation.store(true, Ordering::Release);
            }
            Ok(())
        };
        let reply = if route == CallHostRoute::LiveSync {
            let owner = self.owner.clone();
            self.runtime.block_on(self.client.call_live_sync_guarded(
                request.to_vec(),
                before,
                async move {
                    while owner.progressing()
                        && owner.shared.audio_open.load(Ordering::Acquire)
                        && owner.shared.pending_camera().is_none()
                        && !owner.shared.relay_review_wakes_waiter()
                    {
                        tokio::time::sleep(Duration::from_millis(80)).await;
                    }
                },
            ))?
        } else {
            self.runtime.block_on(
                self.client
                    .call_rpc_guarded(route, request.to_vec(), before),
            )?
        };
        let latest = self.client.export_account_state()?;
        ensure!(
            self.owner.lease.current()
                && state.own_username == latest.own_username
                && state.uin == latest.uin
        );
        *state = latest;
        Ok(reply)
    }
}

struct Tasks(u32);
impl Tasks {
    fn next(&mut self) -> Result<TaskIds> {
        let host = self
            .0
            .checked_add(1)
            .ok_or_else(|| anyhow::anyhow!("Call tasks exhausted"))?;
        let sdk = host
            .checked_add(1)
            .ok_or_else(|| anyhow::anyhow!("Call tasks exhausted"))?;
        self.0 = sdk;
        Ok(TaskIds { host, sdk })
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum RoomPhase {
    Ringing,
    Joined,
    Finished,
    PendingTeardown,
    Unknown,
}

enum Control {
    Incoming(NativeIncomingSession),
    Outgoing(NativePersonalSession),
}

impl Control {
    fn remote_av(&self) -> RosterView {
        let (peer_microphone_muted, peer_camera_enabled) = match self {
            Self::Incoming(call) => (call.peer_microphone_muted(), call.peer_camera_enabled()),
            Self::Outgoing(call) => (call.peer_microphone_muted(), call.peer_camera_enabled()),
        };
        RosterView {
            peer_microphone_muted,
            peer_camera_enabled,
            ..Default::default()
        }
    }

    fn phase(&self) -> RoomPhase {
        match self {
            Self::Incoming(call) => match call.phase() {
                IncomingPhase::Joined => RoomPhase::Joined,
                IncomingPhase::Finished => RoomPhase::Finished,
                IncomingPhase::TerminalPending => RoomPhase::PendingTeardown,
                _ => RoomPhase::Unknown,
            },
            Self::Outgoing(call) => match call.phase() {
                PersonalPhase::Ringing => RoomPhase::Ringing,
                PersonalPhase::Joined => RoomPhase::Joined,
                PersonalPhase::Finished => RoomPhase::Finished,
                PersonalPhase::TerminalPending => RoomPhase::PendingTeardown,
                _ => RoomPhase::Unknown,
            },
        }
    }

    fn poll(
        &mut self,
        host: &Signaling<'_>,
        state: &mut AccountState,
        auth: AppAuthority,
        tasks: TaskIds,
    ) -> Result<SyncProgress> {
        match self {
            Self::Incoming(call) => call.poll(host, state, auth, tasks),
            Self::Outgoing(call) => call.poll(host, state, auth, tasks),
        }
    }

    fn negotiate(
        &mut self,
        state: &AccountState,
        auth: AppAuthority,
        rules: &RelayRules,
        shared: &Shared,
    ) -> Result<Option<(SocketAddr, NegotiatedMedia)>> {
        macro_rules! select {
            ($call:expr) => {{
                if !$call.media_ready(state, auth)? {
                    return Ok(None);
                }
                let Some((connection, udp, endpoint)) = shared.authorize_relay(rules, &$call.relay_candidates()?)?
                else { return Ok(None); };
                Ok(Some((
                    endpoint,
                    $call.take_media(state, auth, connection, udp)?,
                )))
            }};
        }
        match self {
            Self::Incoming(call) => select!(call),
            Self::Outgoing(call) => select!(call),
        }
    }

    fn finish(
        &mut self,
        host: &Signaling<'_>,
        state: &mut AccountState,
        auth: AppAuthority,
        tasks: TaskIds,
    ) -> Result<()> {
        // Match the source actor: server exit is not proof of heard audio.
        match self {
            Self::Incoming(call) => match call.phase() {
                IncomingPhase::Joined => call.exit(host, state, auth, tasks, false),
                IncomingPhase::TerminalPending => {
                    call.finish_remote(host, state, auth, tasks, false)
                }
                _ => anyhow::bail!("No confirmed incoming teardown"),
            },
            Self::Outgoing(call) => match call.phase() {
                PersonalPhase::Ringing => call.cancel(host, state, auth, tasks),
                PersonalPhase::Joined => call.exit(host, state, auth, tasks, false),
                PersonalPhase::TerminalPending => {
                    call.finish_remote(host, state, auth, tasks, false)
                }
                _ => anyhow::bail!("No confirmed outgoing teardown"),
            },
        }
    }

    fn switch_camera(
        &mut self,
        host: &Signaling<'_>,
        state: &mut AccountState,
        auth: AppAuthority,
        intent: call_video::CameraIntent,
        when: u64,
        tasks: TaskIds,
    ) -> Result<()> {
        host.av_revision.set(Some(intent.revision));
        let result = match self {
            Self::Incoming(call) => {
                call.switch_av(host, state, auth, intent.mic, intent.enabled, when, tasks)
            }
            Self::Outgoing(call) => {
                call.switch_av(host, state, auth, intent.mic, intent.enabled, when, tasks)
            }
        };
        host.av_revision.set(None);
        result
    }
}

fn verified_dial_peer(result: wechat_protocol::ContactLookup, account: &str, peer: &str) -> bool {
    crate::directory::one_contact(result, peer)
        .is_some_and(|record| crate::contact_remark::eligible_flags(&record, account).is_some())
}

fn remote_result(action: RemoteTermination) -> Phase {
    match action {
        RemoteTermination::Exit(RemoteExitReason::PeerBusy) => Phase::PeerBusy,
        RemoteTermination::Exit(RemoteExitReason::PeerRejected) => Phase::PeerDeclined,
        RemoteTermination::NoResponseCancel => Phase::NoAnswer,
        _ => Phase::Ended,
    }
}

fn voice_worker(
    owner: Arc<Owner>,
    client: NativeClient,
    mut state: AccountState,
    intent: Start,
    generation: u64,
    rules: RelayRules,
) -> Result<Phase> {
    let intent = match intent {
        Start::Conference(entry) => {
            return conference::run(owner, &client, state, entry, generation, rules)
        }
        direct => direct,
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    let host = Signaling {
        client: &client,
        runtime,
        owner: owner.clone(),
        step: Cell::new(0),
        outgoing: matches!(&intent, Start::Outgoing { .. }),
        av_revision: Cell::new(None),
    };
    let authority = app_authority(&state, generation);
    let mut tasks = Tasks(u32::from_be_bytes(crypto::random::<4>()?) & 0x3fff_ffff);
    let first = tasks.next()?;
    let video = match &intent {
        Start::Incoming { offer, .. } => offer.invite.room_type == Some(1),
        Start::Outgoing { video, .. } => *video,
        Start::Conference(_) => unreachable!(),
    };
    let (mut parameters, offer) = if video {
        (
            independent_video_parameters(false)?,
            VoiceOffer::from_owned_random_video(
                state.device.client_version,
                crypto::random::<32>()?,
                VideoOfferOptions::default(),
            )?,
        )
    } else {
        (
            independent_voice_parameters()?,
            VoiceOffer::from_owned_random(state.device.client_version, crypto::random::<32>()?)?,
        )
    };
    parameters.apply_offer(&offer);

    let (mut session, mut failure) = match intent {
        Start::Conference(_) => unreachable!(),
        Start::Incoming { offer, caller } => {
            let mut session = NativeIncomingSession::authenticate(
                &host,
                &mut state,
                authority,
                first.host,
                crypto::random::<32>()?,
                parameters,
                &offer.invite,
                &caller,
            )?;
            session.ringing_ack_with_camera(&host, &mut state, authority, false, tasks.next()?)?;
            if session.phase() == IncomingPhase::Finished {
                return Ok(Phase::Ended);
            }
            let offered = session.ringing_relay_candidates()?;
            ensure!(
                rules.phone_review || offered.is_empty() || rules.select(&offered).is_some(),
                "No approved ringing relay"
            );
            let joined =
                session.accept_with_camera(&host, &mut state, authority, false, tasks.next()?);
            if session.phase() != IncomingPhase::Joined {
                joined?;
                return Ok(Phase::Unconfirmed);
            }
            (Control::Incoming(session), joined.is_err())
        }
        Start::Outgoing { peer, .. } => {
            ensure!(owner.progressing());
            let gate = owner.clone();
            let contact = host.runtime.block_on(client.lookup_contacts_guarded(
                &[peer.clone()],
                move || {
                    ensure!(gate.progressing(), "Dial recipient lookup retired");
                    Ok(())
                },
            ))?;
            ensure!(
                owner.progressing() && verified_dial_peer(contact, &state.own_username, &peer),
                "No exact ordinary contact evidence"
            );
            let mut session = NativePersonalSession::authenticate(
                &host,
                &mut state,
                authority,
                first.host,
                crypto::random::<32>()?,
                parameters,
            )?;
            let invite_id = u64::try_from(
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)?
                    .as_millis(),
            )?;
            let invitation = session.invite_with_mode(
                &host,
                &mut state,
                authority,
                &peer,
                if video {
                    CallMediaMode::Video {
                        camera_enabled: false,
                    }
                } else {
                    CallMediaMode::Voice
                },
                invite_id,
                tasks.next()?,
            );
            if invitation.is_err()
                && !matches!(
                    session.phase(),
                    PersonalPhase::Ringing | PersonalPhase::Joined
                )
            {
                invitation?;
                unreachable!();
            }
            if session.phase() == PersonalPhase::Ringing {
                owner.shared.publish(Phase::Ringing);
            }
            (Control::Outgoing(session), invitation.is_err())
        }
    };

    let mut media = None;
    let mut setup_deadline = None;
    let call_deadline = Instant::now() + Duration::from_secs(60 * 60);
    let mut terminal = None;
    let mut last_switch = 0u64;
    while !failure {
        match session.phase() {
            RoomPhase::Finished | RoomPhase::PendingTeardown | RoomPhase::Unknown => break,
            RoomPhase::Ringing => {
                if Instant::now() >= owner.offer_deadline
                    && !owner.shared.stop.load(Ordering::Acquire)
                {
                    terminal = Some(Phase::NoAnswer);
                }
            }
            RoomPhase::Joined => {
                if !owner.joined.swap(true, Ordering::AcqRel) {
                    owner.shared.publish(Phase::Connecting);
                    setup_deadline = Some(Instant::now() + Duration::from_secs(28));
                }
            }
        }
        if !owner.progressing() || Instant::now() >= call_deadline {
            break;
        }
        owner.shared.publish_roster(session.remote_av());
        if owner.shared.phase() == Phase::Connecting
            && setup_deadline.is_some_and(|limit| Instant::now() >= limit)
        {
            failure = true;
            break;
        }
        if media
            .as_ref()
            .is_some_and(JoinHandle::<Result<()>>::is_finished)
        {
            failure = true;
            break;
        }
        if media.is_none() && session.phase() == RoomPhase::Joined {
            match install_media(
                &mut session,
                &state,
                authority,
                &owner,
                generation,
                &rules,
                video,
            ) {
                Ok(Some(worker)) => media = Some(worker),
                Ok(None) => {}
                Err(_) => {
                    failure = true;
                    break;
                }
            }
        }
        if let Some((camera, intent)) = owner.shared.pending_camera() {
            let now = u64::try_from(
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)?
                    .as_millis(),
            )?;
            last_switch = now.max(last_switch + 1);
            let accepted = session
                .switch_camera(
                    &host,
                    &mut state,
                    authority,
                    intent,
                    last_switch,
                    tasks.next()?,
                )
                .is_ok();
            camera.complete(intent, accepted);
            continue;
        }
        match session.poll(&host, &mut state, authority, tasks.next()?) {
            Ok(SyncProgress::Terminal(action)) => {
                terminal = Some(remote_result(action));
                break;
            }
            Ok(_) => thread::sleep(Duration::from_millis(180)),
            Err(error)
                if owner.progressing()
                    && (owner.shared.pending_camera().is_some() || owner.shared.relay_review_wakes_waiter())
                    && error.is::<CallLiveSyncInterrupted>() =>
            {
                continue
            }
            Err(error)
                if !owner.progressing()
                    && (error.is::<CallLiveSyncInterrupted>()
                        || error.is::<CallRpcNotSubmitted>()) =>
            {
                if session.phase() == RoomPhase::Ringing
                    && Instant::now() >= owner.offer_deadline
                    && !owner.shared.stop.load(Ordering::Acquire)
                {
                    terminal = Some(Phase::NoAnswer);
                }
                break;
            }
            Err(_) => {
                failure = true;
                break;
            }
        }
    }
    owner.shared.publish(Phase::Ending);
    owner.shared.silence();
    if let Some(worker) = media {
        let _ = worker.join();
    }
    if session.phase() != RoomPhase::Finished {
        if !owner.current() {
            return Ok(Phase::Unconfirmed);
        }
        session.finish(&host, &mut state, authority, tasks.next()?)?;
    }
    Ok(terminal.unwrap_or(if failure {
        Phase::RelayUnavailable
    } else {
        Phase::Ended
    }))
}

fn install_media(
    session: &mut Control,
    state: &AccountState,
    authority: wechat_protocol::calls::app_session::AppAuthority,
    owner: &Arc<Owner>,
    generation: u64,
    rules: &RelayRules,
    video: bool,
) -> Result<Option<JoinHandle<Result<()>>>> {
    let Some((endpoint, negotiated)) = session.negotiate(state, authority, rules, &owner.shared)? else {
        return Ok(None);
    };
    ensure!(
        negotiated.relay.endpoint == endpoint
            && negotiated.video_enabled == video
            && owner.progressing()
    );
    let (device, audio, capture) = call_audio::duplex(owner.shared.audio_open.clone());
    let (screen, receiver, video_tx) = if video {
        let (port, ingress, tx) = call_video::duplex(
            negotiated.peer_member,
            owner.shared.audio_open.clone(),
            negotiated.video_dec_cap_mask,
        );
        (Some(port), Some(ingress), tx)
    } else {
        (None, None, None)
    };
    {
        let mut gate = owner
            .shared
            .media_gate
            .lock()
            .map_err(|_| anyhow::anyhow!("Audio unavailable"))?;
        ensure!(owner.progressing() && owner.shared.audio_open.load(Ordering::Acquire));
        *owner
            .shared
            .audio
            .lock()
            .map_err(|_| anyhow::anyhow!("Audio unavailable"))? = Some(device);
        *owner
            .shared
            .video
            .lock()
            .map_err(|_| anyhow::anyhow!("Video unavailable"))? = screen;
        *owner
            .shared
            .camera
            .lock()
            .map_err(|_| anyhow::anyhow!("Camera unavailable"))? =
            receiver.as_ref().and_then(|video| video.camera()).cloned();
        *gate = Some(audio.clone());
    }
    let transport = VoiceMedia {
        owner: owner.clone(),
        endpoint,
        audio,
        video: receiver,
    };
    let epoch = MediaEpoch {
        account_generation: generation,
        logout_epoch: 0,
        call_generation: 1,
        key_generation: 1,
    };
    let options = DirectMediaOptions {
        epoch,
        peer_idle_timeout: Duration::from_secs(24),
    };
    Ok(Some(
        thread::Builder::new()
            .name("xiaomei-voice-media".into())
            .spawn(move || transport.run(options, negotiated, capture, video_tx))?,
    ))
}

struct VoiceMedia {
    owner: Arc<Owner>,
    endpoint: SocketAddr,
    audio: CallAudioMedia,
    video: Option<call_video::Ingress>,
}

impl VoiceMedia {
    fn run(
        self,
        options: DirectMediaOptions,
        media: NegotiatedMedia,
        capture: std::sync::mpsc::Receiver<CaptureFrame>,
        video_tx: Option<std::sync::mpsc::Receiver<DirectVideoTx>>,
    ) -> Result<()> {
        let result = run_direct_media_with_video(&self, options, media, capture, video_tx);
        self.owner.shared.audio_open.store(false, Ordering::Release);
        self.audio.close();
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wechat_calls::{
        audio::{AudioEncoder, AudioFormat},
        opus::OpusEncoder,
    };
    use wechat_protocol::{
        calls::{
            audio_packet::{
                ordinary95_single, parse_ordinary95, Live96, MediaContext, TransmitScope,
            },
            relay::{encrypt_checkin, frame_outer, SelectedRelay},
        },
        DeviceProfile, NativeOptions,
    };
    use zeroize::Zeroizing;

    fn message(fields: &[Vec<u8>]) -> Vec<u8> {
        p::message(fields).unwrap()
    }

    #[test]
    fn ios_voice_dial_requires_exact_current_friend_and_separates_cancellation() {
        use wechat_protocol::{wire::decode_contact_record, ContactLookup};
        let account = "owned";
        let peer = "wxid_fixture";
        let record = |id: &str, flags: u64, certified: bool| {
            decode_contact_record(&message(&[
                p::bytes(1, &p::bytes(1, id.as_bytes())),
                p::uint(7, u64::from(u32::MAX)),
                p::uint(8, flags),
                p::uint(24, if certified { 8 } else { 0 }),
            ]))
            .unwrap()
        };
        let result = |record| ContactLookup {
            contacts: vec![record],
            results: vec![0],
        };
        assert!(dial_target(account, peer, peer));
        assert!(!dial_target(account, peer, "wxid_other"));
        assert!(!dial_target(account, account, account));
        assert!(!dial_target(account, "room@chatroom", "room@chatroom"));
        assert!(!dial_target(account, "filehelper", "filehelper"));
        assert!(verified_dial_peer(
            result(record(peer, 1, false)),
            account,
            peer
        ));
        assert!(!verified_dial_peer(
            result(record("wxid_other", 1, false)),
            account,
            peer
        ));
        assert!(!verified_dial_peer(
            result(record(peer, 0, false)),
            account,
            peer
        ));
        assert!(!verified_dial_peer(
            result(record(peer, 1, true)),
            account,
            peer
        ));
        assert!(!verified_dial_peer(
            ContactLookup {
                contacts: vec![record(peer, 1, false), record(peer, 1, false)],
                results: vec![0, 0]
            },
            account,
            peer
        ));

        assert_eq!(
            admit_route(true, 1, CallHostRoute::Invite, &[]).unwrap(),
            Some(false)
        );
        assert_eq!(
            admit_route(true, 2, CallHostRoute::Invite, &[]).unwrap(),
            None
        );
        assert_eq!(
            admit_route(true, 1, CallHostRoute::Cancel, &[]).unwrap(),
            None
        );
        assert_eq!(
            admit_route(true, 2, CallHostRoute::Cancel, &[]).unwrap(),
            Some(true)
        );
        assert_eq!(
            admit_route(true, 3, CallHostRoute::Cancel, &[]).unwrap(),
            None
        );
        assert_eq!(
            admit_route(false, 3, CallHostRoute::Cancel, &[]).unwrap(),
            None
        );
        assert_eq!(
            remote_result(RemoteTermination::Exit(RemoteExitReason::PeerRejected)),
            Phase::PeerDeclined
        );
        assert_eq!(
            remote_result(RemoteTermination::Exit(RemoteExitReason::PeerBusy)),
            Phase::PeerBusy
        );
        assert_eq!(
            remote_result(RemoteTermination::NoResponseCancel),
            Phase::NoAnswer
        );
    }

    #[test]
    fn ios_voice_checks_join_shape_and_exact_relay() {
        let destination = "127.0.0.1:4000".parse().unwrap();
        let wrong_port = "127.0.0.1:4001".parse().unwrap();
        let relays = RelayRules::new(vec![destination]).unwrap();
        assert_eq!(
            relays.select(&[(0, 0, wrong_port), (0, 1, destination)]),
            Some((0, 1, destination))
        );
        assert!(relays.select(&[(0, 0, wrong_port)]).is_none());
        assert!(RelayRules::new(vec![destination, destination]).is_none());
        assert!(RelayRules::new(vec!["[::ffff:127.0.0.1]:4000".parse().unwrap()]).is_none());

        fn transfer(op: CallOperation) -> Vec<u8> {
            message(&[p::bytes(
                2,
                &message(&[
                    p::uint(2, u64::from(op.command_id())),
                    p::bytes(3, b"wechat"),
                    p::bytes(4, op.path().as_bytes()),
                ]),
            )])
        }
        assert!(is_join(CallHostRoute::Transfer, &transfer(CallOperation::Join)).unwrap());
        assert!(!is_join(CallHostRoute::Transfer, &transfer(CallOperation::Reject)).unwrap());
        assert!(!is_join(CallHostRoute::Invite, &transfer(CallOperation::Join)).unwrap());
    }

    #[test]
    fn ios_voice_adapter_delivers_encrypted_pcm_both_ways_on_loopback() {
        encrypted_loopback(false);
    }

    #[test]
    fn ios_call_video_relays_peer_and_camera_keyframes_while_audio_stays_duplex() {
        encrypted_loopback(true);
    }

    fn encrypted_loopback(video_enabled: bool) {
        const KEY: [u8; 32] = [7; 32];
        let room_id = 7;
        let room_key = 9u64;
        let epoch = MediaEpoch {
            account_generation: 1,
            logout_epoch: 0,
            call_generation: 1,
            key_generation: 1,
        };
        let server = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        server
            .set_read_timeout(Some(Duration::from_millis(150)))
            .unwrap();
        let endpoint = server.local_addr().unwrap();
        let options = NativeOptions::default();
        let tcp = crate::native_transport::ApprovedTcp::new([
            (options.long_host.clone(), endpoint),
            (options.short_host.clone(), endpoint),
        ])
        .unwrap();
        let accepted = AccountState {
            schema: 1,
            device: DeviceProfile {
                device_id: vec![b'x'; 16],
                device_type: "Synthetic".into(),
                client_version: -227271398,
            },
            uin: 1,
            own_username: "owned".into(),
            cookie: vec![],
            session_key: vec![1; 16],
            request_key: vec![2; 24],
            response_key: vec![3; 24],
            auto_auth_key: vec![],
            key_info: vec![],
            database_password: vec![],
            auth_snapshot: Default::default(),
            long_host: options.long_host.clone(),
            short_host: options.short_host.clone(),
        };
        let client =
            NativeClient::from_account_with_transport(accepted, options, tcp.protocol()).unwrap();
        let shared = Arc::new(Shared {
            stop: AtomicBool::new(false),
            mutation: AtomicBool::new(false),
            phase: Mutex::new(Phase::Connecting),
            audio: Mutex::new(None),
            video: Mutex::new(None),
            camera: Mutex::new(None),
            media_gate: Mutex::new(None),
            audio_open: Arc::new(AtomicBool::new(true)),
            invitations: Mutex::new(None),
            conference_video: Mutex::new(None),
            invite_queue: Mutex::new(Default::default()),
            roster: Mutex::new(RosterView::default()),
            relay_gate: Mutex::new(RelayGate::default()),
        });
        let owner = Arc::new(Owner {
            account: Arc::new(AtomicBool::new(true)),
            foreground: Arc::new(AtomicBool::new(true)),
            lease: client.account_lease().unwrap(),
            offer_current: Arc::new(AtomicBool::new(true)),
            offer_deadline: Instant::now() + Duration::from_secs(5),
            joined: AtomicBool::new(true),
            shared: shared.clone(),
        });
        let (device, audio, capture) = call_audio::duplex(shared.audio_open.clone());
        let (screen, video, video_tx) = if video_enabled {
            let (port, ingress, tx) = call_video::duplex(7, shared.audio_open.clone(), 0x1000);
            (Some(port), Some(ingress), tx)
        } else {
            (None, None, None)
        };
        let camera = video.as_ref().and_then(|video| video.camera()).cloned();
        *shared.media_gate.lock().unwrap() = Some(audio.clone());
        let mut remote = Live96::new(
            KEY,
            room_key,
            MediaContext {
                room_id,
                own_member: 7,
                peer_member: 3,
                connection_id: 1,
            },
            epoch,
        )
        .unwrap();
        remote
            .authorize_transmit(epoch, TransmitScope::LegacyRelayAudio { key_generation: 1 })
            .unwrap();
        let peer = thread::spawn(move || {
            let mut buff = [0; 8198];
            server
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let (_, src) = server.recv_from(&mut buff).unwrap();
            let checkin: [u8; 16] = crypto::md5(&room_key.to_le_bytes()).try_into().unwrap();
            let send = |kind, body: &[u8]| {
                let info = message(&[p::uint(1, kind), p::uint(2, 3), p::uint(3, 0)]);
                let head = message(&[p::bytes(1, &info), p::uint(2, room_id), p::uint(3, 10)]);
                let rand = vec![5; (8 - (body.len() + 10) % 8) % 8 + 3];
                let cipher = encrypt_checkin(body, &checkin, &rand).unwrap();
                let wire = frame_outer(&message(&[
                    p::bytes(1, &head),
                    p::uint(2, cipher.len() as u64),
                    p::bytes(3, &cipher),
                ]))
                .unwrap();
                server.send_to(&wire, src).unwrap();
            };
            let loopback = u64::from(u32::from_le_bytes([127, 0, 0, 1]));
            send(
                0x1002,
                &message(&[
                    p::uint(1, 0),
                    p::uint(2, loopback),
                    p::uint(3, loopback),
                    p::uint(4, u64::from(src.port())),
                    p::uint(5, u64::from(endpoint.port())),
                    p::uint(6, 1),
                    p::uint(7, 0),
                    p::uint(8, 2),
                    p::uint(9, 1),
                    p::bytes(12, b"127.0.0.1"),
                    p::bytes(13, b"127.0.0.1"),
                    p::uint(14, 0),
                ]),
            );
            assert_eq!(server.recv_from(&mut buff).unwrap().1, src);
            send(
                0x1004,
                &message(&[
                    p::uint(1, 0),
                    p::uint(2, room_id),
                    p::uint(3, 0),
                    p::uint(5, 3),
                    p::uint(6, 1),
                    p::uint(7, 0),
                ]),
            );
            assert_eq!(server.recv_from(&mut buff).unwrap().1, src);
            let mut codec =
                OpusEncoder::new(AudioFormat::new(16000, 1, 20).unwrap(), 20_000).unwrap();
            let tone =
                std::array::from_fn::<_, 320, _>(|i| (7000.0 * ((i as f32) * 0.15).sin()) as i16);
            for n in 0..4 {
                let raw =
                    ordinary95_single(0, n, u32::from(n) * 320, &codec.encode(&tone).unwrap())
                        .unwrap();
                server
                    .send_to(
                        &remote.seal_audio(epoch, u64::from(n) + 1, &raw).unwrap(),
                        src,
                    )
                    .unwrap();
            }
            if video_enabled {
                use wechat_protocol::calls::video_packet::{RsmVideoPacketizer, VideoWireCodec};
                let mut access = vec![
                    0, 0, 0, 1, 0x67, 0x64, 0x00, 0x16, 0xac, 0xd2, 0, 0, 0, 1, 0x68, 0x88, 0x3c,
                    0x80, 0, 0, 0, 1, 0x65, 0x88,
                ];
                access.extend((0..380u16).map(|i| i.wrapping_mul(17) as u8));
                let mut writer = RsmVideoPacketizer::new(7, 1).with_orientation(1);
                for packet in writer
                    .packetize(VideoWireCodec::H264, &access, 1234, 15, 500)
                    .unwrap()
                {
                    let bytes = remote.seal_video(epoch, 10, 1, true, &packet).unwrap();
                    server.send_to(&bytes, src).unwrap();
                }
            }
            let mut uplink = false;
            let mut camera_uplink = !video_enabled;
            let deadline = Instant::now() + Duration::from_secs(2);
            server
                .set_read_timeout(Some(Duration::from_millis(100)))
                .unwrap();
            while !(uplink && camera_uplink) && Instant::now() < deadline {
                if let Ok((n, sender)) = server.recv_from(&mut buff) {
                    assert_eq!(sender, src);
                    if let Ok(Some(open)) = remote.open(epoch, &buff[..n]) {
                        uplink |= parse_ordinary95(open.payload()).is_ok();
                        camera_uplink |= open.packed_kind & 0xF0 == 0x20;
                    }
                }
            }
            uplink && camera_uplink
        });
        let media = NegotiatedMedia {
            relay: SelectedRelay {
                room_id,
                room_key,
                own_member: 3,
                connection_id: 1,
                endpoint,
                media_key: Zeroizing::new(KEY),
                merge_mode: false,
            },
            peer_member: 7,
            frames_per_packet: 1,
            video_enabled,
            video_dec_cap_mask: 0,
        };
        let transport = VoiceMedia {
            owner,
            endpoint,
            audio,
            video,
        };
        let worker = thread::spawn(move || {
            transport.run(
                DirectMediaOptions {
                    epoch,
                    peer_idle_timeout: Duration::from_secs(5),
                },
                media,
                capture,
                video_tx,
            )
        });
        let deadline = Instant::now() + Duration::from_secs(3);
        while shared.phase() != Phase::Ready && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(5));
        }
        let mut played = false;
        if shared.phase() == Phase::Ready {
            if let (Some(camera), Some(port)) = (camera.as_ref(), screen.as_ref()) {
                let mut data = vec![
                    0, 0, 0, 1, 0x67, 0x64, 0x00, 0x16, 0xac, 0xd2, 0, 0, 0, 1, 0x68, 0x88, 0x3c,
                    0x80, 0, 0, 0, 1, 0x65, 0x88,
                ];
                data.extend((0..380u16).map(|i| i.wrapping_mul(17) as u8));
                unsafe {
                    assert_eq!(
                        call_video::xm_call_video_camera_request(&**port, 1, 0, 0),
                        1
                    );
                    camera.complete(camera.next().unwrap(), true);
                    let generation = call_video::xm_call_video_camera_generation(&**port);
                    assert_eq!(
                        call_video::xm_call_video_camera_frame(
                            &**port,
                            generation,
                            data.as_ptr(),
                            data.len()
                        ),
                        1
                    );
                }
            }
            let ptr: *const XMCallAudioPort = &*device;
            let tone = [4000; 320];
            unsafe {
                assert_eq!(call_audio::xm_call_audio_set_muted(ptr, 0), 1);
                let generation = call_audio::xm_call_audio_capture_generation(ptr);
                assert_eq!(
                    call_audio::xm_call_audio_capture(ptr, generation, tone.as_ptr(), tone.len()),
                    1
                );
                let mut pcm = [0; 320];
                while !played && Instant::now() < deadline {
                    played = call_audio::xm_call_audio_render(ptr, pcm.as_mut_ptr(), pcm.len())
                        == 1
                        && pcm.iter().any(|v| v.unsigned_abs() > 500);
                    if !played {
                        thread::sleep(Duration::from_millis(5));
                    }
                }
            }
        }
        let transmitted = peer.join().unwrap();
        let picture = screen.as_ref().is_none_or(|port| {
            while Instant::now() < deadline {
                let frame = unsafe { call_video::xm_call_video_pop(&**port) };
                let found = frame.len > 100
                    && frame.flags == 7
                    && frame.codec == 9
                    && frame.orientation == 1;
                unsafe {
                    call_video::xm_call_video_frame_free(frame);
                }
                if found {
                    return true;
                }
                thread::sleep(Duration::from_millis(6));
            }
            false
        });
        shared.stop.store(true, Ordering::Release);
        shared.silence();
        worker.join().unwrap().unwrap();
        assert!(
            played && transmitted && picture,
            "expected decoded PCM, authenticated uplink, and video when negotiated"
        );
    }
}

impl DirectMediaHost for VoiceMedia {
    type Frame = CaptureFrame;

    fn current(&self) -> bool {
        self.owner.progressing() && self.owner.shared.audio_open.load(Ordering::Acquire)
    }
    fn generation(&self) -> u32 {
        self.audio.generation()
    }
    fn frame_current(&self, frame: &Self::Frame) -> bool {
        self.current() && self.audio.frame_current(frame)
    }
    fn connected(&self) -> Result<()> {
        ensure!(self.current(), "Voice call retired during setup");
        self.owner.shared.publish(Phase::Ready);
        Ok(())
    }
    fn receive_pcm(&self, _samples: &[i16]) -> Result<()> {
        Ok(())
    }
    fn receive_pcm_at(&self, offset: u64, samples: &[i16]) -> Result<()> {
        if self.current() {
            self.audio.receive(offset, samples);
        }
        Ok(())
    }
    fn record(&self, _metric: MediaMetric, _count: u64) {}
    fn video_generation(&self) -> u32 {
        self.video
            .as_ref()
            .and_then(|video| video.camera())
            .map_or(0, |camera| camera.generation())
    }
    fn on_peer_keyframe_requested(&self) {
        if let Some(video) = self.video.as_ref().filter(|_| self.current()) {
            video.remote_keyframe();
        }
    }
    fn submit_video(
        &self,
        socket: &UdpSocket,
        endpoint: SocketAddr,
        packet: &[u8],
        generation: u32,
    ) -> Result<bool> {
        let Some(camera) = self.video.as_ref().and_then(|video| video.camera()) else {
            return Ok(false);
        };
        Ok(camera
            .handoff(generation, || self.submit(socket, endpoint, packet, &[]))?
            .unwrap_or(false))
    }
    fn receive_video(&self, frame: ReassembledVideoFrame) -> Result<()> {
        if let Some(video) = self.video.as_ref().filter(|_| self.current()) {
            video.push(frame);
        }
        Ok(())
    }
    fn take_local_keyframe_request(&self) -> Option<u16> {
        self.video
            .as_ref()
            .filter(|_| self.current())?
            .keyframe_request()
    }
    fn submit(
        &self,
        socket: &UdpSocket,
        endpoint: SocketAddr,
        packet: &[u8],
        frames: &[&Self::Frame],
    ) -> Result<bool> {
        ensure!(endpoint == self.endpoint, "Unexpected relay destination");
        self.audio
            .submit(
                frames,
                || self.current(),
                || {
                    ensure!(
                        socket.send_to(packet, endpoint)? == packet.len(),
                        "Incomplete relay send"
                    );
                    Ok(())
                },
            )
            .map(|result| result.is_some())
    }
}
