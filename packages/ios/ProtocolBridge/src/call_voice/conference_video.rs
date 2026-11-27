//! iOS video entries are ephemeral display tickets, not conference member IDs.
//! Member reuse, camera-off and departure retire a ticket and its video queue.
use super::*;
use crate::call_video::{Ingress, XMCallVideoPort};
use std::collections::BTreeMap;
use wechat_calls::session::ConferenceMember;

pub(super) type Sources = BTreeMap<u16, String>;
const LIMIT: usize = 9;

pub(super) fn desired(members: Vec<ConferenceMember>, own_member: u16) -> Sources {
    members
        .into_iter()
        .filter(|m| {
            m.member_id != own_member
                && m.status == 1
                && m.camera_enabled == Some(true)
                && !m.username.is_empty()
                && m.username.len() <= 128
                && !m.username.chars().any(char::is_control)
        })
        .map(|m| (m.member_id, m.username))
        .collect::<Sources>()
        .into_iter()
        .take(LIMIT)
        .collect()
}

struct Track {
    ticket: u32,
    identity: String,
    generation: Option<u32>,
    live: Arc<AtomicBool>,
    ingress: Ingress,
}

impl Drop for Track {
    fn drop(&mut self) {
        self.live.store(false, Ordering::Release);
    }
}

#[derive(Default)]
struct Tracks {
    next: u32,
    tracks: BTreeMap<u16, Track>,
    failed: bool,
}

impl Tracks {
    fn add(&mut self, member: u16, identity: String, generation: Option<u32>) {
        let Some(next) = self.next.checked_add(1) else {
            return;
        };
        self.next = next;
        let live = Arc::new(AtomicBool::new(true));
        let (_, ingress) = call_video::receive_only(member, live.clone());
        self.tracks.insert(
            member,
            Track {
                ticket: next,
                identity,
                generation,
                live,
                ingress,
            },
        );
    }
}

pub(crate) struct XMConferenceVideo {
    active: Arc<AtomicBool>,
    tracks: Arc<Mutex<Tracks>>,
}

impl XMConferenceVideo {
    pub(super) fn new(active: Arc<AtomicBool>) -> Self {
        Self {
            active,
            tracks: Arc::new(Mutex::new(Tracks::default())),
        }
    }
    pub(super) fn handle(&self) -> Box<Self> {
        Box::new(Self {
            active: self.active.clone(),
            tracks: self.tracks.clone(),
        })
    }
    pub(super) fn close(&self) {
        if let Ok(mut state) = self.tracks.lock() {
            state.tracks.clear();
        }
    }
    pub(super) fn forget_absent(&self, wanted: &Sources) {
        if let Ok(mut state) = self.tracks.lock() {
            state
                .tracks
                .retain(|id, track| wanted.get(id) == Some(&track.identity));
        }
    }
    pub(super) fn subscribed(&self, members: &Sources) {
        if let Ok(mut state) = self.tracks.lock() {
            if !self.active.load(Ordering::Acquire) {
                return;
            }
            state.failed = false;
            for (&member, identity) in members.iter().take(LIMIT) {
                if !state.tracks.contains_key(&member) {
                    state.add(member, identity.clone(), None);
                }
            }
        }
    }
    pub(super) fn failed(&self) {
        if let Ok(mut state) = self.tracks.lock() {
            state.failed = true;
        }
    }
    pub(super) fn push(&self, identity: &str, generation: u32, frame: ReassembledVideoFrame) {
        let Ok(mut state) = self.tracks.lock() else {
            return;
        };
        if !self.active.load(Ordering::Acquire) {
            return;
        }
        let member = frame.member_id;
        let Some(track) = state
            .tracks
            .get_mut(&member)
            .filter(|t| t.identity == identity)
        else {
            return;
        };
        if let Some(old) = track.generation {
            if generation < old {
                return;
            }
            if generation > old {
                let identity = track.identity.clone();
                state.tracks.remove(&member);
                state.add(member, identity, Some(generation));
            }
        } else {
            track.generation = Some(generation);
        }
        if let Some(track) = state.tracks.get(&member) {
            track.ingress.push(frame);
        }
    }
    pub(super) fn keyframe_request(&self) -> Option<u16> {
        let state = self.tracks.try_lock().ok()?;
        if !self.active.load(Ordering::Acquire) {
            return None;
        }
        state
            .tracks
            .values()
            .find_map(|track| track.ingress.keyframe_request())
    }
}

#[no_mangle]
pub unsafe extern "C" fn xm_conference_video_tracks(
    grid: *const XMConferenceVideo,
    out: *mut u32,
    capacity: usize,
) -> usize {
    let Some(grid) = grid.as_ref().filter(|g| g.active.load(Ordering::Acquire)) else {
        return 0;
    };
    let Ok(state) = grid.tracks.lock() else {
        return 0;
    };
    if out.is_null() || !grid.active.load(Ordering::Acquire) {
        return 0;
    }
    let count = capacity.min(state.tracks.len()).min(LIMIT);
    for (index, track) in state.tracks.values().take(count).enumerate() {
        out.add(index).write(track.ticket);
    }
    count
}

