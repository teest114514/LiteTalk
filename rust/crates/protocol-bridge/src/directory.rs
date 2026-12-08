//! Project only identity and display information from already authenticated
//! directory results. Never forward raw contacts, avatar URLs or opaque data.

use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use wechat_ext_compat::{
    business_contacts::business_contact_metadata, openim_ext::OpenImContactDetail, peer_identity,
};
use wechat_protocol::wire::{ContactLookup, ContactRecord, InitContactPage, RoomRoster};

fn identity(id: &str) -> bool {
    !id.is_empty() && id.len() <= 512 && !id.chars().any(|c| c.is_whitespace() || c.is_control())
}

fn label(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|s| {
        !s.is_empty()
            && s.len() <= 512
            && !s.chars().any(|c| {
                c.is_control() || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
            })
    })
}

pub(crate) fn page(page: InitContactPage, own: &str) -> Option<Value> {
    if page.usernames.len() > 10_000 || page.usernames.iter().any(|id| !identity(id)) {
        return None;
    }
    let ids: BTreeSet<_> = page.usernames.into_iter().filter(|id| id != own).collect();
    Some(json!({
        "contacts":page.contact_sequence, "rooms":page.room_sequence,
        "more":page.more, "identities":ids,
    }))
}

pub(crate) fn one_contact(result: ContactLookup, requested: &str) -> Option<ContactRecord> {
    if result.contacts.len() != 1 || !(result.results.is_empty() || result.results == [0]) {
        return None;
    }
    let entry = result.contacts.into_iter().next()?;
    if entry.username != requested || !identity(&entry.username) {
        return None;
    }
    Some(entry)
}

pub(crate) fn contact_view(entry: &ContactRecord) -> Value {
    let requested = entry.username.as_str();
    let mut view = names(
        requested,
        entry.remark.as_deref(),
        entry.nickname.as_deref(),
        entry.alias.as_deref(),
    );
    // ModContact full pronunciations, not initials. Malformed or missing
    // optional fields must not discard an otherwise usable authenticated contact.
    use wechat_protocol::protobuf as p;
    if let Ok(fields) = p::decode(&entry.raw) {
        for (number, key, source) in [
            (4, "nicknamePinyin", "nickname"),
            (12, "remarkPinyin", "remark"),
        ] {
            if view.get(source).is_none() {
                continue;
            }
            let nested = p::optional_data(&fields, number)
                .ok()
                .flatten()
                .and_then(|raw| p::decode(raw).ok());
            let text = nested
                .as_deref()
                .and_then(|f| p::optional_data(f, 1).ok().flatten())
                .and_then(|raw| std::str::from_utf8(raw).ok());
            if let Some(value) = label(text) {
                view[key] = json!(value);
            }
        }
    }
    if !peer_identity::is_builtin_peer(requested)
        && (!requested.contains('@') || requested.ends_with("@chatroom"))
    {
        if let Ok(flags) = wechat_ext_compat::contact_ops::thread_preference_flags(entry) {
            if let Some(pinned) = flags.pinned {
                view["pinned"] = json!(pinned);
            }
            if let Some(muted) = flags.muted {
                view["muted"] = json!(muted);
            }
        }
    }
    if !peer_identity::is_builtin_peer(requested) && !requested.contains('@') {
        if let Ok(extras) = wechat_ext_compat::contact_ops::contact_profile_extras(entry) {
            if let Some(sex) = extras.sex {
                view["sex"] = json!(sex);
            }
            if let Some(province) = extras.province {
                view["province"] = json!(province);
            }
            if let Some(city) = extras.city {
                view["city"] = json!(city);
            }
            if let Some(country) = extras.country {
                view["country"] = json!(country);
            }
            if let Some(signature) = extras.signature {
                view["signature"] = json!(signature);
            }
            if let Some(source) = extras.source {
                view["source"] = json!(source);
            }
            if let Some(create_time) = extras.contact_create_time {
                view["contactCreateTime"] = json!(create_time);
            }
            if let Some(privacy) = extras.friend_privacy {
                view["friendPrivacy"] = json!(privacy);
            }
        }
        if let Ok(ids) = wechat_ext_compat::contact_labels::label_ids(entry) {
            view["labelIds"] = json!(ids);
        }
        let metadata = business_contact_metadata(entry).ok().flatten();
        let kind = match metadata.as_ref().and_then(|row| row.service_type) {
            Some(0) => Some("official"),
            Some(1) => Some("service"),
            _ if metadata.is_some() || business_candidate(requested) => Some("other"),
            _ => None,
        };
        if let Some(kind) = kind {
            view["businessKind"] = json!(kind);
        }
    }
    view
}

