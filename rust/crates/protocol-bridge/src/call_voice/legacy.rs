//! Incoming legacy VoIP (`<voipinvitemsg>`, message type 50) voice calls.
//! Mirrors upstream `wechat-core` legacy signaling (`voipack`, `voipanswer`,
//! `voipsync`, `voipheartbeat`, `voipshutdown`) and UDP relay media
//! (`LegacyXor` / `0x97` / `0x75`, wideband SILK v3 and Opus 16 kHz).

use super::{Owner, Phase, RelayRules, RING_ANSWER, RING_REJECT, RING_TIMEOUT, RING_WAIT};
use crate::{
    call_audio::{self, CallAudioMedia, CaptureFrame, FRAME_SAMPLES, SAMPLE_RATE},
    call_signaling::call_legacy_rpc_sync,
};
use anyhow::{ensure, Context, Result};
use std::{
    collections::VecDeque,
    net::{Ipv4Addr, Ipv6Addr, SocketAddr, UdpSocket},
    sync::{
        atomic::{AtomicBool, AtomicU8, Ordering},
        mpsc::Receiver,
        Arc,
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use wechat_calls::{
    audio::{AudioDecoder, AudioEncoder, AudioFormat},
    opus::{OpusDecoder, OpusEncoder},
    playout::FramePacer,
    session::CallRpcNotSubmitted,
};
use wechat_protocol::{
    calls::{
        legacy::{
            decode_voip_ack_response, decode_voip_answer_response, decode_voip_heartbeat_response,
            decode_voip_shutdown_response, decode_voip_sync_response, encode_voip_ack_request,
            encode_voip_answer_request, encode_voip_heartbeat_request,
            encode_voip_shutdown_request, encode_voip_sync_request, is_legacy_room_closed,
            legacy_peer_supports_opus, merge_voip_sync_key, LegacyAckStatus, LegacyAnswerChoice,
            LegacyCallRoute, LegacyPeerStatus, LegacyRelayData, LegacySyncCommand,
            LegacyVoiceInvite, DEFAULT_LINUX_CAP_INFO,
        },
        legacy_media::{
            pack_legacy_audio, parse_legacy_audio, LegacyAudioCodec, LegacyEnvelopeKind,
            LegacyRelayCipher, LEGACY_DATA_TYPE_AUDIO,
        },
        relay::{
            RelayBusinessType, RelayEpoch, RelayProgress, RelayTarget, RoomInputs, TwoRttRelay,
        },
    },
    crypto,
    silk::{SilkFrameDecoder, SilkFrameEncoder},
    AccountState, NativeClient,
};

const RING_SYNC_INTERVAL: Duration = Duration::from_millis(1000);
const CONNECTED_SYNC_INTERVAL: Duration = Duration::from_millis(2000);
const HEARTBEAT_INTERVAL: Duration = Duration::from_millis(5000);
const RELAY_WAIT_TIMEOUT: Duration = Duration::from_secs(10);
const RELAY_WAIT_STEP: Duration = Duration::from_millis(250);
const RELAY_RETRANSMIT_INTERVAL: Duration = Duration::from_millis(200);
const FIRST_CHECKIN_TIMEOUT: Duration = Duration::from_secs(3);
const TOTAL_CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const PEER_IDLE_TIMEOUT: Duration = Duration::from_secs(30);
const LEGACY_SILK_BITRATE: u32 = 24_000;
/// Start sending paced silence frames when no local audio arrives for
/// 100 ms (5 slots). Brief jitter stays silent so live speech is not
/// interleaved with synthetic silence.
const SILENCE_KEEPALIVE_AFTER_SLOTS: u64 = 5;
const SILENCE_PCM_FRAME: [i16; FRAME_SAMPLES] = [0; FRAME_SAMPLES];

struct LegacyAudioTx {
    tx_codec: LegacyAudioCodec,
    opus_enc: OpusEncoder,
    silk_enc: SilkFrameEncoder,
    missing_audio_slots: u64,
    silence_active: bool,
    tx_started: bool,
    rtp_seq: u16,
    rtp_ts: u32,
}

impl LegacyAudioTx {
    fn new(format: AudioFormat, tx_codec: LegacyAudioCodec) -> Result<Self> {
        Ok(Self {
            tx_codec,
            opus_enc: OpusEncoder::new(format, 20_000)?,
            silk_enc: SilkFrameEncoder::new(LEGACY_SILK_BITRATE)?,
            missing_audio_slots: 0,
            silence_active: false,
            tx_started: false,
            rtp_seq: 1,
            rtp_ts: FRAME_SAMPLES as u32,
        })
    }

    fn reset_encoder(&mut self) -> Result<()> {
        match self.tx_codec {
            LegacyAudioCodec::Opus => self.opus_enc.reset()?,
            LegacyAudioCodec::Silk => self.silk_enc = SilkFrameEncoder::new(LEGACY_SILK_BITRATE)?,
            other => anyhow::bail!("Unsupported legacy audio codec {other:?}"),
        }
        Ok(())
    }

    fn poll_slot(
        &mut self,
        cipher: &mut LegacyRelayCipher,
        frame: Option<&[i16]>,
        allow_silence: bool,
        mut send: impl FnMut(&[u8]) -> Result<bool>,
    ) -> Result<Option<usize>> {
        if let Some(samples) = frame {
            self.missing_audio_slots = 0;
            self.silence_active = false;
            return self.encode_and_send(cipher, samples, &mut send).map(Some);
        }
        self.missing_audio_slots = self.missing_audio_slots.saturating_add(1);
        if self.missing_audio_slots <= SILENCE_KEEPALIVE_AFTER_SLOTS {
            if self.tx_started {
                self.rtp_ts = self.rtp_ts.wrapping_add(FRAME_SAMPLES as u32);
            }
            return Ok(None);
        }
        if !allow_silence {
            return Ok(None);
        }
        if !self.silence_active {
            self.reset_encoder()?;
            self.silence_active = true;
        }
        self.encode_and_send(cipher, &SILENCE_PCM_FRAME, &mut send)
            .map(Some)
    }

    fn encode_and_send(
        &mut self,
        cipher: &mut LegacyRelayCipher,
        samples: &[i16],
        send: &mut impl FnMut(&[u8]) -> Result<bool>,
    ) -> Result<usize> {
        let encoded = match self.tx_codec {
            LegacyAudioCodec::Opus => self.opus_enc.encode(samples)?,
            LegacyAudioCodec::Silk => self.silk_enc.encode_frame(samples)?,
            other => anyhow::bail!("Unsupported legacy audio codec {other:?}"),
        };
        let framed = pack_legacy_audio(self.tx_codec, self.rtp_seq, self.rtp_ts, &encoded)?;
        self.tx_started = true;
        self.rtp_seq = self.rtp_seq.wrapping_add(1);
        self.rtp_ts = self.rtp_ts.wrapping_add(FRAME_SAMPLES as u32);
        let packet = cipher.seal(LEGACY_DATA_TYPE_AUDIO, &framed)?;
        let len = packet.len();
        if !send(&packet)? {
            self.reset_encoder()?;
        }
        Ok(len)
    }
}

fn unix_ms() -> Result<u64> {
    Ok(u64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| anyhow::anyhow!("Clock error"))?
            .as_millis(),
    )?)
}