#[no_mangle]
pub unsafe extern "C" fn xm_conference_video_identity(
    grid: *const XMConferenceVideo,
    ticket: u32,
    out: *mut u8,
    capacity: usize,
) -> usize {
    let Some(grid) = grid.as_ref().filter(|g| g.active.load(Ordering::Acquire)) else {
        return 0;
    };
    let Ok(state) = grid.tracks.lock() else {
        return 0;
    };
    let Some(track) = state.tracks.values().find(|t| t.ticket == ticket) else {
        return 0;
    };
    let id = track.identity.as_bytes();
    if out.is_null() || id.len() > capacity || !grid.active.load(Ordering::Acquire) {
        return 0;
    }
    std::ptr::copy_nonoverlapping(id.as_ptr(), out, id.len());
    id.len()
}

#[no_mangle]
pub unsafe extern "C" fn xm_conference_video_port(
    grid: *const XMConferenceVideo,
    ticket: u32,
) -> *mut XMCallVideoPort {
    let Some(grid) = grid.as_ref().filter(|g| g.active.load(Ordering::Acquire)) else {
        return std::ptr::null_mut();
    };
    let Ok(state) = grid.tracks.lock() else {
        return std::ptr::null_mut();
    };
    if !grid.active.load(Ordering::Acquire) {
        return std::ptr::null_mut();
    }
    state
        .tracks
        .values()
        .find(|t| t.ticket == ticket)
        .map_or(std::ptr::null_mut(), |t| Box::into_raw(t.ingress.port()))
}

#[no_mangle]
pub unsafe extern "C" fn xm_conference_video_failed(grid: *const XMConferenceVideo) -> u8 {
    u8::from(
        grid.as_ref()
            .and_then(|g| g.tracks.lock().ok())
            .is_some_and(|state| state.failed),
    )
}

#[no_mangle]
pub unsafe extern "C" fn xm_conference_video_free(grid: *mut XMConferenceVideo) {
    if !grid.is_null() {
        drop(Box::from_raw(grid));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wechat_protocol::calls::video_packet::VideoWireCodec;

    fn camera(
        member_id: u16,
        username: &str,
        status: u32,
        camera_enabled: Option<bool>,
    ) -> ConferenceMember {
        ConferenceMember {
            member_id,
            username: username.into(),
            status,
            microphone_enabled: None,
            camera_enabled,
        }
    }

    fn frame(member_id: u16) -> ReassembledVideoFrame {
        ReassembledVideoFrame {
            codec: VideoWireCodec::H264,
            member_id,
            stream_id: 1,
            frame_index: 1,
            timestamp_ms: 100,
            orientation: 0,
            prior_frames_dropped: false,
            fec_recovered: false,
            is_keyframe: true,
            has_codec_config: true,
            payload: vec![1; 30],
        }
    }

    #[test]
    fn ios_group_video_fences_tracks_by_identity_generation_and_camera_status() {
        let permit = Arc::new(AtomicBool::new(true));
        let room = XMConferenceVideo::new(permit.clone());
        let admitted = desired(
            vec![
                camera(1, "own", 1, Some(true)),
                camera(2, "first", 1, Some(true)),
                camera(3, "second", 1, Some(true)),
                camera(4, "unknown-camera", 1, None),
                camera(5, "not-joined", 2, Some(true)),
            ],
            1,
        );
        assert_eq!(admitted.keys().copied().collect::<Vec<_>>(), [2, 3]);
        room.subscribed(&admitted);
        let mut out = [0; 9];
        unsafe {
            assert_eq!(
                xm_conference_video_tracks(&room, out.as_mut_ptr(), out.len()),
                2
            );
            let first = xm_conference_video_port(&room, out[0]);
            let second = xm_conference_video_port(&room, out[1]);
            assert!(!first.is_null() && !second.is_null());
            assert_eq!(call_video::xm_call_video_camera_codec(first), 0);
            room.push("previous-member", 1, frame(2));
            assert!(call_video::xm_call_video_pop(first).bytes.is_null());
            room.push("first", 1, frame(2));
            let shown = call_video::xm_call_video_pop(first);
            assert_eq!(shown.len, 30);
            call_video::xm_call_video_frame_free(shown);
            assert!(call_video::xm_call_video_pop(second).bytes.is_null());
            room.push("first", 2, frame(2));
            assert_eq!(call_video::xm_call_video_active(first), 0);
            let old = out[0];
            assert_eq!(
                xm_conference_video_tracks(&room, out.as_mut_ptr(), out.len()),
                2
            );
            assert_ne!(old, out[0]);
            assert!(xm_conference_video_port(&room, old).is_null());
            let current = xm_conference_video_port(&room, out[0]);
            room.forget_absent(&Sources::from([(3, "second".into())]));
            assert_eq!(call_video::xm_call_video_active(current), 0);
            assert!(call_video::xm_call_video_pop(current).bytes.is_null());
            permit.store(false, Ordering::Release);
            room.close();
            assert_eq!(call_video::xm_call_video_active(second), 0);
            assert_eq!(
                xm_conference_video_tracks(&room, out.as_mut_ptr(), out.len()),
                0
            );
            for port in [first, second, current] {
                call_video::xm_call_video_free(port);
            }
        }
    }
}
