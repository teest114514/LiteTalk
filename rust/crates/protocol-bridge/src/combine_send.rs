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
    media: Option<crate::forward_media::Media>,
    quote: Option<Quote>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Quote {
    id: String,
    r#type: i32,
    name: String,
    content: String,
}
impl Quote {
    fn record(self, parent: &str) -> Result<wechat_protocol::forward::RecordReferMsgItem> {
        ensure!(
            self.id != parent
                && self
                    .id
                    .parse::<u64>()
                    .is_ok_and(|n| n > 0 && n.to_string() == self.id)
                && matches!(self.r#type, 1 | 3 | 42 | 47 | 48 | 49 | 66 | 67)
                && self.name.len() <= 256
                && !self.name.chars().any(char::is_control)
                && !self.content.trim().is_empty()
                && self.content.len() <= 4096
                && !self.content.contains('\0')
                && !self.content.contains("XME1:")
                && !self.content.contains(".xmepriv"),
            "invalid quote"
        );
        Ok(wechat_protocol::forward::RecordReferMsgItem {
            content: self.content,
            svrid: self.id,
            display_name: self.name,
            msg_type: self.r#type,
        })
    }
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
/// A text item or trailing note after a foreground forward review. Ordinary
/// text, quotes and mentions have their own smaller control contract.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ForwardText {
    account: String,
    source: String,
    recipient: String,
    confirmed_recipient: String,
    operation: String,
    created_at: u32,
    client_id: u32,
    body: String,
    part: usize,
    count: usize,
    source_id: Option<String>,
}
impl ForwardText {
    pub(crate) fn prepare(self, own: &str) -> Result<Prepared> {
        ensure!(
            self.account == own
                && identity(own)
                && identity(&self.source)
                && identity(&self.recipient)
                && self.source != own
                && self.recipient != own
                && self.source != self.recipient
                && self.confirmed_recipient == self.recipient,
            "invalid forward scope"
        );
        ensure!(
            (1..=101).contains(&self.count)
                && self.part < self.count
                && self.source_id.as_deref().map_or(
                    self.part > 0 && self.part + 1 == self.count,
                    |s| s
                        .parse::<u64>()
                        .is_ok_and(|id| id > 0 && id.to_string() == s)
                ),
            "invalid forward part"
        );
        ensure!(
            self.created_at > 0
                && self.client_id > 0
                && crate::text_send::client_id(self.operation.as_bytes()) == self.client_id
                && self.operation != "00000000-0000-0000-0000-000000000000"
                && !self.body.trim().is_empty()
                && self.body.len() <= 64 * 1024
                && !self.body.contains('\0')
                && !self.body.trim_start().starts_with("XME1:"),
            "invalid forwarded text"
        );
        Ok(Prepared::Text {
            recipient: self.recipient,
            operation: self.operation,
            created_at: self.created_at,
            body: self.body,
        })
    }
}
pub(crate) enum Prepared {
    Text {
        recipient: String,
        operation: String,
        created_at: u32,
        body: String,
    },
    App(AppMsgSendParams),
    Contact {
        recipient: String,
        operation: String,
        created_at: u32,
        kind: u32,
        xml: String,
    },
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
            Self::Text { operation, .. }
            | Self::Location { operation, .. }
            | Self::Contact { operation, .. } => operation,
        }
    }
}
impl Draft {
    pub(super) fn single_rich(&self) -> bool {
        matches!(
            self.items.as_slice(),
            [Item {
                card: Some(crate::forward_card::Card::Rich(_)),
                media: None,
                quote: None,
                ..
            }]
        )
    }
    pub(super) fn single_record(&self) -> bool {
        matches!(
            self.items.as_slice(),
            [Item {
                card: Some(crate::forward_card::Card::Record(_)),
                media: None,
                quote: None,
                ..
            }]
        )
    }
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
        let group = wechat_ext_compat::peer_identity::is_group_peer(&self.source);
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
                    && row.text.len()
                        <= if row.card.is_none() && row.media.is_none() {
                            64 * 1024
                        } else {
                            4096
                        }
                    && !row.text.contains('\0'),
                "invalid content"
            );
            ensure!(
                row.media.is_none() || (!separate && row.card.is_none()),
                "media requires a combined record"
            );
            if lines.len() < 4 {
                lines.push(format!(
                    "{}: {}",
                    row.name.chars().take(80).collect::<String>(),
                    row.card
                        .as_ref()
                        .map_or(row.text.as_str(), |card| card.preview())
                        .split_whitespace()
                        .collect::<Vec<_>>()
                        .join(" ")
                        .chars()
                        .take(120)
                        .collect::<String>()
                ));
            }
            ensure!(
                row.quote.is_none() || (!separate && row.media.is_none() && row.card.is_none()),
                "invalid quote mode"
            );
            let refer_msg = row.quote.map(|q| q.record(&row.id)).transpose()?;
            let mut item = RecordDataItem {
                refer_msg,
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
                data_desc: if row.card.is_none() && row.media.is_none() {
                    Some(row.text)
                } else {
                    None
                },
                ..Default::default()
            };
            if let Some(media) = row.media {
                media.project(own, &self.source, &mut item)?;
            } else if let Some(card) = row.card {
                ensure!(
                    separate || !matches!(&card, crate::forward_card::Card::Contact(_)),
                    "contact cards are separate only"
                );
                let ready = card.project(own, &mut item, separate)?;
                if separate {
                    return Ok(match ready {
                        crate::forward_card::Single::Contact(kind, xml) => Prepared::Contact {
                            kind,
                            xml,
                            recipient: self.recipient,
                            operation: self.operation,
                            created_at: self.created_at,
                        },
                        crate::forward_card::Single::Location(xml) => Prepared::Location {
                            xml,
                            recipient: self.recipient,
                            operation: self.operation,
                            created_at: self.created_at,
                        },
                        crate::forward_card::Single::App(subtype, xml) => {
                            Prepared::App(AppMsgSendParams {
                                destination: self.recipient,
                                client_id: self.operation,
                                created_at: self.created_at,
                                subtype,
                                content_xml: xml,
                                md5: None,
                                file_type: None,
                                msg_forward_type: 2,
                            })
                        }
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
    fn forwarded_text_boundaries_are_utf8_bytes_and_scoped_to_reviewed_text() {
        let full = format!("{}a", "界".repeat(21845));
        assert_eq!(full.len(), 65536);
        let mut v = fixture();
        v["items"][0]["text"] = json!(full);
        v["title"] = json!("t".repeat(1024));
        let prepared = serde_json::from_value::<Draft>(v.clone())
            .unwrap()
            .build("owner")
            .unwrap();
        let source = format!("<msg>{}</msg>", prepared.content_xml);
        let doc = roxmltree::Document::parse(&source).unwrap();
        let inner = doc
            .descendants()
            .find(|n| n.has_tag_name("recorditem"))
            .unwrap()
            .text()
            .unwrap();
        assert_eq!(
            roxmltree::Document::parse(inner)
                .unwrap()
                .descendants()
                .find(|n| n.has_tag_name("datadesc"))
                .unwrap()
                .text(),
            Some(full.as_str())
        );
        v["items"][0]["text"] = json!(format!("{full}a"));
        assert!(serde_json::from_value::<Draft>(v)
            .unwrap()
            .build("owner")
            .is_err());
        let op = "55555555-5555-4555-8555-555555555555";
        let d = json!({"account":"owner","source":"source","recipient":"target","confirmed_recipient":"target","created_at":1,
            "operation":op,"client_id":crate::text_send::client_id(op.as_bytes()),"body":full,"part":0,"count":2,"source_id":"45"});
        let prepare = |v: Value, own: &str| {
            serde_json::from_value::<ForwardText>(v)
                .unwrap()
                .prepare(own)
        };
        let Prepared::Text {
            recipient, body, ..
        } = prepare(d.clone(), "owner").unwrap()
        else {
            panic!()
        };
        assert_eq!(recipient, "target");
        assert_eq!(body, full);
        assert!(
            wechat_protocol::wire::text_send_request_with_source("target", &body, 1, 1, None)
                .is_ok()
        );
        let mut note = d.clone();
        note["source_id"] = Value::Null;
        assert!(prepare(note.clone(), "owner").is_err());
        note["part"] = json!(1);
        assert!(prepare(note, "owner").is_ok());
        for (key, bad) in [
            ("body", json!(format!("{full}a"))),
            ("confirmed_recipient", json!("other")),
            ("source", json!("target")),
            ("part", json!(2)),
            ("client_id", json!(0)),
            ("source_id", json!("0")),
            ("body", json!("XME1:secret")),
        ] {
            let mut clone = d.clone();
            clone[key] = bad;
            assert!(prepare(clone, "owner").is_err());
        }
        assert!(prepare(d, "wrong").is_err());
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
    fn scoped_record_round_trips_checked_handoffs_in_both_modes() {
        let record="<recordinfo><datalist><dataitem datatype=\"1\"><datadesc>contents</datadesc></dataitem></datalist></recordinfo>";
        let mut v = fixture();
        v["items"].as_array_mut().unwrap().truncate(1);
        v["items"][0]["card"] =
            json!({"record":{"title":"History","xml":record,"transcript":"contents"}});
        for separate in [true, false] {
            let draft: Draft = serde_json::from_value(v.clone()).unwrap();
            assert!(draft.single_record());
            let Prepared::App(p) = draft.prepare("owner", separate).unwrap() else {
                panic!("wrong message kind")
            };
            assert_eq!((p.subtype, p.destination.as_str()), (19, "target"));
            let envelope = format!("<msg>{}</msg>", p.content_xml);
            let decoded = wechat_ext_compat::forwarded::preview(&envelope).unwrap();
            if separate {
                assert_eq!(decoded.items[0].desc.as_deref(), Some("contents"));
            } else {
                assert_eq!(decoded.items[0].data_type, 17);
                assert_eq!(
                    decoded.items[0].nested_items[0].desc.as_deref(),
                    Some("contents")
                );
            }
        }
        v["items"][0]["card"]["record"]["transcript"] = json!("changed");
        assert!(serde_json::from_value::<Draft>(v)
            .unwrap()
            .prepare("owner", true)
            .is_err());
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
                Prepared::Contact { .. } | Prepared::Text { .. } => {
                    panic!("expected a location or web card")
                }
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
    fn saved_contact_and_quote_preserve_wire_type_visibility_and_restrictions() {
        use crate::message_projection::{permitted_app_type, static_card};
        use wechat_protocol::wire;
        let get = |ty, text: &str| {
            wire::decode_add_message(
                &crate::fixture_message_kind("source", "owner", text, 42, 1, ty),
                "owner",
            )
            .unwrap()
        };
        let parse = |v| serde_json::from_value::<Draft>(v).unwrap();
        for (ty, u) in [
            (42, "wxid_fixture"),
            (42, "gh_fixture"),
            (67, "desk@kefu.openim"),
        ] {
            let source=get(ty,&format!("<msg username='{u}' nickname='A &amp; B' alias='public' certflag='8' openimdesc='Support' antispamticket='receiver-only' privateNote='never-copy'/>"));
            let (_, _, projected) = static_card(&source, "owner").unwrap();
            let mut v = fixture();
            v["items"] = json!([v["items"][0]]);
            v["items"][0]["card"] = json!({"contact":projected["forwardInfo"]});
            assert!(parse(v.clone()).prepare("owner", false).is_err());
            let Prepared::Contact { kind, xml, .. } = parse(v).prepare("owner", true).unwrap()
            else {
                panic!("wrong route")
            };
            assert_eq!(u64::from(kind), ty);
            let doc = roxmltree::Document::parse(&xml).unwrap();
            let root = doc.root_element();
            assert_eq!(root.attribute("username"), Some(u));
            assert_eq!(root.attribute("nickname"), Some("A & B"));
            assert!(
                !xml.contains("receiver-only")
                    && !xml.contains("never-copy")
                    && !xml.contains("antispamticket")
            );
            if ty == 67 {
                assert_eq!(root.attribute("openimdesc"), Some("Support"))
            }
        }
        for (ty, u) in [
            (66, "work@openim"),
            (42, "work@openim"),
            (42, "bound@stranger"),
        ] {
            let source = get(ty, &format!("<msg username='{u}' nickname='Display'/>"));
            assert!(static_card(&source, "owner").unwrap().2["forwardInfo"].is_null());
        }
        for (flag,ok) in [("",true),("<disableforward>0</disableforward>",true),("<disableforward>1</disableforward>",false),
            ("<disableforward>0</disableforward><weappinfo><disableforward>TRUE</disableforward></weappinfo>",false),
            ("<disableforward>0</disableforward><disableforward>1</disableforward>",false),
            ("<disableforward><x/></disableforward>",false)] {
            for ty in [5,6,8,19,57] { let src=get(49,&format!("<msg><appmsg><type>{ty}</type>{flag}</appmsg></msg>"));
                assert_eq!(permitted_app_type(&src,"owner"),ok.then_some(ty)); }
        }
        let mut v = fixture();
        v["items"][0]["quote"] =
            json!({"id":"123","type":1,"name":"Nick","content":"<text> & quoted"});
        let result = parse(v.clone()).build("owner").unwrap();
        let outer = format!("<msg>{}</msg>", result.content_xml);
        let doc = roxmltree::Document::parse(&outer).unwrap();
        let raw = doc
            .descendants()
            .find(|n| n.has_tag_name("recorditem"))
            .unwrap()
            .text()
            .unwrap();
        let inner = roxmltree::Document::parse(raw).unwrap();
        let q = inner
            .descendants()
            .find(|n| n.has_tag_name("refermsgitem"))
            .unwrap();
        assert!(q
            .descendants()
            .any(|n| n.has_tag_name("content") && n.text() == Some("<text> & quoted")));
        v["items"][0]["quote"]["id"] = json!("42");
        assert!(parse(v).build("owner").is_err());
    }

    #[test]
    fn saved_media_round_trip_and_fail_closed() {
        use base64::{engine::general_purpose::STANDARD, Engine};
        let key = "000102030405060708090a0b0c0d0e0f";
        let digest = "0123456789abcdef0123456789abcdef";
        let photo=format!("<msg><img cdnmidimgurl='photo' cdnthumburl='small' aeskey='{key}' cdnthumbaeskey='{key}' length='16' cdnthumblength='8'/></msg>");
        let video = format!(
            "<msg><videomsg cdnvideourl='video' aeskey='{key}' length='64' playlength='2'/></msg>"
        );
        let file=format!("<msg><appmsg><type>6</type><title>note.txt</title><md5>{digest}</md5><appattach><cdnattachurl>file</cdnattachurl><aeskey>{key}</aeskey><totallen>4</totallen></appattach></appmsg></msg>");
        let sticker=format!("<msg><emoji len='32' md5='{digest}' cdnurl='https://wxapp.tc.qq.com/test'/><gameext type='0'/></msg>");
        let mut v = fixture();
        let mut rows = vec![];
        for (idx, (kind, ty, xml)) in [
            ("photo", 3, &photo),
            ("video", 43, &video),
            ("file", 49, &file),
            ("sticker", 47, &sticker),
        ]
        .into_iter()
        .enumerate()
        {
            let mut row = v["items"][0].clone();
            let id = 42 + idx as u64;
            row["id"] = json!(id.to_string());
            let packet = crate::fixture_message_kind("source", "owner", xml, id, 1, ty);
            row["media"] = json!({"kind":kind,"packet":STANDARD.encode(&packet)});
            if ty == 49 {
                row["media"]["name"] = json!("note.txt")
            }
            if ty == 47 {
                row["media"]["digest"] = json!(digest)
            }
            rows.push(row);
        }
        v["items"] = json!(rows);
        let d = |v: Value| serde_json::from_value::<Draft>(v).unwrap();
        let params = d(v.clone()).build("owner").unwrap();
        let envelope = format!("<msg>{}</msg>", params.content_xml);
        let outer = roxmltree::Document::parse(&envelope).unwrap();
        let raw = outer
            .descendants()
            .find(|n| n.has_tag_name("recorditem"))
            .unwrap()
            .text()
            .unwrap();
        let inner = roxmltree::Document::parse(raw).unwrap();
        let entries: Vec<_> = inner
            .descendants()
            .filter(|n| n.has_tag_name("dataitem"))
            .collect();
        assert_eq!(
            entries
                .iter()
                .map(|n| n.attribute("datatype").unwrap())
                .collect::<Vec<_>>(),
            ["2", "4", "8", "37"]
        );
        for (i, tag, want) in [
            (0, "cdndataurl", "photo"),
            (0, "cdnthumburl", "small"),
            (1, "duration", "2"),
            (2, "datatitle", "note.txt"),
            (3, "fullmd5", digest),
        ] {
            assert!(
                entries[i]
                    .descendants()
                    .any(|n| n.has_tag_name(tag) && n.text() == Some(want)),
                "absent {tag}"
            );
        }
        assert!(
            !raw.contains("https://") && !raw.contains("cdnmidimgurl") && !raw.contains("gameext")
        );
        for (xml, kind, ty) in [
            (photo.replace("cdnmidimgurl='photo'", ""), "photo", 3),
            (photo.replace("<img ", "<img expiretime='1' "), "photo", 3),
            (
                photo.replace("photo'", "https://example.invalid/x'"),
                "photo",
                3,
            ),
            (video.clone(), "photo", 43),
            (
                sticker.replace("gameext type='0'", "gameext type='1'"),
                "sticker",
                47,
            ),
        ] {
            let mut bad = v.clone();
            bad["items"][0]["media"] = json!({"kind":kind,"digest":digest,"packet":STANDARD.encode(crate::fixture_message_kind("source","owner",&xml,42,1,ty))});
            assert!(d(bad).build("owner").is_err());
        }
        for (from, to, id, stamp) in [
            ("source", "other", 42, 1),
            ("owner", "other", 42, 1),
            ("source", "owner", 43, 1),
            ("source", "owner", 42, 2),
        ] {
            let mut bad = v.clone();
            bad["items"][0]["media"]["packet"] =
                json!(STANDARD.encode(crate::fixture_message_kind(from, to, &photo, id, stamp, 3)));
            assert!(d(bad).build("owner").is_err());
        }
        let mut room = v.clone();
        room["source"] = json!("room@chatroom");
        room["items"] = json!([v["items"][0]]);
        room["items"][0]["sender"] = json!("member");
        let packet = crate::fixture_message_kind(
            "room@chatroom",
            "owner",
            &format!("member:\n{photo}"),
            42,
            1,
            3,
        );
        room["items"][0]["media"]["packet"] = json!(STANDARD.encode(packet));
        assert!(d(room.clone()).build("owner").is_ok());
        room["items"][0]["sender"] = json!("other-member");
        assert!(d(room).build("owner").is_err());
        let enterprise = format!("<msg><img tpurl='https://wwfile.work.weixin.qq.com/file' tpauthkey='fixture-token' aeskey='{key}' tplength='16'/></msg>");
        let mut tp = v.clone();
        let packet = crate::fixture_message_kind("source", "owner", &enterprise, 42, 1, 3);
        assert!(matches!(
            crate::pictures::plan_for(
                &packet,
                "owner",
                "source",
                "42",
                crate::pictures::Variant::Standard
            ),
            Some(crate::attachments::DownloadPlan::Tp(_))
        ));
        tp["items"][0]["media"]["packet"] = json!(STANDARD.encode(packet));
        assert!(d(tp).build("owner").is_err());
        let mut bad = v.clone();
        bad["items"][2]["media"]["name"] = json!("another.txt");
        assert!(d(bad).build("owner").is_err());
        v["items"] = json!([v["items"][0]]);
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
