//! Project only known account-owned incoming controls and keep notification
//! sends scoped to a single journaled conversation boundary.
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use wechat_protocol::{wire::AddMessage, SessionReadNotification};

#[derive(Clone, Eq, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub(crate) struct Boundary {
    pub(crate) thread: String,
    pub(crate) server_id: String,
    pub(crate) through_time: u32,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Intent {
    pub(crate) account: String,
    pub(crate) confirmed_thread: String,
    pub(crate) operation: String,
    pub(crate) boundary: Boundary,
}

fn valid_target(thread: &str, own: &str) -> bool {
    crate::thread_preferences::valid_target(thread, own)
        || (thread
            .strip_suffix("@im.chatroom")
            .is_some_and(|prefix| !prefix.is_empty() && !prefix.contains('@'))
            && wechat_protocol::ordinary_identity(thread).is_ok())
}

impl Intent {
    pub(crate) fn valid(&self, own: &str) -> bool {
        let boundary = &self.boundary;
        self.account == own
            && self.confirmed_thread == boundary.thread
            && valid_target(&boundary.thread, own)
            && crate::text_send::client_id(self.operation.as_bytes()) != 0
            && boundary.through_time != 0
            && boundary
                .server_id
                .parse::<u64>()
                .is_ok_and(|id| id != 0 && id.to_string() == boundary.server_id)
    }

    pub(crate) fn notification(&self) -> SessionReadNotification {
        SessionReadNotification {
            peer_username: self.boundary.thread.clone(),
            last_message_server_id: self.boundary.server_id.clone(),
            last_message_create_time: self.boundary.through_time,
            client_message_id: self.operation.clone(),
        }
    }

    pub(crate) fn outcome(&self, status: &str, approval: bool) -> Value {
        json!({"operation":self.operation,"boundary":self.boundary,"status":status,"approvalRequired":approval})
    }
}

#[derive(Default)]
pub(crate) struct State {
    // Swift keeps durable records across restarts; this also fences any
    // duplicate handed to the same native session.
    through: HashMap<String, u32>,
}

impl State {
    pub(crate) fn can_submit(&self, boundary: &Boundary) -> bool {
        self.through
            .get(&boundary.thread)
            .map_or(self.through.len() < 8_000, |prior| {
                *prior < boundary.through_time
            })
    }

    pub(crate) fn record_submission(&mut self, boundary: &Boundary) {
        self.through
            .insert(boundary.thread.clone(), boundary.through_time);
    }
}

pub(crate) fn remote(msg: &AddMessage, own: &str) -> Option<(String, u32, bool)> {
    if msg.message_type != 51 || !valid_target(&msg.peer, own) {
        return None;
    }
    let (read, partial) = if let Some(read) =
        wechat_ext_compat::status_notify_ext::parse_remote_thread_read(msg, own)
    {
        (read, false)
    } else {
        (
            wechat_ext_compat::status_notify_ext::parse_remote_thread_entry_read(msg, own)
                .or_else(|| {
                    wechat_ext_compat::status_notify_ext::parse_remote_thread_exit_read(msg, own)
                })?,
            true,
        )
    };
    Some((read.thread, u32::try_from(read.through_time).ok()?, partial))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{decode_page, fixture_message_kind, pack_sync, DEMO_ACCOUNT};

    #[test]
    fn recognized_read_controls_do_not_surface_as_messages_and_use_outer_cutoff() {
        let xml = |op, peer| {
            format!(
                r#"<msg><op id="{op}"><username>{peer}</username><name>lastMessage</name><arg><![CDATA[{{"messageSvrId":"18446744073709551615","MsgCreateTime":"1700000000123"}}]]></arg></op></msg>"#
            )
        };
        let fixture = |op, peer, id, time| {
            (
                5,
                fixture_message_kind(DEMO_ACCOUNT, peer, &xml(op, peer), id, time, 51),
            )
        };
        let packet = pack_sync(
            &[
                fixture(1, "peer", 10, 120),
                fixture(2, "peer", 11, 100),
                fixture(5, "team@im.chatroom", 12, 105),
                fixture(123, "peer", 13, 807),
                fixture(2, "notifymessage", 14, 909),
                (
                    5,
                    fixture_message_kind("peer", DEMO_ACCOUNT, &xml(1, "peer"), 15, 980, 51),
                ),
            ],
            1,
            0,
        )
        .unwrap();
        let projected: Value =
            serde_json::from_slice(&decode_page(&packet, &[], DEMO_ACCOUNT).unwrap()).unwrap();
        assert_eq!(
            projected["readCutoffs"],
            json!({"peer":120,"team@im.chatroom":105})
        );
        assert_eq!(projected["messages"], json!([]));
        let deferred = projected["deferred"].as_array().unwrap();
        assert_eq!(deferred.len(), 5); // Keep entry/exit controls for their other effects.
        assert_eq!(deferred[0]["payload"], json!(fixture(2, "peer", 11, 100).1));
        assert_eq!(
            deferred[1]["payload"],
            json!(fixture(5, "team@im.chatroom", 12, 105).1)
        );
    }

    #[test]
    fn read_notification_state_fences_duplicate_or_older_boundaries() {
        let mut states = State::default();
        let boundary = |thread: &str, through_time, server_id: &str| Boundary {
            thread: thread.to_owned(),
            through_time,
            server_id: server_id.to_owned(),
        };
        let original = boundary("peer", 500, "98");
        assert!(states.can_submit(&original));
        states.record_submission(&original);
        assert!(!states.can_submit(&original));
        assert!(!states.can_submit(&boundary("peer", 499, "18446744073709551615")));
        assert!(!states.can_submit(&boundary("peer", 500, "99")));
        assert!(states.can_submit(&boundary("peer", 501, "7")));
        assert!(states.can_submit(&boundary("other", 499, "7")));
    }
}
