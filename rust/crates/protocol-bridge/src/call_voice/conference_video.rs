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
    watched: Option<u16>,
    revision: u64,
    failed: bool,
}

#[derive(Clone, Default, PartialEq, Eq)]
pub(super) struct Watch {
    revision: u64,
    pub(super) member: Option<(u16, String)>,
}

impl Tracks {
    fn add(&mut self, member: u16, identity: String, generation: Option<u32>) {
        let Some(next) = self.next.checked_add(1) else {
            return;
        };
        self.next = next;
        let live = Arc::new(AtomicBool::new(true));
        let (_, ingress) = call_video::receive_only(member, live.clone());
        ingress.set_watching(false);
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

    fn select(&mut self, member: Option<u16>) -> bool {
        if self.watched == member {
            return true;
        }
        let Some(revision) = self.revision.checked_add(1) else {
            return false;
        };
        if let Some(old) = self.watched.and_then(|id| self.tracks.get(&id)) {
            old.ingress.set_watching(false);
        }
        self.revision = revision;
        self.watched = member;
        self.failed = false;
        true
    }

    fn watch(&self) -> Watch {
        Watch {
            revision: self.revision,
            member: self.watched.and_then(|id| {
                self.tracks
                    .get(&id)
                    .map(|track| (id, track.identity.clone()))
            }),
        }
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
            state.select(None);
            state.tracks.clear();
        }
    }
    /// Publish current roster choices without admitting frames before an ACK.
    pub(super) fn sync_choices(&self, candidates: &Sources) {
        let Ok(mut state) = self.tracks.lock() else {
            return;
        };
        if !self.active.load(Ordering::Acquire) {
            return;
        }
        if state.watched.is_some_and(|id| {
            state
                .tracks
                .get(&id)
                .is_none_or(|track| candidates.get(&id) != Some(&track.identity))
        }) {
            state.select(None);
        }
        state
            .tracks
            .retain(|id, track| candidates.get(id) == Some(&track.identity));
        for (&id, identity) in candidates.iter().take(LIMIT) {
            if !state.tracks.contains_key(&id) {
                state.add(id, identity.clone(), None);
            }
        }
    }

    fn select_ticket(&self, ticket: u32) -> bool {
        let Ok(mut state) = self.tracks.lock() else {
            return false;
        };
        if !self.active.load(Ordering::Acquire) {
            return false;
        }
        if ticket == 0 {
            return state.select(None);
        }
        let member = state
            .tracks
            .iter()
            .find_map(|(&id, track)| (track.ticket == ticket).then_some(id));
        member.is_some_and(|id| state.select(Some(id)))
    }

    pub(super) fn watch(&self) -> Option<Watch> {
        let state = self.tracks.lock().ok()?;
        self.active.load(Ordering::Acquire).then(|| state.watch())
    }

    pub(super) fn finish_watch(&self, watch: &Watch, accepted: bool) {
        let Ok(mut state) = self.tracks.lock() else {
            return;
        };
        // A late ACK cannot revive a user-paused or replaced track, including
        // an A -> B -> A selection while the first request was in flight.
        if !self.active.load(Ordering::Acquire) || state.watch() != *watch {
            return;
        }
        state.failed = !accepted;
        if accepted {
            if let Some(track) = state.watched.and_then(|id| state.tracks.get(&id)) {
                track.ingress.set_watching(true);
            }
        }
    }

    pub(super) fn watches_video(&self, member: u16) -> bool {
        self.tracks.lock().is_ok_and(|state| {
            self.active.load(Ordering::Acquire)
                && state.watched == Some(member)
                && state
                    .tracks
                    .get(&member)
                    .is_some_and(|t| t.ingress.is_watching())
        })
    }

    pub(super) fn push(&self, identity: &str, generation: u32, frame: ReassembledVideoFrame) {
        let Ok(mut state) = self.tracks.lock() else {
            return;
        };
        let member = frame.member_id;
        if !self.active.load(Ordering::Acquire) || state.watched != Some(member) {
            return;
        }
        let Some(track) = state
            .tracks
            .get_mut(&member)
            .filter(|t| t.identity == identity && t.ingress.is_watching())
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
                if let Some(new) = state.tracks.get(&member) {
                    new.ingress.set_watching(true);
                }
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
            .watched
            .and_then(|id| state.tracks.get(&id))?
            .ingress
            .keyframe_request()
    }
}