fn names(id: &str, remark: Option<&str>, nickname: Option<&str>, alias: Option<&str>) -> Value {
    let remark = label(remark);
    let nickname = label(nickname);
    let alias = label(alias);
    let display = remark.or(nickname).unwrap_or(id);
    let mut view = json!({"id":id, "displayName":display});
    // Keep each source separate for name precedence and account-ID search.
    if let Some(remark) = remark {
        view["remark"] = json!(remark);
    }
    if let Some(nick) = nickname {
        view["nickname"] = json!(nick);
    }
    if let Some(alias) = alias {
        view["alias"] = json!(alias);
    }
    view
}

pub(crate) fn openim_view(row: &wechat_protocol::OpenImContact) -> Value {
    let mut view = names(
        &row.username,
        row.remark.as_deref(),
        row.nickname.as_deref(),
        None,
    );
    view["isOpenIM"] = json!(true);
    view
}

pub(crate) fn openim_detail_view(detail: &OpenImContactDetail, corp_name: Option<&str>) -> Value {
    let mut view = names(
        &detail.username,
        detail.remark.as_deref(),
        detail.nickname.as_deref(),
        None,
    );
    view["isOpenIM"] = json!(true);
    if let Some(corp) = label(corp_name) {
        view["corpName"] = json!(corp);
    }
    if let Some(app_id) = label(detail.app_id.as_deref()) {
        view["openIMAppId"] = json!(app_id);
    }
    if let Some(sex) = detail.sex.filter(|v| matches!(v, 1 | 2)) {
        view["sex"] = json!(sex);
    }
    let custom: Vec<Value> = detail
        .custom_info
        .iter()
        .filter_map(|item| {
            let title = label(Some(&item.title))?;
            let value = label(Some(&item.value))?;
            Some(json!({"title": title, "value": value}))
        })
        .collect();
    if !custom.is_empty() {
        view["customInfo"] = json!(custom);
    }
    view
}

pub(crate) fn valid_name_peers(peers: &[String], own: &str) -> bool {
    (1..=2).contains(&peers.len())
        && peers.iter().collect::<BTreeSet<_>>().len() == peers.len()
        && peers.iter().all(|id| {
            identity(id)
                && id.len() <= 256
                && !id.eq_ignore_ascii_case(own)
                && !peer_identity::is_builtin_peer(id)
                && if let Some((prefix, suffix)) = id.split_once('@') {
                    !prefix.is_empty()
                        && match suffix {
                            "openim" => peers.len() == 1,
                            "chatroom" | "im.chatroom" | "qy_g" => true,
                            _ => false,
                        }
                } else {
                    true
                }
        })
}

/// Code 1 is an unavailable lookup slot, never evidence of deletion.
fn exact_name_records(result: ContactLookup, peers: &[String]) -> Option<Vec<ContactRecord>> {
    if result.contacts.len() > peers.len()
        || !(result.results.is_empty()
            || result.results.len() == peers.len()
                && result.results.iter().all(|code| matches!(code, 0 | 1)))
    {
        return None;
    }
    let mut seen = BTreeSet::new();
    let mut rows = Vec::new();
    for row in result.contacts {
        let index = peers.iter().position(|id| *id == row.username)?;
        if !seen.insert(index) || result.results.get(index).is_some_and(|code| *code != 0) {
            return None;
        }
        rows.push(row);
    }
    Some(rows)
}

