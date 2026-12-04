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
    card: Option<crate::forward_card::Card>,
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
pub(crate) enum Prepared {
    App(AppMsgSendParams),
    Location {
        recipient: String,
        operation: String,
        created_at: u32,
        xml: String,
    },
}
impl Prepared {
    pub(crate) fn operation(&self) -> &str {
        match self {
            Self::App(params) => &params.client_id,
            Self::Location { operation, .. } => operation,
        }
    }
}
impl Draft {
    #[cfg(test)]
    fn build(self, own: &str) -> Result<AppMsgSendParams> {
        match self.prepare(own, false)? {
            Prepared::App(params) => Ok(params),
            _ => anyhow::bail!("not a combined card"),
        }
    }
    pub(crate) fn prepare(self, own: &str, separate: bool) -> Result<Prepared> {
        ensure!(!separate || self.items.len() == 1, "single card required");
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
                    row.card.as_ref().map_or(row.text.as_str(), |card| card.preview())
                        .split_whitespace()
                        .collect::<Vec<_>>()
                        .join(" ")
                        .chars()
                        .take(120)
                        .collect::<String>()
                ));
            }
            let mut item = RecordDataItem {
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
                data_desc: if row.card.is_none() {
                    Some(row.text)
                } else {
                    None
                },
                ..Default::default()
            };
            if let Some(card) = row.card {
                let ready = card.project(own, &mut item)?;
                if separate {
                    return Ok(match ready {
                        crate::forward_card::Single::Location(xml) => Prepared::Location {
                            xml,
                            recipient: self.recipient,
                            operation: self.operation,
                            created_at: self.created_at,
                        },
                        crate::forward_card::Single::Web(xml) => Prepared::App(AppMsgSendParams {
                            destination: self.recipient,
                            client_id: self.operation,
                            created_at: self.created_at,
                            subtype: 5,
                            content_xml: xml,
                            md5: None,
                            file_type: None,
                            msg_forward_type: 2,
                        }),
                    });
                }
            } else {
                ensure!(!separate, "plain text uses the text outbox");
            }
            items.push(item);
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
        Ok(Prepared::App(AppMsgSendParams {
            destination: self.recipient,
            client_id: self.operation,
            created_at: self.created_at,
            subtype: 19,
            content_xml,
            md5: None,
            file_type: None,
            msg_forward_type: 2,
        }))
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
    fn reviewed_rich_cards_round_trip_both_modes() {
        let mut v = fixture();
        v["items"][0]["card"] = json!({"location":{"lat":31.25,"lng":121.5,"address":"A & B","name":"x\" /><extra/>","map_type":"map","scale":16,"poi_id":"poi"}});
        v["items"][1]["card"] = json!({"web":{"title":"A & B","url":"https://example.com/page?q=1&v=2","summary":"page"}});
        let d = |v: Value| serde_json::from_value::<Draft>(v).unwrap();
        let params = d(v.clone()).build("owner").unwrap();
        let envelope = format!("<msg>{}</msg>", params.content_xml);
        let xml = roxmltree::Document::parse(&envelope).unwrap();
        let raw = xml
            .descendants()
            .find(|n| n.has_tag_name("recorditem"))
            .unwrap()
            .text()
            .unwrap();
        let inner = roxmltree::Document::parse(raw).unwrap();
        assert_eq!(
            inner
                .descendants()
                .filter(|n| n.has_tag_name("dataitem"))
                .map(|n| n.attribute("datatype").unwrap())
                .collect::<Vec<_>>(),
            ["6", "5"]
        );
        assert!(inner
            .descendants()
            .any(|n| n.has_tag_name("clean_url")
                && n.text() == Some("https://example.com/page?q=1&v=2")));
        assert!(d(v.clone()).prepare("owner", true).is_err());
        for index in 0..2 {
            let mut one = v.clone();
            one["items"] = json!([v["items"][index]]);
            match d(one).prepare("owner", true).unwrap() {
                Prepared::Location { xml, .. } => {
                    let parsed = roxmltree::Document::parse(&xml).unwrap();
                    let pin = parsed
                        .descendants()
                        .find(|n| n.has_tag_name("location"))
                        .unwrap();
                    assert_eq!(pin.attribute("x"), Some("31.25"));
                    assert_eq!(pin.attribute("y"), Some("121.5"));
                    assert_eq!(pin.attribute("poiname"), Some("x\" /><extra/>"));
                    assert_eq!(pin.attribute("label"), Some("A & B"));
                    assert!(!parsed.descendants().any(|n| n.has_tag_name("extra")));
                }
                Prepared::App(params) => {
                    assert_eq!(params.subtype, 5);
                    assert!(params.content_xml.contains("A &amp; B"))
                }
            }
        }
        v["items"][0]["card"]["location"]["lat"] = json!(91);
        assert!(d(v.clone()).build("owner").is_err());
        v["items"] = json!([{"id":"42","sender":"source","name":"N","time":1,"time_label":"1970-01-01 00:00:01","text":"card",
            "card":{"web":{"title":"invalid target","url":"file:///tmp/not-a-web-link"}}}]);
        assert!(d(v.clone()).prepare("owner", true).is_err());
        v["items"][0]["card"]["web"]["url"] = json!("https://example.com/");
        v["items"][0]["card"]["web"]["thumbnail_url"] = json!("http://127.0.0.1/image");
        assert!(d(v).prepare("owner", true).is_err());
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