fn epoch_ms32() -> u32 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_millis() as u32)
}

fn merge_relay_data(slot: &mut Option<LegacyRelayData>, incoming: LegacyRelayData) {
    match slot {
        None => *slot = Some(incoming),
        Some(existing) => {
            if !incoming.voip_svr_addrs.is_empty() {
                existing.voip_svr_addrs = incoming.voip_svr_addrs;
            }
            if !incoming.punch_svr_addrs.is_empty() {
                existing.punch_svr_addrs = incoming.punch_svr_addrs;
            }
            if !incoming.tcp_svr_addrs.is_empty() {
                existing.tcp_svr_addrs = incoming.tcp_svr_addrs;
            }
            if incoming.encrypt_strategy.is_some_and(|v| v != 0) {
                existing.encrypt_strategy = incoming.encrypt_strategy;
            }
            if incoming.encrypt_key.is_some() {
                existing.encrypt_key = incoming.encrypt_key;
            }
            if incoming.client_head_signs.is_some() {
                existing.client_head_signs = incoming.client_head_signs;
            }
            if incoming.cap_info.is_some() {
                existing.cap_info = incoming.cap_info;
            }
        }
    }
}

fn relay_ready_to_start(relay: &LegacyRelayData) -> bool {
    if relay.voip_svr_addrs.is_empty() {
        return false;
    }
    if matches!(relay.encrypt_strategy, Some(5 | 6)) {
        return relay.encrypt_key.as_deref().is_some_and(|k| k.len() == 32);
    }
    true
}

