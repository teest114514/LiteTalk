//! Pats (拍一拍) codec aligned with upstream `agent-wechat` 4.0.0-beta.2 (`#1000`).

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use wechat_protocol::wire::AddMessage;

use crate::app_msg_types::{subtype, SYSTEM_CONTROL_TYPE};

/// Maximum recall window for an own pat in seconds, matching official clients.
pub const PAT_RECALL_WINDOW_SECS: u64 = 120;

/// Parsed `<pat>` or `<patinfo>` payload.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PatInfo {
    pub from_id: String,
    pub chat_id: String,
    pub patted_id: String,
    pub suffix: String,
    pub suffix_version: String,
    pub template: String,
    pub targets_self: bool,
}

fn identity(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 512
        && !value.chars().any(|c| c.is_control() || c.is_whitespace())
}

fn child<'a, 'input>(
    node: roxmltree::Node<'a, 'input>,
    name: &str,
) -> Option<roxmltree::Node<'a, 'input>> {
    let mut found = node
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == name);
    let first = found.next()?;
    (found.next().is_none() && first.tag_name().namespace().is_none()).then_some(first)
}

fn leaf_text(node: roxmltree::Node<'_, '_>, name: &str) -> Option<String> {
    let Some(first) = child(node, name) else {
        return Some(String::new());
    };
    if first.children().any(|n| n.is_element()) {
        return None;
    }
    let text: String = first
        .children()
        .filter(|n| n.is_text())
        .filter_map(|n| n.text())
        .collect();
    Some(text)
}

pub fn parse_patinfo(node: roxmltree::Node<'_, '_>, own_username: &str) -> Option<PatInfo> {
    let from_id = leaf_text(node, "fromusername")?;
    let chat_id = leaf_text(node, "chatusername")?;
    let patted_id = leaf_text(node, "pattedusername")?;
    let suffix = leaf_text(node, "patsuffix")?;
    let suffix_version_raw = leaf_text(node, "patsuffixversion")?;
    let template = leaf_text(node, "template")?;

    let version_trimmed = suffix_version_raw.trim();
    let suffix_version = if version_trimmed.is_empty() {
        "0".to_owned()
    } else {
        version_trimmed.parse::<i64>().ok()?.to_string()
    };

    if !identity(&from_id)
        || !identity(&patted_id)
        || (!chat_id.is_empty() && !identity(&chat_id))
        || suffix.len() > 4096
        || template.len() > 16 * 1024
        || template.contains('\0')
        || suffix.contains('\0')
    {
        return None;
    }

    Some(PatInfo {
        targets_self: patted_id == own_username,
        from_id,
        chat_id,
        patted_id,
        suffix,
        suffix_version,
        template,
    })
}

/// Parse a type-10002 `<sysmsg type="pat">` (direct or group `sender:\n` prefix).
pub fn parse_pat_sysmsg(text: &str, own_username: &str) -> Option<PatInfo> {
    let start = text.find('<')?;
    let xml = &text[start..];
    let upper = xml.to_ascii_uppercase();
    if start > 514
        || xml.len() > 64 * 1024
        || upper.contains("<!DOCTYPE")
        || upper.contains("<!ENTITY")
    {
        return None;
    }
    let doc = roxmltree::Document::parse_with_options(
        xml,
        roxmltree::ParsingOptions {
            allow_dtd: false,
            nodes_limit: 1024,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    if root.tag_name().name() != "sysmsg"
        || root.tag_name().namespace().is_some()
        || root.attribute("type") != Some("pat")
    {
        return None;
    }
    parse_patinfo(child(root, "pat")?, own_username)
}

/// Parse a stored or incoming `AddMessage` if it is a pat (`10002` sysmsg or `49/62`).
pub fn parse_pat_message(message: &AddMessage, own_username: &str) -> Option<PatInfo> {
    let text = std::str::from_utf8(&message.content).ok()?;
    if message.message_type == SYSTEM_CONTROL_TYPE {
        return parse_pat_sysmsg(text, own_username);
    }
    if message.message_type == crate::app_msg_types::APP_MSG_TYPE {
        let start = text.find('<')?;
        let xml = &text[start..];
        let upper = xml.to_ascii_uppercase();
        if xml.len() > 64 * 1024 || upper.contains("<!DOCTYPE") || upper.contains("<!ENTITY") {
            return None;
        }
        let doc = roxmltree::Document::parse_with_options(
            xml,
            roxmltree::ParsingOptions {
                allow_dtd: false,
                nodes_limit: 1024,
                ..Default::default()
            },
        )
        .ok()?;
        let app = child(doc.root_element(), "appmsg")?;
        if leaf_text(app, "type")?.trim().parse::<i32>().ok()? != subtype::PAT {
            return None;
        }
        return parse_patinfo(child(app, "patinfo")?, own_username);
    }
    None
}

/// Render a pat sentence by substituting `${username}` placeholders with display names.
pub fn render_pat_sentence(info: &PatInfo, names: &HashMap<String, String>) -> String {
    let name_for = |id: &str| {
        names
            .get(id)
            .map(String::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or(id)
            .to_owned()
    };
    if info.template.trim().is_empty() {
        let from = name_for(&info.from_id);
        let patted = name_for(&info.patted_id);
        if info.suffix.is_empty() {
            return format!("\"{from}\" 拍了拍 \"{patted}\"");
        }
        return format!("\"{from}\" 拍了拍 \"{patted}\" {}", info.suffix);
    }
    let mut rendered = info.template.clone();
    let from_ph = format!("${{{}}}", info.from_id);
    rendered = rendered.replace(&from_ph, &name_for(&info.from_id));
    let patted_ph = format!("${{{}}}", info.patted_id);
    rendered = rendered.replace(&patted_ph, &name_for(&info.patted_id));
    rendered
}
