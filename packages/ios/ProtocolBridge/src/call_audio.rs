//! Bounded PCM exchange between the iOS audio graph and the Rust call runtime.
//! Audio frames, not keys, routes, or server replies, cross the device ABI.
//! The only exported constructor is a local codec preview with capture disabled.

use anyhow::{anyhow, ensure, Result};
use std::{
    collections::VecDeque,
    f32::consts::TAU,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc::{self, Receiver, SyncSender},
        Arc, Mutex,
    },
};
use wechat_calls::{
    audio::{AudioDecoder, AudioEncoder, AudioFormat},
    native_media::{DirectAudioFrame, SubmissionGate},
    opus::{OpusDecoder, OpusEncoder},
};

pub const SAMPLE_RATE: u32 = 16_000;
pub const FRAME_SAMPLES: usize = 320;
const CAPTURE_CAPACITY: usize = 4;
const PLAYBACK_CAPACITY: usize = 6;
const PREVIEW_FRAMES: usize = 34;
type Frame = [i16; FRAME_SAMPLES];

pub struct CaptureFrame {
    generation: u32,
    samples: Frame,
}

impl DirectAudioFrame for CaptureFrame {
    fn generation(&self) -> u32 {
        self.generation
    }

    fn samples(&self) -> &[i16] {
        &self.samples
    }
}

struct PipeState {
    playback: VecDeque<Frame>,
    playback_capacity: usize,
    last_offset: Option<u64>,
}

struct Pipe {
    authority: Arc<AtomicBool>,
    closed: AtomicBool,
    owns_capture: bool,
    // A single atomic publishes the epoch and capture-enabled flag together.
    // A tap must not see a new epoch paired with a stale unmuted flag.
    capture_binding: AtomicU64,
    submission: SubmissionGate,
    buffer: Mutex<PipeState>,
    captured: SyncSender<CaptureFrame>,
}

impl Pipe {
    fn active(&self) -> bool {
        !self.closed.load(Ordering::Acquire) && self.authority.load(Ordering::Acquire)
    }

    fn capture_generation(&self) -> u32 {
        let current = self.capture_binding.load(Ordering::Acquire);
        if self.owns_capture && self.active() && current & 1 == 1 {
            (current >> 1) as u32
        } else {
            0
        }
    }

    fn close(&self) {
        // Silence the device and stop admitting frames before waiting for an
        // uplink handoff. A render callback can still hold part of its last
        // frame, so it must see the closed bit even if the queue is busy.
        self.closed.store(true, Ordering::Release);
        if let Ok(mut state) = self.buffer.lock() {
            state.playback.clear();
        }
        // Don't hold the PCM buffer across the barrier: mute takes the locks
        // in the opposite order. Return only after entered handoffs finish.
        let _ = self.submission.submit(|| Ok(true), || Ok(()));
    }
}

/// Device half, owned by the AVAudioEngine graph. Stop invalidates both ends.
pub struct XMCallAudioPort(Arc<Pipe>);

/// Media half. The owning Rust actor passes the returned capture receiver to
/// the upstream direct media worker. Check generation before each handoff.
#[derive(Clone)]
pub struct CallAudioMedia(Arc<Pipe>);

fn make_pipe(
    authority: Arc<AtomicBool>,
    owns_capture: bool,
    playback_capacity: usize,
) -> (Box<XMCallAudioPort>, CallAudioMedia, Receiver<CaptureFrame>) {
    let (captured, receiver) = mpsc::sync_channel(CAPTURE_CAPACITY);
    let pipe = Arc::new(Pipe {
        authority,
        closed: AtomicBool::new(false),
        owns_capture,
        capture_binding: AtomicU64::new(1 << 1),
        submission: SubmissionGate::default(),
        buffer: Mutex::new(PipeState {
            playback: VecDeque::with_capacity(playback_capacity),
            playback_capacity,
            last_offset: None,
        }),
        captured,
    });
    (
        Box::new(XMCallAudioPort(pipe.clone())),
        CallAudioMedia(pipe),
        receiver,
    )
}

