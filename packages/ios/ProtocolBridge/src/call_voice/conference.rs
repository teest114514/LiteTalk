//! Bind one confirmed group entry to the shared conference session and Opus
//! worker.
use super::conference_video::{self, XMConferenceVideo};
use super::*;
use crate::call_audio::{FRAME_SAMPLES, SAMPLE_RATE};
use anyhow::Context;
use std::{
    collections::BTreeMap,
    sync::atomic::AtomicU32,
    time::{SystemTime, UNIX_EPOCH},
};
use wechat_calls::{
    audio::{AudioFormat, AudioFrame},
    conference_media::DecodedAudio,
    mixer::PcmMixer,
    native_media::{
        run_conference_media_with_video, ConferenceMediaHost, ConferenceMediaOptions,
        ConferenceReceiveTrack, ConferenceRoster, DirectAudioFrame,
    },
    session::{ConferenceCreateTarget, ConferenceSession, ConferenceTarget},
};
use wechat_protocol::calls::conference::InvitationResult;

pub(super) enum Entry {
    Join {
        offer: ConferenceOffer,
        video: bool,
    },
    Create {
        group: String,
        invitees: Vec<String>,
        video: bool,
    },
}

impl Entry {
    pub(super) fn video(&self) -> bool {
        match self {
            Self::Join { video, .. } | Self::Create { video, .. } => *video,
        }
    }

    pub(super) fn group(&self) -> &str {
        match self {
            Self::Join { offer, .. } => &offer.context.group_id,
            Self::Create { group, .. } => group,
        }
    }

    pub(super) fn invite_queue(&self) -> InviteQueue {
        let attempted = match self {
            Self::Join { .. } => BTreeSet::new(),
            Self::Create { invitees, .. } => {
                invitees.iter().map(|id| id.to_ascii_lowercase()).collect()
            }
        };
        InviteQueue {
            attempted,
            ..Default::default()
        }
    }
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct InvitationSummary {
    submitted: usize,
    rejected: usize,
    unknown: usize,
    verification_required: bool,
}

struct InviteCommand {
    id: String,
    members: Vec<String>,
    deadline: Instant,
}

#[derive(Clone, Serialize)]
pub(crate) struct InviteReceipt {
    id: String,
    status: &'static str,
    summary: Option<InvitationSummary>,
}

#[derive(Default)]
pub(super) struct InviteQueue {
    queued: Option<InviteCommand>,
    inflight: bool,
    blocked: bool,
    seen: BTreeSet<String>,
    attempted: BTreeSet<String>,
    pub(super) receipt: Option<InviteReceipt>,
}

impl InviteQueue {
    pub(super) fn idle_for_handoff(&self) -> bool {
        !self.inflight && self.queued.is_none()
    }

    pub(super) fn enqueue(&mut self, id: String, members: Vec<String>) -> bool {
        if self.inflight
            || self.blocked
            || self.queued.is_some()
            || self.seen.len() >= 128
            || self.attempted.len() + members.len() > 4096
            || members
                .iter()
                .any(|id| self.attempted.contains(&id.to_ascii_lowercase()))
            || !self.seen.insert(id.clone())
        {
            return false;
        }
        self.queued = Some(InviteCommand {
            id,
            members,
            deadline: Instant::now() + Duration::from_secs(15),
        });
        true
    }

    fn begin(&mut self) -> Option<InviteCommand> {
        let command = self.queued.take()?;
        self.inflight = true;
        Some(command)
    }