pub(crate) fn name_contacts(result: ContactLookup, peers: &[String]) -> Option<Value> {
    Some(json!(exact_name_records(result, peers)?
        .iter()
        .map(contact_view)
        .collect::<Vec<_>>()))
}

pub(crate) fn contact(result: ContactLookup, requested: &str) -> Option<Value> {
    one_contact(result, requested).as_ref().map(contact_view)
}

/// The signed-in display label comes only from the exact self record's
/// nickname, not its remark, alias, avatar, or a caller-supplied peer ID.
pub(crate) fn own_account_nickname(result: ContactLookup, own: &str) -> Option<Value> {
    let row = one_contact(result, own)?;
    let nickname = label(row.nickname.as_deref()).filter(|value| *value != own);
    Some(json!({"kind":"account_profile", "account":own, "ownNickname":nickname}))
}

pub(crate) fn business_candidate(id: &str) -> bool {
    !peer_identity::is_builtin_peer(id)
        && id.strip_prefix("gh_").is_some_and(|suffix| {
            !suffix.is_empty()
                && suffix.len() <= 125
                && suffix
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_')
        })
}

pub(crate) fn valid_conversation_peers(peers: &[String], own: &str) -> bool {
    (1..=2).contains(&peers.len())
        && peers
            .iter()
            .all(|id| !id.eq_ignore_ascii_case(own) && business_candidate(id))
        && peers.iter().collect::<BTreeSet<_>>().len() == peers.len()
}

pub(crate) fn conversation_contacts(result: ContactLookup, peers: &[String]) -> Option<Value> {
    let mut rows = exact_name_records(result, peers)?;
    rows.sort_unstable_by(|left, right| left.username.cmp(&right.username));
    Some(json!(rows.iter().map(contact_view).collect::<Vec<_>>()))
}

/// Identifier-only classification for cached history. This does not grant
/// contact membership or tell official and service accounts apart.
#[no_mangle]
pub unsafe extern "C" fn xm_conversation_peer_family(input: *const u8, len: usize) -> u8 {
    if input.is_null() || !(1..=512).contains(&len) {
        return 0;
    }
    let Ok(id) = std::str::from_utf8(std::slice::from_raw_parts(input, len)) else {
        return 0;
    };
    if !identity(id) {
        return 0;
    }
    if peer_identity::is_builtin_peer(id) {
        1
    } else if peer_identity::is_group_peer(id) {
        2
    } else if business_candidate(id) {
        3
    } else if id.starts_with("gh_") {
        5
    } else {
        4
    }
}

