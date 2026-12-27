//! Upstream owns the account, peer, XML shape, opcode and cutoff checks.
//! Only normalize the two mobile spellings inside a single lastMessage argument.
use crate::pb_helpers::{base_req_for, call_cgi_with_ios_fallback, check_base_response};
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
pub use upstream::RemoteThreadRead;
use wechat_ext_rpc::{ExtensionRpcSession, ExtensionService};
use wechat_protocol::{protobuf as p, read_control as upstream, wire::AddMessage};

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct LastMessage {
    #[serde(rename = "messageSvrId", alias = "serverId")]
    server_id: String,
    #[serde(rename = "MsgCreateTime", alias = "createTime")]
    create_time: String,
}

fn mobile_aliases(message: &AddMessage) -> Option<AddMessage> {
    if message.message_type != 51 || message.content.len() > 1024 * 1024 {
        return None;
    }
    let xml = std::str::from_utf8(&message.content).ok()?;
    if !xml.contains("\"serverId\"") && !xml.contains("\"createTime\"") {
        return None;
    }
    let doc = roxmltree::Document::parse_with_options(
        xml,
        roxmltree::ParsingOptions {
            nodes_limit: 4096,
            allow_dtd: false,
            ..Default::default()
        },
    )
    .ok()?;
    let mut args = doc.descendants().filter(|n| n.has_tag_name("arg"));
    let arg = args.next()?;
    if args.next().is_some()
        || arg.attributes().len() != 0
        || arg.namespaces().len() != 0
        || arg.children().count() != 1
        || !arg.first_child()?.is_text()
    {
        return None;
    }
    let last: LastMessage = serde_json::from_str(arg.text()?).ok()?;
    // Never interpolate arbitrary JSON into the XML envelope.
    if !last
        .server_id
        .bytes()
        .chain(last.create_time.bytes())
        .all(|v| v.is_ascii_digit())
    {
        return None;
    }
    let mut normalized = xml.to_owned();
    normalized.replace_range(
        arg.range(),
        &format!("<arg>{}</arg>", serde_json::to_string(&last).ok()?),
    );
    let mut copy = message.clone();
    copy.content = normalized.into_bytes();
    Some(copy)
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReadKind {
    Read,
    Entry,
    Exit,
    MarkUnread,
}

pub fn remote_read(message: &AddMessage, own: &str) -> Option<(RemoteThreadRead, ReadKind)> {
    let parse = |msg: &AddMessage| {
        upstream::parse_remote_thread_read(msg, own)
            .map(|r| (r, ReadKind::Read))
            .or_else(|| {
                upstream::parse_remote_thread_entry_read(msg, own).map(|r| (r, ReadKind::Entry))
            })
            .or_else(|| {
                upstream::parse_remote_thread_exit_read(msg, own).map(|r| (r, ReadKind::Exit))
            })
            .or_else(|| {
                upstream::parse_remote_thread_unread(msg, own).map(|u| {
                    (
                        RemoteThreadRead {
                            thread: u.thread,
                            through_time: i64::from(msg.created_at),
                        },
                        ReadKind::MarkUnread,
                    )
                })
            })
    };
    parse(message).or_else(|| parse(&mobile_aliases(message)?))
}

pub const STATUS_NOTIFY_CGI: u16 = 251;
pub const STATUS_NOTIFY_PATH: &str = "/cgi-bin/micromsg-bin/statusnotify";
pub const STATUS_NOTIFY_CODE_MIGRATE_CLOSE: u64 = 19;
pub const STATUS_NOTIFY_CODE_MIGRATE_PAUSE: u64 = 20;

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileMigrationNotify {
    pub op: u32,
    pub phone_ip: String,
    pub contact_name: String,
    pub scene: u32,
    pub server_id: String,
    pub create_time: u32,
}

pub fn parse_mobile_migration_notify(
    message: &AddMessage,
    own: &str,
) -> Option<MobileMigrationNotify> {
    if message.message_type != 51
        || (!message.from.eq_ignore_ascii_case(own) && !message.to.eq_ignore_ascii_case(own))
        || message.created_at == 0
        || message.content.len() > 256 * 1024
    {
        return None;
    }
    let xml = std::str::from_utf8(&message.content).ok()?;
    let doc = roxmltree::Document::parse_with_options(
        xml,
        roxmltree::ParsingOptions {
            nodes_limit: 4096,
            allow_dtd: false,
            ..Default::default()
        },
    )
    .ok()?;
    let op_node = doc.descendants().find(|n| n.has_tag_name("op"))?;
    let id = op_node
        .attribute("id")
        .or_else(|| {
            op_node
                .children()
                .find(|n| n.has_tag_name("id"))
                .and_then(|n| n.text())
        })?
        .trim();
    let name = op_node
        .children()
        .find(|n| n.has_tag_name("name"))
        .or_else(|| op_node.descendants().find(|n| n.has_tag_name("name")))
        .and_then(|n| n.text())
        .map(str::trim)
        .unwrap_or("");
    let arg = op_node
        .children()
        .find(|n| n.has_tag_name("arg"))
        .or_else(|| op_node.descendants().find(|n| n.has_tag_name("arg")))
        .and_then(|n| n.text())
        .map(str::trim)
        .unwrap_or("");

    match id {
        "17" => {
            if name.eq_ignore_ascii_case("startExportToPC") || arg.starts_with('{') {
                let parsed = serde_json::from_str::<serde_json::Value>(arg).ok();
                let phone_ip = parsed
                    .as_ref()
                    .and_then(|p| {
                        p.get("local_ip")
                            .or_else(|| p.get("localIp"))
                            .or_else(|| p.get("ip"))
                    })
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| s.len() <= 128)
                    .unwrap_or("")
                    .to_owned();
                let contact_name = parsed
                    .as_ref()
                    .and_then(|p| {
                        p.get("contactName")
                            .or_else(|| p.get("contact_name"))
                            .or_else(|| p.get("nickName"))
                            .or_else(|| p.get("nick_name"))
                    })
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .unwrap_or("")
                    .chars()
                    .take(256)
                    .collect();
                let default_scene = if name.eq_ignore_ascii_case("startExportToPC") {
                    102
                } else {
                    100
                };
                let scene = parsed
                    .as_ref()
                    .and_then(|p| p.get("scene"))
                    .and_then(|v| v.as_u64())
                    .and_then(|v| u32::try_from(v).ok())
                    .filter(|&v| v != 0)
                    .unwrap_or(default_scene);
                Some(MobileMigrationNotify {
                    op: 17,
                    phone_ip,
                    contact_name,
                    scene,
                    server_id: String::new(),
                    create_time: message.created_at,
                })
            } else if name.eq_ignore_ascii_case("local_ip") {
                let phone_ip = if arg.len() <= 128 {
                    arg.to_owned()
                } else {
                    String::new()
                };
                Some(MobileMigrationNotify {
                    op: 17,
                    phone_ip,
                    contact_name: String::new(),
                    scene: 100,
                    server_id: String::new(),
                    create_time: message.created_at,
                })
            } else {
                let phone_ip = if arg.len() <= 128 && arg.parse::<std::net::IpAddr>().is_ok() {
                    arg.to_owned()
                } else {
                    String::new()
                };
                Some(MobileMigrationNotify {
                    op: 17,
                    phone_ip,
                    contact_name: String::new(),
                    scene: 100,
                    server_id: String::new(),
                    create_time: message.created_at,
                })
            }
        }
        "19" => Some(MobileMigrationNotify {
            op: 19,
            phone_ip: String::new(),
            contact_name: String::new(),
            scene: 0,
            server_id: String::new(),
            create_time: message.created_at,
        }),
        "20" => {
            if !name.is_empty() && name != "server_id" && name != "serverId" {
                return None;
            }
            Some(MobileMigrationNotify {
                op: 20,
                phone_ip: String::new(),
                contact_name: String::new(),
                scene: 0,
                server_id: arg.chars().take(256).collect(),
                create_time: message.created_at,
            })
        }
        _ => None,
    }
}

