//! Public fields of an explicitly reviewed app card. The original app XML is
//! not retained. Combined records use the same representation as upstream;
//! individual sends require a complete representable card, not a summary.
use anyhow::{ensure, Result};
use quick_xml::{events::BytesText, Writer};
use roxmltree::Node;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use wechat_protocol::{
    forward::{forward_app_msg_xml, RecordDataItem, RecordWebUrlItem},
    wire::AddMessage,
};

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Share {
    pub kind: u32,
    pub fields: BTreeMap<String, String>,
    pub identity: BTreeMap<String, String>,
    pub separate: bool,
}
impl std::fmt::Debug for Share {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PublicCard")
            .field("kind", &self.kind)
            .finish_non_exhaustive()
    }
}
fn clean(v: &str, limit: usize) -> bool {
    !v.trim().is_empty() && v.len()<=limit && !v.contains("XME1:") && !v.to_ascii_lowercase().contains(".xmepriv")
        && !v.chars().any(|c|(c.is_control()&&!matches!(c,'\n'|'\r'|'\t'))||matches!(c,'\u{061c}'|'\u{200e}'..='\u{200f}'|'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'|'\u{fffe}'|'\u{ffff}'))
}
fn public_text(v: &str) -> bool {
    !v.contains(['<', '>']) && !v.to_ascii_lowercase().contains("://")
}
fn appid(v: &str) -> bool {
    v.len() == 18 && v.starts_with("wx") && v.as_bytes()[2..].iter().all(|b| b.is_ascii_hexdigit())
}
fn static_page(v: &str) -> bool {
    let path = v.strip_prefix('/').unwrap_or(v);
    path.starts_with("pages/")
        && path.len() <= 512
        && path.split('/').all(|part| {
            !part.is_empty()
                && part != "."
                && part != ".."
                && part
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
        })
}
fn positive(v: &str) -> bool {
    v.parse::<u64>().is_ok_and(|n| n > 0 && n.to_string() == v)
}
fn child_kind(k: u32) -> Option<&'static str> {
    match k {
        33 | 36 => Some("weappinfo"),
        51 => Some("finderFeed"),
        63 => Some("finderLive"),
        _ => None,
    }
}
/// These upstream 49 subtypes have no specialized combined representation:
/// only their inert public link or text is sent. Never submit the native subtype.
pub(super) fn public_fallback(kind: u32) -> bool {
    matches!(
        kind,
        50 | 53 | 68 | 82 | 92 | 93 | 101 | 105 | 111 | 130 | 132 | 135 | 139
    )
}
fn public_url(v: &str) -> bool {
    let Some(url) = crate::message_projection::canonical_web(v) else {
        return false;
    };
    let Ok(url) = wechat_ext_compat::media_ext::validate_shared_link_url(&url) else {
        return false;
    };
    // Opaque application URLs are not an authorization to publish bearer data.
    url.fragment().is_none()
        && url.query_pairs().all(|(k, _)| {
            matches!(
                k.to_ascii_lowercase().as_str(),
                "id" | "page" | "lang" | "v"
            )
        })
}
fn valid_field(kind: u32, k: &str, v: &str) -> bool {
    if !clean(v, if k == "des" { 64 * 1024 } else { 16 * 1024 }) {
        return false;
    }
    match k {
        "title" | "des" => {
            (!public_fallback(kind) && !matches!(kind, 24 | 33 | 36 | 51 | 63)) || public_text(v)
        }
        "url" if kind == 87 || public_fallback(kind) => public_url(v),
        "url" => matches!(kind, 3 | 4) && crate::message_projection::canonical_web(v).is_some(),
        "sourcedisplayname" => matches!(kind, 3 | 4 | 33 | 36) && public_text(v) && v.len() <= 1024,
        "textannouncement" => kind == 87 && public_text(v),
        "appid" => appid(v),
        "sdkver" | "showtype" => v.parse::<u32>().is_ok(),
        "action" => v == "view",
        _ => false,
    }
}
fn valid_identity(kind: u32, k: &str, v: &str) -> bool {
    if !clean(v, 1024) {
        return false;
    }
    match (kind, k) {
        (33 | 36, "appid") => appid(v),
        (33 | 36, "pagepath") => static_page(v),
        (33 | 36, "username") => v.strip_suffix("@app").is_some_and(|s| {
            !s.is_empty()
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        }),
        (33 | 36, "sourcedisplayname") | (51 | 63, "nickname" | "bizNickname" | "desc") => {
            public_text(v)
        }
        (33 | 36, "type" | "version") => v.parse::<u32>().is_ok(),
        (51, "objectId") | (63, "objectId" | "feedId" | "liveId") => positive(v),
        // Do not acquire a parameterized page path, nonce, ticket or playback key on
        // receipt just to make a private deep link newly forwardable.
        _ => false,
    }
}
fn text(n: Node<'_, '_>) -> Option<String> {
    n.children()
        .all(|c| c.is_text())
        .then(|| n.children().filter_map(|c| c.text()).collect::<String>())
}
impl Share {
    pub fn preview(&self) -> &str {
        ["title", "des", "textannouncement"]
            .into_iter()
            .find_map(|k| self.fields.get(k))
            .or_else(|| self.identity.get("desc"))
            .map_or("应用卡片", String::as_str)
    }
    fn valid(&self) -> bool {
        if self
            .fields
            .iter()
            .chain(&self.identity)
            .map(|(k, v)| k.len() + v.len())
            .sum::<usize>()
            > 128 * 1024
        {
            return false;
        }

        if !self
            .fields
            .iter()
            .all(|(k, v)| valid_field(self.kind, k, v))
            || !self
                .identity
                .iter()
                .all(|(k, v)| valid_identity(self.kind, k, v))
            || self.identity.is_empty() != child_kind(self.kind).is_none()
        {
            return false;
        }
        let f = &self.fields;
        let id = &self.identity;
        match self.kind {
            k if public_fallback(k) => {
                !self.separate
                    && id.is_empty()
                    && !f.is_empty()
                    && f.keys()
                        .all(|k| matches!(k.as_str(), "title" | "des" | "url"))
            }
            1 => f.contains_key("title") || f.contains_key("des"),
            3 | 4 => f.contains_key("url"),
            24 => !self.separate && (f.contains_key("title") || f.contains_key("des")),
            33 | 36 => id.contains_key("appid") && id.contains_key("username"),
            51 => id.contains_key("objectId") && id.contains_key("desc"),
            63 => {
                (id.contains_key("feedId") || id.contains_key("liveId")) && id.contains_key("desc")
            }
            // Combined fallback in upstream is the public title, never the
            // notification XML. Do not manufacture it from a display label.
            87 => {
                f.contains_key("textannouncement")
                    && (self.separate
                        || f.contains_key("url")
                        || f.contains_key("title")
                        || f.contains_key("des"))
            }
            _ => false,
        }
    }
    fn child_xml(&self) -> Result<Option<String>> {
        let Some(tag) = child_kind(self.kind) else {
            return Ok(None);
        };
        let mut w = Writer::new(Vec::new());
        w.create_element(tag).write_inner_content(|w| {
            for (k, v) in &self.identity {
                w.create_element(k.as_str())
                    .write_text_content(BytesText::new(v))?;
            }
            Ok(())
        })?;
        Ok(Some(String::from_utf8(w.into_inner())?))
    }
    pub(super) fn project(
        self,
        own: &str,
        item: &mut RecordDataItem,
        separate: bool,
    ) -> Result<String> {
        ensure!(
            self.valid() && (!separate || self.separate),
            "invalid reviewed app card"
        );
        let f = &self.fields;
        let child = self.child_xml()?;
        let title = f.get("title").cloned();
        let desc = f.get("des").cloned();
        let url = f.get("url").cloned();
        if !separate {
            item.datatype = match self.kind {
                k if k == 87 || public_fallback(k) => {
                    if url.is_some() {
                        5
                    } else {
                        1
                    }
                }
                1 => 1,
                3 => 7,
                4 => 5,
                24 => 21,
                33 | 36 => 19,
                51 => 22,
                63 => 23,
                _ => unreachable!(),
            };
            if item.datatype == 1 {
                item.data_desc = Some(
                    title
                        .or(desc)
                        .ok_or_else(|| anyhow::anyhow!("no public record text"))?,
                );
            } else {
                item.data_title = title.clone();
                item.data_desc = desc.clone();
                item.link = url.clone();
                item.preserved_child_xml = child;
                if self.kind == 4 {
                    item.web_url = Some(RecordWebUrlItem {
                        page_title: title.unwrap_or_default(),
                        page_desc: desc.unwrap_or_default(),
                        clean_url: url.unwrap(),
                        page_thumb_url: None,
                    });
                }
            }
            return Ok(String::new());
        }
        let mut w = Writer::new(Vec::new());
        let mut app = w.create_element("appmsg");
        for a in ["appid", "sdkver"] {
            if let Some(v) = f.get(a) {
                app = app.with_attribute((a, v.as_str()));
            }
        }
        app.write_inner_content(|w| {
            w.create_element("type")
                .write_text_content(BytesText::new(&self.kind.to_string()))?;
            for (k, v) in f
                .iter()
                .filter(|(k, _)| !matches!(k.as_str(), "appid" | "sdkver"))
            {
                w.create_element(k.as_str())
                    .write_text_content(BytesText::new(v))?;
            }
            if let Some(xml) = child {
                w.get_mut().extend_from_slice(xml.as_bytes());
            }
            Ok(())
        })?;
        Ok(forward_app_msg_xml(own, &String::from_utf8(w.into_inner())?)?.1)
    }
}
/// The nested record writer uses the same field grammar as direct rich cards.
pub(super) fn checked_record_child(node: Node<'_, '_>, kind: u32) -> Option<String> {
    if Some(node.tag_name().name()) != child_kind(kind)
        || node.tag_name().namespace().is_some()
        || node.attributes().len() != 0
    {
        return None;
    }
    let mut identity = BTreeMap::new();
    for c in node.children() {
        if c.is_text() && c.text().unwrap_or("").trim().is_empty() {
            continue;
        }
        if !c.is_element() || c.tag_name().namespace().is_some() || c.attributes().len() != 0 {
            return None;
        }
        let key = c.tag_name().name();
        let v = text(c)?;
        if !valid_identity(kind, key, &v) || identity.insert(key.into(), v).is_some() {
            return None;
        }
    }
    let s = Share {
        kind,
        identity,
        fields: BTreeMap::new(),
        separate: false,
    };
    if !s.valid() {
        return None;
    }
    s.child_xml().ok()?
}

