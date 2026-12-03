//! Read-only projection of native favorite XML. Never return raw XML, CDN
//! locators, encryption keys, account identifiers or mini-app routing tokens.
use super::{clean, note_read};
use roxmltree::{Document, Node};
use serde::{Serialize, Serializer};
use std::collections::BTreeSet;

const MAX_PARTS: usize = 64;
const MAX_XML: usize = 512 * 1024;
const NOTE_HTML_ID: &str = "WeNoteHtmlFile";
const MAX_RECORD_ENTRIES: usize = 128;
const MAX_RECORD_BYTES: usize = 64 * 1024;

#[derive(Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub(super) struct Rich {
    parts: Vec<Part>,
    truncated: bool,
    link: Option<String>,
    location: Option<Location>,
    publisher: Option<String>,
    caption: Option<String>,
    note_document: bool,
}

impl Rich {
    pub(super) fn use_copy_preview(&mut self, location: Location) {
        self.location = Some(location);
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Part {
    kind: i32,
    title: String,
    body: String,
    format: Option<String>,
    original: bool,
    byte_count: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub(super) struct Location {
    latitude: f64,
    longitude: f64,
    name: String,
    address: String,
}

// All construction is private to this module and uses bounded finite
// coordinates. In particular, no NaN can break reflexive comparison.
impl Eq for Location {}

#[derive(Serialize)]
pub(super) struct ChatRecordProjection {
    title: String,
    entries: Vec<ChatRecordEntry>,
    truncated: bool,
}

impl ChatRecordProjection {
    pub(super) fn into_original(self, entry: u8) -> Option<note_read::Original> {
        self.entries.into_iter().nth(usize::from(entry))?.original
    }
}

#[derive(Serialize)]
struct ChatRecordEntry {
    kind: i32,
    sender: String,
    time: String,
    title: String,
    text: String,
    address: Option<String>,
    depth: u8,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "project_record_original"
    )]
    original: Option<note_read::Original>,
}

fn project_record_original<S: Serializer>(
    original: &Option<note_read::Original>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Preview<'a> {
        kind: &'static str,
        format: &'static str,
        byte_count: usize,
        #[serde(skip_serializing_if = "Option::is_none")]
        name: Option<&'a str>,
        #[serde(skip_serializing_if = "Option::is_none")]
        profile: Option<&'static str>,
    }
    original
        .as_ref()
        .map(|asset| Preview {
            kind: asset.public_kind(),
            format: asset.format.label(),
            byte_count: asset.len(),
            name: asset.display_name(),
            profile: asset.public_profile(),
        })
        .serialize(serializer)
}

impl ChatRecordEntry {
    fn displayed_bytes(&self) -> usize {
        self.sender.len()
            + self.time.len()
            + self.title.len()
            + self.text.len()
            + self.address.as_ref().map_or(0, String::len)
            + self
                .original
                .as_ref()
                .and_then(note_read::Original::display_name)
                .map_or(0, str::len)
    }
}

/// Project the direct rows of one classic type-14 Favorite, in native list
/// order. Source names and times are display strings, not account bindings
/// or parsed epochs. Nested recordxml and unknown payloads stay opaque.
/// For a supported direct original, return limited display metadata only;
/// the corresponding resource remains native and no bytes are retrieved here.
pub(super) fn chat_record(raw: &[u8]) -> Option<ChatRecordProjection> {
    let doc = document(raw)?;
    let root = doc.root_element();
    if root.tag_name().namespace().is_some() || record_attribute(root, "type")? != "14" {
        return None;
    }
    let list = one(root, "datalist")?;
    if list.tag_name().namespace().is_some()
        || !list
            .attributes()
            .all(|at| at.namespace().is_none() && at.name() == "count")
    {
        return None;
    }
    let is_row = |node: Node<'_, '_>| {
        node.is_element() && node.tag_name().namespace().is_none() && node.has_tag_name("dataitem")
    };
    if !list.children().all(|node| {
        is_row(node)
            || (node.is_text()
                && node
                    .text()
                    .is_some_and(|s| s.bytes().all(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))))
    }) {
        return None;
    }
    let count = list.children().filter(|node| is_row(*node)).count();
    if count == 0
        || list
            .attribute("count")
            .is_some_and(|declared| declared != count.to_string())
    {
        return None;
    }
    // Scan every direct row, including the part beyond the display limit,
    // before granting any external attachment authority at a row ordinal.
    let original_roles_unique = {
        let mut ids = BTreeSet::new();
        list.children().filter(|node| is_row(*node)).all(|node| {
            let mut identities = node.attributes().filter(|attr| {
                attr.name().eq_ignore_ascii_case("dataid")
                    || attr.name().eq_ignore_ascii_case("data_id")
            });
            match identities.next() {
                None => true,
                Some(attr) => {
                    attr.name() == "dataid"
                        && attr.namespace().is_none()
                        && identities.next().is_none()
                        && !attr.value().is_empty()
                        && ids.insert(attr.value())
                }
            }
        })
    };
    let mut clipped = false;
    let title = record_display(root, "title", 256, &mut clipped)?;
    let mut displayed = title.len();
    let mut entries = Vec::with_capacity(count.min(MAX_RECORD_ENTRIES));
    for node in list.children().filter(|node| is_row(*node)) {
        if entries.len() == MAX_RECORD_ENTRIES {
            clipped = true;
            break;
        }
        let raw_kind = record_attribute(node, "datatype")?;
        let kind = raw_kind.parse::<i32>().ok()?;
        if kind <= 0 || kind.to_string() != raw_kind {
            return None;
        }
        let entry = ChatRecordEntry {
            kind,
            sender: record_display(node, "datasrcname", 256, &mut clipped)?,
            time: record_display(node, "datasrctime", 128, &mut clipped)?,
            title: if matches!(kind, 1 | 2 | 3 | 4 | 5 | 6 | 8 | 15 | 17 | 20) {
                record_display(node, "datatitle", 256, &mut clipped)?
            } else {
                String::new()
            },
            text: if matches!(kind, 1 | 5) {
                record_display(node, "datadesc", 2048, &mut clipped)?
            } else {
                String::new()
            },
            address: if kind == 5 {
                record_address(node)
            } else {
                None
            },
            depth: 0,
            original: if original_roles_unique {
                note_read::chat_record_row_original(node, kind)
            } else {
                None
            },
        };
        displayed += entry.displayed_bytes();
        if displayed > MAX_RECORD_BYTES {
            clipped = true;
            break;
        }
        entries.push(entry);
    }
    (!entries.is_empty()).then_some(ChatRecordProjection {
        title,
        entries,
        truncated: clipped,
    })
}