fn call_rpc(
    client: &NativeClient,
    runtime: &tokio::runtime::Runtime,
    owner: &Arc<Owner>,
    state: &mut AccountState,
    route: LegacyCallRoute,
    request: Vec<u8>,
    is_mutation: bool,
) -> Result<Vec<u8>> {
    let permit = owner.clone();
    let lease = owner.lease.clone();
    call_legacy_rpc_sync(
        client,
        runtime,
        &lease,
        state,
        route,
        request,
        move || {
            if !permit.current() {
                return Err(CallRpcNotSubmitted.into());
            }
            if is_mutation {
                permit.shared.mutation.store(true, Ordering::Release);
            }
            Ok(())
        },
    )
}

fn map_terminal_status(is_own: bool, status: LegacyPeerStatus, joined: bool) -> Option<Phase> {
    if is_own {
        if !joined {
            match status {
                LegacyPeerStatus::Accept => Some(Phase::AnsweredElsewhere),
                LegacyPeerStatus::Reject => Some(Phase::DeclinedElsewhere),
                LegacyPeerStatus::Cancel | LegacyPeerStatus::ShutDown => {
                    Some(Phase::HandledElsewhere)
                }
                _ => None,
            }
        } else if status.is_terminal() {
            Some(Phase::HandledElsewhere)
        } else {
            None
        }
    } else if status.is_terminal() {
        if joined {
            Some(Phase::PeerHungUp)
        } else if status == LegacyPeerStatus::Reject {
            Some(Phase::PeerDeclined)
        } else {
            Some(Phase::PeerCancelled)
        }
    } else {
        None
    }
}

#[allow(clippy::too_many_arguments)]
fn poll_sync(
    client: &NativeClient,
    runtime: &tokio::runtime::Runtime,
    owner: &Arc<Owner>,
    state: &mut AccountState,
    invite: &LegacyVoiceInvite,
    sync_key: &mut Vec<u8>,
    relay_data: &mut Option<LegacyRelayData>,
    joined: bool,
) -> Result<Option<Phase>> {
    for _ in 0..4 {
        let req = encode_voip_sync_request(
            state,
            invite.room_id,
            invite.room_key,
            sync_key,
            unix_ms()?,
        )?;
        let raw = match call_rpc(
            client,
            runtime,
            owner,
            state,
            LegacyCallRoute::VoipSync,
            req,
            false,
        ) {
            Ok(raw) => raw,
            Err(error) if error.is::<CallRpcNotSubmitted>() => return Ok(None),
            Err(error) => return Err(error),
        };
        let resp = decode_voip_sync_response(&raw)?;
        if is_legacy_room_closed(resp.ret) {
            return Ok(Some(if joined {
                Phase::PeerHungUp
            } else {
                Phase::PeerCancelled
            }));
        }
        ensure!(resp.ret == 0, "Legacy VoipSync rejected ({})", resp.ret);
        ensure!(
            resp.room_id == 0 || resp.room_id == invite.room_id,
            "Legacy VoipSync room_id mismatch"
        );
        ensure!(
            resp.room_key == 0 || resp.room_key == invite.room_key,
            "Legacy VoipSync room_key mismatch"
        );
        if let Some(incoming_key) = resp.sync_key_buf.as_deref() {
            *sync_key = merge_voip_sync_key(sync_key, incoming_key)?;
        }
        let mut terminal = None;
        for cmd in resp.commands {
            match cmd {
                LegacySyncCommand::Status { username, status } => {
                    let is_own = username == state.own_username;
                    if let Some(phase) = map_terminal_status(is_own, status, joined) {
                        terminal = Some(phase);
                    }
                }
                LegacySyncCommand::RelayData(relay) => {
                    merge_relay_data(relay_data, *relay);
                }
                LegacySyncCommand::OtherRelay { .. }
                | LegacySyncCommand::ClientStatus(_)
                | LegacySyncCommand::Other(_)
                | _ => {}
            }
        }
        if terminal.is_some() {
            return Ok(terminal);
        }
        if resp.continue_flag == 0 {
            break;
        }
    }
    Ok(None)
}

