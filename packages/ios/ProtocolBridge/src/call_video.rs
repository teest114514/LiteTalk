//! Bounded bridge for already authenticated call video.
//! Only Annex-B access units and presentation metadata cross to iOS.

use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering},
        mpsc::{self, Receiver, SyncSender},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};
use wechat_calls::native_media::DirectVideoTx;
use wechat_protocol::calls::video_packet::{
    annexb_nalu_types, is_annexb_keyframe, split_annexb_nalus, ReassembledVideoFrame,
    VideoWireCodec,
};

const MAX_FRAME: usize = 512 * 1024;
const MAX_BYTES: usize = 2 * 1024 * 1024;
const MAX_FRAMES: usize = 6;
const PREDICTION_HOLD: Duration = Duration::from_millis(450);
const RESUMED_KEYFRAME_SPACING: Duration = Duration::from_millis(1200);
const IMMEDIATE_KEYFRAME_SPACING: Duration = Duration::from_secs(1);

enum LossRecovery {
    Holding(Instant),
    Resumed { prediction_pending: bool },
}

#[derive(Default)]
struct Queue {
    frames: VecDeque<(ReassembledVideoFrame, bool)>,
    bytes: usize,
    binding: Option<(u8, VideoWireCodec, u32, u32)>,
    need_keyframe: bool,
    last_request: Option<Instant>,
    reset_retry_until: Option<Instant>,
    loss_recovery: Option<LossRecovery>,
    config: Option<((u8, VideoWireCodec), Vec<u8>)>,
}

struct Video {
    peer: u16,
    active: Arc<AtomicBool>,
    watching: AtomicBool,
    request: AtomicBool,
    lost: AtomicBool,
    queue: Mutex<Queue>,
    camera: Option<Arc<Camera>>,
}

pub struct XMCallVideoPort(Arc<Video>);

#[derive(Clone)]
pub(crate) struct Ingress(Arc<Video>);