fn record_attribute<'a>(node: Node<'a, '_>, name: &str) -> Option<&'a str> {
    let mut matches = node.attributes().filter(|at| at.name() == name);
    let attr = matches.next()?;
    (attr.namespace().is_none() && matches.next().is_none()).then(|| attr.value())
}

fn record_scalar<'a>(node: Node<'a, '_>, name: &str) -> Option<Option<&'a str>> {
    let mut matches = node.children().filter(|child| child.has_tag_name(name));
    let Some(scalar) = matches.next() else {
        return Some(None);
    };
    if matches.next().is_some()
        || scalar.tag_name().namespace().is_some()
        || scalar.attributes().len() != 0
    {
        return None;
    }
    let mut children = scalar.children();
    match (children.next(), children.next()) {
        (None, None) => Some(None),
        (Some(text), None) if text.is_text() => Some(text.text()),
        _ => None,
    }
}

fn record_display(
    node: Node<'_, '_>,
    name: &str,
    max: usize,
    clipped: &mut bool,
) -> Option<String> {
    let raw = record_scalar(node, name)?.unwrap_or_default();
    // Match the app's display boundary without stripping meaningful emoji
    // and script joiners. Treat the native label/time as inert text.
    let safe: String = raw
        .chars()
        .filter(|&ch| {
            (!record_format_scalar(ch) || matches!(ch, '\u{200c}' | '\u{200d}'))
                && !matches!(ch, '\u{fffe}' | '\u{ffff}')
        })
        .collect();
    *clipped |= safe.trim().len() > max;
    Some(clean(&safe, max))
}

fn record_format_scalar(ch: char) -> bool {
    matches!(
        ch,
        '\u{00ad}'
            | '\u{0600}'..='\u{0605}'
            | '\u{061c}'
            | '\u{06dd}'
            | '\u{070f}'
            | '\u{0890}'..='\u{0891}'
            | '\u{08e2}'
            | '\u{180e}'
            | '\u{200b}'..='\u{200f}'
            | '\u{202a}'..='\u{202e}'
            | '\u{2060}'..='\u{2064}'
            | '\u{2066}'..='\u{206f}'
            | '\u{feff}'
            | '\u{fff9}'..='\u{fffb}'
            | '\u{110bd}'
            | '\u{110cd}'
            | '\u{13430}'..='\u{1343f}'
            | '\u{1bca0}'..='\u{1bca3}'
            | '\u{1d173}'..='\u{1d17a}'
            | '\u{e0001}'
            | '\u{e0020}'..='\u{e007f}'
    )
}

fn record_address(row: Node<'_, '_>) -> Option<String> {
    // The row's direct `link` is the only address field in this profile.
    // Never substitute a thumbnail, source URL, or nested record payload.
    let raw = record_scalar(row, "link")??;
    if !(1..=2048).contains(&raw.len())
        || raw.chars().any(|ch| {
            ch.is_control() || record_format_scalar(ch) || matches!(ch, '\u{fffe}' | '\u{ffff}')
        })
    {
        return None;
    }
    let (_, rest) = raw.split_once("://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    if authority.contains('%') || authority.ends_with(':') {
        return None;
    }
    let accepted = wechat_protocol::favorites::favorite_web_address(raw).ok()?;
    let url = wechat_protocol::media::validate_shared_link_url(&accepted).ok()?;
    (url.port() != Some(0)).then_some(accepted)
}

pub(super) fn document(raw: &[u8]) -> Option<Document<'_>> {
    if raw.len() > MAX_XML {
        return None;
    }
    let doc = Document::parse_with_options(
        std::str::from_utf8(raw).ok()?,
        roxmltree::ParsingOptions {
            allow_dtd: false,
            nodes_limit: 16_384,
            ..Default::default()
        },
    )
    .ok()?;
    doc.root_element().has_tag_name("favitem").then_some(doc)
}

pub(super) fn one<'a, 'input: 'a>(node: Node<'a, 'input>, name: &str) -> Option<Node<'a, 'input>> {
    let mut children = node.children().filter(|n| n.has_tag_name(name));
    let first = children.next()?;
    children.next().is_none().then_some(first)
}

pub(super) fn leaf<'a>(node: Node<'a, '_>, name: &str) -> Option<&'a str> {
    let node = one(node, name)?;
    let mut children = node.children();
    let text = children.next()?;
    if children.next().is_none() && text.is_text() {
        text.text()
    } else {
        None
    }
}

pub(super) fn display(node: Node<'_, '_>, name: &str, limit: usize) -> String {
    clean(leaf(node, name).unwrap_or_default(), limit)
}

pub(super) fn parts<'a, 'input: 'a>(
    root: Node<'a, 'input>,
) -> impl Iterator<Item = Node<'a, 'input>> {
    one(root, "datalist")
        .into_iter()
        .flat_map(|list| list.children().filter(|n| n.has_tag_name("dataitem")))
}