fn send_shutdown(
    client: &NativeClient,
    runtime: &tokio::runtime::Runtime,
    owner: &Arc<Owner>,
    state: &mut AccountState,
    invite: &LegacyVoiceInvite,
    joined_at: Option<Instant>,
) -> Result<()> {
    let duration = joined_at.map_or(0, |start| {
        u32::try_from(start.elapsed().as_secs()).unwrap_or(u32::MAX)
    });
    let req = encode_voip_shutdown_request(
        state,
        invite.room_id,
        invite.room_key,
        duration,
        unix_ms()?,
    )?;
    let raw = call_rpc(
        client,
        runtime,
        owner,
        state,
        LegacyCallRoute::VoipShutDown,
        req,
        true,
    )?;
    let resp = decode_voip_shutdown_response(&raw)?;
    ensure!(
        resp.ret == 0 || is_legacy_room_closed(resp.ret),
        "Legacy VoipShutDown rejected ({})",
        resp.ret
    );
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(super) fn run(
    owner: Arc<Owner>,
    client: &NativeClient,
    mut state: AccountState,
    invite: Arc<LegacyVoiceInvite>,
    caller: String,
    decision: Option<Arc<AtomicU8>>,
    generation: u64,
    rules: RelayRules,
) -> Result<Phase> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    let peer_id = crypto::random::<12>()?;
    let mut sync_key: Vec<u8> = Vec::new();
    let mut relay_data: Option<LegacyRelayData> = None;
    let mut room_member_id: u32 = 0;

    // 1. Send VoipAck(Ringing).
    let ack_req = encode_voip_ack_request(
        &state,
        invite.room_id,
        invite.room_key,
        &caller,
        LegacyAckStatus::Ringing,
        &peer_id,
        &DEFAULT_LINUX_CAP_INFO,
        unix_ms()?,
    )?;
    let ack_raw = call_rpc(
        client,
        &runtime,
        &owner,
        &mut state,
        LegacyCallRoute::VoipAck,
        ack_req,
        false,
    )?;
    let ack_resp = decode_voip_ack_response(&ack_raw)?;
    if is_legacy_room_closed(ack_resp.ret) {
        return Ok(Phase::PeerCancelled);
    }
    ensure!(
        ack_resp.ret == 0,
        "Legacy VoipAck rejected ({})",
        ack_resp.ret
    );
    ensure!(
        ack_resp.room_id == 0 || ack_resp.room_id == invite.room_id,
        "Legacy VoipAck room_id mismatch"
    );
    ensure!(
        ack_resp.room_key == 0 || ack_resp.room_key == invite.room_key,
        "Legacy VoipAck room_key mismatch"
    );
    if ack_resp.room_member_id != 0 {
        room_member_id = ack_resp.room_member_id;
    }
    if let Some(relay) = ack_resp.relay_data {
        merge_relay_data(&mut relay_data, relay);
    }
    owner.shared.publish(Phase::Ringing);

    // 2. If pre-warmed while ringing, wait for explicit Answer / Reject / Cancel.
    if let Some(decision) = decision {
        let mut last_sync = Instant::now();
        while decision.load(Ordering::Acquire) == RING_WAIT && owner.progressing() {
            if last_sync.elapsed() >= RING_SYNC_INTERVAL {
                last_sync = Instant::now();
                if let Some(phase) = poll_sync(
                    client,
                    &runtime,
                    &owner,
                    &mut state,
                    &invite,
                    &mut sync_key,
                    &mut relay_data,
                    false,
                )? {
                    return Ok(phase);
                }
            }
            thread::sleep(Duration::from_millis(80));
        }
        let action = match decision.compare_exchange(
            RING_WAIT,
            RING_TIMEOUT,
            Ordering::AcqRel,
            Ordering::Acquire,
        ) {
            Ok(_) => None,
            Err(action @ (RING_ANSWER | RING_REJECT)) => Some(action),
            Err(_) => None,
        };
        match action {
            Some(RING_ANSWER) => {}
            Some(RING_REJECT) => {
                let rej_req = encode_voip_answer_request(
                    &state,
                    invite.room_id,
                    invite.room_key,
                    LegacyAnswerChoice::Reject,
                    true,
                    &[],
                    &[],
                    unix_ms()?,
                )?;
                let raw = call_rpc(
                    client,
                    &runtime,
                    &owner,
                    &mut state,
                    LegacyCallRoute::VoipAnswer,
                    rej_req,
                    true,
                )?;
                let resp = decode_voip_answer_response(&raw)?;
                if is_legacy_room_closed(resp.ret) {
                    return Ok(Phase::Ended);
                }
                ensure!(resp.ret == 0, "Legacy VoipAnswer reject failed ({})", resp.ret);
                return Ok(Phase::Declined);
            }
            _ => {
                let _ = send_shutdown(client, &runtime, &owner, &mut state, &invite, None);
                return Ok(Phase::Ended);
            }
        }
    }

    // 3. Send VoipAnswer(Accept, only_audio = true).
    if !owner.progressing() {
        return Ok(Phase::Ended);
    }
    let ans_req = encode_voip_answer_request(
        &state,
        invite.room_id,
        invite.room_key,
        LegacyAnswerChoice::Accept,
        true,
        &peer_id,
        &DEFAULT_LINUX_CAP_INFO,
        unix_ms()?,
    )?;
    let ans_raw = call_rpc(
        client,
        &runtime,
        &owner,
        &mut state,
        LegacyCallRoute::VoipAnswer,
        ans_req,
        true,
    )?;
    let ans_resp = decode_voip_answer_response(&ans_raw)?;
    if is_legacy_room_closed(ans_resp.ret) {
        return Ok(Phase::Ended);
    }
    ensure!(
        ans_resp.ret == 0,
        "Legacy VoipAnswer accept rejected ({})",
        ans_resp.ret
    );
    if ans_resp.room_member_id != 0 {
        room_member_id = ans_resp.room_member_id;
    }
    if let Some(relay) = ans_resp.relay_data {
        merge_relay_data(&mut relay_data, relay);
    }
    owner.joined.store(true, Ordering::Release);
    owner.shared.publish(Phase::Connecting);
    let joined_at = Instant::now();

    // 4. Wait until VoipSync supplies complete LegacyRelayData (addresses + key if needed).
    let wait_deadline = Instant::now() + RELAY_WAIT_TIMEOUT;
    while relay_data.as_ref().is_none_or(|r| !relay_ready_to_start(r)) {
        if owner.shared.stop.load(Ordering::Acquire) || !owner.current() {
            let _ = send_shutdown(
                client,
                &runtime,
                &owner,
                &mut state,
                &invite,
                Some(joined_at),
            );
            return Ok(Phase::Ended);
        }
        if Instant::now() >= wait_deadline {
            let _ = send_shutdown(
                client,
                &runtime,
                &owner,
                &mut state,
                &invite,
                Some(joined_at),
            );
            return Ok(Phase::RelayUnavailable);
        }
        if let Some(phase) = poll_sync(
            client,
            &runtime,
            &owner,
            &mut state,
            &invite,
            &mut sync_key,
            &mut relay_data,
            true,
        )? {
            return Ok(phase);
        }
        if relay_data.as_ref().is_none_or(|r| !relay_ready_to_start(r)) {
            thread::sleep(RELAY_WAIT_STEP);
        }
    }

    let mut relay = relay_data.clone().context("Missing legacy relay data")?;
    relay.voip_svr_addrs.retain(|addr| rules.eligible(*addr));
    if relay.voip_svr_addrs.is_empty() {
        let _ = send_shutdown(
            client,
            &runtime,
            &owner,
            &mut state,
            &invite,
            Some(joined_at),
        );
        return Ok(Phase::RelayUnavailable);
    }

    let own_member = u16::try_from(room_member_id)?;
    let (device, media, capture) = call_audio::duplex(owner.shared.audio_open.clone());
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
        *gate = Some(media.clone());
    }

    let media_stop = Arc::new(AtomicBool::new(false));
    let media_stop_worker = media_stop.clone();
    let media_owner = owner.clone();
    let media_invite = invite.clone();
    let media_thread: JoinHandle<Result<()>> = thread::Builder::new()
        .name("xiaomei-legacy-voice-media".into())
        .spawn(move || {
            let result = run_media_worker(
                &media_owner,
                &media_stop_worker,
                generation,
                media_invite.room_id,
                media_invite.room_key,
                own_member,
                relay,
                media.clone(),
                capture,
            );
            media.close();
            media_stop_worker.store(true, Ordering::Release);
            result
        })?;

    // 5. Connected signaling loop until local stop, media exit, or peer termination.
    let mut last_sync = Instant::now();
    let mut last_heartbeat = Instant::now();
    let mut terminal_phase: Option<Phase> = None;

    while owner.current()
        && !owner.shared.stop.load(Ordering::Acquire)
        && !media_stop.load(Ordering::Acquire)
        && !media_thread.is_finished()
    {
        if last_sync.elapsed() >= CONNECTED_SYNC_INTERVAL {
            last_sync = Instant::now();
            if let Some(phase) = poll_sync(
                client,
                &runtime,
                &owner,
                &mut state,
                &invite,
                &mut sync_key,
                &mut relay_data,
                true,
            )? {
                terminal_phase = Some(phase);
                break;
            }
        }
        if last_heartbeat.elapsed() >= HEARTBEAT_INTERVAL {
            last_heartbeat = Instant::now();
            let hb_req = encode_voip_heartbeat_request(
                &state,
                invite.room_id,
                invite.room_key,
                unix_ms()?,
            )?;
            if let Ok(raw) = call_rpc(
                client,
                &runtime,
                &owner,
                &mut state,
                LegacyCallRoute::VoipHeartBeat,
                hb_req,
                false,
            ) {
                if let Ok(resp) = decode_voip_heartbeat_response(&raw) {
                    if is_legacy_room_closed(resp.ret) {
                        terminal_phase = Some(Phase::PeerHungUp);
                        break;
                    }
                }
            }
        }
        thread::sleep(Duration::from_millis(100));
    }

    let was_ready = owner.shared.phase() == Phase::Ready;
    media_stop.store(true, Ordering::Release);
    if terminal_phase.is_none() {
        owner.shared.publish(Phase::Ending);
    }
    let media_result = media_thread
        .join()
        .unwrap_or_else(|_| Err(anyhow::anyhow!("Legacy media worker panicked")));

    if let Some(phase) = terminal_phase {
        return Ok(phase);
    }

    let local_stop = owner.shared.stop.load(Ordering::Acquire);
    let shutdown_res = send_shutdown(
        client,
        &runtime,
        &owner,
        &mut state,
        &invite,
        Some(joined_at),
    );
    if !local_stop && !was_ready && media_result.is_err() {
        return Ok(Phase::RelayUnavailable);
    }
    if local_stop {
        shutdown_res?;
    }
    Ok(Phase::Ended)
}

