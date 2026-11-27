//! Bounded bridge for already authenticated call video.
//! Only Annex-B access units and presentation metadata cross to iOS.

use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::{self, Receiver, SyncSender},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};
use wechat_calls::native_media::DirectVideoTx;
use wechat_protocol::calls::video_packet::{
    annexb_nalu_types, is_annexb_keyframe, ReassembledVideoFrame, VideoWireCodec,
};

const MAX_FRAME: usize = 512 * 1024;
const MAX_BYTES: usize = 2 * 1024 * 1024;
const MAX_FRAMES: usize = 6;

#[derive(Default)]
struct Queue {
    frames: VecDeque<(ReassembledVideoFrame, bool)>,
    bytes: usize,
    binding: Option<(u8, VideoWireCodec, u32, u32)>,
    need_keyframe: bool,
    last_request: Option<Instant>,
}

struct Video {
    peer: u16,
    active: Arc<AtomicBool>,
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

pub(crate) fn duplex(
    peer: u16,
    active: Arc<AtomicBool>,
    decoder_mask: u32,
) -> (
    Box<XMCallVideoPort>,
    Ingress,
    Option<Receiver<DirectVideoTx>>,
) {
    // Same decoder tiers as the upstream desktop; no guessed codec when the
    // negotiated peer did not advertise a supported one.
    let codec = if decoder_mask & 0xF0F0_0F00 != 0 {
        Some(VideoWireCodec::H265)
    } else if decoder_mask & 0x0F0F_F000 != 0 {
        Some(VideoWireCodec::H264)
    } else {
        None
    };
    let (camera, stream) = codec.map_or((None, None), |codec| {
        let (send, stream) = mpsc::sync_channel(3);
        (
            Some(Arc::new(Camera {
                codec,
                active: active.clone(),
                send,
                epoch: Instant::now(),
                state: Mutex::new(CameraState::default()),
                force_keyframe: AtomicBool::new(false),
            })),
            Some(stream),
        )
    });
    let (port, ingress) = bind(peer, active, camera);
    (port, ingress, stream)
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct CameraIntent {
    pub revision: u32,
    pub enabled: bool,
    pub mic: bool,
}

#[derive(Default)]
struct CameraState {
    revision: u32,
    wanted: bool,
    mic: bool,
    consumed: u32,
    open: u32,
    failed: bool,
    needs_idr: bool,
    last_ms: Option<u32>,
    disabled: bool,
}

pub(crate) struct Camera {
    codec: VideoWireCodec,
    active: Arc<AtomicBool>,
    epoch: Instant,
    send: SyncSender<DirectVideoTx>,
    state: Mutex<CameraState>,
    force_keyframe: AtomicBool,
}

impl Camera {
    pub(crate) fn next(&self) -> Option<CameraIntent> {
        self.av_snapshot().0
    }

    pub(crate) fn av_snapshot(&self) -> (Option<CameraIntent>, bool) {
        let Ok(state) = self.state.lock() else {
            return (None, false);
        };
        if !self.active.load(Ordering::Acquire) {
            return (None, false);
        }
        let pending = (state.revision != state.consumed).then_some(CameraIntent {
            revision: state.revision,
            enabled: state.wanted,
            mic: state.mic,
        });
        (pending, state.open != 0)
    }

    /// A changed conference capability can revoke the original encoder but
    /// cannot automatically select another encoder or restart the camera.
    pub(crate) fn retain_codec(&self, decoder_mask: u32) {
        let tier = if self.codec == VideoWireCodec::H265 {
            0xF0F0_0F00
        } else {
            0x0F0F_F000
        };
        if decoder_mask & tier != 0 {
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
        if !accepted {
            state.failed = true;
            state.wanted = false;
            state.open = 0;
        } else if intent.enabled && state.open == 0 && !state.disabled {
            state.open = intent.revision;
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
            || (only_if_wanted && state.revision == 0)
        {
            return false;
        }
        if !enabled && !only_if_wanted {
            state.open = 0;
        }
        let enabled = if only_if_wanted {
            state.wanted
        } else {
            enabled
        };
        if state.wanted == enabled && state.mic == mic && !state.failed {
            return true;
        }
        let Some(next) = state.revision.checked_add(1) else {
            state.open = 0;
            return false;
        };
        state.revision = next;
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

    fn push(&self, generation: u32, bytes: &[u8]) -> bool {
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
        let Ok(now) = u32::try_from(self.epoch.elapsed().as_millis()) else {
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

impl Video {
    fn reset(&self, queue: &mut Queue) {
        queue.frames.clear();
        queue.bytes = 0;
        queue.need_keyframe = true;
        self.request.store(true, Ordering::Release);
    }
}

impl Ingress {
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
        let video = &self.0;
        if !video.active.load(Ordering::Acquire)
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
        if !video.active.load(Ordering::Acquire) {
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
                video.reset(&mut queue);
            }
        }
        let length = frame.payload.len();
        if length == 0 || length > MAX_FRAME {
            video.reset(&mut queue);
            return;
        }
        if video.lost.swap(false, Ordering::AcqRel)
            || frame.prior_frames_dropped
            || queue.frames.len() >= MAX_FRAMES
            || queue.bytes + length > MAX_BYTES
        {
            video.reset(&mut queue);
        }
        let reset = queue.need_keyframe;
        if reset && !(frame.is_keyframe && frame.has_codec_config) {
            video.request.store(true, Ordering::Release);
            return;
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
        let video = &self.0;
        if !video.active.load(Ordering::Acquire) || !video.request.load(Ordering::Acquire) {
            return None;
        }
        let mut queue = video.queue.try_lock().ok()?;
        let now = Instant::now();
        if queue
            .last_request
            .is_some_and(|last| now.duration_since(last) < Duration::from_secs(1))
        {
            return None;
        }
        if !video.request.swap(false, Ordering::AcqRel) {
            return None;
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
    let Some(port) = port
        .as_ref()
        .filter(|port| port.0.active.load(Ordering::Acquire))
    else {
        return XMCallVideoFrame::empty();
    };
    let Ok(mut queue) = port.0.queue.lock() else {
        return XMCallVideoFrame::empty();
    };
    if !port.0.active.load(Ordering::Acquire) {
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

#[no_mangle]
pub unsafe extern "C" fn xm_call_video_resync(port: *const XMCallVideoPort) {
    if let Some(port) = port
        .as_ref()
        .filter(|port| port.0.active.load(Ordering::Acquire))
    {
        if let Ok(mut queue) = port.0.queue.lock() {
            port.0.reset(&mut queue);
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
pub unsafe extern "C" fn xm_call_video_camera_frame(
    port: *const XMCallVideoPort,
    generation: u32,
    bytes: *const u8,
    len: usize,
) -> u8 {
    let Some(bytes) = crate::checked_bytes(bytes, len, MAX_FRAME) else {
        return 0;
    };
    u8::from(
        port.as_ref()
            .and_then(|p| p.0.camera.as_ref())
            .is_some_and(|c| c.push(generation, bytes)),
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
    fn ios_camera_requires_exact_av_and_fences_physical_handoff() {
        let active = Arc::new(AtomicBool::new(true));
        assert!(duplex(7, active.clone(), 0).1.camera().is_none());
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
        assert!(!camera.push(offered.revision, &idr));
        camera.complete(offered, true);
        let generation = camera.generation();
        assert_ne!(generation, 0);
        assert!(!camera.push(generation, &p_slice));
        assert!(camera.push(generation, &idr));
        assert_eq!(queue.try_recv().unwrap().generation, generation);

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
        assert!(!camera.push(generation, &idr));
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
