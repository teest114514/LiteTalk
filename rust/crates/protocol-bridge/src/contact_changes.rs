//! Independent ContactSync. Sparse ModContact records are clues for an exact
//! lookup, not permission grants or complete display records.
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use wechat_protocol::{
    contact_sync::{self, ContactSyncBatch},
    wire,
};

pub(crate) const MAX_CONTACT_CURSOR: usize = 65_536;
const MAX_PAGE_COMMANDS: usize = 1_024;
const MAX_DEFERRED: usize = 256;
const MAX_DEFERRED_BYTES: usize = 256 * 1024;

pub(crate) fn valid_target(id: &str, own: &str) -> bool {
    !id.eq_ignore_ascii_case(own)
        && (crate::contact_remark::valid_peer(id, own) || crate::group_management::valid_room(id))
}

pub(crate) fn cursor(encoded: &str) -> Option<Vec<u8>> {
    if encoded.len() > MAX_CONTACT_CURSOR.div_ceil(3) * 4 {
        return None;
    }
    let raw = STANDARD.decode(encoded).ok()?;
    contact_sync::validate_cursor(&raw).ok()?;
    Some(raw)
}

pub(crate) fn page(batch: ContactSyncBatch, prior: &[u8], own: &str) -> Option<Value> {
    contact_sync::validate_cursor(&batch.cursor).ok()?;
    let more = batch.continuation.iter().any(|value| *value != 0);
    if batch.commands.len() > MAX_PAGE_COMMANDS || (more && batch.cursor == prior) {
        return None;
    }
    let mut events = Vec::new();
    let mut rosters = std::collections::BTreeMap::new();
    let mut announcements = std::collections::BTreeMap::new();
    let mut deferred = Vec::new();
    let mut bytes = 0usize;
    for command in batch.commands {
        let payload = command.payload.as_slice();
        if command.id == 2 && !payload.is_empty() && payload.len() <= 256 * 1024 {
            if let Ok(row) = wire::decode_contact_record(payload) {
                if valid_target(&row.username, own) {
                    if let Some((room, members, detail)) = crate::group_versions(payload) {
                        if let Some(version) = members {
                            let wanted = rosters.entry(room.clone()).or_insert(0u32);
                            *wanted = (*wanted).max(version);
                        }
                        if let Some(version) = detail {
                            let wanted = announcements.entry(room).or_insert(0u32);
                            *wanted = (*wanted).max(version);
                        }
                    }
                    events.push(json!({"kind":"lookup", "peer":row.username}));
                    continue;
                }
            }
        } else if command.id == 4 {
            if let Some(peer) = crate::contact_removal::event(payload, own) {
                if valid_target(&peer, own) {
                    events.push(json!({"kind":"remove", "peer":peer}));
                    continue;
                }
            }
        }
        // Keep unsupported commands separate from the message stream, with
        // exact bytes, and fail the page rather than quietly dropping overflow.
        bytes = bytes.checked_add(payload.len())?;
        if bytes > MAX_DEFERRED_BYTES || deferred.len() >= MAX_DEFERRED {
            return None;
        }
        deferred.push(json!({"kind":command.id, "payload":STANDARD.encode(payload)}));
    }
    Some(json!({
        "cursor":STANDARD.encode(batch.cursor), "more":more,
        "events":events, "deferred":deferred,
        "rosterVersions":rosters, "announcementVersions":announcements,
    }))
}