fn kind(node: Node<'_, '_>, attr: &str) -> i32 {
    node.attribute(attr)
        .and_then(|s| s.parse::<i32>().ok())
        .filter(|v| *v > 0)
        .unwrap_or_default()
}

fn location(node: Node<'_, '_>) -> Option<Location> {
    let coordinate = |field, max: f64| {
        leaf(node, field)
            .and_then(|text| text.parse::<f64>().ok())
            .filter(|n| (-max..=max).contains(n))
    };
    Some(Location {
        latitude: coordinate("lat", 90.0)?,
        longitude: coordinate("lng", 180.0)?,
        name: display(node, "poiname", 256),
        address: display(node, "label", 512),
    })
}

/// Only a nested native location row may supply a note location card. The
/// original name, address, and coordinates are display metadata, not a
/// destination URL or a request to locate the device. POI IDs are not exported.
pub(super) fn note_location(part: Node<'_, '_>) -> Option<Location> {
    if !part.has_tag_name("dataitem")
        || part.tag_name().namespace().is_some()
        || part.attribute("datatype") != Some("6")
    {
        return None;
    }
    projected_locitem(one(part, "locitem")?)
}

/// Preview exactly the standalone location chosen as a copy source, without
/// passing its raw numeric syntax, native zoom, or POI ID out of the bridge.
pub(super) fn location_copy_preview(raw: &[u8]) -> Option<Location> {
    let doc = document(raw)?;
    let root = doc.root_element();
    if root.attribute("type") != Some("6") || root.tag_name().namespace().is_some() {
        return None;
    }
    projected_locitem(one(root, "locitem")?)
}

fn projected_locitem(record: Node<'_, '_>) -> Option<Location> {
    if record.tag_name().namespace().is_some() || record.attributes().len() != 0 {
        return None;
    }
    let mut fields = std::collections::BTreeSet::new();
    for node in record.children() {
        if !node.is_element() {
            if node.is_text() && !node.text().unwrap_or_default().trim().is_empty() {
                return None;
            }
            continue;
        }
        let name = node.tag_name().name();
        let limit = match name {
            "lat" | "lng" | "scale" => 32,
            "label" | "poiname" => 4096,
            "poiid" => 1024,
            _ => return None,
        };
        if node.tag_name().namespace().is_some()
            || node.attributes().len() != 0
            || !fields.insert(name)
            || !node.children().all(|child| child.is_text())
            || node.children().count() > 1
            || node.text().is_some_and(|value| value.len() > limit)
        {
            return None;
        }
        if name == "scale"
            && !node
                .text()
                .and_then(|value| value.parse::<f64>().ok())
                .is_some_and(f64::is_finite)
        {
            return None;
        }
    }
    if !fields.contains("scale") {
        return None;
    }
    let mut projected = location(record)?;
    projected.name = location_label(record, "poiname", 256);
    projected.address = location_label(record, "label", 512);
    Some(projected)
}

fn location_label(node: Node<'_, '_>, name: &str, limit: usize) -> String {
    let Some(raw) = leaf(node, name) else {
        return String::new();
    };
    let flattened: String = raw
        .chars()
        .filter_map(|c| match c {
            '\n' | '\r' | '\t' | '\u{0085}' | '\u{2028}' | '\u{2029}' => Some(' '),
            '\u{206a}'..='\u{206f}' => None,
            _ => Some(c),
        })
        .collect();
    clean(&flattened, limit)
}

fn link(root: Node<'_, '_>) -> Option<String> {
    let source = one(root, "source").and_then(|node| leaf(node, "link"));
    let web = one(root, "weburlitem").and_then(|node| leaf(node, "clean_url"));
    let raw = source.or(web)?;
    wechat_protocol::favorites::favorite_web_address(raw).ok()
}

pub(super) struct LinkEdit<'a> {
    raw: &'a str,
    old_title: String,
    old_address: String,
    version: u32,
    ranges: [(std::ops::Range<usize>, &'static str); 5],
}

// Whole-item edits require the exact self-created simple link shape. Do not
// carry another website's thumbnail, app share payload or divergent canonical
// URL into a replacement. Everything else remains byte-for-byte identical.
pub(super) fn link_edit<'a>(bytes: &'a [u8], owner: &str) -> Option<LinkEdit<'a>> {
    let raw = std::str::from_utf8(bytes).ok()?;
    if raw.len() > 16_384 || !raw.starts_with("<favitem") {
        return None;
    }
    let doc = document(bytes)?;
    let root = doc.root_element();
    if root.attribute("type") != Some("5")
        || !root.children().filter(|n| n.is_element()).all(|n| {
            matches!(
                n.tag_name().name(),
                "title" | "source" | "weburlitem" | "taglist" | "tagidlist" | "deviceid"
            )
        })
    {
        return None;
    }
    let source = one(root, "source")?;
    let web = one(root, "weburlitem")?;
    if source.attribute("sourcetype") != Some("6")
        || leaf(source, "fromusr") != Some(owner)
        || !web
            .children()
            .filter(|n| n.is_element())
            .all(|n| matches!(n.tag_name().name(), "pagetitle" | "clean_url"))
    {
        return None;
    }
    let address = leaf(source, "link")?;
    let title = leaf(root, "title")?;
    if leaf(web, "clean_url") != Some(address)
        || leaf(web, "pagetitle") != Some(title)
        || title.trim().is_empty()
        || clean(title, 256) != title
    {
        return None;
    }
    wechat_protocol::favorites::favorite_web_address(address).ok()?;
    let version = root.attribute_node("version")?;
    let original = version.value().parse::<u32>().ok()?.checked_add(1)?;
    let range = |node, name| {
        let element = one(node, name)?;
        (element.attributes().len() == 0).then(|| element.range())
    };
    Some(LinkEdit {
        raw,
        old_title: title.to_owned(),
        old_address: address.to_owned(),
        version: original,
        ranges: [
            (version.range_value(), ""),
            (range(root, "title")?, "title"),
            (range(source, "link")?, "link"),
            (range(web, "pagetitle")?, "pagetitle"),
            (range(web, "clean_url")?, "clean_url"),
        ],
    })
}