#[allow(clippy::too_many_arguments)]
fn run_media_worker(
    owner: &Arc<Owner>,
    media_stop: &Arc<AtomicBool>,
    generation: u64,
    room_id: u32,
    room_key: u64,
    own_member: u16,
    relay: LegacyRelayData,
    media: CallAudioMedia,
    capture: Receiver<CaptureFrame>,
) -> Result<()> {
    let encrypt_strategy = relay.encrypt_strategy.unwrap_or(0);
    let chacha_key: Option<[u8; 32]> = match relay.encrypt_key.as_deref() {
        Some(bytes) if bytes.len() == 32 => Some(bytes.as_slice().try_into()?),
        _ => None,
    };
    let envelope = match encrypt_strategy {
        6 => {
            ensure!(
                chacha_key.is_some(),
                "Missing 32-byte legacy EncryptKey for strategy 6"
            );
            LegacyEnvelopeKind::V97
        }
        5 => {
            ensure!(
                chacha_key.is_some(),
                "Missing 32-byte legacy EncryptKey for strategy 5"
            );
            LegacyEnvelopeKind::V75
        }
        _ => LegacyEnvelopeKind::LegacyXor,
    };
    let tx_codec = if relay
        .cap_info
        .as_deref()
        .is_some_and(legacy_peer_supports_opus)
    {
        LegacyAudioCodec::Opus
    } else {
        LegacyAudioCodec::Silk
    };

    let (socket, endpoint, mut early) = connect_legacy_relay(
        owner,
        media_stop,
        generation,
        u64::from(room_id),
        room_key,
        own_member,
        &relay.voip_svr_addrs,
    )?;
    owner.shared.publish(Phase::Ready);

    let mut cipher = LegacyRelayCipher::new(
        chacha_key,
        room_key,
        u64::from(room_id),
        u8::try_from(own_member)?,
        0,
        envelope,
    )?;
    cipher.set_allow_sequence_wrap(true);
    let format = AudioFormat::new(SAMPLE_RATE, 1, 20)?;
    let mut tx = LegacyAudioTx::new(format, tx_codec)?;
    let mut opus_dec = OpusDecoder::new(format)?;
    let mut silk_dec = SilkFrameDecoder::new()?;
    let started = Instant::now();
    let mut pacer = FramePacer::new(format, Duration::ZERO);
    let mut last_peer_activity = Instant::now();
    let mut rx_sample_offset: u64 = 0;
    let mut buf = [0u8; 8198];

    while owner.current()
        && !owner.shared.stop.load(Ordering::Acquire)
        && !media_stop.load(Ordering::Acquire)
    {
        ensure!(
            last_peer_activity.elapsed() < PEER_IDLE_TIMEOUT,
            "Legacy call peer activity timed out"
        );
        for _ in 0..64 {
            let outcome = if let Some(pkt) = early.pop_front() {
                let n = pkt.len().min(buf.len());
                buf[..n].copy_from_slice(&pkt[..n]);
                Ok((n, endpoint))
            } else {
                socket.recv_from(&mut buf)
            };
            match outcome {
                Ok((n, source)) if source == endpoint && n > 0 && n <= 8197 => {
                    if buf[0] == 0xd5 {
                        continue;
                    }
                    if let Ok(Some(opened)) = cipher.open(&buf[..n]) {
                        last_peer_activity = Instant::now();
                        let payload = opened.payload();
                        if payload.first() == Some(&1) {
                            if let Ok(parsed) = parse_legacy_audio(payload) {
                                for frame in parsed.frames {
                                    let decoded = match parsed.codec {
                                        LegacyAudioCodec::Opus => {
                                            opus_dec.decode(frame).map_err(anyhow::Error::from)
                                        }
                                        LegacyAudioCodec::Silk => silk_dec.decode_frame(frame),
                                        _ => continue,
                                    };
                                    if let Ok(samples) = decoded {
                                        for chunk in samples.chunks_exact(FRAME_SAMPLES) {
                                            if media.receive(rx_sample_offset, chunk) {
                                                rx_sample_offset = rx_sample_offset
                                                    .saturating_add(FRAME_SAMPLES as u64);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                Ok(_) => {}
                Err(e)
                    if matches!(
                        e.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) =>
                {
                    break;
                }
                Err(e) => return Err(e.into()),
            }
        }

        if owner.current()
            && !owner.shared.stop.load(Ordering::Acquire)
            && !media_stop.load(Ordering::Acquire)
            && pacer.poll(started.elapsed())?
        {
            let mut next_frame = None;
            while let Ok(item) = capture.try_recv() {
                if media.frame_current(&item) {
                    next_frame = Some(item);
                    break;
                }
            }
            let samples = next_frame.as_ref().map(|frame| {
                use wechat_calls::native_media::DirectAudioFrame;
                frame.samples()
            });
            let _ = tx.poll_slot(&mut cipher, samples, true, |packet| {
                if owner.current()
                    && !owner.shared.stop.load(Ordering::Acquire)
                    && !media_stop.load(Ordering::Acquire)
                {
                    let _ = socket.send_to(packet, endpoint);
                    Ok(true)
                } else {
                    Ok(false)
                }
            })?;
        }
        thread::sleep(Duration::from_millis(4));
    }
    Ok(())
}

fn connect_legacy_relay(
    owner: &Arc<Owner>,
    media_stop: &Arc<AtomicBool>,
    generation: u64,
    room_id: u64,
    room_key: u64,
    own_member: u16,
    candidates: &[SocketAddr],
) -> Result<(UdpSocket, SocketAddr, VecDeque<Vec<u8>>)> {
    ensure!(!candidates.is_empty(), "No legacy relay server addresses");
    let started = Instant::now();
    let mut last_error = anyhow::anyhow!("No legacy relay candidate reached Ready");
    for (idx, &endpoint) in candidates.iter().enumerate() {
        ensure!(
            owner.current()
                && !owner.shared.stop.load(Ordering::Acquire)
                && !media_stop.load(Ordering::Acquire),
            "Legacy call stopped during relay setup"
        );
        if started.elapsed() >= TOTAL_CONNECT_TIMEOUT {
            break;
        }
        match connect_one_candidate(
            owner,
            media_stop,
            generation,
            room_id,
            room_key,
            own_member,
            endpoint,
            (idx + 1) as u64,
        ) {
            Ok(ready) => return Ok(ready),
            Err(error) => last_error = error,
        }
    }
    Err(last_error)
}

#[allow(clippy::too_many_arguments)]
fn connect_one_candidate(
    owner: &Arc<Owner>,
    media_stop: &Arc<AtomicBool>,
    generation: u64,
    room_id: u64,
    room_key: u64,
    own_member: u16,
    endpoint: SocketAddr,
    attempt_id: u64,
) -> Result<(UdpSocket, SocketAddr, VecDeque<Vec<u8>>)> {
    let bind_addr: SocketAddr = match endpoint {
        SocketAddr::V4(_) => SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0)),
        SocketAddr::V6(_) => SocketAddr::from((Ipv6Addr::UNSPECIFIED, 0)),
    };
    let socket = UdpSocket::bind(bind_addr).context("Legacy relay UDP bind failed")?;
    socket
        .set_nonblocking(true)
        .context("Legacy relay socket setup failed")?;
    let target = RelayTarget {
        room_id,
        room_key,
        own_member,
        connection_id: 0,
        endpoint,
        merge_mode: false,
    };
    let room = RoomInputs::initial_for_target(&target, 4, epoch_ms32(), epoch_ms32());
    let epoch = RelayEpoch {
        account_generation: generation.max(1),
        logout_epoch: 0,
        call_generation: 1,
        key_generation: 1,
        socket_generation: attempt_id,
        attempt_id,
    };
    let mut checkin = TwoRttRelay::new_with_business_type(
        room,
        room_key,
        endpoint,
        epoch,
        15_000,
        RelayBusinessType::LegacyVoip,
    )?;
    let started = Instant::now();
    let clock = || u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX);
    let random = crypto::random::<10>()?;
    let mut active =
        checkin.prepare_initial(epoch, clock(), &random[..checkin.random_bytes_needed()?])?;
    let _ = socket.send_to(&active, endpoint);
    let mut last_tx = Instant::now();
    let mut got_first_checkin = false;
    let mut buf = [0u8; 8198];
    let mut early = VecDeque::new();
    while !checkin.is_ready() {
        ensure!(
            owner.current()
                && !owner.shared.stop.load(Ordering::Acquire)
                && !media_stop.load(Ordering::Acquire),
            "Legacy call stopped during relay setup"
        );
        let limit = if got_first_checkin {
            TOTAL_CONNECT_TIMEOUT
        } else {
            FIRST_CHECKIN_TIMEOUT
        };
        ensure!(started.elapsed() < limit, "Legacy relay candidate timed out");
        if last_tx.elapsed() >= RELAY_RETRANSMIT_INTERVAL {
            let _ = socket.send_to(&active, endpoint);
            last_tx = Instant::now();
        }
        match socket.recv_from(&mut buf) {
            Ok((n, source)) if source == endpoint && n > 0 && n <= 8197 && buf[0] == 0xd5 => {
                if let Ok(RelayProgress::FirstCheckin) =
                    checkin.receive(&buf[..n], source, epoch, clock())
                {
                    let header = epoch_ms32();
                    let body = epoch_ms32();
                    let pad_rand = crypto::random::<10>()?;
                    let pad = checkin.continuation_random_bytes_needed(header, body)?;
                    active = checkin.prepare_continuation(
                        epoch,
                        clock(),
                        header,
                        body,
                        &pad_rand[..pad],
                    )?;
                    let _ = socket.send_to(&active, endpoint);
                    last_tx = Instant::now();
                    got_first_checkin = true;
                }
            }
            Ok((n, source)) if source == endpoint && n > 0 && n <= 8197 => {
                if early.len() < 128 {
                    early.push_back(buf[..n].to_vec());
                }
            }
            Ok(_) => {}
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                thread::sleep(Duration::from_millis(5));
            }
            Err(e) => return Err(e.into()),
        }
    }
    Ok((socket, endpoint, early))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_audio_tx_emits_silence_after_grace_slots_and_resumes() {
        let format = AudioFormat::new(SAMPLE_RATE, 1, 20).unwrap();
        let mut tx = LegacyAudioTx::new(format, LegacyAudioCodec::Opus).unwrap();
        let mut cipher = LegacyRelayCipher::new(
            Some([7u8; 32]),
            42,
            100,
            1,
            0,
            LegacyEnvelopeKind::LegacyXor,
        )
        .unwrap();
        let mut sent = 0usize;
        for _ in 0..SILENCE_KEEPALIVE_AFTER_SLOTS {
            let out = tx
                .poll_slot(&mut cipher, None, true, |_| {
                    sent += 1;
                    Ok(true)
                })
                .unwrap();
            assert!(out.is_none());
        }
        assert_eq!(sent, 0);

        let out = tx
            .poll_slot(&mut cipher, None, true, |_| {
                sent += 1;
                Ok(true)
            })
            .unwrap();
        assert!(out.is_some());
        assert_eq!(sent, 1);
        assert!(tx.silence_active);

        let live = [1000i16; FRAME_SAMPLES];
        let out = tx
            .poll_slot(&mut cipher, Some(&live), true, |_| {
                sent += 1;
                Ok(true)
            })
            .unwrap();
        assert!(out.is_some());
        assert_eq!(sent, 2);
        assert!(!tx.silence_active);
        assert_eq!(tx.missing_audio_slots, 0);
        assert_eq!(tx.rtp_seq, 3);
    }
}
