//! Avatars take authenticated peer identity, never a URL from Swift.
use std::{
    collections::BTreeSet,
    time::{Duration, Instant},
};
use wechat_protocol::wire::RoomRoster;

pub(crate) const MAX_SOURCE: usize = 2 * 1024 * 1024;
pub(crate) const MAX_PREVIEW: usize = 128 * 1024;

pub(crate) fn valid_target(peer: &str, room: Option<&str>, own: &str) -> bool {
    let ordinary = |id: &str| {
        wechat_protocol::ordinary_identity(id).is_ok()
            && !id
                .chars()
                .any(|c| matches!(c, ':' | '/' | '\\' | '?' | '#' | '@'))
    };
    !peer.eq_ignore_ascii_case(own)
        && peer.len() <= 128
        && !wechat_ext_compat::peer_identity::is_builtin_peer(peer)
        && (if let Some(openim) = peer.strip_suffix("@openim") {
            ordinary(openim)
        } else if peer.contains('@') {
            room.is_none() && crate::group_management::valid_room(peer)
        } else {
            ordinary(peer)
        })
        && room.is_none_or(|room| {
            room.len() <= 128 && crate::group_management::valid_room(room) && room != peer
        })
}

pub(crate) struct RoomProof {
    generation: u64,
    room: String,
    members: BTreeSet<String>,
    expires: Instant,
}

impl RoomProof {
    pub(crate) fn from_roster(
        roster: RoomRoster,
        room: &str,
        own: &str,
        generation: u64,
        now: Instant,
    ) -> Option<Self> {
        if roster.room_id != room || generation == 0 {
            return None;
        }
        let roster = roster.full_member_ids?;
        let count = roster.len();
        if count > 10_000 {
            return None;
        }
        let members = roster.into_iter().collect::<BTreeSet<_>>();
        if members.len() != count || !members.contains(own) {
            return None;
        }
        Some(Self {
            generation,
            room: room.into(),
            members,
            expires: now + Duration::from_secs(30),
        })
    }

    pub(crate) fn contains(&self, peer: &str, room: &str, generation: u64, now: Instant) -> bool {
        self.room == room
            && self.generation == generation
            && self.expires > now
            && self.members.contains(peer)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ios_avatar_roster_requires_exact_scope_and_current_membership() {
        let now = Instant::now();
        let roster = |ids: Option<&[&str]>| RoomRoster {
            room_id: "sample@chatroom".into(),
            version: 1,
            members: vec![],
            full_member_ids: ids.map(|ids| ids.iter().map(|id| (*id).to_owned()).collect()),
            owner: None,
            administrator_ids: None,
        };
        let room = "sample@chatroom";
        for ids in [
            None,
            Some(&["peer"][..]),
            Some(&["own", "peer", "peer"][..]),
        ] {
            assert!(RoomProof::from_roster(roster(ids), room, "own", 7, now).is_none());
        }
        let proof =
            RoomProof::from_roster(roster(Some(&["own", "peer"])), room, "own", 7, now).unwrap();
        assert!(proof.contains("peer", room, 7, now));
        assert!(!proof.contains("Peer", room, 7, now));
        assert!(!proof.contains("peer", "other@chatroom", 7, now));
        assert!(!proof.contains("peer", room, 8, now));
        assert!(!proof.contains("peer", room, 7, now + Duration::from_secs(30)));
        assert!(valid_target("peer@openim", Some(room), "own"));
        assert!(!valid_target("OWN", None, "own"));
        assert!(!valid_target(room, Some(room), "own"));
        assert!(!valid_target("https://example.test", None, "own"));
    }

    #[test]
    fn ios_avatar_thumbnail_is_a_small_still_jpeg() {
        let mut input = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut input)
            .encode(
                &vec![128; 320 * 480 * 3],
                320,
                480,
                image::ExtendedColorType::Rgb8,
            )
            .unwrap();
        let output = crate::pictures::avatar_thumbnail(&input).unwrap();
        assert_eq!(
            image::guess_format(&output).unwrap(),
            image::ImageFormat::Jpeg
        );
        let info = wechat_ext_compat::still_image::inspect_still_image(&output).unwrap();
        assert_eq!((info.width, info.height, info.frames), (171, 256, 1));
        assert!(output.len() <= MAX_PREVIEW);
        assert!(crate::pictures::avatar_thumbnail(b"invalid").is_none());
    }
}
