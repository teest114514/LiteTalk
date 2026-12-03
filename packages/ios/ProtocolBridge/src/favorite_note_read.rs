//! Project the verified legacy note document as inert text and typed markers.
//! No HTML, executable attributes, resource keys or locators cross the FFI.
use super::{clean, clean_untrimmed, content, note_upload};
use anyhow::{ensure, Result};
use roxmltree::{Document, Node, ParsingOptions};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    ops::Range,
};
use tokio::io::{AsyncRead, AsyncWrite};
use wechat_protocol::{
    crypto,
    favorites::{
        favorite_web_address, valid_favorite_pdf_name, FavoriteReadRoute, FavoriteStreamIntegrity,
        MixedNoteMediaKind, MixedNoteMediaRef,
    },
    media::{unpack_cdn, AsyncDownloadSink, CdnFields},
};
use zeroize::Zeroizing;

pub(super) const MAX_DOCUMENT: usize = 512 * 1024;
const MAX_TEXT: usize = 64 * 1024;
const MAX_BLOCKS: usize = 64;
const MAX_PARAGRAPH_OPERATIONS: usize = 16;
const MAX_LINKS: usize = 64;
const MAX_LINK_ADDRESS: usize = 2048;
const MAX_LINK_BYTES: usize = 16 * 1024;
const MAX_LINK_LABEL: usize = 256;
const MAX_LINK_RUNS: usize = MAX_LINKS * 2 + 1;
const MAX_TEXT_SUMMARY: usize = 1024;
const BODY_ROLE: &str = "WeNoteHtmlFile";
// Classic app-protocol 2 file types 10001 and 10002 choose HTTP Pipeline.
// HTTP carries its own length and sequence; no binary CDN frame or RSA fields.
const MAX_METADATA: usize = 32 * 1024;
pub(super) const MAX_VIDEO: usize = 24 * 1024 * 1024;
pub(super) const MAX_FILE: usize = 24 * 1024 * 1024;
pub(super) const MAX_VOICE: usize = 2 * 1024 * 1024;
const HTTP_RANGE: usize = 512 * 1024;
const MAX_IMAGE: usize = 16 * 1024 * 1024;

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Kind {
    Image,
    Video,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum InlineKind {
    Voice,
    ChatVoice,
    File,
}

impl InlineKind {
    fn datatype(self) -> &'static str {
        match self {
            Self::Voice => "3",
            Self::ChatVoice => "20",
            Self::File => "8",
        }
    }
}

#[derive(Eq, PartialEq)]
struct InlineAsset {
    kind: InlineKind,
    title: String,
    format: Option<String>,
    byte_count: Option<u32>,
    resource: Option<Resource>,
    editable_pdf: bool,
}

