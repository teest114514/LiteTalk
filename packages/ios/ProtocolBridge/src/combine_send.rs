//! Typed, foreground-only adapter for the upstream 49/19 builder. No caller XML,
//! arbitrary child elements, CDN locators, private remarks or keys are accepted.
use anyhow::{ensure, Result};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use wechat_protocol::forward::{
    combine_record_xml, AppMsgSendParams, CombineRecordPayload, RecordDataItem,
};

#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub(crate) struct Item {
    id: String,
    sender: String,
    name: String,
    time: u32,
    time_label: String,
    text: String,
}

#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub(crate) struct Draft {
    account: String,
    source: String,
    recipient: String,
    operation: String,
    created_at: u32,
    title: String,
    items: Vec<Item>,
}

fn identity(s: &str) -> bool {
    !s.is_empty() && s.len() <= 256 && !s.chars().any(|c| c.is_control() || c.is_whitespace())
}
impl Draft {
    pub(crate) fn build(self, own: &str) -> Result<AppMsgSendParams> {
        ensure!(
            own == self.account
                && identity(own)
                && identity(&self.recipient)
                && identity(&self.source)
                && self.source != self.recipient
                && own != self.recipient
                && own != self.source,
            "invalid scope"
        );
        ensure!(
            self.operation.len() == 36
                && self.operation.bytes().enumerate().all(|(i, b)| match i {
                    8 | 13 | 18 | 23 => b == b'-',
                    _ => b.is_ascii_digit() || (b'a'..=b'f').contains(&b),
                })
                && self.operation != "00000000-0000-0000-0000-000000000000"
                && self.created_at > 0,
            "invalid operation"
        );
        ensure!(
            (1..=100).contains(&self.items.len())
                && !self.title.trim().is_empty()
                && self.title.len() <= 1024,
            "invalid header"
        );
        let group = wechat_protocol::peer_identity::is_group_peer(&self.source);
        let mut seen = HashSet::new();
        let mut items = Vec::with_capacity(self.items.len());
        let mut lines = Vec::new();
        for (index, row) in self.items.into_iter().enumerate() {
            ensure!(
                row.id
                    .parse::<u64>()
                    .is_ok_and(|n| n > 0 && n.to_string() == row.id)
                    && seen.insert(row.id.clone())
                    && identity(&row.sender)
                    && (group || row.sender == own || row.sender == self.source),
                "invalid source"
            );
            ensure!(
                row.time > 0
                    && row.time_label.len() == 19
                    && row.time_label.bytes().enumerate().all(|(i, b)| match i {
                        4 | 7 => b == b'-',
                        10 => b == b' ',
                        13 | 16 => b == b':',
                        _ => b.is_ascii_digit(),
                    }),
                "invalid time"
            );
            ensure!(
                !row.name.trim().is_empty()
                    && row.name.len() <= 512
                    && !row.name.chars().any(char::is_control)
                    && !row.text.trim().is_empty()
                    && row.text.len() <= 4096
                    && !row.text.contains('\0'),
                "invalid content"
            );
            if lines.len() < 4 {
                lines.push(format!(
                    "{}: {}",
                    row.name.chars().take(80).collect::<String>(),
                    row.text
                        .split_whitespace()
                        .collect::<Vec<_>>()
                        .join(" ")
                        .chars()
                        .take(120)
                        .collect::<String>()
                ));
            }
            items.push(RecordDataItem {
                datatype: 1,
                data_id: format!(
                    "{:x}",
                    Sha256::digest(format!("fwd-item:{}:{index}", self.operation))
                )[..32]
                    .into(),
                source_name: row.name,
                source_time: row.time_label,
                from_user: Some(row.sender),
                real_chat_name: group.then(|| self.source.clone()),
                src_msg_create_time: u64::from(row.time),
                from_new_msg_id: Some(row.id),
                data_desc: Some(row.text),
                ..Default::default()
            });
        }
        let content_xml = combine_record_xml(
            own,
            &CombineRecordPayload {
                title: self.title,
                description: lines.join("\n"),
                is_chat_room: group,
                fav_create_time: u64::from(self.created_at),
                items,
            },
        )?;
        Ok(AppMsgSendParams {
            destination: self.recipient,
            client_id: self.operation,
            created_at: self.created_at,
            subtype: 19,
            content_xml,
            md5: None,
            file_type: None,
            msg_forward_type: 2,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    fn fixture() -> Value {
        json!({"account":"owner","source":"source","recipient":"target","title":"Title","created_at":10,
            "operation":"55555555-5555-4555-8555-555555555555","items":[
                {"id":"42","sender":"source","name":"Nick","time":1,"time_label":"1970-01-01 00:00:01","text":"line\n]]><tag> &"},
                {"id":"43","sender":"owner","name":"Owner","time":2,"time_label":"1970-01-01 00:00:02","text":"next"}]})
    }

    #[test]
    fn combined_text_round_trips_upstream_record_and_order() {
        let params = serde_json::from_value::<Draft>(fixture())
            .unwrap()
            .build("owner")
            .unwrap();
        assert_eq!((params.subtype, params.msg_forward_type), (19, 2));
        assert_eq!(params.destination, "target");
        assert!(!params.content_xml.contains("<![CDATA["));
        // Upstream returns the appmsg and fromusername siblings, not an outer msg.
        let envelope = format!("<msg>{}</msg>", params.content_xml);
        let xml = roxmltree::Document::parse(&envelope).unwrap();
        let record = xml
            .descendants()
            .find(|n| n.has_tag_name("recorditem"))
            .unwrap()
            .text()
            .unwrap();
        let inner = roxmltree::Document::parse(record).unwrap();
        assert_eq!(
            inner
                .descendants()
                .filter(|n| n.has_tag_name("datadesc"))
                .map(|n| n.text().unwrap())
                .collect::<Vec<_>>(),
            ["line\n]]><tag> &", "next"]
        );
        assert_eq!(
            inner
                .descendants()
                .filter(|n| n.has_tag_name("fromnewmsgid"))
                .map(|n| n.text().unwrap())
                .collect::<Vec<_>>(),
            ["42", "43"]
        );
    }

    #[test]
    fn rejects_cross_scope_duplicates_and_untyped_xml() {
        for (key, value) in [
            ("source", "target"),
            ("recipient", "owner"),
            ("operation", "not-a-uuid"),
        ] {
            let mut v = fixture();
            v[key] = json!(value);
            assert!(serde_json::from_value::<Draft>(v)
                .unwrap()
                .build("owner")
                .is_err());
        }
        assert!(serde_json::from_value::<Draft>(fixture())
            .unwrap()
            .build("other")
            .is_err());
        for (key, value) in [("id", "42"), ("sender", "foreign"), ("text", "\u{0}")] {
            let mut v = fixture();
            v["items"][1][key] = json!(value);
            assert!(serde_json::from_value::<Draft>(v)
                .unwrap()
                .build("owner")
                .is_err());
        }
        let mut v = fixture();
        v["items"][0]["preserved_child_xml"] = json!("<tag/>");
        assert!(serde_json::from_value::<Draft>(v).is_err());
    }
}
