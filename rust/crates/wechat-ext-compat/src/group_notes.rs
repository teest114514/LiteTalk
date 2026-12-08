//! Group Notes (接龙, `49/53`) parsing & official XML construction aligned
//! with upstream `agent-wechat` 4.0.0-beta.2 (`#996`, `#997`).

use serde::{Deserialize, Serialize};

pub const GROUP_NOTE_MAX_ENTRIES: usize = 200;
pub const GROUP_NOTE_MSG_SOURCE: &str = "<msgsource><alnode><fr>1</fr></alnode></msgsource>";
const MAX_SOLITAIRE_BYTES: usize = 256 * 1024;
const MAX_TEXT_BYTES: usize = 16 * 1024;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GroupNoteEntry {
    pub sender_id: Option<String>,
    pub created_at: Option<u64>,
    pub text: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GroupNoteSummary {
    pub note_id: String,
    pub title: Option<String>,
    pub format: Option<String>,
    pub extra: Option<String>,
    pub author_id: Option<String>,
    pub entries: Vec<GroupNoteEntry>,
    pub complete: bool,
}

/// One raw stored entry preserving `<u>`, `<t>`, `<c>` for joining.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StoredNoteEntry {
    pub user: String,
    pub time: String,
    pub text: String,
}

/// Full parsed note including raw entries for building a join message.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StoredNote {
    pub note_id: String,
    pub author: Option<String>,
    pub title: Option<String>,
    pub format: Option<String>,
    pub extra: Option<String>,
    pub entries: Vec<StoredNoteEntry>,
    pub complete: bool,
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

fn leaf(node: roxmltree::Node<'_, '_>) -> Option<String> {
    if node.children().any(|n| n.is_element()) {
        return None;
    }
    Some(
        node.children()
            .filter(|n| n.is_text())
            .filter_map(|n| n.text())
            .collect(),
    )
}

fn account_id(value: &str) -> Option<String> {
    let value = value.trim();
    (!value.is_empty()
        && value.len() <= 256
        && !value
            .chars()
            .any(|c| c.is_control() || c.is_whitespace() || matches!(c, '<' | '>')))
    .then(|| value.to_owned())
}