pub(crate) fn observation(
    result: wire::ContactLookup,
    peer: &str,
    own: &str,
    group_joined: bool,
) -> Option<Value> {
    if !valid_target(peer, own) {
        return None;
    }
    let record = crate::directory::one_contact(result, peer)?;
    let membership = crate::contact_removal::observe(&record, own).map(|row| row.member);
    let profile = crate::directory::contact_view(&record);
    // Keep room authorization separate from ordinary-contact membership:
    // a label cannot grant room membership or make a departed room writable.
    let preferences = if membership == Some(true) || group_joined {
        crate::thread_preferences::observe(record, peer, own, group_joined).map(|row| row.view())
    } else {
        None
    };
    Some(json!({"profile":profile,"member":membership,"preferences":preferences}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use wechat_protocol::protobuf as p;

    fn fixture_cursor(value: u64) -> Vec<u8> {
        p::bytes(
            1,
            &p::message(&[p::uint(1, 11), p::uint(2, value)]).unwrap(),
        )
    }

    #[test]
    fn contact_changes_preserve_order_and_do_not_replay_sparse_fields_or_message_bytes() {
        let prior = fixture_cursor(1);
        let next = fixture_cursor(2);
        let command = |id, payload| wire::SyncCommand { id, payload };
        let lookup = p::message(&[
            p::bytes(1, &p::bytes(1, b"peer")),
            p::bytes(10, &p::bytes(1, b"unverified remark")),
        ])
        .unwrap();
        let removal = p::bytes(1, &p::bytes(1, b"peer"));
        let commands = vec![
            command(2, lookup.clone()),
            command(4, removal),
            command(2, lookup),
            command(2, p::bytes(1, &p::bytes(1, b"self"))),
            command(5, b"not a chat page".to_vec()),
        ];
        let batch = |key, commands| ContactSyncBatch {
            cursor: key,
            continuation: vec![0, contact_sync::CONTACT_SELECTOR],
            commands,
            raw: vec![],
        };
        let result = page(batch(next.clone(), commands), &prior, "self").unwrap();
        assert_eq!(
            result["events"],
            json!([
                {"kind":"lookup","peer":"peer"},{"kind":"remove","peer":"peer"},{"kind":"lookup","peer":"peer"}
            ])
        );
        assert!(!result.to_string().contains("unverified remark"));
        assert_eq!(cursor(result["cursor"].as_str().unwrap()).unwrap(), next);
        assert_eq!(
            result["deferred"][1],
            json!({"kind":5,"payload":STANDARD.encode(b"not a chat page")})
        );
        assert!(page(batch(prior.clone(), vec![]), &prior, "self").is_none());
        assert!(page(
            batch(
                fixture_cursor(3),
                vec![command(999, vec![1; MAX_DEFERRED_BYTES + 1])]
            ),
            &prior,
            "self"
        )
        .is_none());
        assert!(cursor(&STANDARD.encode([0xff])).is_none());
    }

    #[test]
    fn contact_changes_retain_group_versions_from_the_independent_stream() {
        let raw = p::message(&[
            p::bytes(1, &p::bytes(1, b"room@chatroom")),
            p::uint(53, 11),
            p::uint(64, 12),
        ])
        .unwrap();
        let page = page(
            ContactSyncBatch {
                cursor: fixture_cursor(3),
                continuation: vec![],
                raw: vec![],
                commands: vec![wire::SyncCommand {
                    id: 2,
                    payload: raw,
                }],
            },
            &[],
            "self",
        )
        .unwrap();
        assert_eq!(
            page["events"],
            json!([{"kind":"lookup","peer":"room@chatroom"}])
        );
        assert_eq!(page["rosterVersions"], json!({"room@chatroom":11}));
        assert_eq!(page["announcementVersions"], json!({"room@chatroom":12}));
    }

    #[test]
    fn contact_changes_use_only_exact_authenticated_membership() {
        let wire = |record| wire::ContactLookup {
            contacts: vec![record],
            results: vec![0],
        };
        let mut record = crate::contact_remark::fixture_record("peer", "Observed", 3, b"");
        assert!(observation(wire(record.clone()), "other", "self", false).is_none());
        assert!(observation(wire(record.clone()), "peer", "peer", false).is_none());
        let mut incomplete = record.clone();
        incomplete.raw = p::bytes(1, &p::bytes(1, b"peer"));
        let partial = observation(wire(incomplete), "peer", "self", false).unwrap();
        assert!(partial["member"].is_null());
        assert!(partial["preferences"].is_null());
        record.large_avatar_url = Some("https://ignored.invalid".to_string());
        let verified = observation(wire(record), "peer", "self", false).unwrap();
        assert_eq!(verified["member"], true);
        assert_eq!(verified["profile"]["displayName"], "Observed");
        assert!(!verified.to_string().contains("ignored.invalid"));
    }
}