/// Choose one roster ticket to watch, or zero to pause all remote video.
/// Does not grant camera or microphone permission.
///
/// # Safety
/// `grid` must be null or a live retained conference video handle.
#[no_mangle]
pub unsafe extern "C" fn xm_conference_video_set_watching(
    grid: *const XMConferenceVideo,
    ticket: u32,
) -> u8 {
    u8::from(grid.as_ref().is_some_and(|g| g.select_ticket(ticket)))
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
        .find(|t| t.ticket == ticket && t.ingress.is_watching())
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
        room.sync_choices(&admitted);
        let mut out = [0; 9];
        unsafe {
            assert_eq!(
                xm_conference_video_tracks(&room, out.as_mut_ptr(), out.len()),
                2
            );
            assert!(xm_conference_video_port(&room, out[0]).is_null());
            assert_eq!(xm_conference_video_set_watching(&room, out[0]), 1);
            room.finish_watch(&room.watch().unwrap(), true);
            let first = xm_conference_video_port(&room, out[0]);
            assert!(!first.is_null());
            assert!(xm_conference_video_port(&room, out[1]).is_null());
            assert_eq!(call_video::xm_call_video_camera_codec(first), 0);
            room.push("previous-member", 1, frame(2));
            assert!(call_video::xm_call_video_pop(first).bytes.is_null());
            room.push("first", 1, frame(2));
            let shown = call_video::xm_call_video_pop(first);
            assert_eq!(shown.len, 30);
            call_video::xm_call_video_frame_free(shown);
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
            room.sync_choices(&Sources::from([(3, "second".into())]));
            assert_eq!(call_video::xm_call_video_active(current), 0);
            assert!(call_video::xm_call_video_pop(current).bytes.is_null());
            permit.store(false, Ordering::Release);
            room.close();
            assert_eq!(
                xm_conference_video_tracks(&room, out.as_mut_ptr(), out.len()),
                0
            );
            for port in [first, current] {
                call_video::xm_call_video_free(port);
            }
        }
    }

    #[test]
    fn group_watch_fences_late_ack_pause_and_reused_member_tickets() {
        let permit = Arc::new(AtomicBool::new(true));
        let room = XMConferenceVideo::new(permit.clone());
        room.sync_choices(&Sources::from([(2, "first".into()), (3, "second".into())]));
        let mut tickets = [0; 2];
        unsafe {
            assert_eq!(
                xm_conference_video_tracks(&room, tickets.as_mut_ptr(), 2),
                2
            );
            let [first, second] = tickets;
            assert_eq!(xm_conference_video_set_watching(&room, u32::MAX), 0);
            assert_eq!(xm_conference_video_set_watching(&room, first), 1);
            let old = room.watch().unwrap();
            assert_eq!(xm_conference_video_set_watching(&room, second), 1);
            assert_eq!(xm_conference_video_set_watching(&room, first), 1);
            room.finish_watch(&old, true);
            assert!(!room.watches_video(2));
            assert!(xm_conference_video_port(&room, first).is_null());
            room.finish_watch(&room.watch().unwrap(), true);
            let port = xm_conference_video_port(&room, first);
            assert!(!port.is_null());
            room.push("first", 1, frame(2));
            assert_eq!(xm_conference_video_set_watching(&room, 0), 1);
            assert!(call_video::xm_call_video_pop(port).bytes.is_null());
            assert!(room.keyframe_request().is_none());
            call_video::xm_call_video_free(port);

            assert_eq!(xm_conference_video_set_watching(&room, first), 1);
            let old_identity = room.watch().unwrap();
            room.sync_choices(&Sources::from([(2, "replacement".into())]));
            room.finish_watch(&old_identity, true);
            assert!(!room.watches_video(2));
            assert_eq!(xm_conference_video_set_watching(&room, first), 0);
            assert_eq!(
                xm_conference_video_tracks(&room, tickets.as_mut_ptr(), 2),
                1
            );
            assert_ne!(tickets[0], first);
            permit.store(false, Ordering::Release);
            assert_eq!(xm_conference_video_set_watching(&room, tickets[0]), 0);
        }
    }
}