impl LinkEdit<'_> {
    pub(super) fn revise(mut self, title: &str, address: &str) -> Option<String> {
        let title = title.trim();
        if title.is_empty() || clean(title, 256) != title {
            return None;
        }
        let address = wechat_protocol::favorites::favorite_web_address(address).ok()?;
        if title == self.old_title && address == self.old_address {
            return None;
        }
        let escaped = |text: &str| {
            text.replace('&', "&amp;")
                .replace('<', "&lt;")
                .replace('>', "&gt;")
        };
        let mut output = self.raw.to_owned();
        self.ranges
            .sort_unstable_by_key(|(range, _)| std::cmp::Reverse(range.start));
        for (range, name) in self.ranges {
            let value = match name {
                "link" | "clean_url" => format!("<{name}>{}</{name}>", escaped(&address)),
                "title" | "pagetitle" => format!("<{name}>{}</{name}>", escaped(title)),
                _ => self.version.to_string(),
            };
            output.replace_range(range, &value);
        }
        (output.len() <= 32 * 1024 && document(output.as_bytes()).is_some()).then_some(output)
    }
}

fn preview(root: Node<'_, '_>, limit: usize) -> String {
    match kind(root, "type") {
        5 => one(root, "weburlitem")
            .map(|node| display(node, "pagedesc", limit))
            .unwrap_or_default(),
        14 | 18 => parts(root)
            .take(MAX_PARTS)
            .filter(|node| kind(*node, "datatype") == 1)
            .map(|node| display(node, "datadesc", limit))
            .find(|text| !text.is_empty())
            .unwrap_or_default(),
        6 => one(root, "locitem")
            .map(|node| display(node, "poiname", limit))
            .unwrap_or_default(),
        20 => one(root, "finderFeed")
            .map(|node| display(node, "desc", limit))
            .unwrap_or_default(),
        _ => String::new(),
    }
}

pub(super) fn preview_text(raw: &[u8]) -> String {
    document(raw)
        .map(|doc| preview(doc.root_element(), 8192))
        .unwrap_or_default()
}

fn original_fields(node: Node<'_, '_>, locator: &str, key: &str) -> bool {
    leaf(node, locator).is_some_and(|value| !value.is_empty())
        && leaf(node, key).is_some_and(|value| !value.is_empty())
}

