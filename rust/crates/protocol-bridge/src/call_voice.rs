//! One foreground, explicitly confirmed direct voice call. The upstream
//! caller/callee engines own signaling and the media worker owns relay and Opus.
//! Authenticated Strategy candidates are either pre-pinned by a trusted
//! profile or explicitly confirmed on the phone for this single call.

use crate::guarded_client::NativeClientGuardedExt;
use crate::{
    call_audio::{self, CallAudioMedia, CaptureFrame, XMCallAudioPort},
    call_notifications::{ConferenceOffer, DeclineOffer, IncomingOffer},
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
        atomic::{AtomicBool, AtomicU32, AtomicU8, Ordering},
        Arc, Mutex, OnceLock,
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant, SystemTime},
};
use wechat_calls::{
    native_media::{
        preconnect_relay, run_direct_media_with_preconnected_relay, DirectMediaHost,
        DirectMediaOptions, DirectVideoTx, MediaMetric, PreconnectedRelay,
    },
    session::{
        independent_video_parameters, independent_voice_parameters, CallLiveSyncInterrupted,
        CallRpcNotSubmitted, IncomingPhase, LocalStopReason, NativeIncomingSession,
        NativePersonalSession, NegotiatedMedia, PersonalPhase, PersonalTransport,
        RemoteExitReason, RemoteTermination, SyncProgress, TaskIds, UnsupportedCallMedia,
    },
};
use wechat_protocol::{
    calls::{
        app_frame::{lz4_decode, TaskFrame},
        app_session::{AppAuthority, AppSession},
        audio_packet::MediaEpoch,
        host_policy::{is_reject_request, is_teardown_request, CallHostRoute},
        personal::CallMediaMode,
        relay::{RelayEpoch, RelayTarget},
        signaling::{CallOperation, CommonRequest},
        video_packet::ReassembledVideoFrame,
        voice_offer::{VideoOfferOptions, VoiceOffer},
    },
    crypto, protobuf as p, AccountLease, AccountState, NativeClient,
};

mod conference;
pub(crate) mod conference_video;
mod legacy;

type RelayCandidate = (usize, usize, SocketAddr);

#[derive(Clone, Default)]
pub(crate) struct RelayRules {
    pins: Arc<BTreeSet<SocketAddr>>,
    phone_direct: bool,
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
        Some(Self {
            pins: Arc::new(rules),
            phone_direct: false,
        })
    }

    pub(crate) fn phone_direct() -> Self {
        Self {
            phone_direct: true,
            ..Self::default()
        }
    }

    pub(crate) fn uses_restored_phone_session(&self) -> bool {
        self.phone_direct
    }

    pub(crate) fn empty(&self) -> bool {
        self.pins.is_empty() && !self.phone_direct
    }
    fn eligible(&self, endpoint: SocketAddr) -> bool {
        if !self.phone_direct {
            return self.pins.contains(&endpoint);
        }
        endpoint.port() != 0
            && !matches!(endpoint, SocketAddr::V6(v6) if v6.scope_id() != 0 || v6.flowinfo() != 0)
            && wechat_ext_compat::media_ext::validate_pinned_link_thumbnail(
                "https://relay.example/",
                SocketAddr::new(endpoint.ip(), 443),
            )
            .is_ok()
    }

    fn select(&self, candidates: &[RelayCandidate]) -> Option<RelayCandidate> {
        self.select_with_route(candidates, |endpoint| {
            // UDP connect here only checks for a local route. No packet is sent,
            // and only candidates admitted by the existing relay rules are tried.
            let local = if endpoint.is_ipv4() {
                SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0))
            } else {
                SocketAddr::from((std::net::Ipv6Addr::UNSPECIFIED, 0))
            };
            UdpSocket::bind(local)
                .and_then(|socket| socket.connect(endpoint))
                .is_ok()
        })
    }

    fn select_with_route(
        &self,
        candidates: &[RelayCandidate],
        reachable: impl Fn(SocketAddr) -> bool,
    ) -> Option<RelayCandidate> {
        let mut admissible = candidates
            .iter()
            .copied()
            .filter(|(_, _, endpoint)| self.eligible(*endpoint));
        let first = admissible.next()?;
        if reachable(first.2) {
            return Some(first);
        }
        admissible
            .find(|(_, _, endpoint)| reachable(*endpoint))
            .or(Some(first))
    }
}

// Each voice worker owns one choice from its admitted room's strategy.
#[derive(Default)]
struct RelaySelection(AtomicBool);

impl RelaySelection {
    fn take(&self, rules: &RelayRules, candidates: &[RelayCandidate]) -> Result<RelayCandidate> {
        let selected = rules.select(candidates).context("No eligible call relay")?;
        ensure!(
            !self.0.swap(true, Ordering::AcqRel),
            "Call relay already selected"
        );
        Ok(selected)
    }
}

