//! Strictly recognized cross-device read controls; other controls stay opaque.
use super::*;

pub(super) use wechat_protocol::{
    parse_remote_thread_entry_read, parse_remote_thread_exit_read, parse_remote_thread_read,
    RemoteThreadRead,
};

#[derive(Clone, Copy)]
pub(super) enum PartialThreadRead {
    Entry,
    Exit,
}

impl PartialThreadRead {
    fn marker_prefix(self) -> &'static str {
        match self {
            Self::Entry => "partial-thread-entry-read",
            // Preserve existing exit receipts across upgrades.
            Self::Exit => "partial-thread-exit-read",
        }
    }

    fn origin(self) -> &'static str {
        match self {
            Self::Entry => "remote_entry_read",
            Self::Exit => "remote_exit_read",
        }
    }
}

impl Core {
    /// Whether an entry control (opcode 2) is complete once its unread clear
    /// was evaluated, and why: `excluded_session_entry` for a built-in peer
    /// the official entry worker ignores, `ordinary_session_entry` for a group
    /// or unclassified peer whose clear was applied or found no session.
    pub(super) fn entry_read_completes(
        &self,
        account: &str,
        read: &RemoteThreadRead,
        receipt: &str,
    ) -> Result<Option<&'static str>> {
        let marker = format!("{}:{receipt}", PartialThreadRead::Entry.marker_prefix());
        let Some(value) = self.store.runtime(account, &marker)? else {
            return Ok(None);
        };
        let outcome: Value = serde_json::from_slice(&value)?;
        let outcome = outcome["outcome"].as_str().unwrap_or_default();
        Ok(match super::sync_projection::peer_kind(&read.thread) {
            "excluded"
                if super::sync_projection::ENTRY_EXCLUDED_PEERS.contains(&read.thread.as_str())
                    && outcome == "excluded_peer" =>
            {
                Some("excluded_session_entry")
            }
            "group" | "ordinary" if matches!(outcome, "applied" | "missing_session") => {
                Some("ordinary_session_entry")
            }
            _ => None,
        })
    }
    /// Apply the supported read component once, even while the complete entry/exit
    /// control remains blocked. Evaluated no-ops are durable too: a later local
    /// session change must not make an older blocked control apply anew.
    pub(super) fn apply_partial_thread_read(
        &self,
        account: &str,
        read: &RemoteThreadRead,
        receipt: &str,
        kind: PartialThreadRead,
    ) -> Result<()> {
        let partial = format!("{}:{receipt}", kind.marker_prefix());
        if self.store.runtime(account, &partial)?.is_some() {
            return Ok(());
        }
        let options = self.write_options(account, &partial)?;
        let (location, keys) = self.profile_location_keys(account)?;
        // The official profile and sidecar cannot commit atomically. Admit one
        // attempt before touching the profile; an interrupted or failed attempt
        // remains uncertain instead of clearing newer local state on recovery.
        self.store.put_runtime(
            account,
            &partial,
            &serde_json::to_vec(&json!({"outcome":"needs_review","completeControl":false}))?,
        )?;
        // Reuse the conservative exit-read writer for both partial effects:
        // existing visible ordinary sessions only; never create or unhide one.
        let result = wechat_profile::mark_read_thread_exit(
            &location,
            &keys,
            &read.thread,
            read.through_time,
            &options,
        )?;
        if result.outcome == wechat_profile::ThreadExitReadOutcome::Applied {
            self.store.append_event_once(
                account,
                &partial,
                "thread.read-state",
                &json!({"threadId":read.thread,"readScope":"thread","origin":kind.origin(),"throughTime":read.through_time,"projection":result.projection,"completeControl":false}),
            )?;
        }
        self.store
            .put_runtime(account, &partial, &serde_json::to_vec(&result)?)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wechat_protocol::wire::AddMessage;

    fn message() -> AddMessage {
        AddMessage {
            from: "self".into(), to: "peer".into(), peer: "peer".into(),
            sender_id: None, outgoing: true, server_message_id: Some("99".into()),
            numbered1: 0, message_type: 51,
            content: br#"<msg><op id="1"><username>peer</username><name>lastMessage</name><arg><![CDATA[{"messageSvrId":"18446744073709551615","MsgCreateTime":"90"}]]></arg></op></msg>"#.to_vec(),
            content_text: None, numbered6: 0, numbered7: 0, inline_data: vec![], created_at: 100,
            msgsource: None, opaque11: None, numbered13: None, server_sequence: None, raw: vec![],
        }
    }

    #[test]
    fn own_peer_read_uses_notification_time_and_accepts_unsigned_message_identity() {
        assert_eq!(
            parse_remote_thread_read(&message(), "self"),
            Some(RemoteThreadRead {
                thread: "peer".into(),
                through_time: 100
            })
        );
        let mut group = message();
        group.to = "group@chatroom".into();
        group.peer = group.to.clone();
        group.content = String::from_utf8(group.content)
            .unwrap()
            .replace(
                "<username>peer</username>",
                "<username>group@chatroom</username>",
            )
            .into_bytes();
        assert_eq!(
            parse_remote_thread_read(&group, "self").unwrap().thread,
            "group@chatroom"
        );
    }

    #[test]
    fn exit_read_is_identified_separately_from_opcode_one() {
        let mut value = message();
        value.content = String::from_utf8(value.content)
            .unwrap()
            .replace("id=\"1\"", "id=\"5\"")
            .into_bytes();
        assert!(parse_remote_thread_read(&value, "self").is_none());
        assert_eq!(
            parse_remote_thread_exit_read(&value, "self")
                .unwrap()
                .through_time,
            100
        );
        assert!(parse_remote_thread_exit_read(&message(), "self").is_none());
        value.from = "foreign".into();
        assert!(parse_remote_thread_exit_read(&value, "self").is_none());
    }

    #[test]
    fn entry_read_is_partial_and_bound_to_an_ordinary_peer_or_group() {
        let original = String::from_utf8(message().content)
            .unwrap()
            .replace("id=\"1\"", "id=\"2\"");
        let mut value = message();
        value.content = original.as_bytes().to_vec();
        assert_eq!(
            parse_remote_thread_entry_read(&value, "self"),
            Some(RemoteThreadRead {
                thread: "peer".into(),
                through_time: 100,
            })
        );
        assert!(parse_remote_thread_read(&value, "self").is_none());
        assert!(parse_remote_thread_exit_read(&value, "self").is_none());
        for peer in ["room@chatroom", "fmessage", "self"] {
            value.to = peer.into();
            value.peer = peer.into();
            value.content = original
                .replace(
                    "<username>peer</username>",
                    &format!("<username>{peer}</username>"),
                )
                .into_bytes();
            assert_eq!(
                parse_remote_thread_entry_read(&value, "self").is_some(),
                peer == "room@chatroom"
            );
        }
        for mutation in 0..7 {
            let mut invalid = message();
            invalid.content = original.as_bytes().to_vec();
            match mutation {
                0 => invalid.from = "foreign".into(),
                1 => invalid.outgoing = false,
                2 => invalid.peer = "other".into(),
                3 => invalid.created_at = 0,
                4 => invalid.message_type = 1,
                5 => {
                    invalid.content = original
                        .replace("<username>peer</username>", "<username>other</username>")
                        .into_bytes()
                }
                _ => {
                    invalid.content = original
                        .replace("</msg>", "<op id='5'/></msg>")
                        .into_bytes()
                }
            }
            assert!(parse_remote_thread_entry_read(&invalid, "self").is_none());
        }
        for opcode in ["1", "3", "5", "11"] {
            value.to = "peer".into();
            value.peer = "peer".into();
            value.content = original
                .replace("id=\"2\"", &format!("id=\"{opcode}\""))
                .into_bytes();
            assert!(parse_remote_thread_entry_read(&value, "self").is_none());
        }
    }

    #[test]
    fn wide_last_message_times_do_not_replace_the_notification_cutoff() {
        let original = String::from_utf8(message().content).unwrap();
        for timestamp in ["4294967296", "1700000000123", "18446744073709551615"] {
            for operation in ["1", "2", "5"] {
                let mut value = message();
                value.content = original
                    .replace("id=\"1\"", &format!("id=\"{operation}\""))
                    .replace(
                        "MsgCreateTime\":\"90",
                        &format!("MsgCreateTime\":\"{timestamp}"),
                    )
                    .into_bytes();
                let read = match operation {
                    "1" => parse_remote_thread_read(&value, "self"),
                    "2" => parse_remote_thread_entry_read(&value, "self"),
                    _ => parse_remote_thread_exit_read(&value, "self"),
                }
                .unwrap();
                assert_eq!(read.thread, "peer");
                assert_eq!(read.through_time, 100);
            }
        }
    }

    #[test]
    fn invalid_last_message_times_remain_blocked_for_reads_and_exits() {
        let original = String::from_utf8(message().content).unwrap();
        for timestamp in [
            "0",
            "090",
            "-1",
            "+1",
            " 90",
            "90.0",
            "1e3",
            "18446744073709551616",
        ] {
            let mut value = message();
            value.content = original
                .replace(
                    "MsgCreateTime\":\"90",
                    &format!("MsgCreateTime\":\"{timestamp}"),
                )
                .into_bytes();
            assert!(parse_remote_thread_read(&value, "self").is_none());
            value.content = String::from_utf8(value.content)
                .unwrap()
                .replace("id=\"1\"", "id=\"2\"")
                .into_bytes();
            assert!(parse_remote_thread_entry_read(&value, "self").is_none());
            value.content = String::from_utf8(value.content)
                .unwrap()
                .replace("id=\"2\"", "id=\"5\"")
                .into_bytes();
            assert!(parse_remote_thread_exit_read(&value, "self").is_none());
        }
    }

    #[test]
    fn other_opcodes_ambiguous_xml_and_invalid_boundaries_stay_opaque() {
        let original = String::from_utf8(message().content).unwrap();
        for xml in [
            original.replace("id=\"1\"", "id=\"5\""),
            original.replace("id=\"1\"", "id=\"11\""),
            original.replace("</msg>", "<op id=\"1\"/></msg>"),
            original.replace("<username>peer</username>", "<username>other</username>"),
            original.replace(
                "<username>peer</username>",
                "<username>peer</username><username>peer</username>",
            ),
            original.replace("<msg>", "<msg xmlns=\"urn:unknown\">"),
            original.replace("<msg>", "<msg>unexpected"),
            original.replace(
                "<username>peer</username>",
                "<username>peer<!-- gap -->other</username>",
            ),
            original.replace("18446744073709551615", "18446744073709551616"),
            original.replace("MsgCreateTime\":\"90", "MsgCreateTime\":\"0"),
            original.replace("MsgCreateTime\":\"90", "MsgCreateTime\":\"090"),
            format!("<!DOCTYPE msg [<!ENTITY e SYSTEM 'file:///private'>]>{original}"),
        ] {
            let mut value = message();
            value.content = xml.into_bytes();
            assert!(parse_remote_thread_read(&value, "self").is_none());
        }
        for mutation in 0..5 {
            let mut value = message();
            match mutation {
                0 => value.from = "foreign".into(),
                1 => value.peer = "other".into(),
                2 => value.outgoing = false,
                3 => value.created_at = 0,
                _ => value.message_type = 1,
            };
            assert!(parse_remote_thread_read(&value, "self").is_none());
        }
    }
}