pub async fn send_migration_status_notify_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    code: u64,
    server_id: Option<&str>,
    before_submit: F,
) -> Result<()> {
    ensure!(
        code == STATUS_NOTIFY_CODE_MIGRATE_CLOSE || code == STATUS_NOTIFY_CODE_MIGRATE_PAUSE,
        "不支持的迁移状态通知码"
    );
    let sid = server_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.chars().take(256).collect::<String>());
    let now_secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            let cid = format!("{}_{}", state.own_username, now_secs);
            let mut fields = vec![
                p::bytes(1, &base_req_for(state, ios)?),
                p::uint(2, code),
                p::bytes(3, state.own_username.as_bytes()),
                p::bytes(4, state.own_username.as_bytes()),
                p::bytes(5, cid.as_bytes()),
            ];
            if code == STATUS_NOTIFY_CODE_MIGRATE_PAUSE {
                if let Some(ref sid_val) = sid {
                    let func = p::message(&[
                        p::bytes(1, b"server_id"),
                        p::bytes(2, sid_val.as_bytes()),
                    ])?;
                    fields.push(p::bytes(6, &func));
                }
            }
            let req = p::message(&fields)?;
            Ok((STATUS_NOTIFY_CGI, Cow::Borrowed(STATUS_NOTIFY_PATH), req))
        },
        |_state, raw| {
            let fields = p::decode(raw)?;
            check_base_response(ExtensionService::Ecosystem, &fields)?;
            Ok(())
        },
        before_submit,
    )
    .await
}