pub(super) fn rich(raw: &[u8]) -> Rich {
    let Some(doc) = document(raw) else {
        return Rich::default();
    };
    let root = doc.root_element();
    let mut rich = Rich::default();
    let note = kind(root, "type") == 18;
    for node in parts(root) {
        let data_kind = kind(node, "datatype");
        // The structural HTML document lives on a type-8 row with the
        // reserved htmlid. It is not a user-visible attachment, and a title
        // or a file extension alone is not evidence of a note document.
        if note && data_kind == 8 && node.attribute("htmlid") == Some(NOTE_HTML_ID) {
            rich.note_document = true;
            continue;
        }
        if rich.parts.len() == MAX_PARTS {
            rich.truncated = true;
            continue;
        }
        let format = leaf(node, "datafmt")
            .map(|value| {
                if note {
                    value.strip_prefix('.').unwrap_or(value)
                } else {
                    value
                }
            })
            .filter(|value| {
                !value.is_empty()
                    && value.len() <= 16
                    && value.bytes().all(|b| b.is_ascii_alphanumeric())
            })
            .map(|value| value.to_ascii_lowercase());
        // Advertised size only; it does not prove the original is available.
        let byte_count = note
            .then(|| leaf(node, "fullsize").or_else(|| leaf(node, "datasize")))
            .flatten()
            .and_then(|value| value.parse::<u64>().ok())
            .filter(|count| (1..=u64::from(u32::MAX)).contains(count));
        rich.parts.push(Part {
            kind: data_kind,
            title: display(node, "datatitle", 256),
            body: display(node, "datadesc", 2048),
            format,
            original: original_fields(node, "cdndataurl", "cdndatakey")
                || (note && original_fields(node, "cdn_dataurl", "cdn_datakey")),
            byte_count,
        });
    }
    match kind(root, "type") {
        5 => rich.link = link(root),
        6 => rich.location = one(root, "locitem").and_then(location),
        20 => {
            if let Some(feed) = one(root, "finderFeed") {
                rich.publisher = Some(display(feed, "nickname", 256)).filter(|s| !s.is_empty());
                rich.caption = Some(display(feed, "desc", 2048)).filter(|s| !s.is_empty());
            }
        }
        _ => {}
    }
    rich
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn favorites_chat_record_original_is_bound_to_exact_visible_row_and_safe_metadata() {
        let make = |kind, id: &str, hint: &str, extra: &str| {
            format!(
            "<dataitem datatype=\"{kind}\" dataid=\"private-{id}\"><datafmt>{hint}</datafmt><cdn_dataurl>private-store-{id}</cdn_dataurl><cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey><fullsize>120</fullsize><fullmd5>1234567890abcdef1234567890abcdef</fullmd5>{extra}</dataitem>"
        )
        };
        let rows = [
            "<dataitem datatype='1'><datadesc>First</datadesc></dataitem>".to_owned(),
            make(2, "picture", ".PNG", ""),
            make(4, "video", "mp4", "<filetype>10002</filetype>"),
            make(3, "voice", ".silk", ""),
            make(20, "chat", "SILK", ""),
            make(8, "file", "pdf", "<datatitle>会议文件.Pdf</datatitle>"),
            make(15, "sight", "mp4", "<filetype>6</filetype>"),
            make(
                17,
                "nested",
                "pdf",
                "<recordxml><recordinfo><info>opaque</info></recordinfo></recordxml>",
            ),
        ];
        let xml = format!(
            "<favitem type='14'><datalist>{}</datalist></favitem>",
            rows.concat()
        );
        let projected = serde_json::to_value(chat_record(xml.as_bytes()).unwrap()).unwrap();
        for (index, kind, format) in [
            (1, "image", "png"),
            (2, "video", "mp4"),
            (3, "voice", "silk"),
            (4, "voice", "silk"),
            (5, "file", "file"),
            (6, "video", "mp4"),
        ] {
            let asset = note_read::chat_record_original(xml.as_bytes(), index).unwrap();
            assert_eq!(asset.public_kind(), kind);
            assert_eq!(asset.format.label(), format);
            assert_eq!(asset.len(), 120);
            let row = &projected["entries"][usize::from(index)]["original"];
            assert_eq!(row["kind"], kind);
            assert_eq!(row["format"], format);
            assert_eq!(row["byteCount"], 120);
            let profile = (index == 6).then_some("sight");
            assert_eq!(asset.public_profile(), profile);
            assert_eq!(
                row.get("profile").and_then(serde_json::Value::as_str),
                profile
            );
            assert_eq!(row["name"].as_str(), (index == 5).then_some("会议文件.Pdf"));
        }
        for index in [0, 7, 8, 128, 255] {
            assert!(note_read::chat_record_original(xml.as_bytes(), index).is_none());
            if index < 8 {
                assert!(projected["entries"][usize::from(index)]
                    .get("original")
                    .is_none());
            }
        }
        let out = projected.to_string();
        for secret in [
            "private-",
            "00112233445566778899aabbccddeeff",
            "1234567890abcdef1234567890abcdef",
            "recordxml",
            "opaque",
        ] {
            assert!(!out.contains(secret), "{secret}");
        }
    }

    #[test]
    fn favorites_chat_record_original_sight_rejects_conflicting_route_and_non_originals() {
        let sight = concat!(
            "<dataitem datatype='15' dataid='original-row'><datafmt>.MP4</datafmt>",
            "<cdn_dataurl>record-original</cdn_dataurl><cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey>",
            "<fullsize>256</fullsize><fullmd5>1234567890abcdef1234567890abcdef</fullmd5>",
            "<cdn_thumburl>record-thumbnail</cdn_thumburl><filetype>6</filetype></dataitem>"
        );
        let wrap = |row: &str| format!("<favitem type='14'><datalist>{row}</datalist></favitem>");
        for valid in [
            sight.to_owned(),
            sight.replace("<filetype>6</filetype>", ""),
        ] {
            let raw = wrap(&valid);
            let asset = note_read::chat_record_original(raw.as_bytes(), 0).unwrap();
            assert_eq!(asset.format, note_read::Format::SightMp4);
            assert_eq!(asset.public_profile(), Some("sight"));
            assert_eq!(asset.len(), 256);
        }
        for bad in [
            sight.replace("filetype>6", "filetype>10002"),
            sight.replace("filetype>6", "filetype>06"),
            sight.replace("filetype>6</filetype", "FileType>6</FileType"),
            sight.replace("<filetype>6</filetype>", "<filetype xmlns='u'>6</filetype>"),
            sight.replace("</filetype>", "</filetype><filetype>6</filetype>"),
            sight.replace(
                "<filetype>6</filetype>",
                "<nested><filetype>6</filetype></nested>",
            ),
            sight.replace("dataid=", "filetype='10002' dataid="),
            sight.replace("datatype='15'", "datatype='4'"),
            sight.replace("<datafmt>.MP4</datafmt>", "<datafmt>mov</datafmt>"),
            sight.replace("<cdn_dataurl>record-original</cdn_dataurl>", ""),
            sight.replace("<fullmd5>1234567890abcdef1234567890abcdef</fullmd5>", ""),
        ] {
            let raw = wrap(&bad);
            assert!(chat_record(raw.as_bytes()).is_some(), "{bad}");
            assert!(
                note_read::chat_record_original(raw.as_bytes(), 0).is_none(),
                "{bad}"
            );
        }
    }

    #[test]
    fn favorites_chat_record_original_rejects_aliases_and_rows_outside_the_projected_prefix() {
        let image = concat!(
            "<dataitem datatype='2' dataid='resource-id'><datafmt>jpg</datafmt>",
            "<cdn_dataurl>resource-locator</cdn_dataurl><cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey>",
            "<fullsize>120</fullsize><fullmd5>1234567890abcdef1234567890abcdef</fullmd5></dataitem>"
        );
        let text = "<dataitem datatype='1'><datadesc>plain</datadesc></dataitem>";
        let wrap = |rows: &str| format!("<favitem type='14'><datalist>{rows}</datalist></favitem>");
        assert!(note_read::chat_record_original(wrap(image).as_bytes(), 0).is_some());
        for bad in [
            image.replace("dataid='resource-id'", "dataid='resource-id' htmlid='WeNoteHtmlFile'"),
            image.replace("dataid='resource-id'", "data_id='resource-id'"),
            image.replace("dataid='resource-id'", "xmlns:x='u' x:dataid='resource-id'"),
            image.replace("<cdn_dataurl>", "<cdn_dataurl xmlns='u'>"),
            image.replace("cdn_dataurl", "cdndataurl").replace("cdn_datakey", "cdndatakey").replace("fullsize", "datasize"),
            image.replace("</dataitem>", "<datasize>120</datasize></dataitem>"),
            image.replace("</dataitem>", "<cdn_encryver>1</cdn_encryver></dataitem>"),
            image.replace("</dataitem>", "<filetype>10002</filetype></dataitem>"),
            image.replace("</dataitem>", "<recordxml><recordinfo/></recordxml></dataitem>"),
            image.replace("1234567890abcdef1234567890abcdef", "00000000000000000000000000000000"),
            image.replace("<fullsize>120", "<fullsize>0120"),
            format!("{image}<dataitem datatype='1' dataid='resource-id'><datadesc>duplicate</datadesc></dataitem>"),
            format!("{image}{}<dataitem datatype='1' dataid='resource-id'/>", text.repeat(128)),
        ] {
            let raw = wrap(&bad);
            assert!(chat_record(raw.as_bytes()).is_some());
            assert!(note_read::chat_record_original(raw.as_bytes(), 0).is_none(), "{bad}");
        }
        let tail = wrap(&format!("{}{image}", text.repeat(128)));
        assert!(chat_record(tail.as_bytes()).unwrap().truncated);
        assert!(note_read::chat_record_original(tail.as_bytes(), 128).is_none());
        let wide = format!(
            "<dataitem datatype='1'><datadesc>{}</datadesc></dataitem>",
            "a".repeat(2048)
        );
        let tail = wrap(&format!("{}{image}", wide.repeat(33)));
        assert!(chat_record(tail.as_bytes()).unwrap().truncated);
        assert!(note_read::chat_record_original(tail.as_bytes(), 33).is_none());
        let wrong_root = wrap(image).replace("type='14'", "type='18'");
        assert!(note_read::chat_record_original(wrong_root.as_bytes(), 0).is_none());
    }

    #[test]
    fn favorites_chat_record_projects_exact_ordered_display_rows_without_backings() {
        let xml = concat!(
            "<favitem type='14'><title>开发 &amp; 群</title><source><fromusr>hidden-room-id</fromusr></source>",
            "<datalist count='6'>",
            "<dataitem datatype='1' dataid='hidden-text-id'><datasrcname>小&#x206e;林</datasrcname>",
            "<datasrctime>晚上 9:12</datasrctime><srcmsgcreatetime>1234567890</srcmsgcreatetime>",
            "<datadesc>你好 &amp; welcome\n第二行 👨&#x200d;💻</datadesc><dataitemsource><fromusr>hidden-from</fromusr></dataitemsource></dataitem>",
            "<dataitem datatype='2'><datasrcname>小王</datasrcname><datasrctime>上午 1:02</datasrctime>",
            "<datatitle>图片标题</datatitle><cdn_dataurl>hidden-cdn</cdn_dataurl>",
            "<cdn_datakey>hidden-key</cdn_datakey><datadesc>hidden-image-extra</datadesc></dataitem>",
            "<dataitem datatype='5'><datasrcname>朵朵</datasrcname><datatitle>页面</datatitle>",
            "<datadesc>可查看链接</datadesc><link>https://example.test/read?a=1&amp;b=2</link>",
            "<weburlitem><url>https://hidden-alternate.test</url></weburlitem></dataitem>",
            "<dataitem datatype='8'><datatitle>有标题的文件</datatitle><sourcedatapath>/hidden/path</sourcedatapath></dataitem>",
            "<dataitem datatype='17'><datatitle>子记录</datatitle>",
            "<recordxml><recordinfo><info>&lt;secret&gt;hidden-nested&lt;/secret&gt;</info></recordinfo></recordxml></dataitem>",
            "<dataitem datatype='99'><datatitle>hidden-unknown-title</datatitle><datadesc>hidden-unknown-text</datadesc></dataitem>",
            "</datalist></favitem>"
        );
        let projected = chat_record(xml.as_bytes()).unwrap();
        assert_eq!(projected.title, "开发 & 群");
        assert!(!projected.truncated);
        assert_eq!(
            projected
                .entries
                .iter()
                .map(|entry| entry.kind)
                .collect::<Vec<_>>(),
            [1, 2, 5, 8, 17, 99]
        );
        assert_eq!(projected.entries[0].sender, "小林");
        assert_eq!(projected.entries[0].time, "晚上 9:12");
        assert_eq!(
            projected.entries[0].text,
            "你好 & welcome\n第二行 👨\u{200d}💻"
        );
        assert_eq!(projected.entries[1].time, "上午 1:02");
        assert_eq!(projected.entries[1].title, "图片标题");
        assert_eq!(
            projected.entries[2].address.as_deref(),
            Some("https://example.test/read?a=1&b=2")
        );
        assert_eq!(projected.entries[3].title, "有标题的文件");
        assert_eq!(projected.entries[4].title, "子记录");
        assert!(projected.entries.iter().all(|entry| entry.depth == 0));
        let wire = serde_json::to_value(&projected).unwrap();
        assert_eq!(wire.as_object().unwrap().len(), 3);
        for row in wire["entries"].as_array().unwrap() {
            assert_eq!(row.as_object().unwrap().len(), 7);
        }
        assert!(!wire.to_string().contains("hidden-"));
        assert!(!wire.to_string().contains("1234567890"));
    }

    #[test]
    fn favorites_chat_record_rejects_ambiguous_scope_and_bounds_rows_bytes_and_addresses() {
        let one = "<dataitem datatype='1'><datadesc>text</datadesc></dataitem>";
        let xml = |rows: &str| format!("<favitem type='14'><datalist>{rows}</datalist></favitem>");
        assert!(chat_record(xml(one).as_bytes()).is_some());
        for wrong in [
            xml(one).replace("type='14'", "type='18'"),
            xml(one).replace("<favitem", "<favitem xmlns='urn:other'"),
            xml(one).replace("<favitem type='14'", "<favitem xmlns:x='urn:other' x:type='14'"),
            xml(one).replace("<datalist>", "<datalist count='2'>"),
            xml(one).replace("</datalist>", "</datalist><datalist/>"),
            xml(one).replace("<datalist>", "<datalist><extra/>"),
            xml(one).replace("<dataitem", "<dataitem xmlns='urn:other'"),
            xml(one).replace("datatype='1'", "datatype='+1'"),
            xml(one).replace("datatype='1'", "xmlns:x='urn:other' x:datatype='1' datatype='1'"),
            xml(one).replace("</datadesc>", "</datadesc><datadesc>alternate</datadesc>"),
            xml(one).replace("<datadesc>text", "<datadesc><span>text</span>"),
            xml(one).replace("</datadesc>", "</datadesc><datasrcname id='mixed'>label</datasrcname>"),
            "<favitem type='14'><recordxml>&lt;recordinfo&gt;alternate&lt;/recordinfo&gt;</recordxml></favitem>".into(),
        ] {
            assert!(chat_record(wrong.as_bytes()).is_none(), "{wrong}");
        }
        for address in [
            "<link>javascript:alert(1)</link>",
            "<link>https://user@example.test/</link>",
            "<link>https://%65xample.test/</link>",
            "<link>https://example.test:0/</link>",
            "<link>https://example.test/&#x200b;</link>",
            "<link xmlns='urn:other'>https://example.test/</link>",
            "<link>https://example.test/</link><link>https://other.test/</link>",
            "<weburlitem><clean_url>https://example.test/</clean_url></weburlitem>",
        ] {
            let row =
                format!("<dataitem datatype='5'><datatitle>Link</datatitle>{address}</dataitem>");
            let value = chat_record(xml(&row).as_bytes()).unwrap();
            assert!(value.entries[0].address.is_none(), "{address}");
        }
        let many = chat_record(xml(&one.repeat(129)).as_bytes()).unwrap();
        assert!(many.truncated);
        assert_eq!(many.entries.len(), 128);
        assert!(many.entries.iter().all(|entry| entry.text == "text"));
        let wide = format!(
            "<dataitem datatype='1'><datadesc>{}</datadesc></dataitem>",
            "界".repeat(700)
        );
        let clipped = chat_record(xml(&wide.repeat(40)).as_bytes()).unwrap();
        assert!(clipped.truncated);
        assert_eq!(clipped.entries.len(), 32);
        assert!(clipped.entries.iter().all(|entry| entry.text.len() == 2046));
        assert!(
            clipped
                .entries
                .iter()
                .map(ChatRecordEntry::displayed_bytes)
                .sum::<usize>()
                <= 64 * 1024
        );
    }

    #[test]
    fn favorites_note_location_projects_only_bounded_native_display_fields() {
        let project = |xml: &str| {
            let doc = document(xml.as_bytes())?;
            let part = parts(doc.root_element()).next()?;
            note_location(part)
        };
        let fixture = concat!(
            "<favitem type='18'><datalist><dataitem datatype='6' htmlid='WeNote_2' dataid='opaque-datum'>",
            "<locitem><lng>103.8</lng><lat>1.3</lat><scale>15</scale>",
            "<label>River &amp; Road&#x9;West&#x202E;</label>",
            "<poiname>公园&#x2028;入口&#x206e;</poiname><poiid>private-poi</poiid></locitem>",
            "</dataitem></datalist></favitem>",
        );
        let found = project(fixture).unwrap();
        assert_eq!(found.latitude, 1.3);
        assert_eq!(found.longitude, 103.8);
        assert_eq!(found.name, "公园 入口");
        assert_eq!(found.address, "River & Road West");
        let json = serde_json::to_value(found).unwrap();
        assert_eq!(json.as_object().unwrap().len(), 4);
        for private in ["private-poi", "opaque-datum", "WeNote_2", "scale"] {
            assert!(!json.to_string().contains(private));
        }
        for refused in [
            fixture.replace("datatype='6'", "datatype='3'"),
            fixture.replace("<scale>15</scale>", ""),
            fixture.replace(">15</scale>", ">NaN</scale>"),
            fixture.replace(">1.3</lat>", ">91</lat>"),
            fixture.replace(">103.8</lng>", ">181</lng>"),
            fixture.replace(">103.8</lng>", ">inf</lng>"),
            fixture.replace("<scale>15</scale>", "<scale>15</scale><lat>1.3</lat>"),
            fixture.replace("<scale>15</scale>", "<scale>15</scale><url>private</url>"),
            fixture.replace("River &amp; Road", "<a>nested</a>"),
            fixture.replace("<locitem>", "<locitem xmlns='x-example'>"),
        ] {
            assert!(project(&refused).is_none(), "{refused}");
        }
        let unnamed = r#"<favitem type="18"><datalist><dataitem datatype="6"><locitem><lng>-180</lng><lat>90</lat><scale>0</scale></locitem></dataitem></datalist></favitem>"#;
        let unnamed = project(unnamed).unwrap();
        assert!(unnamed.name.is_empty() && unnamed.address.is_empty());
    }

    #[test]
    fn favorites_note_projects_assets_and_hides_the_native_document_and_credentials() {
        let raw = br#"<favitem type="18"><datalist count="4">
           <dataitem datatype="1" htmlid="private-text"><datadesc>one &amp; two</datadesc></dataitem>
           <dataitem datatype="2" htmlid="private-image"><datafmt>JPG</datafmt><fullsize>149</fullsize>
             <cdn_dataurl>private-image-locator</cdn_dataurl><cdn_datakey>private-image-key</cdn_datakey>
           </dataitem>
           <dataitem datatype="8" htmlid="WeNoteHtmlFile"><datafmt>htm</datafmt>
             <datadesc>private-body</datadesc><cdndataurl>private-locator</cdndataurl><cdndatakey>private-key</cdndatakey>
           </dataitem>
           <dataitem datatype="4"><datafmt>.mp4</datafmt><datasize>900</datasize></dataitem>
           </datalist></favitem>"#;
        let value = rich(raw);
        assert_eq!(
            value.parts.iter().map(|part| part.kind).collect::<Vec<_>>(),
            [1, 2, 4]
        );
        assert_eq!(value.parts[0].body, "one & two");
        assert!(value.parts[1].original);
        assert_eq!(value.parts[1].byte_count, Some(149));
        assert_eq!(value.parts[2].format.as_deref(), Some("mp4"));
        assert!(value.note_document);
        let projection = serde_json::to_string(&value).unwrap();
        assert!(!projection.contains("private-") && !projection.contains(NOTE_HTML_ID));
        assert_eq!(
            preview(document(raw).unwrap().root_element(), 20),
            "one & two"
        );

        // Other HTML file attachments remain visible as metadata, never
        // misidentified or executed as the note body.
        let ordinary_html = rich(br#"<favitem type="18"><datalist>
            <dataitem datatype="8"><datatitle>WeNoteHtmlFile</datatitle><datafmt>html</datafmt></dataitem>
            <dataitem datatype="1" htmlid="WeNoteHtmlFile"><datadesc>still text</datadesc></dataitem>
            </datalist></favitem>"#);
        assert!(!ordinary_html.note_document);
        assert_eq!(ordinary_html.parts.len(), 2);
    }

    #[test]
    fn favorites_rich_projects_public_link_location_and_channel_fields_only() {
        let link = |url: &str| {
            rich(
                format!("<favitem type='5'><source><link>{url}</link></source></favitem>")
                    .as_bytes(),
            )
            .link
        };
        assert_eq!(
            link("https://example.test/?a=1&amp;b=2").as_deref(),
            Some("https://example.test/?a=1&b=2")
        );
        assert!(link("javascript:alert(1)").is_none());
        assert!(link("https://user:secret@example.test/").is_none());
        assert!(link("https://example.test/<hidden/>").is_none());
        let location = rich(br#"<favitem type="6"><locitem><lng>103.8</lng><lat>1.3</lat><label>Street</label><poiname>Park</poiname></locitem></favitem>"#).location.unwrap();
        assert_eq!(
            (
                location.latitude,
                location.longitude,
                location.name.as_str()
            ),
            (1.3, 103.8, "Park")
        );
        assert!(rich(
            b"<favitem type='6'><locitem><lng>103.8</lng><lat>NaN</lat></locitem></favitem>"
        )
        .location
        .is_none());
        let channel = rich(b"<favitem type='20'><finderFeed><nickname>Author</nickname><desc>Caption</desc><url>https://example.test/private</url><objectNonceId>Secret</objectNonceId></finderFeed></favitem>");
        assert_eq!(channel.publisher.as_deref(), Some("Author"));
        assert_eq!(channel.caption.as_deref(), Some("Caption"));
        let output = serde_json::to_string(&channel).unwrap();
        assert!(!output.contains("Secret") && !output.contains("example.test"));
    }

    #[test]
    fn favorites_owned_link_edit_changes_only_the_two_display_and_address_fields_and_version() {
        let before = r#"<favitem type="5" version="9"><title>Old &amp; Title</title><source sourcetype="6"><fromusr>owner</fromusr><sourceid>1</sourceid><link>https://example.test/old</link></source><weburlitem><pagetitle>Old &amp; Title</pagetitle><clean_url>https://example.test/old</clean_url></weburlitem><taglist><tag>keep</tag></taglist></favitem>"#;
        let after = link_edit(before.as_bytes(), "owner")
            .unwrap()
            .revise("New & Title", "https://example.test/new?a=1&b=2")
            .unwrap();
        assert_eq!(
            after,
            before
                .replace("version=\"9\"", "version=\"10\"")
                .replace("Old &amp; Title", "New &amp; Title")
                .replace("old", "new?a=1&amp;b=2")
        );
        assert!(link_edit(before.as_bytes(), "other").is_none());
        assert!(link_edit(
            before
                .replace(
                    "</weburlitem>",
                    "<pagethumb_url>remote</pagethumb_url></weburlitem>"
                )
                .as_bytes(),
            "owner"
        )
        .is_none());
        assert!(link_edit(
            before
                .replace(
                    "<clean_url>https://example.test/old",
                    "<clean_url>https://example.test/unrelated"
                )
                .as_bytes(),
            "owner"
        )
        .is_none());
        let invalid = link_edit(before.as_bytes(), "owner").unwrap();
        assert!(invalid
            .revise("OK", "https:///had-no-authority.test/")
            .is_none());
    }

    #[test]
    fn favorites_rich_rejects_ambiguous_and_unbounded_projection() {
        let duplicate = b"<favitem type='5'><source><link>https://a.test</link><link>https://b.test</link></source></favitem>";
        assert!(rich(duplicate).link.is_none());
        let dtd = b"<!DOCTYPE favitem [<!ENTITY x 'private'>]><favitem>&x;</favitem>";
        assert!(document(dtd).is_none());
        let xml = format!(
            "<favitem><datalist>{}</datalist></favitem>",
            "<dataitem/>".repeat(MAX_PARTS + 1)
        );
        let bounded = rich(xml.as_bytes());
        assert_eq!(bounded.parts.len(), MAX_PARTS);
        assert!(bounded.truncated);
    }
}