/// Only the Rust call owner may create a duplex device port. The microphone
/// starts muted; permission and an explicit local unmute are separate gates.
pub fn duplex(
    authority: Arc<AtomicBool>,
) -> (Box<XMCallAudioPort>, CallAudioMedia, Receiver<CaptureFrame>) {
    make_pipe(authority, true, PLAYBACK_CAPACITY)
}

impl CallAudioMedia {
    pub(crate) fn capture_binding(&self) -> (u32, bool) {
        let binding = self.0.capture_binding.load(Ordering::Acquire);
        ((binding >> 1) as u32, binding & 1 == 1)
    }

    pub(crate) fn active_capture_binding(&self) -> Option<(u32, bool)> {
        (self.0.owns_capture && self.0.active()).then(|| self.capture_binding())
    }

    pub fn generation(&self) -> u32 {
        (self.0.capture_binding.load(Ordering::Acquire) >> 1) as u32
    }

    /// Not a socket authorization by itself. Integrate this with the
    /// upstream submission gate and recheck the call owner's relay scope.
    pub fn frame_current(&self, frame: &CaptureFrame) -> bool {
        self.0.capture_generation() == frame.generation
    }

    pub fn receive(&self, monotonic_sample: u64, samples: &[i16]) -> bool {
        let Ok(frame) = <&Frame>::try_from(samples) else {
            return false;
        };
        let Ok(mut queue) = self.0.buffer.lock() else {
            return false;
        };
        if !self.0.active()
            || queue
                .last_offset
                .is_some_and(|last| monotonic_sample <= last)
        {
            return false;
        }
        if queue.playback.len() == queue.playback_capacity {
            // Drop stale audio; never grow latency to preserve an old frame.
            queue.playback.pop_front();
        }
        queue.last_offset = Some(monotonic_sample);
        queue.playback.push_back(*frame);
        true
    }

    pub fn close(&self) {
        self.0.close();
    }

    /// The call owner still supplies account/relay authority and a nonblocking
    /// handoff. Serialize its final check with mute and stop.
    pub fn submit<T>(
        &self,
        frames: &[&CaptureFrame],
        authorized: impl FnOnce() -> bool,
        handoff: impl FnOnce() -> Result<T>,
    ) -> Result<Option<T>> {
        self.0.submission.submit(
            || {
                Ok(self.0.active()
                    && authorized()
                    && frames.iter().all(|frame| self.frame_current(frame)))
            },
            handoff,
        )
    }
}

impl XMCallAudioPort {
    fn render_frame(&self, output: &mut Frame) -> bool {
        // Audio callbacks must never wait on the media producer.
        let Ok(mut queue) = self.0.buffer.try_lock() else {
            return false;
        };
        if !self.0.active() {
            return false;
        }
        if let Some(next) = queue.playback.pop_front() {
            *output = next;
            return true;
        }
        false
    }

    fn capture(&self, generation: u32, pcm: &Frame) -> bool {
        let Ok(_gate) = self.0.buffer.try_lock() else {
            return false;
        };
        generation != 0
            && self.0.capture_generation() == generation
            && self
                .0
                .captured
                .try_send(CaptureFrame {
                    generation,
                    samples: *pcm,
                })
                .is_ok()
    }

    fn set_muted(&self, muted: bool) -> bool {
        self.0
            .submission
            .submit(
                || Ok(self.0.active() && self.0.owns_capture),
                || {
                    let _gate = self
                        .0
                        .buffer
                        .lock()
                        .map_err(|_| anyhow!("Audio pipe unavailable"))?;
                    let current = self.0.capture_binding.load(Ordering::Acquire);
                    let enabled = !muted;
                    if (current & 1 == 1) != enabled {
                        let Some(next) = ((current >> 1) as u32).checked_add(1) else {
                            self.0.closed.store(true, Ordering::Release);
                            return Ok(false);
                        };
                        self.0.capture_binding.store(
                            (u64::from(next) << 1) | u64::from(enabled),
                            Ordering::Release,
                        );
                    }
                    Ok(true)
                },
            )
            .ok()
            .flatten()
            == Some(true)
    }
}