#[cfg(test)]
mod tests {
    use super::*;

    fn mk_status_msg(from: &str, to: &str, xml: &str, created_at: u32) -> AddMessage {
        AddMessage {
            from: from.to_owned(),
            to: to.to_owned(),
            peer: from.to_owned(),
            sender_id: None,
            outgoing: false,
            server_message_id: Some("100".to_owned()),
            numbered1: 0,
            message_type: 51,
            content: xml.as_bytes().to_vec(),
            content_text: None,
            numbered6: 0,
            numbered7: 0,
            inline_data: Vec::new(),
            created_at,
            msgsource: None,
            opaque11: None,
            numbered13: None,
            server_sequence: None,
            raw: Vec::new(),
        }
    }

    #[test]
    fn parse_op17_local_ip_nonempty_and_empty() {
        let msg = mk_status_msg(
            "wxid_abc",
            "wxid_abc",
            "<msg><op id=\"17\"><name>local_ip</name><arg>192.168.50.112</arg></op></msg>",
            1700000000,
        );
        let parsed = parse_mobile_migration_notify(&msg, "wxid_abc").unwrap();
        assert_eq!(parsed.op, 17);
        assert_eq!(parsed.phone_ip, "192.168.50.112");
        assert_eq!(parsed.scene, 100);

        let empty_ip = mk_status_msg(
            "WXID_ABC",
            "wxid_abc",
            "<msg><op id=\"17\"><name>local_ip</name><arg></arg></op></msg>",
            1700000001,
        );
        let parsed_empty = parse_mobile_migration_notify(&empty_ip, "wxid_abc").unwrap();
        assert_eq!(parsed_empty.op, 17);
        assert_eq!(parsed_empty.phone_ip, "");
        assert_eq!(parsed_empty.scene, 100);
    }

    #[test]
    fn parse_op17_start_export_to_pc_without_local_ip_and_nested_function() {
        let msg = mk_status_msg(
            "wxid_abc",
            "wxid_abc",
            r#"<msg><op id="17"><function><name>startExportToPC</name><arg>{"contactName":"wxid_friend","nickName":"Alice"}</arg></function></op></msg>"#,
            1700000002,
        );
        let parsed = parse_mobile_migration_notify(&msg, "wxid_abc").unwrap();
        assert_eq!(parsed.op, 17);
        assert_eq!(parsed.phone_ip, "");
        assert_eq!(parsed.contact_name, "wxid_friend");
        assert_eq!(parsed.scene, 102);
    }

    #[test]
    fn parse_op19_and_op20() {
        let cancel = mk_status_msg(
            "wxid_abc",
            "wxid_abc",
            "<msg><op id=\"19\"></op></msg>",
            1700000003,
        );
        assert_eq!(parse_mobile_migration_notify(&cancel, "wxid_abc").unwrap().op, 19);

        let pause = mk_status_msg(
            "wxid_abc",
            "wxid_abc",
            "<msg><op id=\"20\"><name>server_id</name><arg>srv_123</arg></op></msg>",
            1700000004,
        );
        let parsed = parse_mobile_migration_notify(&pause, "wxid_abc").unwrap();
        assert_eq!(parsed.op, 20);
        assert_eq!(parsed.server_id, "srv_123");
    }
}