fn display(text: &str) -> Option<String> {
    (text.len() <= MAX_TEXT_BYTES
        && !text
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t')))
    .then(|| text.to_owned())
}

fn span(units: &[u16], range: &str) -> Option<Option<String>> {
    let (offset, length) = range.trim().split_once('-')?;
    let (offset, length) = (offset.parse::<usize>().ok()?, length.parse::<usize>().ok()?);
    if length == 0 {
        return (offset == 0).then_some(None);
    }
    let text = String::from_utf16(units.get(offset..offset.checked_add(length)?)?).ok()?;
    Some(Some(display(&text)?))
}

fn parse_entry(item: roxmltree::Node<'_, '_>, units: &[u16]) -> Option<StoredNoteEntry> {
    let text = match child(item, "c") {
        Some(node) => display(&leaf(node)?)?,
        None => span(units, &leaf(child(item, "r")?)?)??,
    };
    let field = |name: &str| child(item, name).and_then(leaf).unwrap_or_default();
    Some(StoredNoteEntry {
        user: field("u"),
        time: field("t"),
        text,
    })
}

/// Parse `<extinfo><solitaire_info>` from an `<appmsg>` node whose `<title>` is `title`.
pub fn read_group_note(app: roxmltree::Node<'_, '_>, title: Option<&str>) -> Option<StoredNote> {
    let xml = leaf(child(child(app, "extinfo")?, "solitaire_info")?)?;
    let xml = xml.trim();
    if xml.len() > MAX_SOLITAIRE_BYTES {
        return None;
    }
    let upper = xml.to_ascii_uppercase();
    if upper.contains("<!DOCTYPE") || upper.contains("<!ENTITY") {
        return None;
    }
    let doc = roxmltree::Document::parse_with_options(
        xml,
        roxmltree::ParsingOptions {
            allow_dtd: false,
            nodes_limit: 65536,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    if root.tag_name().name() != "solitaire" || root.tag_name().namespace().is_some() {
        return None;
    }
    let units: Vec<u16> = title.unwrap_or_default().encode_utf16().collect();
    let mut complete = true;
    let mut part = |name: &str| match child(root, name) {
        None => None,
        Some(node) => {
            let text = leaf(node).and_then(|range| span(&units, &range));
            complete &= text.is_some();
            text.flatten()
        }
    };
    let (parsed_title, format, extra) = (part("tt"), part("ex"), part("tl"));
    let note_id = account_id(&leaf(child(root, "sid")?)?)?;
    let items: Vec<_> = child(root, "content")
        .into_iter()
        .flat_map(|content| content.children())
        .filter(|node| node.is_element() && node.tag_name().name() == "i")
        .collect();
    let entries: Vec<_> = items
        .iter()
        .filter_map(|item| parse_entry(*item, &units))
        .take(GROUP_NOTE_MAX_ENTRIES)
        .collect();
    let author = child(root, "au").and_then(leaf);
    complete &=
        author.is_some() && child(root, "content").is_some() && entries.len() == items.len();
    Some(StoredNote {
        note_id,
        author,
        title: parsed_title,
        format,
        extra,
        entries,
        complete,
    })
}

pub fn summarize_group_note(
    app: roxmltree::Node<'_, '_>,
    title: Option<&str>,
) -> Option<GroupNoteSummary> {
    let note = read_group_note(app, title)?;
    let entries = note
        .entries
        .into_iter()
        .map(|e| GroupNoteEntry {
            sender_id: account_id(&e.user),
            created_at: e
                .time
                .trim()
                .parse::<u64>()
                .ok()
                .filter(|seconds| *seconds > 0),
            text: e.text,
        })
        .collect();
    Some(GroupNoteSummary {
        note_id: note.note_id,
        title: note.title,
        format: note.format,
        extra: note.extra,
        author_id: note.author.as_deref().and_then(account_id),
        entries,
        complete: note.complete,
    })
}

/// Render the `<title>` text official clients write for a Group Note.
pub fn render_group_note_title<'a>(
    title: &str,
    format: Option<&str>,
    entries: impl IntoIterator<Item = &'a str>,
    extra: Option<&str>,
) -> String {
    let mut text = title.to_owned();
    if let Some(format) = format.filter(|value| !value.is_empty()) {
        text.push('\n');
        text.push_str(format);
    }
    text.push_str("\n\n");
    for (index, entry) in entries.into_iter().enumerate() {
        if index > 0 {
            text.push('\n');
        }
        text.push_str(&format!("{}. {entry}", index + 1));
    }
    if let Some(extra) = extra.filter(|value| !value.is_empty()) {
        text.push_str("\n\n");
        text.push_str(extra);
    }
    text
}

pub struct GroupNoteDraft<'a> {
    pub title: &'a str,
    pub format: Option<&'a str>,
    pub extra: Option<&'a str>,
    pub author: &'a str,
    pub note_id: &'a str,
    pub starts: bool,
    pub entries: &'a [StoredNoteEntry],
}

fn utf16_len(text: &str) -> usize {
    text.encode_utf16().count()
}

fn escape_xml(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

/// Build `(appmsg_xml, rendered_title)` for CGI 222 `send_app_msg_with_source`.
pub fn build_group_note_xml(sender: &str, draft: &GroupNoteDraft<'_>) -> (String, String) {
    let format = draft.format.filter(|value| !value.is_empty());
    let extra = draft.extra.filter(|value| !value.is_empty());
    let title_text = render_group_note_title(
        draft.title,
        format,
        draft.entries.iter().map(|entry| entry.text.as_str()),
        extra,
    );
    let range = |offset: usize, text: &str| format!("{offset}-{}", utf16_len(text));
    let mut offset = utf16_len(draft.title);
    let ex = match format {
        Some(format) => {
            let ex = range(offset + 1, format);
            offset += 1 + utf16_len(format);
            ex
        }
        None => "0-0".to_owned(),
    };
    offset += 2;
    let mut items = String::new();
    for (index, entry) in draft.entries.iter().enumerate() {
        if index > 0 {
            offset += 1;
        }
        offset += utf16_len(&format!("{}. ", index + 1));
        items.push_str(&format!(
            "<i><u>{}</u><h>0</h><s>.</s><t>{}</t><r>{}</r><c>{}</c></i>",
            escape_xml(&entry.user),
            escape_xml(&entry.time),
            range(offset, &entry.text),
            escape_xml(&entry.text)
        ));
        offset += utf16_len(&entry.text);
    }
    let tl = extra.map_or_else(|| "0-0".to_owned(), |extra| range(offset + 2, extra));
    let solitaire = format!(
        "<solitaire><tt>0-{}</tt><ex>{ex}</ex><tl>{tl}</tl><s>.</s><au>{}</au><hrt>1</hrt><loss>{}</loss><sid>{}</sid><content><s>{}</s>{items}</content></solitaire>",
        utf16_len(draft.title),
        escape_xml(draft.author),
        u8::from(draft.starts),
        escape_xml(draft.note_id),
        draft.entries.len(),
    );
    let xml = format!(
        concat!(
            "<appmsg appid=\"\" sdkver=\"0\"><title>{}</title><des></des><action></action>",
            "<type>53</type><showtype>0</showtype><soundtype>0</soundtype><mediatagname></mediatagname>",
            "<messageext></messageext><messageaction></messageaction><content></content>",
            "<contentattr>0</contentattr><url></url><lowurl></lowurl><dataurl></dataurl>",
            "<lowdataurl></lowdataurl><songalbumurl></songalbumurl><songlyric></songlyric>",
            "<template_id></template_id><appattach><totallen>0</totallen><attachid></attachid>",
            "<emoticonmd5></emoticonmd5><fileext></fileext><aeskey></aeskey></appattach>",
            "<extinfo><solitaire_info><![CDATA[{}]]></solitaire_info></extinfo>",
            "<sourceusername></sourceusername><sourcedisplayname></sourcedisplayname>",
            "<thumburl></thumburl><md5></md5><statextstr></statextstr></appmsg>",
            "<fromusername>{}</fromusername>"
        ),
        escape_xml(&title_text),
        solitaire,
        escape_xml(sender)
    );
    (xml, title_text)
}
