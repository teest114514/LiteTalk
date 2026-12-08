//! Rebuild a shareable chat-history record, not the enclosing app/attachment
//! packet. Unrecognized content stays readable in the inbox, never partially sent.
use anyhow::{ensure, Context, Result};
use quick_xml::{
    events::{BytesEnd, BytesStart, BytesText, Event},
    Writer,
};
use roxmltree::{Document, Node, ParsingOptions};
use serde::Deserialize;
use std::collections::HashSet;
use wechat_protocol::forward::{forward_app_msg_xml, RecordDataItem};

const MAX: usize = 256 * 1024;
type Xml = Writer<Vec<u8>>;

fn parse(s: &str) -> Option<Document<'_>> {
    if s.len() > wechat_protocol::forward::MAX_FORWARD_APP_MSG_XML_BYTES {
        return None;
    }
    Document::parse_with_options(
        s,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 8192,
            ..Default::default()
        },
    )
    .ok()
}
fn tagged(n: Node<'_, '_>, tag: &str) -> bool {
    n.is_element() && n.tag_name().namespace().is_none() && n.has_tag_name(tag)
}
fn single<'a, 'i>(n: Node<'a, 'i>, tag: &str) -> Option<Node<'a, 'i>> {
    let mut children = n
        .children()
        .filter(|k| k.is_element() && k.tag_name().name() == tag);
    let first = children.next()?;
    (tagged(first, tag) && children.next().is_none()).then_some(first)
}
fn leaf(n: Node<'_, '_>) -> Option<String> {
    n.children()
        .all(|c| c.is_text())
        .then(|| n.children().filter_map(|c| c.text()).collect())
}
fn safe(value: &str) -> bool {
    !value.contains("XME1:") && !value.to_ascii_lowercase().contains(".xmepriv") &&
    !value.chars().any(|c| (c.is_control() && !matches!(c,'\t'|'\n')) || matches!(c,'\u{061c}'|'\u{200e}'..='\u{200f}'|'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
}
fn allowed(parent: &str, tag: &str) -> bool {
    match parent {
        "recordinfo" => matches!(
            tag,
            "fromscene" | "favcreatetime" | "isChatRoom" | "title" | "desc" | "datalist"
        ),
        "datalist" => tag == "dataitem",
        "dataitem" => matches!(
            tag,
            "sourcename"
                | "displayname"
                | "sourcetime"
                | "datatitle"
                | "datadesc"
                | "datafmt"
                | "link"
                | "cdndataurl"
                | "cdndatakey"
                | "cdnthumburl"
                | "cdnthumbkey"
                | "datasize"
                | "thumbsize"
                | "fullmd5"
                | "cdnencryver"
                | "duration"
                | "srcMsgLocalid"
                | "srcMsgCreateTime"
                | "fromnewmsgid"
                | "dataitemsource"
                | "weburlitem"
                | "locitem"
                | "recordxml"
                | "refermsgitem"
                | "weappinfo"
                | "finderFeed"
                | "finderLive"
        ),
        "dataitemsource" => matches!(
            tag,
            "fromusr" | "realchatname" | "sourcename" | "displayname"
        ),
        "weburlitem" => matches!(
            tag,
            "pagetitle" | "pagedesc" | "clean_url" | "pagethumb_url"
        ),
        "locitem" => matches!(tag, "lat" | "lng" | "label" | "poiname" | "poiid" | "scale"),
        "refermsgitem" => matches!(tag, "content" | "svrid" | "type" | "displayname"),
        _ => false,
    }
}
fn valid_leaf(tag: &str, val: &str) -> bool {
    if val.len() > 64 * 1024 || !safe(val) {
        return false;
    }
    match tag {
        "cdndataurl" | "cdnthumburl" => {
            !val.is_empty()
                && val.len() <= 8192
                && val
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_-=+.".contains(&b))
        }
        "cdndatakey" | "cdnthumbkey" | "fullmd5" => {
            val.len() == 32 && val.bytes().all(|b| b.is_ascii_hexdigit())
        }
        "link" | "clean_url" | "pagethumb_url" => {
            crate::message_projection::canonical_web(val).is_some()
        }
        "lat" | "lng" => val
            .parse::<f64>()
            .is_ok_and(|v| v.is_finite() && v.abs() <= if tag == "lat" { 90. } else { 180. }),
        "type" => matches!(val, "1" | "3" | "42" | "47" | "48" | "49" | "66" | "67"),
        "content" => !val.contains(['<', '>']) && val.len() <= 4096, // never relay an opaque quoted packet
        "svrid" | "srcMsgCreateTime" | "fromnewmsgid" | "favcreatetime" | "srcMsgLocalid"
        | "scale" | "duration" | "datasize" | "thumbsize" | "fromscene" | "cdnencryver" => {
            val.parse::<u64>().is_ok()
        }
        "isChatRoom" => matches!(val, "0" | "1"),
        "fromusr" | "realchatname" => {
            !val.is_empty() && val.len() <= 256 && !val.chars().any(char::is_whitespace)
        }
        _ => true,
    }
}
fn required(n: Node<'_, '_>, tag: &str) -> bool {
    single(n, tag).is_some_and(|c| !leaf(c).unwrap_or_default().trim().is_empty())
}
fn check_item(n: Node<'_, '_>) -> bool {
    let has = |tag| single(n, tag).is_some();
    let ty = n.attribute("datatype").unwrap_or("");
    if n.children()
        .filter(|c| c.is_element())
        .any(|c| !match c.tag_name().name() {
            "weappinfo" => ty == "19",
            "finderFeed" => ty == "22",
            "finderLive" => ty == "23",
            "recordxml" => ty == "17",
            "refermsgitem" => ty == "1",
            "weburlitem" | "link" => matches!(ty, "5" | "7"),
            "locitem" => ty == "6",
            "cdndataurl" | "cdndatakey" | "cdnthumburl" | "cdnthumbkey" | "fullmd5" | "datafmt"
            | "datasize" | "thumbsize" | "cdnencryver" | "duration" => {
                matches!(ty, "2" | "4" | "8" | "37")
            }
            _ => true,
        })
    {
        return false;
    }
    if let Some(q) = single(n, "refermsgitem") {
        if !["content", "svrid", "type"].iter().all(|s| required(q, s)) {
            return false;
        }
    }

    if has("cdndataurl") != has("cdndatakey") || has("cdnthumburl") != has("cdnthumbkey") {
        return false;
    }
    match n.attribute("datatype") {
        Some("1") => required(n, "datadesc") || required(n, "datatitle"),
        Some("2" | "4" | "8") => has("cdndataurl"),
        Some("37") => has("cdndataurl") || has("fullmd5"),
        Some("5" | "7") => {
            required(n, "link") || single(n, "weburlitem").is_some_and(|w| required(w, "clean_url"))
        }
        Some("6") => single(n, "locitem").is_some_and(|v| required(v, "lat") && required(v, "lng")),
        Some("17") => has("recordxml"),
        Some("19") => has("weappinfo"),
        Some("22") => has("finderFeed"),
        Some("23") => has("finderLive"),
        Some("21") => required(n, "datatitle") || required(n, "datadesc"),
        _ => false,
    }
}
fn embedded(n: Node<'_, '_>, w: &mut Xml, items: &mut usize, depth: usize) -> Option<()> {
    if depth > 8 {
        return None;
    }
    if let Some(root) = single(n, "recordinfo") {
        if !n
            .children()
            .all(|c| c == root || (c.is_text() && c.text().unwrap_or_default().trim().is_empty()))
        {
            return None;
        }
        write(root, w, items, depth)
    } else {
        let data = leaf(n)?;
        let doc = parse(data.trim())?;
        let root = doc.root_element();
        if !tagged(root, "recordinfo") {
            return None;
        }
        write(root, w, items, depth)
    }
}
fn write(n: Node<'_, '_>, w: &mut Xml, items: &mut usize, depth: usize) -> Option<()> {
    let tag = n.tag_name().name();
    if n.tag_name().namespace().is_some() || w.get_ref().len() > MAX {
        return None;
    }
    if let Some(kind) = match tag {
        "weappinfo" => Some(33),
        "finderFeed" => Some(51),
        "finderLive" => Some(63),
        _ => None,
    } {
        let xml = crate::forward_app::checked_record_child(n, kind)?;
        w.get_mut().extend_from_slice(xml.as_bytes());
        return (w.get_ref().len() <= MAX).then_some(());
    }
    let mut start = BytesStart::new(tag);
    for a in n.attributes() {
        let v = a.value();
        if a.namespace().is_some()
            || !match (tag, a.name()) {
                ("datalist", "count") => {
                    v.parse::<usize>().ok()
                        == Some(n.children().filter(|c| tagged(*c, "dataitem")).count())
                }
                ("dataitem", "dataid") => {
                    !v.is_empty()
                        && v.len() <= 128
                        && v.bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
                }
                ("dataitem", "datatype") => !v.is_empty(),
                _ => false,
            }
        {
            return None;
        }
        start.push_attribute((a.name(), v));
    }
    if tag == "recordinfo" && single(n, "datalist").is_none()
        || tag == "datalist" && !n.children().any(|c| tagged(c, "dataitem"))
    {
        return None;
    }
    if tag == "dataitem" {
        *items += 1;
        if *items > 100 || !check_item(n) {
            return None;
        }
    }
    w.write_event(Event::Start(start)).ok()?;
    if tag == "recordxml" {
        embedded(n, w, items, depth + 1)?;
    } else if matches!(
        tag,
        "recordinfo"
            | "datalist"
            | "dataitem"
            | "dataitemsource"
            | "weburlitem"
            | "locitem"
            | "refermsgitem"
    ) {
        let mut names = HashSet::new();
        for c in n.children() {
            if c.is_text() && c.text()?.trim().is_empty() {
                continue;
            }
            if !c.is_element()
                || !allowed(tag, c.tag_name().name())
                || (tag != "datalist" && !names.insert(c.tag_name().name()))
            {
                return None;
            }
            write(c, w, items, depth)?;
        }
    } else {
        let val = leaf(n)?;
        if !valid_leaf(tag, &val) {
            return None;
        }
        w.write_event(Event::Text(BytesText::new(&val))).ok()?;
    }
    w.write_event(Event::End(BytesEnd::new(tag))).ok()?;
    (w.get_ref().len() <= MAX).then_some(())
}
fn app_node<'a, 'i>(doc: &'a Document<'i>) -> Option<Node<'a, 'i>> {
    let root = doc.root_element();
    if tagged(root, "appmsg") {
        Some(root)
    } else if tagged(root, "msg") {
        single(root, "appmsg")
    } else {
        None
    }
}
pub(super) fn record_type(xml: &str) -> Option<u32> {
    let doc = parse(xml.trim())?;
    let app = app_node(&doc)?;
    crate::message_projection::checked_app_type(app).filter(|v| matches!(v, 19 | 40))
}
pub(super) fn from_app(xml: &str) -> Option<String> {
    let doc = parse(xml.trim())?;
    let app = app_node(&doc)?;
    if !matches!(crate::message_projection::checked_app_type(app)?, 19 | 40) {
        return None;
    }
    let mut w = Writer::new(Vec::new());
    embedded(single(app, "recorditem")?, &mut w, &mut 0, 0)?;
    String::from_utf8(w.into_inner()).ok()
}

/// A fetched app fragment may include the sender as a trailing sibling. Do
/// not transport that sender or the wrapper; authorization stays on the parent.
pub(super) fn from_expanded(data: &[u8]) -> Option<String> {
    if data.len() > wechat_protocol::forward::MAX_FORWARD_APP_MSG_XML_BYTES {
        return None;
    }
    let mut xml = std::str::from_utf8(data)
        .ok()?
        .trim_start_matches('\u{feff}')
        .trim();
    if let Some(rest) = xml
        .strip_prefix("<?xml")
        .filter(|s| s.starts_with(char::is_whitespace))
    {
        xml = rest.split_once("?>")?.1.trim_start()
    }
    while let Some(rest) = xml.strip_prefix("<!--") {
        xml = rest.split_once("-->")?.1.trim_start()
    }
    if xml.starts_with("<appmsg") {
        from_app(&format!("<msg>{xml}</msg>"))
    } else {
        from_app(xml)
    }
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Record {
    pub title: String,
    pub summary: Option<String>,
    pub xml: String,
    pub transcript: String,
}
impl std::fmt::Debug for Record {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ReviewedRecord")
    }
}
impl Record {
    pub fn project(self, own: &str, item: &mut RecordDataItem) -> Result<String> {
        ensure!(
            !self.title.trim().is_empty()
                && self.title.len() <= 1024
                && safe(&self.title)
                && self
                    .summary
                    .as_deref()
                    .is_none_or(|s| s.len() <= 4096 && safe(s)),
            "invalid record header"
        );
        let doc = parse(&self.xml).context("invalid record")?;
        let root = doc.root_element();
        let mut canonical = Writer::new(Vec::new());
        ensure!(
            tagged(root, "recordinfo")
                && write(root, &mut canonical, &mut 0, 0).is_some()
                && canonical.into_inner() == self.xml.as_bytes(),
            "invalid record content"
        );
        let mut w = Writer::new(Vec::new());
        w.create_element("appmsg").write_inner_content(|w| {
            for (tag, val) in [
                ("type", "19"),
                ("action", "view"),
                ("title", self.title.as_str()),
                ("des", self.summary.as_deref().unwrap_or("")),
                ("recorditem", self.xml.as_str()),
            ] {
                w.create_element(tag)
                    .write_text_content(BytesText::new(val))?;
            }
            Ok(())
        })?;
        let (_, wire) = forward_app_msg_xml(own, &String::from_utf8(w.into_inner())?)?;
        let display = wechat_ext_compat::forwarded::preview(&format!("<msg>{wire}</msg>"))
            .context("invalid record preview")?;
        ensure!(
            !display.truncated && display.transcript.as_deref() == Some(self.transcript.as_str()),
            "record preview changed"
        );
        item.datatype = 17;
        item.data_title = Some(self.title);
        item.data_desc = self.summary;
        item.nested_record_xml = Some(self.xml);
        Ok(wire)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn list(entries: &str) -> String {
        format!("<recordinfo><datalist>{entries}</datalist></recordinfo>")
    }
    fn app(record: &str) -> String {
        format!("<msg><appmsg><type>19</type><title>History</title><recorditem>{record}</recorditem><appattach><attachid>not-a-share-field</attachid></appattach></appmsg></msg>")
    }
    const TEXT:&str="<dataitem datatype=\"1\" dataid=\"copy\"><sourcename>F</sourcename><datadesc>A &amp; B</datadesc><fromnewmsgid>23</fromnewmsgid></dataitem>";
    #[test]
    fn scoped_record_preserves_nested_structure_and_never_wraps_the_original_packet() {
        let photo="<dataitem datatype=\"2\"><datatitle>Photo</datatitle><cdndataurl>file_A</cdndataurl><cdndatakey>0123456789abcdef0123456789abcdef</cdndatakey></dataitem>";
        let record = list(&format!(
            "{photo}<dataitem datatype=\"17\"><recordxml><![CDATA[{}]]></recordxml></dataitem>",
            list(TEXT)
        ));
        let normalized = from_app(&app(&record)).unwrap();
        assert!(!normalized.contains("CDATA") && !normalized.contains("attachid"));
        let mut item = RecordDataItem::default();
        let single = Record {
            title: "History".into(),
            summary: None,
            xml: normalized.clone(),
            transcript: wechat_ext_compat::forwarded::preview(&app(&normalized))
                .unwrap()
                .transcript
                .unwrap(),
        }
        .project("owner", &mut item)
        .unwrap();
        assert_eq!(item.datatype, 17);
        assert_eq!(item.nested_record_xml.as_ref(), Some(&normalized));
        let wire = format!("<msg>{single}</msg>");
        assert_eq!(from_app(&wire), Some(normalized));
        let preview = wechat_ext_compat::forwarded::preview(&wire).unwrap();
        assert_eq!(preview.items.len(), 2);
        assert_eq!(
            preview.items[1].nested_items[0].desc.as_deref(),
            Some("A & B")
        );
        assert!(!wire.contains("not-a-share-field"));
    }
    #[test]
    fn scoped_record_expanded_fragment_keeps_neither_sender_nor_outer_attachment() {
        let app = app(&list(TEXT));
        let frag = app
            .strip_prefix("<msg>")
            .unwrap()
            .strip_suffix("</msg>")
            .unwrap();
        let expanded=format!("<?xml version='1.0'?><!-- fixture -->{frag}<fromusername>original-owner</fromusername>");
        let normalized = from_expanded(expanded.as_bytes()).unwrap();
        assert_eq!(from_app(&app), Some(normalized.clone()));
        assert!(!normalized.contains("original-owner"));
        assert!(from_expanded(
            expanded
                .replace("<type>", "<disableforward>1</disableforward><type>")
                .as_bytes()
        )
        .is_none());
    }

    #[test]
    fn scoped_record_refuses_opaque_or_partial_items_as_a_whole() {
        for entry in [
            "<dataitem datatype='8'><datatitle>x</datatitle></dataitem>",
            "<dataitem datatype='37'><fullmd5>xyz</fullmd5></dataitem>",
            "<dataitem datatype='1'><datadesc>XME1:pair</datadesc></dataitem>",
            "<dataitem datatype='1'><datadesc>x</datadesc><recordxml>hidden</recordxml></dataitem>",
            "<dataitem datatype='1'><datadesc>x</datadesc><tpauthkey>secret</tpauthkey></dataitem>",
            "<dataitem datatype='1'><datadesc>x</datadesc><datadesc>y</datadesc></dataitem>",
            "<dataitem datatype='17'><recordxml>&lt;Z/&gt;</recordxml></dataitem>",
            "<dataitem datatype='5'><link>https://user:pw@example.com/a</link></dataitem>",
            "<dataitem datatype='9'><datadesc>no placeholder</datadesc></dataitem>",
            "<dataitem datatype='1' xmlns='urn:other'><datadesc>spoof</datadesc></dataitem>",
        ] {
            assert!(
                from_app(&app(&list(&format!("{TEXT}{entry}")))).is_none(),
                "{entry}"
            );
        }
        let full = app(&list(TEXT));
        for v in [
            full.replace("<type>", "<disableforward>1</disableforward><type>"),
            full.replace("<datalist>", "<datalist count='2'>"),
            format!("<!DOCTYPE msg [<!ENTITY nope 'x'>]>{full}"),
            app(&list(&TEXT.repeat(101))),
        ] {
            assert!(from_app(&v).is_none());
        }
    }
}