pub(crate) fn receive_only(peer: u16, active: Arc<AtomicBool>) -> (Box<XMCallVideoPort>, Ingress) {
    bind(peer, active, None)
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_active(port: *const XMCallVideoPort) -> u8 {
    u8::from(
        port.as_ref()
            .is_some_and(|port| port.0.active.load(Ordering::Acquire)),
    )
}

fn bind(
    peer: u16,
    active: Arc<AtomicBool>,
    camera: Option<Arc<Camera>>,
) -> (Box<XMCallVideoPort>, Ingress) {
    let video = Arc::new(Video {
        peer,
        active,
        watching: AtomicBool::new(true),
        request: AtomicBool::new(false),
        lost: AtomicBool::new(false),
        queue: Mutex::new(Queue {
            need_keyframe: true,
            ..Queue::default()
        }),
        camera,
    });
    (Box::new(XMCallVideoPort(video.clone())), Ingress(video))
}

const HEVC_TIERS: u32 = 0xF0F0_0F00;
const AVC_TIERS: u32 = 0x0F0F_F000;

pub(crate) fn duplex(
    peer: u16,
    active: Arc<AtomicBool>,
    decoder_mask: u32,
) -> (
    Box<XMCallVideoPort>,
    Ingress,
    Option<Receiver<DirectVideoTx>>,
) {
    // Match desktop wire_codec_for_mask: some accepted video calls only set
    // the low legacy bits (or omit the tier field). This selects an encoder,
    // not permission to open the camera.
    let legacy = decoder_mask & (HEVC_TIERS | AVC_TIERS) == 0;
    let codec = if !legacy && decoder_mask & HEVC_TIERS == 0 {
        VideoWireCodec::H264
    } else {
        VideoWireCodec::H265
    };
    let (send, stream) = mpsc::sync_channel(3);
    let camera = Arc::new(Camera {
        codec,
        legacy,
        sent_packets: AtomicU64::new(0),
        active: active.clone(),
        send,
        epoch: Instant::now(),
        peer_video_progress: AtomicU8::new(0),
        state: Mutex::new(CameraState::default()),
        force_keyframe: AtomicBool::new(false),
    });
    let (port, ingress) = bind(peer, active, Some(camera));
    (port, ingress, Some(stream))
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct CameraIntent {
    pub revision: u32,
    pub enabled: bool,
    pub wire_enabled: bool,
    pub startup_off: bool,
    pub mic: bool,
}

#[derive(Default)]
struct CameraState {
    revision: u32,
    wanted: bool,
    mic: bool,
    consumed: u32,
    startup: Option<Instant>,
    startup_off: Option<u32>,
    open: u32,
    failed: bool,
    needs_idr: bool,
    last_ms: Option<u32>,
    capture_base_ms: u32,
    disabled: bool,
}

pub(crate) struct Camera {
    codec: VideoWireCodec,
    legacy: bool,
    pub(crate) sent_packets: AtomicU64,
    active: Arc<AtomicBool>,
    epoch: Instant,
    peer_video_progress: AtomicU8,
    send: SyncSender<DirectVideoTx>,
    state: Mutex<CameraState>,
    force_keyframe: AtomicBool,
}

impl Camera {
    // The direct room starts in video mode even with the local capture gate shut.
    // Clear the startup bit after receive recovery unless a user intent supersedes it.
    pub(crate) fn arm_direct_startup(&self) {
        if let Ok(mut state) = self.state.lock() {
            if state.revision == 0 {
                state.startup = Some(Instant::now());
            }
        }
    }

    pub(crate) fn next(&self) -> Option<CameraIntent> {
        self.av_snapshot().0
    }

    pub(crate) fn av_snapshot(&self) -> (Option<CameraIntent>, bool) {
        let Ok(mut state) = self.state.lock() else {
            return (None, false);
        };
        if !self.active.load(Ordering::Acquire) {
            return (None, false);
        }
        if let Some(start) = state.startup {
            let progress = self.peer_video_progress.load(Ordering::Acquire);
            let grace = Duration::from_secs(if progress == 0 { 3 } else { 10 });
            if progress == 2 || start.elapsed() >= grace {
                state.startup = None;
                state.revision = state.revision.saturating_add(1);
                if !state.wanted {
                    state.startup_off = Some(state.revision);
                }
            }
        }
        let pending = (state.revision != state.consumed).then_some(CameraIntent {
            revision: state.revision,
            enabled: state.wanted,
            wire_enabled: state.wanted || state.startup.is_some(),
            startup_off: state.startup_off == Some(state.revision) && !state.wanted,
            mic: state.mic,
        });
        (pending, state.open != 0)
    }

    /// A changed conference capability can revoke the original encoder but
    /// cannot automatically select another encoder or restart the camera.
    pub(crate) fn retain_codec(&self, decoder_mask: u32) {
        let tier = if self.codec == VideoWireCodec::H265 {
            HEVC_TIERS
        } else {
            AVC_TIERS
        };
        if decoder_mask & tier != 0 || (self.legacy && decoder_mask & (HEVC_TIERS | AVC_TIERS) == 0)
        {
            return;
        }
        if let Ok(mut state) = self.state.lock() {
            if state.disabled {
                return;
            }
            state.disabled = true;
            if state.wanted || state.open != 0 || state.failed {
                if let Some(revision) = state.revision.checked_add(1) {
                    state.revision = revision;
                }
            }
            state.wanted = false;
            state.open = 0;
        }
    }

    pub(crate) fn complete(&self, intent: CameraIntent, accepted: bool) {
        let Ok(mut state) = self.state.lock() else {
            return;
        };
        if !self.active.load(Ordering::Acquire) || state.revision != intent.revision {
            return;
        }
        state.consumed = intent.revision;
        state.startup_off = None;
        if !accepted {
            state.failed = true;
            state.wanted = false;
            state.open = 0;
        } else if intent.enabled && state.open == 0 && !state.disabled {
            state.open = intent.revision;
            state.capture_base_ms =
                u32::try_from(self.epoch.elapsed().as_millis()).unwrap_or(u32::MAX);
            state.last_ms = None;
            state.needs_idr = true;
            self.force_keyframe.store(true, Ordering::Release);
        }
    }

    fn request(&self, enabled: bool, mic: bool, only_if_wanted: bool) -> bool {
        let Ok(mut state) = self.state.lock() else {
            return false;
        };
        if !self.active.load(Ordering::Acquire)
            || (state.disabled && (enabled || only_if_wanted))
            || (only_if_wanted && state.revision == 0 && state.startup.is_none())
        {
            return false;
        }
        // Unlike the real capture gate, the startup video bit stays set on a
        // mic-only change. Match the upstream grace behavior without opening capture.
        let leaves_startup = !only_if_wanted && state.startup.take().is_some();
        if !enabled && !only_if_wanted {
            state.open = 0;
        }
        let enabled = if only_if_wanted {
            state.wanted
        } else {
            enabled
        };
        if state.wanted == enabled && state.mic == mic && !state.failed && !leaves_startup {
            return true;
        }
        let Some(next) = state.revision.checked_add(1) else {
            state.open = 0;
            return false;
        };
        state.revision = next;
        state.startup_off = None;
        state.wanted = enabled;
        state.mic = mic;
        state.failed = false;
        true
    }

    pub(crate) fn generation(&self) -> u32 {
        if !self.active.load(Ordering::Acquire) {
            return 0;
        }
        self.state.lock().map(|state| state.open).unwrap_or(0)
    }

    fn status(&self) -> u8 {
        if !self.active.load(Ordering::Acquire) {
            return 0;
        }
        self.state
            .lock()
            .map(|state| {
                if state.disabled {
                    0
                } else if state.failed {
                    4
                } else if state.open != 0 {
                    3
                } else if state.wanted {
                    2
                } else {
                    1
                }
            })
            .unwrap_or(0)
    }

    pub(crate) fn stop(&self) {
        if let Ok(mut state) = self.state.lock() {
            state.open = 0;
            state.wanted = false;
        }
    }

    pub(crate) fn handoff<T>(
        &self,
        generation: u32,
        write: impl FnOnce() -> anyhow::Result<T>,
    ) -> anyhow::Result<Option<T>> {
        let state = self
            .state
            .lock()
            .map_err(|_| anyhow::anyhow!("Camera unavailable"))?;
        if generation == 0 || state.open != generation || !self.active.load(Ordering::Acquire) {
            return Ok(None);
        }
        write().map(Some)
    }

    fn push(&self, generation: u32, capture_ms: u32, bytes: &[u8]) -> bool {
        if generation == 0 || bytes.is_empty() || bytes.len() > MAX_FRAME {
            return false;
        }
        let types = annexb_nalu_types(self.codec, bytes);
        if types.is_empty() || types.len() > 128 {
            return false;
        }
        let good_idr = is_annexb_keyframe(self.codec, bytes)
            && match self.codec {
                VideoWireCodec::H264 => [7, 8].iter().all(|kind| types.contains(kind)),
                VideoWireCodec::H265 => [32, 33, 34].iter().all(|kind| types.contains(kind)),
                _ => false,
            };
        let Ok(mut state) = self.state.lock() else {
            return false;
        };
        if state.open != generation || !self.active.load(Ordering::Acquire) {
            return false;
        }
        if state.needs_idr && !good_idr {
            self.force_keyframe.store(true, Ordering::Release);
            return false;
        }
        // Timestamp the frame at capture, not at the asynchronous encoder callback.
        let Some(now) = state.capture_base_ms.checked_add(capture_ms) else {
            return false;
        };
        if state
            .last_ms
            .is_some_and(|last| now.saturating_sub(last) < 52)
        {
            state.needs_idr = true;
            self.force_keyframe.store(true, Ordering::Release);
            return false;
        }
        if self
            .send
            .try_send(DirectVideoTx {
                generation,
                codec: self.codec,
                timestamp_ms: now,
                fps: 15,
                kbps: 350,
                annexb: bytes.to_vec(),
            })
            .is_err()
        {
            state.needs_idr = true;
            self.force_keyframe.store(true, Ordering::Release);
            return false;
        }
        state.last_ms = Some(now);
        state.needs_idr = false;
        true
    }
}

/// Only cache a complete, bounded set. Never combine a partial update with
/// old parameters, or reuse parameters from a different stream/codec.
fn codec_config(codec: VideoWireCodec, annexb: &[u8]) -> Option<Vec<u8>> {
    let want: &[u8] = match codec {
        VideoWireCodec::H264 => &[7, 8],
        VideoWireCodec::H265 => &[32, 33, 34],
        _ => return None,
    };
    let mut sets = [None, None, None];
    for (start, end, prefix) in split_annexb_nalus(annexb) {
        let nal = &annexb[start + prefix..end];
        let tag = if codec == VideoWireCodec::H265 {
            (nal[0] >> 1) & 0x3f
        } else {
            nal[0] & 0x1f
        };
        if let Some(i) = want.iter().position(|expected| *expected == tag) {
            if sets[i].is_some() || !(2..=4096).contains(&nal.len()) || nal[0] & 0x80 != 0 {
                return None;
            }
            sets[i] = Some(&annexb[start..end]);
        }
    }
    let mut out = Vec::new();
    for set in &sets[..want.len()] {
        out.extend_from_slice((*set)?);
    }
    Some(out)
}

impl Video {
    fn admits_video(&self) -> bool {
        self.active.load(Ordering::Acquire) && self.watching.load(Ordering::Acquire)
    }

    fn set_watching(&self, watching: bool) -> bool {
        let Ok(mut queue) = self.queue.lock() else {
            return false;
        };
        if !self.active.load(Ordering::Acquire) {
            return false;
        }
        if self.watching.load(Ordering::Acquire) != watching {
            self.reset_at(&mut queue, Instant::now());
            queue.config = None;
            self.lost.store(false, Ordering::Release);
            if !watching {
                queue.reset_retry_until = None;
                self.request.store(false, Ordering::Release);
            }
            self.watching.store(watching, Ordering::Release);
        }
        true
    }

    fn reset_at(&self, queue: &mut Queue, now: Instant) {
        queue.frames.clear();
        queue.bytes = 0;
        queue.need_keyframe = true;
        queue.loss_recovery = None;
        queue.reset_retry_until = Some(now + Duration::from_secs(6));
        self.request.store(true, Ordering::Release);
    }
}

impl Ingress {
    pub(crate) fn is_watching(&self) -> bool {
        self.0.admits_video()
    }

    pub(crate) fn set_watching(&self, watching: bool) -> bool {
        self.0.set_watching(watching)
    }

    pub(crate) fn port(&self) -> Box<XMCallVideoPort> {
        Box::new(XMCallVideoPort(self.0.clone()))
    }
    pub(crate) fn camera(&self) -> Option<&Arc<Camera>> {
        self.0.camera.as_ref()
    }
    pub(crate) fn remote_keyframe(&self) {
        if let Some(camera) = self.camera() {
            camera.force_keyframe.store(true, Ordering::Release);
        }
    }
    pub(crate) fn push(&self, frame: ReassembledVideoFrame) {
        self.push_at(frame, Instant::now());
    }

    fn push_at(&self, mut frame: ReassembledVideoFrame, now: Instant) {
        let video = &self.0;
        if !video.admits_video()
            || frame.member_id != video.peer
            || !matches!(frame.codec, VideoWireCodec::H264 | VideoWireCodec::H265)
        {
            return;
        }
        let Ok(mut queue) = video.queue.try_lock() else {
            // A consumer clearing the queue already requests a keyframe.
            // Record contention as loss for the next admitted frame.
            video.request.store(true, Ordering::Release);
            video.lost.store(true, Ordering::Release);
            return;
        };
        if !video.admits_video() {
            return;
        }
        let stream = (frame.stream_id, frame.codec);
        if let Some((id, codec, last, last_time)) = queue.binding {
            if (id, codec) == stream && frame.frame_index <= last {
                return;
            }
            if (id, codec) != stream {
                if !frame.is_keyframe
                    || !frame.has_codec_config
                    || !(1..(1 << 31)).contains(&frame.timestamp_ms.wrapping_sub(last_time))
                {
                    return;
                }
                video.reset_at(&mut queue, now);
            }
        }
        if frame.payload.is_empty() || frame.payload.len() > MAX_FRAME {
            video.reset_at(&mut queue, now);
            return;
        }
        if frame.is_keyframe && frame.has_codec_config {
            queue.config = codec_config(frame.codec, &frame.payload).map(|data| (stream, data));
        } else if frame.has_codec_config {
            // An out-of-band parameter update invalidates the old snapshot.
            queue.config = None;
        } else if frame.is_keyframe {
            if let Some((_, config)) = queue
                .config
                .as_ref()
                .filter(|(binding, _)| *binding == stream)
            {
                if config.len() + frame.payload.len() <= MAX_FRAME
                    && is_annexb_keyframe(frame.codec, &frame.payload)
                {
                    let mut complete = config.clone();
                    complete.extend_from_slice(&frame.payload);
                    frame.payload = complete;
                    frame.has_codec_config = true;
                }
            }
        }
        let length = frame.payload.len();
        if length == 0 || length > MAX_FRAME {
            video.reset_at(&mut queue, now);
            return;
        }
        if video.lost.swap(false, Ordering::AcqRel)
            || frame.prior_frames_dropped
            || queue.frames.len() >= MAX_FRAMES
            || queue.bytes + length > MAX_BYTES
        {
            let can_resume = !queue.need_keyframe
                && queue
                    .binding
                    .is_some_and(|(id, codec, ..)| (id, codec) == stream)
                && queue
                    .config
                    .as_ref()
                    .is_some_and(|(binding, _)| *binding == stream);
            if can_resume {
                queue.frames.clear();
                queue.bytes = 0;
                if queue.loss_recovery.is_none() {
                    queue.loss_recovery = Some(LossRecovery::Holding(now));
                    video.request.store(true, Ordering::Release);
                }
            } else {
                video.reset_at(&mut queue, now);
            }
        }
        if let Some(camera) = &video.camera {
            camera.peer_video_progress.fetch_max(
                if frame.is_keyframe && frame.has_codec_config {
                    2
                } else {
                    1
                },
                Ordering::Release,
            );
        }
        let clean = frame.is_keyframe && frame.has_codec_config;
        let reset = queue.need_keyframe || (clean && queue.loss_recovery.is_some());
        if clean {
            queue.loss_recovery = None;
            queue.reset_retry_until = None;
            video.request.store(false, Ordering::Release);
        } else if queue.need_keyframe
            || matches!(queue.loss_recovery, Some(LossRecovery::Holding(since))
                if now.saturating_duration_since(since) < PREDICTION_HOLD)
        {
            video.request.store(true, Ordering::Release);
            return;
        } else if queue.loss_recovery.is_some() {
            // Additional gaps while already resuming do not rearm the hold.
            // Only continuing media demands another background request.
            queue.loss_recovery = Some(LossRecovery::Resumed {
                prediction_pending: true,
            });
        }
        queue.need_keyframe = false;
        queue.binding = Some((
            frame.stream_id,
            frame.codec,
            frame.frame_index,
            frame.timestamp_ms,
        ));
        queue.bytes += length;
        queue.frames.push_back((frame, reset));
    }

    pub(crate) fn keyframe_request(&self) -> Option<u16> {
        self.keyframe_request_at(Instant::now())
    }

    fn keyframe_request_at(&self, now: Instant) -> Option<u16> {
        let video = &self.0;
        if !video.admits_video() {
            return None;
        }
        let mut queue = video.queue.try_lock().ok()?;
        if !video.admits_video() {
            return None;
        }
        let elapsed = queue
            .last_request
            .map(|last| now.saturating_duration_since(last));
        let urgent_allowed = elapsed.is_none_or(|t| t >= IMMEDIATE_KEYFRAME_SPACING);
        let immediate = urgent_allowed
            && (video.request.swap(false, Ordering::AcqRel)
                || queue
                    .reset_retry_until
                    .is_some_and(|deadline| now < deadline));
        let background = matches!(
            queue.loss_recovery,
            Some(LossRecovery::Resumed {
                prediction_pending: true
            })
        ) && elapsed.is_none_or(|t| t >= RESUMED_KEYFRAME_SPACING);
        if !immediate && !background {
            return None;
        }
        if let Some(LossRecovery::Resumed { prediction_pending }) = &mut queue.loss_recovery {
            *prediction_pending = false;
        }
        queue.last_request = Some(now);
        Some(video.peer)
    }
}

#[repr(C)]
pub struct XMCallVideoFrame {
    pub bytes: *mut u8,
    pub len: usize,
    pub timestamp_ms: u32,
    pub codec: u8,
    pub orientation: u8,
    pub flags: u8,
}

impl XMCallVideoFrame {
    fn empty() -> Self {
        Self {
            bytes: std::ptr::null_mut(),
            len: 0,
            timestamp_ms: 0,
            codec: 0,
            orientation: 0,
            flags: 0,
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_pop(port: *const XMCallVideoPort) -> XMCallVideoFrame {
    let Some(port) = port.as_ref().filter(|port| port.0.admits_video()) else {
        return XMCallVideoFrame::empty();
    };
    let Ok(mut queue) = port.0.queue.lock() else {
        return XMCallVideoFrame::empty();
    };
    if !port.0.admits_video() {
        return XMCallVideoFrame::empty();
    }
    let Some((frame, reset)) = queue.frames.pop_front() else {
        return XMCallVideoFrame::empty();
    };
    let len = frame.payload.len();
    queue.bytes -= len;
    drop(queue);
    XMCallVideoFrame {
        bytes: Box::into_raw(frame.payload.into_boxed_slice()).cast(),
        len,
        timestamp_ms: frame.timestamp_ms,
        codec: frame.codec.wire(),
        orientation: frame.orientation,
        flags: u8::from(frame.is_keyframe)
            | (u8::from(frame.has_codec_config) << 1)
            | (u8::from(reset) << 2),
    }
}

/// Select receive video only. This never changes camera or microphone consent.
///
/// # Safety
/// `port` must be null or a live retained port from this bridge.
#[no_mangle]
pub unsafe extern "C" fn xm_call_video_set_watching(
    port: *const XMCallVideoPort,
    watching: u8,
) -> u8 {
    let watching = match watching {
        0 => false,
        1 => true,
        _ => return 0,
    };
    u8::from(
        port.as_ref()
            .is_some_and(|port| port.0.set_watching(watching)),
    )
}

/// Request a peer keyframe for an additional renderer without flushing the active one.
#[no_mangle]
pub unsafe extern "C" fn xm_call_video_request_keyframe(port: *const XMCallVideoPort) {
    if let Some(port) = port.as_ref().filter(|p| p.0.active.load(Ordering::Acquire)) {
        port.0.request.store(true, Ordering::Release);
    }
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_resync(port: *const XMCallVideoPort) {
    if let Some(port) = port
        .as_ref()
        .filter(|port| port.0.active.load(Ordering::Acquire))
    {
        if let Ok(mut queue) = port.0.queue.lock() {
            port.0.reset_at(&mut queue, Instant::now());
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_frame_free(frame: XMCallVideoFrame) {
    if !frame.bytes.is_null() {
        let ptr = std::ptr::slice_from_raw_parts_mut(frame.bytes, frame.len);
        drop(Box::from_raw(ptr));
    }
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_free(port: *mut XMCallVideoPort) {
    if !port.is_null() {
        drop(Box::from_raw(port));
    }
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_camera_codec(port: *const XMCallVideoPort) -> u8 {
    port.as_ref()
        .and_then(|p| p.0.camera.as_ref())
        .filter(|c| c.status() != 0)
        .map_or(0, |c| c.codec.wire())
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_camera_request(
    port: *const XMCallVideoPort,
    enabled: u8,
    mic: u8,
    mic_only: u8,
) -> u8 {
    u8::from(
        enabled <= 1
            && mic <= 1
            && mic_only <= 1
            && port
                .as_ref()
                .and_then(|p| p.0.camera.as_ref())
                .is_some_and(|c| c.request(enabled == 1, mic == 1, mic_only == 1)),
    )
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_camera_status(port: *const XMCallVideoPort) -> u8 {
    port.as_ref()
        .and_then(|p| p.0.camera.as_ref())
        .map_or(0, |c| c.status())
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_camera_generation(port: *const XMCallVideoPort) -> u32 {
    port.as_ref()
        .and_then(|p| p.0.camera.as_ref())
        .map_or(0, |c| c.generation())
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_camera_keyframe(
    port: *const XMCallVideoPort,
    generation: u32,
) -> u8 {
    u8::from(
        generation != 0
            && port
                .as_ref()
                .and_then(|p| p.0.camera.as_ref())
                .is_some_and(|c| {
                    c.generation() == generation && c.force_keyframe.swap(false, Ordering::AcqRel)
                }),
    )
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_camera_sent_packets(port: *const XMCallVideoPort) -> u64 {
    port.as_ref()
        .and_then(|port| port.0.camera.as_ref())
        .map_or(0, |camera| camera.sent_packets.load(Ordering::Relaxed))
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_camera_frame(
    port: *const XMCallVideoPort,
    generation: u32,
    capture_ms: u32,
    bytes: *const u8,
    len: usize,
) -> u8 {
    let Some(bytes) = crate::checked_bytes(bytes, len, MAX_FRAME) else {
        return 0;
    };
    u8::from(
        port.as_ref()
            .and_then(|p| p.0.camera.as_ref())
            .is_some_and(|c| c.push(generation, capture_ms, bytes)),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(peer: u16, index: u32, key: bool) -> ReassembledVideoFrame {
        ReassembledVideoFrame {
            codec: VideoWireCodec::H264,
            member_id: peer,
            stream_id: 1,
            frame_index: index,
            timestamp_ms: index * 30,
            orientation: 1,
            prior_frames_dropped: false,
            fec_recovered: false,
            is_keyframe: key,
            has_codec_config: key,
            payload: vec![1; 100],
        }
    }

    #[test]
    fn ios_call_video_direct_startup_never_opens_capture_and_respects_user_revision() {
        for (progress, age, due) in [
            (0, 0, false),
            (0, 4, true),
            (1, 4, false),
            (1, 11, true),
            (2, 0, true),
        ] {
            let (_, ingress, _) = duplex(7, Arc::new(AtomicBool::new(true)), 0);
            let camera = ingress.camera().unwrap();
            camera.arm_direct_startup();
            assert!(camera.request(false, true, true)); // mic changed during grace
            let mic_only = camera.next().expect("send microphone state during startup");
            assert!(
                mic_only.wire_enabled && mic_only.mic && !mic_only.enabled && !mic_only.startup_off
            );
            camera.complete(mic_only, true);
            assert_eq!(camera.generation(), 0);
            camera.state.lock().unwrap().startup = Some(Instant::now() - Duration::from_secs(age));
            ingress.push(frame(8, 1, true)); // a different peer cannot release startup
            if progress != 0 {
                ingress.push(frame(7, 1, progress == 2));
            }
            let pending = camera.next();
            assert_eq!(pending.is_some(), due);
            if let Some(initial_off) = pending {
                assert!(
                    !initial_off.enabled
                        && !initial_off.wire_enabled
                        && initial_off.mic
                        && initial_off.startup_off
                );
            }
            assert_eq!(camera.generation(), 0);
            assert!(camera.request(true, true, false));
            let user_on = camera.next().unwrap();
            assert!(user_on.enabled && !user_on.startup_off);
            if let Some(old) = pending {
                camera.complete(old, true);
            }
            assert_eq!(camera.generation(), 0);
            camera.complete(user_on, true);
            assert_eq!(camera.generation(), user_on.revision);
            assert!(camera.next().is_none());
        }
    }

    #[test]
    fn ios_call_video_pip_keyframe_request_preserves_inline_queue() {
        let (port, ingress) = receive_only(7, Arc::new(AtomicBool::new(true)));
        ingress.push(frame(7, 1, true));
        ingress.push(frame(7, 2, false));
        unsafe {
            xm_call_video_request_keyframe(&*port);
            assert_eq!(ingress.keyframe_request(), Some(7));
            for flags in [7, 0] {
                let retained = xm_call_video_pop(&*port);
                assert_eq!((retained.flags, retained.len), (flags, 100));
                xm_call_video_frame_free(retained);
            }
        }
    }

    #[test]
    fn ios_call_video_watch_fences_paused_frames_without_touching_camera() {
        let active = Arc::new(AtomicBool::new(true));
        let (port, ingress, _) = duplex(7, active.clone(), 0);
        let camera = ingress.camera().unwrap();
        assert!(ingress.is_watching());
        ingress.push(frame(7, 1, true));
        unsafe {
            assert_eq!(xm_call_video_set_watching(&*port, 2), 0);
            assert_eq!(xm_call_video_set_watching(&*port, 0), 1);
            assert_eq!(xm_call_video_active(&*port), 1);
            assert!(!ingress.is_watching());
            ingress.push(frame(7, 2, true));
            assert!(xm_call_video_pop(&*port).bytes.is_null());
            assert_eq!(ingress.keyframe_request(), None);
            assert_eq!(camera.generation(), 0);

            assert_eq!(xm_call_video_set_watching(&*port, 1), 1);
            assert_eq!(ingress.keyframe_request(), Some(7));
            ingress.push(frame(7, 3, false));
            ingress.push(frame(9, 4, true));
            assert!(xm_call_video_pop(&*port).bytes.is_null());
            ingress.push(frame(7, 5, true));
            assert_eq!(xm_call_video_set_watching(&*port, 1), 1);
            let first = xm_call_video_pop(&*port);
            assert_eq!((first.timestamp_ms, first.flags), (150, 7));
            xm_call_video_frame_free(first);

            active.store(false, Ordering::Release);
            assert_eq!(xm_call_video_set_watching(&*port, 1), 0);
            assert!(!ingress.is_watching());
        }
    }

    #[test]
    fn ios_camera_requires_exact_av_and_fences_physical_handoff() {
        let active = Arc::new(AtomicBool::new(true));
        for mask in [0, 0x1d] {
            let (_, video, _) = duplex(7, active.clone(), mask);
            let camera = video.camera().unwrap();
            assert_eq!(camera.codec, VideoWireCodec::H265);
            camera.retain_codec(mask);
            assert_eq!(camera.status(), 1);
            assert_eq!(camera.generation(), 0);
            camera.retain_codec(0x1000);
            assert_eq!(camera.status(), 0);
        }
        let (_, video, queue) = duplex(7, active.clone(), 0x1000);
        let queue = queue.unwrap();
        let camera = video.camera().unwrap().clone();
        let p_slice = [0, 0, 1, 0x41, 0x80];
        let idr = [
            0, 0, 1, 0x67, 0x80, 0, 0, 1, 0x68, 0x80, 0, 0, 1, 0x65, 0x80,
        ];
        assert!(camera.request(true, false, false));
        let offered = camera.next().unwrap();
        assert_eq!(camera.generation(), 0);
        assert!(!camera.push(offered.revision, 0, &idr));
        camera.complete(offered, true);
        let generation = camera.generation();
        assert_ne!(generation, 0);
        assert!(!camera.push(generation, 0, &p_slice));
        assert!(camera.push(generation, 0, &idr));
        let first_frame = queue.try_recv().unwrap();
        assert_eq!(first_frame.generation, generation);
        // Two asynchronous callbacks in the same tick, but the samples
        // themselves were captured one frame period apart.
        assert!(camera.push(generation, 67, &p_slice));
        assert_eq!(
            queue.try_recv().unwrap().timestamp_ms - first_frame.timestamp_ms,
            67
        );
        assert!(!camera.push(generation, 20, &p_slice));

        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let first = camera.clone();
        let writing = std::thread::spawn(move || {
            first
                .handoff(generation, || {
                    entered_tx.send(()).unwrap();
                    release_rx.recv().unwrap();
                    Ok(42)
                })
                .unwrap()
        });
        entered_rx.recv().unwrap();
        let (stopped_tx, stopped_rx) = mpsc::channel();
        let off = camera.clone();
        let stopping = std::thread::spawn(move || {
            assert!(off.request(false, false, false));
            stopped_tx.send(()).unwrap();
        });
        assert!(stopped_rx.recv_timeout(Duration::from_millis(20)).is_err());
        release_tx.send(()).unwrap();
        assert_eq!(writing.join().unwrap(), Some(42));
        stopping.join().unwrap();
        stopped_rx.recv().unwrap();
        assert_eq!(camera.handoff(generation, || Ok(2)).unwrap(), None);
        assert!(!camera.push(generation, 0, &idr));
        let stopped = camera.next().unwrap();
        camera.complete(offered, true); // late ACK for the old enable
        assert_eq!(camera.generation(), 0);
        camera.complete(stopped, true);
        assert!(camera.request(true, false, false));
        camera.complete(camera.next().unwrap(), false);
        assert_eq!(camera.generation(), 0);
        assert_eq!(camera.status(), 4);
        active.store(false, Ordering::Release);
        assert!(!camera.request(true, true, false));
    }

    #[test]
    fn ios_call_video_recovers_idr_using_only_current_stream_parameters() {
        let (port, rx) = receive_only(7, Arc::new(AtomicBool::new(true)));
        let mut first = frame(7, 1, true);
        first.payload = vec![
            0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xce, 0, 0, 1, 0x65, 0x88,
        ];
        let expected = first.payload.clone();
        rx.push(first);
        unsafe {
            xm_call_video_resync(&*port);
        }
        let mut wrong = frame(7, 2, true);
        wrong.stream_id = 2;
        wrong.has_codec_config = false;
        wrong.payload = vec![0, 0, 1, 0x65, 0x88];
        rx.push(wrong);
        unsafe {
            assert_eq!(xm_call_video_pop(&*port).len, 0);
        }
        assert_eq!(rx.keyframe_request(), Some(7));
        rx.0.queue.lock().unwrap().last_request = Some(Instant::now() - Duration::from_secs(2));
        assert_eq!(rx.keyframe_request(), Some(7)); // retry even if the peer is silent
        let mut next = frame(7, 3, true);
        next.has_codec_config = false;
        next.payload = vec![0, 0, 1, 0x65, 0x88];
        rx.push(next);
        unsafe {
            let result = xm_call_video_pop(&*port);
            assert_eq!((result.flags, result.len), (7, expected.len()));
            assert_eq!(
                std::slice::from_raw_parts(result.bytes, result.len),
                &expected
            );
            xm_call_video_frame_free(result);
        }
    }

    #[test]
    fn ios_call_video_resumes_prediction_and_paces_only_while_the_peer_sends() {
        let (port, rx) = receive_only(7, Arc::new(AtomicBool::new(true)));
        let initial = Instant::now();
        let keyframe = |index| {
            let mut unit = frame(7, index, true);
            unit.payload = vec![
                0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xce, 0, 0, 1, 0x65, 0x88,
            ];
            unit
        };
        let lost_prediction = |index| {
            let mut unit = frame(7, index, false);
            unit.prior_frames_dropped = true;
            unit
        };
        rx.push_at(keyframe(1), initial);
        unsafe {
            xm_call_video_frame_free(xm_call_video_pop(&*port));
        }
        rx.push_at(lost_prediction(3), initial);
        unsafe {
            assert_eq!(xm_call_video_pop(&*port).len, 0);
        }
        assert_eq!(rx.keyframe_request_at(initial), Some(7));

        rx.push_at(frame(7, 4, false), initial + PREDICTION_HOLD);
        unsafe {
            let prediction = xm_call_video_pop(&*port);
            assert_eq!((prediction.len, prediction.flags), (100, 0));
            xm_call_video_frame_free(prediction);
        }
        assert_eq!(
            rx.keyframe_request_at(initial + Duration::from_millis(1199)),
            None
        );
        assert_eq!(
            rx.keyframe_request_at(initial + RESUMED_KEYFRAME_SPACING),
            Some(7)
        );
        let resumed_at = initial + RESUMED_KEYFRAME_SPACING * 2;
        assert_eq!(
            rx.keyframe_request_at(resumed_at),
            None,
            "do not retry into peer silence"
        );

        rx.push_at(lost_prediction(6), resumed_at);
        unsafe {
            let prediction = xm_call_video_pop(&*port);
            assert_eq!(
                prediction.flags, 0,
                "further loss must not reopen the startup hold"
            );
            assert_eq!(prediction.len, 100);
            xm_call_video_frame_free(prediction);
        }
        assert_eq!(rx.keyframe_request_at(resumed_at), Some(7));

        rx.push_at(frame(7, 7, false), resumed_at + Duration::from_millis(20));
        rx.push_at(keyframe(8), resumed_at + Duration::from_millis(40));
        assert_eq!(
            rx.keyframe_request_at(resumed_at + RESUMED_KEYFRAME_SPACING),
            None,
            "an admitted full keyframe cancels pending background requests"
        );
        unsafe {
            xm_call_video_frame_free(xm_call_video_pop(&*port));
            let clean = xm_call_video_pop(&*port);
            assert_eq!(clean.flags, 7);
            xm_call_video_frame_free(clean);
            xm_call_video_resync(&*port);
        }
        assert!(rx.0.queue.lock().unwrap().loss_recovery.is_none());
        rx.push(frame(7, 9, false));
        unsafe {
            assert_eq!(xm_call_video_pop(&*port).len, 0);
        }
    }

    #[test]
    fn ios_call_video_bounds_scopes_and_recovers_from_backpressure() {
        let allowed = Arc::new(AtomicBool::new(true));
        let (port, rx) = receive_only(7, allowed.clone());
        let ptr = &*port;
        rx.push(frame(8, 1, true));
        rx.push(frame(7, 1, false));
        assert_eq!(rx.keyframe_request(), Some(7));
        unsafe {
            assert_eq!(xm_call_video_pop(ptr).len, 0);
        }
        rx.push(frame(7, 1, true));
        rx.push(frame(7, 1, true));
        unsafe {
            let first = xm_call_video_pop(ptr);
            assert_eq!((first.len, first.flags, first.codec), (100, 7, 9));
            xm_call_video_frame_free(first);
            assert_eq!(xm_call_video_pop(ptr).len, 0);
        }
        for index in 2..10 {
            rx.push(frame(7, index, false));
        }
        unsafe {
            assert_eq!(xm_call_video_pop(ptr).len, 0);
        }
        rx.push(frame(7, 10, true));
        unsafe {
            let result = xm_call_video_pop(ptr);
            assert_eq!(result.flags, 7);
            xm_call_video_frame_free(result);
            xm_call_video_resync(ptr);
        }
        rx.push(frame(7, 11, true));
        allowed.store(false, Ordering::Release);
        unsafe {
            assert_eq!(xm_call_video_pop(ptr).len, 0);
        }
    }
}