pub(crate) fn roster(result: RoomRoster, requested: &str) -> Option<Value> {
    if result.room_id != requested
        || !identity(requested)
        || !requested.ends_with("@chatroom")
        || result.members.len() > 10_000
    {
        return None;
    }
    let mut names = BTreeMap::new();
    for row in &result.members {
        if !identity(&row.username)
            || names
                .insert(
                    row.username.as_str(),
                    (
                        label(row.room_display_name.as_deref()),
                        label(row.nickname.as_deref()),
                    ),
                )
                .is_some()
        {
            return None;
        }
    }
    let complete = result.full_member_ids.is_some();
    let ids = if let Some(ids) = result.full_member_ids.as_ref() {
        if ids.len() > 10_000 || ids.iter().any(|id| !identity(id)) {
            return None;
        }
        let unique: BTreeSet<_> = ids.iter().map(String::as_str).collect();
        if unique.len() != ids.len() {
            return None;
        }
        unique
    } else {
        names.keys().copied().collect()
    };
    let admins: BTreeSet<_> = result
        .administrator_ids
        .as_deref()
        .unwrap_or(&[])
        .iter()
        .map(String::as_str)
        .collect();
    let members: Vec<_> = ids
        .into_iter()
        .map(|id| {
            let role = if result.owner.as_deref() == Some(id) {
                Some("owner")
            } else if admins.contains(id) {
                Some("admin")
            } else {
                None
            };
            let reported = names.get(id).copied();
            let (room_name, nickname) = reported.unwrap_or_default();
            let display = room_name.or(nickname).unwrap_or(id);
            let mut view = json!({"id":id, "displayName":display, "role":role});
            if room_name.is_none() && nickname.is_some() {
                view["displaysNickname"] = json!(true);
            }
            // The verified ID list can contain members absent from the detail
            // rows. That absence is not a cleared group display name.
            if reported.is_none() {
                view["nameNotReported"] = json!(true);
            }
            if let Some(nick) = nickname.filter(|nick| *nick != display && *nick != id) {
                view["nickname"] = json!(nick);
            }
            view
        })
        .collect();
    Some(
        json!({"room":requested, "version":result.version, "complete":complete, "members":members}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use wechat_protocol::wire::RoomMember;

    #[test]
    fn ios_conversation_categories_require_exact_business_evidence_and_batch_scope() {
        use wechat_protocol::{protobuf as p, wire};
        let record = |id: &str, verify, external: &[u8]| {
            wire::decode_contact_record(
                &p::message(&[
                    p::bytes(1, &p::bytes(1, id.as_bytes())),
                    p::uint(24, verify),
                    p::bytes(42, &p::bytes(2, external)),
                ])
                .unwrap(),
            )
            .unwrap()
        };
        let official = record("gh_fixture", 8, br#"{"ServiceType":0}"#);
        let service = record("gh_service", 8, br#"{"ServiceType":1,"private":"sealed"}"#);
        let ambiguous = record("gh_other", 8, br#"{"ServiceType":"1"}"#);
        let not_verified = record("gh_unknown", 0, br#"{"ServiceType":1}"#);
        assert_eq!(contact_view(&official)["businessKind"], "official");
        assert_eq!(contact_view(&service)["businessKind"], "service");
        assert_eq!(contact_view(&ambiguous)["businessKind"], "other");
        assert_eq!(contact_view(&not_verified)["businessKind"], "other");
        let expected = vec!["gh_fixture".to_owned(), "gh_service".to_owned()];
        assert!(valid_conversation_peers(&expected, "owner"));
        assert!(!valid_conversation_peers(&expected, "GH_SERVICE"));
        assert!(!valid_conversation_peers(
            &["filehelper".to_owned()],
            "owner"
        ));
        let result = |contacts| ContactLookup {
            contacts,
            results: vec![0, 0],
        };
        assert!(
            conversation_contacts(result(vec![official.clone(), ambiguous]), &expected).is_none()
        );
        assert!(
            conversation_contacts(result(vec![official.clone(), official.clone()]), &expected)
                .is_none()
        );
        let view = conversation_contacts(result(vec![service, official]), &expected).unwrap();
        assert!(!view.to_string().contains("sealed"));
        assert_eq!(view[1]["businessKind"], "service");
        let verified = record("gh_fixture", 8, br#"{"ServiceType":0}"#);
        let partial = |results| ContactLookup {
            contacts: vec![verified.clone()],
            results,
        };
        let view = conversation_contacts(partial(vec![0, 1]), &expected).unwrap();
        assert_eq!(view.as_array().unwrap().len(), 1);
        assert_eq!(view[0]["businessKind"], "official");
        assert!(conversation_contacts(partial(vec![1, 0]), &expected).is_none());
        assert!(conversation_contacts(partial(vec![0, 2]), &expected).is_none());
        let mut oversized = expected;
        oversized.push("gh_third".to_owned());
        assert!(!valid_conversation_peers(&oversized, "owner"));
    }

    #[test]
    fn directory_pinyin_uses_full_fields_only_for_present_names() {
        use wechat_protocol::protobuf as p;
        let wrap = |field, text: &[u8]| p::bytes(field, &p::bytes(1, text));
        let mut row = ContactRecord {
            username: "peer".into(),
            nickname: Some("重庆".into()),
            remark: Some("区".into()),
            alias: None,
            small_avatar_url: None,
            large_avatar_url: None,
            raw: p::message(&[
                wrap(3, b"cq"),
                wrap(4, b"chongqing"),
                wrap(11, b"o"),
                wrap(12, b"ou"),
            ])
            .unwrap(),
        };
        assert_eq!(contact_view(&row)["nicknamePinyin"], "chongqing");
        assert_eq!(contact_view(&row)["remarkPinyin"], "ou");
        row.remark = None;
        assert!(contact_view(&row).get("remarkPinyin").is_none());
        row.raw = p::message(&[wrap(3, b"cq"), wrap(4, b"bad\x00")]).unwrap();
        assert!(contact_view(&row).get("nicknamePinyin").is_none());
    }

    #[test]
    fn ios_directory_names_keep_only_exact_safe_labels() {
        let row = ContactRecord {
            username: "peer".into(),
            remark: Some(" Local remark ".into()),
            nickname: Some("Nick".into()),
            alias: None,
            large_avatar_url: Some("https://private.test".into()),
            small_avatar_url: None,
            raw: vec![1, 2, 3],
        };
        let result = |code| ContactLookup {
            contacts: vec![row.clone()],
            results: vec![code],
        };
        assert!(contact(result(1), "peer").is_none());
        assert!(contact(result(0), "elsewhere").is_none());
        assert_eq!(
            contact(result(0), "peer").unwrap(),
            json!({"id":"peer","displayName":"Local remark","remark":"Local remark","nickname":"Nick"})
        );
        assert_eq!(
            names("peer", None, Some("Nick"), Some("Nick")),
            json!({"id":"peer","displayName":"Nick","nickname":"Nick","alias":"Nick"})
        );
        assert_eq!(
            names("wxid_peer", Some(" "), None, Some("SearchAlias")),
            json!({"id":"wxid_peer","displayName":"wxid_peer","alias":"SearchAlias"})
        );
        let peers = vec!["peer".to_owned(), "room@chatroom".to_owned()];
        assert!(valid_name_peers(&peers, "owner"));
        assert!(!valid_name_peers(&peers, "PEER"));
        assert!(!valid_name_peers(&["filehelper".into()], "owner"));
        assert!(!valid_name_peers(
            &["x@openim".into(), "peer".into()],
            "owner"
        ));
        assert!(valid_name_peers(&["x@openim".into()], "owner"));
        let pair = |contacts, results| ContactLookup { contacts, results };
        let exact = name_contacts(pair(vec![row.clone()], vec![0, 1]), &peers).unwrap();
        assert_eq!(exact[0]["displayName"], "Local remark");
        assert!(!exact.to_string().contains("private.test"));
        assert!(name_contacts(pair(vec![row.clone()], vec![1, 0]), &peers).is_none());
        assert!(name_contacts(pair(vec![row.clone(), row], vec![0, 0]), &peers).is_none());
        assert!(name_contacts(pair(vec![], vec![2, 0]), &peers).is_none());
        let openim = names(
            "x@openim",
            Some("\u{202e}unsafe"),
            Some("Nickname"),
            Some("Alias"),
        );
        assert_eq!(
            openim,
            json!({"id":"x@openim", "displayName":"Nickname", "nickname":"Nickname", "alias":"Alias"})
        );
    }

    #[test]
    fn own_account_nickname_projects_only_a_safe_exact_self_nickname() {
        let result = |id: &str, nick: Option<&str>, status| ContactLookup {
            contacts: vec![ContactRecord {
                username: id.to_owned(),
                nickname: nick.map(str::to_owned),
                remark: Some("not the nickname".into()),
                alias: Some("private_alias".into()),
                large_avatar_url: Some("https://private.invalid".into()),
                small_avatar_url: None,
                raw: vec![1, 2, 3],
            }],
            results: vec![status],
        };
        let valid =
            own_account_nickname(result("fixture_owner", Some(" 茗🌿 "), 0), "fixture_owner");
        assert_eq!(
            valid,
            Some(json!({"kind":"account_profile","account":"fixture_owner","ownNickname":"茗🌿"}))
        );
        let too_long = "界".repeat(171);
        for nick in [
            None,
            Some(" "),
            Some("fixture_owner"),
            Some("\u{202e}bad"),
            Some("a\nb"),
            Some(&too_long),
        ] {
            assert_eq!(
                own_account_nickname(result("fixture_owner", nick, 0), "fixture_owner"),
                Some(
                    json!({"kind":"account_profile","account":"fixture_owner","ownNickname":null})
                )
            );
        }
        for (id, status) in [
            ("fixture_other", 0),
            ("FIXTURE_OWNER", 0),
            ("fixture_owner", 1),
        ] {
            assert!(
                own_account_nickname(result(id, Some("Wrong"), status), "fixture_owner").is_none()
            );
        }
        let mut duplicate = result("fixture_owner", Some("Twice"), 0);
        duplicate.contacts.push(duplicate.contacts[0].clone());
        assert!(own_account_nickname(duplicate, "fixture_owner").is_none());
    }

    #[test]
    fn group_member_search_projects_only_safe_distinct_names() {
        let member = |id: &str, room: &str, nick: &str| RoomMember {
            username: id.into(),
            nickname: Some(nick.into()),
            room_display_name: Some(room.into()),
            raw: b"private.raw".to_vec(),
            flags: 0,
            opaque: Some(b"private.opaque".to_vec()),
        };
        let group = "library@chatroom";
        let view = roster(
            RoomRoster {
                room_id: group.into(),
                version: 5,
                members: vec![
                    member("alice", " 群名 ", " Nick "),
                    member("bob", "Bob", "\u{202e}unsafe"),
                    member("carol", "Carol", "Carol"),
                ],
                full_member_ids: Some(vec![
                    "alice".into(),
                    "bob".into(),
                    "carol".into(),
                    "dave".into(),
                ]),
                owner: Some("alice".into()),
                administrator_ids: None,
            },
            group,
        )
        .unwrap();
        assert_eq!(
            view["members"],
            json!([
                {"id":"alice","displayName":"群名","nickname":"Nick","role":"owner"},
                {"id":"bob","displayName":"Bob","role":null},
                {"id":"carol","displayName":"Carol","role":null},
                {"id":"dave","displayName":"dave","role":null,"nameNotReported":true},
            ])
        );
    }

    #[test]
    fn full_room_ids_are_authoritative_and_partial_rows_stay_partial() {
        let fixture = RoomRoster {
            room_id: "r@chatroom".into(),
            version: 7,
            members: vec![RoomMember {
                username: "old_member".into(),
                nickname: None,
                room_display_name: None,
                raw: vec![],
                flags: 0,
                opaque: None,
            }],
            full_member_ids: Some(vec!["owner".into(), "other".into()]),
            owner: Some("owner".into()),
            administrator_ids: Some(vec!["old_member".into()]),
        };
        assert!(roster(fixture.clone(), "x@chatroom").is_none());
        let projected = roster(fixture.clone(), "r@chatroom").unwrap();
        assert_eq!(projected["complete"], true);
        assert_eq!(
            projected["members"],
            json!([
                {"id":"other","displayName":"other","role":null,"nameNotReported":true},
                {"id":"owner","displayName":"owner","role":"owner","nameNotReported":true}
            ])
        );
        let partial = roster(
            RoomRoster {
                full_member_ids: None,
                ..fixture
            },
            "r@chatroom",
        )
        .unwrap();
        assert_eq!(partial["complete"], false);
        assert_eq!(partial["members"][0]["id"], "old_member");
        assert_eq!(partial["members"][0]["displayName"], "old_member");
        assert!(partial["members"][0].get("nameNotReported").is_none());
    }
}