fn preview() -> Result<Box<XMCallAudioPort>> {
    let format = AudioFormat::new(SAMPLE_RATE, 1, 20)?;
    ensure!(format.samples_per_frame() == FRAME_SAMPLES);
    let mut encoder = OpusEncoder::new(format, 20_000)?;
    let mut decoder = OpusDecoder::new(format)?;
    let (port, media, _) = make_pipe(Arc::new(AtomicBool::new(true)), false, PREVIEW_FRAMES);
    for index in 0..PREVIEW_FRAMES {
        let pcm = std::array::from_fn::<_, FRAME_SAMPLES, _>(|sample| {
            let t = (index * FRAME_SAMPLES + sample) as f32 / SAMPLE_RATE as f32;
            let (onset, f) = if t < 0.34 {
                (0.02, 440.0)
            } else {
                (0.34, 554.37)
            };
            let since = t - onset;
            let envelope = (since / 0.025).min((0.26 - since) / 0.045).clamp(0.0, 1.0);
            (envelope * 3100.0 * (TAU * f * since).sin()) as i16
        });
        let encoded = encoder.encode(&pcm)?;
        let decoded = decoder.decode(&encoded)?;
        ensure!(
            media.receive((index * FRAME_SAMPLES) as u64, &decoded),
            anyhow!("Invalid preview audio")
        );
    }
    Ok(port)
}

#[no_mangle]
pub extern "C" fn xm_call_audio_preview_new() -> *mut XMCallAudioPort {
    preview().map_or(std::ptr::null_mut(), Box::into_raw)
}