    fn finish(&mut self, id: String, status: &'static str, summary: Option<InvitationSummary>) {
        self.inflight = false;
        self.blocked |= status == "unconfirmed";
        self.receipt = Some(InviteReceipt {
            id,
            status,
            summary,
        });
    }
}

fn invitation_summary(
    requested: &[String],
    received: &[InvitationResult],
    verification_required: bool,
) -> InvitationSummary {
    let mut result = InvitationSummary {
        submitted: 0,
        rejected: 0,
        unknown: 0,
        verification_required,
    };
    for target in requested {
        let mut matches = received.iter().filter(|entry| entry.contact_id == *target);
        let code = matches.next().and_then(|entry| entry.service_code);
        if matches.next().is_some() {
            result.unknown += 1;
        } else {
            match code {
                Some(0) => result.submitted += 1,
                Some(_) => result.rejected += 1,
                None => result.unknown += 1,
            }
        }
    }
    result
}

pub(super) fn valid_targets(account: &str, group: &str, invitees: &[String]) -> bool {
    crate::group_management::valid_room(group)
        && group.len() <= 128
        && (1..=100).contains(&invitees.len())
        && invitees
            .iter()
            .all(|id| id.len() <= 128 && crate::contact_remark::valid_peer(id, account))
        && invitees
            .iter()
            .map(|id| id.to_ascii_lowercase())
            .collect::<BTreeSet<_>>()
            .len()
            == invitees.len()
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Stage {
    Fresh,
    AuthSent,
    EntrySpent,
    Joined,
    Teardown,
    ExitSpent,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Action {
    Authenticate,
    Join,
    Create,
    Poll,
    Switch,
    Subscribe,
    InviteMembers,
    Exit,
}

fn admit(
    stage: Stage,
    route: CallHostRoute,
    creating: bool,
    switch: bool,
    exit: bool,
    invite: bool,
) -> Option<Action> {
    match (stage, route) {
        (Stage::Fresh, CallHostRoute::AppAuth) => Some(Action::Authenticate),
        (Stage::AuthSent, CallHostRoute::ConferenceJoin) if !creating => Some(Action::Join),
        (Stage::AuthSent, CallHostRoute::Invite) if creating => Some(Action::Create),
        (Stage::Joined, CallHostRoute::LiveSync) => Some(Action::Poll),
        (Stage::Joined, CallHostRoute::Transfer) if switch => Some(Action::Switch),
        (Stage::Joined, CallHostRoute::ConferenceAddMembers) if invite => {
            Some(Action::InviteMembers)
        }
        (Stage::Teardown, CallHostRoute::Transfer) if exit => Some(Action::Exit),
        (Stage::Teardown, CallHostRoute::Cancel) if creating => Some(Action::Exit),
        _ => None,
    }
}

struct Host<'a> {
    client: &'a NativeClient,
    runtime: tokio::runtime::Runtime,
    owner: Arc<Owner>,
    stage: Cell<Stage>,
    creating: bool,
    video: bool,
    subscribe: Cell<bool>,
    switch: Cell<Option<AvChange>>,
    audio: Option<CallAudioMedia>,
    camera: Option<Arc<call_video::Camera>>,
    watch_binding: Cell<Option<(u32, bool)>>,
    poll_cutoff: Cell<Instant>,
    invite_deadline: Cell<Option<Instant>>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct AvChange {
    mic: (u32, bool),
    camera_enabled: bool,
    camera_intent: Option<call_video::CameraIntent>,
}

impl AvChange {
    fn current(audio: &CallAudioMedia, camera: Option<&call_video::Camera>) -> Self {
        let (camera_intent, camera_open) =
            camera.map_or((None, false), |camera| camera.av_snapshot());
        Self {
            mic: audio.capture_binding(),
            camera_enabled: camera_intent.map_or(camera_open, |intent| intent.enabled),
            camera_intent,
        }
    }
}

impl PersonalTransport for Host<'_> {
    fn call_rpc(
        &self,
        state: &mut AccountState,
        route: CallHostRoute,
        request: &[u8],
    ) -> Result<Vec<u8>> {
        let switch = self.switch.get();
        let stage = self.stage.get();
        let invite_deadline = self.invite_deadline.get();
        let action = if stage == Stage::Joined
            && self.video
            && self.subscribe.get()
            && transfer_is(route, request, CallOperation::Subscribe)?
        {
            Some(Action::Subscribe)
        } else {
            admit(
                stage,
                route,
                self.creating,
                switch.is_some() && transfer_is(route, request, CallOperation::SwitchAv)?,
                stage == Stage::Teardown && is_teardown_request(route, request)?,
                invite_deadline.is_some(),
            )
        }
        .context("Unexpected iOS conference action")?;
        let owner = self.owner.clone();
        let audio = self.audio.clone();
        let camera = self.camera.clone();
        let before = move || {
            let allowed = if action == Action::Exit {
                owner.current()
            } else {
                owner.progressing() && owner.shared.audio_open.load(Ordering::Acquire)
            };
            if !allowed
                || (action == Action::Switch
                    && audio
                        .as_ref()
                        .map(|audio| AvChange::current(audio, camera.as_deref()))
                        != switch)
                || (action == Action::InviteMembers
                    && !invite_deadline.is_some_and(|deadline| Instant::now() < deadline))
            {
                return Err(CallRpcNotSubmitted.into());
            }
            if action == Action::Exit {
                owner
                    .shared
                    .terminal_handoff(if route == CallHostRoute::Cancel {
                        TerminalAction::Cancel
                    } else {
                        TerminalAction::Exit
                    });
            }
            if matches!(
                action,
                Action::Join
                    | Action::Create
                    | Action::Exit
                    | Action::Switch
                    | Action::InviteMembers
                    | Action::Subscribe
            ) {
                owner.shared.mutation.store(true, Ordering::Release);
            }
            Ok(())
        };
        self.stage.set(match action {
            Action::Authenticate => Stage::AuthSent,
            Action::Join | Action::Create => Stage::EntrySpent,
            Action::Exit => Stage::ExitSpent,
            _ => stage,
        });
        let response = if action == Action::Poll {
            let owner = self.owner.clone();
            let audio = self.audio.clone();
            let camera = self.camera.clone();
            let previous = self.watch_binding.get();
            let cutoff = self.poll_cutoff.get();
            self.runtime.block_on(self.client.call_live_sync_guarded(
                request.to_vec(),
                before,
                async move {
                    while Instant::now() < cutoff
                        && owner.progressing()
                        && owner.shared.audio_open.load(Ordering::Acquire)
                        && previous == audio.as_ref().map(CallAudioMedia::capture_binding)
                        && camera.as_ref().is_none_or(|camera| camera.next().is_none())
                        && owner
                            .shared
                            .invite_queue
                            .lock()
                            .is_ok_and(|queue| queue.queued.is_none())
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
                && state.uin == latest.uin,
            "Conference authority changed"
        );
        *state = latest;
        Ok(response)
    }
}

fn clock_us() -> Result<u64> {
    Ok(u64::try_from(
        SystemTime::now().duration_since(UNIX_EPOCH)?.as_micros(),
    )?)
}

pub(super) fn run(
    owner: Arc<Owner>,
    client: &NativeClient,
    mut state: AccountState,
    entry: Entry,
    generation: u64,
    rules: RelayRules,
) -> Result<Phase> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    if rules.uses_restored_phone_session() {
        require_phone_call_policy(&state, CallHostRoute::AppAuth)?;
    }
    let mut host = Host {
        client,
        runtime,
        owner: owner.clone(),
        stage: Cell::new(Stage::Fresh),
        creating: matches!(&entry, Entry::Create { .. }),
        video: entry.video(),
        subscribe: Cell::new(false),
        switch: Cell::new(None),
        audio: None,
        camera: None,
        watch_binding: Cell::new(None),
        poll_cutoff: Cell::new(Instant::now()),
        invite_deadline: Cell::new(None),
    };
    let group = entry.group().to_owned();
    let authority = app_authority(&state, generation);
    let mut tasks = Tasks(u32::from_be_bytes(crypto::random::<4>()?) & 0x3fff_ffff);
    let (mut parameters, advertisement) = if host.video {
        (
            independent_video_parameters(true)?,
            VoiceOffer::from_owned_random_video(
                state.device.client_version,
                crypto::random::<32>()?,
                VideoOfferOptions {
                    video_flags: 100,
                    ..VideoOfferOptions::default()
                },
            )?,
        )
    } else {
        (
            independent_voice_parameters()?,
            VoiceOffer::from_owned_random(state.device.client_version, crypto::random::<32>()?)?,
        )
    };
    parameters.apply_offer(&advertisement);
    let mut session = ConferenceSession::authenticate(
        &host,
        &mut state,
        authority,
        tasks.next()?.host,
        crypto::random::<32>()?,
        parameters,
    )?;
    let (entered, allocated) = match entry {
        Entry::Join { offer, .. } => {
            let context = offer.context;
            ensure!(context.callee_username == state.own_username);
            let entered = session.join(
                &host,
                &mut state,
                authority,
                ConferenceTarget {
                    group_id: &context.group_id,
                    cloud_group_id: &context.context_id,
                    join_id: clock_us()? / 1_000,
                },
                tasks.next()?,
            );
            // A reply for a different room cannot authorize media or an Exit.
            (
                entered,
                session.matches_room(context.room_id, context.room_key),
            )
        }
        Entry::Create {
            group, invitees, ..
        } => {
            validate_recipients(&host, &state.own_username, &group, &invitees)?;
            let entered = session.create(
                &host,
                &mut state,
                authority,
                ConferenceCreateTarget {
                    group_id: &group,
                    invitees: &invitees,
                    invite_id: clock_us()? / 1_000,
                },
                tasks.next()?,
            );
            if let Some(receipt) = session.creation_response() {
                if let Ok(mut record) = owner.shared.invitations.lock() {
                    *record = Some(invitation_summary(
                        &invitees,
                        &receipt.invite_results,
                        receipt
                            .verification_url
                            .as_ref()
                            .is_some_and(|value| !value.is_empty()),
                    ));
                }
            }
            (entered, session.has_room())
        }
    };
    if !allocated {
        return Ok(if owner.shared.mutation.load(Ordering::Acquire) {
            Phase::Unconfirmed
        } else {
            Phase::NotSubmitted
        });
    }
    host.stage.set(Stage::Joined);
    let enter_media = entered.is_ok() && owner.progressing();
    owner.joined.store(true, Ordering::Release);
    let phase = if enter_media {
        owner.shared.publish_roster(RosterView::conference(
            session.members(),
            &state.own_username,
        ));
        if host.creating {
            owner.shared.publish(Phase::Ringing);
        }
        run_joined(
            &mut host,
            &mut state,
            authority,
            &mut session,
            &mut tasks,
            generation,
            rules,
            &group,
        )
        .unwrap_or(Phase::RelayUnavailable)
    } else if entered.is_err() {
        Phase::RelayUnavailable
    } else {
        Phase::Ended
    };
    owner.shared.silence();
    owner.shared.publish(Phase::Ending);
    host.stage.set(Stage::Teardown);
    if !owner.current() {
        return Ok(Phase::Unconfirmed);
    }
    let result = session.exit(&host, &mut state, authority, tasks.next()?);
    // It may instead have verified the member already departed, without an RPC.
    owner.shared.finish_terminal(None, result.is_ok());
    if result.is_err() {
        return Ok(Phase::Unconfirmed);
    }
    Ok(phase)
}

fn validate_recipients(
    host: &Host<'_>,
    account: &str,
    group: &str,
    invitees: &[String],
) -> Result<()> {
    ensure!(
        valid_targets(account, group, invitees) && host.owner.progressing(),
        "Invalid conference selection"
    );
    let owner = host.owner.clone();
    let roster = host
        .runtime
        .block_on(host.client.lookup_room_guarded(group, 0, move || {
            ensure!(owner.progressing(), "Conference roster scope ended");
            Ok(())
        }))?;
    ensure!(
        host.owner.progressing()
            && crate::native_session::members_confirmed(&roster, group, account, invitees, None),
        "Conference membership changed"
    );
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn run_joined(
    host: &mut Host<'_>,
    state: &mut AccountState,
    authority: AppAuthority,
    session: &mut ConferenceSession,
    tasks: &mut Tasks,
    generation: u64,
    rules: RelayRules,
    group: &str,
) -> Result<Phase> {
    let owner = host.owner.clone();
    let cutoff = Instant::now() + Duration::from_secs(20);
    host.poll_cutoff.set(cutoff);
    while !(session.own_membership_ready()
        && session.media_profile().is_ok_and(|profile| profile[0] != 0))
    {
        if !owner.progressing() || !session.has_room() {
            return Ok(Phase::Ended);
        }
        ensure!(Instant::now() < cutoff, "Conference negotiation expired");
        poll(session, host, state, authority, tasks)?;
    }
    if !owner.progressing() {
        return Ok(Phase::Ended);
    }
    if !owner.progressing() || !session.has_room() || !session.own_membership_ready() {
        return Ok(Phase::Ended);
    }
    let (connection, udp, endpoint) = owner
        .shared
        .authorize_relay(&rules, &session.relay_candidates()?)?;
    let selected = session.take_media(connection, udp)?;
    ensure!(selected.endpoint == endpoint);
    owner.shared.publish_roster(RosterView::conference(
        session.members(),
        &state.own_username,
    ));
    let profile = session.media_profile()?;
    let grouping = (profile[1] >> 8) as u8;
    let expected = (
        selected.own_member,
        selected.connection_id,
        selected.merge_mode,
        selected.media_key.clone(),
    );
    let (port, audio, capture) = call_audio::duplex(owner.shared.audio_open.clone());
    host.audio = Some(audio.clone());
    // Use the same bounded native encoder bridge as direct calls. This port
    // carries local video only; conference receive tracks have separate ports.
    let (camera_port, camera_ingress, video_tx) = if host.video {
        let (port, ingress, stream) = call_video::duplex(
            selected.own_member,
            owner.shared.audio_open.clone(),
            session.video_dec_cap_mask(),
        );
        host.camera = ingress.camera().cloned();
        (Some(port), Some(ingress), stream)
    } else {
        (None, None, None)
    };
    // The shared Join profile advertises microphone capability. Publish muted
    // before making a capture port available, and require verified AV for TX.
    let mut av_time = 0;
    let mut binding = audio.capture_binding();
    switch_av(
        session,
        host,
        state,
        authority,
        tasks,
        &mut av_time,
        AvChange::current(&audio, host.camera.as_deref()),
    )?;
    let allowed_tx = Arc::new(AtomicU32::new(0));
    let output = Arc::new(Mutex::new(Mix::new()?));
    let roster = Arc::new(Mutex::new(ConferenceRoster {
        revision: 0,
        members: session.members(),
    }));
    let video = host
        .video
        .then(|| Arc::new(XMConferenceVideo::new(owner.shared.audio_open.clone())));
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
            .map_err(|_| anyhow::anyhow!("Audio unavailable"))? = Some(port);
        *gate = Some(audio.clone());
        *owner
            .shared
            .conference_video
            .lock()
            .map_err(|_| anyhow::anyhow!("Conference video unavailable"))? = video.clone();
        *owner
            .shared
            .camera
            .lock()
            .map_err(|_| anyhow::anyhow!("Camera unavailable"))? = host.camera.clone();
        *owner
            .shared
            .video
            .lock()
            .map_err(|_| anyhow::anyhow!("Camera unavailable"))? = camera_port;
    }
    let media = Media {
        base: VoiceMedia {
            owner: owner.clone(),
            endpoint,
            audio: audio.clone(),
            video: camera_ingress,
        },
        output: output.clone(),
        allowed_tx: allowed_tx.clone(),
        video: video.clone(),
    };
    let epoch = MediaEpoch {
        account_generation: generation,
        logout_epoch: 0,
        call_generation: 1,
        key_generation: 1,
    };
    let media_roster = roster.clone();
    let media_owner = owner.clone();
    let video_enabled = host.video;
    let worker = thread::Builder::new()
        .name("xiaomei-conference-audio".into())
        .spawn(move || {
            let start = Instant::now();
            let result = thread::scope(|scope| {
                let playout = scope.spawn(|| render(&media.base, &media.output, start));
                let result = run_conference_media_with_video(
                    &media,
                    selected,
                    &media_roster,
                    &media_owner.shared.stop,
                    ConferenceMediaOptions {
                        epoch,
                        multi_speaker: false,
                        transmit_grouping: Some(grouping),
                        video_enabled,
                    },
                    Some(capture),
                    video_tx,
                );
                media_owner
                    .shared
                    .audio_open
                    .store(false, Ordering::Release);
                if let Some(video) = &media.video {
                    video.close();
                }
                let _ = playout.join();
                result
            });
            result.failure.is_none()
        })?;
    let cutoff = Instant::now() + Duration::from_secs(20 * 60);
    let waiting_deadline = Instant::now() + Duration::from_secs(55);
    let mut seen_remote = false;
    let mut no_answer = false;
    let mut last_invite = clock_us()? / 1_000;
    let mut subscribed = Subscription::default();
    let control = (|| -> Result<()> {
        while owner.progressing()
            && owner.shared.audio_open.load(Ordering::Acquire)
            && session.own_membership_ready()
            && Instant::now() < cutoff
        {
            if host.creating && !seen_remote {
                seen_remote = session
                    .members()
                    .iter()
                    .any(|m| m.member_id != expected.0 && m.status == 1)
                    || owner.shared.phase() == Phase::Ready;
                if !seen_remote && Instant::now() >= waiting_deadline {
                    no_answer = true;
                    break;
                }
            }
            host.poll_cutoff.set(if host.creating && !seen_remote {
                waiting_deadline
            } else {
                cutoff
            });
            let wanted = AvChange::current(&audio, host.camera.as_deref());
            let mic_changed = wanted.mic != binding;
            if mic_changed || wanted.camera_intent.is_some() {
                if mic_changed {
                    allowed_tx.store(0, Ordering::Release);
                }
                let result =
                    switch_av(session, host, state, authority, tasks, &mut av_time, wanted);
                // Only supersede a request proven unsubmitted. Never replay
                // an AV change with an uncertain service response.
                if result
                    .as_ref()
                    .err()
                    .is_some_and(|error| error.is::<CallRpcNotSubmitted>())
                    && wanted != AvChange::current(&audio, host.camera.as_deref())
                {
                    continue;
                }
                if let (Some(camera), Some(intent)) = (&host.camera, wanted.camera_intent) {
                    camera.complete(intent, result.is_ok());
                }
                if mic_changed {
                    result?;
                    binding = wanted.mic;
                    if binding.1 && binding == audio.capture_binding() {
                        allowed_tx.store(binding.0, Ordering::Release);
                    }
                }
                continue;
            }
            let pending_invite = owner
                .shared
                .invite_queue
                .lock()
                .ok()
                .and_then(|mut queue| queue.begin());
            if let Some(command) = pending_invite {
                process_invite(
                    host,
                    state,
                    authority,
                    session,
                    tasks,
                    group,
                    command,
                    &mut last_invite,
                );
                continue;
            }
            if let Some(video) = &video {
                video.sync_choices(&conference_video::desired(session.members(), expected.0));
                subscribed.update(video, |targets, timestamp| {
                    let task = tasks.next()?;
                    host.subscribe.set(true);
                    let reply =
                        session.subscribe_video(host, state, authority, targets, timestamp, task);
                    host.subscribe.set(false);
                    reply
                });
            }
            host.watch_binding.set(Some(binding));
            poll(session, host, state, authority, tasks)?;
            if !session.own_membership_ready() || !owner.progressing() {
                break;
            }
            let current = session.take_media(connection, udp)?;
            ensure!(
                session.media_profile()?[..2] == profile[..2]
                    && current.endpoint == endpoint
                    && (
                        current.own_member,
                        current.connection_id,
                        current.merge_mode,
                        current.media_key
                    ) == expected,
                "Conference relay or transmit profile changed"
            );
            if let Some(camera) = &host.camera {
                camera.retain_codec(session.video_dec_cap_mask());
            }
            let members = session.members();
            if let Some(video) = &video {
                video.sync_choices(&conference_video::desired(members.clone(), expected.0));
            }
            let mut snapshot = roster
                .lock()
                .map_err(|_| anyhow::anyhow!("Conference roster unavailable"))?;
            if snapshot.members != members {
                owner
                    .shared
                    .publish_roster(RosterView::conference(members.clone(), &state.own_username));
                snapshot.revision = snapshot
                    .revision
                    .checked_add(1)
                    .context("Conference roster exhausted")?;
                snapshot.members = members;
            }
        }
        Ok(())
    })();
    owner.shared.silence();
    let media_ok = worker.join().unwrap_or(false);
    if control.is_err() && !owner.shared.stop.load(Ordering::Acquire) {
        return Ok(Phase::RelayUnavailable);
    }
    if no_answer && !owner.shared.stop.load(Ordering::Acquire) {
        return Ok(Phase::NoAnswer);
    }
    Ok(if media_ok || owner.shared.stop.load(Ordering::Acquire) {
        Phase::Ended
    } else {
        Phase::RelayUnavailable
    })
}

#[derive(Default)]
struct Subscription {
    attempted: conference_video::Watch,
    timestamp: u64,
}

impl Subscription {
    fn update(
        &mut self,
        video: &XMConferenceVideo,
        send: impl FnOnce(&[(u32, u32)], u64) -> Result<()>,
    ) {
        let Some(wanted) = video.watch() else {
            return;
        };
        if wanted == self.attempted {
            return;
        }
        let Ok(now) = clock_us() else {
            return;
        };
        let Some(timestamp) = self.timestamp.checked_add(1) else {
            return;
        };
        self.timestamp = timestamp.max(now);
        // Send exactly one update for this viewing intent. A failure does not
        // admit the stream or automatically replay the same request.
        self.attempted = wanted;
        let target = self
            .attempted
            .member
            .as_ref()
            .map(|(id, _)| (u32::from(*id), 640));
        let accepted = send(target.as_slice(), self.timestamp).is_ok();
        video.finish_watch(&self.attempted, accepted);
    }
}

fn poll(
    session: &mut ConferenceSession,
    host: &Host<'_>,
    state: &mut AccountState,
    authority: AppAuthority,
    tasks: &mut Tasks,
) -> Result<()> {
    let started = Instant::now();
    match session.poll(host, state, authority, tasks.next()?) {
        Ok(_) => {
            if let Some(delay) = Duration::from_millis(120).checked_sub(started.elapsed()) {
                thread::sleep(delay);
            }
            Ok(())
        }
        Err(error) if error.is::<CallLiveSyncInterrupted>() => Ok(()),
        Err(error) => Err(error),
    }
}

#[allow(clippy::too_many_arguments)]
fn process_invite(
    host: &Host<'_>,
    state: &mut AccountState,
    authority: AppAuthority,
    session: &mut ConferenceSession,
    tasks: &mut Tasks,
    group: &str,
    command: InviteCommand,
    last: &mut u64,
) {
    let InviteCommand {
        id,
        members,
        deadline,
    } = command;
    let owner = &host.owner;
    let prepared = (|| -> Result<TaskIds> {
        ensure!(
            owner.progressing()
                && owner.shared.phase() == Phase::Ready
                && Instant::now() < deadline
                && session.own_membership_ready()
        );
        let current = session.members();
        ensure!(
            !current.iter().any(|member| matches!(member.status, 1..=3)
                && members
                    .iter()
                    .any(|id| id.eq_ignore_ascii_case(&member.username))),
            "Recipient already in conference"
        );
        validate_recipients(host, &state.own_username, group, &members)?;
        ensure!(Instant::now() < deadline && owner.progressing());
        *last = last
            .checked_add(1)
            .context("Conference invitation clock exhausted")?
            .max(clock_us()? / 1_000);
        tasks.next()
    })();
    let (status, summary) = match prepared {
        Ok(task) => {
            if let Ok(mut queue) = owner.shared.invite_queue.lock() {
                queue
                    .attempted
                    .extend(members.iter().map(|id| id.to_ascii_lowercase()));
            } else {
                return;
            }
            host.invite_deadline.set(Some(deadline));
            let result = session.invite(host, state, authority, &members, *last, task);
            host.invite_deadline.set(None);
            match result {
                Ok(response) => (
                    "reported",
                    Some(invitation_summary(
                        &members,
                        &response.invite_results,
                        response
                            .verification_url
                            .as_ref()
                            .is_some_and(|value| !value.is_empty()),
                    )),
                ),
                Err(error) if error.is::<CallRpcNotSubmitted>() => ("not_submitted", None),
                Err(_) => ("unconfirmed", None),
            }
        }
        Err(_) => ("not_submitted", None),
    };
    if let Ok(mut queue) = owner.shared.invite_queue.lock() {
        queue.finish(id, status, summary);
    }
}

fn switch_av(
    session: &mut ConferenceSession,
    host: &Host<'_>,
    state: &mut AccountState,
    authority: AppAuthority,
    tasks: &mut Tasks,
    last: &mut u64,
    change: AvChange,
) -> Result<()> {
    *last = last
        .checked_add(1)
        .context("Conference AV clock exhausted")?
        .max(clock_us()?);
    let task = tasks.next()?;
    host.switch.set(Some(change));
    let result = session.set_av(
        host,
        state,
        authority,
        change.mic.1,
        change.camera_enabled,
        *last,
        task,
    );
    host.switch.set(None);
    result
}

struct Mix {
    mixer: PcmMixer,
    tracks: BTreeMap<u16, u32>,
}

impl Mix {
    fn new() -> Result<Self> {
        Ok(Self {
            mixer: PcmMixer::new(AudioFormat::new(SAMPLE_RATE, 1, 20)?, 64, 16, 0)?,
            tracks: BTreeMap::new(),
        })
    }
    fn update(&mut self, tracks: Vec<ConferenceReceiveTrack>) -> Result<()> {
        let next = tracks
            .into_iter()
            .take(64)
            .map(|track| (track.member, track.generation))
            .collect::<BTreeMap<_, _>>();
        for &member in self
            .tracks
            .keys()
            .filter(|member| !next.contains_key(member))
        {
            self.mixer.remove_track(u32::from(member));
        }
        for (&member, &generation) in &next {
            self.mixer
                .add_track(u32::from(member), u64::from(generation))?;
        }
        self.tracks = next;
        Ok(())
    }
    fn push(&mut self, member: u16, generation: u32, frame: DecodedAudio) {
        if self.tracks.get(&member) == Some(&generation) {
            let _ = self.mixer.push(
                u32::from(member),
                AudioFrame {
                    generation: u64::from(generation),
                    sequence: frame.sequence,
                    timestamp: frame.sample_offset,
                    samples: frame.samples,
                },
            );
        }
    }
}

fn render(media: &VoiceMedia, mix: &Mutex<Mix>, started: Instant) {
    let mut previous = None;
    while media.current() {
        if let Some(elapsed) = started.elapsed().checked_sub(Duration::from_millis(120)) {
            let offset = (elapsed.as_millis() as u64 / 20) * FRAME_SAMPLES as u64;
            if previous != Some(offset) {
                if let Ok(mut mix) = mix.lock() {
                    if let Ok(frame) = mix.mixer.render(offset) {
                        if !frame.contributing_tracks.is_empty() {
                            media.audio.receive(offset, &frame.samples);
                        }
                    }
                }
                previous = Some(offset);
            }
        }
        thread::sleep(Duration::from_millis(10));
    }
}

struct Media {
    base: VoiceMedia,
    output: Arc<Mutex<Mix>>,
    allowed_tx: Arc<AtomicU32>,
    video: Option<Arc<XMConferenceVideo>>,
}

fn mic_permitted(audio: &CallAudioMedia, allowed: &AtomicU32, generation: u32) -> bool {
    audio.capture_binding() == (generation, true) && allowed.load(Ordering::Acquire) == generation
}

impl DirectMediaHost for Media {
    type Frame = CaptureFrame;
    fn current(&self) -> bool {
        self.base.current()
    }
    fn generation(&self) -> u32 {
        self.base.generation()
    }
    fn frame_current(&self, frame: &Self::Frame) -> bool {
        self.allowed_tx.load(Ordering::Acquire) == frame.generation()
            && self.base.frame_current(frame)
    }
    fn connected(&self) -> Result<()> {
        self.base.connected()
    }
    fn receive_pcm(&self, _: &[i16]) -> Result<()> {
        Ok(())
    }
    fn record(&self, _: MediaMetric, _: u64) {}
    fn video_generation(&self) -> u32 {
        self.base.video_generation()
    }
    fn outgoing_video_orientation(&self) -> u8 {
        self.base.outgoing_video_orientation()
    }
    fn watches_video(&self, member: u16) -> bool {
        self.current()
            && self
                .video
                .as_ref()
                .is_some_and(|video| video.watches_video(member))
    }
    fn on_peer_keyframe_requested(&self) {
        self.base.on_peer_keyframe_requested();
    }
    fn submit_video(
        &self,
        socket: &UdpSocket,
        endpoint: SocketAddr,
        packet: &[u8],
        generation: u32,
    ) -> Result<bool> {
        self.base.submit_video(socket, endpoint, packet, generation)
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
        ensure!(
            frames.is_empty(),
            "Conference audio requires generation proof"
        );
        self.base.submit(socket, endpoint, packet, frames)
    }
}

impl ConferenceMediaHost for Media {
    fn receive_member_video(
        &self,
        identity: &str,
        generation: u32,
        frame: ReassembledVideoFrame,
    ) -> Result<()> {
        if let Some(video) = self.video.as_ref().filter(|_| self.current()) {
            video.push(identity, generation, frame);
        }
        Ok(())
    }
    fn receive_tracks(&self, tracks: Vec<ConferenceReceiveTrack>) -> Result<()> {
        self.output
            .lock()
            .map_err(|_| anyhow::anyhow!("Conference mixer unavailable"))?
            .update(tracks)
    }
    fn receive_track_pcm(&self, member: u16, generation: u32, frame: DecodedAudio) -> Result<()> {
        self.output
            .lock()
            .map_err(|_| anyhow::anyhow!("Conference mixer unavailable"))?
            .push(member, generation, frame);
        Ok(())
    }
    fn submit_generation(
        &self,
        socket: &UdpSocket,
        endpoint: SocketAddr,
        packet: &[u8],
        frames: &[&Self::Frame],
        generation: u32,
    ) -> Result<bool> {
        ensure!(endpoint == self.base.endpoint);
        Ok(self
            .base
            .audio
            .submit(
                frames,
                || self.current() && mic_permitted(&self.base.audio, &self.allowed_tx, generation),
                || {
                    ensure!(socket.send_to(packet, endpoint)? == packet.len());
                    Ok(())
                },
            )?
            .is_some())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ios_call_roster_preserves_only_admitted_members_and_known_av_status() {
        use wechat_calls::session::ConferenceMember;
        let member = |member_id, username: &str, status, microphone_enabled, camera_enabled| {
            ConferenceMember {
                member_id,
                username: username.into(),
                status,
                microphone_enabled,
                camera_enabled,
            }
        };
        let view = RosterView::conference(
            vec![
                member(1, "owner", 1, Some(true), None),
                member(2, "joined", 1, Some(false), None),
                member(3, "invited", 2, Some(true), Some(true)),
                member(4, "departed", 4, Some(true), Some(true)),
                member(5, "\u{202e}unsafe", 1, Some(true), None),
            ],
            "owner",
        );
        let json = serde_json::to_value(view).unwrap();
        assert_eq!(
            json["groupMembers"],
            serde_json::json!([
                {"memberId":2,"contactId":"joined","membership":"joined","microphoneEnabled":false,"cameraEnabled":null},
                {"memberId":3,"contactId":"invited","membership":"invited","microphoneEnabled":null,"cameraEnabled":null},
            ])
        );
        assert!(json["peerMicrophoneMuted"].is_null());
    }

    #[test]
    fn ios_group_camera_av_uses_current_mic_and_never_reopens_a_revoked_encoder() {
        let active = Arc::new(AtomicBool::new(true));
        let (audio_port, audio, _) = call_audio::duplex(active.clone());
        let (camera_port, ingress, stream) = call_video::duplex(1, active, 0x1000);
        assert!(stream.is_some());
        let camera = ingress.camera().unwrap();
        let current = || AvChange::current(&audio, Some(camera));
        let request = |enabled| unsafe {
            call_video::xm_call_video_camera_request(&*camera_port, enabled, 1, 0)
        };
        assert!(!current().camera_enabled && !current().mic.1);
        assert_eq!(request(1), 1);
        let first = current();
        assert!(
            first.camera_enabled && !first.mic.1,
            "only the audio port can authorize the microphone"
        );
        assert_eq!(camera.generation(), 0);
        assert_eq!(
            unsafe { call_audio::xm_call_audio_set_muted(&*audio_port, 0) },
            1
        );
        assert!(current().mic.1 && current() != first);
        assert_eq!(request(0), 1);
        camera.complete(first.camera_intent.unwrap(), true);
        assert_eq!(
            camera.generation(),
            0,
            "a late camera-on reply cannot reverse local off"
        );
        camera.complete(current().camera_intent.unwrap(), true);
        assert!(current().camera_intent.is_none());
        assert_eq!(request(1), 1);
        camera.complete(current().camera_intent.unwrap(), true);
        let generation = camera.generation();
        assert_ne!(generation, 0);
        assert_eq!(
            unsafe { call_audio::xm_call_audio_set_muted(&*audio_port, 1) },
            1
        );
        assert!(current().camera_enabled && !current().mic.1);
        camera.retain_codec(0);
        assert_eq!(camera.generation(), 0);
        let disable = current().camera_intent.unwrap();
        assert!(!disable.enabled);
        assert!(camera
            .handoff::<()>(generation, || panic!("revoked camera reached network"))
            .unwrap()
            .is_none());
        camera.complete(disable, true);
        assert!(current().camera_intent.is_none());
        camera.retain_codec(0x1000);
        assert_eq!(
            request(1),
            0,
            "codec withdrawal requires a new call and new local intent"
        );
    }

    #[test]
    fn ios_group_video_subscriptions_only_publish_verified_selection_without_replaying_errors() {
        let owner = Arc::new(AtomicBool::new(true));
        let video = XMConferenceVideo::new(owner);
        let mut subs = Subscription::default();
        let mut calls = 0;
        video.sync_choices(&conference_video::Sources::from([
            (2, "member".into()),
            (3, "another".into()),
        ]));
        subs.update(&video, |_, _| {
            panic!("roster browsing triggered a subscription")
        });
        let grid = video.handle();
        let mut tickets = [0; 9];
        unsafe {
            assert_eq!(
                conference_video::xm_conference_video_tracks(&*grid, tickets.as_mut_ptr(), 9),
                2
            );
            assert_eq!(
                conference_video::xm_conference_video_set_watching(&*grid, tickets[0]),
                1
            );
            assert!(conference_video::xm_conference_video_port(&*grid, tickets[0]).is_null());
        }
        subs.update(&video, |targets, _| {
            calls += 1;
            assert_eq!(targets, [(2, 640)]);
            anyhow::bail!("synthetic unconfirmed outcome")
        });
        subs.update(&video, |_, _| panic!("unconfirmed request was replayed"));
        unsafe {
            assert_eq!(conference_video::xm_conference_video_failed(&*grid), 1);
            assert!(conference_video::xm_conference_video_port(&*grid, tickets[0]).is_null());
            assert_eq!(
                conference_video::xm_conference_video_set_watching(&*grid, tickets[1]),
                1
            );
        }
        subs.update(&video, |targets, _| {
            calls += 1;
            assert_eq!(targets, [(3, 640)]);
            Ok(())
        });
        assert!(video.watches_video(3));
        assert!(!video.watches_video(2));
        unsafe {
            assert_eq!(
                conference_video::xm_conference_video_set_watching(&*grid, 0),
                1
            );
        }
        assert!(!video.watches_video(3));
        subs.update(&video, |targets, _| {
            calls += 1;
            assert!(targets.is_empty());
            Ok(())
        });
        subs.update(&video, |_, _| panic!("pause was replayed"));
        assert_eq!(calls, 3);
    }

    #[test]
    fn ios_conference_only_admits_single_room_entry_and_leave() {
        use CallHostRoute::*;
        assert!(
            admit(Stage::Fresh, AppAuth, false, false, false, false) == Some(Action::Authenticate)
        );
        assert!(admit(Stage::Fresh, ConferenceJoin, false, false, false, false).is_none());
        assert!(
            admit(Stage::AuthSent, ConferenceJoin, false, false, false, false)
                == Some(Action::Join)
        );
        assert!(admit(Stage::AuthSent, ConferenceJoin, true, false, false, false).is_none());
        assert!(admit(Stage::AuthSent, Invite, true, false, false, false) == Some(Action::Create));
        assert!(admit(Stage::AuthSent, Invite, false, false, false, false).is_none());
        assert!(admit(
            Stage::EntrySpent,
            ConferenceJoin,
            false,
            false,
            false,
            false
        )
        .is_none());
        assert!(admit(Stage::EntrySpent, Invite, true, false, false, false).is_none());
        assert!(admit(Stage::EntrySpent, Transfer, false, false, true, false).is_none());
        assert!(admit(Stage::Joined, LiveSync, false, false, false, false) == Some(Action::Poll));
        assert!(admit(Stage::Joined, Transfer, false, true, false, false) == Some(Action::Switch));
        assert!(admit(Stage::Joined, Transfer, false, false, true, false).is_none());
        assert!(admit(Stage::Joined, Cancel, true, false, false, false).is_none());
        assert!(admit(
            Stage::Joined,
            ConferenceAddMembers,
            false,
            false,
            false,
            false
        )
        .is_none());
        assert!(admit(Stage::Teardown, Transfer, false, false, true, false) == Some(Action::Exit));
        assert!(admit(Stage::Teardown, Cancel, true, false, false, false) == Some(Action::Exit));
        assert!(admit(Stage::Teardown, Cancel, false, false, false, false).is_none());
        assert!(admit(Stage::ExitSpent, Transfer, false, false, true, false).is_none());
        assert!(admit(Stage::ExitSpent, Cancel, true, false, false, false).is_none());
    }

    #[test]
    fn ios_conference_create_validates_targets_and_keeps_receipt_distinct_from_attendance() {
        let group = "room@chatroom";
        let ids = ["member_a", "member_b", "member_c"].map(str::to_owned);
        assert!(valid_targets("self", group, &ids));
        for invalid in [
            vec!["Self".into()],
            vec!["member_a".into(), "MEMBER_a".into()],
            vec![],
        ] {
            assert!(!valid_targets("self", group, &invalid));
        }
        assert!(!valid_targets("self", "some_peer", &ids));
        let roster = wechat_protocol::wire::RoomRoster {
            room_id: group.into(),
            version: 0,
            members: vec![],
            full_member_ids: Some(vec!["self".into(), ids[0].clone(), ids[1].clone()]),
            owner: None,
            administrator_ids: None,
        };
        assert!(crate::native_session::members_confirmed(
            &roster,
            group,
            "self",
            &ids[..2],
            None
        ));
        assert!(!crate::native_session::members_confirmed(
            &roster, group, "self", &ids, None
        ));
        let receipt = |name: &str, code: u32| InvitationResult {
            contact_id: name.into(),
            service_code: Some(code),
            unknown_fields: vec![],
        };
        let result = invitation_summary(
            &ids,
            &[
                receipt("member_a", 0),
                receipt("member_b", 1),
                receipt("other", 0),
            ],
            false,
        );
        assert_eq!(
            (result.submitted, result.rejected, result.unknown),
            (1, 1, 1)
        );
        let result = invitation_summary(
            &ids[..1],
            &[receipt("member_a", 0), receipt("member_a", 1)],
            true,
        );
        assert_eq!(
            (result.submitted, result.rejected, result.unknown),
            (0, 0, 1)
        );
        assert!(result.verification_required);
    }

    #[test]
    fn ios_conference_more_invites_never_repeat_targets_or_an_uncertain_submission() {
        assert!(
            admit(
                Stage::Joined,
                CallHostRoute::ConferenceAddMembers,
                false,
                false,
                false,
                true
            ) == Some(Action::InviteMembers)
        );
        assert!(admit(
            Stage::Teardown,
            CallHostRoute::ConferenceAddMembers,
            true,
            false,
            false,
            true
        )
        .is_none());
        let entry = Entry::Create {
            group: "room@chatroom".into(),
            invitees: vec!["member_a".into()],
            video: false,
        };
        let mut queue = entry.invite_queue();
        assert!(!queue.enqueue("one".into(), vec!["MEMBER_A".into()]));
        assert!(queue.enqueue("one".into(), vec!["member_b".into()]));
        assert!(!queue.enqueue("two".into(), vec!["member_c".into()]));
        let command = queue.begin().unwrap();
        assert_eq!(command.id, "one");
        assert!(command.deadline > Instant::now());
        queue.attempted.extend(command.members);
        queue.finish(command.id, "reported", None);
        assert!(!queue.enqueue("one".into(), vec!["member_c".into()]));
        assert!(!queue.enqueue("two".into(), vec!["MEMBER_B".into()]));
        assert!(queue.enqueue("two".into(), vec!["member_c".into()]));
        let command = queue.begin().unwrap();
        queue.finish(command.id, "unconfirmed", None);
        assert!(!queue.enqueue("three".into(), vec!["member_d".into()]));
    }

    #[test]
    fn ios_conference_mixes_only_current_members_and_fences_local_microphone() {
        let mut mix = Mix::new().unwrap();
        let track = |member, generation| ConferenceReceiveTrack { member, generation };
        let pcm = |sample_offset, value| DecodedAudio {
            sample_offset,
            sequence: sample_offset / 320,
            samples: vec![value; FRAME_SAMPLES],
        };
        mix.update(vec![track(2, 1), track(3, 1)]).unwrap();
        mix.push(2, 1, pcm(0, 100));
        mix.push(3, 1, pcm(0, 200));
        mix.push(9, 1, pcm(0, 999));
        assert_eq!(
            mix.mixer.render(0).unwrap().samples,
            vec![300; FRAME_SAMPLES]
        );
        mix.push(2, 1, pcm(320, 100));
        mix.push(3, 1, pcm(320, 200));
        mix.update(vec![track(2, 2)]).unwrap();
        mix.push(2, 1, pcm(320, 999));
        mix.push(2, 2, pcm(320, 10));
        assert_eq!(
            mix.mixer.render(320).unwrap().samples,
            vec![10; FRAME_SAMPLES]
        );

        let (device, audio, _) = call_audio::duplex(Arc::new(AtomicBool::new(true)));
        let allowed = AtomicU32::new(0);
        assert!(!mic_permitted(&audio, &allowed, audio.generation()));
        assert_eq!(
            unsafe { call_audio::xm_call_audio_set_muted(&*device, 0) },
            1
        );
        let generation = audio.generation();
        assert!(!mic_permitted(&audio, &allowed, generation));
        allowed.store(generation, Ordering::Release);
        assert!(mic_permitted(&audio, &allowed, generation));
        assert_eq!(
            unsafe { call_audio::xm_call_audio_set_muted(&*device, 1) },
            1
        );
        assert!(!mic_permitted(&audio, &allowed, generation));
        assert_eq!(
            unsafe { call_audio::xm_call_audio_set_muted(&*device, 0) },
            1
        );
        assert!(!mic_permitted(&audio, &allowed, audio.generation()));
    }
}