/// Verify the whole incoming shape before making a new preview for an otherwise
/// unsupported card. Refuse unknown non-empty payloads rather than promoting a
/// payment prompt, route, ticket or client action into the forwarding picker.
pub(super) fn fallback_from_node(app: Node<'_, '_>) -> Option<Share> {
    let kind = crate::message_projection::checked_app_type(app)?;
    if !public_fallback(kind) {
        return None;
    }
    if app.attributes().any(|a| {
        a.namespace().is_some()
            || !(a.value().is_empty()
                || (a.name() == "appid" && appid(a.value()))
                || (a.name() == "sdkver" && a.value().parse::<u32>().is_ok()))
    }) {
        return None;
    }
    let mut fields = BTreeMap::new();
    let mut seen = std::collections::HashSet::new();
    for n in app.children() {
        if n.is_text() && n.text().is_some_and(|v| v.trim().is_empty()) {
            continue;
        }
        if !n.is_element() || n.tag_name().namespace().is_some() || n.attributes().len() != 0 {
            return None;
        }
        let k = n.tag_name().name();
        if !seen.insert(k) {
            return None;
        }
        if matches!(k, "type" | "disableforward") {
            continue;
        }
        let v = text(n)?;
        if v.trim().is_empty() {
            continue;
        }
        match k {
            "title" | "des" | "url" if valid_field(kind, k, &v) => {
                fields.insert(k.to_owned(), v);
            }
            "action" if v == "view" => (),
            "showtype" if v == "0" => (),
            _ => return None,
        }
    }
    // No generated "[App Message]" and no extra text beside what the record carries.
    if !fields.contains_key("url") && fields.contains_key("title") {
        fields.remove("des");
    }
    let s = Share {
        kind,
        fields,
        separate: false,
        identity: BTreeMap::new(),
    };
    s.valid().then_some(s)
}
pub(super) fn project_message(msg: &AddMessage, own: &str) -> Option<Share> {
    if msg.message_type != 49 || (msg.from != own && msg.to != own) {
        return None;
    }
    let doc = crate::message_projection::message_xml(msg, own)?;
    let app = crate::message_projection::link_app(doc.root_element())?;
    let kind = crate::message_projection::checked_app_type(app)?;
    if public_fallback(kind) {
        return fallback_from_node(app);
    }
    if !matches!(kind, 1 | 3 | 4 | 24 | 33 | 36 | 51 | 63 | 87) {
        return None;
    }
    let mut out = Share {
        kind,
        fields: BTreeMap::new(),
        identity: BTreeMap::new(),
        separate: kind != 24,
    };
    for a in app.attributes() {
        if a.value().is_empty() {
            continue;
        }
        if a.namespace().is_none()
            && matches!(a.name(), "appid" | "sdkver")
            && valid_field(kind, a.name(), a.value())
        {
            out.fields.insert(a.name().into(), a.value().into());
        } else {
            out.separate = false
        }
    }
    let mut seen = std::collections::HashSet::new();
    for n in app.children() {
        if n.is_text() && n.text().unwrap_or("").trim().is_empty() {
            continue;
        }
        if !n.is_element() || n.tag_name().namespace().is_some() {
            return None;
        }
        let k = n.tag_name().name();
        if !seen.insert(k) {
            return None;
        }
        if matches!(k, "type" | "disableforward") {
            continue;
        }
        if Some(k) == child_kind(kind) {
            if n.attributes().len() != 0 {
                return None;
            }
            for c in n.children() {
                if c.is_text() && c.text().unwrap_or("").trim().is_empty() {
                    continue;
                }
                if !c.is_element()
                    || c.tag_name().namespace().is_some()
                    || c.attributes().len() != 0
                {
                    return None;
                }
                let key = c.tag_name().name();
                let v = text(c)?;
                if v.is_empty() || key == "disableforward" {
                    continue;
                }
                if !valid_identity(kind, key, &v) || out.identity.insert(key.into(), v).is_some() {
                    return None;
                }
            }
        } else {
            if n.attributes().len() != 0 {
                out.separate = false
            }
            let Some(v) = text(n) else {
                if kind == 87 && k == "url" {
                    return None;
                }
                out.separate = false;
                continue;
            };
            if v.is_empty() {
                continue;
            }
            if kind == 87 && k == "url" && !public_url(&v) {
                return None;
            }
            if matches!(
                k,
                "title"
                    | "des"
                    | "sourcedisplayname"
                    | "url"
                    | "action"
                    | "showtype"
                    | "textannouncement"
            ) && valid_field(kind, k, &v)
            {
                out.fields.insert(k.into(), v);
            } else {
                out.separate = false
            }
        }
    }
    // A server's public title/description can form a combined note. Its
    // attachment body, a restricted page and credentials never enter custody.
    out.valid().then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn project(k: u32, body: &str) -> Option<Share> {
        let xml = format!("<msg><appmsg><type>{k}</type>{body}</appmsg></msg>");
        let msg = crate::fixture_message_kind("source", "self", &xml, 400, 1, 49);
        project_message(
            &wechat_protocol::wire::decode_add_message(&msg, "self").unwrap(),
            "self",
        )
    }
    #[test]
    fn rich_app_uses_upstream_subtypes_and_nested_public_fields() {
        let mini="<title>Menu</title><weappinfo><username>gh_fixture@app</username><appid>wx1234567890abcdef</appid><pagepath>pages/menu/index</pagepath></weappinfo>";
        let link =
            "<title>T &amp; S</title><des>Description</des><url>https://example.com/view</url>";
        for (k, body, combined, separate) in [
            (1, "<title>Text</title>", 1, true),
            (3, link, 7, true),
            (4, link, 5, true),
            (
                24,
                "<title>Note</title><des>Excerpt</des><url>https://private.invalid/n</url>",
                21,
                false,
            ),
            (33, mini, 19, true),
            (36, mini, 19, true),
            (
                51,
                "<finderFeed><objectId>42</objectId><desc>Post</desc></finderFeed>",
                22,
                true,
            ),
            (
                63,
                "<finderLive><feedId>42</feedId><desc>Live</desc></finderLive>",
                23,
                true,
            ),
            (
                87,
                "<title>Title</title><textannouncement>Announcement</textannouncement>",
                1,
                true,
            ),
        ] {
            let card = project(k, body).unwrap();
            assert_eq!(card.separate, separate);
            let mut item = RecordDataItem::default();
            card.project("self", &mut item, false).unwrap();
            assert_eq!(item.datatype, combined);
            if let Some(tag) = child_kind(k) {
                let xml = item.preserved_child_xml.unwrap();
                let doc = roxmltree::Document::parse(&xml).unwrap();
                assert_eq!(doc.root_element().tag_name().name(), tag);
                assert_eq!(checked_record_child(doc.root_element(), k).unwrap(), xml);
            }
            let wire =
                project(k, body)
                    .unwrap()
                    .project("self", &mut RecordDataItem::default(), true);
            if separate {
                let wrapped = format!("<msg>{}</msg>", wire.unwrap());
                let doc = roxmltree::Document::parse(&wrapped).unwrap();
                assert_eq!(
                    doc.descendants()
                        .find(|n| n.has_tag_name("type"))
                        .unwrap()
                        .text(),
                    Some(k.to_string().as_str())
                );
                assert_eq!(
                    doc.descendants()
                        .find(|n| n.has_tag_name("fromusername"))
                        .unwrap()
                        .text(),
                    Some("self")
                );
            } else {
                assert!(wire.is_err());
            }
        }
    }
    #[test]
    fn public_fallback_covers_upstream_codes_without_relaying_original_app_payload() {
        for k in [50, 53, 68, 82, 92, 93, 101, 105, 111, 130, 132, 135, 139] {
            for (fields, expected) in [
                ("<title>Text</title><des>Unsent</des>", 1),
                ("<des>Text</des>", 1),
                (
                    "<title>View</title><des>Desc</des><url>https://example.com/item?id=4</url>",
                    5,
                ),
            ] {
                let share = project(k, fields).unwrap();
                assert!(!share.separate);
                let mut item = RecordDataItem::default();
                share.project("self", &mut item, false).unwrap();
                assert_eq!(item.datatype, expected);
                assert!(item.preserved_child_xml.is_none());
                if expected == 1 {
                    assert_eq!(item.data_desc.as_deref(), Some("Text"));
                    assert!(item.link.is_none())
                } else {
                    assert_eq!(item.link.as_deref(), Some("https://example.com/item?id=4"));
                    assert_eq!(item.data_desc.as_deref(), Some("Desc"))
                }
                assert!(project(k, fields)
                    .unwrap()
                    .project("self", &mut item, true)
                    .is_err());
            }
        }
        for body in [
            "",
            "<type>42</type><title>T</title>",
            "<title>T</title><action>pay</action>",
            "<title>T</title><wcpayinfo><transid>secret</transid></wcpayinfo>",
            "<title>T</title><url>file:///secret</url>",
            "<title>T</title><url>https://example.com/?ticket=secret</url>",
            "<des>XME1:secret</des>",
            "<title>T</title><disableforward>1</disableforward>",
            "<title>A</title><title>B</title>",
            "<title>T</title><private>hidden</private>",
        ] {
            assert!(project(53, body).is_none(), "{body}");
        }
        let mut item = RecordDataItem::default();
        project(87,"<title>T</title><url>https://example.com/notice</url><textannouncement>A</textannouncement>").unwrap()
            .project("self",&mut item,false).unwrap();
        assert_eq!(item.datatype, 5);
        assert!(project(
            87,
            "<url>wxpay://foo</url><textannouncement>A</textannouncement>"
        )
        .is_none());
    }

    #[test]
    fn rich_app_refuses_secrets_disabled_sources_and_opaque_actions() {
        let base="<title>Menu</title><weappinfo><username>gh_fixture@app</username><appid>wx1234567890abcdef</appid>X</weappinfo>";
        for hidden in [
            "<disableforward>1</disableforward>",
            "<shareTicket>private</shareTicket>",
            "<pagepath>pages/a?q=secret</pagepath>",
            "<pagepath>pages/../secret</pagepath>",
            "<appid>wx1234567890abcdef</appid>",
        ] {
            assert!(project(33, &base.replace("X", hidden)).is_none())
        }
        for k in [17, 74, 2000, 2001] {
            assert!(project(k, "<title>Do not relay</title>").is_none());
        }
        let link = "<title>T</title><url>https://example.com/public</url>";
        let media = project(
            3,
            &format!("{link}<dataurl>https://private.invalid/?token=x</dataurl>"),
        )
        .unwrap();
        assert!(!media.separate && !serde_json::to_string(&media).unwrap().contains("private"));
        assert!(project(3, &format!("{link}<disableforward>1</disableforward>")).is_none());
        let note = project(
            24,
            "<title>Note</title><url>https://private.invalid/?key=x</url>",
        )
        .unwrap();
        assert!(!serde_json::to_string(&note).unwrap().contains("private"));
    }
}