#[cfg(test)]
#[test]
fn ios_phone_relay_selects_one_eligible_route_without_confirmation() {
    let relay: SocketAddr = "8.8.8.8:4000".parse().unwrap();
    let alternate: SocketAddr = "1.1.1.1:4000".parse().unwrap();
    let rules = RelayRules::phone_direct();
    for refused in [
        "10.0.0.1:4000",
        "127.0.0.1:4000",
        "100.64.1.2:4000",
        "192.0.2.1:4000",
        "[::ffff:8.8.8.8]:4000",
        "[fe80::1]:4000",
        "8.8.8.8:0",
    ] {
        assert!(rules.select(&[(0, 0, refused.parse().unwrap())]).is_none());
    }
    let chosen = rules
        .select_with_route(
            &[
                (0, 0, "10.0.0.1:4000".parse().unwrap()),
                (1, 2, relay),
                (1, 3, alternate),
            ],
            |_| true,
        )
        .unwrap();
    assert_eq!(chosen, (1, 2, relay));
    let candidates = [
        (0, 0, "10.0.0.1:4000".parse().unwrap()),
        chosen,
        (1, 3, alternate),
    ];
    assert_eq!(
        rules.select_with_route(&candidates, |endpoint| {
            assert!(!endpoint.ip().is_loopback() && endpoint != candidates[0].2);
            endpoint == alternate
        }),
        Some((1, 3, alternate))
    );
    assert_eq!(
        rules.select_with_route(&candidates, |_| false),
        Some(chosen)
    );
    let pinned = RelayRules::new(vec![alternate]).unwrap();
    assert_eq!(
        pinned.select(&[chosen, (1, 3, alternate)]),
        Some((1, 3, alternate))
    );
    let selection = RelaySelection::default();
    assert!(selection.take(&rules, &[]).is_err());
    assert_eq!(selection.take(&rules, &[chosen]).unwrap(), chosen);
    assert!(selection.take(&rules, &[chosen]).is_err());
    assert!(selection.take(&rules, &[(1, 3, alternate)]).is_err());
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Phase {
    Connecting,
    Ringing,
    Ready,
    Ending,
    Ended,
    PeerHungUp,
    PeerCancelled,
    AnsweredElsewhere,
    DeclinedElsewhere,
    HandledElsewhere,
    NotSubmitted,
    PeerBusy,
    PeerDeclined,
    Declined,
    NoAnswer,
    RelayUnavailable,
    Unconfirmed,
}

impl Phase {
    pub(crate) fn terminal(self) -> bool {
        matches!(
            self,
            Self::Ended
                | Self::PeerHungUp
                | Self::PeerCancelled
                | Self::AnsweredElsewhere
                | Self::DeclinedElsewhere
                | Self::HandledElsewhere
                | Self::NotSubmitted
                | Self::RelayUnavailable
                | Self::Unconfirmed
                | Self::PeerBusy
                | Self::PeerDeclined
                | Self::Declined
                | Self::NoAnswer
        )
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum PeerProgress {
    Invited,
    Acknowledged,
    Joined,
}

impl PeerProgress {
    fn from_status(status: Option<u32>) -> Option<Self> {
        match status {
            Some(2) => Some(Self::Invited),
            Some(3) => Some(Self::Acknowledged),
            Some(1) => Some(Self::Joined),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum TerminalAction {
    Cancel,
    Exit,
    Reject,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum TerminalEvidence {
    NotSubmitted,
    Unconfirmed,
    Confirmed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub(crate) struct TerminalReceipt {
    action: TerminalAction,
    evidence: TerminalEvidence,
}

#[derive(Default)]
struct TerminalProgress(Option<TerminalReceipt>);

impl TerminalProgress {
    fn handoff(&mut self, action: TerminalAction) {
        if self.0.is_none() {
            self.0 = Some(TerminalReceipt {
                action,
                evidence: TerminalEvidence::Unconfirmed,
            });
        }
    }

    fn finish(&mut self, intended: Option<TerminalAction>, verified: bool) {
        match &mut self.0 {
            Some(receipt)
                if verified
                    && receipt.evidence == TerminalEvidence::Unconfirmed
                    && intended.is_none_or(|action| action == receipt.action) =>
            {
                // A host reply alone is insufficient: the owner only calls this
                // after the protocol engine has verified the terminal response.
                receipt.evidence = TerminalEvidence::Confirmed;
            }
            None if !verified => {
                self.0 = intended.map(|action| TerminalReceipt {
                    action,
                    evidence: TerminalEvidence::NotSubmitted,
                });
            }
            _ => {}
        }
    }
}

#[derive(Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct RosterView {
    group_members: Option<Vec<RosterMember>>,
    peer_microphone_muted: Option<bool>,
    peer_camera_enabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    peer_progress: Option<PeerProgress>,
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

#[derive(Clone, Copy, PartialEq, Eq)]
enum DirectAv {
    Video(call_video::CameraIntent),
    Voice { revision: u32, mic: bool },
}

impl DirectAv {
    fn wire(self) -> (bool, bool) {
        match self {
            Self::Video(intent) => (intent.mic, intent.wire_enabled),
            Self::Voice { mic, .. } => (mic, false),
        }
    }
}

struct Shared {
    stop: AtomicBool,
    mutation: AtomicBool,
    phase: Mutex<Phase>,
    diagnostic: Mutex<Option<String>>,
    audio: Mutex<Option<Box<XMCallAudioPort>>>,
    video: Mutex<Option<Box<XMCallVideoPort>>>,
    camera: Mutex<Option<Arc<call_video::Camera>>>,
    media_gate: Mutex<Option<CallAudioMedia>>,
    voice_av_spent: AtomicU32,
    audio_open: Arc<AtomicBool>,
    invitations: Mutex<Option<conference::InvitationSummary>>,
    conference_video: Mutex<Option<Arc<conference_video::XMConferenceVideo>>>,
    invite_queue: Mutex<conference::InviteQueue>,
    roster: Mutex<RosterView>,
    terminal_progress: Mutex<TerminalProgress>,
    peer_outcome: Mutex<Option<Phase>>,
    relay_selection: RelaySelection,
}

impl Shared {
    fn authorize_relay(
        &self,
        rules: &RelayRules,
        candidates: &[RelayCandidate],
    ) -> Result<RelayCandidate> {
        ensure!(self.audio_open.load(Ordering::Acquire) && !self.stop.load(Ordering::Acquire));
        self.relay_selection.take(rules, candidates)
    }

    fn publish_roster(&self, view: RosterView) {
        if let Ok(mut roster) = self.roster.lock() {
            if self.audio_open.load(Ordering::Acquire) {
                *roster = view;
            }
        }
    }

    fn observe_peer_termination(&self, cause: RemoteTermination) {
        let outcome = remote_result(cause);
        if matches!(
            outcome,
            Phase::PeerBusy
                | Phase::PeerDeclined
                | Phase::NoAnswer
                | Phase::PeerHungUp
                | Phase::PeerCancelled
                | Phase::AnsweredElsewhere
                | Phase::DeclinedElsewhere
                | Phase::HandledElsewhere
        ) {
            if let Ok(mut record) = self.peer_outcome.lock() {
                if record.is_none() {
                    *record = Some(outcome);
                }
            }
        }
    }

    fn terminal_handoff(&self, action: TerminalAction) {
        if let Ok(mut progress) = self.terminal_progress.lock() {
            progress.handoff(action);
        }
    }

    fn finish_terminal(&self, action: Option<TerminalAction>, verified: bool) {
        if let Ok(mut progress) = self.terminal_progress.lock() {
            progress.finish(action, verified);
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

    fn pending_voice_av(&self) -> Option<DirectAv> {
        if !self.audio_open.load(Ordering::Acquire) {
            return None;
        }
        let gate = self.media_gate.lock().ok()?;
        let (revision, mic) = gate.as_ref()?.active_capture_binding()?;
        (revision != self.voice_av_spent.load(Ordering::Acquire))
            .then_some(DirectAv::Voice { revision, mic })
    }

    fn pending_av(&self, video: bool) -> Option<DirectAv> {
        if video {
            self.pending_camera()
                .map(|(_, intent)| DirectAv::Video(intent))
        } else {
            self.pending_voice_av()
        }
    }
}

pub(super) const RING_WAIT: u8 = 0;
pub(super) const RING_ANSWER: u8 = 1;
pub(super) const RING_REJECT: u8 = 2;
pub(super) const RING_TIMEOUT: u8 = 3;
// Bound the handoff of the winning action, not the answerable window.
const RING_HANDOFF_GRACE: Duration = Duration::from_secs(5);

fn claim_ring_intent(decision: &AtomicU8, action: u8, now: Instant, deadline: Instant) -> bool {
    now < deadline
        && decision
            .compare_exchange(RING_WAIT, action, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
}

fn resolve_ringing(
    decision: &AtomicU8,
    now: Instant,
    deadline: Instant,
    current: bool,
) -> Option<u8> {
    if !current || now >= deadline + RING_HANDOFF_GRACE {
        return None;
    }
    if now < deadline {
        return match decision.load(Ordering::Acquire) {
            action @ (RING_ANSWER | RING_REJECT) => Some(action),
            _ => None,
        };
    }
    match decision.compare_exchange(RING_WAIT, RING_TIMEOUT, Ordering::AcqRel, Ordering::Acquire) {
        Ok(_) => Some(RING_TIMEOUT),
        Err(action @ (RING_ANSWER | RING_REJECT)) => Some(action),
        Err(_) => None,
    }
}

fn permits_ring_handoff(
    decision: &AtomicU8,
    action: u8,
    now: Instant,
    deadline: Instant,
    current: bool,
) -> bool {
    current
        && now < deadline + RING_HANDOFF_GRACE
        && (action != RING_TIMEOUT || now >= deadline)
        && decision.load(Ordering::Acquire) == action
}
const APP_AUTH_TTL: Duration = Duration::from_secs(15 * 60);
const RELAY_HANDSHAKE_BUDGET: Duration = Duration::from_secs(4);
const RELAY_REUSE_AGE: Duration = Duration::from_secs(20);
const INCOMING_RELAY_HANDOFF: Duration = Duration::from_millis(250);
const OUTGOING_RELAY_HANDOFF: Duration = Duration::from_millis(600);

fn call_auth_fresh(monotonic: Instant, wall: SystemTime) -> bool {
    monotonic.elapsed() < APP_AUTH_TTL && wall.elapsed().is_ok_and(|age| age < APP_AUTH_TTL)
}

fn invalidates_call_auth(error: &anyhow::Error) -> bool {
    !error.is::<CallRpcNotSubmitted>()
        && !error.is::<CallLiveSyncInterrupted>()
        && !error.is::<UnsupportedCallMedia>()
}

struct CachedCallAuth {
    session: AppSession,
    lease: AccountLease,
    monotonic: Instant,
    wall: SystemTime,
}

#[derive(Clone, Default)]
pub(crate) struct IncomingAuth(Arc<Mutex<Option<CachedCallAuth>>>);

impl IncomingAuth {
    fn get(&self, authority: AppAuthority) -> Option<AppSession> {
        let mut slot = self.0.lock().ok()?;
        if let Some(cached) = &*slot {
            if cached.lease.current()
                && call_auth_fresh(cached.monotonic, cached.wall)
                && cached.session.validate_authority(authority).is_ok()
            {
                return Some(cached.session.clone());
            }
            *slot = None;
        }
        None
    }

    fn put(&self, app: AppSession, lease: AccountLease) {
        if let Ok(mut slot) = self.0.lock() {
            if lease.current() {
                *slot = Some(CachedCallAuth {
                    session: app,
                    lease,
                    monotonic: Instant::now(),
                    wall: SystemTime::now(),
                });
            }
        }
    }

    fn invalidate_on(&self, error: &anyhow::Error) {
        if invalidates_call_auth(error) {
            self.clear();
        }
    }

    pub(crate) fn clear(&self) {
        if let Ok(mut slot) = self.0.lock() {
            *slot = None;
        }
    }
}

pub(crate) struct VoiceCall {
    pub(crate) id: String,
    pub(crate) generation: u64,
    pub(crate) video: bool,
    group: Option<String>,
    ringing: Option<Arc<AtomicU8>>,
    offer_deadline: Instant,
    shared: Arc<Shared>,
    worker: JoinHandle<()>,
}

impl VoiceCall {
    pub(crate) fn answer_prepared(&self) -> Phase {
        if !self.worker.is_finished()
            && self.ringing.as_ref().is_some_and(|decision| {
                claim_ring_intent(decision, RING_ANSWER, Instant::now(), self.offer_deadline)
            })
        {
            Phase::Connecting
        } else {
            self.phase()
        }
    }

    pub(crate) fn decline_prepared(
        &self,
        deadline: Instant,
    ) -> crate::call_signaling::DeclineOutcome {
        use crate::call_signaling::DeclineOutcome;
        if !self.worker.is_finished()
            && self.ringing.as_ref().is_some_and(|decision| {
                claim_ring_intent(decision, RING_REJECT, Instant::now(), self.offer_deadline)
            })
        {
            while !self.worker.is_finished() && Instant::now() < deadline {
                thread::sleep(Duration::from_millis(15));
            }
        }
        match self.phase() {
            Phase::Declined => DeclineOutcome::Declined,
            Phase::Ended
            | Phase::PeerHungUp
            | Phase::PeerCancelled
            | Phase::AnsweredElsewhere
            | Phase::DeclinedElsewhere
            | Phase::HandledElsewhere => DeclineOutcome::Ended,
            _ if self.worker.is_finished()
                && self.terminal_receipt().is_none_or(|receipt| {
                    receipt.action != TerminalAction::Reject
                        || receipt.evidence == TerminalEvidence::NotSubmitted
                }) =>
            {
                DeclineOutcome::NotSubmitted
            }
            _ => DeclineOutcome::Unconfirmed,
        }
    }

    pub(crate) fn peer_outcome(&self) -> Option<Phase> {
        *self.shared.peer_outcome.lock().ok()?
    }

    pub(crate) fn terminal_receipt(&self) -> Option<TerminalReceipt> {
        self.shared.terminal_progress.lock().ok()?.0
    }

    pub(crate) fn diagnostic(&self) -> Option<String> {
        self.shared.diagnostic.lock().ok()?.clone()
    }

    // The same call-only lease protects PiP video and opt-in audio backgrounding.
    pub(crate) fn can_enter_background_media(&self) -> bool {
        self.phase() == Phase::Ready
            && !self.shared.stop.load(Ordering::Acquire)
            && self
                .shared
                .invite_queue
                .lock()
                .is_ok_and(|queue| queue.idle_for_handoff())
    }

    pub(crate) fn roster(&self) -> Option<RosterView> {
        if !matches!(
            self.phase(),
            Phase::Connecting | Phase::Ringing | Phase::Ready
        ) || !self.shared.audio_open.load(Ordering::Acquire)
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
    pub(crate) fn prepared_offer_ended(&self) -> bool {
        self.ringing.is_some()
            && matches!(
                self.shared.phase(),
                Phase::Ended
                    | Phase::PeerHungUp
                    | Phase::PeerCancelled
                    | Phase::AnsweredElsewhere
                    | Phase::DeclinedElsewhere
                    | Phase::HandledElsewhere
            )
    }

    pub(crate) fn ringing_busy(&self) -> bool {
        !self.worker.is_finished()
            || (Instant::now() < self.offer_deadline && self.phase() == Phase::Unconfirmed)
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

const DIRECT_RING_WINDOW: Duration = Duration::from_secs(60);
const DIRECT_CALL_WINDOW: Duration = Duration::from_secs(24 * 60 * 60);
// Bound setup by the same peer-silence budget as the shared media loop.
const DIRECT_PEER_IDLE: Duration = Duration::from_secs(60);
const DIRECT_MEDIA_SETUP: Duration = DIRECT_PEER_IDLE;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum DirectDeadline {
    Ringing,
    SettingUp,
    Connected,
}

/// One clock per owner, shared by signaling and relay workers even if the
/// phone has to renew its credential lease during preflight.
#[derive(Default)]
struct DirectClocks {
    ringing_until: OnceLock<Instant>,
    setup_until: OnceLock<Instant>,
    call_until: OnceLock<Instant>,
    media_ready: AtomicBool,
}

impl DirectClocks {
    fn start_ringing(&self, received_at: Instant) {
        let _ = self.ringing_until.set(received_at + DIRECT_RING_WINDOW);
    }

    fn start_setup(&self, admitted_at: Instant, outgoing: bool) {
        let _ = self.setup_until.set(admitted_at + DIRECT_MEDIA_SETUP);
        // Callee matches the server-confirmed Join transition; caller matches
        // the upstream handoff to the admitted media worker instead.
        if !outgoing {
            self.start_call(admitted_at);
        }
    }

    fn start_call(&self, at: Instant) {
        let _ = self.call_until.set(at + DIRECT_CALL_WINDOW);
    }

    fn invitation_until(&self, admission_limit: Instant) -> Instant {
        self.ringing_until.get().copied().unwrap_or(admission_limit)
    }

    fn expired(&self, joined: bool, at: Instant) -> Option<DirectDeadline> {
        if !joined {
            return self
                .ringing_until
                .get()
                .is_some_and(|end| at >= *end)
                .then_some(DirectDeadline::Ringing);
        }
        if self.call_until.get().is_some_and(|end| at >= *end) {
            return Some(DirectDeadline::Connected);
        }
        if !self.media_ready.load(Ordering::Acquire)
            && self.setup_until.get().is_some_and(|end| at >= *end)
        {
            return Some(DirectDeadline::SettingUp);
        }
        None
    }
}

struct Owner {
    account: Arc<AtomicBool>,
    foreground: Arc<AtomicBool>,
    lease: AccountLease,
    offer_current: Arc<AtomicBool>,
    offer_deadline: Instant,
    clocks: Arc<DirectClocks>,
    joined: AtomicBool,
    shared: Arc<Shared>,
}

impl Owner {
    fn current(&self) -> bool {
        self.account.load(Ordering::Acquire)
            && self.foreground.load(Ordering::Acquire)
            && self.lease.current()
    }
    fn invitation_until(&self) -> Instant {
        self.clocks.invitation_until(self.offer_deadline)
    }

    fn call_timeout(&self, now: Instant) -> Option<DirectDeadline> {
        if !self.current() || self.shared.stop.load(Ordering::Acquire) {
            return None;
        }
        self.clocks
            .expired(self.joined.load(Ordering::Acquire), now)
    }

    fn progressing(&self) -> bool {
        let joined = self.joined.load(Ordering::Acquire);
        let now = Instant::now();
        self.current()
            && !self.shared.stop.load(Ordering::Acquire)
            && self.clocks.expired(joined, now).is_none()
            && (joined
                || (self.offer_current.load(Ordering::Acquire) && now < self.invitation_until()))
    }

    fn owns_ringing_offer(&self) -> bool {
        self.current()
            && !self.shared.stop.load(Ordering::Acquire)
            && !self.joined.load(Ordering::Acquire)
            && self.offer_current.load(Ordering::Acquire)
    }

    fn permits_ring_action(&self, decision: &AtomicU8, action: u8, now: Instant) -> bool {
        permits_ring_handoff(
            decision,
            action,
            now,
            self.offer_deadline,
            self.owns_ringing_offer(),
        )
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
    cache: IncomingAuth,
    prepare: bool,
) -> Result<VoiceCall> {
    ensure!(
        matches!(offer.offer.room_type(), Some(1 | 2))
            && offer.offer.caller_username() == Some(caller.as_str())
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
        Start::Incoming {
            offer,
            caller,
            cache,
            decision: prepare.then(|| Arc::new(AtomicU8::new(RING_WAIT))),
        },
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
    cache: IncomingAuth,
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
        Start::Outgoing { peer, video, cache },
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
    Incoming {
        offer: DeclineOffer,
        caller: String,
        cache: IncomingAuth,
        decision: Option<Arc<AtomicU8>>,
    },
    Outgoing {
        peer: String,
        video: bool,
        cache: IncomingAuth,
    },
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
    let ringing = match &intent {
        Start::Incoming {
            decision: Some(decision),
            offer,
            ..
        } => {
            if matches!(offer.offer, IncomingOffer::ILink(_)) {
                // Warming a ringing call must not renew credentials in the background.
                require_phone_call_policy(&state, CallHostRoute::AppAuth)?;
            }
            Some(decision.clone())
        }
        _ => None,
    };
    let video = match &intent {
        Start::Incoming { offer, .. } => offer.offer.room_type() == Some(1),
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
        diagnostic: Mutex::new(None),
        audio: Mutex::new(None),
        video: Mutex::new(None),
        camera: Mutex::new(None),
        media_gate: Mutex::new(None),
        voice_av_spent: AtomicU32::new(0),
        audio_open: Arc::new(AtomicBool::new(true)),
        invitations: Mutex::new(None),
        conference_video: Mutex::new(None),
        invite_queue: Mutex::new(queue),
        roster: Mutex::new(RosterView::default()),
        terminal_progress: Mutex::new(TerminalProgress::default()),
        peer_outcome: Mutex::new(None),
        relay_selection: RelaySelection::default(),
    });
    let owner = Arc::new(Owner {
        account: account_open,
        foreground,
        lease,
        offer_current,
        offer_deadline,
        clocks: Arc::new(DirectClocks::default()),
        joined: AtomicBool::new(false),
        shared: shared.clone(),
    });
    ensure!(owner.progressing());
    let worker = thread::Builder::new()
        .name("xiaomei-voice-call".into())
        .spawn(move || {
            let result = voice_worker(owner.clone(), client, state, intent, generation, rules);
            let phase = result.unwrap_or_else(|error| {
                if let Ok(mut diagnostic) = owner.shared.diagnostic.lock() {
                    *diagnostic = Some(dial_diagnostic(&error));
                }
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
        ringing,
        offer_deadline,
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
    ring_decision: Option<Arc<AtomicU8>>,
    video: bool,
    av: Cell<Option<DirectAv>>,
}

const SIGNALING_CLOSED: u8 = u8::MAX;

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

fn is_ring_timeout_exit(route: CallHostRoute, request: &[u8]) -> Result<bool> {
    if route != CallHostRoute::Transfer || !is_teardown_request(route, request)? {
        return Ok(false);
    }
    let common = CommonRequest::decode(request)?;
    let delegate = p::decode(common.body.as_deref().context("Missing call delegate")?)?;
    let frame = TaskFrame::decode(p::data(&delegate, 5)?, CallOperation::Exit.command_id())?;
    let clear = zeroize::Zeroizing::new(lz4_decode(&frame.payload, 64 * 1024)?);
    let cloud = p::decode(&clear)?;
    let exit = p::decode(p::data(&cloud, 2)?)?;
    Ok(p::scalar(&exit, 6)? == 4 && p::scalar(&exit, 8)? == 1)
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
        (false, 2, CallHostRoute::Transfer)
            if is_join(route, request)? || is_reject_request(route, request)? =>
        {
            Some(false)
        }
        (true, 2, CallHostRoute::LiveSync) | (false, 2 | 3, CallHostRoute::LiveSync) => Some(false),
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
            self.av
                .get()
                .filter(|intent| self.owner.shared.pending_av(self.video) == Some(*intent))
        } else {
            None
        };
        let ring = self.ring_decision.as_ref().filter(|_| {
            !self.outgoing && step == 2 && route == CallHostRoute::Transfer && switch.is_none()
        });
        let ring_action = match ring.map(|decision| decision.load(Ordering::Acquire)) {
            Some(RING_ANSWER) if is_join(route, request)? => Some(RING_ANSWER),
            Some(RING_REJECT) if is_reject_request(route, request)? => Some(RING_REJECT),
            Some(RING_TIMEOUT) if is_ring_timeout_exit(route, request)? => Some(RING_TIMEOUT),
            _ => None,
        };
        let teardown = if ring_action == Some(RING_TIMEOUT) {
            true
        } else if switch.is_some() {
            false
        } else {
            admit_route(self.outgoing, step, route, request)?
                .ok_or_else(|| anyhow::anyhow!("Unexpected iOS call action"))?
        };
        let ring_permit = ring.cloned().zip(ring_action);
        let permit = self.owner.clone();
        let still_permitted = move || match &ring_permit {
            Some((decision, action)) => {
                permit.permits_ring_action(decision, *action, Instant::now())
            }
            None if teardown => permit.current(),
            None => permit.progressing(),
        };
        if !still_permitted() {
            return Err(CallRpcNotSubmitted.into());
        }
        if route != CallHostRoute::LiveSync && switch.is_none() {
            self.step
                .set(if teardown { SIGNALING_CLOSED } else { step + 1 });
        }
        let terminal = match route {
            CallHostRoute::Cancel if teardown => Some(TerminalAction::Cancel),
            CallHostRoute::Transfer if teardown => Some(TerminalAction::Exit),
            CallHostRoute::Transfer
                if !self.outgoing && step == 2 && is_reject_request(route, request)? =>
            {
                Some(TerminalAction::Reject)
            }
            _ => None,
        };
        let permit = self.owner.clone();
        let video = self.video;
        let ring_sync = !self.outgoing && step == 2 && route == CallHostRoute::LiveSync;
        let ring_decision = ring_sync.then(|| self.ring_decision.clone()).flatten();
        let before_decision = ring_decision.clone();
        let before = move || {
            if !still_permitted() {
                return Err(CallRpcNotSubmitted.into());
            }
            if before_decision
                .as_ref()
                .is_some_and(|decision| decision.load(Ordering::Acquire) != RING_WAIT)
            {
                return Err(CallRpcNotSubmitted.into());
            }
            if let Some(intent) = switch {
                if permit.shared.pending_av(video) != Some(intent) {
                    return Err(CallRpcNotSubmitted.into());
                }
            }
            if let Some(action) = terminal {
                permit.shared.terminal_handoff(action);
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
            let cancellation = async move {
                while owner.progressing()
                    && owner.shared.audio_open.load(Ordering::Acquire)
                    && if ring_sync {
                        ring_decision
                            .as_ref()
                            .is_some_and(|decision| decision.load(Ordering::Acquire) == RING_WAIT)
                    } else {
                        owner.shared.pending_av(video).is_none()
                    }
                {
                    tokio::time::sleep(Duration::from_millis(if ring_sync { 25 } else { 80 }))
                        .await;
                }
                if ring_sync {
                    // The shared poll selects interruption first. Yield once so a
                    // remote Cancel reply already ready at the deadline is applied.
                    yield_to_ready_ring_reply().await;
                }
            };
            if ring_sync {
                // Do not expire an otherwise live offer just because the server
                // is holding a read. The cancellation above owns the exact
                // offer deadline and still interrupts on an answer or reject.
                self.runtime
                    .block_on(self.client.call_live_sync_with_wait_timeout(
                        request.to_vec(),
                        Duration::from_secs(60),
                        before,
                        cancellation,
                    ))?
            } else {
                self.runtime.block_on(self.client.call_live_sync_guarded(
                    request.to_vec(),
                    before,
                    cancellation,
                ))?
            }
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

async fn yield_to_ready_ring_reply() {
    tokio::task::yield_now().await;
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
        let (status, peer_microphone_muted, peer_camera_enabled) = match self {
            Self::Incoming(call) => (
                call.peer_member_status(),
                call.peer_microphone_muted(),
                call.peer_camera_enabled(),
            ),
            Self::Outgoing(call) => (
                call.peer_member_status(),
                call.peer_microphone_muted(),
                call.peer_camera_enabled(),
            ),
        };
        RosterView {
            peer_microphone_muted,
            peer_camera_enabled,
            peer_progress: PeerProgress::from_status(status),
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
                let (connection, udp, endpoint) =
                    shared.authorize_relay(rules, &$call.relay_candidates()?)?;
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
        no_answer: bool,
        talk_success: bool,
    ) -> Result<()> {
        // Match the source actor: server exit uses verified media_ready && !failure.
        match self {
            Self::Incoming(call) => match call.phase() {
                IncomingPhase::Joined => call.exit(host, state, auth, tasks, talk_success),
                IncomingPhase::TerminalPending => {
                    call.finish_remote(host, state, auth, tasks, talk_success)
                }
                _ => anyhow::bail!("No confirmed incoming teardown"),
            },
            Self::Outgoing(call) => match call.phase() {
                PersonalPhase::Ringing if no_answer => call.cancel_with_reason(
                    host,
                    state,
                    auth,
                    tasks,
                    wechat_calls::session::CancelReason::NoResponse,
                ),
                PersonalPhase::Ringing => call.cancel(host, state, auth, tasks),
                PersonalPhase::Joined => call.exit(host, state, auth, tasks, talk_success),
                PersonalPhase::TerminalPending => {
                    call.finish_remote(host, state, auth, tasks, talk_success)
                }
                _ => anyhow::bail!("No confirmed outgoing teardown"),
            },
        }
    }

    fn switch_direct_av(
        &mut self,
        host: &Signaling<'_>,
        state: &mut AccountState,
        auth: AppAuthority,
        intent: DirectAv,
        when: u64,
        tasks: TaskIds,
    ) -> Result<()> {
        host.av.set(Some(intent));
        let (mic, camera) = intent.wire();
        let result = match self {
            Self::Incoming(call) => call.switch_av(host, state, auth, mic, camera, when, tasks),
            Self::Outgoing(call) => call.switch_av(host, state, auth, mic, camera, when, tasks),
        };
        host.av.set(None);
        result
    }
}

fn dial_diagnostic(error: &anyhow::Error) -> String {
    use wechat_protocol::calls::host_transport::CallHostRpcError;
    if let Some(host) = error.downcast_ref::<CallHostRpcError>() {
        return format!("CALL-{}-{}", host.stage.as_str(), host.code);
    }
    error
        .downcast_ref::<DialStage>()
        .map_or("CALL-SETUP", |stage| stage.0)
        .to_owned()
}

#[derive(Debug)]
struct DialStage(&'static str);
impl std::fmt::Display for DialStage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.0)
    }
}

fn verified_dial_peer(result: wechat_protocol::ContactLookup, account: &str, peer: &str) -> bool {
    crate::directory::one_contact(result, peer).is_some_and(|record| {
        crate::contact_remark::flags_covering(&record, account, 1)
            .is_some_and(|flags| flags & 1 != 0)
    })
}

// The verified Invite can already include a terminal full roster; those
// calls do not go through LiveSync. Only map known caller outcomes in the
// phase that the shared protocol engine has classified as remote teardown.
fn initial_peer_termination(
    phase: PersonalPhase,
    peer_status: Option<u32>,
) -> Option<RemoteTermination> {
    if phase != PersonalPhase::TerminalPending {
        return None;
    }
    match peer_status {
        Some(6) => Some(RemoteTermination::Exit(RemoteExitReason::PeerBusy)),
        Some(7) => Some(RemoteTermination::Exit(RemoteExitReason::PeerRejected)),
        _ => None,
    }
}

fn remote_result(action: RemoteTermination) -> Phase {
    match action {
        RemoteTermination::Exit(RemoteExitReason::PeerBusy) => Phase::PeerBusy,
        RemoteTermination::Exit(RemoteExitReason::PeerRejected) => Phase::PeerDeclined,
        RemoteTermination::Exit(RemoteExitReason::LastPeerLeft) => Phase::PeerHungUp,
        RemoteTermination::NoResponseCancel => Phase::NoAnswer,
        RemoteTermination::LocalStop(LocalStopReason::PeerLeftBeforeJoin) => Phase::PeerCancelled,
        RemoteTermination::LocalStop(LocalStopReason::HandledElsewhere { sdk_end: 13 }) => {
            Phase::AnsweredElsewhere
        }
        RemoteTermination::LocalStop(LocalStopReason::HandledElsewhere { sdk_end: 14 }) => {
            Phase::DeclinedElsewhere
        }
        RemoteTermination::LocalStop(LocalStopReason::HandledElsewhere { .. }) => {
            Phase::HandledElsewhere
        }
        RemoteTermination::LocalStop(LocalStopReason::SelfRemoved) => Phase::Ended,
    }
}

// A legacy or unverified vault has no compact route policy. A heartbeat
// alone does not establish the policy required for the first call RPC.
pub(crate) fn phone_call_policy_missing(snapshot: &wechat_protocol::AuthSnapshot) -> bool {
    snapshot.response.is_empty()
        && snapshot.update_mask == 0
        && [
            &snapshot.auth,
            &snapshot.account,
            &snapshot.network,
            &snapshot.ax_auth,
        ]
        .iter()
        .all(|section| section.is_empty())
}

fn needs_call_policy(
    snapshot: &wechat_protocol::AuthSnapshot,
    route: CallHostRoute,
) -> Result<bool> {
    use wechat_protocol::calls::host_policy::{selected_policy, CallHostPolicy};
    if phone_call_policy_missing(snapshot) {
        return Ok(true);
    }
    match selected_policy(snapshot, route.command()) {
        Ok(CallHostPolicy::Ordinary) => Ok(false),
        Ok(CallHostPolicy::AxSelected) => {
            Err(anyhow::anyhow!(DialStage("CALL-route-ax_unsupported")))
        }
        Err(_) => Err(anyhow::anyhow!(DialStage("CALL-POLICY-INVALID"))),
    }
}

/// Calls never renew the shared account: any successful renewal invalidates
/// the current message socket. Use the policy prepared before restoration.
pub(crate) fn require_phone_call_policy(state: &AccountState, route: CallHostRoute) -> Result<()> {
    ensure!(
        !needs_call_policy(&state.auth_snapshot, route)?,
        DialStage("CALL-POLICY-MISSING")
    );
    Ok(())
}

fn voice_worker(
    owner: Arc<Owner>,
    client: NativeClient,
    mut state: AccountState,
    intent: Start,
    generation: u64,
    rules: RelayRules,
) -> Result<Phase> {
    let (intent, call_route) = match intent {
        Start::Incoming {
            offer:
                DeclineOffer {
                    offer: IncomingOffer::Legacy { invite, .. },
                    ..
                },
            caller,
            decision,
            ..
        } => {
            return legacy::run(owner, &client, state, invite, caller, decision, generation, rules);
        }
        incoming @ Start::Incoming { .. } => (incoming, CallHostRoute::AppAuth),
        outgoing @ Start::Outgoing { .. } => (outgoing, CallHostRoute::Invite),
        Start::Conference(entry) => {
            return conference::run(owner, &client, state, entry, generation, rules);
        }
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    let auth_cache = match &intent {
        Start::Incoming { cache, .. } | Start::Outgoing { cache, .. } => cache.clone(),
        Start::Conference(_) => unreachable!(),
    };
    if rules.phone_direct {
        require_phone_call_policy(&state, call_route)?;
    }
    let video = match &intent {
        Start::Incoming { offer, .. } => offer.offer.room_type() == Some(1),
        Start::Outgoing { video, .. } => *video,
        Start::Conference(_) => unreachable!(),
    };
    let host = Signaling {
        client: &client,
        runtime,
        owner: owner.clone(),
        step: Cell::new(0),
        outgoing: matches!(&intent, Start::Outgoing { .. }),
        ring_decision: match &intent {
            Start::Incoming { decision, .. } => decision.clone(),
            _ => None,
        },
        video,
        av: Cell::new(None),
    };
    let authority = app_authority(&state, generation);
    let mut tasks = Tasks(u32::from_be_bytes(crypto::random::<4>()?) & 0x3fff_ffff);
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

    let mut preconnected = None;
    let mut initial_termination = None;
    let (mut session, mut failure) = match intent {
        Start::Conference(_) => unreachable!(),
        Start::Incoming {
            offer,
            caller,
            cache,
            decision,
        } => {
            let IncomingOffer::ILink(invite) = offer.offer else {
                unreachable!("Legacy offers handled above");
            };
            let mut session = if let Some(app) = cache.get(authority) {
                host.step.set(1);
                NativeIncomingSession::from_authenticated(
                    &state,
                    authority,
                    app,
                    parameters,
                    &invite,
                    &caller,
                )?
            } else {
                let incoming = NativeIncomingSession::authenticate(
                    &host,
                    &mut state,
                    authority,
                    tasks.next()?.host,
                    crypto::random::<32>()?,
                    parameters,
                    &invite,
                    &caller,
                )
                .context(DialStage("CALL-APP-AUTH"))?;
                cache.put(incoming.app_session().clone(), owner.lease.clone());
                incoming
            };
            if let Err(error) = session.ringing_ack(&host, &mut state, authority, tasks.next()?) {
                cache.invalidate_on(&error);
                return Err(error.context(DialStage("CALL-RING-ACK")));
            }
            if session.phase() == IncomingPhase::Finished {
                return Ok(Phase::Ended);
            }
            let offered = session.ringing_relay_candidates()?;
            ensure!(
                rules.phone_direct || offered.is_empty() || rules.select(&offered).is_some(),
                "No approved ringing relay"
            );
            // Only the relay described by the authenticated ACK and admitted by
            // the existing route policy can be warmed. No audio/video is sent.
            if let Some((connection, udp, _)) = rules.select(&offered) {
                if let Ok(Some(target)) =
                    session.ringing_relay_target(&state, authority, connection, udp)
                {
                    preconnected = RingingRelay::start(target, owner.clone(), generation);
                }
            }
            if let Some(decision) = decision {
                // Only an acknowledged offer may read its own call state. No
                // user mutation occurs while waiting; answer/reject interrupts the read.
                while decision.load(Ordering::Acquire) == RING_WAIT && owner.progressing() {
                    match session.poll(&host, &mut state, authority, tasks.next()?) {
                        Ok(SyncProgress::Terminal(cause)) => {
                            owner.shared.observe_peer_termination(cause);
                            return Ok(remote_result(cause));
                        }
                        Ok(_) => thread::sleep(Duration::from_millis(80)),
                        Err(error)
                            if error.is::<CallLiveSyncInterrupted>()
                                || error.is::<CallRpcNotSubmitted>() =>
                        {
                            if owner.progressing() && decision.load(Ordering::Acquire) == RING_WAIT
                            {
                                thread::sleep(Duration::from_millis(80));
                            }
                        }
                        Err(error) => {
                            cache.invalidate_on(&error);
                            return Err(error.context(DialStage("CALL-RING-SYNC")));
                        }
                    }
                }
                match resolve_ringing(
                    &decision,
                    Instant::now(),
                    owner.offer_deadline,
                    owner.owns_ringing_offer(),
                ) {
                    Some(RING_ANSWER) => {}
                    Some(RING_REJECT) => {
                        drop(preconnected.take());
                        let result = session.reject(&host, &mut state, authority, tasks.next()?);
                        owner
                            .shared
                            .finish_terminal(Some(TerminalAction::Reject), result.is_ok());
                        if let Err(error) = &result {
                            cache.invalidate_on(error);
                        }
                        result.context(DialStage("CALL-REJECT"))?;
                        return Ok(Phase::Declined);
                    }
                    Some(RING_TIMEOUT) => {
                        drop(preconnected.take());
                        // The shared session and transport both enforce a one-shot handoff.
                        let result =
                            session.accept_timeout(&host, &mut state, authority, tasks.next()?);
                        owner
                            .shared
                            .finish_terminal(Some(TerminalAction::Exit), result.is_ok());
                        if let Err(error) = &result {
                            cache.invalidate_on(error);
                        }
                        // End locally even when the server receipt is missing; never replay.
                        return Ok(Phase::Ended);
                    }
                    _ => return Ok(Phase::Ended),
                }
            }
            let joined =
                session.accept_with_camera(&host, &mut state, authority, video, tasks.next()?);
            if session.phase() != IncomingPhase::Joined {
                drop(preconnected.take());
                if let Err(error) = joined {
                    if error.is::<CallRpcNotSubmitted>()
                        && session.phase() == IncomingPhase::Acknowledged
                        && owner.progressing()
                    {
                        // Only a definitely unsent Join permits a one-shot Reject.
                        // A possibly accepted Join must never be followed by another mutation.
                        host.step.set(2);
                        let result = session.reject(&host, &mut state, authority, tasks.next()?);
                        owner
                            .shared
                            .finish_terminal(Some(TerminalAction::Reject), result.is_ok());
                        if let Err(error) = &result {
                            cache.invalidate_on(error);
                        }
                        result.context(DialStage("CALL-REJECT"))?;
                        return Ok(Phase::Ended);
                    }
                    cache.invalidate_on(&error);
                    return Err(error.context(DialStage("CALL-JOIN")));
                }
                return Ok(Phase::Unconfirmed);
            }
            if let Err(error) = &joined {
                cache.invalidate_on(error);
            }
            (Control::Incoming(session), joined.is_err())
        }
        Start::Outgoing { peer, cache, .. } => {
            ensure!(owner.progressing());
            let gate = owner.clone();
            let contact = host
                .runtime
                .block_on(
                    client.lookup_contacts_guarded(std::slice::from_ref(&peer), move || {
                        ensure!(gate.progressing(), "Dial recipient lookup retired");
                        Ok(())
                    }),
                )
                .context(DialStage("CALL-CONTACT-LOOKUP"))?;
            ensure!(owner.progressing(), "Dial scope retired");
            if !verified_dial_peer(contact, &state.own_username, &peer) {
                return Err(anyhow::anyhow!("No exact ordinary contact evidence")
                    .context(DialStage("CALL-CONTACT-RELATION")));
            }
            // A cold dial must have an AppSession before ringing the peer.
            // Reuse only a session already verified for this account and lease.
            let mut session = if let Some(app) = cache.get(authority) {
                host.step.set(1);
                NativePersonalSession::from_authenticated(&state, authority, app, parameters)?
            } else {
                if rules.phone_direct {
                    require_phone_call_policy(&state, CallHostRoute::AppAuth)?;
                }
                let session = NativePersonalSession::authenticate(
                    &host,
                    &mut state,
                    authority,
                    tasks.next()?.host,
                    crypto::random::<32>()?,
                    parameters,
                )
                .context(DialStage("CALL-APP-AUTH"))?;
                cache.put(session.app_session().clone(), owner.lease.clone());
                session
            };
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
                        camera_enabled: true,
                    }
                } else {
                    CallMediaMode::Voice
                },
                invite_id,
                tasks.next()?,
            );
            if let Err(error) = &invitation {
                cache.invalidate_on(error);
            }
            if invitation.is_err()
                && !matches!(
                    session.phase(),
                    PersonalPhase::Ringing | PersonalPhase::Joined
                )
            {
                invitation.context(DialStage("CALL-INVITE"))?;
                unreachable!();
            }
            let phase = session.phase();
            initial_termination = initial_peer_termination(phase, session.peer_member_status());
            if let Some(cause) = initial_termination {
                // Publish peer evidence before the common teardown path.
                owner.shared.observe_peer_termination(cause);
            }
            if phase == PersonalPhase::Ringing {
                owner.clocks.start_ringing(Instant::now());
                owner.shared.publish_roster(RosterView {
                    peer_progress: PeerProgress::from_status(session.peer_member_status()),
                    ..Default::default()
                });
                owner.shared.publish(Phase::Ringing);
                // Warm the admitted relay while the peer is ringing without sending call media.
                preconnected =
                    start_outgoing_relay(&session, &state, authority, &rules, &owner, generation);
            }
            (Control::Outgoing(session), invitation.is_err())
        }
    };

    let mut media = None;
    let mut terminal = initial_termination.map(remote_result);
    let mut terminal_action = initial_termination.map(|_| TerminalAction::Exit);
    let mut last_switch = 0u64;
    let mut retried_startup_off = None;
    while !failure {
        match session.phase() {
            RoomPhase::Finished | RoomPhase::PendingTeardown | RoomPhase::Unknown => break,
            RoomPhase::Ringing => {}
            RoomPhase::Joined => {
                if !owner.joined.load(Ordering::Acquire) {
                    owner.clocks.start_setup(Instant::now(), host.outgoing);
                    owner.joined.store(true, Ordering::Release);
                    owner.shared.publish(Phase::Connecting);
                }
            }
        }
        if !owner.progressing() {
            apply_direct_timeout(&owner, &mut terminal, &mut failure);
            break;
        }
        owner.shared.publish_roster(session.remote_av());
        if media
            .as_ref()
            .is_some_and(JoinHandle::<Result<()>>::is_finished)
        {
            if owner.progressing() {
                if let Ok(SyncProgress::Terminal(action)) =
                    session.poll(&host, &mut state, authority, tasks.next()?)
                {
                    owner.shared.observe_peer_termination(action);
                    terminal_action = match action {
                        RemoteTermination::Exit(_) => Some(TerminalAction::Exit),
                        RemoteTermination::NoResponseCancel => Some(TerminalAction::Cancel),
                        RemoteTermination::LocalStop(_) => None,
                    };
                    terminal = Some(remote_result(action));
                    break;
                }
            }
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
                &mut preconnected,
            ) {
                Ok(Some(worker)) => media = Some(worker),
                Ok(None) => {}
                Err(_) => {
                    failure = true;
                    break;
                }
            }
        }
        let camera = if video {
            owner.shared.pending_camera()
        } else {
            None
        };
        let av = if video {
            camera.as_ref().map(|(_, intent)| DirectAv::Video(*intent))
        } else {
            owner.shared.pending_voice_av()
        };
        if let Some(intent) = av {
            last_switch = next_av_timestamp(
                last_switch,
                std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?,
            )?;
            let result = session.switch_direct_av(
                &host,
                &mut state,
                authority,
                intent,
                last_switch,
                tasks.next()?,
            );
            if let Err(error) = &result {
                auth_cache.invalidate_on(error);
            }
            let accepted = result.is_ok();
            match intent {
                DirectAv::Video(intent) => {
                    if intent.startup_off
                        && retried_startup_off != Some(intent.revision)
                        && owner.progressing()
                        && result
                            .as_ref()
                            .is_err_and(|error| error.is::<CallRpcNotSubmitted>())
                    {
                        retried_startup_off = Some(intent.revision);
                        thread::sleep(Duration::from_millis(80));
                        continue;
                    }
                    if let Some((camera, _)) = camera {
                        camera.complete(intent, accepted);
                    }
                }
                DirectAv::Voice { revision, .. } => {
                    // A missing reply cannot confirm delivery or authorize another send.
                    // A later local mute transition has a distinct capture revision.
                    owner
                        .shared
                        .voice_av_spent
                        .store(revision, Ordering::Release);
                }
            }
            continue;
        }
        match session.poll(&host, &mut state, authority, tasks.next()?) {
            Ok(SyncProgress::Terminal(action)) => {
                owner.shared.observe_peer_termination(action);
                terminal_action = match action {
                    RemoteTermination::Exit(_) => Some(TerminalAction::Exit),
                    RemoteTermination::NoResponseCancel => Some(TerminalAction::Cancel),
                    RemoteTermination::LocalStop(_) => None,
                };
                terminal = Some(remote_result(action));
                break;
            }
            Ok(_) => thread::sleep(Duration::from_millis(180)),
            Err(error)
                if owner.progressing()
                    && owner.shared.pending_av(video).is_some()
                    && error.is::<CallLiveSyncInterrupted>() =>
            {
                continue
            }
            Err(error)
                if !owner.progressing()
                    && (error.is::<CallLiveSyncInterrupted>()
                        || error.is::<CallRpcNotSubmitted>()) =>
            {
                apply_direct_timeout(&owner, &mut terminal, &mut failure);
                break;
            }
            Err(error) => {
                auth_cache.invalidate_on(&error);
                failure = true;
                break;
            }
        }
    }
    owner.shared.publish(Phase::Ending);
    drop(preconnected.take());
    owner.shared.silence();
    if let Some(worker) = media {
        let _ = worker.join();
    }
    if session.phase() != RoomPhase::Finished {
        let intended = match session.phase() {
            RoomPhase::Ringing => Some(TerminalAction::Cancel),
            RoomPhase::Joined => Some(TerminalAction::Exit),
            _ => terminal_action,
        };
        if !owner.current() {
            owner.shared.finish_terminal(intended, false);
            return Ok(Phase::Unconfirmed);
        }
        let talk_success = owner.clocks.media_ready.load(Ordering::Acquire) && !failure;
        let result = session.finish(
            &host,
            &mut state,
            authority,
            tasks.next()?,
            terminal == Some(Phase::NoAnswer),
            talk_success,
        );
        owner.shared.finish_terminal(intended, result.is_ok());
        if let Err(error) = result {
            auth_cache.invalidate_on(&error);
            return Err(error.context(DialStage("CALL-TEARDOWN")));
        }
    }
    Ok(terminal.unwrap_or(if failure {
        Phase::RelayUnavailable
    } else {
        Phase::Ended
    }))
}

fn apply_direct_timeout(owner: &Owner, terminal: &mut Option<Phase>, failure: &mut bool) {
    match owner.call_timeout(Instant::now()) {
        Some(DirectDeadline::Ringing) => *terminal = Some(Phase::NoAnswer),
        Some(DirectDeadline::SettingUp) => {
            *failure = true;
            if let Ok(mut diagnostic) = owner.shared.diagnostic.lock() {
                diagnostic.get_or_insert_with(|| "CALL-MEDIA-SETUP-TIMEOUT".into());
            }
        }
        Some(DirectDeadline::Connected) | None => {}
    }
}

fn next_av_timestamp(previous: u64, since_epoch: Duration) -> Result<u64> {
    Ok(previous
        .saturating_add(1)
        .max(u64::try_from(since_epoch.as_micros())?))
}

fn start_outgoing_relay(
    session: &NativePersonalSession,
    state: &AccountState,
    authority: AppAuthority,
    rules: &RelayRules,
    owner: &Arc<Owner>,
    generation: u64,
) -> Option<RingingRelay> {
    if session.phase() != PersonalPhase::Ringing || !owner.progressing() {
        return None;
    }
    let offered = session.ringing_relay_candidates().ok()?;
    let (connection, udp, _) = rules.select(&offered)?;
    let target = session
        .ringing_relay_target(state, authority, connection, udp)
        .ok()??;
    RingingRelay::start(target, owner.clone(), generation)
}

fn install_media(
    session: &mut Control,
    state: &AccountState,
    authority: AppAuthority,
    owner: &Arc<Owner>,
    generation: u64,
    rules: &RelayRules,
    video: bool,
    preconnected: &mut Option<RingingRelay>,
) -> Result<Option<JoinHandle<Result<()>>>> {
    let Some((endpoint, negotiated)) = session.negotiate(state, authority, rules, &owner.shared)?
    else {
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
        if let Some(camera) = ingress.camera() {
            camera.arm_direct_startup();
        }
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
    let handoff = if matches!(session, Control::Outgoing(_)) {
        OUTGOING_RELAY_HANDOFF
    } else {
        INCOMING_RELAY_HANDOFF
    };
    let warmed = preconnected
        .take()
        .and_then(|relay| relay.claim(&negotiated.relay, handoff));
    owner.clocks.start_call(Instant::now());
    let options = DirectMediaOptions {
        epoch,
        // Same negotiated peer-idle window as upstream. Account, foreground,
        // hangup and media setup guards continue to stop independently.
        peer_idle_timeout: DIRECT_PEER_IDLE,
    };
    Ok(Some(
        thread::Builder::new()
            .name("xiaomei-voice-media".into())
            .spawn(move || transport.run(options, negotiated, capture, video_tx, warmed))?,
    ))
}

struct RingingRelay {
    stop: Arc<AtomicBool>,
    ready: Arc<Mutex<Option<PreconnectedRelay>>>,
    target: RelayTarget,
    worker: Option<JoinHandle<()>>,
}

impl RingingRelay {
    fn start(target: RelayTarget, owner: Arc<Owner>, generation: u64) -> Option<Self> {
        let stop = Arc::new(AtomicBool::new(false));
        let ready = Arc::new(Mutex::new(None));
        let (halt, slot) = (stop.clone(), ready.clone());
        let return_target = target.clone();
        let worker = thread::Builder::new()
            .name("xiaomei-ringing-relay".into())
            .spawn(move || {
                let current = || {
                    !halt.load(Ordering::Acquire)
                        && owner.progressing()
                        && Instant::now() < owner.invitation_until()
                };
                let epoch = RelayEpoch {
                    account_generation: generation,
                    logout_epoch: 0,
                    call_generation: 1,
                    key_generation: 1,
                    socket_generation: 1,
                    attempt_id: 1,
                };
                let started = Instant::now();
                let handshake = || current() && started.elapsed() < RELAY_HANDSHAKE_BUDGET;
                let Ok(relay) = preconnect_relay(
                    &target,
                    epoch,
                    started,
                    handshake,
                    |socket, endpoint, packet| {
                        ensure!(
                            endpoint == target.endpoint && handshake(),
                            "Ringing relay retired"
                        );
                        ensure!(
                            socket.send_to(packet, endpoint)? == packet.len(),
                            "Incomplete relay send"
                        );
                        Ok(())
                    },
                ) else {
                    return;
                };
                if let Ok(mut cell) = slot.lock() {
                    *cell = Some(relay);
                }
                while current() {
                    if let Ok(mut cell) = slot.lock() {
                        if cell
                            .as_ref()
                            .is_some_and(|relay| relay.age() >= RELAY_REUSE_AGE)
                        {
                            *cell = None;
                            return;
                        }
                        if let Some(relay) = cell.as_mut() {
                            relay.drain_early_packets();
                        }
                    }
                    thread::sleep(Duration::from_millis(12));
                }
            })
            .ok()?;
        Some(Self {
            stop,
            ready,
            target: return_target,
            worker: Some(worker),
        })
    }

    fn claim(
        mut self,
        selected: &wechat_protocol::calls::relay::SelectedRelay,
        wait: Duration,
    ) -> Option<PreconnectedRelay> {
        let wanted = selected.target();
        if self.target.room_id != wanted.room_id
            || self.target.room_key != wanted.room_key
            || self.target.own_member != wanted.own_member
            || self.target.connection_id != wanted.connection_id
            || self.target.endpoint != wanted.endpoint
        {
            return None;
        }
        let until = Instant::now() + wait;
        let ready = loop {
            if let Some(mut relay) = self.ready.lock().ok()?.take() {
                relay.drain_early_packets();
                break Some(relay);
            }
            if self.worker.as_ref().is_none_or(JoinHandle::is_finished) || Instant::now() >= until {
                break None;
            }
            thread::sleep(Duration::from_millis(5));
        };
        self.halt();
        ready.filter(|ready| ready.matches(selected) && ready.age() < RELAY_REUSE_AGE)
    }

    fn halt(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

impl Drop for RingingRelay {
    fn drop(&mut self) {
        self.halt();
    }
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
        warmed: Option<PreconnectedRelay>,
    ) -> Result<()> {
        let result = run_direct_media_with_preconnected_relay(
            &self, options, media, capture, video_tx, warmed,
        );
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

    #[test]
    fn ios_call_timing_uses_single_verified_ringing_receipt() {
        let admitted = Instant::now();
        let preflight = admitted + Duration::from_secs(55);
        let clocks = DirectClocks::default();
        assert_eq!(clocks.invitation_until(preflight), preflight);
        assert_eq!(
            clocks.expired(false, preflight),
            None,
            "preflight expiry is not no-answer"
        );
        let reply = admitted + Duration::from_secs(50);
        clocks.start_ringing(reply);
        clocks.start_ringing(reply + Duration::from_secs(25));
        assert_eq!(
            clocks.invitation_until(preflight),
            reply + DIRECT_RING_WINDOW
        );
        assert_eq!(clocks.expired(false, preflight), None);
        assert_eq!(
            clocks.expired(false, reply + DIRECT_RING_WINDOW),
            Some(DirectDeadline::Ringing)
        );
    }

    #[test]
    fn ios_call_timing_setup_is_bounded_and_active_window_arms_once() {
        let joined = Instant::now();
        for outgoing in [true, false] {
            let clocks = DirectClocks::default();
            clocks.start_ringing(joined);
            clocks.start_setup(joined, outgoing);
            assert_eq!(clocks.expired(true, joined + Duration::from_secs(29)), None);
            assert_eq!(
                clocks.expired(true, joined + DIRECT_MEDIA_SETUP),
                Some(DirectDeadline::SettingUp)
            );
            if outgoing {
                assert!(clocks.call_until.get().is_none());
            }
            let media = joined + Duration::from_secs(10);
            clocks.start_call(media);
            clocks.media_ready.store(true, Ordering::Release);
            assert_eq!(clocks.expired(true, joined + DIRECT_RING_WINDOW), None);
            let end = if outgoing { media } else { joined } + DIRECT_CALL_WINDOW;
            clocks.start_call(media + Duration::from_secs(12));
            assert_eq!(clocks.expired(true, end - Duration::from_secs(1)), None);
            assert_eq!(clocks.expired(true, end), Some(DirectDeadline::Connected));
        }
    }

    #[test]
    fn ios_call_initial_terminal_roster_retains_busy_and_declined() {
        for (code, phase) in [(6, Phase::PeerBusy), (7, Phase::PeerDeclined)] {
            assert_eq!(
                initial_peer_termination(PersonalPhase::TerminalPending, Some(code))
                    .map(remote_result),
                Some(phase)
            );
            assert_eq!(
                initial_peer_termination(PersonalPhase::Finished, Some(code)),
                None
            );
            assert_eq!(
                initial_peer_termination(PersonalPhase::Uncertain, Some(code)),
                None
            );
        }
        assert!(initial_peer_termination(PersonalPhase::TerminalPending, None).is_none());
    }

    #[test]
    fn ios_call_progress_does_not_confuse_peer_ack_with_join() {
        for (wire, title) in [(2, "invited"), (3, "acknowledged"), (1, "joined")] {
            let payload = RosterView {
                peer_progress: PeerProgress::from_status(Some(wire)),
                ..Default::default()
            };
            assert_eq!(
                serde_json::to_value(payload).unwrap()["peerProgress"],
                title
            );
        }
        assert!(PeerProgress::from_status(Some(7)).is_none());
        assert!(PeerProgress::from_status(None).is_none());
    }

    #[test]
    fn ios_call_remote_termination_maps_exact_outcomes() {
        assert_eq!(
            remote_result(RemoteTermination::Exit(RemoteExitReason::LastPeerLeft)),
            Phase::PeerHungUp
        );
        assert_eq!(
            remote_result(RemoteTermination::Exit(RemoteExitReason::PeerBusy)),
            Phase::PeerBusy
        );
        assert_eq!(
            remote_result(RemoteTermination::Exit(RemoteExitReason::PeerRejected)),
            Phase::PeerDeclined
        );
        assert_eq!(
            remote_result(RemoteTermination::NoResponseCancel),
            Phase::NoAnswer
        );
        assert_eq!(
            remote_result(RemoteTermination::LocalStop(LocalStopReason::PeerLeftBeforeJoin)),
            Phase::PeerCancelled
        );
        assert_eq!(
            remote_result(RemoteTermination::LocalStop(
                LocalStopReason::HandledElsewhere { sdk_end: 13 }
            )),
            Phase::AnsweredElsewhere
        );
        assert_eq!(
            remote_result(RemoteTermination::LocalStop(
                LocalStopReason::HandledElsewhere { sdk_end: 14 }
            )),
            Phase::DeclinedElsewhere
        );
        assert_eq!(
            remote_result(RemoteTermination::LocalStop(
                LocalStopReason::HandledElsewhere { sdk_end: 15 }
            )),
            Phase::HandledElsewhere
        );
    }

    #[test]
    fn ios_call_terminal_receipt_needs_handoff_and_exact_verified_result() {
        let mut progress = TerminalProgress::default();
        progress.finish(Some(TerminalAction::Exit), true);
        assert_eq!(progress.0, None, "already left without an RPC");
        progress.finish(Some(TerminalAction::Exit), false);
        assert_eq!(progress.0.unwrap().evidence, TerminalEvidence::NotSubmitted);

        let mut progress = TerminalProgress::default();
        progress.handoff(TerminalAction::Cancel);
        progress.finish(Some(TerminalAction::Cancel), false);
        assert_eq!(progress.0.unwrap().evidence, TerminalEvidence::Unconfirmed);
        progress.handoff(TerminalAction::Exit);
        progress.finish(Some(TerminalAction::Exit), true);
        assert_eq!(progress.0.unwrap().evidence, TerminalEvidence::Unconfirmed);
        progress.finish(Some(TerminalAction::Cancel), true);
        let confirmed = progress.0.unwrap();
        assert_eq!(
            confirmed,
            TerminalReceipt {
                action: TerminalAction::Cancel,
                evidence: TerminalEvidence::Confirmed,
            }
        );
        progress.finish(Some(TerminalAction::Exit), false);
        assert_eq!(progress.0, Some(confirmed));
    }

    #[test]
    fn ios_call_video_switch_clock_uses_ordered_microseconds() {
        let time = Duration::new(17, 234_567_891);
        assert_eq!(next_av_timestamp(0, time).unwrap(), 17_234_567);
        assert_eq!(next_av_timestamp(17_234_567, time).unwrap(), 17_234_568);
        assert_eq!(
            next_av_timestamp(17_234_568, Duration::ZERO).unwrap(),
            17_234_569
        );
    }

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
        for (mask, flags, expected) in [(1, 1, true), (3, 1, true), (2, 1, false), (1, 0, false)] {
            let row = decode_contact_record(&message(&[
                p::bytes(1, &p::bytes(1, peer.as_bytes())),
                p::uint(7, mask),
                p::uint(8, flags),
            ]))
            .unwrap();
            assert!(crate::contact_remark::eligible_flags(&row, account).is_none());
            assert_eq!(verified_dial_peer(result(row), account, peer), expected);
        }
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
    fn phone_call_policy_after_keychain_restore_requires_route_specific_auth_evidence() {
        use crate::session_vault::{
            tests::{accepted, Memory},
            Remembered,
        };
        let vault = Remembered::with_backend(
            b"fixture",
            [1; 16],
            Arc::new(AtomicBool::new(true)),
            Arc::new(Memory::default()),
        );
        let mut state = accepted();
        let snapshot = &mut state.auth_snapshot;
        snapshot.update_mask = 0;
        snapshot.response = message(&[p::bytes(1, &[8, 0]), p::uint(2, 0)]);
        for route in [CallHostRoute::AppAuth, CallHostRoute::Invite] {
            assert!(!needs_call_policy(snapshot, route).unwrap());
        }
        vault.remember(&state).unwrap();
        let restored = vault.load().unwrap();
        for route in [CallHostRoute::AppAuth, CallHostRoute::Invite] {
            assert!(!needs_call_policy(&restored.auth_snapshot, route).unwrap());
        }
        let snapshot = &mut state.auth_snapshot;
        snapshot.update_mask = 8;
        assert!(
            needs_call_policy(snapshot, CallHostRoute::AppAuth).is_err(),
            "mask mismatch cannot downgrade"
        );
        for (selected, other) in [
            (CallHostRoute::AppAuth, CallHostRoute::Invite),
            (CallHostRoute::Invite, CallHostRoute::AppAuth),
        ] {
            snapshot.response = message(&[
                p::bytes(1, &[8, 0]),
                p::uint(2, 8),
                p::bytes(6, &p::bytes(2, &p::uint(4, u64::from(selected.command())))),
            ]);
            assert_eq!(
                dial_diagnostic(&needs_call_policy(snapshot, selected).unwrap_err()),
                "CALL-route-ax_unsupported"
            );
            assert!(!needs_call_policy(snapshot, other).unwrap());
            let mut selected_state = accepted();
            selected_state.device = restored.device.clone();
            selected_state.auth_snapshot = snapshot.clone();
            vault.remember(&selected_state).unwrap();
            let saved = vault.load().unwrap();
            assert!(needs_call_policy(&saved.auth_snapshot, selected).is_err());
            assert!(!needs_call_policy(&saved.auth_snapshot, other).unwrap());
        }
    }

    #[test]
    fn ios_call_requires_prepared_policy_without_renewing() {
        use crate::session_vault::tests::accepted;

        let mut state = accepted();
        state.auth_snapshot = Default::default();
        assert_eq!(
            dial_diagnostic(
                &require_phone_call_policy(&state, CallHostRoute::AppAuth).unwrap_err()
            ),
            "CALL-POLICY-MISSING"
        );
        state.auth_snapshot.response = message(&[p::bytes(1, &[8, 0]), p::uint(2, 0)]);
        assert!(require_phone_call_policy(&state, CallHostRoute::AppAuth).is_ok());
        assert!(require_phone_call_policy(&state, CallHostRoute::Invite).is_ok());
    }

    #[test]
    fn dial_failure_diagnostic_exposes_only_a_stage() {
        let error = anyhow::anyhow!("private contact or transport detail");
        assert_eq!(dial_diagnostic(&error), "CALL-SETUP");
        assert_eq!(
            dial_diagnostic(&error.context(DialStage("CALL-CONTACT-LOOKUP"))),
            "CALL-CONTACT-LOOKUP"
        );
    }

    #[test]
    fn ios_outgoing_requires_app_auth_before_invite_and_cancel_only_after_invite() {
        use CallHostRoute::{AppAuth, Cancel, Invite, LiveSync, RingingAck};
        for (step, route, admitted) in [
            (0, AppAuth, Some(false)),
            (0, Invite, None),
            (0, Cancel, None),
            (1, AppAuth, None),
            (1, Invite, Some(false)),
            (1, LiveSync, None),
            (1, Cancel, None),
            (2, Invite, None),
            (2, AppAuth, None),
            (2, LiveSync, Some(false)),
            (2, Cancel, Some(true)),
            (SIGNALING_CLOSED, Cancel, None),
        ] {
            assert_eq!(admit_route(true, step, route, &[]).unwrap(), admitted);
        }
        assert_eq!(admit_route(false, 0, AppAuth, &[]).unwrap(), Some(false));
        assert_eq!(admit_route(false, 0, Invite, &[]).unwrap(), None);
        assert_eq!(admit_route(false, 1, RingingAck, &[]).unwrap(), Some(false));
        assert_eq!(admit_route(false, 3, Cancel, &[]).unwrap(), None);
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
        let reject = transfer(CallOperation::Reject);
        // A matching outer command alone is not sufficient for terminal operations.
        assert!(admit_route(false, 2, CallHostRoute::Transfer, &reject).is_err());
        assert!(admit_route(false, 3, CallHostRoute::Transfer, &reject).is_err());
        assert!(admit_route(true, 2, CallHostRoute::Transfer, &reject).is_err());
    }

    #[test]
    fn ios_incoming_ringing_sync_is_read_only_and_starts_after_ack() {
        use CallHostRoute::{Cancel, Invite, LiveSync, RingingAck};
        assert_eq!(admit_route(false, 1, RingingAck, &[]).unwrap(), Some(false));
        assert_eq!(admit_route(false, 1, LiveSync, &[]).unwrap(), None);
        assert_eq!(admit_route(false, 2, LiveSync, &[]).unwrap(), Some(false));
        assert_eq!(admit_route(false, 2, Invite, &[]).unwrap(), None);
        assert_eq!(admit_route(false, 2, Cancel, &[]).unwrap(), None);
        assert_eq!(
            admit_route(false, SIGNALING_CLOSED, LiveSync, &[]).unwrap(),
            None
        );
    }

    #[test]
    fn ios_incoming_accepted_answer_or_reject_wins_at_deadline() {
        let start = Instant::now();
        let deadline = start + Duration::from_secs(58);
        for action in [RING_ANSWER, RING_REJECT] {
            let decision = AtomicU8::new(RING_WAIT);
            assert!(claim_ring_intent(
                &decision,
                action,
                deadline - Duration::from_millis(1),
                deadline
            ));
            assert_eq!(
                resolve_ringing(&decision, deadline, deadline, true),
                Some(action)
            );
            assert!(permits_ring_handoff(
                &decision, action, deadline, deadline, true
            ));
            assert!(!permits_ring_handoff(
                &decision,
                RING_TIMEOUT,
                deadline,
                deadline,
                true
            ));
            assert_eq!(resolve_ringing(&decision, deadline, deadline, false), None);
        }
    }

    #[test]
    fn ios_incoming_timeout_is_claimed_once_and_only_while_owned() {
        let start = Instant::now();
        let deadline = start + Duration::from_secs(58);
        let decision = AtomicU8::new(RING_WAIT);
        assert_eq!(resolve_ringing(&decision, start, deadline, true), None);
        assert_eq!(resolve_ringing(&decision, deadline, deadline, false), None);
        assert_eq!(decision.load(Ordering::Acquire), RING_WAIT);
        assert!(!claim_ring_intent(
            &decision,
            RING_ANSWER,
            deadline,
            deadline
        ));
        assert!(!claim_ring_intent(
            &decision,
            RING_REJECT,
            deadline,
            deadline
        ));
        assert_eq!(
            resolve_ringing(&decision, deadline, deadline, true),
            Some(RING_TIMEOUT)
        );
        assert!(permits_ring_handoff(
            &decision,
            RING_TIMEOUT,
            deadline,
            deadline,
            true
        ));
        assert!(!permits_ring_handoff(
            &decision,
            RING_TIMEOUT,
            deadline,
            deadline,
            false
        ));
        assert!(!permits_ring_handoff(
            &decision,
            RING_TIMEOUT,
            deadline - Duration::from_millis(1),
            deadline,
            true
        ));
        assert_eq!(resolve_ringing(&decision, deadline, deadline, true), None);
        assert_eq!(resolve_ringing(&decision, deadline, deadline, false), None);
        let abandoned = AtomicU8::new(RING_WAIT);
        assert_eq!(
            resolve_ringing(&abandoned, deadline + RING_HANDOFF_GRACE, deadline, true),
            None
        );
    }

    #[test]
    fn ios_incoming_ready_remote_cancel_wins_over_timeout_interrupt() {
        tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap()
            .block_on(async {
                assert!(tokio::select! {
                    biased;
                    () = yield_to_ready_ring_reply() => false,
                    () = std::future::ready(()) => true,
                });
                // A poll with no response may still be interrupted for the deadline.
                tokio::select! {
                    biased;
                    () = yield_to_ready_ring_reply() => {},
                    () = std::future::pending() => unreachable!(),
                }
            });
    }

    #[test]
    fn ios_incoming_timeout_exit_gate_rejects_other_exit_reasons() {
        use wechat_protocol::calls::{
            app_frame::{prepare_transfer, AppFrameParameters},
            app_session::PendingAppAuth,
        };
        let authority = AppAuthority {
            account_generation: 1,
            logout_epoch: 0,
            credential_digest: [1; 32],
        };
        let pending = PendingAppAuth::new(authority, [9; 32]).unwrap();
        let auth = message(&[p::bytes(9, b"fixture"), p::uint(11, 1)]);
        let unify = message(&[p::bytes(2, &auth), p::bytes(3, &p::uint(1, 17))]);
        let payload = message(&[p::bytes(1, &[8, 0]), p::bytes(2, &unify)]);
        let reply = message(&[p::bytes(1, &[8, 0]), p::bytes(2, &payload)]);
        let session = pending.complete(&reply, authority).unwrap();
        let sdk = message(&[p::uint(1, 1), p::bytes(2, b"fixture")]);
        let group = message(&[
            p::bytes(1, b"wechat"),
            p::bytes(3, b"voip-2p"),
            p::uint(5, 1),
        ]);
        for (reason, talk_fail) in [(4, 1), (4, 0), (1, 1)] {
            let exit = message(&[
                p::bytes(1, &sdk),
                p::bytes(2, &group),
                p::uint(3, 7),
                p::uint(4, 9),
                p::uint(5, 0),
                p::uint(6, reason),
                p::uint(7, 4),
                p::uint(8, talk_fail),
            ]);
            let delegate = prepare_transfer(
                &session,
                authority,
                CallOperation::Exit,
                &exit,
                &AppFrameParameters {
                    sdk_version: 1,
                    cloud_device_id: b"test-device",
                    host_client_version: 1,
                    app_config_version: 0,
                },
            )
            .unwrap();
            let request = CommonRequest {
                body: Some(delegate),
                ..Default::default()
            }
            .encode()
            .unwrap();
            assert_eq!(
                is_ring_timeout_exit(CallHostRoute::Transfer, &request).unwrap(),
                (reason, talk_fail) == (4, 1)
            );
            assert!(!is_ring_timeout_exit(CallHostRoute::Cancel, &request).unwrap());
        }
    }

    fn assert_direct_auth_reuse_is_bounded_by_scope(client: &NativeClient) {
        use wechat_protocol::calls::app_session::PendingAppAuth;
        let state = client.export_account_state().unwrap();
        let current = app_authority(&state, 1);
        let other = app_authority(&state, 2);
        let app = PendingAppAuth::new(current, [9; 32]).unwrap();
        let auth = message(&[p::bytes(9, b"fixture"), p::uint(11, 1)]);
        let unify = message(&[p::bytes(2, &auth), p::bytes(3, &p::uint(1, 17))]);
        let payload = message(&[p::bytes(1, &[8, 0]), p::bytes(2, &unify)]);
        let reply = message(&[p::bytes(1, &[8, 0]), p::bytes(2, &payload)]);
        let app = app.complete(&reply, current).unwrap();
        let cache = IncomingAuth::default();
        let lease = client.account_lease().unwrap();
        cache.put(app.clone(), lease.clone());
        assert_eq!(cache.get(current).unwrap().app_uin(), 17);
        assert!(cache.get(other).is_none());
        assert!(cache.get(current).is_none());
        cache.put(app.clone(), lease.clone());
        cache.0.lock().unwrap().as_mut().unwrap().wall = SystemTime::now() - APP_AUTH_TTL;
        assert!(cache.get(current).is_none());
        cache.put(app, lease);
        assert!(!invalidates_call_auth(&CallRpcNotSubmitted.into()));
        assert!(!invalidates_call_auth(&UnsupportedCallMedia.into()));
        assert!(cache.get(current).is_some());
        cache.invalidate_on(&anyhow::anyhow!("invalid call authority"));
        assert!(cache.get(current).is_none());
    }

    #[test]
    fn ios_voice_adapter_delivers_encrypted_pcm_both_ways_on_loopback() {
        encrypted_loopback(false, None);
    }

    #[test]
    fn ios_call_video_relays_peer_and_camera_keyframes_while_audio_stays_duplex() {
        encrypted_loopback(true, None);
    }

    #[test]
    fn ios_call_video_uses_upright_wire_orientation_for_desktop_peer() {
        encrypted_loopback(true, Some(1));
    }

    fn encrypted_loopback(video_enabled: bool, video_rotate_param: Option<u32>) {
        let expected_orientation = if video_rotate_param == Some(1) { 2 } else { 1 };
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
        if video_enabled {
            assert_direct_auth_reuse_is_bounded_by_scope(&client);
        }
        let shared = Arc::new(Shared {
            stop: AtomicBool::new(false),
            mutation: AtomicBool::new(false),
            phase: Mutex::new(Phase::Connecting),
            diagnostic: Mutex::new(None),
            audio: Mutex::new(None),
            video: Mutex::new(None),
            camera: Mutex::new(None),
            media_gate: Mutex::new(None),
            voice_av_spent: AtomicU32::new(0),
            audio_open: Arc::new(AtomicBool::new(true)),
            invitations: Mutex::new(None),
            conference_video: Mutex::new(None),
            invite_queue: Mutex::new(Default::default()),
            roster: Mutex::new(RosterView::default()),
            terminal_progress: Mutex::new(TerminalProgress::default()),
            peer_outcome: Mutex::new(None),
            relay_selection: RelaySelection::default(),
        });
        let owner = Arc::new(Owner {
            account: Arc::new(AtomicBool::new(true)),
            foreground: Arc::new(AtomicBool::new(true)),
            lease: client.account_lease().unwrap(),
            offer_current: Arc::new(AtomicBool::new(true)),
            offer_deadline: Instant::now() + Duration::from_secs(5),
            clocks: Arc::new(DirectClocks::default()),
            joined: AtomicBool::new(true),
            shared: shared.clone(),
        });
        let (device, audio, capture) = call_audio::duplex(shared.audio_open.clone());
        let (screen, video, video_tx) = if video_enabled {
            let (port, ingress, tx) = call_video::duplex(7, shared.audio_open.clone(), 0x1000);
            if let Some(camera) = ingress.camera() {
                camera.arm_direct_startup();
            }
            (Some(port), Some(ingress), tx)
        } else {
            (None, None, None)
        };
        let camera = video.as_ref().and_then(|video| video.camera()).cloned();
        *shared.media_gate.lock().unwrap() = Some(audio.clone());
        if !video_enabled {
            let before = shared.pending_av(false).expect("report initial voice mute");
            assert_eq!(before.wire(), (false, false));
            unsafe {
                assert_eq!(call_audio::xm_call_audio_set_muted(&*device, 0), 1);
            }
            let unmuted = shared.pending_av(false).expect("report explicit unmute");
            assert!(unmuted != before && unmuted.wire() == (true, false));
            if let DirectAv::Voice { revision, .. } = unmuted {
                shared.voice_av_spent.store(revision, Ordering::Release);
            }
            assert!(
                shared.pending_av(false).is_none(),
                "do not replay one revision"
            );
            unsafe {
                assert_eq!(call_audio::xm_call_audio_set_muted(&*device, 1), 1);
            }
            assert!(shared
                .pending_av(false)
                .is_some_and(|next| next != unmuted && next.wire() == (false, false)));
            assert!(
                shared.pending_av(true).is_none(),
                "video uses its own AV path"
            );
        }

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
            let mut upright_metadata = !video_enabled;
            let deadline = Instant::now() + Duration::from_secs(2);
            server
                .set_read_timeout(Some(Duration::from_millis(100)))
                .unwrap();
            while !(uplink && camera_uplink && upright_metadata) && Instant::now() < deadline {
                if let Ok((n, sender)) = server.recv_from(&mut buff) {
                    assert_eq!(sender, src);
                    if let Ok(Some(open)) = remote.open(epoch, &buff[..n]) {
                        uplink |= parse_ordinary95(open.payload()).is_ok();
                        if open.packed_kind & 0xF0 == 0x20 {
                            use wechat_protocol::calls::video_packet::{
                                classify_video_channel_payload, parse_rsm_packet_header,
                                VideoChannelPayload,
                            };
                            if let Ok(VideoChannelPayload::RsmVideo(raw)) =
                                classify_video_channel_payload(open.payload())
                            {
                                let header = parse_rsm_packet_header(raw).unwrap();
                                if header.is_virtual_frame {
                                    // The outer header carries the virtual-frame discriminator,
                                    // not the display orientation defined in its metadata.
                                    assert_eq!(
                                        header.virtual_frame_orientation,
                                        Some(expected_orientation)
                                    );
                                    upright_metadata = true;
                                } else {
                                    assert_eq!(header.orientation, expected_orientation);
                                    camera_uplink = true;
                                }
                            }
                        }
                    }
                }
            }
            uplink && camera_uplink && upright_metadata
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
            video_enc_mask: 0,
            video_rotate_param,
        };
        // The video fixture makes just one authenticated check-in. Its media
        // starts arriving immediately, before the app claims the warmed socket.
        let warmed = if video_enabled {
            let relay = RingingRelay::start(media.relay.target(), owner.clone(), 1).unwrap();
            let until = Instant::now() + Duration::from_secs(2);
            while relay.ready.lock().unwrap().is_none() && Instant::now() < until {
                thread::sleep(Duration::from_millis(5));
            }
            Some(
                relay
                    .claim(&media.relay, INCOMING_RELAY_HANDOFF)
                    .expect("reuse the admitted ringing relay"),
            )
        } else {
            None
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
                warmed,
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
                            0,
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

    fn allow_legacy_wrap(&self) -> bool {
        true
    }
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
        self.owner.clocks.media_ready.store(true, Ordering::Release);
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
    fn watches_video(&self, _member: u16) -> bool {
        self.wants_peer_video()
    }
    fn wants_peer_video(&self) -> bool {
        self.video
            .as_ref()
            .is_none_or(call_video::Ingress::is_watching)
    }
    fn on_peer_keyframe_requested(&self) {
        if let Some(video) = self.video.as_ref().filter(|_| self.current()) {
            video.remote_keyframe();
        }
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