impl InlineAsset {
    fn block(&self) -> Block {
        Block::Attachment {
            attachment_type: self.kind,
            title: self.title.clone(),
            format: self.format.clone(),
            byte_count: self.byte_count,
            openable: self.resource.is_some(),
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub(super) struct LinkRun {
    text: String,
    address: Option<String>,
}

#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd, Serialize)]
pub(super) struct NoteLinkSlot {
    pub(super) block: u8,
    pub(super) run: u8,
}

#[derive(PartialEq, Eq)]
struct LinkSpans {
    element: Range<usize>,
    address: Range<usize>,
    label: Range<usize>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub(super) enum Block {
    Text {
        text: String,
    },
    LinkedText {
        runs: Vec<LinkRun>,
    },
    Todo {
        text: String,
        checked: bool,
    },
    Divider,
    Image {
        position: u8,
    },
    Video {
        position: u8,
    },
    Location {
        location: content::Location,
    },
    Attachment {
        #[serde(rename = "attachmentType")]
        attachment_type: InlineKind,
        title: String,
        format: Option<String>,
        #[serde(rename = "byteCount")]
        byte_count: Option<u32>,
        openable: bool,
    },
}

#[derive(PartialEq, Eq)]
pub(super) struct Source {
    resource: Resource,
    assets: BTreeMap<String, (Kind, u8)>,
    inline: BTreeMap<String, InlineAsset>,
    locations: BTreeMap<String, content::Location>,
    has_readonly_rows: bool,
    structured_text_summary: Option<Zeroizing<String>>,
}

#[derive(PartialEq, Eq)]
pub(super) struct BodyView {
    pub(super) blocks: Vec<Block>,
    editable: BTreeMap<u8, Range<usize>>,
    voice_text_only: bool,
    editable_links: BTreeMap<NoteLinkSlot, LinkSpans>,
    append_links_at: Option<usize>,
    structured_link_append_at: Option<usize>,
    link_body: Option<[u8; 32]>,
    todo_offsets: BTreeMap<u8, usize>,
    todo_text_ranges: BTreeMap<u8, Range<usize>>,
    todo_body: Option<[u8; 32]>,
    layout: Option<Vec<Range<usize>>>,
    removable_paragraphs: Vec<u8>,
    block_structure: Option<BlockStructure>,
    block_body: Option<[u8; 32]>,
    inline_blocks: BTreeMap<u8, String>,
    location_blocks: BTreeMap<u8, String>,
    occupied_ids: BTreeSet<String>,
}

#[derive(PartialEq, Eq)]
struct BlockStructure {
    spans: Vec<Range<usize>>,
    append_at: usize,
    removable: Vec<u8>,
}

impl BodyView {
    pub(super) fn editable_text_blocks(&self) -> Vec<u8> {
        self.editable.keys().copied().collect()
    }

    pub(super) fn editable_link_slots(&self) -> Vec<NoteLinkSlot> {
        self.editable_links.keys().copied().collect()
    }

    pub(super) fn can_append_links(&self) -> bool {
        self.append_links_at.is_some() || self.structured_link_append_at.is_some()
    }

    pub(super) fn can_remove_links(&self) -> bool {
        !self.editable_links.is_empty()
    }

    pub(super) fn can_insert_paragraphs(&self) -> bool {
        self.layout.is_some() && self.append_links_at.is_some()
    }

    pub(super) fn removable_paragraphs(&self) -> Vec<u8> {
        if self.can_insert_paragraphs() {
            self.removable_paragraphs.clone()
        } else {
            Vec::new()
        }
    }

    pub(super) fn can_edit_blocks(&self) -> bool {
        self.block_structure.is_some()
    }

    pub(super) fn removable_note_blocks(&self) -> Vec<u8> {
        self.block_structure
            .as_ref()
            .map(|layout| layout.removable.clone())
            .unwrap_or_default()
    }

    pub(super) fn editable_todo_indices(&self) -> Vec<u8> {
        self.todo_offsets.keys().copied().collect()
    }

    pub(super) fn editable_todo_text_indices(&self) -> Vec<u8> {
        self.todo_text_ranges.keys().copied().collect()
    }

    pub(super) fn editable_layout(&self) -> bool {
        self.layout.is_some()
    }

    pub(super) fn has_openable_originals(&self) -> bool {
        !self.inline_blocks.is_empty()
    }
}

pub(super) struct InlineOriginal<'a> {
    kind: InlineKind,
    resource: &'a Resource,
}

impl InlineOriginal<'_> {
    pub(super) fn kind(&self) -> InlineKind {
        self.kind
    }
    pub(super) fn len(&self) -> usize {
        self.resource.len
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct TextReplacement {
    pub(super) block: u8,
    pub(super) text: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ParagraphInsertion {
    pub(super) before: u8,
    pub(super) text: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct NoteBlockInsertion {
    before: u8,
    kind: NoteBlockKind,
    #[serde(default, deserialize_with = "present_block_value")]
    text: Option<String>,
    #[serde(default, deserialize_with = "present_block_value")]
    checked: Option<bool>,
}

fn present_block_value<'de, D, T>(deserializer: D) -> std::result::Result<Option<T>, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Deserialize<'de>,
{
    T::deserialize(deserializer).map(Some)
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum NoteBlockKind {
    Text,
    Todo,
    Divider,
}

impl NoteBlockInsertion {
    fn proposed_block(&self) -> Option<(Block, Zeroizing<String>)> {
        match (&self.kind, self.text.as_deref(), self.checked) {
            (NoteBlockKind::Text, Some(text), None) => {
                let text = normalized_paragraph_text(text)?;
                let html = Zeroizing::new(format!("<p>{}</p>", escaped_html(&text).as_str()));
                Some((
                    Block::Text {
                        text: text.trim().to_owned(),
                    },
                    html,
                ))
            }
            (NoteBlockKind::Todo, Some(text), Some(checked)) if valid_new_todo_text(text) => {
                let html = Zeroizing::new(format!(
                    "<wn-todo checked=\"{}\">{}</wn-todo>",
                    u8::from(checked),
                    escaped_html(text).as_str(),
                ));
                Some((
                    Block::Todo {
                        text: text.to_owned(),
                        checked,
                    },
                    html,
                ))
            }
            (NoteBlockKind::Divider, None, None) => {
                Some((Block::Divider, Zeroizing::new("<hr/>".into())))
            }
            _ => None,
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct LinkReplacement {
    pub(super) block: u8,
    pub(super) run: u8,
    pub(super) text: String,
    pub(super) address: String,
}

impl LinkReplacement {
    fn slot(&self) -> NoteLinkSlot {
        NoteLinkSlot {
            block: self.block,
            run: self.run,
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct LinkAddition {
    pub(super) text: String,
    pub(super) address: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct LinkRemoval {
    pub(super) block: u8,
    pub(super) run: u8,
    pub(super) keep_text: bool,
}

impl LinkRemoval {
    fn slot(&self) -> NoteLinkSlot {
        NoteLinkSlot {
            block: self.block,
            run: self.run,
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct TodoStateChange {
    pub(super) block: u8,
    pub(super) checked: bool,
    #[serde(default, deserialize_with = "present_block_value")]
    pub(super) text: Option<String>,
}

pub(super) fn valid_todo_changes(changes: &[TodoStateChange]) -> bool {
    (1..=MAX_BLOCKS).contains(&changes.len())
        && changes.windows(2).all(|pair| pair[0].block < pair[1].block)
        && changes
            .last()
            .is_some_and(|last| usize::from(last.block) < MAX_BLOCKS)
        && changes
            .iter()
            .filter_map(|change| change.text.as_deref())
            .try_fold(0usize, |total, text| {
                let total = total.checked_add(text.len())?;
                (total <= MAX_REPLACEMENTS_BYTES && valid_new_todo_text(text)).then_some(total)
            })
            .is_some()
}

pub(super) struct RevisedBody {
    pub(super) bytes: Zeroizing<Vec<u8>>,
    pub(super) summary: Zeroizing<String>,
}

pub(super) enum LayoutSlot {
    Keep(u8),
    New(MixedNoteMediaKind),
    NewPdf { title: String, byte_count: u32 },
    NewLocation(content::Location),
}

pub(super) enum LayoutAsset {
    Existing(String),
    New(MixedNoteMediaRef),
    NewLocation { block_index: usize, html_id: String },
}

pub(super) struct RevisedLayout {
    pub(super) body: RevisedBody,
    pub(super) media: Vec<LayoutAsset>,
}

pub(super) fn edit_revision(
    owner: &str,
    id: u32,
    sequence: u32,
    declaration: &[u8],
    html: &[u8],
) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"wechat-favorite-note-edit-v1\0");
    hasher.update(id.to_be_bytes());
    hasher.update(sequence.to_be_bytes());
    for field in [owner.as_bytes(), declaration, html] {
        hasher.update((field.len() as u64).to_be_bytes());
        hasher.update(field);
    }
    note_upload::lower_hex(&hasher.finalize())
}

const MAX_REPLACEMENTS_BYTES: usize = 8 * 1024;
const MAX_REVISED_HTML: usize = 128 * 1024 - 16;

pub(super) fn valid_block_structure(insertions: &[NoteBlockInsertion], removals: &[u8]) -> bool {
    insertions
        .len()
        .checked_add(removals.len())
        .is_some_and(|len| (1..=MAX_PARAGRAPH_OPERATIONS).contains(&len))
        && insertions
            .windows(2)
            .all(|pair| pair[0].before <= pair[1].before)
        && removals.windows(2).all(|pair| pair[0] < pair[1])
        && removals
            .last()
            .is_none_or(|last| usize::from(*last) < MAX_BLOCKS)
        && insertions
            .iter()
            .try_fold(0usize, |total, item| {
                let total = total.checked_add(item.text.as_deref().map_or(0, str::len))?;
                (total <= MAX_REPLACEMENTS_BYTES && usize::from(item.before) <= MAX_BLOCKS)
                    .then_some(())?;
                item.proposed_block()?;
                Some(total)
            })
            .is_some()
}

fn valid_new_todo_text(text: &str) -> bool {
    !text.trim().is_empty()
        && !text.contains(['\r', '\n', '\u{85}', '\u{2028}', '\u{2029}'])
        && !text
            .chars()
            .any(|ch| invalid_xml_scalar(ch) || matches!(ch, '\u{2066}'..='\u{206f}'))
        && clean(text.trim(), MAX_REPLACEMENTS_BYTES) == text.trim()
}

pub(super) fn valid_paragraph_structure(
    insertions: &[ParagraphInsertion],
    removals: &[u8],
) -> bool {
    insertions
        .len()
        .checked_add(removals.len())
        .is_some_and(|len| (1..=MAX_PARAGRAPH_OPERATIONS).contains(&len))
        && insertions
            .windows(2)
            .all(|pair| pair[0].before <= pair[1].before)
        && removals.windows(2).all(|pair| pair[0] < pair[1])
        && removals
            .last()
            .is_none_or(|last| usize::from(*last) < MAX_BLOCKS)
        && insertions
            .iter()
            .try_fold(0usize, |total, insertion| {
                let total = total.checked_add(insertion.text.len())?;
                (total <= MAX_REPLACEMENTS_BYTES
                    && usize::from(insertion.before) <= MAX_BLOCKS
                    && normalized_paragraph_text(&insertion.text).is_some())
                .then_some(total)
            })
            .is_some()
}

fn normalized_paragraph_text(raw: &str) -> Option<Zeroizing<String>> {
    let text = Zeroizing::new(raw.replace("\r\n", "\n").replace('\r', "\n"));
    let trimmed = text.trim();
    (!trimmed.is_empty()
        && !text.chars().any(invalid_xml_scalar)
        && clean(trimmed, MAX_REPLACEMENTS_BYTES) == trimmed)
        .then_some(text)
}

pub(super) fn valid_replacements(replacements: &[TextReplacement]) -> bool {
    (1..=MAX_BLOCKS).contains(&replacements.len())
        && replacements.windows(2).all(|p| p[0].block < p[1].block)
        && replacements
            .iter()
            .try_fold(0usize, |total, change| {
                (usize::from(change.block) < MAX_BLOCKS).then_some(())?;
                total
                    .checked_add(change.text.len())
                    .filter(|&n| n <= MAX_REPLACEMENTS_BYTES)
            })
            .is_some()
}

pub(super) fn valid_link_replacements(replacements: &[LinkReplacement]) -> bool {
    (1..=MAX_LINKS).contains(&replacements.len())
        && replacements
            .windows(2)
            .all(|pair| pair[0].slot() < pair[1].slot())
        && replacements
            .iter()
            .try_fold(0usize, |total, change| {
                (usize::from(change.block) < MAX_BLOCKS
                    && usize::from(change.run) < MAX_LINK_RUNS
                    && valid_editable_link_label(&change.text)
                    && valid_editable_link_address(&change.address))
                .then_some(())?;
                total
                    .checked_add(change.text.len())?
                    .checked_add(change.address.len())
                    .filter(|&n| n <= MAX_REPLACEMENTS_BYTES)
            })
            .is_some()
}

pub(super) fn valid_link_structure(additions: &[LinkAddition], removals: &[LinkRemoval]) -> bool {
    additions
        .len()
        .checked_add(removals.len())
        .is_some_and(|len| (1..=MAX_LINKS).contains(&len))
        && removals
            .windows(2)
            .all(|pair| pair[0].slot() < pair[1].slot())
        && removals.iter().all(|link| {
            usize::from(link.block) < MAX_BLOCKS && usize::from(link.run) < MAX_LINK_RUNS
        })
        && additions
            .iter()
            .try_fold(0usize, |total, link| {
                (link.text.trim() == link.text
                    && valid_editable_link_label(&link.text)
                    && valid_editable_link_address(&link.address))
                .then_some(())?;
                total
                    .checked_add(link.text.len())?
                    .checked_add(link.address.len())
                    .filter(|&n| n <= MAX_REPLACEMENTS_BYTES)
            })
            .is_some()
}

#[derive(PartialEq, Eq)]
struct Resource {
    locator: Zeroizing<String>,
    key: Zeroizing<[u8; 16]>,
    len: usize,
    md5: [u8; 16],
    md5_wire: String,
    data_id: String,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Format {
    Jpeg,
    Png,
    Mp4,
    SightMp4,
    File,
    Silk,
}

impl Format {
    pub(super) fn kind(self) -> Option<Kind> {
        match self {
            Self::Jpeg | Self::Png => Some(Kind::Image),
            Self::Mp4 | Self::SightMp4 => Some(Kind::Video),
            Self::File | Self::Silk => None,
        }
    }

    pub(super) fn label(self) -> &'static str {
        match self {
            Self::Jpeg => "jpg",
            Self::Png => "png",
            Self::Mp4 | Self::SightMp4 => "mp4",
            Self::File => "file",
            Self::Silk => "silk",
        }
    }

    fn filetype(self) -> u32 {
        match self {
            Self::Mp4 => 10002,
            Self::SightMp4 => 6,
            _ => 10001,
        }
    }
}

#[derive(PartialEq, Eq)]
pub(super) struct Original {
    html_id: Option<String>,
    resource: Resource,
    pub(super) format: Format,
    display_name: Option<String>,
}

impl Original {
    pub(super) fn len(&self) -> usize {
        self.resource.len
    }

    pub(super) fn public_kind(&self) -> &'static str {
        match self.format {
            Format::Jpeg | Format::Png => "image",
            Format::Mp4 | Format::SightMp4 => "video",
            Format::File => "file",
            Format::Silk => "voice",
        }
    }

    pub(super) fn public_profile(&self) -> Option<&'static str> {
        (self.format == Format::SightMp4).then_some("sight")
    }

    /// A bounded display suggestion, never a destination path or MIME.
    pub(super) fn display_name(&self) -> Option<&str> {
        self.display_name.as_deref()
    }
}

pub(super) fn source(xml: &[u8]) -> Option<Source> {
    let doc = content::document(xml)?;
    let root = doc.root_element();
    if root.attribute("type") != Some("18") {
        return None;
    }
    let mut body = None;
    let mut summary_seen = false;
    let mut assets = BTreeMap::new();
    let mut inline = BTreeMap::new();
    let mut locations = BTreeMap::new();
    let datalist = content::one(root, "datalist")?;
    let location_note = location_note_scope(root, datalist)?;
    let mut has_readonly_rows = datalist
        .children()
        .any(|node| node.is_element() && !node.has_tag_name("dataitem"));
    let mut ordinal = 0u8;
    let mut used_ids = BTreeSet::new();
    for (index, part) in content::parts(root).enumerate() {
        if index > MAX_BLOCKS + 1 {
            return None;
        }
        let role = part.attribute("htmlid");
        let kind = part.attribute("datatype");
        if role == Some(BODY_ROLE) {
            if body.replace(part).is_some() || kind != Some("8") {
                return None;
            }
        } else if role == Some("-1") && kind == Some("1") {
            has_readonly_rows |= summary_seen;
            summary_seen = true;
        } else if let Some(kind @ ("2" | "4")) = kind {
            let role = role.filter(|r| object_id(r))?;
            ordinal = ordinal.checked_add(1)?;
            if usize::from(ordinal) > MAX_BLOCKS {
                return None;
            }
            if !used_ids.insert(role) {
                return None;
            }
            assets.insert(
                role.to_owned(),
                (
                    if kind == "2" {
                        Kind::Image
                    } else {
                        Kind::Video
                    },
                    ordinal,
                ),
            );
        } else if kind == Some("6") {
            let role = role.filter(|r| object_id(r))?;
            if !used_ids.insert(role) {
                return None;
            }
            locations.insert(role.to_owned(), content::note_location(part)?);
            has_readonly_rows |= !editable_location_row(part, role, datalist);
        } else if let Some(kind @ ("3" | "8" | "20")) = kind {
            if let Some(role) = role.filter(|r| object_id(r)) {
                if !used_ids.insert(role) {
                    return None;
                }
                let kind = match kind {
                    "3" => InlineKind::Voice,
                    "20" => InlineKind::ChatVoice,
                    _ => InlineKind::File,
                };
                let format = content::leaf(part, "datafmt")
                    .map(|v| v.strip_prefix('.').unwrap_or(v))
                    .filter(|v| {
                        (1..=16).contains(&v.len()) && v.bytes().all(|b| b.is_ascii_alphanumeric())
                    })
                    .map(str::to_ascii_lowercase);
                let byte_count = |field| {
                    let raw = content::leaf(part, field)?;
                    let size = raw.parse::<u32>().ok()?;
                    (size != 0 && raw == size.to_string()).then_some(size)
                };
                let size = match (byte_count("fullsize"), byte_count("datasize")) {
                    (Some(a), Some(b)) if a != b => None,
                    (a, b) => a.or(b),
                };
                let limit = match kind {
                    InlineKind::Voice if format.as_deref() == Some("silk") => Some(MAX_VOICE),
                    InlineKind::File => Some(MAX_FILE),
                    _ => None,
                };
                let original = limit
                    .and_then(|limit| resource(part, limit))
                    .or_else(|| {
                        if kind == InlineKind::ChatVoice && format.as_deref() == Some("silk") {
                            chat_voice_original(root, datalist, part, role)
                        } else {
                            None
                        }
                    })
                    .filter(|original| size == Some(original.len as u32));
                let title = content::display(part, "datatitle", 256);
                let editable_pdf = kind == InlineKind::File
                    && matches!(content::leaf(part, "datafmt"), Some("pdf" | ".pdf"))
                    && content::leaf(part, "datatitle")
                        .is_some_and(|raw| raw == title && valid_favorite_pdf_name(raw))
                    && original.as_ref().is_some_and(|asset| asset.len >= 256)
                    && content::leaf(part, "cdn_dataurl").is_some()
                    && !part.attributes().any(|a| thumbnail_field(a.name()))
                    && !part
                        .children()
                        .any(|n| n.is_element() && thumbnail_field(n.tag_name().name()));
                has_readonly_rows |= !editable_pdf;
                inline.insert(
                    role.to_owned(),
                    InlineAsset {
                        kind,
                        title,
                        format,
                        byte_count: size,
                        resource: original,
                        editable_pdf,
                    },
                );
            } else {
                if location_note {
                    return None;
                }
                has_readonly_rows = true;
            }
        } else {
            if location_note {
                return None;
            }
            has_readonly_rows = true;
        }
    }
    let body = body?;
    if !matches!(
        content::leaf(body, "datafmt")?,
        "htm" | ".htm" | "html" | ".html"
    ) {
        return None;
    }
    Some(Source {
        resource: resource(body, MAX_DOCUMENT)?,
        assets,
        inline,
        locations,
        has_readonly_rows,
        structured_text_summary: paired_text_summary(root, datalist),
    })
}

fn paired_text_summary(root: Node<'_, '_>, datalist: Node<'_, '_>) -> Option<Zeroizing<String>> {
    if root.tag_name().namespace().is_some() || datalist.tag_name().namespace().is_some() {
        return None;
    }
    let description = strict_summary_leaf(root, "desc")?;
    // An alternative encoding of the native text role is not evidence that
    // the two descriptions are derived from the exact same visible blocks.
    let mut rows = root.descendants().filter(|node| {
        node.has_tag_name("dataitem")
            && node.attributes().any(|attr| {
                (attr.name() == "datatype" && attr.value() == "1")
                    || (attr.name() == "htmlid" && attr.value() == "-1")
            })
    });
    let row = rows.next()?;
    if rows.next().is_some()
        || row.parent() != Some(datalist)
        || row.tag_name().namespace().is_some()
        || row.attributes().any(|attr| attr.namespace().is_some())
        || row.attribute("datatype") != Some("1")
        || row.attribute("htmlid") != Some("-1")
        || strict_summary_leaf(row, "datadesc")? != description
    {
        return None;
    }
    Some(Zeroizing::new(description.to_owned()))
}

fn strict_summary_leaf<'a>(parent: Node<'a, '_>, field: &str) -> Option<&'a str> {
    let node = content::one(parent, field)?;
    let text = content::leaf(parent, field)?;
    (node.tag_name().namespace().is_none()
        && node.attributes().len() == 0
        && text.len() <= MAX_TEXT_SUMMARY
        && !text.trim().is_empty()
        && !text.chars().any(invalid_xml_scalar))
    .then_some(text)
}

fn editable_location_row(part: Node<'_, '_>, role: &str, datalist: Node<'_, '_>) -> bool {
    let Some(number) = role.strip_prefix("WeNote_") else {
        return false;
    };
    if !number
        .parse::<u32>()
        .is_ok_and(|index| index > 0 && index.to_string() == number)
    {
        return false;
    }
    let Some(data_id) = part.attribute("dataid") else {
        return false;
    };
    if data_id.len() != 32
        || !data_id
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        || datalist
            .children()
            .filter(|n| n.attribute("dataid") == Some(data_id))
            .count()
            != 1
        || part.attributes().len() != 3
    {
        return false;
    }
    let Some(record) = content::one(part, "locitem") else {
        return false;
    };
    let whitespace = |node: Node<'_, '_>| {
        node.is_text()
            && node.text().is_some_and(|text| {
                text.bytes()
                    .all(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
            })
    };
    let scalar = |node: Node<'_, '_>, limit| {
        let mut children = node.children();
        node.tag_name().namespace().is_none()
            && node.attributes().len() == 0
            && children
                .next()
                .filter(Node::is_text)
                .and_then(|text| text.text())
                .is_some_and(|text| (1..=limit).contains(&text.len()))
            && children.next().is_none()
    };
    let mut has_title = false;
    part.children().all(|node| {
        if node.has_tag_name("datatitle") {
            let first = !has_title;
            has_title = true;
            first && scalar(node, 256)
        } else {
            node == record || whitespace(node)
        }
    }) && record.children().all(|node| {
        if !node.is_element() {
            return whitespace(node);
        }
        match node.tag_name().name() {
            "lng" | "lat" | "scale" => scalar(node, 32),
            "label" | "poiname" => scalar(node, 4096),
            "poiid" => scalar(node, 1024),
            _ => false,
        }
    })
}

fn location_note_scope(root: Node<'_, '_>, datalist: Node<'_, '_>) -> Option<bool> {
    // A location in a classic note is an actual datalist row, not an
    // unrelated locitem, an alternate namespace, or a nested declaration.
    let location_row = |node: Node<'_, '_>| {
        node.has_tag_name("dataitem")
            && node
                .attributes()
                .any(|a| a.name() == "datatype" && a.value() == "6")
    };
    if !root
        .descendants()
        .any(|node| node.has_tag_name("locitem") || location_row(node))
    {
        return Some(false);
    }
    if root.tag_name().namespace().is_some()
        || datalist.tag_name().namespace().is_some()
        || datalist
            .children()
            .any(|node| node.is_element() && !node.has_tag_name("dataitem"))
    {
        return None;
    }
    let mut roles = BTreeSet::new();
    for node in root.descendants() {
        if node.has_tag_name("dataitem") {
            if node.parent() != Some(datalist)
                || node.tag_name().namespace().is_some()
                || node
                    .attributes()
                    .any(|a| a.namespace().is_some() && matches!(a.name(), "htmlid" | "datatype"))
                || node
                    .attribute("htmlid")
                    .is_some_and(|role| !roles.insert(role))
            {
                return None;
            }
        } else if node.has_tag_name("locitem") {
            let row = node.parent()?;
            if node.tag_name().namespace().is_some()
                || row.parent() != Some(datalist)
                || !location_row(row)
            {
                return None;
            }
        }
    }
    Some(true)
}

fn thumbnail_field(name: &str) -> bool {
    name.to_ascii_lowercase().contains("thumb")
}

pub(super) fn original(xml: &[u8], position: u8) -> Option<Original> {
    let declarations = source(xml)?;
    let (html_id, &(kind, _)) = declarations
        .assets
        .iter()
        .find(|(_, (_, slot))| *slot == position)?;
    let doc = content::document(xml)?;
    let item = content::parts(doc.root_element())
        .find(|item| item.attribute("htmlid") == Some(html_id))?;
    let datafmt = content::leaf(item, "datafmt")?;
    if datafmt.len() > 5 {
        return None;
    }
    let fmt = datafmt
        .strip_prefix('.')
        .unwrap_or(datafmt)
        .to_ascii_lowercase();
    let (format, limit) = match (kind, fmt.as_str()) {
        (Kind::Image, "jpg" | "jpeg") => (Format::Jpeg, MAX_IMAGE),
        (Kind::Image, "png") => (Format::Png, MAX_IMAGE),
        (Kind::Video, "mp4") => (Format::Mp4, MAX_VIDEO),
        _ => return None,
    };
    Some(Original {
        html_id: Some(html_id.to_owned()),
        resource: resource(item, limit)?,
        format,
        display_name: None,
    })
}

/// A supported standalone favorite has exactly one matching original row.
/// Short video uses native root 16 and row 15, not ordinary video 4/4.
/// A note body, thumbnail or alternate rendition is never an original here.
pub(super) fn standalone_original(xml: &[u8]) -> Option<Original> {
    let doc = content::document(xml)?;
    let root = doc.root_element();
    if root.tag_name().namespace().is_some()
        || root
            .attributes()
            .any(|attr| attr.name() == "type" && attr.namespace().is_some())
    {
        return None;
    }
    let kind @ ("2" | "3" | "4" | "8" | "16") = root.attribute("type")? else {
        return None;
    };
    let expected_row = if kind == "16" { "15" } else { kind };
    let list = content::one(root, "datalist")?;
    if list.tag_name().namespace().is_some()
        || list
            .attributes()
            .any(|attr| attr.namespace().is_some() || attr.name() != "count" || attr.value() != "1")
    {
        return None;
    }
    let item = content::one(list, "dataitem")?;
    if item.tag_name().namespace().is_some()
        || item.attributes().any(|attr| attr.namespace().is_some())
        || item.attribute("datatype") != Some(expected_row)
        || item
            .attribute("htmlid")
            .is_some_and(|htmlid| !htmlid.is_empty())
        || !list.children().all(|node| {
            node == item
                || (node.is_text()
                    && node.text().is_some_and(|text| {
                        text.bytes()
                            .all(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
                    }))
        })
        || root.descendants().any(|node| {
            (node.has_tag_name("datalist") && node != list)
                || (node.has_tag_name("dataitem") && node != item)
        })
    {
        return None;
    }
    if !current_original_metadata(root, item) {
        return None;
    }
    if kind == "16" {
        // The native Sight original builder selects 6 from the datum role.
        // An optional conflicting, duplicated or nested override cannot
        // turn this item into ordinary video (or a thumbnail route).
        let carries_type =
            |node: Node<'_, '_>| node.is_element() && node.tag_name().name() == "filetype";
        if root.descendants().any(|node| {
            carries_type(node)
                && (node.parent() != Some(item)
                    || node.tag_name().namespace().is_some()
                    || node.attributes().len() != 0)
        }) || (item.children().any(carries_type) && content::leaf(item, "filetype") != Some("6"))
        {
            return None;
        }
    }
    current_storage_original(item, expected_row)
}

/// Resolve only an attachment that the exact same transcript projection
/// advertised at the requested visible ordinal. A later row with the right
/// format/IDs is never a substitute for a clipped or non-media position.
pub(super) fn chat_record_original(xml: &[u8], entry: u8) -> Option<Original> {
    content::chat_record(xml)?.into_original(entry)
}

/// Called only by the validated type-14 transcript walker after checking
/// every direct data ID for ambiguity. Current Favorite scalar fields and
/// the native original role are required; nested records stay opaque.
pub(super) fn chat_record_row_original(item: Node<'_, '_>, kind: i32) -> Option<Original> {
    let (native_type, storage_type) = match kind {
        2 => ("2", "2"),
        3 => ("3", "3"),
        4 => ("4", "4"),
        8 => ("8", "8"),
        15 => ("15", "15"), // SIGHT original (role 1, filetype 6), not ordinary video.
        20 => ("20", "3"),  // Record's chat-voice row, not a Channels root.
        _ => return None,
    };
    if item.tag_name().namespace().is_some()
        || !item.has_tag_name("dataitem")
        || item.attributes().any(|attr| attr.namespace().is_some())
        || item.attribute("datatype") != Some(native_type)
        || item
            .attribute("htmlid")
            .is_some_and(|role| !role.is_empty())
        || item.descendants().skip(1).any(|row| {
            row.is_element()
                && matches!(
                    row.tag_name().name(),
                    "recordxml" | "recordinfo" | "datalist" | "dataitem"
                )
        })
        || !current_original_metadata(item, item)
    {
        return None;
    }
    let result = current_storage_original(item, storage_type)?;
    let sight = result.format == Format::SightMp4;
    let filetype = |row: Node<'_, '_>| {
        row.is_element()
            && (row.has_tag_name("filetype")
                || (sight && row.tag_name().name().eq_ignore_ascii_case("filetype")))
    };
    if sight
        && item.descendants().any(|row| {
            row.is_element()
                && row
                    .attributes()
                    .any(|attr| attr.name().eq_ignore_ascii_case("filetype"))
        })
    {
        return None;
    }
    if item.descendants().skip(1).any(|row| {
        filetype(row)
            && (row.parent() != Some(item)
                || row.tag_name().name() != "filetype"
                || row.attributes().len() != 0
                || row.tag_name().namespace().is_some())
    }) || (item.children().any(filetype)
        && content::leaf(item, "filetype")
            .is_none_or(|code| code != result.format.filetype().to_string()))
    {
        return None;
    }
    Some(result)
}

fn current_storage_original(item: Node<'_, '_>, datatype: &str) -> Option<Original> {
    let (format, limit) = if datatype == "8" {
        // An opaque file has no client-side decoder. Its optional
        // extension hint remains untrusted and never selects a renderer.
        if item.children().any(|node| node.has_tag_name("datafmt"))
            && content::leaf(item, "datafmt").is_none_or(|fmt| {
                fmt.len() > 32
                    || !fmt
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
            })
        {
            return None;
        }
        (Format::File, MAX_FILE)
    } else {
        let datafmt = content::leaf(item, "datafmt")?;
        if datafmt.len() > 5 {
            return None;
        }
        let datafmt = datafmt
            .strip_prefix('.')
            .unwrap_or(datafmt)
            .to_ascii_lowercase();
        match (datatype, datafmt.as_str()) {
            ("2", "jpg" | "jpeg") => (Format::Jpeg, MAX_IMAGE),
            ("2", "png") => (Format::Png, MAX_IMAGE),
            ("3", "silk") => (Format::Silk, MAX_VOICE),
            ("4", "mp4") => (Format::Mp4, MAX_VIDEO),
            ("15", "mp4") => (Format::SightMp4, MAX_VIDEO),
            _ => return None,
        }
    };
    let resource = resource(item, limit)?;
    if resource.md5 == [0; 16] || (format == Format::Silk && resource.len < 10) {
        return None;
    }
    Some(Original {
        html_id: None,
        resource,
        format,
        display_name: (format == Format::File)
            .then(|| standalone_file_display_name(item))
            .flatten(),
    })
}

fn current_original_metadata<'a, 'input: 'a>(
    scope: Node<'a, 'input>,
    item: Node<'a, 'input>,
) -> bool {
    // Namespace-qualified lookalikes and nested scalar fields do not
    // establish the direct original descriptor that the transfer consumes.
    const ORIGINAL_SCALARS: [&str; 6] = [
        "datafmt",
        "cdn_dataurl",
        "cdn_datakey",
        "fullsize",
        "fullmd5",
        "cdn_encryver",
    ];
    if scope.descendants().any(|node| {
        node.is_element()
            && (matches!(
                node.tag_name().name(),
                "cdndataurl" | "cdndatakey" | "datasize"
            ) || (ORIGINAL_SCALARS.contains(&node.tag_name().name())
                && (node.parent() != Some(item)
                    || node.tag_name().namespace().is_some()
                    || node.attributes().len() != 0)))
    }) {
        return false;
    }
    // Match the legacy original's AES proof; do not infer a route or cipher
    // for a different encryption version just because the locator exists.
    !item
        .children()
        .any(|node| node.has_tag_name("cdn_encryver"))
        || content::leaf(item, "cdn_encryver") == Some("0")
}

fn chat_voice_original<'a, 'input: 'a>(
    root: Node<'a, 'input>,
    list: Node<'a, 'input>,
    item: Node<'a, 'input>,
    role: &str,
) -> Option<Resource> {
    // Root type 20 is a channels item, not a recording. Only a uniquely
    // declared nested row 20 on a classic note is admitted here.
    if root.tag_name().namespace().is_some()
        || root.attribute("type") != Some("18")
        || root
            .attributes()
            .any(|attr| attr.name() == "type" && attr.namespace().is_some())
        || list.tag_name().namespace().is_some()
        || item.tag_name().namespace().is_some()
        || item.attributes().any(|attr| attr.namespace().is_some())
        || item.attribute("datatype") != Some("20")
        || item.attribute("htmlid") != Some(role)
        || root.descendants().any(|node| {
            (node.has_tag_name("datalist") && node != list)
                || (node.has_tag_name("dataitem")
                    && node != item
                    && node
                        .attributes()
                        .any(|attr| attr.name() == "htmlid" && attr.value() == role))
        })
        || item
            .descendants()
            .skip(1)
            .any(|node| node.has_tag_name("dataitem"))
        || !current_original_metadata(item, item)
    {
        return None;
    }
    let asset = resource(item, MAX_VOICE)?;
    (asset.len >= 10 && asset.md5 != [0; 16]).then_some(asset)
}

fn standalone_file_display_name(item: Node<'_, '_>) -> Option<String> {
    let node = content::one(item, "datatitle")?;
    if node.tag_name().namespace().is_some() || node.attributes().len() != 0 {
        return None;
    }
    let value = content::leaf(item, "datatitle")?;
    if !(1..=256).contains(&value.len())
        || value.trim() != value
        || value.starts_with('.')
        || value.contains(['/', '\\', ':'])
        || value.chars().any(|c| {
            c.is_control()
                || matches!(
                    c,
                    '\u{061c}' | '\u{200b}' | '\u{200e}' | '\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{206f}' | '\u{feff}'
                )
        })
    {
        return None;
    }
    if let Some(hint) = content::leaf(item, "datafmt") {
        let hint = hint.strip_prefix('.').unwrap_or(hint);
        let (_, suffix) = value.rsplit_once('.')?;
        if hint.is_empty() || !suffix.eq_ignore_ascii_case(hint) {
            return None;
        }
    }
    Some(value.to_owned())
}

fn resource(item: Node<'_, '_>, limit: usize) -> Option<Resource> {
    let current = ["cdn_dataurl", "cdn_datakey", "fullsize"];
    let classic = ["cdndataurl", "cdndatakey", "datasize"];
    let has = |keys: [&str; 3]| {
        item.children()
            .any(|n| keys.iter().any(|key| n.has_tag_name(*key)))
    };
    let [locator_key, aes_key, size_key] = match (has(current), has(classic)) {
        (true, false) => current,
        (false, true) => classic,
        _ => return None,
    };
    let locator = content::leaf(item, locator_key)?;
    if locator.is_empty()
        || locator.starts_with('/')
        || locator.len() > 4096
        || !locator
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.+=/%@".contains(&b))
    {
        return None;
    }
    let data_id = item.attribute("dataid")?;
    if !object_id(data_id) {
        return None;
    }
    let len_field = content::leaf(item, size_key)?;
    let len = len_field.parse::<usize>().ok()?;
    if !(1..=limit).contains(&len) || len.to_string() != len_field {
        return None;
    }
    let md5 = content::leaf(item, "fullmd5")?;
    let key = Zeroizing::new(hex_array(content::leaf(item, aes_key)?)?);
    if *key == [0; 16] {
        return None;
    }
    Some(Resource {
        locator: Zeroizing::new(locator.to_owned()),
        key,
        len,
        md5: hex_array(md5)?,
        md5_wire: md5.to_owned(),
        data_id: data_id.to_owned(),
    })
}

fn hex_array<const N: usize>(raw: &str) -> Option<[u8; N]> {
    if raw.len() != N * 2 || !raw.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mut result = [0; N];
    for (out, pair) in result.iter_mut().zip(raw.as_bytes().chunks_exact(2)) {
        let nibble = |c: u8| match c.to_ascii_lowercase() {
            b'0'..=b'9' => c - b'0',
            b'a'..=b'f' => c.to_ascii_lowercase() - b'a' + 10,
            _ => unreachable!(),
        };
        *out = nibble(pair[0]) << 4 | nibble(pair[1]);
    }
    Some(result)
}

fn object_id(id: &str) -> bool {
    (1..=128).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

impl Source {
    #[cfg(test)]
    pub(super) fn project(&self, bytes: &[u8]) -> Option<Vec<Block>> {
        Some(self.view(bytes)?.blocks)
    }

    pub(super) fn view(&self, bytes: &[u8]) -> Option<BodyView> {
        if bytes.len() != self.resource.len
            || wechat_protocol::crypto::md5(bytes) != self.resource.md5
        {
            return None;
        }
        let mut view = self.analyze(bytes)?;
        if self.has_readonly_rows
            || self.inline.iter().any(|(id, asset)| {
                asset.editable_pdf && !view.inline_blocks.values().any(|known| known == id)
            })
        {
            view.editable.clear();
            view.editable_links.clear();
            view.append_links_at = None;
            view.structured_link_append_at = None;
            view.layout = None;
            view.removable_paragraphs.clear();
            view.block_structure = None;
            view.todo_offsets.clear();
            view.todo_text_ranges.clear();
        }
        if bytes.len() > MAX_REVISED_HTML {
            view.editable_links.clear();
            view.append_links_at = None;
            view.structured_link_append_at = None;
            view.removable_paragraphs.clear();
            view.block_structure = None;
            view.todo_offsets.clear();
            view.todo_text_ranges.clear();
        }
        if !view.todo_offsets.is_empty() {
            view.todo_body = Some(Sha256::digest(bytes).into());
        }
        if view.block_structure.is_some() {
            view.block_body = Some(Sha256::digest(bytes).into());
        }
        if (!view.editable.is_empty()
            || !view.editable_links.is_empty()
            || view.structured_link_append_at.is_some()
            || !view.todo_text_ranges.is_empty())
            && view.blocks.iter().any(is_layout_structural)
            && (view.block_body.is_none()
                || self.structured_text_summary.as_ref().is_none_or(|prior| {
                    bounded_visible_summary(&view.blocks)
                        .is_none_or(|visible| visible.as_str() != prior.as_str())
                }))
        {
            view.editable.clear();
            view.editable_links.clear();
            view.structured_link_append_at = None;
            view.todo_text_ranges.clear();
        }
        if view.can_append_links() || view.can_remove_links() {
            view.link_body = Some(
                view.block_body
                    .unwrap_or_else(|| Sha256::digest(bytes).into()),
            );
        }
        Some(view)
    }

    // Used only after strict ownership, voice row, and resource alias
    // admission in the Favorite revision codec. The normal view still
    // treats these rows as read-only for all other edit operations.
    pub(super) fn voice_text_view(&self, bytes: &[u8]) -> Option<BodyView> {
        if bytes.len() > MAX_REVISED_HTML
            || !self
                .inline
                .values()
                .any(|asset| asset.kind == InlineKind::Voice)
        {
            return None;
        }
        let mut view = self.view(bytes)?;
        let analyzed = self.analyze(bytes)?;
        let structured = view.blocks.iter().any(is_layout_structural);
        if analyzed.layout.is_none()
            || analyzed.editable.is_empty()
            || (structured && analyzed.block_structure.is_none())
            || self.inline.iter().any(|(id, asset)| {
                !(asset.editable_pdf
                    || (asset.kind == InlineKind::Voice
                        && asset.format.as_deref() == Some("silk")
                        && asset.resource.as_ref().is_some_and(|file| file.len >= 11)))
                    || !analyzed.inline_blocks.values().any(|known| known == id)
            })
        {
            return None;
        }
        let summary = if structured {
            bounded_visible_summary(&view.blocks)?
        } else {
            note_summary(&view.blocks)?
        };
        if self.structured_text_summary.as_deref() != Some(&*summary) {
            return None;
        }
        view.editable = analyzed.editable;
        view.voice_text_only = true;
        Some(view)
    }

    pub(super) fn inline_original(&self, view: &BodyView, block: u8) -> Option<InlineOriginal<'_>> {
        let id = view.inline_blocks.get(&block)?;
        let asset = self.inline.get(id)?;
        Some(InlineOriginal {
            kind: asset.kind,
            resource: asset.resource.as_ref()?,
        })
    }

    fn analyze(&self, bytes: &[u8]) -> Option<BodyView> {
        let inline = self
            .inline
            .iter()
            .map(|(id, asset)| (id.clone(), asset.block()))
            .chain(self.locations.iter().map(|(id, location)| {
                (
                    id.clone(),
                    Block::Location {
                        location: location.clone(),
                    },
                )
            }))
            .collect();
        Self::analyze_with_assets(bytes, &self.assets, &inline)
    }

    fn analyze_with_assets(
        bytes: &[u8],
        assets: &BTreeMap<String, (Kind, u8)>,
        inline: &BTreeMap<String, Block>,
    ) -> Option<BodyView> {
        let source = std::str::from_utf8(bytes).ok()?;
        let leading = source
            .trim_start()
            .trim_start_matches('\u{feff}')
            .trim_start();
        let normalized = normalize(leading.trim_end(), source.len() - leading.len())?;
        let options = || ParsingOptions {
            nodes_limit: 16_384,
            allow_dtd: false,
            ..Default::default()
        };
        if let Ok(parsed) = Document::parse_with_options(&normalized.html, options()) {
            let root = parsed.root_element();
            if root.has_tag_name("html") {
                if !root
                    .children()
                    .filter(|n| n.is_element())
                    .all(|n| n.has_tag_name("body") || n.has_tag_name("head"))
                {
                    return None;
                }
                return Self::project_body(
                    content::one(root, "body")?,
                    &normalized.html,
                    &normalized,
                    0,
                    source,
                    assets,
                    inline,
                );
            }
            if root.has_tag_name("body") {
                return Self::project_body(
                    root,
                    &normalized.html,
                    &normalized,
                    0,
                    source,
                    assets,
                    inline,
                );
            }
        }
        // XEditor also handles body fragments containing sibling text/media.
        let wrapped = Zeroizing::new(format!("<body>{}</body>", normalized.html.as_str()));
        let parsed = Document::parse_with_options(&wrapped, options()).ok()?;
        Self::project_body(
            parsed.root_element(),
            &wrapped,
            &normalized,
            "<body>".len(),
            source,
            assets,
            inline,
        )
    }

    fn project_body(
        body: Node<'_, '_>,
        parsed: &str,
        normalized: &Normalized,
        prefix: usize,
        original: &str,
        assets: &BTreeMap<String, (Kind, u8)>,
        inline: &BTreeMap<String, Block>,
    ) -> Option<BodyView> {
        let has_location = inline
            .values()
            .any(|block| matches!(block, Block::Location { .. }));
        if has_location
            && body.document().root().descendants().any(|node| {
                let location_id = node.attributes().any(|attribute| {
                    attribute.name() == "id"
                        && matches!(inline.get(attribute.value()), Some(Block::Location { .. }))
                });
                (location_id && !node.has_tag_name("object"))
                    || (node.has_tag_name("object")
                        && !node.ancestors().any(|ancestor| ancestor == body))
            })
        {
            return None;
        }
        let mut view = Projection {
            blocks: Vec::new(),
            pending: String::new(),
            links: Vec::new(),
            remaining_links: MAX_LINKS,
            remaining_link_bytes: MAX_LINK_BYTES,
            seen: BTreeSet::new(),
            assets,
            inline,
            seen_inline: BTreeSet::new(),
            inline_blocks: BTreeMap::new(),
            location_blocks: BTreeMap::new(),
            total_text: 0,
            editable: Vec::new(),
            editable_links: Vec::new(),
            todo_values: Vec::new(),
            parsed,
        };
        let translate = |range: Range<usize>| {
            normalized.original(range.start.checked_sub(prefix)?..range.end.checked_sub(prefix)?)
        };
        let mut layout = Some(Vec::new());
        let mut block_units = Some(Vec::new());
        // An empty native paragraph may remain after deleting its only
        // anchor. It is inert but is still part of the exact source.
        let mut append_last = Some(None::<usize>);
        for node in body.children() {
            let prior = view.blocks.len();
            view.walk(node, 0)?;
            let unit = node.is_element()
                && node.tag_name().namespace().is_none()
                && matches!(node.tag_name().name(), "p" | "div" | "object")
                && view.blocks.len() == prior + 1
                && view.pending.trim().is_empty();
            let rich_unit = node.is_element()
                && node.tag_name().namespace().is_none()
                && matches!(node.tag_name().name(), "wn-todo" | "hr")
                && view.blocks.len() == prior + 1
                && view.pending.trim().is_empty();
            if let Some(units) = block_units.as_mut() {
                if node.is_element() {
                    let inert = node.tag_name().namespace().is_none()
                        && node.has_tag_name("p")
                        && view.blocks.len() == prior
                        && view.pending.trim().is_empty();
                    if let Some(span) = (unit || rich_unit || inert)
                        .then(|| translate(node.range()))
                        .flatten()
                    {
                        units.push((node, span, inert));
                    } else {
                        block_units = None;
                    }
                } else if !node.is_text() || !node.text().unwrap_or_default().trim().is_empty() {
                    block_units = None;
                }
            }
            if layout.is_some() {
                if node.is_element() {
                    if let Some(span) = (unit || rich_unit)
                        .then(|| translate(node.range()))
                        .flatten()
                    {
                        layout.as_mut()?.push(span);
                    } else {
                        layout = None;
                    }
                } else if !node.is_text() || !node.text().unwrap_or_default().trim().is_empty() {
                    layout = None;
                }
            }
            if let Some(last) = append_last {
                if node.is_element() {
                    let blank = node.tag_name().namespace().is_none()
                        && matches!(node.tag_name().name(), "p" | "div")
                        && node.attributes().len() == 0
                        && view.blocks.len() == prior
                        && view.pending.trim().is_empty()
                        && node.children().all(|child| {
                            child.is_text()
                                || (child.has_tag_name("br")
                                    && child.tag_name().namespace().is_none()
                                    && child.attributes().len() == 0
                                    && !child.has_children())
                        });
                    append_last = (unit || blank)
                        .then(|| translate(node.range()))
                        .flatten()
                        .filter(|span| {
                            last.is_none_or(|end| {
                                original
                                    .get(end..span.start)
                                    .is_some_and(|gap| gap.trim().is_empty())
                            })
                        })
                        .map(|span| Some(span.end));
                } else if !node.is_text() || !node.text().unwrap_or_default().trim().is_empty() {
                    append_last = None;
                }
            }
        }
        view.flush()?;
        if view.blocks.is_empty()
            || view.seen.len() != assets.len()
            || (has_location && view.seen_inline.len() != inline.len())
        {
            return None;
        }
        let block_structure = (|| {
            let units = block_units?;
            if body.ancestors().filter(Node::is_element).any(|element| {
                element.tag_name().namespace().is_some() || element.attributes().len() != 0
            }) {
                return None;
            }
            let append_at = body_end(body, prefix, original, &translate)?;
            // Normalization can erase comments. Demand literal top-level tag
            // boundaries and plain whitespace gaps before relying on spans.
            let mut prev_end = None;
            let mut structure = BlockStructure {
                spans: Vec::with_capacity(view.blocks.len()),
                append_at,
                removable: Vec::new(),
            };
            for (node, span, inert) in units {
                let raw = original.get(span.clone())?;
                let after_name = raw
                    .strip_prefix('<')?
                    .strip_prefix(node.tag_name().name())?;
                if after_name
                    .as_bytes()
                    .first()
                    .is_none_or(|b| !matches!(b, b'>' | b'/') && !b.is_ascii_whitespace())
                    || prev_end.is_some_and(|end| {
                        !original
                            .get(end..span.start)
                            .is_some_and(|gap| gap.trim().is_empty())
                    })
                {
                    return None;
                }
                prev_end = Some(span.end);
                if inert {
                    if !matches!(raw, "<p></p>" | "<p/>" | "<p><br/></p>") {
                        return None;
                    }
                    continue;
                }
                let index = structure.spans.len();
                let block = view.blocks.get(index)?;
                if removable_note_block(node, raw, block) {
                    structure.removable.push(u8::try_from(index).ok()?);
                }
                structure.spans.push(span);
            }
            (structure.spans.len() == view.blocks.len()
                && original.get(prev_end?..append_at)?.trim().is_empty())
            .then_some(structure)
        })();
        // A rich layout proof identifies exact plain paragraphs and anchors;
        // links have their own insertion point, not a general paragraph edit.
        let readonly_rich = view.blocks.iter().any(is_layout_structural);
        let append_links_at = (|| {
            if readonly_rich
                || body.tag_name().namespace().is_some()
                || body.attributes().len() != 0
            {
                return None;
            }
            let last = append_last.flatten()?;
            let at = body_end(body, prefix, original, &translate)?;
            original.get(last..at)?.trim().is_empty().then_some(at)
        })();
        let layout = layout.filter(|spans| {
            (!readonly_rich
                || block_structure.as_ref().is_some_and(|structure| {
                    structure.spans.as_slice() == spans.as_slice()
                        && view.blocks.iter().enumerate().all(|(index, block)| {
                            !is_layout_structural(block)
                                || u8::try_from(index)
                                    .is_ok_and(|index| structure.removable.contains(&index))
                        })
                }))
                && spans.len() == view.blocks.len()
                && spans.windows(2).all(|p| {
                    original
                        .get(p[0].end..p[1].start)
                        .is_some_and(|part| part.trim().is_empty())
                })
        });
        let structured_link_append_at = if readonly_rich && layout.is_some() {
            block_structure
                .as_ref()
                .map(|structure| structure.append_at)
        } else {
            None
        };
        let editable_links = view
            .editable_links
            .into_iter()
            .filter_map(|(slot, range)| {
                let spans = canonical_link_spans(original, translate(range)?)?;
                if readonly_rich {
                    let index = usize::from(slot.block);
                    let whole = layout.as_ref()?.get(index)?;
                    if !is_linked_text(view.blocks.get(index)?)
                        || !ordinary_block_contains_link(original, whole, &spans.element)
                    {
                        return None;
                    }
                }
                Some((slot, spans))
            })
            .collect();
        let editable = view
            .editable
            .into_iter()
            .filter_map(|(index, range)| {
                let range = translate(range)?;
                if readonly_rich {
                    let span = layout.as_ref()?.get(usize::from(index))?;
                    let structure = block_structure.as_ref()?;
                    if !structure.removable.contains(&index)
                        || !canonical_paragraph_range(original, span, &range)
                    {
                        return None;
                    }
                }
                Some((index, range))
            })
            .collect::<BTreeMap<_, _>>();
        let removable_paragraphs = layout
            .as_ref()
            .filter(|_| append_links_at.is_some())
            .into_iter()
            .flatten()
            .enumerate()
            .filter_map(|(index, whole)| {
                let index = u8::try_from(index).ok()?;
                let inner = editable.get(&index)?;
                // `editable` proves plain children; requiring its exact
                // direct layout parent here rules out nested or styled runs.
                canonical_paragraph_range(original, whole, inner).then_some(index)
            })
            .collect();
        let todo_offsets = view
            .todo_values
            .into_iter()
            .filter_map(|(index, range, checked)| {
                let range = translate(range)?;
                canonical_todo_offset(original.as_bytes(), range, checked)
                    .map(|offset| (index, offset))
            })
            .collect::<BTreeMap<_, _>>();
        let todo_text_ranges = todo_offsets
            .iter()
            .filter_map(|(&index, &offset)| {
                let whole = layout.as_ref()?.get(usize::from(index))?;
                let structure = block_structure.as_ref()?;
                let Block::Todo { checked, .. } = view.blocks.get(usize::from(index))? else {
                    return None;
                };
                if !structure.removable.contains(&index) {
                    return None;
                }
                Some((
                    index,
                    canonical_todo_text_range(original, whole, offset, *checked)?,
                ))
            })
            .collect();
        let occupied_ids = if layout.is_some() {
            body.document()
                .root()
                .descendants()
                .flat_map(|node| node.attributes())
                .filter(|attr| attr.name() == "id" && attr.value().starts_with("WeNote_"))
                .map(|attr| attr.value().to_owned())
                .collect()
        } else {
            BTreeSet::new()
        };
        Some(BodyView {
            blocks: view.blocks,
            editable,
            voice_text_only: false,
            editable_links,
            append_links_at,
            structured_link_append_at,
            link_body: None,
            todo_offsets,
            todo_text_ranges,
            todo_body: None,
            layout,
            removable_paragraphs,
            block_structure,
            block_body: None,
            inline_blocks: view.inline_blocks,
            location_blocks: view.location_blocks,
            occupied_ids,
        })
    }

    pub(super) fn revise_links(
        &self,
        bytes: &[u8],
        view: &BodyView,
        replacements: &[LinkReplacement],
    ) -> Option<(RevisedBody, bool)> {
        let structured = view.blocks.iter().any(is_layout_structural);
        if !valid_link_replacements(replacements)
            || view.link_body.is_none()
            || (structured && (view.block_body.is_none() || view.layout.is_none()))
        {
            return None;
        }
        let current = self.view(bytes)?;
        if &current != view {
            return None;
        }
        let mut expected = current.blocks;
        let mut patches = Vec::with_capacity(replacements.len() * 2);
        let mut labels_changed = false;
        for change in replacements {
            let spans = current.editable_links.get(&change.slot())?;
            let Block::LinkedText { runs } = expected.get_mut(usize::from(change.block))? else {
                return None;
            };
            let run = runs.get_mut(usize::from(change.run))?;
            let address = run.address.as_mut()?;
            let label_changed = run.text != change.text;
            let address_changed = *address != change.address;
            if !label_changed && !address_changed {
                return None;
            }
            if address_changed {
                patches.push((spans.address.clone(), escaped_link_address(&change.address)));
                address.clone_from(&change.address);
            }
            if label_changed {
                patches.push((spans.label.clone(), escaped_html(&change.text)));
                run.text.clone_from(&change.text);
                labels_changed = true;
            }
        }
        patches.sort_unstable_by_key(|(range, _)| range.start);
        if patches
            .windows(2)
            .any(|pair| pair[0].0.end > pair[1].0.start)
        {
            return None;
        }
        let mut result = Zeroizing::new(std::str::from_utf8(bytes).ok()?.to_owned());
        for (range, replacement) in patches.into_iter().rev() {
            if result.get(range.clone()).is_none() {
                return None;
            }
            result.replace_range(range, &replacement);
        }
        if result.len() > MAX_REVISED_HTML {
            return None;
        }
        let reparsed = self.analyze(result.as_bytes())?;
        if reparsed.blocks != expected
            || reparsed.inline_blocks != current.inline_blocks
            || reparsed.location_blocks != current.location_blocks
            || (structured && reparsed.layout.is_none())
            || !reparsed
                .editable_links
                .keys()
                .eq(current.editable_links.keys())
        {
            return None;
        }
        let summary = if structured {
            bounded_visible_summary(&expected)?
        } else {
            note_summary(&expected)?
        };
        Some((
            RevisedBody {
                bytes: Zeroizing::new(result.as_bytes().to_vec()),
                summary,
            },
            labels_changed,
        ))
    }

    pub(super) fn revise_link_structure(
        &self,
        bytes: &[u8],
        view: &BodyView,
        additions: &[LinkAddition],
        removals: &[LinkRemoval],
    ) -> Option<RevisedBody> {
        let structured = view.blocks.iter().any(is_layout_structural);
        if !valid_link_structure(additions, removals)
            || view.link_body.is_none()
            || (structured && (view.block_body.is_none() || view.layout.is_none()))
        {
            return None;
        }
        let current = self.view(bytes)?;
        if &current != view {
            return None;
        }
        let original = std::str::from_utf8(bytes).ok()?;
        let removed = removals
            .iter()
            .map(|change| (change.slot(), change.keep_text))
            .collect::<BTreeMap<_, _>>();
        let mut pending = removed.iter().peekable();
        let mut patches = Vec::with_capacity(removals.len() + 1);
        let mut expected = Vec::with_capacity(current.blocks.len() + additions.len());
        let mut expected_inline_blocks = BTreeMap::new();
        let mut expected_location_blocks = BTreeMap::new();
        for (i, block) in current.blocks.into_iter().enumerate() {
            let index = u8::try_from(i).ok()?;
            if pending.peek().is_some_and(|(slot, _)| slot.block == index) {
                let Block::LinkedText { runs } = block else {
                    return None;
                };
                let mut block_patches = Vec::new();
                while let Some((slot, &keep_text)) =
                    pending.next_if(|(slot, _)| slot.block == index)
                {
                    let spans = current.editable_links.get(slot)?;
                    let raw_label = if keep_text {
                        original.get(spans.label.clone())?
                    } else {
                        ""
                    };
                    block_patches
                        .push((spans.element.clone(), Zeroizing::new(raw_label.to_owned())));
                }
                if let Some(block) = remove_link_runs(index, runs, &removed)? {
                    patches.extend(block_patches);
                    expected.push(block);
                } else if structured {
                    let whole = current.layout.as_ref()?.get(i)?;
                    if !whole_plain_link_paragraph(original, whole, &block_patches) {
                        return None;
                    }
                    patches.push((whole.clone(), Zeroizing::new(String::new())));
                } else {
                    patches.extend(block_patches);
                }
            } else {
                let position = u8::try_from(expected.len()).ok()?;
                if let Some(id) = current.inline_blocks.get(&index) {
                    expected_inline_blocks.insert(position, id.clone());
                }
                if let Some(id) = current.location_blocks.get(&index) {
                    expected_location_blocks.insert(position, id.clone());
                }
                expected.push(block);
            }
        }
        if pending.peek().is_some() {
            return None;
        }
        if !additions.is_empty() {
            let at = current
                .append_links_at
                .or(current.structured_link_append_at)?;
            let mut html = Zeroizing::new(String::new());
            for addition in additions {
                html.push_str("<p><a href=\"");
                html.push_str(&escaped_link_address(&addition.address));
                html.push_str("\">");
                html.push_str(&escaped_html(&addition.text));
                html.push_str("</a></p>");
                expected.push(Block::LinkedText {
                    runs: vec![LinkRun {
                        text: addition.text.clone(),
                        address: Some(addition.address.clone()),
                    }],
                });
            }
            patches.push((at..at, html));
        }
        if !(1..=MAX_BLOCKS).contains(&expected.len()) {
            return None;
        }
        patches.sort_unstable_by_key(|(range, _)| range.start);
        if patches
            .windows(2)
            .any(|pair| pair[0].0.end > pair[1].0.start)
        {
            return None;
        }
        let mut result = Zeroizing::new(original.to_owned());
        for (range, replacement) in patches.into_iter().rev() {
            if result.get(range.clone()).is_none() {
                return None;
            }
            result.replace_range(range, &replacement);
        }
        if result.as_bytes() == bytes || result.len() > MAX_REVISED_HTML {
            return None;
        }
        // In particular, removing an address must not reactivate a previously
        // hidden address by freeing part of the global projection budget.
        let reparsed = self.analyze(result.as_bytes())?;
        if reparsed.blocks != expected
            || reparsed.inline_blocks != expected_inline_blocks
            || reparsed.location_blocks != expected_location_blocks
            || (structured && reparsed.layout.is_none())
        {
            return None;
        }
        let summary = if structured {
            bounded_visible_summary(&expected)?
        } else {
            note_summary(&expected).or_else(|| {
                expected
                    .iter()
                    .any(|block| {
                        matches!(
                            block,
                            Block::Image { .. }
                                | Block::Video { .. }
                                | Block::Location { .. }
                                | Block::Attachment { openable: true, .. }
                        )
                    })
                    .then(|| Zeroizing::new(String::new()))
            })?
        };
        Some(RevisedBody {
            bytes: Zeroizing::new(result.as_bytes().to_vec()),
            summary,
        })
    }

    pub(super) fn revise_paragraph_structure(
        &self,
        bytes: &[u8],
        view: &BodyView,
        insertions: &[ParagraphInsertion],
        removals: &[u8],
    ) -> Option<RevisedBody> {
        if !valid_paragraph_structure(insertions, removals)
            || !view.can_insert_paragraphs()
            || view.link_body.is_none()
        {
            return None;
        }
        let current = self.view(bytes)?;
        if &current != view {
            return None;
        }
        let spans = current.layout.as_ref()?;
        let append_at = current.append_links_at?;
        let count = spans.len();
        if count != current.blocks.len()
            || insertions
                .last()
                .is_some_and(|item| usize::from(item.before) > count)
            || removals
                .iter()
                .any(|index| current.removable_paragraphs.binary_search(index).is_err())
        {
            return None;
        }
        let final_count = count
            .checked_sub(removals.len())?
            .checked_add(insertions.len())?;
        if !(1..=MAX_BLOCKS).contains(&final_count) {
            return None;
        }
        let original = std::str::from_utf8(bytes).ok()?;
        let mut expected = Vec::with_capacity(final_count);
        let mut expected_inline = BTreeMap::new();
        let mut expected_locations = BTreeMap::new();
        let mut queued = insertions.iter().peekable();
        let mut patches = Vec::with_capacity(insertions.len() + removals.len());
        for index in 0..=count {
            let old_index = u8::try_from(index).ok()?;
            let mut insertion_html = Zeroizing::new(String::new());
            while let Some(insertion) = queued.next_if(|item| item.before == old_index) {
                let normalized = normalized_paragraph_text(&insertion.text)?;
                insertion_html.push_str("<p>");
                insertion_html.push_str(&escaped_html(&normalized));
                insertion_html.push_str("</p>");
                expected.push(Block::Text {
                    text: normalized.trim().to_owned(),
                });
            }
            let Some(span) = spans.get(index) else {
                if !insertion_html.is_empty() {
                    patches.push((append_at..append_at, insertion_html));
                }
                continue;
            };
            if removals.binary_search(&old_index).is_ok() {
                // Insertions before a removed original anchor still belong
                // at that same raw position. Gap bytes are never consumed.
                patches.push((span.clone(), insertion_html));
                continue;
            }
            if !insertion_html.is_empty() {
                patches.push((span.start..span.start, insertion_html));
            }
            let new_index = u8::try_from(expected.len()).ok()?;
            if let Some(role) = current.inline_blocks.get(&old_index) {
                expected_inline.insert(new_index, role.clone());
            }
            if let Some(role) = current.location_blocks.get(&old_index) {
                expected_locations.insert(new_index, role.clone());
            }
            expected.push(current.blocks.get(index)?.clone());
        }
        if queued.peek().is_some()
            || expected.len() != final_count
            || patches
                .windows(2)
                .any(|pair| pair[0].0.end > pair[1].0.start)
        {
            return None;
        }
        let mut result = Zeroizing::new(original.to_owned());
        for (range, replacement) in patches.into_iter().rev() {
            result.get(range.clone())?;
            result.replace_range(range, &replacement);
        }
        if result.as_bytes() == bytes || result.len() > MAX_REVISED_HTML {
            return None;
        }
        let projected = self.analyze(result.as_bytes())?;
        if !projected.can_insert_paragraphs()
            || projected.blocks != expected
            || projected.inline_blocks != expected_inline
            || projected.location_blocks != expected_locations
            || projected.occupied_ids != current.occupied_ids
        {
            return None;
        }
        let summary = note_summary(&expected).or_else(|| {
            expected
                .iter()
                .any(|block| {
                    matches!(
                        block,
                        Block::Image { .. }
                            | Block::Video { .. }
                            | Block::Location { .. }
                            | Block::Attachment { openable: true, .. }
                    )
                })
                .then(|| Zeroizing::new(String::new()))
        })?;
        Some(RevisedBody {
            bytes: Zeroizing::new(result.as_bytes().to_vec()),
            summary,
        })
    }

    pub(super) fn revise_block_structure(
        &self,
        bytes: &[u8],
        view: &BodyView,
        insertions: &[NoteBlockInsertion],
        removals: &[u8],
    ) -> Option<(RevisedBody, bool)> {
        if !valid_block_structure(insertions, removals) || view.block_body.is_none() {
            return None;
        }
        let current = self.view(bytes)?;
        if &current != view {
            return None;
        }
        let layout = current.block_structure.as_ref()?;
        let count = layout.spans.len();
        if count != current.blocks.len()
            || insertions
                .last()
                .is_some_and(|item| usize::from(item.before) > count)
            || removals
                .iter()
                .any(|index| layout.removable.binary_search(index).is_err())
        {
            return None;
        }
        let final_count = count
            .checked_sub(removals.len())?
            .checked_add(insertions.len())?;
        if !(1..=MAX_BLOCKS).contains(&final_count) {
            return None;
        }

        let mut expected = Vec::with_capacity(final_count);
        let mut expected_inline = BTreeMap::new();
        let mut expected_locations = BTreeMap::new();
        let mut pending = insertions.iter().peekable();
        let mut patches = Vec::with_capacity(insertions.len() + removals.len());
        for index in 0..=count {
            let old_index = u8::try_from(index).ok()?;
            let mut added = Zeroizing::new(String::new());
            while let Some(item) = pending.next_if(|item| item.before == old_index) {
                let (block, html) = item.proposed_block()?;
                added.push_str(&html);
                expected.push(block);
            }
            let Some(span) = layout.spans.get(index) else {
                if !added.is_empty() {
                    patches.push((layout.append_at..layout.append_at, added));
                }
                continue;
            };
            if removals.binary_search(&old_index).is_ok() {
                patches.push((span.clone(), added));
                continue;
            }
            if !added.is_empty() {
                patches.push((span.start..span.start, added));
            }
            let new_index = u8::try_from(expected.len()).ok()?;
            if let Some(id) = current.inline_blocks.get(&old_index) {
                expected_inline.insert(new_index, id.clone());
            }
            if let Some(id) = current.location_blocks.get(&old_index) {
                expected_locations.insert(new_index, id.clone());
            }
            expected.push(current.blocks.get(index)?.clone());
        }
        if pending.peek().is_some()
            || expected.len() != final_count
            || patches
                .windows(2)
                .any(|pair| pair[0].0.end > pair[1].0.start)
        {
            return None;
        }

        let mut result = Zeroizing::new(std::str::from_utf8(bytes).ok()?.to_owned());
        for (range, replacement) in patches.into_iter().rev() {
            result.get(range.clone())?;
            result.replace_range(range, &replacement);
        }
        if result.as_bytes() == bytes || result.len() > MAX_REVISED_HTML {
            return None;
        }
        let projected = self.analyze(result.as_bytes())?;
        let revised_layout = projected.block_structure.as_ref()?;
        if projected.blocks != expected
            || projected.inline_blocks != expected_inline
            || projected.location_blocks != expected_locations
        {
            return None;
        }

        let previous_summary = visible_block_summary(&current.blocks);
        let mut summary = visible_block_summary(&expected);
        let summary_changed = summary != previous_summary;
        if summary.trim().is_empty() {
            let real_content = expected
                .iter()
                .enumerate()
                .any(|(index, block)| match block {
                    Block::Image { .. }
                    | Block::Video { .. }
                    | Block::Location { .. }
                    | Block::Attachment { openable: true, .. } => true,
                    Block::Divider => u8::try_from(index)
                        .is_ok_and(|index| revised_layout.removable.binary_search(&index).is_ok()),
                    _ => false,
                });
            if !real_content {
                return None;
            }
            summary.clear();
        } else {
            if summary.len() > 1024 {
                let end = summary.floor_char_boundary(1024);
                if summary.get(..end)?.trim().is_empty() {
                    let leading = summary.len() - summary.trim_start().len();
                    summary.drain(..leading);
                }
                let end = summary.floor_char_boundary(1024);
                summary.truncate(end);
            }
            if summary_changed && summary.chars().any(invalid_xml_scalar) {
                return None;
            }
        }
        Some((
            RevisedBody {
                bytes: Zeroizing::new(result.as_bytes().to_vec()),
                summary,
            },
            summary_changed,
        ))
    }

    pub(super) fn revise_todo_state(
        &self,
        bytes: &[u8],
        view: &BodyView,
        changes: &[TodoStateChange],
    ) -> Option<Zeroizing<Vec<u8>>> {
        if !valid_todo_changes(changes) || changes.iter().any(|change| change.text.is_some()) {
            return None;
        }
        // The caller also binds the specific account, item and XML revision.
        // Here, reprove that the supplied view belongs to these exact body
        // bytes, and that the attachment roles remain uniquely reconciled.
        let current = self.view(bytes)?;
        if current.todo_body? != view.todo_body?
            || current.todo_offsets != view.todo_offsets
            || current.blocks != view.blocks
            || current.inline_blocks != view.inline_blocks
            || current.location_blocks != view.location_blocks
        {
            return None;
        }
        let mut expected = current.blocks;
        let mut result = Zeroizing::new(bytes.to_vec());
        let mut offsets = BTreeSet::new();
        for change in changes {
            let &offset = current.todo_offsets.get(&change.block)?;
            let Block::Todo { checked, .. } = expected.get_mut(usize::from(change.block))? else {
                return None;
            };
            let end = offset.checked_add(1)?;
            if *checked == change.checked
                || canonical_todo_offset(bytes, offset..end, *checked) != Some(offset)
                || !offsets.insert(offset)
            {
                return None;
            }
            *result.get_mut(offset)? = b'0' + u8::from(change.checked);
            *checked = change.checked;
        }
        let reparsed = self.analyze(&result)?;
        if reparsed.blocks != expected
            || reparsed.todo_offsets != current.todo_offsets
            || reparsed.inline_blocks != current.inline_blocks
            || reparsed.location_blocks != current.location_blocks
        {
            return None;
        }
        Some(result)
    }

    pub(super) fn revise_todos_with_text(
        &self,
        bytes: &[u8],
        view: &BodyView,
        changes: &[TodoStateChange],
    ) -> Option<RevisedBody> {
        if !valid_todo_changes(changes)
            || view.block_body.is_none()
            || view.todo_body != view.block_body
            || !changes.iter().any(|change| change.text.is_some())
        {
            return None;
        }
        let current = self.view(bytes)?;
        if &current != view {
            return None;
        }
        let layout = current.layout.as_ref()?;
        let original = std::str::from_utf8(bytes).ok()?;
        let mut expected = current.blocks;
        let mut patches = Vec::with_capacity(changes.len() * 2);
        let mut changed_label = false;
        for change in changes {
            let &offset = current.todo_offsets.get(&change.block)?;
            let index = usize::from(change.block);
            let Block::Todo { checked, text } = expected.get_mut(index)? else {
                return None;
            };
            let end = offset.checked_add(1)?;
            if canonical_todo_offset(bytes, offset..end, *checked) != Some(offset) {
                return None;
            }
            let checked_changed = *checked != change.checked;
            let label_changed = if let Some(label) = &change.text {
                let range = current.todo_text_ranges.get(&change.block)?;
                if canonical_todo_text_range(original, layout.get(index)?, offset, *checked)
                    .as_ref()
                    != Some(range)
                {
                    return None;
                }
                if text != label {
                    patches.push((range.clone(), escaped_html(label)));
                    text.clone_from(label);
                    changed_label = true;
                    true
                } else {
                    false
                }
            } else {
                false
            };
            if !checked_changed && !label_changed {
                return None;
            }
            if checked_changed {
                let value = if change.checked { "1" } else { "0" };
                patches.push((offset..end, Zeroizing::new(value.to_owned())));
                *checked = change.checked;
            }
        }
        patches.sort_unstable_by_key(|(range, _)| range.start);
        if !changed_label
            || patches
                .windows(2)
                .any(|pair| pair[0].0.end > pair[1].0.start)
        {
            return None;
        }
        let mut result = Zeroizing::new(original.to_owned());
        for (range, value) in patches.into_iter().rev() {
            result.get(range.clone())?;
            result.replace_range(range, &value);
        }
        if result.len() > MAX_REVISED_HTML {
            return None;
        }
        let reparsed = self.analyze(result.as_bytes())?;
        if reparsed.layout.is_none()
            || reparsed.blocks != expected
            || reparsed.inline_blocks != current.inline_blocks
            || reparsed.location_blocks != current.location_blocks
            || reparsed.occupied_ids != current.occupied_ids
            || !reparsed.todo_offsets.keys().eq(current.todo_offsets.keys())
            || !reparsed
                .todo_text_ranges
                .keys()
                .eq(current.todo_text_ranges.keys())
            || !reparsed
                .editable_links
                .keys()
                .eq(current.editable_links.keys())
        {
            return None;
        }
        Some(RevisedBody {
            bytes: Zeroizing::new(result.as_bytes().to_vec()),
            summary: bounded_visible_summary(&expected)?,
        })
    }

    pub(super) fn revise(
        &self,
        bytes: &[u8],
        view: &BodyView,
        replacements: &[TextReplacement],
    ) -> Option<RevisedBody> {
        let structured = view.blocks.iter().any(is_layout_structural);
        if !valid_replacements(replacements)
            || if view.voice_text_only {
                self.voice_text_view(bytes).as_ref() != Some(view)
            } else {
                (structured && view.block_body.is_none())
                    || ((structured
                        || !self.locations.is_empty()
                        || view.blocks.iter().any(is_linked_text))
                        && self.view(bytes).as_ref() != Some(view))
            }
        {
            return None;
        }
        let mut expected = Vec::with_capacity(view.blocks.len());
        let mut expected_locations = BTreeMap::new();
        let mut patches = Vec::with_capacity(replacements.len());
        let mut replacement = replacements.iter().peekable();
        for (index, block) in view.blocks.iter().enumerate() {
            if let Some(change) = replacement.next_if(|r| usize::from(r.block) == index) {
                let value = Zeroizing::new(change.text.replace("\r\n", "\n").replace('\r', "\n"));
                let display = clean(&value, MAX_REPLACEMENTS_BYTES);
                if display != value.trim() || value.chars().any(invalid_xml_scalar) {
                    return None;
                }
                let Block::Text { text: old } = block else {
                    return None;
                };
                if *old == display || ((structured || view.voice_text_only) && display.is_empty()) {
                    return None;
                }
                patches.push((
                    view.editable.get(&change.block)?.clone(),
                    escaped_html(&value),
                ));
                if !display.is_empty() {
                    expected.push(Block::Text { text: display });
                }
            } else {
                if let Some(role) = view.location_blocks.get(&u8::try_from(index).ok()?) {
                    expected_locations.insert(u8::try_from(expected.len()).ok()?, role.clone());
                }
                expected.push(block.clone());
            }
        }
        if replacement.peek().is_some()
            || patches.len() != replacements.len()
            || patches
                .windows(2)
                .any(|pair| pair[0].0.end > pair[1].0.start)
        {
            return None;
        }
        let mut result = Zeroizing::new(std::str::from_utf8(bytes).ok()?.to_owned());
        for (range, value) in patches.into_iter().rev() {
            if !result.is_char_boundary(range.start) || !result.is_char_boundary(range.end) {
                return None;
            }
            result.replace_range(range, &value);
        }
        if result.len() > MAX_REVISED_HTML {
            return None;
        }
        let reparsed = self.analyze(result.as_bytes())?;
        if reparsed.blocks != expected
            || reparsed.location_blocks != expected_locations
            || ((structured || view.voice_text_only)
                && (reparsed.layout.is_none()
                    || reparsed.inline_blocks != view.inline_blocks
                    || replacements
                        .iter()
                        .any(|change| !reparsed.editable.contains_key(&change.block))))
        {
            return None;
        }
        let summary = if structured {
            bounded_visible_summary(&expected)?
        } else {
            note_summary(&expected)?
        };
        Some(RevisedBody {
            bytes: Zeroizing::new(result.as_bytes().to_vec()),
            summary,
        })
    }

    pub(super) fn relayout(
        &self,
        bytes: &[u8],
        view: &BodyView,
        slots: &[LayoutSlot],
    ) -> Option<RevisedLayout> {
        if !(1..=MAX_BLOCKS).contains(&slots.len())
            || (slots.len() == view.blocks.len()
                && slots.iter().enumerate().all(
                    |(i, slot)| matches!(slot, LayoutSlot::Keep(old) if usize::from(*old) == i),
                ))
        {
            return None;
        }
        let contains_new_location = slots
            .iter()
            .any(|slot| matches!(slot, LayoutSlot::NewLocation(_)));
        let contains_structural = view.blocks.iter().any(is_layout_structural);
        // The structural proof includes the authenticated source's SHA-256
        // in block_body. A view from a different body cannot supply spans.
        if (contains_structural && view.block_body.is_none())
            || ((!self.locations.is_empty()
                || contains_new_location
                || contains_structural
                || view.blocks.iter().any(is_linked_text))
                && self.view(bytes).as_ref() != Some(view))
        {
            return None;
        }
        let old_spans = view.layout.as_ref()?;
        let start = old_spans.first()?.start;
        let end = old_spans.last()?.end;
        let anchor_indices = view
            .blocks
            .iter()
            .enumerate()
            .filter_map(|(i, block)| {
                (matches!(block, Block::Text { .. } | Block::LinkedText { .. })
                    || is_layout_structural(block))
                .then_some(i)
            })
            .collect::<Vec<_>>();
        let mut requested_anchors = Vec::with_capacity(anchor_indices.len());
        let mut seen = BTreeSet::new();
        let mut proposed = BTreeMap::new();
        // Reparse with projected data only. A newly added PDF does not get
        // an actual locator or resource here; only its receipt can supply it.
        let mut proposed_inline = BTreeMap::new();
        let mut expected_inline_blocks = BTreeMap::new();
        let mut expected_location_blocks = BTreeMap::new();
        let mut result =
            Zeroizing::new(String::from(std::str::from_utf8(bytes.get(..start)?).ok()?));
        let mut blocks = Vec::with_capacity(slots.len());
        let mut media = Vec::new();
        let mut next_id = 1;
        let mut new_object = |type_number, result: &mut String| {
            let html_id = loop {
                let id = format!("WeNote_{next_id}");
                next_id += 1;
                if !view.occupied_ids.contains(&id)
                    && !self.assets.contains_key(&id)
                    && !self.inline.contains_key(&id)
                    && !self.locations.contains_key(&id)
                {
                    break id;
                }
            };
            result.push_str(&format!(
                "<object data-type=\"{type_number}\" id=\"{html_id}\" name=\"{html_id}\" class=\"item item-\"></object>"
            ));
            html_id
        };
        for (position, slot) in slots.iter().enumerate() {
            // Positions for the visual preview API count image/video only;
            // the manifest and block indices count all content in HTML order.
            let visual_position = u8::try_from(proposed.len() + 1).ok()?;
            let visual_block = |kind| match kind {
                Kind::Image => Block::Image {
                    position: visual_position,
                },
                Kind::Video => Block::Video {
                    position: visual_position,
                },
            };
            let (asset, block) = match slot {
                LayoutSlot::Keep(index) => {
                    let i = usize::from(*index);
                    if !seen.insert(i) {
                        return None;
                    }
                    let span = old_spans.get(i)?;
                    let span_end = old_spans.get(i + 1).map_or(span.end, |next| next.start);
                    result.push_str(std::str::from_utf8(bytes.get(span.start..span_end)?).ok()?);
                    let old = view.blocks.get(i)?;
                    match old {
                        Block::Text { .. }
                        | Block::LinkedText { .. }
                        | Block::Todo { .. }
                        | Block::Divider => {
                            requested_anchors.push(i);
                            blocks.push(old.clone());
                            continue;
                        }
                        Block::Location { .. } => {
                            let id = view.location_blocks.get(index)?;
                            let location = self.locations.get(id)?.clone();
                            (
                                LayoutAsset::Existing(id.clone()),
                                Block::Location { location },
                            )
                        }
                        Block::Image { position } | Block::Video { position } => {
                            let (id, &(kind, _)) =
                                self.assets.iter().find(|(_, (_, slot))| slot == position)?;
                            (LayoutAsset::Existing(id.clone()), visual_block(kind))
                        }
                        Block::Attachment { .. } => {
                            let id = view.inline_blocks.get(index)?;
                            let inline = self.inline.get(id)?;
                            if !inline.editable_pdf {
                                return None;
                            }
                            (LayoutAsset::Existing(id.clone()), inline.block())
                        }
                    }
                }
                LayoutSlot::New(kind) => {
                    let (read_kind, type_number) = match kind {
                        MixedNoteMediaKind::Image => (Kind::Image, 2),
                        MixedNoteMediaKind::Video => (Kind::Video, 4),
                        MixedNoteMediaKind::File => return None,
                    };
                    (
                        LayoutAsset::New(MixedNoteMediaRef {
                            block_index: position,
                            html_id: new_object(type_number, &mut result),
                            kind: *kind,
                        }),
                        visual_block(read_kind),
                    )
                }
                LayoutSlot::NewPdf { title, byte_count } => {
                    if !valid_favorite_pdf_name(title)
                        || !(256..=MAX_FILE as u32).contains(byte_count)
                    {
                        return None;
                    }
                    (
                        LayoutAsset::New(MixedNoteMediaRef {
                            block_index: position,
                            html_id: new_object(8, &mut result),
                            kind: MixedNoteMediaKind::File,
                        }),
                        Block::Attachment {
                            attachment_type: InlineKind::File,
                            title: title.clone(),
                            format: Some("pdf".into()),
                            byte_count: Some(*byte_count),
                            openable: true,
                        },
                    )
                }
                LayoutSlot::NewLocation(location) => (
                    LayoutAsset::NewLocation {
                        block_index: position,
                        html_id: new_object(6, &mut result),
                    },
                    Block::Location {
                        location: location.clone(),
                    },
                ),
            };
            let id = match &asset {
                LayoutAsset::Existing(id) => id.clone(),
                LayoutAsset::New(reference) => reference.html_id.clone(),
                LayoutAsset::NewLocation { html_id, .. } => html_id.clone(),
            };
            let visual_kind = match &block {
                Block::Image { .. } => Some(Kind::Image),
                Block::Video { .. } => Some(Kind::Video),
                Block::Attachment { .. } | Block::Location { .. } => None,
                Block::Text { .. }
                | Block::LinkedText { .. }
                | Block::Todo { .. }
                | Block::Divider => return None,
            };
            if let Some(kind) = visual_kind {
                if proposed.insert(id, (kind, visual_position)).is_some() {
                    return None;
                }
            } else {
                let offsets = if matches!(&block, Block::Location { .. }) {
                    &mut expected_location_blocks
                } else {
                    &mut expected_inline_blocks
                };
                offsets.insert(u8::try_from(position).ok()?, id.clone());
                if proposed_inline.insert(id, block.clone()).is_some() {
                    return None;
                }
            }
            media.push(asset);
            blocks.push(block);
        }
        result.push_str(std::str::from_utf8(bytes.get(end..)?).ok()?);
        if requested_anchors != anchor_indices
            || result.len() > MAX_REVISED_HTML
            || result.as_bytes() == bytes
        {
            return None;
        }
        let reparsed = Self::analyze_with_assets(result.as_bytes(), &proposed, &proposed_inline)?;
        if reparsed.blocks != blocks
            || reparsed.inline_blocks != expected_inline_blocks
            || reparsed.location_blocks != expected_location_blocks
        {
            return None;
        }
        let summary = note_summary(&blocks).unwrap_or_else(|| Zeroizing::new(String::new()));
        Some(RevisedLayout {
            body: RevisedBody {
                bytes: Zeroizing::new(result.as_bytes().to_vec()),
                summary,
            },
            media,
        })
    }
}

fn body_end(
    body: Node<'_, '_>,
    prefix: usize,
    original: &str,
    translate: &impl Fn(Range<usize>) -> Option<Range<usize>>,
) -> Option<usize> {
    if prefix != 0 {
        // An XML-checked fragment has no literal closing body tag.
        return Some(original.trim_end().len());
    }
    const OPEN: &str = "<body>";
    const CLOSE: &str = "</body>";
    let range = body.range();
    let head = translate(range.start..range.start.checked_add(OPEN.len())?)?;
    let tail = translate(range.end.checked_sub(CLOSE.len())?..range.end)?;
    (original.get(head)? == OPEN && original.get(tail.clone())? == CLOSE).then_some(tail.start)
}

fn canonical_paragraph_range(source: &str, whole: &Range<usize>, inner: &Range<usize>) -> bool {
    whole.start.checked_add("<p>".len()) == Some(inner.start)
        && whole.end.checked_sub("</p>".len()) == Some(inner.end)
        && source.get(whole.start..inner.start) == Some("<p>")
        && source.get(inner.end..whole.end) == Some("</p>")
}

fn ordinary_block_contains_link(source: &str, whole: &Range<usize>, anchor: &Range<usize>) -> bool {
    let Some(raw) = source.get(whole.clone()) else {
        return false;
    };
    [("<p>", "</p>"), ("<div>", "</div>")]
        .iter()
        .any(|(open, close)| {
            raw.starts_with(open)
                && raw.ends_with(close)
                && anchor.start >= whole.start + open.len()
                && anchor.end <= whole.end - close.len()
        })
}

fn whole_plain_link_paragraph(
    source: &str,
    whole: &Range<usize>,
    removed: &[(Range<usize>, Zeroizing<String>)],
) -> bool {
    // Dropping only the anchors can leave an inert paragraph, which is not
    // representable in a rich layout. Drop the wrapper only when it contains
    // no other raw data: comments, styling, entities and breaks are retained
    // by refusing the operation, never by silently erasing the wrapper.
    let Some(raw) = source.get(whole.clone()) else {
        return false;
    };
    if removed.is_empty() || !raw.starts_with("<p>") || !raw.ends_with("</p>") {
        return false;
    }
    let start = whole.start + "<p>".len();
    let end = whole.end - "</p>".len();
    let space = |range| {
        source.get(range).is_some_and(|gap: &str| {
            gap.bytes()
                .all(|byte| matches!(byte, b' ' | b'\t' | b'\r' | b'\n'))
        })
    };
    let mut cursor = start;
    for (range, after) in removed {
        if !after.is_empty() || range.end > end || !space(cursor..range.start) {
            return false;
        }
        cursor = range.end;
    }
    space(cursor..end)
}

fn removable_note_block(node: Node<'_, '_>, raw: &str, block: &Block) -> bool {
    if raw.contains("<!--") {
        return false;
    }
    match block {
        Block::Text { .. } => {
            raw.starts_with("<p>")
                && raw.ends_with("</p>")
                && node.children().all(|child| {
                    child.is_text()
                        || (child.has_tag_name("br")
                            && child.tag_name().namespace().is_none()
                            && child.attributes().len() == 0
                            && !child.has_children())
                })
        }
        Block::Todo { text, checked } => {
            let open = if *checked {
                "<wn-todo checked=\"1\">"
            } else {
                "<wn-todo checked=\"0\">"
            };
            raw.strip_prefix(open)
                .and_then(|label| label.strip_suffix("</wn-todo>"))
                .is_some_and(|label| !label.contains('<'))
                && valid_new_todo_text(text)
                && node.children().all(|child| child.is_text())
        }
        Block::Divider => raw == "<hr/>",
        _ => false,
    }
}

fn invalid_xml_scalar(ch: char) -> bool {
    !matches!(ch, '\t' | '\n' | '\u{20}'..='\u{d7ff}' | '\u{e000}'..='\u{fffd}' | '\u{10000}'..='\u{10ffff}')
}

fn escaped_html(text: &str) -> Zeroizing<String> {
    let mut escaped = Zeroizing::new(String::with_capacity(text.len()));
    for ch in text.chars() {
        match ch {
            '&' => escaped.push_str("&amp;"),
            '<' => escaped.push_str("&lt;"),
            '>' => escaped.push_str("&gt;"),
            '\n' => escaped.push_str("<br/>"),
            ch => escaped.push(ch),
        }
    }
    escaped
}

fn escaped_link_address(address: &str) -> Zeroizing<String> {
    let mut escaped = Zeroizing::new(String::with_capacity(address.len()));
    for ch in address.chars() {
        match ch {
            '&' => escaped.push_str("&amp;"),
            '<' => escaped.push_str("&lt;"),
            '>' => escaped.push_str("&gt;"),
            '"' => escaped.push_str("&quot;"),
            '\'' => escaped.push_str("&#39;"),
            ch => escaped.push(ch),
        }
    }
    escaped
}

fn valid_editable_link_label(text: &str) -> bool {
    (1..=MAX_LINK_LABEL).contains(&text.len())
        && !text.trim().is_empty()
        && !text.chars().any(|ch| {
            invalid_xml_scalar(ch)
                || ch.is_control()
                || matches!(
                    ch,
                    '\u{061c}'
                        | '\u{200b}'
                        | '\u{200e}'
                        | '\u{200f}'
                        | '\u{2028}'..='\u{202e}'
                        | '\u{2066}'..='\u{206f}'
                        | '\u{feff}'
                )
        })
}

fn valid_editable_link_address(address: &str) -> bool {
    if !(1..=MAX_LINK_ADDRESS).contains(&address.len()) || favorite_web_address(address).is_err() {
        return false;
    }
    let Some((_, target)) = address.split_once("://") else {
        return false;
    };
    let authority = target.split(['/', '?', '#']).next().unwrap_or_default();
    // Align mutation admission with the stricter external-address review.
    // Encoded authority and an empty/zero port are never editable.
    !authority.contains('%')
        && !authority.ends_with(':')
        && !address.chars().any(|ch| {
            matches!(
                ch,
                '\u{00ad}'
                    | '\u{0600}'..='\u{0605}'
                    | '\u{06dd}'
                    | '\u{070f}'
                    | '\u{0890}'..='\u{0891}'
                    | '\u{08e2}'
                    | '\u{180e}'
                    | '\u{200b}'..='\u{200f}'
                    | '\u{2060}'..='\u{206f}'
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
        })
        && wechat_protocol::media::validate_shared_link_url(address)
            .is_ok_and(|url| url.port() != Some(0))
}

fn note_summary(blocks: &[Block]) -> Option<Zeroizing<String>> {
    let mut result = Zeroizing::new(String::new());
    for block in blocks {
        if !matches!(block, Block::Text { .. } | Block::LinkedText { .. }) {
            continue;
        }
        if !result.is_empty() {
            result.push('\n');
        }
        match block {
            Block::Text { text } => result.push_str(text),
            Block::LinkedText { runs } => {
                for run in runs {
                    result.push_str(&run.text);
                }
            }
            _ => unreachable!(),
        }
        if result.len() > 1024 {
            let boundary = (0..=1024).rev().find(|&n| result.is_char_boundary(n))?;
            result.truncate(boundary);
            break;
        }
    }
    (!result.trim().is_empty()).then_some(result)
}

fn visible_block_summary(blocks: &[Block]) -> Zeroizing<String> {
    let mut result = Zeroizing::new(String::new());
    for block in blocks {
        match block {
            Block::Text { text } | Block::Todo { text, .. } if !text.trim().is_empty() => {
                if !result.is_empty() {
                    result.push('\n');
                }
                result.push_str(text);
            }
            Block::LinkedText { runs } => {
                if !result.is_empty() {
                    result.push('\n');
                }
                for run in runs {
                    result.push_str(&run.text);
                }
            }
            _ => {}
        }
    }
    if result.contains('\r') {
        return Zeroizing::new(result.replace("\r\n", "\n").replace('\r', "\n"));
    }
    result
}

fn bounded_visible_summary(blocks: &[Block]) -> Option<Zeroizing<String>> {
    let mut summary = visible_block_summary(blocks);
    let end = summary.floor_char_boundary(MAX_TEXT_SUMMARY);
    summary.truncate(end);
    (!summary.trim().is_empty() && !summary.chars().any(invalid_xml_scalar)).then_some(summary)
}

fn is_linked_text(block: &Block) -> bool {
    matches!(block, Block::LinkedText { .. })
}

fn is_layout_structural(block: &Block) -> bool {
    matches!(block, Block::Todo { .. } | Block::Divider)
}

fn remove_link_runs(
    block: u8,
    runs: Vec<LinkRun>,
    removed: &BTreeMap<NoteLinkSlot, bool>,
) -> Option<Option<Block>> {
    let mut remaining = Vec::<LinkRun>::with_capacity(runs.len());
    for (i, mut run) in runs.into_iter().enumerate() {
        let slot = NoteLinkSlot {
            block,
            run: u8::try_from(i).ok()?,
        };
        if let Some(keep_text) = removed.get(&slot) {
            run.address.take()?;
            if !*keep_text {
                continue;
            }
        }
        if run.address.is_none() {
            if let Some(previous) = remaining.last_mut().filter(|prev| prev.address.is_none()) {
                previous.text.push_str(&run.text);
                continue;
            }
        }
        remaining.push(run);
    }
    // Only newly exposed *plain* edge whitespace is an expected change.
    // Never silently trim an unaffected linked label.
    if let Some(first) = remaining.first_mut().filter(|run| run.address.is_none()) {
        let start = first.text.len() - first.text.trim_start().len();
        drop(first.text.drain(..start));
    }
    if let Some(last) = remaining.last_mut().filter(|run| run.address.is_none()) {
        last.text.truncate(last.text.trim_end().len());
    }
    remaining.retain(|run| !run.text.is_empty());
    if remaining.iter().any(|run| run.address.is_some()) {
        Some(Some(Block::LinkedText { runs: remaining }))
    } else {
        Some(
            remaining
                .into_iter()
                .next()
                .map(|run| Block::Text { text: run.text }),
        )
    }
}

pub(super) async fn download(
    route: &FavoriteReadRoute,
    source: &Source,
    current: &impl Fn() -> bool,
) -> Result<Zeroizing<Vec<u8>>> {
    let mut bytes = Zeroizing::new(Vec::with_capacity(source.resource.len));
    download_resource(route, &source.resource, 10001, &mut *bytes, current, 12).await?;
    Ok(bytes)
}

pub(super) async fn download_original(
    route: &FavoriteReadRoute,
    original: &Original,
    sink: &mut impl AsyncDownloadSink,
    current: &impl Fn() -> bool,
) -> Result<()> {
    download_resource(
        route,
        &original.resource,
        original.format.filetype(),
        sink,
        current,
        45,
    )
    .await
}

pub(super) async fn download_inline_original(
    route: &FavoriteReadRoute,
    original: &InlineOriginal<'_>,
    sink: &mut impl AsyncDownloadSink,
    current: &impl Fn() -> bool,
) -> Result<()> {
    download_resource(route, original.resource, 10001, sink, current, 45).await
}

async fn download_resource(
    route: &FavoriteReadRoute,
    source: &Resource,
    filetype: u32,
    sink: &mut impl AsyncDownloadSink,
    current: &impl Fn() -> bool,
    deadline: u64,
) -> Result<()> {
    ensure!(
        route.filetype() == filetype,
        "Wrong Favorite original route"
    );
    note_upload::scoped_timeout(current, std::time::Duration::from_secs(deadline), async {
        let (ip, mut tls) = note_upload::connect_http_read(route).await?;
        let operation = note_upload::Operation::Download(route);
        let task_id = u64::from_ne_bytes(crypto::random::<8>()?).max(1);
        let filekey = note_upload::lower_md5(
            format!("{}{}_data", source.data_id, source.md5_wire).as_bytes(),
        );
        read_pipeline(&mut tls, ip, source, sink, current, |window| {
            let fields = request(source, filetype, task_id, &filekey, window);
            note_upload::pack_for_route(operation, fields)
        })
        .await
    })
    .await
}

async fn read_pipeline(
    connection: &mut (impl AsyncRead + AsyncWrite + Unpin),
    ip: std::net::Ipv4Addr,
    source: &Resource,
    sink: &mut impl AsyncDownloadSink,
    current: &impl Fn() -> bool,
    request: impl Fn(&PipelineWindow) -> Result<Zeroizing<Vec<u8>>>,
) -> Result<()> {
    let mut verifier = FavoriteStreamIntegrity::new(&source.key, source.len, source.md5)?;
    let total = verifier.ciphertext_len();
    let mut plain = Zeroizing::new(vec![0; total.min(HTTP_RANGE) + 16]);
    let mut start = 0;
    let mut width = HTTP_RANGE;
    for _ in 0..=1 + total / MIN_HTTP_RANGE {
        ensure!(current(), "Favorite note read scope ended");
        if start == total {
            break;
        }
        // A fresh native task requests the default first unit before learning
        // the server's exact extent. Its last returned byte is still bounded.
        let preferred_end = if start == 0 {
            HTTP_RANGE - 1
        } else {
            (start + width).min(total) - 1
        };
        let window = PipelineWindow {
            sequence: note_upload::next_sequence()?,
            start,
            requested_end: preferred_end,
            end: preferred_end.min(total - 1),
            total,
        };
        let request = request(&window)?;
        let reply_limit = window.end - start + 1 + MAX_METADATA;
        let reply = note_upload::exchange_storage_read(
            connection,
            ip,
            window.sequence,
            &request,
            reply_limit,
            current,
        )
        .await?;
        ensure!(current(), "Favorite note read scope ended");
        let fields = unpack_cdn(&reply)?;
        let (payload, next_width) = pipeline_data(source, &fields, &window)?;
        let count = verifier.push(payload, &mut plain)?;
        if count > 0 {
            sink.write_all(&plain[..count]).await?;
        }
        width = next_width.unwrap_or(width);
        start += payload.len();
    }
    let tail = verifier.finish(&mut plain)?;
    ensure!(current(), "Favorite note read scope ended");
    if tail > 0 {
        sink.write_all(&plain[..tail]).await?;
    }
    sink.flush().await
}

struct PipelineWindow {
    sequence: u32,
    start: usize,
    requested_end: usize,
    end: usize,
    total: usize,
}

const MIN_HTTP_RANGE: usize = 64 * 1024;

fn pipeline_data<'a>(
    source: &Resource,
    fields: &'a CdnFields,
    window: &PipelineWindow,
) -> Result<(&'a [u8], Option<usize>)> {
    let field = |key| fields.get(key).map(Vec::as_slice);
    let seq = window.sequence.to_string();
    ensure!(
        field("retcode") == Some(b"0") && field("seq") == Some(seq.as_bytes()),
        "Unacknowledged Favorite HTTP range"
    );
    let number = |key| -> Result<Option<usize>> {
        field(key)
            .map(|value| {
                let raw = std::str::from_utf8(value)?;
                ensure!(
                    (1..=12).contains(&raw.len()),
                    "Invalid Favorite HTTP range field"
                );
                let result: usize = raw.parse()?;
                ensure!(
                    result.to_string() == raw,
                    "Invalid Favorite HTTP range integer"
                );
                Ok(result)
            })
            .transpose()
    };
    let start =
        number("rangestart")?.ok_or_else(|| anyhow::anyhow!("Favorite range start absent"))?;
    let end = number("rangeend")?.ok_or_else(|| anyhow::anyhow!("Favorite range end absent"))?;
    let payload = field("filedata").ok_or_else(|| anyhow::anyhow!("Favorite HTTP data absent"))?;
    let width = number("bitsize")?.filter(|&v| v > 0);
    ensure!(
        width.is_none_or(|n| (MIN_HTTP_RANGE..=HTTP_RANGE).contains(&n) && n % 16 == 0),
        "Unsupported Favorite HTTP block size"
    );
    let resized_end = width.map(|n| (window.start + n).min(window.total) - 1);
    ensure!(
        number("totalsize")? == Some(window.total)
            && start == window.start
            && (start..=window.end).contains(&end)
            && (end == window.end || resized_end == Some(end))
            && payload.len() == end - start + 1
            && !payload.is_empty(),
        "Favorite HTTP range does not match request"
    );
    ensure!(
        number("rawsize")?.is_none_or(|v| v == source.len)
            && number("rawfilesize")?.is_none_or(|v| v == source.len)
            && field("rawfilemd5")
                .is_none_or(|v| v.eq_ignore_ascii_case(source.md5_wire.as_bytes()))
            && field("fileid").is_none_or(|v| v == source.locator.as_bytes()),
        "Favorite HTTP content does not match declaration"
    );
    for control in [
        "isretry",
        "retrysec",
        "isoverload",
        "isgetcdn",
        "retrans",
        "droprateflag",
        "substituteftype",
        "istrans",
        "rsppicformat",
    ] {
        ensure!(
            field(control).is_none_or(|v| v == b"0"),
            "Unsupported Favorite HTTP storage control"
        );
    }
    Ok((payload, width))
}

fn request(
    source: &Resource,
    filetype: u32,
    task_id: u64,
    filekey: &str,
    window: &PipelineWindow,
) -> CdnFields {
    [
        ("seq", window.sequence.to_string()),
        ("filetype", filetype.to_string()),
        ("apptype", "10".into()),
        ("filekey", filekey.to_owned()),
        ("taskid", task_id.to_string()),
        ("wxchattype", "0".into()),
        ("fileid", source.locator.as_str().to_owned()),
        ("rangestart", window.start.to_string()),
        ("rangeend", window.requested_end.to_string()),
    ]
    .into_iter()
    .map(|(key, value)| (key.to_owned(), value.into_bytes()))
    .collect()
}

// Legacy HTML uses bare <br> and <meta> (and named space entities). Normalize
// just the admitted HTML constructs before using a bounded XML parser. It is
// never executed or sent to a web view. No DTD or custom entities are accepted.
struct Normalized {
    html: Zeroizing<String>,
    original_base: usize,
    adjustments: Vec<(Range<usize>, Range<usize>)>,
}

impl Normalized {
    fn original(&self, normalized: Range<usize>) -> Option<Range<usize>> {
        // An inline comment is not part of the editable text. Do not erase it
        // (including a zero-width normalization exactly at a span edge).
        if self.adjustments.iter().any(|(projected, source)| {
            projected.is_empty()
                && !source.is_empty()
                && (normalized.start..=normalized.end).contains(&projected.start)
        }) {
            return None;
        }
        let bound = |at: usize| -> Option<usize> {
            let (mut translated, mut source) = (0, 0);
            for (projected, raw) in &self.adjustments {
                if at <= projected.start {
                    break;
                }
                if at < projected.end {
                    return None;
                }
                translated = projected.end;
                source = raw.end;
            }
            Some(self.original_base + source + at.checked_sub(translated)?)
        };
        Some(bound(normalized.start)?..bound(normalized.end)?)
    }
}

const TODO_OPEN: &str = "<wn-todo checked=\"";
const TODO_OPEN_END: &str = "\">";
const TODO_CLOSE: &str = "</wn-todo>";

fn canonical_todo_offset(raw: &[u8], value: Range<usize>, checked: bool) -> Option<usize> {
    let start = value.start.checked_sub(TODO_OPEN.len())?;
    let end = value.end.checked_add(TODO_OPEN_END.len())?;
    if raw.get(start..value.start)? != TODO_OPEN.as_bytes()
        || raw.get(value.clone())? != [b'0' + u8::from(checked)]
        || raw.get(value.end..end)? != TODO_OPEN_END.as_bytes()
    {
        return None;
    }
    Some(value.start)
}

fn canonical_todo_text_range(
    raw: &str,
    whole: &Range<usize>,
    offset: usize,
    checked: bool,
) -> Option<Range<usize>> {
    let value_end = offset.checked_add(1)?;
    if offset.checked_sub(TODO_OPEN.len())? != whole.start
        || canonical_todo_offset(raw.as_bytes(), offset..value_end, checked) != Some(offset)
    {
        return None;
    }
    let start = value_end.checked_add(TODO_OPEN_END.len())?;
    let end = whole.end.checked_sub(TODO_CLOSE.len())?;
    let label = raw.get(start..end)?;
    (raw.get(end..whole.end)? == TODO_CLOSE && !label.contains('<')).then_some(start..end)
}

fn canonical_link_spans(original: &str, node: Range<usize>) -> Option<LinkSpans> {
    const OPEN: &str = "<a href=\"";
    const MIDDLE: &str = "\">";
    const CLOSE: &str = "</a>";
    let (address, label) = original
        .get(node.clone())?
        .strip_prefix(OPEN)?
        .strip_suffix(CLOSE)?
        .split_once(MIDDLE)?;
    if address.contains(['"', '<']) || label.contains('<') {
        return None;
    }
    let start = node.start + OPEN.len();
    let address = start..start + address.len();
    let label = address.end + MIDDLE.len()..node.end - CLOSE.len();
    Some(LinkSpans {
        element: node,
        address,
        label,
    })
}

fn normalize(raw: &str, original_base: usize) -> Option<Normalized> {
    const DOCTYPE: &str = "<!doctype html>";
    let remaining = if raw
        .get(..DOCTYPE.len())
        .is_some_and(|s| s.eq_ignore_ascii_case(DOCTYPE))
    {
        raw[DOCTYPE.len()..].trim_start()
    } else {
        raw
    };
    let original_base = original_base + raw.len() - remaining.len();
    let raw = remaining;
    let mut output = Zeroizing::new(String::with_capacity(raw.len()));
    let mut adjustments = Vec::new();
    let mut cursor = 0;
    while let Some(next) = raw[cursor..].find(['<', '&']) {
        let next = cursor + next;
        output.push_str(&raw[cursor..next]);
        let rest = &raw[next..];
        if rest.starts_with('&') {
            let replacement = [
                ("&nbsp;", "&#160;"),
                ("&ensp;", "&#8194;"),
                ("&emsp;", "&#8195;"),
                ("&thinsp;", "&#8201;"),
                ("&bull;", "&#8226;"),
            ]
            .into_iter()
            .find(|(named, _)| rest.starts_with(named));
            if let Some((named, numeric)) = replacement {
                let wrote = output.len();
                output.push_str(numeric);
                cursor = next + named.len();
                adjustments.push((wrote..output.len(), next..cursor));
            } else {
                output.push('&');
                cursor = next + 1;
            }
            continue;
        }
        if let Some(comment) = rest.strip_prefix("<!--") {
            cursor = next + 4 + comment.find("-->")? + 3;
            adjustments.push((output.len()..output.len(), next..cursor));
            continue;
        }
        if rest.starts_with("<!") || rest.starts_with("<?") {
            return None;
        }
        let end = tag_end(rest)?;
        let tag = &rest[..end];
        let name = tag[1..]
            .split(|c: char| c.is_ascii_whitespace() || c == '/')
            .next()?;
        output.push_str(tag);
        if matches!(name, "br" | "meta" | "hr") && !tag.ends_with('/') {
            let at = output.len();
            output.push('/');
            adjustments.push((at..output.len(), next + end..next + end));
        }
        output.push('>');
        cursor = next + end + 1;
        if output.len() > MAX_DOCUMENT * 2 {
            return None;
        }
    }
    output.push_str(&raw[cursor..]);
    (output.len() <= MAX_DOCUMENT * 2).then_some(Normalized {
        html: output,
        original_base,
        adjustments,
    })
}

fn tag_end(tag: &str) -> Option<usize> {
    let mut quote = None;
    for (index, b) in tag.bytes().enumerate().skip(1) {
        match (quote, b) {
            (Some(q), b) if b == q => quote = None,
            (None, b'\'' | b'"') => quote = Some(b),
            (None, b'>') => return Some(index),
            (None, b'<') => return None,
            _ => {}
        }
    }
    None
}

struct ProjectedLink {
    label: Range<usize>,
    address: String,
    editable_node: Option<Range<usize>>,
}

struct Projection<'a> {
    blocks: Vec<Block>,
    pending: String,
    links: Vec<ProjectedLink>,
    remaining_links: usize,
    remaining_link_bytes: usize,
    seen: BTreeSet<u8>,
    assets: &'a BTreeMap<String, (Kind, u8)>,
    inline: &'a BTreeMap<String, Block>,
    seen_inline: BTreeSet<String>,
    inline_blocks: BTreeMap<u8, String>,
    location_blocks: BTreeMap<u8, String>,
    total_text: usize,
    editable: Vec<(u8, Range<usize>)>,
    editable_links: Vec<(NoteLinkSlot, Range<usize>)>,
    todo_values: Vec<(u8, Range<usize>, bool)>,
    parsed: &'a str,
}

impl Projection<'_> {
    fn walk(&mut self, node: Node<'_, '_>, depth: usize) -> Option<()> {
        if depth > 64 {
            return None;
        }
        if let Some(text) = node.text().filter(|_| node.is_text()) {
            self.pending.push_str(text);
            return (self.pending.len() <= MAX_TEXT).then_some(());
        }
        if !node.is_element() {
            return Some(());
        }
        if node.tag_name().namespace().is_some() {
            return None;
        }
        let tag = node.tag_name().name();
        match tag {
            "object" => return self.object(node),
            "wn-todo" => return self.todo(node),
            "a" if self.anchor(node, depth).is_some() => return Some(()),
            "br" => {
                self.pending.push('\n');
                return Some(());
            }
            "hr" => {
                if node.attributes().len() != 0
                    || node.has_children()
                    || !plain_rich_ancestors(node)
                {
                    return None;
                }
                self.flush()?;
                return self.push(Block::Divider);
            }
            _ => {}
        }
        let boundary = matches!(
            tag,
            "p" | "div"
                | "ul"
                | "ol"
                | "li"
                | "pre"
                | "blockquote"
                | "h1"
                | "h2"
                | "h3"
                | "h4"
                | "h5"
                | "h6"
        );
        if !boundary
            && !matches!(
                tag,
                "span"
                    | "a"
                    | "b"
                    | "i"
                    | "strong"
                    | "em"
                    | "u"
                    | "s"
                    | "del"
                    | "font"
                    | "sub"
                    | "sup"
            )
        {
            return None;
        }
        if boundary {
            self.flush()?;
        }
        let start = self.blocks.len();
        for child in node.children() {
            self.walk(child, depth + 1)?;
        }
        if boundary {
            self.flush()?;
        }
        if matches!(tag, "p" | "div")
            && node.attributes().len() == 0
            && self.blocks.len() == start + 1
            && matches!(self.blocks[start], Block::Text { .. })
            && node.children().all(|child| {
                child.is_text()
                    || (child.has_tag_name("br")
                        && child.attributes().len() == 0
                        && !child.has_children())
            })
        {
            let outer = node.range();
            let original = self.parsed.get(outer.clone())?;
            let content = tag_end(original)? + 1;
            let close = original.rfind("</")?;
            if content <= close {
                self.editable.push((
                    u8::try_from(start).ok()?,
                    outer.start + content..outer.start + close,
                ));
            }
        }
        Some(())
    }

    fn anchor(&mut self, node: Node<'_, '_>, depth: usize) -> Option<()> {
        // The saved form has an unqualified href. The native interchange
        // writer can also add a group; it has no meaning to this projection.
        // Other attrs (including a second namespaced href) keep the label inert.
        if !node.attributes().all(|attribute| {
            attribute.namespace().is_none() && matches!(attribute.name(), "href" | "wn-link-group")
        }) {
            return None;
        }
        let href = node
            .attributes()
            .find(|attr| attr.name() == "href")?
            .value();
        if self.remaining_links == 0
            || href.len() > MAX_LINK_ADDRESS
            || href.len() > self.remaining_link_bytes
            || node
                .ancestors()
                .skip(1)
                .any(|ancestor| ancestor.has_tag_name("a"))
        {
            return None;
        }
        let address = favorite_web_address(href).ok()?;
        let mut label = String::new();
        for child in node.children() {
            anchor_label(child, depth + 1, &mut label)?;
        }
        if clean(&label, MAX_TEXT).is_empty() || self.pending.len() + label.len() > MAX_TEXT {
            return None;
        }
        let start = self.pending.len();
        self.pending.push_str(&label);
        let editable_node = (node.attributes().len() == 1
            && plain_rich_ancestors(node)
            && node.children().all(|child| child.is_text())
            && valid_editable_link_label(&label)
            && valid_editable_link_address(&address))
        .then(|| node.range());
        self.links.push(ProjectedLink {
            label: start..self.pending.len(),
            address,
            editable_node,
        });
        self.remaining_links -= 1;
        self.remaining_link_bytes -= href.len();
        Some(())
    }

    fn todo(&mut self, node: Node<'_, '_>) -> Option<()> {
        if node.attributes().len() != 1 || !plain_rich_ancestors(node) {
            return None;
        }
        let attribute = node.attribute_node("checked")?;
        if attribute.namespace().is_some() {
            return None;
        }
        let checked = match attribute.value() {
            "0" => false,
            "1" => true,
            _ => return None,
        };
        self.flush()?;
        let mut text = String::new();
        for child in node.children() {
            if child.is_text() {
                text.push_str(child.text()?);
            } else if child.has_tag_name("br")
                && child.tag_name().namespace().is_none()
                && child.attributes().len() == 0
                && !child.has_children()
            {
                text.push('\n');
            } else {
                return None;
            }
            if text.len() > MAX_TEXT {
                return None;
            }
        }
        // Preserve the decoded text exactly; reject, rather than strip, unsafe
        // display controls. The renderer receives plain text, not markup.
        if text.chars().any(|c| {
            (c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
                || matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{206f}')
        }) {
            return None;
        }
        self.total_text = self.total_text.checked_add(text.len())?;
        if self.total_text > MAX_TEXT {
            return None;
        }
        self.todo_values.push((
            u8::try_from(self.blocks.len()).ok()?,
            attribute.range_value(),
            checked,
        ));
        self.push(Block::Todo { text, checked })
    }

    fn object(&mut self, node: Node<'_, '_>) -> Option<()> {
        self.flush()?;
        if node
            .children()
            .any(|child| child.is_element() || child.text().is_some_and(|t| !t.trim().is_empty()))
            || !node.attributes().all(|a| {
                a.namespace().is_none() && matches!(a.name(), "id" | "name" | "data-type" | "class")
            })
        {
            return None;
        }
        let id = node.attribute("id")?;
        if node.attribute("name") != Some(id) {
            return None;
        }
        if let Some(block) = self.inline.get(id) {
            let (datatype, openable) = match block {
                Block::Attachment {
                    attachment_type,
                    openable,
                    ..
                } => (attachment_type.datatype(), *openable),
                Block::Location { .. } if node.attribute("class") == Some("item item-") => {
                    ("6", false)
                }
                _ => return None,
            };
            if node.attribute("data-type") != Some(datatype)
                || !self.seen_inline.insert(id.to_owned())
            {
                return None;
            }
            if openable {
                let block = u8::try_from(self.blocks.len()).ok()?;
                self.inline_blocks.insert(block, id.to_owned());
            } else if matches!(block, Block::Location { .. }) {
                let position = u8::try_from(self.blocks.len()).ok()?;
                self.location_blocks.insert(position, id.to_owned());
            }
            return self.push(block.clone());
        }
        let &(kind, position) = self.assets.get(id)?;
        let block = match (kind, node.attribute("data-type")?) {
            (Kind::Image, "2") => Block::Image { position },
            (Kind::Video, "4") => Block::Video { position },
            _ => return None,
        };
        if !self.seen.insert(position) {
            return None;
        }
        self.push(block)
    }

    fn flush(&mut self) -> Option<()> {
        if self.pending.len() > MAX_TEXT {
            return None;
        }
        if !self.pending.trim().is_empty() {
            let text = clean(&self.pending, MAX_TEXT);
            self.total_text = self.total_text.checked_add(text.len())?;
            if self.total_text > MAX_TEXT {
                return None;
            }
            if !text.is_empty() {
                let block = if self.links.is_empty() {
                    Block::Text { text }
                } else {
                    let start = self.pending.len() - self.pending.trim_start().len();
                    let end = self.pending.trim_end().len();
                    let mut cursor = start;
                    let mut runs = Vec::with_capacity(self.links.len() * 2 + 1);
                    for link in self.links.drain(..) {
                        let span = link.label;
                        let from = span.start.max(start);
                        let to = span.end.min(end);
                        if from >= to {
                            continue;
                        }
                        add_link_run(&mut runs, self.pending.get(cursor..from)?, None);
                        let run = runs.len();
                        add_link_run(&mut runs, self.pending.get(from..to)?, Some(link.address));
                        if runs.len() == run + 1 && from == span.start && to == span.end {
                            if let Some(range) = link.editable_node {
                                self.editable_links.push((
                                    NoteLinkSlot {
                                        block: u8::try_from(self.blocks.len()).ok()?,
                                        run: u8::try_from(run).ok()?,
                                    },
                                    range,
                                ));
                            }
                        }
                        cursor = to;
                    }
                    add_link_run(&mut runs, self.pending.get(cursor..end)?, None);
                    if runs.iter().any(|run| run.address.is_some()) {
                        Block::LinkedText { runs }
                    } else {
                        Block::Text { text }
                    }
                };
                self.push(block)?;
            }
        }
        self.pending.clear();
        self.links.clear();
        Some(())
    }

    fn push(&mut self, block: Block) -> Option<()> {
        if self.blocks.len() >= MAX_BLOCKS {
            return None;
        }
        self.blocks.push(block);
        Some(())
    }
}

fn anchor_label(node: Node<'_, '_>, depth: usize, label: &mut String) -> Option<()> {
    if depth > 64 {
        return None;
    }
    if node.is_text() {
        label.push_str(node.text()?);
    } else if node.is_element() && node.tag_name().namespace().is_none() {
        match node.tag_name().name() {
            "br" if !node.has_children() => label.push('\n'),
            "span" | "b" | "i" | "strong" | "em" | "u" | "s" | "del" | "font" | "sub" | "sup" => {
                for child in node.children() {
                    anchor_label(child, depth + 1, label)?;
                }
            }
            _ => return None,
        }
    } else {
        return None;
    }
    (label.len() <= MAX_TEXT).then_some(())
}

fn add_link_run(runs: &mut Vec<LinkRun>, slice: &str, address: Option<String>) {
    // Clean exactly as ordinary paragraph text, without trimming whitespace
    // at an inline link boundary. Surrounding whitespace belongs to the run.
    let text = clean_untrimmed(slice, MAX_TEXT);
    if !text.is_empty() {
        runs.push(LinkRun { text, address });
    }
}

fn plain_rich_ancestors(node: Node<'_, '_>) -> bool {
    node.ancestors()
        .skip(1)
        .filter(Node::is_element)
        .all(|ancestor| {
            ancestor.tag_name().namespace().is_none()
                && matches!(ancestor.tag_name().name(), "html" | "body" | "p" | "div")
                && ancestor.attributes().len() == 0
        })
}

#[cfg(test)]
mod tests {
    use super::note_upload::lower_md5;
    use super::*;
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    use wechat_protocol::media::pack_cdn;

    fn fixture(html: &str, media: &str) -> String {
        format!(
            "<favitem type='18'><datalist>{media}<dataitem datatype='8' dataid='file-body-fixture' htmlid='WeNoteHtmlFile'><datafmt>.htm</datafmt><cdn_dataurl>opaque-locator</cdn_dataurl><cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey><fullsize>{}</fullsize><fullmd5>{}</fullmd5></dataitem></datalist></favitem>",
            html.len(), lower_md5(html.as_bytes())
        )
    }

    fn structured_text_fixture(html: &str, media: &str, summary: &str) -> String {
        let summary = summary
            .replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;");
        let row = format!("<dataitem datatype='1' htmlid='-1' dataid='00000000000000000000000000000001'><datadesc>{summary}</datadesc></dataitem>");
        fixture(html, &format!("{row}{media}")).replacen(
            "<datalist>",
            &format!("<desc>{summary}</desc><datalist>"),
            1,
        )
    }

    const LOCATION_HTML: &str =
        "<object data-type=\"6\" id=\"WeNote_place\" name=\"WeNote_place\" class=\"item item-\"></object>";
    const LOCATION_ROW: &str = concat!(
        "<dataitem datatype='6' dataid='private-location-identity' htmlid='WeNote_place'>",
        "<locitem><lng>103.82</lng><lat>1.3</lat><scale>15</scale>",
        "<label>Market &amp; Street</label><poiname>集合地点</poiname>",
        "<poiid>private-poi-id</poiid></locitem></dataitem>"
    );
    const LOCATION_VOICE: &str = concat!(
        "<dataitem datatype='3' htmlid='recording' dataid='private-voice-identity'>",
        "<datafmt>.SILK</datafmt><cdndataurl>private-voice-locator</cdndataurl>",
        "<cdndatakey>00112233445566778899aabbccddeeff</cdndatakey><datasize>32</datasize>",
        "<fullmd5>00112233445566778899aabbccddeeff</fullmd5></dataitem>"
    );

    #[test]
    fn favorites_note_voice_text_edit_preserves_exact_mixed_html_and_other_modes_stay_closed() {
        let voice = "<object data-type='3' id='recording' name='recording' class='item item-'/>";
        let image = "<object data-type='2' id='photo' name='photo'/>";
        let video = "<object data-type='4' id='movie' name='movie'/>";
        let rows = format!(
            "{LOCATION_VOICE}<dataitem datatype='2' htmlid='photo'/><dataitem datatype='4' htmlid='movie'/>"
        );
        let html = format!("<p>Before</p>{image}{voice}{video}<p>After</p>");
        let raw = structured_text_fixture(&html, &rows, "Before\nAfter");
        let note = source(raw.as_bytes()).unwrap();
        let bytes = html.as_bytes();
        assert!(note.view(bytes).unwrap().editable_text_blocks().is_empty());
        let view = note.voice_text_view(bytes).unwrap();
        assert_eq!(view.editable_text_blocks(), [0, 4]);
        assert_eq!(
            note.inline_original(&view, 2).unwrap().kind(),
            InlineKind::Voice
        );
        assert!(!view.editable_layout());
        assert!(view.editable_todo_indices().is_empty());
        assert!(view.editable_link_slots().is_empty());
        assert!(
            !view.can_edit_blocks() && !view.can_insert_paragraphs() && !view.can_append_links()
        );
        let revised = note
            .revise(
                bytes,
                &view,
                &[
                    TextReplacement {
                        block: 0,
                        text: "新 & <".into(),
                    },
                    TextReplacement {
                        block: 4,
                        text: "Afterwards".into(),
                    },
                ],
            )
            .unwrap();
        assert_eq!(
            std::str::from_utf8(&revised.bytes).unwrap(),
            format!("<p>新 &amp; &lt;</p>{image}{voice}{video}<p>Afterwards</p>")
        );
        assert_eq!(revised.summary.as_str(), "新 & <\nAfterwards");
        for (block, text) in [(0, " "), (2, "Replace voice"), (4, "After")] {
            assert!(note
                .revise(
                    bytes,
                    &view,
                    &[TextReplacement {
                        block,
                        text: text.into()
                    }]
                )
                .is_none());
        }
        assert!(note
            .voice_text_view(html.replacen("Before", "BEFORE", 1).as_bytes())
            .is_none());

        for (matching_html, rows, summary) in [
            (html.clone(), rows.clone(), "Unrelated summary"),
            (html.replace(voice, ""), rows.clone(), "Before\nAfter"),
            (html.clone(), rows.replace(".SILK", ".mp3"), "Before\nAfter"),
            (
                html,
                format!("{rows}<dataitem datatype='20' htmlid='unrelated'/>"),
                "Before\nAfter",
            ),
        ] {
            let raw = structured_text_fixture(&matching_html, &rows, summary);
            let parsed = source(raw.as_bytes()).unwrap();
            assert!(parsed.view(matching_html.as_bytes()).is_some());
            assert!(parsed.voice_text_view(matching_html.as_bytes()).is_none());
        }
    }

    #[test]
    fn favorites_note_voice_text_edit_keeps_checklist_and_divider_bytes() {
        let voice = "<object data-type='3' id='recording' name='recording'/>";
        let other = "<wn-todo checked=\"1\">Keep &amp; review</wn-todo><hr/>";
        let html = format!("<body><p>Before</p>{voice}{other}<p>After</p></body>");
        let raw = structured_text_fixture(&html, LOCATION_VOICE, "Before\nKeep & review\nAfter");
        let note = source(raw.as_bytes()).unwrap();
        let view = note.voice_text_view(html.as_bytes()).unwrap();
        assert_eq!(view.editable_text_blocks(), [0, 4]);
        assert!(view.editable_todo_indices().is_empty() && !view.can_edit_blocks());
        let revised = note
            .revise(
                html.as_bytes(),
                &view,
                &[TextReplacement {
                    block: 4,
                    text: "已更新".into(),
                }],
            )
            .unwrap();
        assert_eq!(revised.summary.as_str(), "Before\nKeep & review\n已更新");
        assert_eq!(
            std::str::from_utf8(&revised.bytes).unwrap(),
            format!("<body><p>Before</p>{voice}{other}<p>已更新</p></body>")
        );
    }

    #[test]
    fn favorites_note_location_mixed_body_projects_bound_readonly_card_without_moving_media() {
        let html = format!(
            "<p>Start</p><object data-type='2' id='photo' name='photo'/>\
             <div>{LOCATION_HTML}</div><object data-type='3' id='recording' name='recording'/>\
             <object data-type='4' id='movie' name='movie'/>\
             <wn-todo checked=\"0\">Meet</wn-todo>"
        );
        let rows = format!(
            "{LOCATION_ROW}<dataitem datatype='2' htmlid='photo'/>{LOCATION_VOICE}\
             <dataitem datatype='4' htmlid='movie'/>"
        );
        let note = source(fixture(&html, &rows).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(view.blocks.len(), 6);
        assert_eq!(
            view.blocks[0],
            Block::Text {
                text: "Start".into()
            }
        );
        assert_eq!(view.blocks[1], Block::Image { position: 1 });
        assert_eq!(view.blocks[4], Block::Video { position: 2 });
        assert!(matches!(view.blocks[2], Block::Location { .. }));
        assert!(note.inline_original(&view, 2).is_none());
        assert_eq!(
            note.inline_original(&view, 3).unwrap().kind(),
            InlineKind::Voice
        );
        let projection = serde_json::to_value(&view.blocks).unwrap();
        assert_eq!(
            projection[2],
            serde_json::json!({"kind":"location","location":{
                "latitude":1.3,"longitude":103.82,"name":"集合地点","address":"Market & Street"
            }})
        );
        let wire = projection.to_string();
        for hidden in [
            "WeNote_place",
            "recording",
            "private-",
            "poiid",
            "scale",
            "00112233445566778899aabbccddeeff",
        ] {
            assert!(!wire.contains(hidden), "{hidden}");
        }
        assert!(view.editable_text_blocks().is_empty());
        assert!(!view.editable_layout());
        assert!(view.editable_todo_indices().is_empty());
        assert!(note
            .revise(
                html.as_bytes(),
                &view,
                &[TextReplacement {
                    block: 0,
                    text: "No edit".into(),
                }]
            )
            .is_none());
        assert!(note
            .relayout(html.as_bytes(), &view, &[LayoutSlot::Keep(0)])
            .is_none());
        assert!(note
            .revise_todo_state(
                html.as_bytes(),
                &view,
                &[TodoStateChange {
                    block: 5,
                    checked: true,
                    text: None,
                }]
            )
            .is_none());
        let standalone = source(fixture(LOCATION_HTML, LOCATION_ROW).as_bytes()).unwrap();
        assert!(matches!(
            standalone
                .project(LOCATION_HTML.as_bytes())
                .unwrap()
                .as_slice(),
            [Block::Location { .. }]
        ));
    }

    #[test]
    fn favorites_note_location_rejects_missing_duplicate_or_wrong_html_bindings() {
        for html in [
            "<p>No card</p>".into(),
            format!("{LOCATION_HTML}{LOCATION_HTML}"),
            LOCATION_HTML.replace("name=\"WeNote_place\"", "name=\"other\""),
            LOCATION_HTML.replace("data-type=\"6\"", "data-type=\"2\""),
            LOCATION_HTML.replace("WeNote_place", "unknown"),
            LOCATION_HTML.replace("item item-", "unsupported-class"),
            format!("<html><head>{LOCATION_HTML}</head><body>{LOCATION_HTML}</body></html>"),
            format!("<div id='WeNote_place'>{LOCATION_HTML}</div>"),
        ] {
            let note = source(fixture(&html, LOCATION_ROW).as_bytes()).unwrap();
            assert!(note.view(html.as_bytes()).is_none(), "{html}");
        }
        let dangling_other_row = format!("{LOCATION_ROW}{LOCATION_VOICE}");
        let note = source(fixture(LOCATION_HTML, &dangling_other_row).as_bytes()).unwrap();
        assert!(note.view(LOCATION_HTML.as_bytes()).is_none());
        let missing_declaration = source(fixture(LOCATION_HTML, "").as_bytes()).unwrap();
        assert!(missing_declaration.view(LOCATION_HTML.as_bytes()).is_none());
    }

    #[test]
    fn favorites_note_location_rejects_hidden_conflicting_or_malformed_xml_declarations() {
        for rows in [
            format!("{LOCATION_ROW}{LOCATION_ROW}"),
            format!("{LOCATION_ROW}<dataitem datatype='2' htmlid='WeNote_place'/>"),
            format!("{LOCATION_ROW}<dataitem datatype='999' htmlid='WeNote_place'/>"),
            format!("{LOCATION_ROW}<wrapper>{LOCATION_ROW}</wrapper>"),
            format!("{LOCATION_ROW}<dataitem datatype='2' htmlid='other'><nested><locitem/></nested></dataitem>"),
            LOCATION_ROW.replace("<locitem>", "<locitem xmlns='urn:other'>"),
            LOCATION_ROW.replace("</locitem>", "</locitem><locitem><lat>4</lat></locitem>"),
            LOCATION_ROW.replace("</lat>", "</lat><lat>2</lat>"),
            LOCATION_ROW.replace("</label>", "</label><label>conflict</label>"),
            LOCATION_ROW.replace("<scale>15</scale>", ""),
            LOCATION_ROW.replace("<lat>1.3</lat>", "<lat>NaN</lat>"),
            LOCATION_ROW.replace("<lng>103.82</lng>", "<lng>181</lng>"),
        ] {
            assert!(source(fixture(LOCATION_HTML, &rows).as_bytes()).is_none(), "{rows}");
        }
    }

    fn editable_location_fixture() -> (String, String) {
        (
            LOCATION_HTML.replace("WeNote_place", "WeNote_1"),
            LOCATION_ROW.replace("WeNote_place", "WeNote_1").replace(
                "private-location-identity",
                "4d23bd4f6ad75a3191c79fde660bc96a",
            ),
        )
    }

    #[test]
    fn favorites_note_location_editor_preserves_exact_text_and_todo_spans() {
        let (card, row) = editable_location_fixture();
        let html = format!("<p>Remove me</p><div>{card}</div><p>Keep &amp; revise</p>");
        let note = source(fixture(&html, &row).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(view.editable_text_blocks(), [0, 2]);
        assert_eq!(
            view.location_blocks.get(&1).map(String::as_str),
            Some("WeNote_1")
        );
        let changed = note
            .revise(
                html.as_bytes(),
                &view,
                &[
                    TextReplacement {
                        block: 0,
                        text: String::new(),
                    },
                    TextReplacement {
                        block: 2,
                        text: "New <text>".into(),
                    },
                ],
            )
            .unwrap();
        assert_eq!(
            changed.bytes.as_slice(),
            format!("<p></p><div>{card}</div><p>New &lt;text&gt;</p>").as_bytes()
        );
        assert_eq!(changed.summary.as_str(), "New <text>");
        assert_eq!(
            note.analyze(&changed.bytes)
                .unwrap()
                .location_blocks
                .get(&0)
                .map(String::as_str),
            Some("WeNote_1")
        );

        let todo =
            format!("<p>Plain &nbsp; text</p>{card}<hr><wn-todo checked=\"0\">Meet</wn-todo>");
        let note = source(fixture(&todo, &row).as_bytes()).unwrap();
        let view = note.view(todo.as_bytes()).unwrap();
        assert!(!view.editable_layout());
        assert!(view.editable_text_blocks().is_empty());
        assert_eq!(view.editable_todo_indices(), [3]);
        let changed = note
            .revise_todo_state(
                todo.as_bytes(),
                &view,
                &[TodoStateChange {
                    block: 3,
                    checked: true,
                    text: None,
                }],
            )
            .unwrap();
        assert_eq!(
            changed.as_slice(),
            todo.replace("checked=\"0\"", "checked=\"1\"").as_bytes()
        );
        assert_eq!(
            note.analyze(&changed).unwrap().location_blocks,
            view.location_blocks
        );
        assert!(note
            .relayout(todo.as_bytes(), &view, &[LayoutSlot::Keep(1)])
            .is_none());
    }

    #[test]
    fn favorites_note_location_editor_moves_inserts_and_removes_only_bound_roles() {
        let (card, row) = editable_location_fixture();
        let pdf = PDF_HTML.replace("WeNote_1", "WeNote_2");
        let pdf_row = PDF_ROW.replace("WeNote_1", "WeNote_2");
        let text = "<p id='WeNote_3'>Keep</p>";
        let image = "<object data-type='2' id='WeNote_4' name='WeNote_4'/>";
        let video = "<object data-type='4' id='WeNote_5' name='WeNote_5'/>";
        let html = format!("<body>{text}{image}<div>{card}</div>{pdf}{video}</body>");
        let rows = format!("{row}{pdf_row}<dataitem datatype='2' htmlid='WeNote_4'/><dataitem datatype='4' htmlid='WeNote_5'/>");
        let note = source(fixture(&html, &rows).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert!(view.editable_layout());
        let place = content::location_copy_preview(
            b"<favitem type='6'><locitem><lng>10</lng><lat>9</lat><scale>15</scale><poiname>Office</poiname></locitem></favitem>",
        ).unwrap();
        let result = note
            .relayout(
                html.as_bytes(),
                &view,
                &[
                    LayoutSlot::Keep(2),
                    LayoutSlot::Keep(0),
                    LayoutSlot::Keep(1),
                    LayoutSlot::NewLocation(place.clone()),
                    LayoutSlot::Keep(3),
                    LayoutSlot::New(MixedNoteMediaKind::Image),
                    LayoutSlot::Keep(4),
                ],
            )
            .unwrap();
        let new_card = LOCATION_HTML.replace("WeNote_place", "WeNote_6");
        let new_image = "<object data-type=\"2\" id=\"WeNote_7\" name=\"WeNote_7\" class=\"item item-\"></object>";
        assert_eq!(
            result.body.bytes.as_slice(),
            format!("<body><div>{card}</div>{text}{image}{new_card}{pdf}{new_image}{video}</body>")
                .as_bytes()
        );
        assert_eq!(result.body.summary.as_str(), "Keep");
        assert!(matches!(&result.media[..],
            [LayoutAsset::Existing(old), LayoutAsset::Existing(photo), LayoutAsset::NewLocation {block_index:3, html_id}, LayoutAsset::Existing(pdf), LayoutAsset::New(new_image), LayoutAsset::Existing(video)]
            if old == "WeNote_1" && photo == "WeNote_4" && html_id == "WeNote_6" && pdf == "WeNote_2"
                && new_image.html_id == "WeNote_7" && new_image.block_index == 5 && video == "WeNote_5"));

        let removed = note
            .relayout(
                html.as_bytes(),
                &view,
                &[
                    LayoutSlot::Keep(0),
                    LayoutSlot::Keep(1),
                    LayoutSlot::Keep(3),
                    LayoutSlot::Keep(4),
                ],
            )
            .unwrap();
        let without_location = rows.replace(&row, "");
        let removed_html = std::str::from_utf8(&removed.body.bytes).unwrap();
        let updated = source(fixture(removed_html, &without_location).as_bytes()).unwrap();
        let after = updated.view(removed_html.as_bytes()).unwrap();
        assert!(after.location_blocks.is_empty());
        assert_eq!(after.blocks[1], Block::Image { position: 1 });
        assert_eq!(after.blocks[3], Block::Video { position: 2 });

        let only = source(fixture(&card, &row).as_bytes()).unwrap();
        let view = only.view(card.as_bytes()).unwrap();
        assert!(view.editable_layout());
        for slots in [
            vec![],
            vec![LayoutSlot::Keep(0)],
            vec![LayoutSlot::Keep(0), LayoutSlot::Keep(0)],
        ] {
            assert!(only.relayout(card.as_bytes(), &view, &slots).is_none());
        }
        let moved = only
            .relayout(card.as_bytes(), &view, &[LayoutSlot::NewLocation(place)])
            .unwrap();
        assert!(moved.body.summary.is_empty());
        assert!(
            matches!(moved.media.as_slice(), [LayoutAsset::NewLocation {block_index:0, html_id}] if html_id == "WeNote_2")
        );
    }

    #[test]
    fn favorites_note_location_editor_keeps_unsupported_legacy_rows_readonly() {
        let (card, row) = editable_location_fixture();
        for prior in [
            row.replace("4d23bd4f6ad75a3191c79fde660bc96a", "opaque-location-id"),
            row.replace(
                "</dataitem>",
                "<cdn_dataurl>opaque</cdn_dataurl></dataitem>",
            ),
            row.replace("<poiid>private-poi-id</poiid>", "<poiid/>"),
            row.replace(
                "<locitem>",
                "<datatitle>A</datatitle><datatitle>B</datatitle><locitem>",
            ),
        ] {
            let plain = format!("<p>Keep</p>{card}");
            let note = source(fixture(&plain, &prior).as_bytes()).unwrap();
            let view = note.view(plain.as_bytes()).unwrap();
            assert!(matches!(view.blocks[1], Block::Location { .. }));
            assert!(!view.editable_layout());
            assert!(view.editable_text_blocks().is_empty());
            let todo = format!("<wn-todo checked=\"0\">Meet</wn-todo>{card}");
            let note = source(fixture(&todo, &prior).as_bytes()).unwrap();
            let view = note.view(todo.as_bytes()).unwrap();
            assert!(view.editable_todo_indices().is_empty());
        }
    }

    #[test]
    fn favorites_note_rich_read_keeps_order_checkbox_state_and_media_positions() {
        let html = concat!(
            "<html><head><meta charset='utf-8'></head><body><p>Before</p>",
            "<wn-todo checked=\"0\">  Find &amp; compare &lt;tag&gt;<br/>下一步  </wn-todo>",
            "<object data-type='2' id='photo' name='photo'/><hr/>",
            "<div><wn-todo checked=\"1\">Done</wn-todo></div>",
            "<object data-type='4' id='movie' name='movie'/><p>After</p></body></html>"
        );
        let xml = fixture(
            html,
            "<dataitem datatype='2' htmlid='photo'/><dataitem datatype='4' htmlid='movie'/>",
        );
        let note = source(xml.as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(
            view.blocks,
            [
                Block::Text {
                    text: "Before".into()
                },
                Block::Todo {
                    checked: false,
                    text: "  Find & compare <tag>\n下一步  ".into()
                },
                Block::Image { position: 1 },
                Block::Divider,
                Block::Todo {
                    checked: true,
                    text: "Done".into()
                },
                Block::Video { position: 2 },
                Block::Text {
                    text: "After".into()
                },
            ],
        );
        let wire = serde_json::to_value(&view.blocks).unwrap();
        assert_eq!(
            wire[1],
            serde_json::json!({"kind": "todo", "checked": false,
            "text": "  Find & compare <tag>\n下一步  "})
        );
        assert_eq!(wire[3], serde_json::json!({"kind": "divider"}));
        assert!(!view.editable_layout());
        assert!(view.editable_text_blocks().is_empty());
        assert!(note
            .revise(
                html.as_bytes(),
                &view,
                &[TextReplacement {
                    block: 0,
                    text: "Edit pending".into(),
                }]
            )
            .is_none());
        assert!(note
            .relayout(
                html.as_bytes(),
                &view,
                &[LayoutSlot::Keep(0), LayoutSlot::Keep(6)]
            )
            .is_none());
    }

    #[test]
    fn favorites_note_rich_read_admits_rich_only_documents_and_bounds_content() {
        for (html, expected) in [
            ("<hr/>", vec![Block::Divider]),
            (
                "<body><hr><hr/></body>",
                vec![Block::Divider, Block::Divider],
            ),
            (
                "<wn-todo checked='1'></wn-todo>",
                vec![Block::Todo {
                    text: String::new(),
                    checked: true,
                }],
            ),
            (
                "<p><wn-todo checked='0'>Line<br>next</wn-todo></p>",
                vec![Block::Todo {
                    text: "Line\nnext".into(),
                    checked: false,
                }],
            ),
        ] {
            let note = source(fixture(html, "").as_bytes()).unwrap();
            assert_eq!(note.project(html.as_bytes()).unwrap(), expected);
        }
        for html in [
            "<hr/>".repeat(MAX_BLOCKS + 1),
            format!(
                "<wn-todo checked='1'>{}</wn-todo>",
                "x".repeat(MAX_TEXT + 1)
            ),
            format!(
                "<p>x</p><wn-todo checked='0'>{}</wn-todo>",
                "x".repeat(MAX_TEXT)
            ),
        ] {
            let note = source(fixture(&html, "").as_bytes()).unwrap();
            assert!(note.project(html.as_bytes()).is_none());
        }
    }

    #[test]
    fn favorites_note_rich_read_rejects_ambiguous_or_unprojected_rich_markup() {
        for html in [
            "<wn-todo>Missing state</wn-todo>",
            "<wn-todo checked='true'>Noncanonical state</wn-todo>",
            "<wn-todo checked='0' checked='1'>Ambiguous state</wn-todo>",
            "<wn-todo checked='1' class='indented'>Styled</wn-todo>",
            "<div style='display:none'><wn-todo checked='1'>Hidden</wn-todo></div>",
            "<b><wn-todo checked='1'>Styled ancestor</wn-todo></b>",
            "<wn-todo checked='1'><a href='https://example.invalid'>Nested markup</a></wn-todo>",
            "<wn-todo checked='1'><br class='visible'/></wn-todo>",
            "<wn-todo checked='1'><x:br xmlns:x='urn:other'/></wn-todo>",
            "<wn-todo checked='1'>&#8238;Reversed</wn-todo>",
            "<hr style='display:none'/>",
            "<span><hr/></span>",
        ] {
            let note = source(fixture(html, "").as_bytes()).unwrap();
            assert!(note.project(html.as_bytes()).is_none(), "{html}");
        }
    }

    #[test]
    fn favorites_note_todo_state_changes_only_canonical_value_bytes_after_normalization() {
        let html = format!(
            " \u{feff} <!DOCTYPE html><html><head><meta charset='utf-8'></head><body>\n\
             <p>元&nbsp;文</p><!-- keep checked=\"0\" -->\
             <wn-todo checked=\"0\">文件 &amp; 图<br>line</wn-todo>{PDF_HTML}\
             <object data-type='2' id='img' name='img'/><hr>\
             <div><wn-todo checked=\"1\">Finish</wn-todo></div>\
             <object data-type='4' id='movie' name='movie'/></body></html>  "
        );
        let rows = format!(
            "{PDF_ROW}<dataitem datatype='2' htmlid='img'/><dataitem datatype='4' htmlid='movie'/>"
        );
        let note = source(fixture(&html, &rows).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(view.editable_todo_indices(), [1, 5]);
        assert!(!view.editable_layout());
        assert!(view.editable_text_blocks().is_empty());
        assert_eq!(view.blocks[3], Block::Image { position: 1 });
        assert_eq!(view.blocks[6], Block::Video { position: 2 });
        assert_eq!(
            note.inline_original(&view, 2).unwrap().kind(),
            InlineKind::File
        );
        let changes = [
            TodoStateChange {
                block: 1,
                checked: true,
                text: None,
            },
            TodoStateChange {
                block: 5,
                checked: false,
                text: None,
            },
        ];
        let modified = note
            .revise_todo_state(html.as_bytes(), &view, &changes)
            .unwrap();
        let expected = html
            .replace("checked=\"0\">文件", "checked=\"1\">文件")
            .replace("checked=\"1\">Finish", "checked=\"0\">Finish");
        assert_eq!(modified.as_slice(), expected.as_bytes());
        assert_eq!(
            modified
                .iter()
                .zip(html.as_bytes())
                .filter(|(a, b)| a != b)
                .count(),
            changes.len()
        );
        let single = note
            .revise_todo_state(html.as_bytes(), &view, &changes[1..])
            .unwrap();
        assert_eq!(
            single.as_slice(),
            html.replace("checked=\"1\">Finish", "checked=\"0\">Finish")
                .as_bytes()
        );
    }

    #[test]
    fn favorites_note_todo_state_rejects_inexact_or_ambiguous_intents() {
        let html = concat!(
            "<wn-todo checked=\"0\">First</wn-todo><hr/>",
            "<wn-todo checked='0'>Readable noncanonical</wn-todo>",
            "<wn-todo checked=\"&#48;\">Readable entity</wn-todo>",
            "<wn-todo checked=\"1\">Last</wn-todo>"
        );
        let note = source(fixture(html, "").as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(view.editable_todo_indices(), [0, 4]);
        let change = |block, checked| TodoStateChange {
            block,
            checked,
            text: None,
        };
        for changes in [
            vec![],
            vec![change(0, false)],
            vec![change(0, true), change(4, true)],
            vec![change(0, true), change(0, true)],
            vec![change(4, false), change(0, true)],
            vec![change(1, true)],
            vec![change(2, true)],
            vec![change(3, true)],
            vec![change(5, false)],
            vec![change(64, true)],
        ] {
            assert!(note
                .revise_todo_state(html.as_bytes(), &view, &changes)
                .is_none());
        }
        for input in [
            r#"{"block":0,"checked":1}"#,
            r#"{"block":0,"checked":true,"ignored":false}"#,
            r#"{"block":0,"checked":true,"checked":false}"#,
            r#"{"block":256,"checked":true}"#,
        ] {
            assert!(serde_json::from_str::<TodoStateChange>(input).is_err());
        }
        assert!(serde_json::from_str::<TodoStateChange>(r#"{"block":0,"checked":true}"#).is_ok());
    }

    #[test]
    fn favorites_note_todo_state_requires_exact_view_and_fully_bound_supported_rows() {
        let html = "<!-- A --><wn-todo checked=\"0\">First</wn-todo>";
        let change = [TodoStateChange {
            block: 0,
            checked: true,
            text: None,
        }];
        let prior = source(fixture(html, "").as_bytes()).unwrap();
        let old_view = prior.view(html.as_bytes()).unwrap();
        let newer = html.replace("<!-- A -->", "<!-- B -->");
        let fresh = source(fixture(&newer, "").as_bytes()).unwrap();
        assert!(prior
            .revise_todo_state(newer.as_bytes(), &old_view, &change)
            .is_none());
        assert!(fresh
            .revise_todo_state(newer.as_bytes(), &old_view, &change)
            .is_none());
        assert!(fresh
            .revise_todo_state(
                newer.as_bytes(),
                &fresh.view(newer.as_bytes()).unwrap(),
                &change
            )
            .is_some());
        for rows in ["<dataitem datatype='999' htmlid='unknown'/>", PDF_ROW] {
            let note = source(fixture(html, rows).as_bytes()).unwrap();
            let view = note.view(html.as_bytes()).unwrap();
            assert!(view.editable_todo_indices().is_empty());
            assert!(note
                .revise_todo_state(html.as_bytes(), &view, &change)
                .is_none());
        }
        let malformed = format!("{html}<object id='unknown' name='unknown' data-type='8'/>");
        let note = source(fixture(&malformed, "").as_bytes()).unwrap();
        assert!(note.view(malformed.as_bytes()).is_none());
        let duplicate_attr = "<wn-todo checked=\"0\" checked=\"1\">Ambiguous</wn-todo>";
        assert!(source(fixture(duplicate_attr, "").as_bytes())
            .unwrap()
            .view(duplicate_attr.as_bytes())
            .is_none());
        let too_big = format!("<!-- {} -->{html}", "x".repeat(MAX_REVISED_HTML));
        let note = source(fixture(&too_big, "").as_bytes()).unwrap();
        let view = note.view(too_big.as_bytes()).unwrap();
        assert!(view.editable_todo_indices().is_empty());
    }

    #[test]
    fn favorites_note_todo_text_changes_only_selected_labels_and_checked_bytes() {
        let (location, location_row) = editable_location_fixture();
        let pdf = PDF_HTML.replace("WeNote_1", "WeNote_3");
        let pdf_row = PDF_ROW.replace("WeNote_1", "WeNote_3");
        let html = format!(
            "<html><head><title>Opaque title</title></head><body><p>Title</p>\r\n\
             <wn-todo checked=\"0\">First &#x26; other</wn-todo>\t\
             <object data-type='2' id='WeNote_2' name='WeNote_2'/><hr/>\
             <p><a href=\"https://example.invalid/a?x=1&amp;y=2\">Keep &#38; label</a></p>\
             <wn-todo checked=\"1\">Second</wn-todo>{pdf}{location}\
             <wn-todo checked=\"0\">Third &amp; same</wn-todo>\
             <object data-type='4' id='WeNote_4' name='WeNote_4'/></body></html>"
        );
        let rows = format!("<dataitem datatype='2' htmlid='WeNote_2'/>{pdf_row}{location_row}<dataitem datatype='4' htmlid='WeNote_4'/>");
        let summary = "Title\nFirst & other\nKeep & label\nSecond\nThird & same";
        let note = source(structured_text_fixture(&html, &rows, summary).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(view.editable_todo_indices(), [1, 5, 8]);
        assert_eq!(view.editable_todo_text_indices(), [1, 5, 8]);
        let changes = [
            TodoStateChange {
                block: 1,
                checked: false,
                text: Some("新 <第一> & 前".into()),
            },
            TodoStateChange {
                block: 5,
                checked: false,
                text: Some("Changed two".into()),
            },
            TodoStateChange {
                block: 8,
                checked: true,
                text: None,
            },
        ];
        let revised = note
            .revise_todos_with_text(html.as_bytes(), &view, &changes)
            .unwrap();
        assert_eq!(
            revised.bytes.as_slice(),
            html.replace("First &#x26; other", "新 &lt;第一&gt; &amp; 前")
                .replace("checked=\"1\">Second", "checked=\"0\">Changed two")
                .replace("checked=\"0\">Third", "checked=\"1\">Third")
                .as_bytes()
        );
        assert_eq!(
            revised.summary.as_str(),
            "Title\n新 <第一> & 前\nKeep & label\nChanged two\nThird & same"
        );
        let parsed = note.analyze(&revised.bytes).unwrap();
        assert_eq!(parsed.inline_blocks, view.inline_blocks);
        assert_eq!(parsed.location_blocks, view.location_blocks);
        assert_eq!(parsed.editable_link_slots(), view.editable_link_slots());
        for index in [0, 2, 3, 4, 6, 7, 9] {
            assert_eq!(parsed.blocks[index], view.blocks[index]);
        }
        assert!(note
            .revise_todo_state(html.as_bytes(), &view, &changes)
            .is_none());
        assert!(note
            .revise_todo_state(html.as_bytes(), &view, &changes[2..])
            .is_some());
        assert!(note
            .revise_todos_with_text(html.as_bytes(), &view, &changes[2..])
            .is_none());
    }

    #[test]
    fn favorites_note_todo_text_needs_paired_summary_complete_layout_and_fresh_bytes() {
        let html = "<wn-todo checked=\"0\">First &#x26; one</wn-todo><hr/>";
        let summary = "First & one";
        let edit = TodoStateChange {
            block: 0,
            checked: true,
            text: Some("Updated".into()),
        };
        let edits = [edit];
        let note = source(structured_text_fixture(html, "", summary).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(view.editable_todo_text_indices(), [0]);
        let alternate = html.replace("&#x26;", "&#038;");
        let other = source(structured_text_fixture(&alternate, "", summary).as_bytes()).unwrap();
        let other_view = other.view(alternate.as_bytes()).unwrap();
        assert_eq!(other_view.blocks, view.blocks);
        assert_eq!(other_view.todo_text_ranges, view.todo_text_ranges);
        assert!(note
            .revise_todos_with_text(html.as_bytes(), &other_view, &edits)
            .is_none());
        assert!(note
            .revise_todos_with_text(alternate.as_bytes(), &view, &edits)
            .is_none());
        let unverified = note.analyze(html.as_bytes()).unwrap();
        assert!(note
            .revise_todos_with_text(html.as_bytes(), &unverified, &edits)
            .is_none());

        for xml in [
            fixture(html, ""),
            structured_text_fixture(html, "", "Different summary"),
            structured_text_fixture(html, "", summary)
                .replace("</datadesc>", "</datadesc><datadesc>extra</datadesc>"),
        ] {
            let note = source(xml.as_bytes()).unwrap();
            let view = note.view(html.as_bytes()).unwrap();
            assert_eq!(view.editable_todo_indices(), [0]);
            assert!(view.editable_todo_text_indices().is_empty());
            assert!(note
                .revise_todos_with_text(html.as_bytes(), &view, &edits)
                .is_none());
            assert!(note
                .revise_todo_state(
                    html.as_bytes(),
                    &view,
                    &[TodoStateChange {
                        block: 0,
                        checked: true,
                        text: None
                    }]
                )
                .is_some());
        }

        for (body, text, old_state) in [
            (
                "<div><wn-todo checked=\"0\">Read</wn-todo></div><hr/>",
                "Read",
                true,
            ),
            (
                "<wn-todo checked=\"0\">Read<br/>More</wn-todo><hr/>",
                "Read\nMore",
                true,
            ),
            (
                "<wn-todo checked=\"0\">Re<!-- keep -->ad</wn-todo><hr/>",
                "Read",
                true,
            ),
            ("<wn-todo checked='0'>Read</wn-todo><hr/>", "Read", false),
            ("<wn-todo checked=\"0\">Read</wn-todo><hr >", "Read", true),
        ] {
            let note = source(structured_text_fixture(body, "", text).as_bytes()).unwrap();
            let view = note.view(body.as_bytes()).unwrap();
            assert_eq!(view.editable_todo_indices() == [0], old_state, "{body}");
            assert!(view.editable_todo_text_indices().is_empty(), "{body}");
            assert!(note
                .revise_todos_with_text(body.as_bytes(), &view, &edits)
                .is_none());
        }
    }

    #[test]
    fn favorites_note_todo_text_requires_typed_bounded_changed_intent() {
        let html =
            "<wn-todo checked=\"0\">First</wn-todo><hr/><wn-todo checked=\"1\">Second</wn-todo>";
        let note = source(structured_text_fixture(html, "", "First\nSecond").as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        let label = |block, checked, text: &str| TodoStateChange {
            block,
            checked,
            text: Some(text.into()),
        };
        for changes in [
            vec![label(0, false, "")],
            vec![label(0, false, "   ")],
            vec![label(0, false, "One\nTwo")],
            vec![label(0, false, "Unsafe\u{2066} mark")],
            vec![label(0, true, "First")], // only toggles despite supplied label
            vec![label(0, false, "First"), label(2, true, "New")], // per-entry no-op
            vec![label(1, false, "Not a todo")],
            vec![label(2, true, "Out of order"), label(0, false, "New")],
            vec![label(0, true, "a"), label(0, false, "b")],
            vec![
                label(0, true, &"a".repeat(4097)),
                label(2, false, &"b".repeat(4096)),
            ],
        ] {
            assert!(note
                .revise_todos_with_text(html.as_bytes(), &view, &changes)
                .is_none());
        }
        let limit = [
            label(0, true, &"界".repeat(1365)),
            label(2, false, &"b".repeat(4097)),
        ];
        assert!(valid_todo_changes(&limit)); // 4095 + 4097 UTF-8 bytes.
        let revised = note
            .revise_todos_with_text(html.as_bytes(), &view, &limit)
            .unwrap();
        assert_eq!(revised.summary.as_str(), "界".repeat(341));

        let parse = |json| serde_json::from_str::<TodoStateChange>(json);
        assert!(parse(r#"{"block":0,"checked":true}"#)
            .unwrap()
            .text
            .is_none());
        assert_eq!(
            parse(r#"{"block":0,"checked":true,"text":"Draft"}"#)
                .unwrap()
                .text
                .as_deref(),
            Some("Draft")
        );
        for invalid in [
            r#"{"block":0,"text":"Draft"}"#,
            r#"{"block":0,"checked":true,"text":null}"#,
            r#"{"block":0,"checked":true,"text":4}"#,
            r#"{"block":0,"checked":true,"text":"Draft","text":"Other"}"#,
        ] {
            assert!(parse(invalid).is_err());
        }
    }

    const PDF_ROW: &str = concat!(
        "<dataitem datatype='8' dataid='1234567890abcdef1234567890abcdef' htmlid='WeNote_1'>",
        "<datatitle>Report &amp; chart.PDF</datatitle><datafmt>.pdf</datafmt>",
        "<cdn_dataurl>opaque-pdf-locator</cdn_dataurl>",
        "<cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey>",
        "<fullsize>256</fullsize><fullmd5>0123456789abcdef0123456789abcdef</fullmd5>",
        "<head256md5>0123456789abcdef0123456789abcdef</head256md5></dataitem>"
    );
    const PDF_HTML: &str =
        "<div><object class='item item-' name='WeNote_1' data-type='8' id='WeNote_1'/></div>";

    #[test]
    fn favorites_note_layout_reorders_pdf_without_shifting_visual_positions() {
        let image = "<object id='WeNote_2' name='WeNote_2' data-type='2'/>";
        let video = "<object id='movie' name='movie' data-type='4'/>";
        let html = format!("<html><body><p>Keep</p> {image}{PDF_HTML}{video}</body></html>");
        let rows = format!("<dataitem datatype='1' htmlid='-1'><datadesc>Keep</datadesc></dataitem>{PDF_ROW}<dataitem datatype='2' htmlid='WeNote_2'/><dataitem datatype='4' htmlid='movie'/>");
        let source = source(fixture(&html, &rows).as_bytes()).unwrap();
        let view = source.view(html.as_bytes()).unwrap();
        assert!(view.editable_layout());
        assert_eq!(view.editable_text_blocks(), [0]);
        assert_eq!(view.blocks[1], Block::Image { position: 1 });
        assert_eq!(view.blocks[3], Block::Video { position: 2 });
        assert_eq!(source.inline_original(&view, 2).unwrap().len(), 256);

        let revised_text = source
            .revise(
                html.as_bytes(),
                &view,
                &[TextReplacement {
                    block: 0,
                    text: "Updated".into(),
                }],
            )
            .unwrap();
        assert_eq!(
            revised_text.bytes.as_slice(),
            html.replace("Keep", "Updated").as_bytes()
        );

        let inserted = "<object data-type=\"8\" id=\"WeNote_3\" name=\"WeNote_3\" class=\"item item-\"></object>";
        let revised = source
            .relayout(
                html.as_bytes(),
                &view,
                &[
                    LayoutSlot::Keep(2),
                    LayoutSlot::Keep(0),
                    LayoutSlot::NewPdf {
                        title: "Proof.pdf".into(),
                        byte_count: 4096,
                    },
                    LayoutSlot::Keep(1),
                    LayoutSlot::Keep(3),
                ],
            )
            .unwrap();
        assert_eq!(
            revised.body.bytes.as_slice(),
            format!("<html><body>{PDF_HTML}<p>Keep</p> {inserted}{image}{video}</body></html>")
                .as_bytes()
        );
        assert_eq!(revised.body.summary.as_str(), "Keep");
        assert!(matches!(revised.media.as_slice(),
            [LayoutAsset::Existing(pdf), LayoutAsset::New(new_pdf), LayoutAsset::Existing(pic), LayoutAsset::Existing(movie)]
            if pdf == "WeNote_1" && new_pdf.kind == MixedNoteMediaKind::File && new_pdf.block_index == 2
                && new_pdf.html_id == "WeNote_3" && pic == "WeNote_2" && movie == "movie"));
        let removed = source
            .relayout(
                html.as_bytes(),
                &view,
                &[
                    LayoutSlot::Keep(0),
                    LayoutSlot::Keep(1),
                    LayoutSlot::Keep(3),
                ],
            )
            .unwrap();
        assert_eq!(
            removed.body.bytes.as_slice(),
            html.replace(PDF_HTML, "").as_bytes()
        );
        assert!(
            matches!(removed.media.as_slice(), [LayoutAsset::Existing(pic), LayoutAsset::Existing(movie)] if pic == "WeNote_2" && movie == "movie")
        );
    }

    #[test]
    fn favorites_note_layout_pdf_only_requires_content_and_typed_valid_new_pdf() {
        let note = source(fixture(PDF_HTML, PDF_ROW).as_bytes()).unwrap();
        let view = note.view(PDF_HTML.as_bytes()).unwrap();
        assert!(view.editable_layout());
        for slots in [
            vec![],
            vec![LayoutSlot::Keep(0)],
            vec![LayoutSlot::Keep(0), LayoutSlot::Keep(0)],
            vec![LayoutSlot::New(MixedNoteMediaKind::File)],
            vec![LayoutSlot::NewPdf {
                title: "../new.pdf".into(),
                byte_count: 256,
            }],
            vec![LayoutSlot::NewPdf {
                title: "new.pdf".into(),
                byte_count: 255,
            }],
            vec![LayoutSlot::NewPdf {
                title: "new.pdf".into(),
                byte_count: MAX_FILE as u32 + 1,
            }],
        ] {
            assert!(note.relayout(PDF_HTML.as_bytes(), &view, &slots).is_none());
        }
        let revised = note
            .relayout(
                PDF_HTML.as_bytes(),
                &view,
                &[LayoutSlot::NewPdf {
                    title: "New.pdf".into(),
                    byte_count: MAX_FILE as u32,
                }],
            )
            .unwrap();
        assert!(revised.body.summary.is_empty());
        assert!(
            matches!(revised.media.as_slice(), [LayoutAsset::New(r)] if r.block_index == 0
            && r.html_id == "WeNote_2" && r.kind == MixedNoteMediaKind::File)
        );
    }

    #[test]
    fn favorites_note_layout_pdf_rejects_unbound_or_readonly_rows_without_breaking_read() {
        let html = format!("<p>Keep</p>{PDF_HTML}");
        for rows in [
            PDF_ROW.replace("Report &amp; chart.PDF", "folder/Report.pdf"),
            PDF_ROW.replace(".pdf</datafmt>", "PDF</datafmt>"),
            PDF_ROW.replace(">256</fullsize>", ">255</fullsize>"),
            PDF_ROW.replace(">256</fullsize>", ">25165825</fullsize>"),
            PDF_ROW.replace(
                "</dataitem>",
                "<cdn_thumburl>elsewhere</cdn_thumburl></dataitem>",
            ),
            PDF_ROW
                .replace("cdn_dataurl", "cdndataurl")
                .replace("cdn_datakey", "cdndatakey")
                .replace("fullsize", "datasize"),
            format!("{PDF_ROW}<dataitem datatype='8' htmlid='other'/>"),
            format!("{PDF_ROW}<dataitem datatype='20' htmlid='voice'/>"),
            format!("{PDF_ROW}<dataitem datatype='999' htmlid='unknown'/>"),
        ] {
            let note = source(fixture(&html, &rows).as_bytes()).unwrap();
            let view = note.view(html.as_bytes()).unwrap();
            assert!(!view.editable_layout(), "{rows}");
            assert!(view.editable_text_blocks().is_empty());
        }
        let missing = "<p>Missing PDF object</p>";
        let note = source(fixture(missing, PDF_ROW).as_bytes()).unwrap();
        let view = note.view(missing.as_bytes()).unwrap();
        assert!(!view.editable_layout());
        assert!(view.editable_text_blocks().is_empty());
        let duplicate = format!("{html}{PDF_HTML}");
        assert!(source(fixture(&duplicate, PDF_ROW).as_bytes())
            .unwrap()
            .view(duplicate.as_bytes())
            .is_none());
    }

    #[test]
    fn favorites_note_layout_reorders_retained_roles_and_only_inserts_typed_media() {
        let html = concat!(
            "<html><head><meta charset='utf-8'></head><body><p>A</p> ",
            "<object id='WeNote_1' name='WeNote_1' data-type='2'></object> ",
            "<div><span class='kept'>B</span></div> ",
            "<div><object data-type='4' id='old-video' name='old-video'></object></div>",
            "</body></html>"
        );
        let xml = fixture(
            html,
            concat!(
                "<dataitem datatype='2' htmlid='WeNote_1'/>",
                "<dataitem datatype='4' htmlid='old-video'/>"
            ),
        );
        let source = source(xml.as_bytes()).unwrap();
        let view = source.view(html.as_bytes()).unwrap();
        assert!(view.editable_layout());
        let result = source
            .relayout(
                html.as_bytes(),
                &view,
                &[
                    LayoutSlot::Keep(3),
                    LayoutSlot::Keep(0),
                    LayoutSlot::New(MixedNoteMediaKind::Image),
                    LayoutSlot::Keep(2),
                ],
            )
            .unwrap();
        let rendered = std::str::from_utf8(&result.body.bytes).unwrap();
        assert_eq!(rendered, concat!(
            "<html><head><meta charset='utf-8'></head><body>",
            "<div><object data-type='4' id='old-video' name='old-video'></object></div>",
            "<p>A</p> <object data-type=\"2\" id=\"WeNote_2\" name=\"WeNote_2\" class=\"item item-\"></object>",
            "<div><span class='kept'>B</span></div> </body></html>"
        ));
        assert!(matches!(&result.media[0], LayoutAsset::Existing(id) if id == "old-video"));
        assert!(matches!(&result.media[1], LayoutAsset::New(r)
            if r.html_id == "WeNote_2" && r.block_index == 2 && r.kind == MixedNoteMediaKind::Image));
        assert_eq!(result.body.summary.as_str(), "A\nB");
        for order in [
            vec![0, 1, 2, 3],
            vec![2, 3, 0],
            vec![0, 1, 1, 2],
            vec![0, 3],
            vec![0, 2, 5],
        ] {
            let slots = order.into_iter().map(LayoutSlot::Keep).collect::<Vec<_>>();
            assert!(source.relayout(html.as_bytes(), &view, &slots).is_none());
        }
        let without = source
            .relayout(
                html.as_bytes(),
                &view,
                &[LayoutSlot::Keep(0), LayoutSlot::Keep(2)],
            )
            .unwrap();
        assert!(without.media.is_empty());
    }

    #[test]
    fn favorites_note_rich_layout_preserves_all_anchors_and_raw_markup() {
        const FIRST: &str = "<p>开始</p>";
        const TODO: &str = "<wn-todo checked=\"1\">核对 &#x26; 保存</wn-todo>";
        const DIVIDER: &str = "<hr/>";
        const IMAGE: &str = "<div><object data-type='2' id='WeNote_1' name='WeNote_1'/></div>";
        const VIDEO: &str = "<object data-type='4' id='WeNote_2' name='WeNote_2'></object>";
        const LINK: &str = "<p><a href=\"https://example.invalid/kept\">Keep &amp; link</a></p>";
        const TAIL: &str = "<p>结束</p>";
        const PREFIX: &str = "<html><head><title>Opaque title</title></head><body>";
        const SUFFIX: &str = "</body></html>";
        const ROWS: &str =
            "<dataitem datatype='2' htmlid='WeNote_1'/><dataitem datatype='4' htmlid='WeNote_2'/>";
        let html =
            format!("{PREFIX}{FIRST}\n{TODO}\t{IMAGE}{DIVIDER}{LINK}\r\n{VIDEO}{TAIL}{SUFFIX}");
        let note = source(fixture(&html, ROWS).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert!(view.editable_layout());
        assert!(view.editable_text_blocks().is_empty());
        assert!(view.editable_link_slots().is_empty());
        assert!(!view.can_insert_paragraphs());
        assert!(!view.can_append_links());
        let slots = [
            LayoutSlot::Keep(0),
            LayoutSlot::Keep(5),
            LayoutSlot::Keep(1),
            LayoutSlot::Keep(3),
            LayoutSlot::New(MixedNoteMediaKind::Image),
            LayoutSlot::Keep(2),
            LayoutSlot::Keep(4),
            LayoutSlot::Keep(6),
        ];
        let result = note.relayout(html.as_bytes(), &view, &slots).unwrap();
        let added = "<object data-type=\"2\" id=\"WeNote_3\" name=\"WeNote_3\" class=\"item item-\"></object>";
        let exact = format!(
            "{PREFIX}{FIRST}\n{VIDEO}{TODO}\t{DIVIDER}{added}{IMAGE}{LINK}\r\n{TAIL}{SUFFIX}"
        );
        assert_eq!(result.body.bytes.as_slice(), exact.as_bytes());
        assert!(matches!(
            result.media.as_slice(),
            [LayoutAsset::Existing(video), LayoutAsset::New(added), LayoutAsset::Existing(image)]
                if video == "WeNote_2" && image == "WeNote_1"
                && added.html_id == "WeNote_3" && added.block_index == 4
                && added.kind == MixedNoteMediaKind::Image
        ));
        for order in [
            &[0, 5, 3, 2, 4, 6][..],
            &[0, 1, 5, 2, 4, 6][..],
            &[0, 1, 5, 1, 3, 2, 4, 6][..],
            &[0, 3, 5, 1, 2, 4, 6][..],
        ] {
            let keep = order
                .iter()
                .copied()
                .map(LayoutSlot::Keep)
                .collect::<Vec<_>>();
            assert!(
                note.relayout(html.as_bytes(), &view, &keep).is_none(),
                "{order:?}"
            );
        }
        let equivalent_html = html.replace("&#x26;", "&#038;");
        let other_note = source(fixture(&equivalent_html, ROWS).as_bytes()).unwrap();
        let other_view = other_note.view(equivalent_html.as_bytes()).unwrap();
        assert_eq!(view.blocks, other_view.blocks);
        assert!(note
            .relayout(equivalent_html.as_bytes(), &view, &slots)
            .is_none());
        assert!(note
            .relayout(html.as_bytes(), &other_view, &slots)
            .is_none());
        let unauthenticated = note.analyze(html.as_bytes()).unwrap();
        assert!(note
            .relayout(html.as_bytes(), &unauthenticated, &slots)
            .is_none());
    }

    #[test]
    fn favorites_note_rich_layout_rejects_noncanonical_structure_without_losing_read() {
        const IMAGE: &str = "<object data-type='2' id='photo' name='photo'/>";
        const ROWS: &str = "<dataitem datatype='2' htmlid='photo'/>";
        for original in [
            "<wn-todo checked='0'>Single quotes</wn-todo>",
            "<div><wn-todo checked=\"0\">Nested task</wn-todo></div>",
            "<wn-todo checked=\"1\">One<br/>Two</wn-todo>",
            "<hr>",
            "<hr />",
            "<div><hr/></div>",
            "<wn-todo checked=\"0\">Keep</wn-todo><p></p><hr/>",
            "<wn-todo checked=\"0\">Keep</wn-todo><!-- preserve --><hr/>",
        ] {
            let html = format!("<html><head></head><body>{original}{IMAGE}</body></html>");
            let note = source(fixture(&html, ROWS).as_bytes()).unwrap();
            let view = note.view(html.as_bytes()).unwrap();
            assert!(view.blocks.iter().any(is_layout_structural), "{original}");
            assert!(!view.editable_layout(), "{original}");
            assert!(
                note.relayout(
                    html.as_bytes(),
                    &view,
                    &[
                        LayoutSlot::Keep(0),
                        LayoutSlot::New(MixedNoteMediaKind::Video)
                    ]
                )
                .is_none(),
                "{original}"
            );
        }
    }

    #[test]
    fn favorites_note_structured_text_seals_and_preserves_every_other_span() {
        let (location, location_row) = editable_location_fixture();
        let pdf = PDF_HTML.replace("WeNote_1", "WeNote_3");
        let pdf_row = PDF_ROW.replace("WeNote_1", "WeNote_3");
        let html = format!(
            "<html><head><title>Opaque title</title></head><body><p>最初</p>\r\n\
             <wn-todo checked=\"1\">核对 &#x26; 保存</wn-todo>\t\
             <object data-type='2' id='WeNote_2' name='WeNote_2'/>\
             <hr/><p><a href=\"https://example.invalid/a?x=1&amp;y=2\">资料 &amp; 说明</a></p>\
             {pdf}{location}<object data-type='4' id='WeNote_4' name='WeNote_4'/>\
             <p>结束</p></body></html>"
        );
        let rows = format!(
            "<dataitem datatype='2' htmlid='WeNote_2'/>{pdf_row}{location_row}\
             <dataitem datatype='4' htmlid='WeNote_4'/>"
        );
        let summary = "最初\n核对 & 保存\n资料 & 说明\n结束";
        let note = source(structured_text_fixture(&html, &rows, summary).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert!(view.editable_layout());
        assert_eq!(view.editable_text_blocks(), [0, 8]);
        assert_eq!(view.editable_todo_indices(), [1]);
        assert_eq!(
            view.editable_link_slots(),
            [NoteLinkSlot { block: 4, run: 0 }]
        );
        assert!(view.can_remove_links());
        assert!(view.can_append_links());
        assert!(!view.can_insert_paragraphs());

        let changes = [
            TextReplacement {
                block: 0,
                text: "新版 <第一行>\r\n二 & 三".into(),
            },
            TextReplacement {
                block: 8,
                text: "新结尾".into(),
            },
        ];
        let revised = note.revise(html.as_bytes(), &view, &changes).unwrap();
        let exact = html
            .replace("<p>最初</p>", "<p>新版 &lt;第一行&gt;<br/>二 &amp; 三</p>")
            .replace("<p>结束</p>", "<p>新结尾</p>");
        assert_eq!(revised.bytes.as_slice(), exact.as_bytes());
        assert_eq!(
            revised.summary.as_str(),
            "新版 <第一行>\n二 & 三\n核对 & 保存\n资料 & 说明\n新结尾"
        );
        let projected = note.analyze(&revised.bytes).unwrap();
        assert_eq!(projected.blocks[1..8], view.blocks[1..8]);
        assert_eq!(projected.inline_blocks, view.inline_blocks);
        assert_eq!(projected.location_blocks, view.location_blocks);
        assert_eq!(note.inline_original(&view, 5).unwrap().len(), 256);

        let alternate = html.replace("&#x26;", "&#038;");
        let other = source(structured_text_fixture(&alternate, &rows, summary).as_bytes()).unwrap();
        let other_view = other.view(alternate.as_bytes()).unwrap();
        assert_eq!(other_view.blocks, view.blocks);
        assert_eq!(other_view.editable, view.editable);
        assert!(note
            .revise(html.as_bytes(), &other_view, &changes)
            .is_none());
        assert!(note.revise(alternate.as_bytes(), &view, &changes).is_none());
        assert!(note
            .revise(
                html.as_bytes(),
                &note.analyze(html.as_bytes()).unwrap(),
                &changes
            )
            .is_none());
        for (block, text) in [
            (1, "cannot rewrite task"),
            (2, "not image"),
            (3, "not divider"),
            (4, "not link"),
            (5, "not PDF"),
            (6, "not location"),
            (7, "not video"),
            (0, " \r\n "),
            (0, "最初"),
        ] {
            assert!(
                note.revise(
                    html.as_bytes(),
                    &view,
                    &[TextReplacement {
                        block,
                        text: text.into()
                    }]
                )
                .is_none(),
                "{block}: {text:?}"
            );
        }
    }

    #[test]
    fn favorites_note_structured_text_requires_exact_unambiguous_paired_summary() {
        let html = "<p>Start</p><wn-todo checked=\"0\">Task &amp; note</wn-todo><hr/><p><a href=\"https://example.invalid/\">Link</a></p>";
        let summary = "Start\nTask & note\nLink";
        let canonical = structured_text_fixture(html, "", summary);
        let valid = source(canonical.as_bytes())
            .unwrap()
            .view(html.as_bytes())
            .unwrap();
        assert_eq!(valid.editable_text_blocks(), [0]);

        let mismatches = [
            (fixture(html, ""), true),
            (structured_text_fixture(html, "", "Start\nLink"), true),
            (structured_text_fixture(html, "", "Start\nTask & noteLink"), true),
            (canonical.replace("</desc>", "</desc><desc>extra</desc>"), true),
            (canonical.replace("</desc>", "</desc><desc xmlns='urn:x'>extra</desc>"), true),
            (canonical.replace("<desc>Start", "<desc><!-- extra -->Start"), true),
            (canonical.replace("<datadesc>Start", "<datadesc>Other"), true),
            (canonical.replace("</datadesc>", "</datadesc><datadesc>extra</datadesc>"), true),
            (canonical.replace("<datadesc>", "<datadesc lang='test'>"), true),
            (canonical.replace("<datadesc>", "<datadesc xmlns='urn:x'>"), true),
            (canonical.replace("<datalist>", "<datalist><dataitem datatype='1' htmlid='-1'><datadesc>shadow</datadesc></dataitem>"), false),
            (canonical.replace("</datalist>", "</datalist><other><dataitem datatype='1' htmlid='-1'/></other>"), true),
        ];
        for (xml, layout) in mismatches {
            let note = source(xml.as_bytes()).unwrap();
            let view = note.view(html.as_bytes()).unwrap();
            assert_eq!(view.blocks, valid.blocks);
            assert_eq!(view.editable_layout(), layout);
            assert!(view.editable_text_blocks().is_empty());
            assert!(note
                .revise(
                    html.as_bytes(),
                    &view,
                    &[TextReplacement {
                        block: 0,
                        text: "Update".into()
                    }]
                )
                .is_none());
        }
    }

    #[test]
    fn favorites_note_structured_text_caps_atomically_and_only_allows_canonical_paragraphs() {
        let long = "x".repeat(1019);
        let html = format!("<p>{long}</p><wn-todo checked=\"0\">界界</wn-todo><hr/>");
        let summary = format!("{long}\n界");
        assert_eq!(summary.len(), 1023); // the next scalar crosses 1024.
        let note = source(structured_text_fixture(&html, "", &summary).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        let result = note
            .revise(
                html.as_bytes(),
                &view,
                &[TextReplacement {
                    block: 0,
                    text: "新".into(),
                }],
            )
            .unwrap();
        assert_eq!(result.summary.as_str(), "新\n界界");
        let unclipped = format!("{long}\n界界");
        let too_long = source(structured_text_fixture(&html, "", &unclipped).as_bytes()).unwrap();
        assert!(too_long
            .view(html.as_bytes())
            .unwrap()
            .editable_text_blocks()
            .is_empty());

        for body in [
            "<div>Start</div><hr/>",
            "<p class='r'>Start</p><hr/>",
            "<div><p>Start</p></div><hr/>",
            "<p>Start</p><hr >",
            "<p>Start</p><hr/><p></p>",
        ] {
            let note = source(structured_text_fixture(body, "", "Start").as_bytes()).unwrap();
            let view = note.view(body.as_bytes()).unwrap();
            assert!(view.editable_text_blocks().is_empty(), "{body}");
        }
    }

    #[test]
    fn favorites_note_structured_link_edits_existing_runs_and_preserves_all_other_bytes() {
        let (location, location_row) = editable_location_fixture();
        let pdf = PDF_HTML.replace("WeNote_1", "WeNote_3");
        let pdf_row = PDF_ROW.replace("WeNote_1", "WeNote_3");
        let html = format!(
            "<html><head><title>Opaque title</title></head><body><p>Title</p>\r\n\
             <wn-todo checked=\"1\">Task &#x26; keep</wn-todo>\t\
             <object data-type='2' id='WeNote_2' name='WeNote_2'/><hr/>\
             <p>See &#x26; <a href=\"https://example.invalid/one?x=1&#38;y=2\">First &amp; more</a> / \
             <a href=\"https://example.invalid/two\">Second &#x26; keep</a> now.</p>\
             {pdf}{location}<object data-type='4' id='WeNote_4' name='WeNote_4'/></body></html>"
        );
        let rows = format!(
            "<dataitem datatype='2' htmlid='WeNote_2'/>{pdf_row}{location_row}\
             <dataitem datatype='4' htmlid='WeNote_4'/>"
        );
        let summary = "Title\nTask & keep\nSee & First & more / Second & keep now.";
        let note = source(structured_text_fixture(&html, &rows, summary).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(
            view.editable_link_slots(),
            [
                NoteLinkSlot { block: 4, run: 1 },
                NoteLinkSlot { block: 4, run: 3 }
            ]
        );
        assert!(view.block_body.is_some());
        assert_eq!(view.link_body, view.block_body);
        assert!(view.editable_layout());
        assert!(view.can_append_links());
        assert!(view.can_remove_links());

        let address_only = LinkReplacement {
            block: 4,
            run: 3,
            text: "Second & keep".into(),
            address: "https://example.invalid/update?x=3&y=4".into(),
        };
        let (revised, changed) = note
            .revise_links(html.as_bytes(), &view, &[address_only])
            .unwrap();
        assert!(!changed);
        assert_eq!(revised.summary.as_str(), summary);
        let exact = html.replace(
            "https://example.invalid/two",
            "https://example.invalid/update?x=3&amp;y=4",
        );
        assert_eq!(revised.bytes.as_slice(), exact.as_bytes());

        let label_only = LinkReplacement {
            block: 4,
            run: 1,
            text: "New <name> & guide".into(),
            address: "https://example.invalid/one?x=1&y=2".into(),
        };
        let (revised, changed) = note
            .revise_links(html.as_bytes(), &view, &[label_only])
            .unwrap();
        assert!(changed);
        let exact = html.replace("First &amp; more", "New &lt;name&gt; &amp; guide");
        assert_eq!(revised.bytes.as_slice(), exact.as_bytes());
        assert_eq!(
            revised.summary.as_str(),
            "Title\nTask & keep\nSee & New <name> & guide / Second & keep now."
        );
        let projected = note.analyze(&revised.bytes).unwrap();
        assert_eq!(projected.blocks[..4], view.blocks[..4]);
        assert_eq!(projected.blocks[5..], view.blocks[5..]);
        assert_eq!(projected.inline_blocks, view.inline_blocks);
        assert_eq!(projected.location_blocks, view.location_blocks);
        assert_eq!(projected.editable_link_slots(), view.editable_link_slots());
    }

    #[test]
    fn favorites_note_structured_link_denies_wrong_views_and_unproven_shapes() {
        let html = "<p>Begin</p><wn-todo checked=\"0\">Task &#x26; save</wn-todo><hr/><p><a href=\"https://example.invalid/\">Link</a></p>";
        let summary = "Begin\nTask & save\nLink";
        let revision = source(structured_text_fixture(html, "", summary).as_bytes()).unwrap();
        let view = revision.view(html.as_bytes()).unwrap();
        assert_eq!(
            view.editable_link_slots(),
            [NoteLinkSlot { block: 3, run: 0 }]
        );
        let change = || LinkReplacement {
            block: 3,
            run: 0,
            text: "Updated".into(),
            address: "https://example.invalid/new".into(),
        };

        let alternate = html.replace("&#x26;", "&#038;");
        let other = source(structured_text_fixture(&alternate, "", summary).as_bytes()).unwrap();
        let other_view = other.view(alternate.as_bytes()).unwrap();
        assert_eq!(other_view.blocks, view.blocks);
        assert_eq!(
            other_view.editable_links.keys().collect::<Vec<_>>(),
            view.editable_links.keys().collect::<Vec<_>>()
        );
        assert_ne!(other_view.link_body, view.link_body);
        assert!(revision
            .revise_links(html.as_bytes(), &other_view, &[change()])
            .is_none());
        assert!(revision
            .revise_links(alternate.as_bytes(), &view, &[change()])
            .is_none());
        let unverified = revision.analyze(html.as_bytes()).unwrap();
        assert!(revision
            .revise_links(html.as_bytes(), &unverified, &[change()])
            .is_none());
        for entry in [
            LinkReplacement {
                address: "javascript:evil()".into(),
                ..change()
            },
            LinkReplacement {
                address: "https://user@example.invalid/".into(),
                ..change()
            },
            LinkReplacement {
                text: "A\nB".into(),
                ..change()
            },
            LinkReplacement {
                text: "".into(),
                ..change()
            },
            LinkReplacement {
                block: 1,
                ..change()
            },
        ] {
            assert!(revision
                .revise_links(html.as_bytes(), &view, &[entry])
                .is_none());
        }
        let mismatched =
            source(structured_text_fixture(html, "", "Begin\nLink").as_bytes()).unwrap();
        let read_only = mismatched.view(html.as_bytes()).unwrap();
        assert_eq!(read_only.blocks, view.blocks);
        assert!(read_only.editable_layout());
        assert!(read_only.editable_link_slots().is_empty() && read_only.link_body.is_none());
        assert!(mismatched
            .revise_links(html.as_bytes(), &view, &[change()])
            .is_none());
        for body in [
            html.replace("<hr/>", "<hr >"),
            html.replace("<p><a", "<p class='unproven'><a"),
            html.replace("\">Link</a>", "\" wn-link-group=\"1\">Link</a>"),
        ] {
            let note = source(structured_text_fixture(&body, "", summary).as_bytes()).unwrap();
            let readonly = note.view(body.as_bytes()).unwrap();
            assert!(readonly.editable_link_slots().is_empty());
            assert!(!readonly.can_remove_links());
            assert!(note
                .revise_links(body.as_bytes(), &readonly, &[change()])
                .is_none());
        }

        let plain = "<p><a href=\"https://example.invalid/\">Link</a></p>";
        let plain_note = source(fixture(plain, "").as_bytes()).unwrap();
        let plain_view = plain_note.view(plain.as_bytes()).unwrap();
        assert!(plain_view.can_append_links() && plain_view.can_remove_links());
    }

    #[test]
    fn favorites_note_structured_link_structure_removes_unwraps_and_appends_exactly() {
        let (location, location_row) = editable_location_fixture();
        let pdf = PDF_HTML.replace("WeNote_1", "WeNote_3");
        let pdf_row = PDF_ROW.replace("WeNote_1", "WeNote_3");
        const DROP: &str = "<p> \t<a href=\"https://example.invalid/one\">Kill one</a>\r\n<a href=\"https://example.invalid/two\">Kill two</a> </p>";
        const UNWRAP: &str = "<a href=\"https://example.invalid/three\">Unwrap &#38; label</a>";
        let html = format!(
            "<html><head><title>Opaque title</title></head><body><p>Title</p>\r\n\
             <wn-todo checked=\"1\">Task &#x26; keep</wn-todo>\t\
             <object data-type='2' id='WeNote_2' name='WeNote_2'/><hr/>\
             \n{DROP}\r\n<p>Keep &#x26; {UNWRAP} / \
             <a href=\"https://example.invalid/other?x=1&#38;y=2\">Other &#x26; link</a>.</p>\
             {pdf}{location}<object data-type='4' id='WeNote_4' name='WeNote_4'/>\t</body></html>"
        );
        let rows = format!(
            "<dataitem datatype='2' htmlid='WeNote_2'/>{pdf_row}{location_row}\
             <dataitem datatype='4' htmlid='WeNote_4'/>"
        );
        let summary =
            "Title\nTask & keep\nKill one\nKill two\nKeep & Unwrap & label / Other & link.";
        let note = source(structured_text_fixture(&html, &rows, summary).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(
            view.editable_link_slots(),
            [
                NoteLinkSlot { block: 4, run: 0 },
                NoteLinkSlot { block: 4, run: 2 },
                NoteLinkSlot { block: 5, run: 1 },
                NoteLinkSlot { block: 5, run: 3 },
            ]
        );
        assert!(view.can_append_links() && view.can_remove_links());
        assert!(!view.can_insert_paragraphs() && view.removable_paragraphs().is_empty());
        let revised = note
            .revise_link_structure(
                html.as_bytes(),
                &view,
                &[LinkAddition {
                    text: "Appended <name>".into(),
                    address: "https://example.invalid/new?x=3&y=4".into(),
                }],
                &[
                    LinkRemoval {
                        block: 4,
                        run: 0,
                        keep_text: false,
                    },
                    LinkRemoval {
                        block: 4,
                        run: 2,
                        keep_text: false,
                    },
                    LinkRemoval {
                        block: 5,
                        run: 1,
                        keep_text: true,
                    },
                ],
            )
            .unwrap();
        let exact = html.replace(DROP, "").replace(UNWRAP, "Unwrap &#38; label").replace(
            "</body>",
            "<p><a href=\"https://example.invalid/new?x=3&amp;y=4\">Appended &lt;name&gt;</a></p></body>",
        );
        assert_eq!(revised.bytes.as_slice(), exact.as_bytes());
        assert_eq!(
            revised.summary.as_str(),
            "Title\nTask & keep\nKeep & Unwrap & label / Other & link.\nAppended <name>"
        );
        let reparsed = note.analyze(&revised.bytes).unwrap();
        assert!(reparsed.editable_layout());
        assert_eq!(reparsed.blocks[..4], view.blocks[..4]);
        assert_eq!(reparsed.blocks[5..8], view.blocks[6..9]);
        assert_eq!(reparsed.inline_blocks.get(&5), view.inline_blocks.get(&6));
        assert_eq!(
            reparsed.location_blocks.get(&6),
            view.location_blocks.get(&7)
        );
        assert!(note
            .revise_paragraph_structure(
                html.as_bytes(),
                &view,
                &[ParagraphInsertion {
                    before: 0,
                    text: "Unauthorized paragraph route".into()
                }],
                &[]
            )
            .is_none());
    }

    #[test]
    fn favorites_note_structured_link_structure_preserves_inert_raw_markup_and_summary() {
        const ANCHOR: &str = "<a href=\"https://example.invalid/\">Link</a>";
        for wrapper in [
            format!("<p><i></i> {ANCHOR} </p>"),
            format!("<p>&#32; {ANCHOR} </p>"),
            format!("<div> {ANCHOR} </div>"),
            format!("<p><br/> {ANCHOR} </p>"),
        ] {
            let html = format!("<wn-todo checked=\"0\">Task</wn-todo><hr/>{wrapper}");
            let note = source(structured_text_fixture(&html, "", "Task\nLink").as_bytes()).unwrap();
            let view = note.view(html.as_bytes()).unwrap();
            assert!(
                view.can_append_links() && view.can_remove_links(),
                "{wrapper}"
            );
            assert!(
                note.revise_link_structure(
                    html.as_bytes(),
                    &view,
                    &[],
                    &[LinkRemoval {
                        block: 2,
                        run: 0,
                        keep_text: false
                    },]
                )
                .is_none(),
                "{wrapper}"
            );
            let unwrapped = note
                .revise_link_structure(
                    html.as_bytes(),
                    &view,
                    &[],
                    &[LinkRemoval {
                        block: 2,
                        run: 0,
                        keep_text: true,
                    }],
                )
                .unwrap();
            assert_eq!(
                unwrapped.bytes.as_slice(),
                html.replace(ANCHOR, "Link").as_bytes()
            );
            assert_eq!(unwrapped.summary.as_str(), "Task\nLink");
        }
        let with_comment = format!(
            "<wn-todo checked=\"0\">Task</wn-todo><hr/><p> {ANCHOR} <!-- keep comment --> </p>"
        );
        let note =
            source(structured_text_fixture(&with_comment, "", "Task\nLink").as_bytes()).unwrap();
        let view = note.view(with_comment.as_bytes()).unwrap();
        assert!(matches!(
            view.blocks.as_slice(),
            [Block::Todo { .. }, Block::Divider, Block::LinkedText { .. }]
        ));
        assert!(!view.can_append_links() && !view.can_remove_links());
        assert!(note
            .revise_link_structure(
                with_comment.as_bytes(),
                &view,
                &[],
                &[LinkRemoval {
                    block: 2,
                    run: 0,
                    keep_text: false
                },]
            )
            .is_none());
        let html = format!("<hr/><p>{ANCHOR}</p>");
        let note = source(structured_text_fixture(&html, "", "Link").as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert!(view.can_remove_links());
        assert!(note
            .revise_link_structure(
                html.as_bytes(),
                &view,
                &[],
                &[LinkRemoval {
                    block: 1,
                    run: 0,
                    keep_text: false
                },]
            )
            .is_none()); // A divider alone cannot take the summary-less path here.
    }

    #[test]
    fn favorites_note_structured_link_structure_append_requires_fresh_layout_and_exact_summary() {
        let html = "<wn-todo checked=\"1\">Task &#x26; note</wn-todo><hr/> \t";
        let summary = "Task & note";
        let note = source(structured_text_fixture(html, "", summary).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert!(view.can_append_links() && !view.can_remove_links());
        assert!(!view.can_insert_paragraphs());
        let append = || LinkAddition {
            text: "First link".into(),
            address: "https://example.invalid/new".into(),
        };
        let added = note
            .revise_link_structure(html.as_bytes(), &view, &[append()], &[])
            .unwrap();
        assert_eq!(added.bytes.as_slice(), "<wn-todo checked=\"1\">Task &#x26; note</wn-todo><hr/><p><a href=\"https://example.invalid/new\">First link</a></p> \t".as_bytes());
        assert_eq!(added.summary.as_str(), "Task & note\nFirst link");
        let alternate = html.replace("&#x26;", "&#038;");
        let other = source(structured_text_fixture(&alternate, "", summary).as_bytes()).unwrap();
        let other_view = other.view(alternate.as_bytes()).unwrap();
        assert_eq!(view.blocks, other_view.blocks);
        assert!(note
            .revise_link_structure(html.as_bytes(), &other_view, &[append()], &[])
            .is_none());
        assert!(note
            .revise_link_structure(
                html.as_bytes(),
                &note.analyze(html.as_bytes()).unwrap(),
                &[append()],
                &[]
            )
            .is_none());
        for (body, xml) in [
            (html.to_owned(), fixture(html, "")),
            (
                html.to_owned(),
                structured_text_fixture(html, "", "Different old summary"),
            ),
            (
                html.replace("<hr/>", "<hr >"),
                structured_text_fixture(&html.replace("<hr/>", "<hr >"), "", summary),
            ),
        ] {
            let other = source(xml.as_bytes()).unwrap();
            let read_only = other.view(body.as_bytes()).unwrap();
            assert_eq!(read_only.blocks, view.blocks);
            assert!(!read_only.can_append_links() && read_only.link_body.is_none());
            assert!(other
                .revise_link_structure(body.as_bytes(), &read_only, &[append()], &[])
                .is_none());
        }
    }

    #[test]
    fn favorites_note_layout_is_not_admitted_if_a_section_cannot_be_moved_losslessly() {
        for html in [
            "<div>Text<object id='pic' name='pic' data-type='2'></object></div>",
            "<p>A</p><!-- annotations --><object id='pic' name='pic' data-type='2'></object>",
            "Raw text<object id='pic' name='pic' data-type='2'></object>",
        ] {
            let xml = fixture(html, "<dataitem datatype='2' htmlid='pic'/>");
            let source = source(xml.as_bytes()).unwrap();
            let view = source.view(html.as_bytes()).unwrap();
            assert!(!view.editable_layout(), "{html}");
        }
    }

    #[test]
    fn favorites_note_media_only_remains_summary_free_and_cannot_be_cleared() {
        let image = "<div><object data-type='2' id='image' name='image'></object></div>";
        let video = "<object data-type='4' id='video' name='video'></object>";
        let html = format!("{image}{video}");
        let xml = fixture(
            &html,
            "<dataitem datatype='2' htmlid='image'/><dataitem datatype='4' htmlid='video'/>",
        );
        let source = source(xml.as_bytes()).unwrap();
        let view = source.view(html.as_bytes()).unwrap();
        assert_eq!(
            view.blocks,
            [Block::Image { position: 1 }, Block::Video { position: 2 }]
        );
        assert!(view.editable_layout());
        assert!(view.editable_text_blocks().is_empty());
        let revised = source
            .relayout(html.as_bytes(), &view, &[LayoutSlot::Keep(1)])
            .unwrap();
        assert_eq!(revised.body.bytes.as_slice(), video.as_bytes());
        assert!(revised.body.summary.is_empty());
        assert!(matches!(revised.media.as_slice(), [LayoutAsset::Existing(id)] if id == "video"));
        assert!(source.relayout(html.as_bytes(), &view, &[]).is_none());
        assert!(source
            .revise(
                html.as_bytes(),
                &view,
                &[TextReplacement {
                    block: 0,
                    text: "not text".into()
                }]
            )
            .is_none());
    }

    #[test]
    fn favorites_note_shows_bound_readonly_inline_assets_without_shifting_playable_positions() {
        let html = concat!(
            "<p>Before</p><object data-type='3' id='ownvoice' name='ownvoice'/>",
            "<object data-type='2' id='preview' name='preview'/>",
            "<div><object data-type='8' id='file' name='file'/></div>",
            "<object data-type='4' id='movie' name='movie'/>",
            "<object data-type='20' id='chatvoice' name='chatvoice'/><p>After</p>"
        );
        let assets = concat!(
            "<dataitem datatype='3' htmlid='ownvoice'><datafmt>.SILK</datafmt><datasize>200</datasize>",
            "<cdn_dataurl>private-voice-locator</cdn_dataurl><cdn_datakey>private-voice-key</cdn_datakey></dataitem>",
            "<dataitem datatype='2' htmlid='preview'/>",
            "<dataitem datatype='8' htmlid='file'><datatitle>Report &amp; chart</datatitle><datafmt>PDF</datafmt>",
            "<fullsize>5057</fullsize></dataitem>",
            "<dataitem datatype='4' htmlid='movie'/>",
            "<dataitem datatype='20' htmlid='chatvoice'><datafmt>PRIVATE/token</datafmt>",
            "<fullsize>400</fullsize><datasize>500</datasize></dataitem>"
        );
        let xml = fixture(html, assets);
        let source = source(xml.as_bytes()).unwrap();
        let view = source.view(html.as_bytes()).unwrap();
        assert!(!view.editable_layout());
        assert!(view.editable_text_blocks().is_empty());
        assert_eq!(
            view.blocks,
            [
                Block::Text {
                    text: "Before".into()
                },
                Block::Attachment {
                    attachment_type: InlineKind::Voice,
                    title: String::new(),
                    format: Some("silk".into()),
                    byte_count: Some(200),
                    openable: false,
                },
                Block::Image { position: 1 },
                Block::Attachment {
                    attachment_type: InlineKind::File,
                    title: "Report & chart".into(),
                    format: Some("pdf".into()),
                    byte_count: Some(5057),
                    openable: false,
                },
                Block::Video { position: 2 },
                Block::Attachment {
                    attachment_type: InlineKind::ChatVoice,
                    title: String::new(),
                    format: None,
                    byte_count: None,
                    openable: false,
                },
                Block::Text {
                    text: "After".into()
                },
            ]
        );
        let wire = serde_json::to_string(&view.blocks).unwrap();
        assert!(
            wire.contains("\"attachmentType\":\"chat_voice\"")
                && wire.contains("\"byteCount\":5057")
        );
        for secret in [
            "private-voice-locator",
            "private-voice-key",
            "ownvoice",
            "PRIVATE/token",
            "WeNoteHtmlFile",
        ] {
            assert!(!wire.contains(secret), "{secret}");
        }
        let wrong_type = html.replace("data-type='20'", "data-type='3'");
        let invalid = fixture(&wrong_type, assets);
        assert!(super::source(invalid.as_bytes())
            .unwrap()
            .view(wrong_type.as_bytes())
            .is_none());
    }

    #[test]
    fn favorites_note_chat_voice_opens_only_the_bound_readonly_silk_original() {
        let html = concat!(
            "<p>Before</p><object data-type='2' id='preview' name='preview'/>",
            "<object data-type='20' id='chat' name='chat'/>",
            "<object data-type='4' id='movie' name='movie'/><p>After</p>"
        );
        let chat = concat!(
            "<dataitem datatype='20' htmlid='chat' dataid='private-chat-key-id'>",
            "<datatitle>Chat recording</datatitle><datafmt>.SILK</datafmt>",
            "<cdn_dataurl>private-recording-locator</cdn_dataurl>",
            "<cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey>",
            "<fullsize>120</fullsize><fullmd5>0123456789abcdef0123456789abcdef</fullmd5>",
            "<cdn_encryver>0</cdn_encryver></dataitem>"
        );
        let assets = |voice: &str| {
            format!("{voice}<dataitem datatype='4' htmlid='movie'/><dataitem datatype='2' htmlid='preview'/>")
        };
        let xml = fixture(html, &assets(chat));
        let note = source(xml.as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(
            view.blocks[2],
            Block::Attachment {
                attachment_type: InlineKind::ChatVoice,
                title: "Chat recording".into(),
                format: Some("silk".into()),
                byte_count: Some(120),
                openable: true,
            }
        );
        assert!(view.has_openable_originals());
        assert!(!view.editable_layout());
        assert!(!view.can_append_links());
        assert!(view.editable_link_slots().is_empty());
        assert!(view.editable_text_blocks().is_empty());
        assert_eq!(view.blocks[1], Block::Image { position: 2 });
        assert_eq!(view.blocks[3], Block::Video { position: 1 });
        let original = note.inline_original(&view, 2).unwrap();
        assert_eq!(original.kind(), InlineKind::ChatVoice);
        assert_eq!(original.len(), 120);
        assert!(note.inline_original(&view, 1).is_none());
        assert!(note.inline_original(&view, 3).is_none());
        let safe = serde_json::to_string(&view.blocks).unwrap();
        for private in [
            "private-chat-key-id",
            "private-recording-locator",
            "00112233445566778899aabbccddeeff",
            "0123456789abcdef0123456789abcdef",
        ] {
            assert!(!safe.contains(private));
        }
        for other in [
            chat.replace(".SILK", "spx"),
            chat.replace("<datafmt>.SILK</datafmt>", ""),
            chat.replace("<datafmt>", "<datafmt xmlns='urn:other'>"),
            chat.replace("120", "2097153"),
            chat.replace("120", "9"),
            chat.replace(
                "0123456789abcdef0123456789abcdef",
                "00000000000000000000000000000000",
            ),
            chat.replace("<cdn_encryver>0", "<cdn_encryver>1"),
            chat.replace("cdn_dataurl", "cdndataurl")
                .replace("cdn_datakey", "cdndatakey")
                .replace("fullsize", "datasize"),
            chat.replace("</dataitem>", "<datasize>120</datasize></dataitem>"),
            chat.replace(
                "</dataitem>",
                "<aside><fullsize>120</fullsize></aside></dataitem>",
            ),
            format!("{chat}<aside><dataitem datatype='20' htmlid='chat'/></aside>"),
        ] {
            let invalid = source(fixture(html, &assets(&other)).as_bytes()).unwrap();
            let readonly = invalid.view(html.as_bytes()).unwrap();
            assert!(!readonly.has_openable_originals(), "{other}");
            assert!(invalid.inline_original(&readonly, 2).is_none(), "{other}");
        }
        let duplicate = html
            .replace("id='movie' name='movie'", "id='chat' name='chat'")
            .replace("data-type='4'", "data-type='20'");
        let invalid = source(fixture(&duplicate, &assets(chat)).as_bytes()).unwrap();
        assert!(invalid.view(duplicate.as_bytes()).is_none());
        assert!(source(xml.replace("type='18'", "type='20'").as_bytes()).is_none());
    }

    #[test]
    fn favorites_note_original_attachment_is_bound_to_the_verified_block_and_kind() {
        let html = concat!(
            "<p>Before</p><object data-type='8' id='report' name='report'/>",
            "<object data-type='20' id='chat' name='chat'/>",
            "<object data-type='3' id='recording' name='recording'/>"
        );
        let row = |id: &str, kind, extension: &str| {
            format!(
            "<dataitem datatype='{kind}' htmlid='{id}' dataid='{id}-data'><datafmt>{extension}</datafmt>\
             <cdndataurl>{id}-locator</cdndataurl><cdndatakey>00112233445566778899aabbccddeeff</cdndatakey>\
             <datasize>32</datasize><fullmd5>00112233445566778899aabbccddeeff</fullmd5></dataitem>"
        )
        };
        let assets = format!(
            "{}{}{}",
            row("recording", 3, ".SILK"),
            row("chat", 20, ".silk"),
            row("report", 8, "pdf")
        );
        let xml = fixture(html, &assets);
        let note = source(xml.as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert!(view.has_openable_originals());
        assert!(!view.editable_layout());
        assert!(note.inline_original(&view, 0).is_none());
        assert!(note.inline_original(&view, 2).is_none());
        assert_eq!(
            note.inline_original(&view, 1).unwrap().kind(),
            InlineKind::File
        );
        assert_eq!(
            note.inline_original(&view, 3).unwrap().kind(),
            InlineKind::Voice
        );
        assert_eq!(note.inline_original(&view, 3).unwrap().len(), 32);
        assert!(note
            .view(html.replace("Before", "Other").as_bytes())
            .is_none());
        for invalid in [
            xml.replace("recording-locator", "/downloadstorage"),
            xml.replace("<datafmt>.SILK</datafmt>", "<datafmt>spx</datafmt>"),
            xml.replace("<datasize>32", "<datasize>2097153"),
            xml.replace(
                "<fullmd5>00112233445566778899aabbccddeeff",
                "<fullmd5>missing",
            ),
        ] {
            let invalid = source(invalid.as_bytes()).unwrap();
            let invalid_view = invalid.view(html.as_bytes()).unwrap();
            assert!(invalid.inline_original(&invalid_view, 3).is_none());
        }
    }

    #[test]
    fn favorites_note_edit_patches_only_verified_ranges_without_touching_media_or_markup() {
        let html = concat!(
            " \u{feff}<!DOCTYPE html> <html><head><meta charset='utf-8'></head><body>",
            "<p>旧&nbsp;消息<br>next</p>",
            "<object id='image' name='image' class='item item-' data-type='2'></object>",
            "<div><span class='highlight'>Styled</span></div>",
            "<p>Keep<!-- hidden marker --> comment</p><div>Last</div></body></html>  "
        );
        let xml = fixture(html, "<dataitem datatype='2' htmlid='image'/>");
        let source = source(xml.as_bytes()).unwrap();
        let view = source.view(html.as_bytes()).unwrap();
        assert_eq!(view.editable_text_blocks(), [0, 4]);
        let edits = [
            TextReplacement {
                block: 0,
                text: "A & <script>\r\n新".into(),
            },
            TextReplacement {
                block: 4,
                text: String::new(),
            },
        ];
        let revised = source.revise(html.as_bytes(), &view, &edits).unwrap();
        let expected = html
            .replace("旧&nbsp;消息<br>next", "A &amp; &lt;script&gt;<br/>新")
            .replace("<div>Last</div>", "<div></div>");
        assert_eq!(revised.bytes.as_slice(), expected.as_bytes());
        assert_eq!(
            revised.summary.as_str(),
            "A & <script>\n新\nStyled\nKeep comment"
        );
        for block in [1, 2, 3, 5] {
            assert!(source
                .revise(
                    html.as_bytes(),
                    &view,
                    &[TextReplacement {
                        block,
                        text: "not an editable range".into()
                    }]
                )
                .is_none());
        }
        assert!(source
            .revise(
                html.as_bytes(),
                &view,
                &[TextReplacement {
                    block: 0,
                    text: "hidden \u{202e}".into()
                }]
            )
            .is_none());
        assert!(source
            .revise(
                html.as_bytes(),
                &view,
                &[TextReplacement {
                    block: 0,
                    text: "x".repeat(8193)
                }]
            )
            .is_none());
    }

    #[test]
    fn favorites_note_edit_rebase_digest_includes_exact_cloud_revision_and_fragment_offsets() {
        let html = "<div>&nbsp;Before</div><p>Block 2</p>";
        let xml = fixture(html, "");
        let source = source(xml.as_bytes()).unwrap();
        let view = source.view(html.as_bytes()).unwrap();
        assert_eq!(view.editable_text_blocks(), [0, 1]);
        let revised = source
            .revise(
                html.as_bytes(),
                &view,
                &[TextReplacement {
                    block: 1,
                    text: "Changed".into(),
                }],
            )
            .unwrap();
        assert_eq!(
            revised.bytes.as_slice(),
            b"<div>&nbsp;Before</div><p>Changed</p>"
        );
        let token = edit_revision("account", 41, 7, xml.as_bytes(), html.as_bytes());
        assert_eq!(token.len(), 64);
        assert_ne!(
            token,
            edit_revision("someone", 41, 7, xml.as_bytes(), html.as_bytes())
        );
        assert_ne!(
            token,
            edit_revision("account", 42, 7, xml.as_bytes(), html.as_bytes())
        );
        assert_ne!(
            token,
            edit_revision("account", 41, 8, xml.as_bytes(), html.as_bytes())
        );
        assert_ne!(
            token,
            edit_revision("account", 41, 7, b"changed", html.as_bytes())
        );
        assert_ne!(
            token,
            edit_revision("account", 41, 7, xml.as_bytes(), &revised.bytes)
        );
        assert!(source
            .revise(
                html.as_bytes(),
                &view,
                &[
                    TextReplacement {
                        block: 0,
                        text: String::new()
                    },
                    TextReplacement {
                        block: 1,
                        text: String::new()
                    },
                ]
            )
            .is_none());
    }

    #[test]
    fn favorites_note_read_preserves_verified_body_order_and_never_projects_markup_or_ids() {
        let html = concat!(
            "<!DOCTYPE html><html><head><meta charset='utf-8'><title>not rendered</title></head><body>",
            "<div>before &amp; after<br>another&nbsp;line</div>",
            "<object data-type='4' id='WeNote_2' name='WeNote_2' class='item item-'></object>",
            "<p>plain <strong>bold</strong> &lt;script&gt;</p>",
            "<object data-type='2' id='WeNote_1' name='WeNote_1' class='item item-'></object></body></html>"
        );
        let xml = fixture(
            html,
            "<dataitem datatype='2' htmlid='WeNote_1'/><dataitem datatype='4' htmlid='WeNote_2'/>",
        );
        let source = source(xml.as_bytes()).unwrap();
        let blocks = source.project(html.as_bytes()).unwrap();
        assert_eq!(
            blocks,
            [
                Block::Text {
                    text: "before & after\nanother\u{a0}line".into()
                },
                Block::Video { position: 2 },
                Block::Text {
                    text: "plain bold <script>".into()
                },
                Block::Image { position: 1 },
            ]
        );
        let reply = serde_json::to_string(&blocks).unwrap();
        assert!(
            !reply.contains("WeNote_")
                && !reply.contains("locator")
                && !reply.contains("not rendered")
        );
        assert!(source
            .project(html.replace("plain", "other").as_bytes())
            .is_none());
    }

    #[test]
    fn favorites_note_links_preserve_runs_and_exact_bytes_during_supported_edits() {
        let linked = concat!(
            "<p> Start <a href='https://example.test/page?a=1&amp;b=2' wn-link-group='private-group'>",
            "<b>See &amp; 图</b></a> and <a href='https://secret.test/' onclick='bad()'>inert</a> then ",
            "<a href='http://example.test/next'>next</a> ! </p>"
        );
        let image = "<object data-type='2' id='photo' name='photo'/>";
        let html = format!("<p>Editable</p>{linked}{image}");
        let xml = fixture(&html, "<dataitem datatype='2' htmlid='photo'/>");
        let source = source(xml.as_bytes()).unwrap();
        let view = source.view(html.as_bytes()).unwrap();
        let wire = serde_json::to_value(&view.blocks).unwrap();
        assert_eq!(
            wire[1],
            serde_json::json!({"kind":"linked_text","runs":[
                {"text":"Start ","address":null},
                {"text":"See & 图","address":"https://example.test/page?a=1&b=2"},
                {"text":" and inert then ","address":null},
                {"text":"next","address":"http://example.test/next"},
                {"text":" !","address":null}
            ]})
        );
        let serialized = wire.to_string();
        for excluded in [
            "private-group",
            "onclick",
            "secret.test",
            "bad()",
            "photo",
            "<b>",
        ] {
            assert!(!serialized.contains(excluded), "{excluded}");
        }
        assert_eq!(view.blocks[2], Block::Image { position: 1 });
        assert_eq!(view.editable_text_blocks(), [0]);
        let replacement = |block| {
            [TextReplacement {
                block,
                text: "Changed".into(),
            }]
        };
        assert!(source
            .revise(html.as_bytes(), &view, &replacement(1))
            .is_none());
        let edited = source
            .revise(html.as_bytes(), &view, &replacement(0))
            .unwrap();
        assert_eq!(
            edited.bytes.as_slice(),
            format!("<p>Changed</p>{linked}{image}").as_bytes()
        );
        assert_eq!(
            edited.summary.as_str(),
            "Changed\nStart See & 图 and inert then next !"
        );
        let keep = LayoutSlot::Keep;
        for selection in [[keep(0), keep(2)], [keep(1), keep(0)]] {
            assert!(source
                .relayout(html.as_bytes(), &view, &selection)
                .is_none());
        }
        let moved = source
            .relayout(html.as_bytes(), &view, &[keep(2), keep(0), keep(1)])
            .unwrap();
        assert_eq!(
            moved.body.bytes.as_slice(),
            format!("{image}<p>Editable</p>{linked}").as_bytes()
        );
        assert_eq!(
            moved.body.summary.as_str(),
            "Editable\nStart See & 图 and inert then next !"
        );
    }

    #[test]
    fn favorites_note_links_only_project_bounded_explicit_http_destinations() {
        let project = |html: &str| {
            let xml = fixture(html, "");
            source(xml.as_bytes())
                .unwrap()
                .project(html.as_bytes())
                .unwrap()
        };
        let bad = concat!(
            "<p><a href='//example.test'>one</a> <a href='file:///etc/passwd'>two</a> ",
            "<a href='https://user@example.test'>three</a> <a href='https:///example.test'>four</a> ",
            "<a href='https://example.test'><a href='https://another.test'>nested</a></a> ",
            "<a href='https://example.test'>&#8206;</a> plain https://example.test</p>"
        );
        assert_eq!(
            project(bad),
            [Block::Text {
                text: "one two three four nested  plain https://example.test".into()
            }]
        );
        let attrs = concat!(
            "<p><a xmlns:x='urn:x' x:href='https://example.test/'>foreign</a> ",
            "<a xmlns:x='urn:x' x:href='https://example.test/' href='https://actual.test/'>ambiguous</a> ",
            "<a href='https://example.test/' hidden='hidden'>hidden</a></p>"
        );
        assert_eq!(
            project(attrs),
            [Block::Text {
                text: "foreign ambiguous hidden".into()
            }]
        );
        let link = "<a href='https://example.test/'>x</a>";
        let many = format!("<p>{}</p><p>{link}</p>", link.repeat(64));
        let blocks = project(&many);
        assert!(matches!(&blocks[0], Block::LinkedText { runs } if runs.len() == 64));
        assert_eq!(blocks[1], Block::Text { text: "x".into() });
        let address = format!("https://example.test/{}", "p".repeat(2048 - 21));
        assert_eq!(address.len(), 2048);
        let long = format!("<a href='{address}'>x</a>");
        let budgeted = format!("<p>{}</p><p>{link}</p>", long.repeat(8));
        let blocks = project(&budgeted);
        assert!(matches!(&blocks[0], Block::LinkedText { runs } if runs.len() == 8));
        assert_eq!(blocks[1], Block::Text { text: "x".into() });
        let oversized = format!("<p><a href='{address}x'>label</a></p>");
        assert_eq!(
            project(&oversized),
            [Block::Text {
                text: "label".into()
            }]
        );
    }

    #[test]
    fn favorites_note_edit_links_patches_only_selected_raw_href_and_label_spans() {
        let html = concat!(
            "\u{feff} \n<!DOCTYPE html>\n<html><head></head><body>",
            "<p>Lead &nbsp; <!--small--> before <a href=\"https://old.test/?a=1&#38;b=2\">See &amp; 图</a>",
            " and <a href=\"https://old.test/keep\">Keep &#x26; exact</a>",
            " then <a href='https://legacy.test/'>legacy</a>.</p>",
            "<object data-type='2' id='photo' name='photo'/>",
            "<p><a href=\"https://other.test/\">Last</a></p></body></html>\n"
        );
        let media = "<dataitem datatype='2' htmlid='photo'/>";
        let detail = fixture(html, media);
        let original = source(detail.as_bytes()).unwrap();
        let view = original.view(html.as_bytes()).unwrap();
        assert_eq!(
            serde_json::to_value(view.editable_link_slots()).unwrap(),
            serde_json::json!([
                {"block":0,"run":1},{"block":0,"run":3},{"block":2,"run":0}
            ])
        );
        let replacement = |block, run, text: &str, address: &str| LinkReplacement {
            block,
            run,
            text: text.into(),
            address: address.into(),
        };
        let changed = [
            replacement(0, 1, "New <& 图", "https://old.test/?a=1&b=2"),
            replacement(0, 3, "Keep & exact", "https://next.test/?c=1&d=2"),
            replacement(2, 0, "Another", "https://another.test/"),
        ];
        let (result, label_changed) = original
            .revise_links(html.as_bytes(), &view, &changed)
            .unwrap();
        assert!(label_changed);
        assert_eq!(
            result.bytes.as_slice(),
            html.replace("See &amp; 图", "New &lt;&amp; 图")
                .replace("https://old.test/keep", "https://next.test/?c=1&amp;d=2")
                .replace(
                    "https://other.test/\">Last",
                    "https://another.test/\">Another"
                )
                .as_bytes()
        );
        assert_eq!(
            result.summary.as_str(),
            "Lead \u{a0}  before New <& 图 and Keep & exact then legacy.\nAnother"
        );
        assert!(!result.summary.contains("https://"));
        let (address_only, label_changed) = original
            .revise_links(
                html.as_bytes(),
                &view,
                &[replacement(0, 3, "Keep & exact", "https://next.test/")],
            )
            .unwrap();
        assert!(!label_changed);
        assert_eq!(
            address_only.bytes.as_slice(),
            html.replace("https://old.test/keep", "https://next.test/")
                .as_bytes()
        );
        for change in [
            replacement(0, 1, "See & 图", "https://old.test/?a=1&b=2"),
            replacement(0, 5, "not editable", "https://next.test/"),
            replacement(1, 0, "not a link", "https://next.test/"),
            replacement(2, 1, "wrong run", "https://next.test/"),
            replacement(2, 0, " Last", "https://next.test/"),
        ] {
            assert!(original
                .revise_links(html.as_bytes(), &view, &[change])
                .is_none());
        }
        let other_html = html.replace("<!--small-->", "<!--other-->");
        let other = source(fixture(&other_html, media).as_bytes()).unwrap();
        let other_view = other.view(other_html.as_bytes()).unwrap();
        assert_eq!(view.blocks, other_view.blocks);
        assert!(original
            .revise_links(html.as_bytes(), &other_view, &changed)
            .is_none());
        assert!(original
            .revise_links(other_html.as_bytes(), &view, &changed)
            .is_none());
    }

    #[test]
    fn favorites_note_edit_links_rejects_noncanonical_markup_and_invalid_changes() {
        let html = concat!(
            "<p><a href='https://e.test/'>single</a> ",
            "<a href =\"https://e.test/\">space</a> ",
            "<a href=\"https://e.test/\" wn-link-group=\"previous\">group</a> ",
            "<a href=\"https://e.test/\" xmlns:x=\"urn:x\">namespace</a> ",
            "<a href=\"https://e.test/\"><b>formatted</b></a> ",
            "<a href=\"https://e.test/\">com<!-- keep -->ment</a> ",
            "<a href=\"https://e.test/\">canonical</a></p>",
            "<div style='font-weight:bold'><a href=\"https://e.test/\">styled context</a></div>"
        );
        let original = source(fixture(html, "").as_bytes()).unwrap();
        let view = original.view(html.as_bytes()).unwrap();
        assert_eq!(
            view.editable_link_slots(),
            [NoteLinkSlot { block: 0, run: 12 }]
        );
        assert!(matches!(&view.blocks[0], Block::LinkedText { runs } if runs.len() == 13));
        assert!(matches!(&view.blocks[1], Block::LinkedText { runs } if runs.len() == 1));
        let structural = format!("{html}<wn-todo checked=\"0\">Check</wn-todo><hr/>");
        let structural_source = source(fixture(&structural, "").as_bytes()).unwrap();
        let structural = structural_source.view(structural.as_bytes()).unwrap();
        assert!(structural.editable_link_slots().is_empty());
        assert_eq!(structural.editable_todo_indices(), [2]);

        let replacement = |block, run, text: &str, address: &str| LinkReplacement {
            block,
            run,
            text: text.into(),
            address: address.into(),
        };
        let valid = "https://e.test/";
        assert!(valid_link_replacements(&[
            replacement(0, 0, "text", valid),
            replacement(0, 1, "text", valid),
            replacement(63, 128, "text", valid),
        ]));
        assert!(!valid_link_replacements(&[]));
        for ordered in [
            [
                replacement(0, 1, "text", valid),
                replacement(0, 0, "text", valid),
            ],
            [
                replacement(0, 1, "text", valid),
                replacement(0, 1, "text", valid),
            ],
        ] {
            assert!(!valid_link_replacements(&ordered));
        }
        for invalid in [
            replacement(64, 1, "text", valid),
            replacement(0, 129, "text", valid),
            replacement(0, 1, "x\n", valid),
            replacement(0, 1, "x\u{206a}", valid),
            replacement(0, 1, &"x".repeat(257), valid),
            replacement(0, 1, "x", "javascript:alert(1)"),
            replacement(0, 1, "x", "https://user@e.test/"),
            replacement(0, 1, "x", "https://%65.test/"),
            replacement(0, 1, "x", "https://e.test:0/"),
        ] {
            assert!(!valid_link_replacements(&[invalid]));
        }
        assert!(serde_json::from_str::<LinkReplacement>(
            r#"{"block":0,"run":1,"text":"x","address":"https://e.test/","extra":false}"#
        )
        .is_err());

        let full = format!("{valid}{}", "f".repeat(MAX_LINK_ADDRESS - valid.len()));
        let medium = format!("{valid}{}", "m".repeat(1024 - valid.len()));
        let too_much = (0..4)
            .map(|run| replacement(0, run, "x", &full))
            .collect::<Vec<_>>();
        assert!(!valid_link_replacements(&too_much));

        let long_anchor = format!("<p><a href=\"{full}\">Long</a></p>");
        let crowded = format!(
            "<p><a href=\"{valid}\">First</a></p>{}<p><a href=\"{medium}\">Last</a></p>",
            long_anchor.repeat(7)
        );
        let crowded_source = source(fixture(&crowded, "").as_bytes()).unwrap();
        let crowded_view = crowded_source.view(crowded.as_bytes()).unwrap();
        assert_eq!(crowded_view.editable_link_slots().len(), 9);
        assert!(crowded_source
            .revise_links(
                crowded.as_bytes(),
                &crowded_view,
                &[replacement(0, 0, "First", &full)],
            )
            .is_none());
    }

    #[test]
    fn favorites_note_paragraph_structure_patches_only_plain_top_level_spans() {
        let (location, loc_row) = editable_location_fixture();
        let location = location.replace("WeNote_1", "WeNote_7");
        let loc_row = loc_row.replace("WeNote_1", "WeNote_7");
        let image = "<object data-type='2' id='picture' name='picture'/>";
        let rows = format!("{PDF_ROW}{loc_row}<dataitem datatype='2' htmlid='picture'/>");
        let lead = "<p>Lead</p>";
        let selected = "<p>Remove<br>me</p>";
        let linked = "<p><a href=\"https://example.test/\">Opaque &amp; kept</a></p>";
        let rich = "<p><strong>Rich</strong></p>";
        let nested = "<div><p>Nested</p></div>";
        let html = format!(
            "\u{feff}\n<!doctype html><html><head><title>Head</title></head><body>\n{lead}\n{image}\r\n{selected}\t{linked}{PDF_HTML}{location}{rich}{nested}\n</body></html>\n"
        );
        let note = source(fixture(&html, &rows).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert!(view.can_insert_paragraphs());
        assert_eq!(view.removable_paragraphs(), [0, 2]);
        let insert = |before, text: &str| ParagraphInsertion {
            before,
            text: text.into(),
        };
        let operations = [
            insert(0, "Intro"),
            insert(2, "A & <B>\r\nline"),
            insert(2, "Same anchor"),
            insert(8, "Tail"),
        ];
        let revised = note
            .revise_paragraph_structure(html.as_bytes(), &view, &operations, &[2])
            .unwrap();
        let exact = html
            .replace(lead, "<p>Intro</p><p>Lead</p>")
            .replace(
                selected,
                "<p>A &amp; &lt;B&gt;<br/>line</p><p>Same anchor</p>",
            )
            .replace("</body>", "<p>Tail</p></body>");
        assert_eq!(revised.bytes.as_slice(), exact.as_bytes());
        assert_eq!(
            revised.summary.as_str(),
            "Intro\nLead\nA & <B>\nline\nSame anchor\nOpaque & kept\nRich\nNested\nTail"
        );
        let updated = source(fixture(&exact, &rows).as_bytes()).unwrap();
        let updated_view = updated.view(exact.as_bytes()).unwrap();
        assert_eq!(updated_view.blocks[2], Block::Image { position: 1 });
        assert_eq!(
            updated_view.inline_blocks.get(&6),
            view.inline_blocks.get(&4)
        );
        assert_eq!(
            updated_view.location_blocks.get(&7),
            view.location_blocks.get(&5)
        );
        for index in [1, 3, 4, 5, 6, 7, 8] {
            assert!(note
                .revise_paragraph_structure(html.as_bytes(), &view, &[], &[index])
                .is_none());
        }
        assert!(note
            .revise_paragraph_structure(html.as_bytes(), &view, &[insert(9, "Outside")], &[])
            .is_none());
        let other_html = html.replace(">Head<", ">Fake<");
        let other = source(fixture(&other_html, &rows).as_bytes()).unwrap();
        let other_view = other.view(other_html.as_bytes()).unwrap();
        assert_eq!(other_view.blocks, view.blocks);
        assert!(note
            .revise_paragraph_structure(html.as_bytes(), &other_view, &operations, &[2])
            .is_none());
    }

    #[test]
    fn favorites_note_block_structure_keeps_raw_nonselected_blocks_and_roles() {
        let (location, loc_row) = editable_location_fixture();
        let location = location.replace("WeNote_1", "WeNote_7");
        let loc_row = loc_row.replace("WeNote_1", "WeNote_7");
        let image = "<object data-type='2' id='photo' name='photo'/>";
        let video = "<object data-type='4' id='movie' name='movie'/>";
        let rows = format!("{PDF_ROW}{loc_row}<dataitem datatype='2' htmlid='photo'/><dataitem datatype='4' htmlid='movie'/>");
        let old_todo = "<wn-todo checked=\"0\">Complete &amp; old</wn-todo>";
        let keep_todo = "<wn-todo checked='1'>Legacy</wn-todo>";
        let link = "<p><a href=\"https://example.test/kept\">Keep &amp; link</a></p>";
        let html = format!("\u{feff}\n<!doctype html><html><head><title>Opaque header</title></head><body>\n<p></p><p>Lead</p>\r\n{old_todo}\t{image}\n{link}{PDF_HTML}{location}{keep_todo}<hr/>{video}\n</body></html>\n");
        let note = source(fixture(&html, &rows).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert!(view.can_edit_blocks());
        assert_eq!(view.removable_note_blocks(), [0, 1, 7]);
        assert_eq!(view.editable_todo_indices(), [1]);
        assert!(!view.can_insert_paragraphs());
        assert!(view.editable_text_blocks().is_empty());
        assert!(!view.editable_layout());
        assert!(view.editable_link_slots().is_empty());

        let insertions: Vec<NoteBlockInsertion> = serde_json::from_value(serde_json::json!([
            {"before":1,"kind":"todo","text":"New & <work>","checked":true},
            {"before":1,"kind":"divider"},
            {"before":9,"kind":"text","text":"Tail\r\nline"}
        ]))
        .unwrap();
        let (revised, summary_changed) = note
            .revise_block_structure(html.as_bytes(), &view, &insertions, &[1, 7])
            .unwrap();
        let exact = html
            .replacen(
                old_todo,
                "<wn-todo checked=\"1\">New &amp; &lt;work&gt;</wn-todo><hr/>",
                1,
            )
            .replace(&format!("{keep_todo}<hr/>"), keep_todo)
            .replacen("</body>", "<p>Tail<br/>line</p></body>", 1);
        assert!(summary_changed);
        assert_eq!(revised.bytes.as_slice(), exact.as_bytes());
        assert_eq!(
            revised.summary.as_str(),
            "Lead\nNew & <work>\nKeep & link\nLegacy\nTail\nline"
        );
        let updated = source(fixture(&exact, &rows).as_bytes()).unwrap();
        let next = updated.view(exact.as_bytes()).unwrap();
        assert_eq!(next.blocks[3], Block::Image { position: 1 });
        assert_eq!(next.blocks[8], Block::Video { position: 2 });
        assert_eq!(next.inline_blocks.get(&5), view.inline_blocks.get(&4));
        assert_eq!(next.location_blocks.get(&6), view.location_blocks.get(&5));
        for index in [2, 3, 4, 5, 6, 8, 9] {
            assert!(note
                .revise_block_structure(html.as_bytes(), &view, &[], &[index])
                .is_none());
        }
        let changed_header = html.replace("Opaque header", "Forged header");
        let stale = source(fixture(&changed_header, &rows).as_bytes()).unwrap();
        let stale = stale.view(changed_header.as_bytes()).unwrap();
        assert_eq!(view.blocks, stale.blocks);
        assert!(note
            .revise_block_structure(html.as_bytes(), &stale, &insertions, &[1, 7])
            .is_none());
    }

    #[test]
    fn favorites_note_block_structure_summaryless_boundary_and_typed_validation() {
        let insertion = |json: &str| serde_json::from_str::<NoteBlockInsertion>(json).unwrap();
        let div = || insertion(r#"{"before":1,"kind":"divider"}"#);
        for prefix in ["", "<p></p>", "<p/>", "<p><br/></p>"] {
            let html = format!("<body>{prefix}<p>Title</p><hr/></body>");
            let note = source(fixture(&html, "").as_bytes()).unwrap();
            let view = note.view(html.as_bytes()).unwrap();
            assert_eq!(view.removable_note_blocks(), [0, 1]);
            let (body, changed) = note
                .revise_block_structure(html.as_bytes(), &view, &[], &[0])
                .unwrap();
            assert!(changed);
            assert_eq!(
                body.bytes.as_slice(),
                format!("<body>{prefix}<hr/></body>").as_bytes()
            );
            assert!(body.summary.is_empty());

            let html = std::str::from_utf8(&body.bytes).unwrap();
            let note = source(fixture(html, "").as_bytes()).unwrap();
            let view = note.view(html.as_bytes()).unwrap();
            assert_eq!(view.removable_note_blocks(), [0]);
            assert!(note
                .revise_block_structure(html.as_bytes(), &view, &[], &[0])
                .is_none());
            let (body, changed) = note
                .revise_block_structure(html.as_bytes(), &view, &[div()], &[])
                .unwrap();
            assert!(!changed);
            assert_eq!(
                body.bytes.as_slice(),
                format!("<body>{prefix}<hr/><hr/></body>").as_bytes()
            );
        }
        let html = "<p>Text</p><hr>";
        let note = source(fixture(html, "").as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert_eq!(view.removable_note_blocks(), [0]);
        assert!(note
            .revise_block_structure(html.as_bytes(), &view, &[], &[0])
            .is_none());
        let (body, changed) = note
            .revise_block_structure(html.as_bytes(), &view, &[div()], &[0])
            .unwrap();
        assert!(changed);
        assert_eq!(body.bytes.as_slice(), b"<hr/><hr>");

        for bad in [
            r#"{"before":0,"kind":"divider","checked":null}"#,
            r#"{"before":0,"kind":"divider","raw_html":"<hr/>"}"#,
            r#"{"before":0,"kind":"text","text":"hello","checked":true}"#,
            r#"{"before":0,"kind":"todo","text":"hello"}"#,
            r#"{"before":0,"kind":"todo","text":"A\nB","checked":false}"#,
            r#"{"before":65,"kind":"divider"}"#,
        ] {
            assert!(
                serde_json::from_str::<NoteBlockInsertion>(bad)
                    .map_or(true, |edit| !valid_block_structure(&[edit], &[])),
                "{bad}"
            );
        }
        assert!(!valid_block_structure(&[], &[0, 0]));
        assert!(!valid_block_structure(
            &[],
            &[0; MAX_PARAGRAPH_OPERATIONS + 1]
        ));
        assert!(!valid_block_structure(
            &[div(), insertion(r#"{"before":0,"kind":"divider"}"#)],
            &[]
        ));
        for (html, rows) in [
            ("<p>Text</p><!-- gap --><hr/>", ""),
            ("<p>Text</p><p style='opacity:0'></p><hr/>", ""),
            ("<body class='opaque'><p>Text</p><hr/></body>", ""),
            (
                "<p>Text</p><hr/>",
                "<dataitem datatype='8' htmlid='unreviewed' />",
            ),
        ] {
            let note = source(fixture(html, rows).as_bytes()).unwrap();
            assert!(
                note.view(html.as_bytes()).is_none_or(|view| {
                    !view.can_edit_blocks() && view.removable_note_blocks().is_empty()
                }),
                "{html} {rows}"
            );
        }
    }

    #[test]
    fn favorites_note_paragraph_structure_requires_complete_layout_and_content() {
        let insert = |before, text: &str| ParagraphInsertion {
            before,
            text: text.into(),
        };
        let plain = "<p>First</p>";
        let note = source(fixture(plain, "").as_bytes()).unwrap();
        let view = note.view(plain.as_bytes()).unwrap();
        assert!(note
            .revise_paragraph_structure(plain.as_bytes(), &view, &[], &[0])
            .is_none());
        assert!(note
            .revise_paragraph_structure(plain.as_bytes(), &view, &[insert(0, "First")], &[0])
            .is_none());
        let media = "<object data-type='2' id='image' name='image'/>";
        let rows = "<dataitem datatype='2' htmlid='image'/>";
        let note = source(fixture(media, rows).as_bytes()).unwrap();
        let view = note.view(media.as_bytes()).unwrap();
        assert!(view.can_insert_paragraphs());
        assert!(view.removable_paragraphs().is_empty());
        let added = note
            .revise_paragraph_structure(
                media.as_bytes(),
                &view,
                &[insert(1, "New\rparagraph")],
                &[],
            )
            .unwrap();
        let exact = format!("{media}<p>New<br/>paragraph</p>");
        assert_eq!(added.bytes.as_slice(), exact.as_bytes());
        assert_eq!(added.summary.as_str(), "New\nparagraph");
        let note = source(fixture(&exact, rows).as_bytes()).unwrap();
        let view = note.view(exact.as_bytes()).unwrap();
        let removed = note
            .revise_paragraph_structure(exact.as_bytes(), &view, &[], &[1])
            .unwrap();
        assert_eq!(removed.bytes.as_slice(), media.as_bytes());
        assert!(removed.summary.is_empty());
        for unsupported in [
            "<p>Text</p><hr/>",
            "<p>Text</p><wn-todo checked=\"1\">Todo</wn-todo>",
            "<body role='unsupported'><p>Text</p></body>",
            "<p>Text</p><p></p>",
            "<p>Text</p><!--gap--><p>Next</p>",
        ] {
            let note = source(fixture(unsupported, "").as_bytes()).unwrap();
            let view = note.view(unsupported.as_bytes()).unwrap();
            assert!(!view.can_insert_paragraphs(), "{unsupported}");
            assert!(view.removable_paragraphs().is_empty());
            assert!(note
                .revise_paragraph_structure(unsupported.as_bytes(), &view, &[insert(0, "New")], &[])
                .is_none());
        }
        let full = "<p>Text</p>".repeat(64);
        let note = source(fixture(&full, "").as_bytes()).unwrap();
        let view = note.view(full.as_bytes()).unwrap();
        assert!(note
            .revise_paragraph_structure(full.as_bytes(), &view, &[insert(64, "Overflow")], &[])
            .is_none());
        assert!(note
            .revise_paragraph_structure(full.as_bytes(), &view, &[insert(64, "Last")], &[0])
            .is_some());

        assert!(valid_paragraph_structure(
            &[insert(0, "x"), insert(0, "y")],
            &[0]
        ));
        assert!(!valid_paragraph_structure(&[], &[]));
        assert!(!valid_paragraph_structure(&[], &[1, 1]));
        assert!(!valid_paragraph_structure(&[], &[2, 1]));
        assert!(!valid_paragraph_structure(&[], &[64]));
        assert!(!valid_paragraph_structure(&[insert(65, "x")], &[]));
        assert!(!valid_paragraph_structure(
            &[insert(1, "x"), insert(0, "y")],
            &[]
        ));
        assert!(!valid_paragraph_structure(&[insert(0, " \n\t ")], &[]));
        assert!(!valid_paragraph_structure(&[insert(0, "x\0y")], &[]));
        assert!(!valid_paragraph_structure(&[insert(0, "x\u{202e}y")], &[]));
        assert!(!valid_paragraph_structure(
            &[insert(0, &"界".repeat(2731))],
            &[]
        ));
        assert!(!valid_paragraph_structure(
            &[insert(0, "x")],
            &(0..16).collect::<Vec<_>>()
        ));
        assert!(serde_json::from_str::<ParagraphInsertion>(
            r#"{"before":0,"text":"x","html":"<p>x</p>"}"#
        )
        .is_err());
    }

    #[test]
    fn favorites_note_link_structure_appends_unlinks_and_deletes_exact_bytes() {
        let image = "<object data-type='2' id='photo' name='photo'/>";
        let (location, location_row) = editable_location_fixture();
        let media = format!("<dataitem datatype='2' htmlid='photo'/>{location_row}");
        let anchor = "<a href=\"https://old.test/?a=1&amp;b=2\">Keep &#38; 汉</a>";
        let delete = "<a href=\"https://old.test/remove\">Remove this</a>";
        let surviving = "<a href=\"https://old.test/keep\">Other link</a>";
        let html = format!(
            "\u{feff}\n<!doctype html><html><head></head><body>\n<p>Lead {anchor} and {surviving}.</p><p>{delete}</p>\n{image}{location}\n</body></html>\n"
        );
        let note = source(fixture(&html, &media).as_bytes()).unwrap();
        let view = note.view(html.as_bytes()).unwrap();
        assert!(view.can_append_links());
        assert_eq!(
            view.editable_link_slots(),
            [
                NoteLinkSlot { block: 0, run: 1 },
                NoteLinkSlot { block: 0, run: 3 },
                NoteLinkSlot { block: 1, run: 0 },
            ]
        );
        let addition = LinkAddition {
            text: "New <& 汉".into(),
            address: "https://new.test/?q=1&lang=zh".into(),
        };
        let removals = [
            LinkRemoval {
                block: 0,
                run: 1,
                keep_text: true,
            },
            LinkRemoval {
                block: 1,
                run: 0,
                keep_text: false,
            },
        ];
        let edited = note
            .revise_link_structure(html.as_bytes(), &view, &[addition], &removals)
            .unwrap();
        let exact = html
            .replace(anchor, "Keep &#38; 汉")
            .replace(delete, "")
            .replace(
                "</body>",
                "<p><a href=\"https://new.test/?q=1&amp;lang=zh\">New &lt;&amp; 汉</a></p></body>",
            );
        assert_eq!(edited.bytes.as_slice(), exact.as_bytes());
        assert_eq!(
            edited.summary.as_str(),
            "Lead Keep & 汉 and Other link.\nNew <& 汉"
        );
        let verified = source(fixture(&exact, &media).as_bytes()).unwrap();
        let new_view = verified.view(exact.as_bytes()).unwrap();
        assert!(new_view.can_append_links()); // prior empty <p> remains inert
        assert_eq!(new_view.blocks[1], Block::Image { position: 1 });
        assert_eq!(new_view.blocks[2], view.blocks[3]);
        assert_eq!(
            new_view.location_blocks.get(&2),
            view.location_blocks.get(&3)
        );
        assert!(note
            .revise_link_structure(html.as_bytes(), &new_view, &[], &removals)
            .is_none());

        for (plain, exact) in [
            (
                "<p>Plain</p>\n",
                "<p>Plain</p><p><a href=\"https://new.test/\">First</a></p>\n",
            ),
            (
                "<body><p>Plain</p>\n</body>",
                "<body><p>Plain</p>\n<p><a href=\"https://new.test/\">First</a></p></body>",
            ),
        ] {
            let note = source(fixture(plain, "").as_bytes()).unwrap();
            let view = note.view(plain.as_bytes()).unwrap();
            assert!(view.editable_link_slots().is_empty());
            assert!(view.can_append_links());
            let result = note
                .revise_link_structure(
                    plain.as_bytes(),
                    &view,
                    &[LinkAddition {
                        text: "First".into(),
                        address: "https://new.test/".into(),
                    }],
                    &[],
                )
                .unwrap();
            assert_eq!(result.bytes.as_slice(), exact.as_bytes());
            assert_eq!(result.summary.as_str(), "Plain\nFirst");
        }
    }

    #[test]
    fn favorites_note_link_structure_uses_authorized_profile_and_bounded_projection() {
        let anchor = "<p><a href=\"https://e.test/\">Keep</a></p>";
        let removal = || LinkRemoval {
            block: 0,
            run: 0,
            keep_text: false,
        };
        let addition = |text: &str, address: &str| LinkAddition {
            text: text.into(),
            address: address.into(),
        };
        let note = source(fixture(anchor, "").as_bytes()).unwrap();
        let view = note.view(anchor.as_bytes()).unwrap();
        assert!(note
            .revise_link_structure(anchor.as_bytes(), &view, &[], &[removal()])
            .is_none());
        let (unlink, no_href) = (
            LinkRemoval {
                keep_text: true,
                ..removal()
            },
            "<p>Keep</p>",
        );
        assert_eq!(
            note.revise_link_structure(anchor.as_bytes(), &view, &[], &[unlink])
                .unwrap()
                .bytes
                .as_slice(),
            no_href.as_bytes()
        );
        let (location, location_row) = editable_location_fixture();
        let only_media = format!("{anchor}{location}");
        let note = source(fixture(&only_media, &location_row).as_bytes()).unwrap();
        let view = note.view(only_media.as_bytes()).unwrap();
        let edited = note
            .revise_link_structure(only_media.as_bytes(), &view, &[], &[removal()])
            .unwrap();
        assert!(edited.summary.is_empty());
        assert_eq!(
            edited.bytes.as_slice(),
            format!("<p></p>{location}").as_bytes()
        );
        let readonly = format!("{anchor}{LOCATION_HTML}");
        let note = source(fixture(&readonly, LOCATION_ROW).as_bytes()).unwrap();
        let view = note.view(readonly.as_bytes()).unwrap();
        assert!(!view.can_append_links());
        assert!(view.editable_link_slots().is_empty());
        assert!(note
            .revise_link_structure(readonly.as_bytes(), &view, &[], &[removal()])
            .is_none());

        for html in [
            format!("{anchor}<hr/>"),
            format!("{anchor}<wn-todo checked=\"1\">Checklist</wn-todo>"),
            format!("<body class='unknown'>{anchor}</body>"),
            format!("{anchor}<blockquote><p>Legacy layout</p></blockquote>"),
            format!("{anchor}<!-- trailing opaque -->"),
        ] {
            let note = source(fixture(&html, "").as_bytes()).unwrap();
            let view = note.view(html.as_bytes()).unwrap();
            assert!(!view.can_append_links(), "{html}");
            assert!(note
                .revise_link_structure(
                    html.as_bytes(),
                    &view,
                    &[addition("New", "https://e.test/")],
                    &[]
                )
                .is_none());
        }
        let noncanonical = "<p><a href='https://e.test/'>Keep</a></p>";
        let legacy = source(fixture(noncanonical, "").as_bytes()).unwrap();
        let legacy_view = legacy.view(noncanonical.as_bytes()).unwrap();
        assert!(legacy_view.can_append_links());
        assert!(legacy_view.editable_link_slots().is_empty());
        assert!(legacy
            .revise_link_structure(noncanonical.as_bytes(), &legacy_view, &[], &[removal()])
            .is_none());

        let many = "<a href=\"https://e.test/\">x</a>".repeat(MAX_LINKS);
        let crowd = format!("<p>{many}</p><p><a href=\"https://legacy.test/\">inert</a></p>");
        let bounded = source(fixture(&crowd, "").as_bytes()).unwrap();
        let bounded_view = bounded.view(crowd.as_bytes()).unwrap();
        assert!(bounded
            .revise_link_structure(crowd.as_bytes(), &bounded_view, &[], &[removal()])
            .is_none());
        assert!(bounded
            .revise_link_structure(
                crowd.as_bytes(),
                &bounded_view,
                &[addition("New", "https://e.test/")],
                &[]
            )
            .is_none());

        assert!(!valid_link_structure(&[], &[]));
        assert!(!valid_link_structure(&[], &[removal(), removal()]));
        assert!(!valid_link_structure(
            &[],
            &[LinkRemoval {
                run: 129,
                ..removal()
            }]
        ));
        for invalid in [
            addition(" label ", "https://e.test/"),
            addition("label", "javascript:alert(1)"),
            addition("label", "https://%65.test/"),
        ] {
            assert!(!valid_link_structure(&[invalid], &[]));
        }
        let too_many = (0..MAX_LINKS)
            .map(|_| addition("New", "https://e.test/"))
            .collect::<Vec<_>>();
        assert!(!valid_link_structure(&too_many, &[removal()]));
        assert!(serde_json::from_str::<LinkAddition>(
            r#"{"text":"x","address":"https://e.test/","html":"<b>x</b>"}"#
        )
        .is_err());
        assert!(serde_json::from_str::<LinkRemoval>(
            r#"{"block":0,"run":0,"keep_text":false,"skip":true}"#
        )
        .is_err());
    }

    #[test]
    fn favorites_note_read_rejects_unbound_metadata_and_active_or_mismatched_markup() {
        let original = "<div>Plain text.</div><p>second</p>";
        let xml = fixture(original, "");
        assert_eq!(
            source(xml.as_bytes())
                .unwrap()
                .project(original.as_bytes())
                .unwrap()
                .len(),
            2
        );
        for changed in [
            xml.replace(".htm", ".md"),
            xml.replace("opaque-locator", "https://example.test/private"),
            xml.replace("opaque-locator", ""),
            xml.replace("00112233445566778899aabbccddeeff", "nonaeskey"),
            xml.replace(
                "</datalist>",
                "<dataitem datatype='8' htmlid='WeNoteHtmlFile'/></datalist>",
            ),
        ] {
            assert!(source(changed.as_bytes()).is_none());
        }
        for body in [
            "<script>alert(1)</script>",
            "<!DOCTYPE html [<!ENTITY token SYSTEM 'not-a-real-file'>]><p>&token;</p>",
            "<object data-type='4' id='img' name='img'/>",
            "<object data-type='2' id='img' name='spoof'/>",
            "<object data-type='2' id='img' name='img' src='https://example.test/'/>",
            "<object data-type='2' id='img' name='img'/><object data-type='2' id='img' name='img'/>",
        ] {
            let xml = fixture(body, "<dataitem datatype='2' htmlid='img'/>");
            assert!(source(xml.as_bytes()).unwrap().project(body.as_bytes()).is_none());
        }
    }

    #[test]
    fn favorites_standalone_original_binds_exact_visual_type_and_resource() {
        let current = concat!(
            "<cdn_dataurl>stored.original</cdn_dataurl>",
            "<cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey>",
            "<fullsize>4096</fullsize>",
            "<fullmd5>1234567890abcdef1234567890abcdef</fullmd5>"
        );
        let xml = |root_kind, row_kind, datafmt: &str, descriptor: &str| {
            format!(
                "<favitem type='{root_kind}'><datalist><dataitem datatype='{row_kind}' dataid='original-id'><datafmt>{datafmt}</datafmt>{descriptor}</dataitem></datalist></favitem>"
            )
        };
        for (kind, datafmt, format, filetype) in [
            (2, ".jpeg", Format::Jpeg, 10001),
            (2, ".PNG", Format::Png, 10001),
            (4, "mp4", Format::Mp4, 10002),
        ] {
            let detail = xml(kind, kind, datafmt, current);
            let original = standalone_original(detail.as_bytes()).unwrap();
            assert_eq!(original.len(), 4096);
            assert_eq!(original.format, format);
            assert_eq!(original.format.filetype(), filetype);
            assert!(original.html_id.is_none());
            assert_eq!(original.resource.data_id, "original-id");
            assert_eq!(original.resource.locator.as_str(), "stored.original");
            let read_again = standalone_original(detail.as_bytes()).unwrap();
            assert!(read_again == original);
            let changed = detail.replace("stored.original", "changed.original");
            assert!(standalone_original(changed.as_bytes()).unwrap() != original);
        }
        let with_preview = format!(
            "{current}<cdn_encryver>0</cdn_encryver><cdn_thumburl>preview.id</cdn_thumburl><cdn_thumbkey>00000000000000000000000000000000</cdn_thumbkey><thumbfullsize>42</thumbfullsize>"
        );
        let detail = xml(2, 2, "jpg", &with_preview)
            .replace("<datalist>", "<datalist count='1'>")
            .replace("dataid='original-id'", "dataid='original-id' htmlid=''");
        let original = standalone_original(detail.as_bytes()).unwrap();
        assert_eq!(original.resource.locator.as_str(), "stored.original");
        assert_eq!(original.len(), 4096);
        let preview_only = detail.replace(current, "");
        assert!(standalone_original(preview_only.as_bytes()).is_none());
    }

    #[test]
    fn favorites_standalone_sight_original_uses_only_row15_and_filetype6() {
        let declaration = r#"<favitem type="16"><datalist count="1"><dataitem datatype="15" dataid="0123456789abcdef0123456789abcdef">
            <datafmt>.MP4</datafmt><cdn_dataurl>sight.original</cdn_dataurl>
            <cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey><fullsize>128</fullsize>
            <fullmd5>0123456789abcdef0123456789abcdef</fullmd5>
            <cdn_thumburl>sight.thumb</cdn_thumburl><thumbfiletype>10001</thumbfiletype>
            </dataitem></datalist></favitem>"#;
        let original = standalone_original(declaration.as_bytes()).unwrap();
        assert_eq!(original.format, Format::SightMp4);
        assert_eq!(original.format.label(), "mp4");
        assert_eq!(original.public_kind(), "video");
        assert_eq!(original.public_profile(), Some("sight"));
        assert_eq!(original.resource.locator.as_str(), "sight.original");
        let window = PipelineWindow {
            sequence: 7,
            start: 0,
            requested_end: 524287,
            end: 143,
            total: 144,
        };
        let prepared = request(
            &original.resource,
            original.format.filetype(),
            9,
            "fixture",
            &window,
        );
        assert_eq!(prepared["filetype"], b"6");
        assert_eq!(prepared["apptype"], b"10");
        assert_eq!(prepared["fileid"], b"sight.original");
        let explicit = declaration.replace("</dataitem>", "<filetype>6</filetype></dataitem>");
        assert!(standalone_original(explicit.as_bytes()).is_some());
        let ordinary = declaration
            .replace("type=\"16\"", "type=\"4\"")
            .replace("datatype=\"15\"", "datatype=\"4\"");
        let ordinary = standalone_original(ordinary.as_bytes()).unwrap();
        assert_eq!(ordinary.format.filetype(), 10002);
        assert_eq!(ordinary.public_profile(), None);
        for malformed in [
            declaration.replace("datatype=\"15\"", "datatype=\"4\""),
            declaration.replace("datatype=\"15\"", "datatype=\"16\""),
            declaration.replace("type=\"16\"", "type=\"4\""),
            declaration.replace("<datafmt>.MP4</datafmt>", ""),
            declaration.replace(".MP4", "mov"),
            declaration.replace("<cdn_dataurl>sight.original</cdn_dataurl>", ""),
            declaration.replace("<fullsize>128", "<fullsize>25165825"),
            explicit.replace("<filetype>6", "<filetype>10002"),
            explicit.replace("</dataitem>", "<filetype>6</filetype></dataitem>"),
            declaration.replace(
                "</favitem>",
                "<desc><filetype>6</filetype></desc></favitem>",
            ),
        ] {
            assert!(
                standalone_original(malformed.as_bytes()).is_none(),
                "{malformed}"
            );
        }
    }

    #[test]
    fn favorites_standalone_original_rejects_other_roles_dialects_and_scope() {
        let valid = concat!(
            "<favitem type='2'><datalist>",
            "<dataitem datatype='2' dataid='original-id'><datafmt>.jpg</datafmt>",
            "<cdn_dataurl>stored.original</cdn_dataurl>",
            "<cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey>",
            "<fullsize>4096</fullsize>",
            "<fullmd5>1234567890abcdef1234567890abcdef</fullmd5></dataitem>",
            "</datalist></favitem>"
        );
        assert!(standalone_original(valid.as_bytes()).is_some());
        for rejected in [
            valid.replace("<favitem type='2'>", "<favitem type='4'>"),
            valid.replace("datatype='2'", "datatype='4'"),
            valid.replace("<favitem type='2'>", "<favitem type='16'>"),
            valid.replace("<favitem type='2'>", "<favitem type='18'>"),
            valid.replace(
                "dataid='original-id'",
                "htmlid='WeNote_1' dataid='original-id'",
            ),
            valid.replace("<datalist>", "<datalist count='2'>"),
            valid.replace("</datalist>", "<dataitem datatype='2'/></datalist>"),
            valid.replace("</favitem>", "<extra><datalist/></extra></favitem>"),
            valid.replace("</favitem>", "<extra><dataitem/></extra></favitem>"),
            valid.replace("<datalist>", "<datalist xmlns='urn:wrong'>"),
            valid.replace(
                "<favitem type='2'>",
                "<favitem xmlns:x='urn:other' x:type='2'>",
            ),
            valid.replace("<fullsize>", "<fullsize xmlns='urn:wrong'>"),
            valid.replace("<fullsize>", "<fullsize bytes='true'>"),
            valid.replace(
                "<fullsize>4096</fullsize>",
                "<fullsize>4096</fullsize><fullsize>4096</fullsize>",
            ),
            valid
                .replace("cdn_dataurl", "cdndataurl")
                .replace("cdn_datakey", "cdndatakey")
                .replace("fullsize", "datasize"),
            valid.replace("</dataitem>", "<datasize>4096</datasize></dataitem>"),
            valid.replace(
                "</dataitem>",
                "<shape><fullsize>4096</fullsize></shape></dataitem>",
            ),
            valid.replace("</dataitem>", "<cdn_encryver>1</cdn_encryver></dataitem>"),
            valid.replace(
                "1234567890abcdef1234567890abcdef",
                "00000000000000000000000000000000",
            ),
            valid.replace(
                "00112233445566778899aabbccddeeff",
                "00000000000000000000000000000000",
            ),
            valid.replace("<fullmd5>1234567890abcdef1234567890abcdef</fullmd5>", ""),
            valid.replace("stored.original", "https://untrusted.test/original"),
            valid.replace("4096", "16777217"),
            valid.replace(".jpg", ".webp"),
        ] {
            assert!(
                standalone_original(rejected.as_bytes()).is_none(),
                "{rejected}"
            );
        }
    }

    #[test]
    fn favorites_standalone_original_file_is_opaque_and_exposes_only_safe_display_name() {
        let xml = |optional: &str, size: usize| {
            format!(
                concat!(
                    "<favitem type='8'><datalist><dataitem datatype='8' dataid='inside-only'>",
                    "<cdn_dataurl>opaque.original</cdn_dataurl>",
                    "<cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey>",
                    "<fullsize>{size}</fullsize><fullmd5>1234567890abcdef1234567890abcdef</fullmd5>",
                    "{optional}</dataitem></datalist></favitem>"
                ),
                size = size,
                optional = optional,
            )
        };
        let display = "<datatitle>备份 &amp; 文件.tar.gz</datatitle><datafmt>.GZ</datafmt>";
        let raw = xml(display, MAX_FILE);
        let original = standalone_original(raw.as_bytes()).unwrap();
        assert_eq!(original.len(), MAX_FILE);
        assert_eq!(original.format, Format::File);
        assert_eq!(original.format.kind(), None);
        assert_eq!(original.format.filetype(), 10001);
        assert_eq!(original.format.label(), "file");
        assert_eq!(original.public_kind(), "file");
        assert_eq!(original.display_name(), Some("备份 & 文件.tar.gz"));
        let changed = xml("<datatitle>different.tar.gz</datatitle>", MAX_FILE);
        assert!(standalone_original(changed.as_bytes()).unwrap() != original);

        for name in [
            "",
            "<datatitle>../secret.txt</datatitle>",
            "<datatitle>/tmp/private.txt</datatitle>",
            "<datatitle>C:\\private.txt</datatitle>",
            "<datatitle>&#8238;shown.txt</datatitle>",
            "<datatitle>&#10;leading</datatitle>",
            "<datatitle>one</datatitle><datatitle>two</datatitle>",
            "<datatitle xmlns='urn:other'>hidden</datatitle>",
            "<sub><datatitle>hidden</datatitle></sub>",
            "<datatitle>archive.tar.gz</datatitle><datafmt>zip</datafmt>",
            "<datatitle>archive</datatitle><datafmt>zip</datafmt>",
            "<datatitle>photo.jpg.exe</datatitle><datafmt>.jpg</datafmt>",
            "<datatitle>photo.jpg.</datatitle><datafmt>.</datafmt>",
        ] {
            let raw = xml(name, 64);
            let asset = standalone_original(raw.as_bytes()).unwrap();
            assert_eq!(asset.len(), 64);
            assert!(asset.display_name().is_none());
        }
        let undelimited = xml("<datatitle>plain.TXT</datatitle><datafmt>txt</datafmt>", 64);
        assert_eq!(
            standalone_original(undelimited.as_bytes())
                .unwrap()
                .display_name(),
            Some("plain.TXT")
        );
        let no_hint = xml("<datatitle>notype</datatitle>", 64);
        assert_eq!(
            standalone_original(no_hint.as_bytes())
                .unwrap()
                .display_name(),
            Some("notype")
        );
        for invalid in [
            xml("", MAX_FILE + 1),
            xml("<datafmt>../secret</datafmt>", 64),
            xml("<datafmt>txt</datafmt><datafmt>jpg</datafmt>", 64),
            xml("<datafmt xmlns='urn:other'>txt</datafmt>", 64),
            xml(display, 64).replace("datatype='8'", "datatype='2'"),
            xml(display, 64).replace("type='8'", "type='20'"),
        ] {
            assert!(standalone_original(invalid.as_bytes()).is_none());
        }
    }

    #[test]
    fn favorites_standalone_original_voice_requires_direct_bounded_silk() {
        let xml = |format: &str, size: usize| {
            format!(
                concat!(
                    "<favitem type='3'><datalist><dataitem datatype='3' dataid='inside-voice'>",
                    "{format}<datatitle>not an exported voice name</datatitle>",
                    "<cdn_dataurl>voice.original</cdn_dataurl>",
                    "<cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey>",
                    "<fullsize>{size}</fullsize><fullmd5>1234567890abcdef1234567890abcdef</fullmd5>",
                    "</dataitem></datalist></favitem>"
                ),
                size = size,
                format = format,
            )
        };
        for hint in ["<datafmt>silk</datafmt>", "<datafmt>.SiLK</datafmt>"] {
            let raw = xml(hint, MAX_VOICE);
            let original = standalone_original(raw.as_bytes()).unwrap();
            assert_eq!(original.format, Format::Silk);
            assert_eq!(original.format.kind(), None);
            assert_eq!(original.format.filetype(), 10001);
            assert_eq!(original.format.label(), "silk");
            assert_eq!(original.public_kind(), "voice");
            assert_eq!(original.display_name(), None);
            assert_eq!(original.len(), MAX_VOICE);
        }
        let silk = "<datafmt>silk</datafmt>";
        for invalid in [
            xml(silk, 9),
            xml(silk, MAX_VOICE + 1),
            xml("", 1024),
            xml("<datafmt>amr</datafmt>", 1024),
            xml("<datafmt>.speex</datafmt>", 1024),
            xml("<datafmt>silk</datafmt><datafmt>silk</datafmt>", 1024),
            xml("<datafmt xmlns='urn:other'>silk</datafmt>", 1024),
            xml(silk, 1024).replace("datatype='3'", "datatype='20'"),
            xml(silk, 1024).replace("type='3'", "type='20'"),
            xml(silk, 1024).replace("type='3'", "type='16'"),
            xml(silk, 1024)
                .replace("<fullsize>", "<datasize>")
                .replace("</fullsize>", "</datasize>"),
        ] {
            assert!(
                standalone_original(invalid.as_bytes()).is_none(),
                "{invalid}"
            );
        }
    }

    #[test]
    fn favorites_note_original_requires_own_role_size_and_digest_and_no_dialect_mix() {
        let image = concat!(
            "<dataitem datatype='2' htmlid='img' dataid='img-data'><datafmt>JPEG</datafmt>",
            "<cdndataurl>original-locator</cdndataurl><cdndatakey>00112233445566778899aabbccddeeff</cdndatakey>",
            "<datasize>100</datasize><fullmd5>00112233445566778899aabbccddeeff</fullmd5>",
            "<cdnthumburl>thumbnail-locator</cdnthumburl><thumbsize>8</thumbsize></dataitem>"
        );
        let xml = fixture("<object data-type='2' id='img' name='img'/>", image);
        let item = original(xml.as_bytes(), 1).unwrap();
        assert_eq!(item.resource.locator.as_str(), "original-locator");
        assert_eq!(item.len(), 100);
        assert_eq!(item.format, Format::Jpeg);
        assert!(original(xml.as_bytes(), 2).is_none());
        for changed in [
            xml.replace("JPEG", "MP4"),
            xml.replace("<datasize>100</datasize>", "<fullsize>100</fullsize>"),
            xml.replace("<cdndataurl>original-locator</cdndataurl>", ""),
            xml.replace("<datasize>100</datasize>", "<datasize>16777217</datasize>"),
            xml.replace(
                "</dataitem><dataitem datatype='8'",
                "</dataitem><dataitem datatype='4' htmlid='img'/><dataitem datatype='8'",
            ),
        ] {
            assert!(original(changed.as_bytes(), 1).is_none());
        }
    }

    #[tokio::test]
    async fn favorites_note_http_pipeline_verifies_consecutive_ranges_before_receipt() {
        let plain = [vec![9; HTTP_RANGE], b"Fixture tail.".to_vec()].concat();
        let key = [7; 16];
        // Synthetic OpenSSL ECB vectors for one repeated block and the padded tail.
        let cipher = [
            hex_array::<16>("914f1280a9a52f6b4639517d8ccdd2bc")
                .unwrap()
                .repeat(HTTP_RANGE / 16),
            hex_array::<16>("60eff7a5046878c747fba00a631937ce")
                .unwrap()
                .to_vec(),
        ]
        .concat();
        let resource = Resource {
            len: plain.len(),
            key: Zeroizing::new(key),
            locator: Zeroizing::new("fixture-original".into()),
            md5: hex_array(&lower_md5(&plain)).unwrap(),
            md5_wire: lower_md5(&plain),
            data_id: "fixture-data".into(),
        };
        for fault in ["none", "header", "no_seq", "range", "digest", "framing"] {
            let (mut client, server) = tokio::io::duplex(4096);
            let mut output = Vec::new();
            let read = read_pipeline(
                &mut client,
                "8.8.4.4".parse().unwrap(),
                &resource,
                &mut output,
                &|| true,
                |window| {
                    Ok(Zeroizing::new(pack_cdn(&request(
                        &resource, 10001, 5, "fixture", window,
                    ))?))
                },
            );
            let serve = async {
                let mut server = BufReader::new(server);
                let total = cipher.len();
                for (index, chunk) in cipher.chunks(HTTP_RANGE).enumerate() {
                    let start = index * HTTP_RANGE;
                    let end = start + chunk.len() - 1;
                    let mut line = String::new();
                    server.read_line(&mut line).await.unwrap();
                    assert_eq!(line, "POST /downloadstorage HTTP/1.1\r\n");
                    let (mut length, mut seq) = (0, String::new());
                    loop {
                        line.clear();
                        server.read_line(&mut line).await.unwrap();
                        if line == "\r\n" {
                            break;
                        }
                        if let Some(field) = line.strip_prefix("Content-Length: ") {
                            length = field.trim().parse().unwrap();
                        } else if let Some(field) = line.strip_prefix("C-Seq: ") {
                            seq = field.trim().to_owned();
                        }
                    }
                    let mut body = vec![0; length];
                    server.read_exact(&mut body).await.unwrap();
                    let fields = unpack_cdn(&body).unwrap();
                    assert_eq!(fields["seq"], seq.as_bytes());
                    assert_eq!(fields["rangestart"], start.to_string().as_bytes());
                    assert_eq!(fields["rangeend"], end.to_string().as_bytes());
                    assert_eq!(fields["taskid"], b"5");
                    assert!(!fields.contains_key("rsavalue"));
                    let last = end + 1 == total;
                    let mut data = chunk.to_vec();
                    if last && fault == "digest" {
                        data[0] ^= 128;
                    }
                    let mut fields: CdnFields = [
                        ("seq", seq.as_bytes().to_vec()),
                        ("retcode", b"0".to_vec()),
                        ("totalsize", total.to_string().into_bytes()),
                        ("rangestart", start.to_string().into_bytes()),
                        (
                            "rangeend",
                            (end - usize::from(last && fault == "range"))
                                .to_string()
                                .into_bytes(),
                        ),
                        ("rawsize", resource.len.to_string().into_bytes()),
                        ("filedata", data),
                    ]
                    .into_iter()
                    .map(|(k, v)| (k.to_owned(), v))
                    .collect();
                    if last && fault == "no_seq" {
                        fields.remove("seq");
                    }
                    let mut reply = pack_cdn(&fields).unwrap();
                    if last && fault == "framing" {
                        reply.insert(0, 0xab);
                    }
                    let echo = if last && fault == "header" { "0" } else { &seq };
                    let head = format!(
                        "HTTP/1.1 200 OK\r\nC-Seq: {echo}\r\nContent-Length: {}\r\n\r\n",
                        reply.len()
                    );
                    server.write_all(head.as_bytes()).await.unwrap();
                    // For the intentionally rejected header the client may stop reading immediately.
                    let result = server.write_all(&reply).await;
                    if fault != "header" {
                        result.unwrap();
                    }
                }
            };
            let (result, ()) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
                tokio::join!(read, serve)
            })
            .await
            .expect("fixture timed out");
            if fault == "none" {
                assert_eq!(output, plain);
                assert!(result.is_ok());
            } else {
                assert!(result.is_err(), "{fault}");
            }
        }
        let (mut client, _unused) = tokio::io::duplex(64);
        let mut output = Vec::new();
        assert!(read_pipeline(
            &mut client,
            "8.8.4.4".parse().unwrap(),
            &resource,
            &mut output,
            &|| false,
            |_| panic!("must not dispatch after account scope ends")
        )
        .await
        .is_err());
        assert!(output.is_empty());
    }
}
