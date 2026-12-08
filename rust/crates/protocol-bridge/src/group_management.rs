//! State for one selected ordinary room. Changing data never grants authority
//! to write: every write rechecks the exact room and its current membership.
use std::{
    collections::{BTreeSet, HashMap, HashSet},
    time::{Duration, Instant},
};

use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use wechat_protocol::{
    wire::{ContactRecord, RoomRoster},
    AccountLease, GroupDetail, GroupMutation,
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Intent {
    pub(crate) account: String,
    pub(crate) operation: String,
    pub(crate) expected_version: String,
    pub(crate) change: GroupMutation,
}

pub(crate) fn valid_room(room: &str) -> bool {
    room.strip_suffix("@chatroom")
        .is_some_and(|id| !id.is_empty() && !id.contains('@'))
        && wechat_protocol::ordinary_identity(room).is_ok()
        && crate::group_creation::valid_display(room)
}

impl Intent {
    pub(crate) fn valid_room_for(&self, own: &str) -> Option<&str> {
        let room = self.change.target().filter(|room| valid_room(room))?;
        let valid_input = match &self.change {
            GroupMutation::Rename { name, .. } => crate::group_creation::valid_display(name),
            GroupMutation::MyName { display_name, .. } => valid_my_name(display_name),
            GroupMutation::ClearAnnouncement { .. } | GroupMutation::Leave { .. } => true,
            GroupMutation::AddMembers { members, .. } => {
                members
                    .iter()
                    .all(|p| crate::contact_remark::valid_peer(p, own))
                    && members
                        .iter()
                        .map(|p| p.to_ascii_lowercase())
                        .collect::<HashSet<_>>()
                        .len()
                        == members.len()
            }
            GroupMutation::RemoveMembers { members, .. } => {
                members.iter().all(|p| {
                    !p.eq_ignore_ascii_case(own) && crate::group_creation::valid_display(p)
                }) && members
                    .iter()
                    .map(|p| p.to_ascii_lowercase())
                    .collect::<HashSet<_>>()
                    .len()
                    == members.len()
            }
            _ => false,
        };
        (self.account == own
            && crate::text_send::client_id(self.operation.as_bytes()) != 0
            && self.expected_version.len() == 64
            && self
                .expected_version
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
            && valid_input
            && self.change.validate(own).is_ok())
        .then_some(room)
    }
}

pub(crate) struct Snapshot {
    pub(crate) room: String,
    pub(crate) version: String,
    title: Option<String>,
    remark: Option<String>,
    saved_to_contacts: Option<bool>,
    my_name: Option<String>,
    announcement: Option<String>,
    announcement_detail: Option<Value>,
    ids: BTreeSet<String>,
    owner: Option<String>,
    admins: Option<BTreeSet<String>>,
    roster: Value,
}

pub(crate) enum RoomRead {
    Joined(Snapshot),
    Departed,
}

fn valid_my_name(value: &str) -> bool {
    value.is_empty() || crate::group_creation::valid_display(value)
}

pub(crate) fn valid_announcement(value: &str) -> bool {
    value.len() <= 16_384
        && !value.chars().any(|c| {
            (c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
                || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
}

/// An explicit contact flag or a full roster can attest absence. A partial
/// roster, missing flag or error can't. Conflicting evidence must be reread.
pub(crate) fn membership(
    contact: Option<&ContactRecord>,
    roster: Option<&RoomRoster>,
    own: &str,
    room: &str,
) -> Option<bool> {
    let contact = contact
        .filter(|contact| contact.username == room)
        .and_then(|contact| {
            use wechat_protocol::protobuf as p;
            let fields = p::decode(&contact.raw).ok()?;
            match p::optional(&fields, 85).ok()? {
                Some(p::Value::Varint(2)) => Some(false),
                Some(p::Value::Varint(1)) => Some(true),
                _ => None,
            }
        });
    let roster = roster
        .filter(|roster| roster.room_id == room)
        .and_then(|roster| {
            roster
                .full_member_ids
                .as_ref()
                .map(|ids| ids.iter().any(|id| id == own))
        });
    match (contact, roster) {
        (Some(a), Some(b)) if a != b => None,
        (a, b) => a.or(b),
    }
}

/// Only a plain-text, size-bounded display projection leaves Rust. The
/// sender/profile and opaque XML are not needed by the iPhone announcement.
pub(crate) fn announcement_view(detail: &GroupDetail, requested: &str) -> Option<Value> {
    if detail.group_id != requested
        || !valid_room(requested)
        || !valid_announcement(&detail.announcement)
    {
        return None;
    }
    Some(
        json!({"room":requested, "version":detail.version, "text":detail.announcement,
        "publishedAt":detail.published_at}),
    )
}

pub(crate) fn observe(
    contact: &ContactRecord,
    roster: RoomRoster,
    own: &str,
    requested: &str,
    detail: Option<GroupDetail>,
) -> Option<Snapshot> {
    if !valid_room(requested) || contact.username != requested || roster.room_id != requested {
        return None;
    }
    let ids: BTreeSet<_> = roster.full_member_ids.as_ref()?.iter().cloned().collect();
    if !ids.contains(own)
        || ids.len() != roster.full_member_ids.as_ref()?.len()
        || ids
            .iter()
            .any(|id| !crate::group_creation::valid_display(id))
    {
        return None;
    }
    let owner = roster
        .owner
        .as_ref()
        .filter(|id| ids.contains(*id))
        .cloned();
    let admins = roster
        .administrator_ids
        .as_ref()
        .filter(|list| list.iter().all(|id| ids.contains(id)))
        .map(|list| list.iter().cloned().collect::<BTreeSet<_>>());
    let title = contact
        .nickname
        .as_ref()
        .filter(|name| crate::group_creation::valid_display(name))
        .cloned();
    let my_name = roster
        .members
        .iter()
        .find(|row| row.username == own)
        .and_then(|row| {
            // A member detail row is authoritative for these fields, so an
            // omitted display name means cleared. A missing member row does
            // not confirm a clear or resolve an uncertain write.
            let name = row.room_display_name.as_deref().unwrap_or_default();
            valid_my_name(name).then(|| name.to_owned())
        });
    let announcement_detail = detail
        .as_ref()
        .and_then(|value| announcement_view(value, requested));
    let announcement = detail
        .filter(|_| announcement_detail.is_some())
        .map(|value| value.announcement);
    let basis = serde_json::to_vec(&(
        "mobile-room-edit-v2",
        own,
        requested,
        roster.version,
        &title,
        &ids,
        &owner,
        &admins,
        &my_name,
        &announcement,
    ))
    .ok()?;
    let remark = contact
        .remark
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty() && crate::group_creation::valid_display(s))
        .map(str::to_owned);
    let saved_to_contacts = wechat_ext_compat::group_ext::is_group_saved_to_contacts(contact);
    let view = crate::directory::roster(roster, requested)?;
    Some(Snapshot {
        room: requested.into(),
        version: format!("{:x}", Sha256::digest(basis)),
        title,
        remark,
        saved_to_contacts,
        my_name,
        announcement,
        announcement_detail,
        ids,
        owner,
        admins,
        roster: view,
    })
}

impl Snapshot {
    fn privileged(&self, own: &str) -> bool {
        self.owner.as_deref() == Some(own)
            || (self.owner.is_some() && self.admins.as_ref().is_some_and(|ids| ids.contains(own)))
    }

    pub(crate) fn view(&self, own: &str) -> Value {
        json!({"room":self.room,"version":self.version,"title":self.title,"remark":self.remark,
            "savedToContacts":self.saved_to_contacts,"roster":self.roster,
            "canRemove":self.privileged(own),"myName":self.my_name,"announcement":self.announcement,
            "announcementDetail":self.announcement_detail})
    }

    pub(crate) fn matches(&self, change: &GroupMutation) -> bool {
        change.target() == Some(&self.room)
            && match change {
                GroupMutation::Rename { name, .. } => self.title.as_ref() == Some(name),
                GroupMutation::MyName { display_name, .. } => {
                    self.my_name.as_ref() == Some(display_name)
                }
                GroupMutation::ClearAnnouncement { .. } => self.announcement.as_deref() == Some(""),
                GroupMutation::AddMembers { members, .. } => {
                    members.iter().all(|id| self.ids.contains(id))
                }
                GroupMutation::RemoveMembers { members, .. } => {
                    members.iter().all(|id| !self.ids.contains(id))
                }
                _ => false,
            }
    }

    pub(crate) fn permits(&self, change: &GroupMutation, own: &str) -> bool {
        if change.target() != Some(&self.room) || !self.ids.contains(own) || self.matches(change) {
            return false;
        }
        match change {
            GroupMutation::Rename { .. }
            | GroupMutation::MyName { .. }
            | GroupMutation::Leave { .. } => true,
            GroupMutation::ClearAnnouncement { .. } => {
                self.privileged(own)
                    && self
                        .announcement
                        .as_ref()
                        .is_some_and(|value| !value.is_empty())
            }
            GroupMutation::AddMembers { members, .. } => {
                members.iter().all(|id| !self.ids.contains(id))
            }
            GroupMutation::RemoveMembers { members, .. } => members.iter().all(|id| {
                id != own
                    && self.ids.contains(id)
                    && (self.owner.as_deref() == Some(own)
                        || (self.owner.as_ref().is_some_and(|owner| owner != id)
                            && self.admins.as_ref().is_some_and(|admins| {
                                admins.contains(own) && !admins.contains(id)
                            })))
            }),
            _ => false,
        }
    }
}

struct Proof {
    room: String,
    version: String,
    lease: AccountLease,
    observed_at: Instant,
}

#[derive(Default)]
pub(crate) struct State {
    proof: Option<Proof>,
    operations: HashSet<String>,
    held: HashMap<String, GroupMutation>,
}

impl State {
    pub(crate) fn forget(&mut self) {
        self.proof = None;
    }

    pub(crate) fn observed(&mut self, snapshot: &Snapshot, lease: AccountLease) {
        if self
            .held
            .get(&snapshot.room)
            .is_some_and(|change| snapshot.matches(change))
        {
            self.held.remove(&snapshot.room);
        }
        self.proof = Some(Proof {
            room: snapshot.room.clone(),
            version: snapshot.version.clone(),
            lease,
            observed_at: Instant::now(),
        });
    }

    pub(crate) fn admit(
        &mut self,
        room: &str,
        intent: &Intent,
    ) -> Result<AccountLease, &'static str> {
        if self.held.contains_key(room) || self.operations.contains(&intent.operation) {
            return Err("needs_review");
        }
        let Some(proof) = self.proof.take() else {
            return Err("not_submitted");
        };
        if proof.room != room
            || proof.version != intent.expected_version
            || !proof.lease.current()
            || proof.observed_at.elapsed() > Duration::from_secs(300)
            || self.operations.len() >= 512
        {
            return Err("not_submitted");
        }
        self.operations.insert(intent.operation.clone());
        Ok(proof.lease)
    }

    pub(crate) fn departed(&mut self, room: &str) {
        self.forget();
        if matches!(self.held.get(room), Some(GroupMutation::Leave { .. })) {
            self.held.remove(room);
        }
    }

    pub(crate) fn hold(&mut self, room: &str, change: GroupMutation) {
        self.held.insert(room.to_owned(), change);
        self.forget();
    }
}

pub(crate) fn outcome(
    intent: &Intent,
    status: &str,
    snapshot: Option<&Snapshot>,
    approval: bool,
) -> Value {
    json!({"operation":intent.operation,"status":status,"approvalRequired":approval,
        "observed":snapshot.map(|view| view.view(&intent.account))})
}

pub(crate) fn departed_outcome(intent: &Intent, room: &str) -> Value {
    json!({"operation":intent.operation,"status":"confirmed","approvalRequired":false,"departedRoom":room})
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::contact_remark::fixture_record;

    fn observe(
        contact: &ContactRecord,
        roster: RoomRoster,
        own: &str,
        room: &str,
    ) -> Option<Snapshot> {
        super::observe(contact, roster, own, room, None)
    }

    const ROOM: &str = "club@chatroom";

    fn roster() -> RoomRoster {
        RoomRoster {
            room_id: ROOM.into(),
            version: 3,
            members: vec![],
            full_member_ids: Some(vec![
                "owner".into(),
                "admin".into(),
                "member".into(),
                "member2".into(),
            ]),
            owner: Some("owner".into()),
            administrator_ids: Some(vec!["admin".into()]),
        }
    }

    fn remove(members: &[&str]) -> GroupMutation {
        GroupMutation::RemoveMembers {
            group_id: ROOM.into(),
            members: members.iter().map(|s| (*s).into()).collect(),
        }
    }

    #[test]
    fn group_management_observes_full_exact_membership_and_permissions() {
        let room = fixture_record(ROOM, "", 0, b"");
        assert!(observe(&room, roster(), "not_member", ROOM).is_none());
        assert!(observe(&room, roster(), "owner", "other@chatroom").is_none());
        assert!(observe(
            &room,
            RoomRoster {
                full_member_ids: None,
                ..roster()
            },
            "owner",
            ROOM
        )
        .is_none());
        let regular = observe(&room, roster(), "member", ROOM).unwrap();
        assert!(!regular.permits(&remove(&["member2"]), "member"));
        let owner = observe(&room, roster(), "owner", ROOM).unwrap();
        assert!(owner.permits(&remove(&["admin", "member2"]), "owner"));
        assert!(!owner.permits(&remove(&["owner"]), "owner"));
        assert!(!owner.permits(&remove(&["member", "not_member"]), "owner"));
        let admin = observe(&room, roster(), "admin", ROOM).unwrap();
        assert!(admin.permits(&remove(&["member"]), "admin"));
        assert!(!admin.permits(&remove(&["owner", "member"]), "admin"));
        let unclear = observe(
            &room,
            RoomRoster {
                administrator_ids: None,
                ..roster()
            },
            "admin",
            ROOM,
        )
        .unwrap();
        assert!(!unclear.permits(&remove(&["member"]), "admin"));
        assert_ne!(unclear.version, admin.version);
        assert_ne!(owner.version, admin.version);
    }

    #[test]
    fn group_management_only_confirms_a_complete_readback() {
        let before = ContactRecord {
            nickname: Some("旧群名".into()),
            ..fixture_record(ROOM, "", 0, b"")
        };
        let after = ContactRecord {
            nickname: Some("新群名".into()),
            ..before.clone()
        };
        let rename = GroupMutation::Rename {
            group_id: ROOM.into(),
            name: "新群名".into(),
        };
        let initial = observe(&before, roster(), "owner", ROOM).unwrap();
        let changed = observe(&after, roster(), "owner", ROOM).unwrap();
        assert!(initial.permits(&rename, "owner") && !initial.matches(&rename));
        assert!(changed.matches(&rename) && !changed.permits(&rename, "owner"));
        assert_ne!(changed.version, initial.version);
        let remove_both = remove(&["member", "member2"]);
        let partial = observe(
            &after,
            RoomRoster {
                full_member_ids: Some(vec!["owner".into(), "admin".into(), "member2".into()]),
                ..roster()
            },
            "owner",
            ROOM,
        )
        .unwrap();
        assert!(!partial.permits(&remove_both, "owner") && !partial.matches(&remove_both));
        let done = observe(
            &after,
            RoomRoster {
                full_member_ids: Some(vec!["owner".into(), "admin".into()]),
                ..roster()
            },
            "owner",
            ROOM,
        )
        .unwrap();
        assert!(done.matches(&remove_both));
        let add = GroupMutation::AddMembers {
            group_id: ROOM.into(),
            members: vec!["member".into(), "member2".into()],
        };
        assert!(done.permits(&add, "owner") && initial.matches(&add));
    }
    #[test]
    fn group_settings_requires_positive_departure_evidence() {
        use wechat_protocol::protobuf as p;
        let mut contact = fixture_record(ROOM, "", 0, b"");
        assert_eq!(membership(Some(&contact), None, "owner", ROOM), None);
        contact.raw = p::uint(85, 0);
        assert_eq!(membership(Some(&contact), None, "owner", ROOM), None);
        contact.raw = p::uint(85, 2);
        assert_eq!(membership(Some(&contact), None, "owner", ROOM), Some(false));
        assert_eq!(
            membership(Some(&contact), Some(&roster()), "owner", ROOM),
            None
        );
        assert_eq!(
            membership(Some(&contact), None, "owner", "other@chatroom"),
            None
        );
        let incomplete = RoomRoster {
            full_member_ids: None,
            ..roster()
        };
        assert_eq!(membership(None, Some(&incomplete), "owner", ROOM), None);
        let departed = RoomRoster {
            full_member_ids: Some(vec!["member".into()]),
            ..roster()
        };
        assert_eq!(
            membership(None, Some(&departed), "owner", ROOM),
            Some(false)
        );
        contact.raw = p::uint(85, 1);
        assert_eq!(
            membership(Some(&contact), Some(&departed), "owner", ROOM),
            None
        );
    }

    #[test]
    fn announcement_projection_is_exact_room_and_does_not_return_xml_or_editor() {
        let mut detail = GroupDetail {
            group_id: ROOM.into(),
            version: 8,
            announcement: "New notice".into(),
            editor: "non_display_leaf".into(),
            published_at: 88,
            status: 1,
            xml: "opaque_do_not_project".into(),
        };
        assert_eq!(
            announcement_view(&detail, ROOM),
            Some(json!({"room":ROOM,"version":8,"text":"New notice","publishedAt":88}))
        );
        assert!(announcement_view(&detail, "different@chatroom").is_none());
        detail.announcement.push('\u{202e}');
        assert!(announcement_view(&detail, ROOM).is_none());
    }

    #[test]
    fn group_roster_clear_my_name_requires_the_exact_detail_row() {
        use wechat_protocol::wire::RoomMember;
        let contact = fixture_record(ROOM, "", 0, b"");
        let mutation = GroupMutation::MyName {
            group_id: ROOM.into(),
            display_name: String::new(),
        };
        let missing = super::observe(&contact, roster(), "owner", ROOM, None).unwrap();
        assert_eq!(missing.view("owner")["myName"], Value::Null);
        assert!(!missing.matches(&mutation));

        let observed = |name: Option<&str>| RoomRoster {
            members: vec![RoomMember {
                username: "owner".into(),
                nickname: Some("Account Name".into()),
                room_display_name: name.map(str::to_owned),
                raw: vec![],
                flags: 0,
                opaque: None,
            }],
            ..roster()
        };
        let cleared = super::observe(&contact, observed(None), "owner", ROOM, None).unwrap();
        assert_eq!(cleared.view("owner")["myName"], "");
        assert!(cleared.matches(&mutation));
        assert_ne!(missing.version, cleared.version);
        let named = super::observe(
            &contact,
            observed(Some("Room nickname")),
            "owner",
            ROOM,
            None,
        )
        .unwrap();
        assert_eq!(named.view("owner")["myName"], "Room nickname");
        assert!(!named.matches(&mutation));
    }

    #[test]
    fn group_settings_distinguishes_unknown_empty_and_authorized_announcement() {
        use wechat_protocol::wire::RoomMember;
        let contact = fixture_record(ROOM, "", 0, b"");
        let my_record = || RoomMember {
            username: "owner".into(),
            nickname: Some("Account name".into()),
            room_display_name: Some("".into()),
            raw: vec![],
            flags: 0,
            opaque: None,
        };
        let read = |own, announcement: Option<&str>| {
            super::observe(
                &contact,
                RoomRoster {
                    members: vec![my_record()],
                    ..roster()
                },
                own,
                ROOM,
                announcement.map(|announcement| GroupDetail {
                    group_id: ROOM.into(),
                    version: 5,
                    announcement: announcement.into(),
                    editor: String::new(),
                    published_at: 0,
                    status: 0,
                    xml: String::new(),
                }),
            )
            .unwrap()
        };
        let clear = GroupMutation::ClearAnnouncement {
            group_id: ROOM.into(),
        };
        assert!(!read("owner", None).permits(&clear, "owner"));
        assert!(!read("owner", None).matches(&clear));
        let displayed = read("owner", Some("第一行\n第二行"));
        assert!(displayed.permits(&clear, "owner"));
        assert!(!read("member", Some("不可清空")).permits(&clear, "member"));
        assert!(read("owner", Some("")).matches(&clear));
        assert!(displayed.matches(&GroupMutation::MyName {
            group_id: ROOM.into(),
            display_name: String::new()
        }));
        assert!(!read("member", Some("")).matches(&GroupMutation::MyName {
            group_id: ROOM.into(),
            display_name: String::new()
        }));
    }
}