/// All pointers must be valid; each data buffer covers exactly one frame.
#[no_mangle]
pub unsafe extern "C" fn xm_call_audio_render(
    port: *const XMCallAudioPort,
    output: *mut i16,
    count: usize,
) -> u8 {
    if count != FRAME_SAMPLES {
        return 0;
    }
    let (Some(port), Some(destination)) = (port.as_ref(), output.cast::<Frame>().as_mut()) else {
        return 0;
    };
    u8::from(port.render_frame(destination))
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_audio_capture(
    port: *const XMCallAudioPort,
    generation: u32,
    input: *const i16,
    count: usize,
) -> u8 {
    if count != FRAME_SAMPLES {
        return 0;
    }
    let (Some(port), Some(source)) = (port.as_ref(), input.cast::<Frame>().as_ref()) else {
        return 0;
    };
    u8::from(port.capture(generation, source))
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_audio_active(port: *const XMCallAudioPort) -> u8 {
    u8::from(port.as_ref().is_some_and(|port| port.0.active()))
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_audio_capture_generation(port: *const XMCallAudioPort) -> u32 {
    port.as_ref().map_or(0, |port| port.0.capture_generation())
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_audio_set_muted(port: *const XMCallAudioPort, muted: u8) -> u8 {
    u8::from(muted <= 1 && port.as_ref().is_some_and(|port| port.set_muted(muted == 1)))
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_audio_stop(port: *const XMCallAudioPort) {
    if let Some(port) = port.as_ref() {
        port.0.close();
    }
}

#[no_mangle]
pub unsafe extern "C" fn xm_call_audio_free(port: *mut XMCallAudioPort) {
    if !port.is_null() {
        let port = Box::from_raw(port);
        port.0.close();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        thread,
        time::{Duration, Instant},
    };

    #[test]
    fn call_audio_stop_silences_playback_before_waiting_for_uplink() {
        let (device, media, captured) = duplex(Arc::new(AtomicBool::new(true)));
        let pcm = [11; FRAME_SAMPLES];
        assert!(device.set_muted(false));
        let generation = device.0.capture_generation();
        assert!(device.capture(generation, &pcm));
        let stale = captured.try_recv().unwrap();
        assert!(device.capture(generation, &pcm));
        let frame = captured.try_recv().unwrap();
        assert!(media.receive(0, &pcm));

        let deadline = Duration::from_secs(2);
        let (entered_tx, entered_rx) = mpsc::channel();
        let (finish_tx, finish_rx) = mpsc::channel();
        let sender = media.clone();
        let uplink = thread::spawn(move || {
            sender.submit(
                &[&frame],
                || true,
                || {
                    entered_tx.send(()).unwrap();
                    finish_rx.recv_timeout(deadline)?;
                    Ok(())
                },
            )
        });
        entered_rx.recv_timeout(deadline).unwrap();

        let (stopped_tx, stopped_rx) = mpsc::channel();
        let shutdown = media.clone();
        let stop = thread::spawn(move || {
            shutdown.close();
            stopped_tx.send(()).unwrap();
        });
        let wait_until = Instant::now() + Duration::from_secs(1);
        while Instant::now() < wait_until {
            if !device.0.active()
                && device
                    .0
                    .buffer
                    .try_lock()
                    .is_ok_and(|state| state.playback.is_empty())
            {
                break;
            }
            thread::sleep(Duration::from_millis(1));
        }
        let inactive = !device.0.active();
        let mut rendered = [0; FRAME_SAMPLES];
        let silenced = !device.render_frame(&mut rendered);
        let ignored_receive = !media.receive(FRAME_SAMPLES as u64, &pcm);
        let ignored_capture = !device.capture(generation, &pcm);
        let queue_empty = device.0.buffer.lock().unwrap().playback.is_empty();
        let waits_for_handoff = matches!(stopped_rx.try_recv(), Err(mpsc::TryRecvError::Empty));
        finish_tx.send(()).unwrap();
        assert_eq!(uplink.join().unwrap().unwrap(), Some(()));
        stop.join().unwrap();

        assert!(inactive && silenced && ignored_receive && ignored_capture && queue_empty);
        assert!(waits_for_handoff, "stop acknowledged an unfinished handoff");
        assert_eq!(
            media
                .submit(
                    &[&stale],
                    || true,
                    || -> Result<()> { panic!("retired frame submitted after stop") }
                )
                .unwrap(),
            None
        );
    }

    #[test]
    fn call_audio_bounds_routes_audio_and_fences_old_capture() {
        let authorized = Arc::new(AtomicBool::new(true));
        let (device, media, receive) = duplex(authorized.clone());
        let pcm = [11; FRAME_SAMPLES];
        assert_eq!(device.0.capture_generation(), 0);
        assert!(!device.capture(media.generation(), &pcm));
        assert!(device.set_muted(false));
        let generation = device.0.capture_generation();
        for _ in 0..CAPTURE_CAPACITY {
            assert!(device.capture(generation, &pcm));
        }
        assert!(!device.capture(generation, &pcm));
        let first = receive.try_recv().unwrap();
        assert!(media.frame_current(&first));
        assert_eq!(first.samples(), &pcm);
        assert_eq!(media.submit(&[&first], || true, || Ok(1)).unwrap(), Some(1));
        assert!(device.set_muted(true));
        assert!(!media.frame_current(&first));
        assert_eq!(media.submit(&[&first], || true, || Ok(1)).unwrap(), None);
        assert!(device.set_muted(false));
        assert!(!device.capture(generation, &pcm));
        assert!(device.capture(device.0.capture_generation(), &pcm));

        for i in 0..PLAYBACK_CAPACITY + 2 {
            assert!(media.receive((i * FRAME_SAMPLES) as u64, &[i as i16; FRAME_SAMPLES]));
        }
        assert!(!media.receive(0, &pcm));
        assert!(!media.receive(3000, &pcm[..319]));
        let mut out = [0; FRAME_SAMPLES];
        assert!(device.render_frame(&mut out));
        assert_eq!(out, [2; FRAME_SAMPLES], "discard the oldest full frames");
        authorized.store(false, Ordering::Release);
        assert!(!device.render_frame(&mut out));
        assert!(!media.receive(9999, &pcm));
        assert!(!device.capture(media.generation(), &pcm));
    }

    #[test]
    fn call_audio_local_preview_reuses_opus_and_never_captures() {
        let port = preview().unwrap();
        let mut out = [0; FRAME_SAMPLES];
        assert!(!port.set_muted(false));
        assert!(!port.capture(1, &out));
        let mut peak = 0u16;
        for _ in 0..PREVIEW_FRAMES {
            assert!(port.render_frame(&mut out));
            peak = peak.max(
                out.iter()
                    .map(|sample| sample.unsigned_abs())
                    .max()
                    .unwrap(),
            );
        }
        assert!((700..8000).contains(&peak));
        assert!(!port.render_frame(&mut out));
        port.0.close();
        assert!(!port.0.active());
    }
}
