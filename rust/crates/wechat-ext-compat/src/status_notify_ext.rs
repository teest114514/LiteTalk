//! Strict remote thread-read status-notify parsers (type 51 opcodes 1, 2, 5).

use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use wechat_protocol::wire::AddMessage;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteThreadRead {
    pub thread: String,
    pub message_id: String,
    pub created_at: u32,
    pub through_time: u64,
}

#[derive(Deserialize)]
struct LastMessage {
    #[serde(rename = "messageSvrId", alias = "serverId")]
    server_id: String,
    #[serde(rename = "MsgCreateTime", alias = "createTime")]
    create_time: String,
}

pub fn parse_remote_thread_read(
    message: &AddMessage,
    own_username: &str,
) -> Option<RemoteThreadRead> {
    parse_thread_control(message, own_username, "1")
}

pub fn parse_remote_thread_entry_read(
    message: &AddMessage,
    own_username: &str,
) -> Option<RemoteThreadRead> {
    let read = parse_thread_control(message, own_username, "2")?;
    (read.thread != "fmessage").then_some(read)
}

pub fn parse_remote_thread_exit_read(
    message: &AddMessage,
    own_username: &str,
) -> Option<RemoteThreadRead> {
    parse_thread_control(message, own_username, "5")
}

fn parse_thread_control(
    message: &AddMessage,
    own_username: &str,
    operation: &str,
) -> Option<RemoteThreadRead> {
    let parse = || -> Result<RemoteThreadRead> {
        let identity = |value: &str| {
            !value.is_empty() && value.len() <= 512 && !value.chars().any(char::is_control)
        };
        ensure!(
            message.message_type == 51
                && identity(own_username)
                && message.from == own_username
                && message.to != own_username
                && message.peer == message.to
                && message.outgoing
                && identity(&message.to)
                && message.created_at != 0,
            "unsupported_read_control"
        );
        let xml = std::str::from_utf8(&message.content)?;
        ensure!(
            xml.len() <= 1024 * 1024
                && !xml.to_ascii_uppercase().contains("<!DOCTYPE")
                && !xml.to_ascii_uppercase().contains("<!ENTITY"),
            "unsupported_read_control"
        );
        let document = roxmltree::Document::parse(xml)?;
        ensure!(
            document.descendants().count() <= 4096,
            "unsupported_read_control"
        );
        let root = document.root_element();
        let ordinary = |node: roxmltree::Node<'_, '_>, name: &str| {
            node.tag_name().namespace().is_none() && node.tag_name().name() == name
        };
        let no_mixed_text = |node: roxmltree::Node<'_, '_>| {
            node.children()
                .filter(|child| child.is_text())
                .all(|child| child.text().is_some_and(|text| text.trim().is_empty()))
        };
        ensure!(
            ordinary(root, "msg") && root.attributes().len() == 0 && no_mixed_text(root),
            "unsupported_read_control"
        );
        let ops: Vec<_> = root.children().filter(|node| node.is_element()).collect();
        ensure!(ops.len() == 1, "unsupported_read_control");
        let op = ops[0];
        ensure!(
            ordinary(op, "op")
                && op.attributes().len() == 1
                && op.attribute("id") == Some(operation)
                && no_mixed_text(op),
            "unsupported_read_control"
        );
        let children: Vec<_> = op.children().filter(|node| node.is_element()).collect();
        ensure!(children.len() == 3, "unsupported_read_control");
        let field = |name: &str| -> Result<&str> {
            let nodes: Vec<_> = children
                .iter()
                .copied()
                .filter(|node| ordinary(*node, name))
                .collect();
            ensure!(
                nodes.len() == 1
                    && nodes[0].attributes().len() == 0
                    && nodes[0].children().count() == 1
                    && nodes[0].children().all(|node| node.is_text()),
                "unsupported_read_control"
            );
            nodes[0].text().context("unsupported_read_control")
        };
        ensure!(
            field("username")? == message.to && field("name")? == "lastMessage",
            "unsupported_read_control"
        );
        let last: LastMessage = serde_json::from_str(field("arg")?)?;
        ensure!(
            last.server_id
                .parse::<u64>()
                .is_ok_and(|value| value != 0 && value.to_string() == last.server_id),
            "unsupported_read_control"
        );
        ensure!(
            last.create_time
                .parse::<u64>()
                .is_ok_and(|value| value != 0 && value.to_string() == last.create_time),
            "unsupported_read_control"
        );
        Ok(RemoteThreadRead {
            thread: message.to.clone(),
            message_id: last.server_id,
            created_at: message.created_at,
            through_time: u64::from(message.created_at),
        })
    };
    parse().ok()
}
