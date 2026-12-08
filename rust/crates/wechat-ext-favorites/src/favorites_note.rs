//! Metadata for WeChat notes with an independently uploaded HTML document.
//! An inline description or a chat attachment is not a note body.
use super::*;
use std::fmt::Write as _;
use zeroize::Zeroize;

const DOCUMENT_ROLE: &str = "WeNoteHtmlFile";
const MAX_NOTE_TEXT: usize = 64 * 1024;
const MAX_STRUCTURED_NOTE_TEXT: usize = 8192;
const MAX_DOCUMENT: usize = 512 * 1024;
const MAX_MIXED_OBJECTS: usize = 16;
const MAX_MEDIA: usize = 25 * 1024 * 1024;
const MAX_THUMBNAIL: usize = 2 * 1024 * 1024;
const MAX_PDF: usize = 24 * 1024 * 1024;

/// Check the exact display name of a reviewed PDF attachment. Never take a
/// basename from an untrusted path or silently normalize what was approved.
pub fn valid_favorite_pdf_name(value: &str) -> bool {
    value.len() <= 240
        && value == value.trim()
        && super::mutation::safe_xml_text(value)
        && value
            .rsplit_once('.')
            .is_some_and(|(stem, ext)| !stem.trim().is_empty() && ext.eq_ignore_ascii_case("pdf"))
        && !value.chars().any(|c| {
            c.is_control()
                || matches!(
                    c,
                    '/' | '\\' | ':' | '\u{061c}' | '\u{200e}' | '\u{200f}'
                        | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{206f}'
                )
        })
}

// The same bounded wire admission is used before storage and after its ACK.
// This is an envelope check, not a PDF safety claim or a renderer.
pub(crate) fn favorite_pdf_bytes(bytes: &[u8]) -> bool {
    favorite_pdf_size(bytes.len())
        && bytes.starts_with(b"%PDF-")
        && matches!(
            &bytes[5..9],
            [b'1', b'.', b'0'..=b'7', b'\r' | b'\n'] | [b'2', b'.', b'0', b'\r' | b'\n']
        )
        && bytes
            .iter()
            .rposition(|b| !b.is_ascii_whitespace())
            .is_some_and(|end| bytes[..=end].ends_with(b"%%EOF"))
}

pub(super) fn favorite_pdf_size(size: usize) -> bool {
    (256..=MAX_PDF).contains(&size)
}

pub(super) fn opaque_locator(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 4096
        && !value.contains("://")
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.+=/%@".contains(&b))
}

fn validate_note_identity(
    client: &str,
    source: &str,
    body: &str,
    summary: Option<&str>,
    created: u32,
) -> Result<()> {
    ensure!(
        created > 0
            && !client.is_empty()
            && client.len() <= 32
            && client.bytes().all(|b| b.is_ascii_digit())
            && client.ends_with(&created.to_string())
            && [source, body].into_iter().all(is_hex_id)
            && source != body
            && summary.is_none_or(|id| is_hex_id(id) && id != source && id != body),
        "Invalid favorite note identity"
    );
    Ok(())
}

pub(super) fn validate_note_owner(own: &str) -> Result<()> {
    ensure!(
        !own.is_empty() && own.len() <= 256 && super::mutation::safe_xml_text(own),
        "Invalid favorite note owner"
    );
    Ok(())
}

pub(super) fn is_hex_id(value: &str) -> bool {
    value.len() == 32
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn digest(md5: [u8; 16]) -> String {
    hex::encode(md5)
}

pub(super) fn head256(bytes: &[u8]) -> [u8; 16] {
    let mut prefix = zeroize::Zeroizing::new([0u8; 256]);
    let count = bytes.len().min(prefix.len());
    prefix[..count].copy_from_slice(&bytes[..count]);
    crate::crypto_helpers::md5_array(prefix.as_slice())
}

/// The UTF-8 HTML attachment and text summary for a text-only note. Neither is
/// sent by constructing this object.
pub struct TextNoteDocument {
    html: Vec<u8>,
    summary: String,
}

impl TextNoteDocument {
    /// Encode text-only blocks as ordered HTML paragraphs. User text is never
    /// treated as HTML or a URL.
    pub fn new(title: &str, blocks: &[String]) -> Result<Self> {
        ensure!(
            title.len() <= 256 && blocks.len() <= 64 && super::mutation::safe_xml_text(title),
            "Invalid favorite note title or block count"
        );
        let mut bytes = title.len();
        let mut summary = title.to_owned();
        let mut html = String::from("<html><head><meta charset=\"utf-8\"></head><body>");
        if !title.trim().is_empty() {
            append_paragraph(&mut html, title);
        }
        for text in blocks {
            bytes = bytes
                .checked_add(text.len())
                .ok_or_else(|| anyhow::anyhow!("Favorite note too large"))?;
            ensure!(
                bytes <= MAX_NOTE_TEXT && super::mutation::safe_xml_text(text),
                "Invalid favorite note text"
            );
            if !summary.is_empty() {
                summary.push('\n');
            }
            summary.push_str(text);
            append_paragraph(&mut html, text);
        }
        ensure!(!summary.trim().is_empty(), "Empty favorite note");
        // Keep an ordinary description for the list; it is not a body fallback.
        let limit = summary
            .char_indices()
            .map(|(at, _)| at)
            .take_while(|at| *at <= 1024)
            .last()
            .unwrap_or(0);
        if summary.len() > 1024 {
            summary.truncate(limit);
        }
        html.push_str("</body></html>");
        ensure!(
            html.len() <= MAX_DOCUMENT,
            "Favorite note HTML exceeds limit"
        );
        Ok(Self {
            html: html.into_bytes(),
            summary,
        })
    }

    /// HTML bytes to upload as the note document, not as a chat attachment.
    pub fn html(&self) -> &[u8] {
        &self.html
    }
}
impl Drop for TextNoteDocument {
    fn drop(&mut self) {
        self.html.zeroize();
        self.summary.zeroize();
    }
}

fn append_paragraph(html: &mut String, text: &str) {
    html.push_str("<p>");
    let text = text.replace("\r\n", "\n").replace('\r', "\n");
    for (index, line) in text.split('\n').enumerate() {
        if index > 0 {
            html.push_str("<br/>");
        }
        html.push_str(&super::mutation::escape(line));
    }
    html.push_str("</p>");
}

fn valid_note_link_label(text: &str) -> bool {
    (1..=256).contains(&text.len())
        && !text.trim().is_empty()
        && super::mutation::safe_xml_text(text)
        && !text.chars().any(|c| {
            c.is_control()
                || matches!(
                    c,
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

fn append_note_link(html: &mut String, text: &str, address: &str) {
    let href = zeroize::Zeroizing::new(
        super::mutation::escape(address)
            .replace('"', "&quot;")
            .replace('\'', "&#39;"),
    );
    html.push_str("<p><a href=\"");
    html.push_str(href.as_str());
    html.push_str("\">");
    html.push_str(&super::mutation::escape(text));
    html.push_str("</a></p>");
}

/// The unchanged native location descriptor from a selected type-6 favorite.
/// This is not a map URL, device location or coordinate-system conversion.
#[derive(Clone)]
pub struct FavoriteNoteLocation {
    coordinates: [zeroize::Zeroizing<String>; 3],
    labels: [Option<zeroize::Zeroizing<String>>; 3],
    title: Option<zeroize::Zeroizing<String>>,
}

const LOCATION_NUMBERS: [&str; 3] = ["lng", "lat", "scale"];
const LOCATION_LABELS: [&str; 3] = ["label", "poiname", "poiid"];
const LOCATION_LABEL_LIMITS: [usize; 3] = [4096, 4096, 1024];

impl FavoriteNoteLocation {
    /// Copy an exact standalone location declaration. The caller must have
    /// read this selected item with a guard for the same signed-in account.
    pub fn from_favorite_detail(detail: &Detail) -> Result<Self> {
        let invalid = || anyhow::anyhow!("Unsupported favorite location descriptor");
        ensure!(
            detail.id != 0 && !detail.deleted && (1..=MAX_DOCUMENT).contains(&detail.content.len()),
            "Invalid favorite location detail"
        );
        let doc = parse_readback(&detail.content, 1024).ok_or_else(invalid)?;
        let root = doc.root_element();
        ensure!(
            location_tag(root, "favitem")
                && root.attribute("type") == Some("6")
                && root.attributes().all(|attr| attr.namespace().is_none()),
            "Favorite is not a standalone location"
        );
        let record = unique_child(root, "locitem").ok_or_else(invalid)?;
        ensure!(
            root.descendants().all(|node| {
                (!node.has_tag_name("locitem") || node == record) && !node.has_tag_name("dataitem")
            }),
            "Ambiguous favorite location record"
        );
        Self::from_record(root, record).ok_or_else(invalid)
    }

    fn from_record(
        scope: roxmltree::Node<'_, '_>,
        record: roxmltree::Node<'_, '_>,
    ) -> Option<Self> {
        if !location_tag(record, "locitem")
            || record.attributes().len() != 0
            || !record.children().all(|node| {
                if node.is_element() {
                    let name = node.tag_name().name();
                    node.tag_name().namespace().is_none()
                        && (LOCATION_NUMBERS.contains(&name) || LOCATION_LABELS.contains(&name))
                } else {
                    location_whitespace(node)
                }
            })
        {
            return None;
        }
        let [lng, lat, scale] =
            LOCATION_NUMBERS.map(|name| location_scalar(unique_child(record, name)?, 32));
        let coordinates = [lng?, lat?, scale?];
        for (raw, bound) in coordinates.iter().zip([180.0, 90.0, f64::MAX]) {
            let value = raw.parse::<f64>().ok()?;
            if !(-bound..=bound).contains(&value) {
                return None;
            }
        }
        let [label, poi_name, poi_id] = std::array::from_fn::<_, 3, _>(|index| {
            optional_location_scalar(record, LOCATION_LABELS[index], LOCATION_LABEL_LIMITS[index])
        });
        Some(Self {
            coordinates: coordinates.map(|value| zeroize::Zeroizing::new(value.to_owned())),
            labels: [label?, poi_name?, poi_id?]
                .map(|value| value.map(|value| zeroize::Zeroizing::new(value.to_owned()))),
            title: optional_location_scalar(scope, "datatitle", 256)?
                .map(|value| zeroize::Zeroizing::new(value.to_owned())),
        })
    }

    pub(super) fn append_xml(
        &self,
        output: &mut String,
        html_id: &str,
        data_id: &str,
    ) -> Result<()> {
        write!(
            output,
            "<dataitem datatype=\"6\" dataid=\"{data_id}\" htmlid=\"{html_id}\">"
        )?;
        if let Some(title) = &self.title {
            append_location_field(output, "datatitle", title)?;
        }
        output.push_str("<locitem>");
        for (name, value) in LOCATION_NUMBERS.into_iter().zip(&self.coordinates) {
            append_location_field(output, name, value)?;
        }
        for (name, value) in LOCATION_LABELS.into_iter().zip(&self.labels) {
            if let Some(value) = value {
                append_location_field(output, name, value)?;
            }
        }
        output.push_str("</locitem></dataitem>");
        Ok(())
    }

    pub(super) fn from_note_row(
        row: roxmltree::Node<'_, '_>,
        html_id: &str,
        data_id: &str,
    ) -> Option<Self> {
        if !location_tag(row, "dataitem")
            || row.attributes().len() != 3
            || row.attribute("datatype") != Some("6")
            || row.attribute("htmlid") != Some(html_id)
            || row.attribute("dataid") != Some(data_id)
            || !row.children().all(|node| {
                location_tag(node, "datatitle")
                    || location_tag(node, "locitem")
                    || location_whitespace(node)
            })
        {
            return None;
        }
        Self::from_record(row, unique_child(row, "locitem")?)
    }

    fn matches_row(
        &self,
        row: roxmltree::Node<'_, '_>,
        html_id: &str,
        data_id: &str,
    ) -> Option<()> {
        let actual = Self::from_note_row(row, html_id, data_id)?;
        (self
            .coordinates
            .iter()
            .zip(&actual.coordinates)
            .all(|(a, b)| a.as_str() == b.as_str())
            && self
                .labels
                .iter()
                .zip(&actual.labels)
                .all(|(a, b)| location_optional_text(a) == location_optional_text(b))
            && location_optional_text(&self.title) == location_optional_text(&actual.title))
        .then_some(())
    }
}

fn location_optional_text(value: &Option<zeroize::Zeroizing<String>>) -> Option<&str> {
    value.as_deref().map(String::as_str)
}

fn append_location_field(output: &mut String, name: &str, value: &str) -> Result<()> {
    // Literal CR in an XML text node would be normalized to LF.
    let escaped = zeroize::Zeroizing::new(super::mutation::escape(value).replace('\r', "&#13;"));
    write!(output, "<{name}>{}</{name}>", escaped.as_str())?;
    Ok(())
}

fn location_tag(node: roxmltree::Node<'_, '_>, name: &str) -> bool {
    node.has_tag_name(name) && node.tag_name().namespace().is_none()
}

pub(super) fn note_location_scope(
    root: roxmltree::Node<'_, '_>,
    datalist: roxmltree::Node<'_, '_>,
    count: usize,
) -> bool {
    root.descendants()
        .filter(|node| node.has_tag_name("locitem"))
        .count()
        == count
        && (count == 0
            || (location_tag(root, "favitem")
                && location_tag(datalist, "datalist")
                && root.attributes().all(|attr| attr.namespace().is_none())
                && datalist.attributes().all(|attr| attr.namespace().is_none())
                && root.descendants().all(|node| {
                    !node.has_tag_name("dataitem")
                        || (location_tag(node, "dataitem") && node.parent() == Some(datalist))
                })))
}

fn location_whitespace(node: roxmltree::Node<'_, '_>) -> bool {
    node.is_text()
        && node.text().is_some_and(|text| {
            text.bytes()
                .all(|byte| matches!(byte, b' ' | b'\t' | b'\r' | b'\n'))
        })
}

fn location_scalar<'a>(node: roxmltree::Node<'a, '_>, max: usize) -> Option<&'a str> {
    let mut children = node.children();
    let first = children.next()?;
    if node.tag_name().namespace().is_some()
        || node.attributes().len() != 0
        || !first.is_text()
        || children.next().is_some()
    {
        return None;
    }
    let value = first.text()?;
    (!value.is_empty() && value.len() <= max && super::mutation::safe_xml_text(value))
        .then_some(value)
}

fn optional_location_scalar<'a>(
    scope: roxmltree::Node<'a, '_>,
    name: &str,
    max: usize,
) -> Option<Option<&'a str>> {
    let mut children = scope.children().filter(|node| node.has_tag_name(name));
    let first = children.next();
    if children.next().is_some() {
        return None;
    }
    match first {
        Some(node) => Some(Some(location_scalar(node, max)?)),
        None => Some(None),
    }
}

/// One block of locally reviewed note content. Media bytes live separately.
pub enum MixedNoteBlock {
    /// Plain user text, encoded rather than interpreted.
    Text(String),
    /// A labeled inline HTTP(S) anchor, not a separate webpage favorite.
    Link {
        /// The visible plain-text label.
        text: String,
        /// The validated address, never fetched by constructing the note.
        address: String,
    },
    /// A single native checklist line, not raw HTML.
    Todo {
        /// The authored text of the task.
        text: String,
        /// Whether the task was marked complete in the reviewed draft.
        checked: bool,
    },
    /// A native separator with no text or external resource.
    Divider,
    /// Copy a typed location already selected from Favorites on this account.
    Location(FavoriteNoteLocation),
    /// Reference an image from the same reviewed draft.
    Image,
    /// Reference a video from the same reviewed draft.
    Video,
    /// Reference a PDF file from the same reviewed draft.
    File,
}

/// Reference that must be paired with this block's completed CDN receipt.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MixedNoteMediaKind {
    /// Image attachment type 2.
    Image,
    /// Video attachment type 4.
    Video,
    /// Original-only file attachment type 8, distinct from the note body.
    File,
}

impl MixedNoteMediaKind {
    fn datatype(self) -> &'static str {
        match self {
            Self::Image => "2",
            Self::Video => "4",
            Self::File => "8",
        }
    }
}

/// One native HTML reference and its position in the approved block list.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct MixedNoteMediaRef {
    /// Zero-based block index, not a CDN locator or remote item ID.
    pub block_index: usize,
    /// Element identifier written to both the HTML object and attachment row.
    pub html_id: String,
    /// Media kind that must be preserved by the attachment upload.
    pub kind: MixedNoteMediaKind,
}

/// A bounded description of the document's native mixed text/media layout.
/// This is only the HTML body, not a cloud item, locator or media receipt.
pub struct MixedNoteDocument {
    html: Vec<u8>,
    media: Vec<MixedNoteMediaRef>,
    objects: Vec<MixedNoteObject>,
    summary: Option<zeroize::Zeroizing<String>>,
    has_structured_blocks: bool,
}

enum MixedNoteObject {
    Transfer,
    Location {
        html_id: String,
        location: FavoriteNoteLocation,
    },
}

fn append_mixed_note_object(html: &mut String, previous: usize, datatype: &str) -> Result<String> {
    ensure!(
        previous < MAX_MIXED_OBJECTS,
        "Too many mixed favorite note objects"
    );
    let html_id = format!("WeNote_{}", previous + 1);
    write!(
        html,
        "<object data-type=\"{datatype}\" id=\"{html_id}\" name=\"{html_id}\" class=\"item item-\"></object>"
    )?;
    Ok(html_id)
}

impl MixedNoteDocument {
    /// Generate a body with sequential per-note HTML identifiers and no
    /// external URLs, executable markup or user-defined object attributes.
    pub fn new(title: &str, blocks: &[MixedNoteBlock]) -> Result<Self> {
        ensure!(
            title.len() <= 256 && blocks.len() <= 64 && super::mutation::safe_xml_text(title),
            "Invalid mixed favorite note title or block count"
        );
        let mut bytes = title.len();
        let mut has_text = !title.trim().is_empty();
        let has_structured_blocks = blocks.iter().any(|block| {
            matches!(
                block,
                MixedNoteBlock::Todo { .. }
                    | MixedNoteBlock::Divider
                    | MixedNoteBlock::Location(_)
                    | MixedNoteBlock::Link { .. }
            )
        });
        let text_limit = if has_structured_blocks {
            MAX_STRUCTURED_NOTE_TEXT
        } else {
            MAX_NOTE_TEXT
        };
        let mut html = String::from("<html><head><meta charset=\"utf-8\"></head><body>");
        let mut media = Vec::new();
        let mut objects = Vec::new();
        let mut summary = String::new();
        if has_text {
            append_paragraph(&mut html, title);
            summary.push_str(title);
        }
        for (index, block) in blocks.iter().enumerate() {
            match block {
                MixedNoteBlock::Text(text) | MixedNoteBlock::Todo { text, .. } => {
                    bytes = bytes
                        .checked_add(text.len())
                        .ok_or_else(|| anyhow::anyhow!("Mixed favorite note too large"))?;
                    ensure!(
                        bytes <= text_limit && super::mutation::safe_xml_text(text),
                        "Invalid mixed favorite note text"
                    );
                    has_text |= !text.trim().is_empty();
                    if !summary.is_empty() {
                        summary.push('\n');
                    }
                    summary.push_str(text);
                    if let MixedNoteBlock::Todo { checked, .. } = block {
                        ensure!(
                            !text.trim().is_empty()
                                && !text.contains(['\r', '\n', '\u{85}', '\u{2028}', '\u{2029}']),
                            "Favorite checklist items require nonblank single-line text"
                        );
                        html.push_str(if *checked {
                            "<wn-todo checked=\"1\">"
                        } else {
                            "<wn-todo checked=\"0\">"
                        });
                        html.push_str(&super::mutation::escape(text));
                        html.push_str("</wn-todo>");
                    } else {
                        append_paragraph(&mut html, text);
                    }
                }
                MixedNoteBlock::Link { text, address } => {
                    ensure!(
                        valid_note_link_label(text) && (1..=2048).contains(&address.len()),
                        "Invalid favorite note link label or address length"
                    );
                    bytes = bytes
                        .checked_add(text.len())
                        .and_then(|bytes| bytes.checked_add(address.len()))
                        .ok_or_else(|| anyhow::anyhow!("Mixed favorite note too large"))?;
                    ensure!(
                        bytes <= text_limit,
                        "Mixed favorite note text exceeds limit"
                    );
                    let address = zeroize::Zeroizing::new(super::favorite_web_address(address)?);
                    has_text = true;
                    if !summary.is_empty() {
                        summary.push('\n');
                    }
                    summary.push_str(text);
                    append_note_link(&mut html, text, &address);
                }
                MixedNoteBlock::Divider => html.push_str("<hr/>"),
                MixedNoteBlock::Location(location) => {
                    let html_id = append_mixed_note_object(&mut html, objects.len(), "6")?;
                    objects.push(MixedNoteObject::Location {
                        html_id,
                        location: location.clone(),
                    });
                }
                MixedNoteBlock::Image | MixedNoteBlock::Video | MixedNoteBlock::File => {
                    let kind = match block {
                        MixedNoteBlock::Image => MixedNoteMediaKind::Image,
                        MixedNoteBlock::Video => MixedNoteMediaKind::Video,
                        MixedNoteBlock::File => MixedNoteMediaKind::File,
                        _ => unreachable!(),
                    };
                    let html_id =
                        append_mixed_note_object(&mut html, objects.len(), kind.datatype())?;
                    media.push(MixedNoteMediaRef {
                        block_index: index,
                        html_id,
                        kind,
                    });
                    objects.push(MixedNoteObject::Transfer);
                }
            }
        }
        ensure!(
            has_text || has_structured_blocks || !media.is_empty(),
            "Empty mixed favorite note"
        );
        let mut summary = zeroize::Zeroizing::new(summary);
        let mut normalized =
            zeroize::Zeroizing::new(summary.replace("\r\n", "\n").replace('\r', "\n"));
        if has_text && normalized.len() > 1024 {
            let boundary = normalized.floor_char_boundary(1024);
            // A long leading blank block must not turn authored text into an
            // apparently media-only note merely because of the summary limit.
            if normalized[..boundary].trim().is_empty() {
                let leading = normalized.len() - normalized.trim_start().len();
                normalized.drain(..leading);
            }
            let boundary = normalized.floor_char_boundary(1024);
            normalized.truncate(boundary);
        }
        summary.zeroize();
        html.push_str("</body></html>");
        ensure!(
            html.len() <= MAX_DOCUMENT,
            "Mixed favorite note HTML exceeds limit"
        );
        Ok(Self {
            html: html.into_bytes(),
            media,
            objects,
            summary: has_text.then_some(normalized),
            has_structured_blocks,
        })
    }

    /// Native-shaped HTML, to be treated as a separate encrypted resource.
    pub fn html(&self) -> &[u8] {
        &self.html
    }

    /// Reconcile this exact list with the separately uploaded attachments.
    pub fn media(&self) -> &[MixedNoteMediaRef] {
        &self.media
    }

    /// True only when the reviewed draft includes a typed checklist,
    /// divider, link, or location block. Escaped text that looks like HTML is not a block.
    pub fn has_structured_blocks(&self) -> bool {
        self.has_structured_blocks
    }
}

impl Drop for MixedNoteDocument {
    fn drop(&mut self) {
        self.html.zeroize();
    }
}

/// Material obtained from a completed Favorites-specific document transfer. A
/// caller must obtain it from its authenticated upload, never from the editor.
pub struct NoteDocumentUpload {
    file_id: String,
    aes_key: [u8; 16],
    md5: [u8; 16],
    bytes: u32,
    storage_sha256: Option<[u8; 32]>,
}

pub(super) struct RevisionReceipt<'a> {
    pub file_id: &'a str,
    pub aes_key: &'a [u8; 16],
    pub md5: [u8; 16],
    pub bytes: u32,
    pub sha256: [u8; 32],
}

impl NoteDocumentUpload {
    /// Admit an opaque locator, exact uploaded plaintext size and checksum from
    /// the verified Favorites upload response. No request is made.
    pub fn from_completed_transfer(
        file_id: String,
        aes_key: [u8; 16],
        md5: [u8; 16],
        bytes: u32,
    ) -> Result<Self> {
        ensure!(
            (1..=MAX_DOCUMENT as u32).contains(&bytes) && opaque_locator(&file_id),
            "Invalid favorite note document receipt"
        );
        Ok(Self {
            file_id,
            aes_key,
            md5,
            bytes,
            storage_sha256: None,
        })
    }

    pub(super) fn from_verified_storage_reply(
        file_id: String,
        aes_key: [u8; 16],
        md5: [u8; 16],
        bytes: u32,
        sha256: [u8; 32],
    ) -> Result<Self> {
        let mut value = Self::from_completed_transfer(file_id, aes_key, md5, bytes)?;
        value.storage_sha256 = Some(sha256);
        Ok(value)
    }

    pub(super) fn revision_fields(&self) -> Option<RevisionReceipt<'_>> {
        Some(RevisionReceipt {
            file_id: &self.file_id,
            aes_key: &self.aes_key,
            md5: self.md5,
            bytes: self.bytes,
            sha256: self.storage_sha256?,
        })
    }
}

impl Drop for NoteDocumentUpload {
    fn drop(&mut self) {
        self.file_id.zeroize();
        self.aes_key.zeroize();
    }
}

/// Bounded original-file formats supported by the offline registration
/// profile. These are not transport capabilities or transcode requests.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MixedNoteMediaFormat {
    /// JPEG picture.
    Jpeg,
    /// PNG picture.
    Png,
    /// ISO BMFF MP4 video (not QuickTime or HEIF).
    Mp4,
    /// PDF attachment checked only as a bounded, opaque file.
    Pdf,
}

impl MixedNoteMediaFormat {
    fn kind(self) -> MixedNoteMediaKind {
        match self {
            Self::Jpeg | Self::Png => MixedNoteMediaKind::Image,
            Self::Mp4 => MixedNoteMediaKind::Video,
            Self::Pdf => MixedNoteMediaKind::File,
        }
    }

    fn datafmt(self) -> &'static str {
        match self {
            Self::Jpeg => "jpg",
            Self::Png => "png",
            Self::Mp4 => "mp4",
            Self::Pdf => "pdf",
        }
    }

    fn matches_container(self, bytes: &[u8]) -> bool {
        match self {
            Self::Jpeg => {
                bytes.len() >= 4
                    && bytes.starts_with(&[0xff, 0xd8, 0xff])
                    && bytes.ends_with(&[0xff, 0xd9])
            }
            Self::Png => bytes.starts_with(b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR"),
            Self::Pdf => favorite_pdf_bytes(bytes),
            Self::Mp4 => {
                if bytes.len() < 16 || &bytes[4..8] != b"ftyp" {
                    return false;
                }
                let length = u32::from_be_bytes(bytes[..4].try_into().unwrap()) as usize;
                if !(16..=4096).contains(&length)
                    || length > bytes.len()
                    || !length.is_multiple_of(4)
                {
                    return false;
                }
                let major = &bytes[8..12];
                matches!(
                    major,
                    b"isom"
                        | b"iso2"
                        | b"iso4"
                        | b"iso5"
                        | b"iso6"
                        | b"mp41"
                        | b"mp42"
                        | b"avc1"
                        | b"hvc1"
                        | b"M4V "
                        | b"MSNV"
                )
            }
        }
    }
}

struct MixedNoteFileReceipt {
    file_id: String,
    aes_key: [u8; 16],
    md5: [u8; 16],
    head256: [u8; 16],
    bytes: u32,
}

impl MixedNoteFileReceipt {
    fn bind(
        file_id: String,
        aes_key: [u8; 16],
        md5: [u8; 16],
        bytes: u32,
        plaintext: &[u8],
        format: MixedNoteMediaFormat,
        max_size: usize,
    ) -> Result<Self> {
        let aes_key = zeroize::Zeroizing::new(aes_key);
        ensure!(
            opaque_locator(&file_id) && !file_id.starts_with('/') && *aes_key != [0; 16],
            "Invalid mixed favorite note resource receipt"
        );
        ensure!(
            (1..=max_size).contains(&plaintext.len())
                && bytes as usize == plaintext.len()
                && format.matches_container(plaintext)
                && md5 == crate::crypto_helpers::md5_array(plaintext),
            "Mixed favorite note resource differs from the uploaded source"
        );
        Ok(Self {
            file_id,
            aes_key: *aes_key,
            md5,
            head256: head256(plaintext),
            bytes,
        })
    }
}

impl Drop for MixedNoteFileReceipt {
    fn drop(&mut self) {
        self.file_id.zeroize();
        self.aes_key.zeroize();
    }
}

/// A completed original-file receipt bound to its exact reviewed bytes.
pub struct MixedNoteOriginalUpload {
    format: MixedNoteMediaFormat,
    receipt: MixedNoteFileReceipt,
}

impl MixedNoteOriginalUpload {
    /// Construct from an independently acknowledged Favorites transfer. This
    /// checks the file container marker, digest and size, not playback.
    pub fn from_completed_transfer(
        format: MixedNoteMediaFormat,
        file_id: String,
        aes_key: [u8; 16],
        md5: [u8; 16],
        bytes: u32,
        plaintext: &[u8],
    ) -> Result<Self> {
        Ok(Self {
            format,
            receipt: MixedNoteFileReceipt::bind(
                file_id, aes_key, md5, bytes, plaintext, format, MAX_MEDIA,
            )?,
        })
    }
}

/// Completed JPEG thumbnail transfer. An original-file receipt cannot fill
/// this role even when the original is also JPEG.
pub struct MixedNoteThumbnailUpload(MixedNoteFileReceipt);

impl MixedNoteThumbnailUpload {
    /// Bind a separate Favorites thumbnail receipt to the reviewed thumbnail.
    pub fn from_completed_transfer(
        file_id: String,
        aes_key: [u8; 16],
        md5: [u8; 16],
        bytes: u32,
        plaintext: &[u8],
    ) -> Result<Self> {
        MixedNoteFileReceipt::bind(
            file_id,
            aes_key,
            md5,
            bytes,
            plaintext,
            MixedNoteMediaFormat::Jpeg,
            MAX_THUMBNAIL,
        )
        .map(Self)
    }
}

/// The actual sender/recipient and server message identity of a reviewed
/// one-to-one service message. The caller must derive these from the current
/// account's confirmed message, not from display labels or imported bytes.
pub struct FavoriteDirectChatMediaSource {
    peer: String,
    outgoing: bool,
    server_id: u64,
    created: u32,
}

impl FavoriteDirectChatMediaSource {
    /// Bind a verified direct-chat message and the creation time of this new
    /// Favorite. `created` is not the timestamp of the original message.
    pub fn new(peer: String, outgoing: bool, server_id: u64, created: u32) -> Result<Self> {
        ensure!(
            direct_chat_identity(&peer)
                && (1..=i64::MAX as u64).contains(&server_id)
                && created != 0,
            "Invalid direct-chat favorite source"
        );
        Ok(Self {
            peer,
            outgoing,
            server_id,
            created,
        })
    }

    /// Confirm this reviewed source can be bound to the signed-in owner,
    /// before any transfer is started.
    pub fn matches_owner(&self, owner: &str) -> bool {
        direct_chat_identity(owner) && owner != self.peer.as_str()
    }

    fn native_source<'a>(&'a self, owner: &'a str) -> Option<(&'a str, &'a str, &'a str, String)> {
        if !self.matches_owner(owner) {
            return None;
        }
        // This native profile stores the conversation peer in fromusr and
        // the original endpoints in tousr and realchatname. It is therefore
        // not the self-authored/source-6 Favorite envelope.
        let recipient = if self.outgoing {
            self.peer.as_str()
        } else {
            owner
        };
        let original_sender = if self.outgoing {
            owner
        } else {
            self.peer.as_str()
        };
        Some((
            &self.peer,
            recipient,
            original_sender,
            format!("{recipient}#{}", self.server_id),
        ))
    }
}

fn direct_chat_identity(identity: &str) -> bool {
    identity.strip_prefix("wxid_").is_some_and(|suffix| {
        (1..=64).contains(&suffix.len())
            && suffix
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
    })
}

/// One standalone image or video declaration tied to separately confirmed
/// original and JPEG thumbnail transfers, never a note or raw XML payload.
pub struct UploadedFavoriteChatMedia {
    source: FavoriteDirectChatMediaSource,
    client_id: String,
    data_id: String,
    original: MixedNoteOriginalUpload,
    thumbnail: MixedNoteThumbnailUpload,
}

impl UploadedFavoriteChatMedia {
    pub fn bind(
        source: FavoriteDirectChatMediaSource,
        client_id: String,
        data_id: String,
        original: MixedNoteOriginalUpload,
        thumbnail: MixedNoteThumbnailUpload,
    ) -> Result<Self> {
        let created = source.created.to_string();
        ensure!(
            is_hex_id(&data_id)
                && client_id.len() <= 32
                && client_id
                    .strip_suffix(created.as_str())
                    .is_some_and(|nonce| {
                        !nonce.starts_with('0')
                            && nonce.bytes().all(|byte| byte.is_ascii_digit())
                            && nonce.parse::<u64>().is_ok_and(|value| value > 0)
                    })
                && matches!(
                    original.format,
                    MixedNoteMediaFormat::Jpeg
                        | MixedNoteMediaFormat::Png
                        | MixedNoteMediaFormat::Mp4
                )
                && original.receipt.file_id != thumbnail.0.file_id,
            "Invalid favorite chat-media contract or resource roles"
        );
        Ok(Self {
            source,
            client_id,
            data_id,
            original,
            thumbnail,
        })
    }

    pub(crate) fn encode_registration(&self, base: &[u8], own: &str) -> Result<Vec<u8>> {
        use super::mutation::escape;
        let (from, to, real, identity) = self.source.native_source(own).ok_or_else(|| {
            anyhow::anyhow!("Favorite chat source does not match signed-in account")
        })?;
        let kind = self.original.format.kind().datatype();
        let original = &self.original.receipt;
        let thumb = &self.thumbnail.0;
        let key = zeroize::Zeroizing::new(hex::encode(original.aes_key));
        let thumb_key = zeroize::Zeroizing::new(hex::encode(thumb.aes_key));
        let xml = zeroize::Zeroizing::new(format!(
            concat!(
                "<favitem type=\"{kind}\"><ctrlflag>0</ctrlflag><version>0</version>",
                "<source sourcetype=\"21\" sourceid=\"{source_id}\"><fromusr>{from}</fromusr>",
                "<tousr>{to}</tousr><realchatname>{real}</realchatname><msgid>{message}</msgid>",
                "<createtime>{created}</createtime></source>",
                "<datalist><dataitem datatype=\"{kind}\" dataid=\"{data_id}\" datasourceid=\"{source_id}\">",
                "<datafmt>{datafmt}</datafmt><thumbfullsize>{thumb_len}</thumbfullsize>",
                "<cdn_dataurl>{file_id}</cdn_dataurl><cdn_datakey>{key}</cdn_datakey>",
                "<cdn_thumburl>{thumb_id}</cdn_thumburl><cdn_thumbkey>{thumb_key}</cdn_thumbkey>",
                "<head256md5>{head}</head256md5><fullmd5>{md5}</fullmd5>",
                "<thumbhead256md5>{thumb_head}</thumbhead256md5><thumbfullmd5>{thumb_md5}</thumbfullmd5>",
                "<fullsize>{len}</fullsize></dataitem></datalist></favitem>"
            ),
            kind = kind,
            source_id = escape(&identity),
            from = from,
            to = to,
            real = real,
            message = self.source.server_id,
            created = self.source.created,
            data_id = self.data_id,
            datafmt = self.original.format.datafmt(),
            thumb_len = thumb.bytes,
            file_id = escape(&original.file_id),
            key = key.as_str(),
            thumb_id = escape(&thumb.file_id),
            thumb_key = thumb_key.as_str(),
            head = digest(original.head256),
            md5 = digest(original.md5),
            thumb_head = digest(thumb.head256),
            thumb_md5 = digest(thumb.md5),
            len = original.bytes,
        ));
        super::p::message(&[
            super::p::bytes(1, base),
            super::p::bytes(2, self.client_id.as_bytes()),
            super::p::uint(3, if kind == "2" { 2 } else { 4 }),
            super::p::uint(4, 21),
            super::p::bytes(5, identity.as_bytes()),
            super::p::bytes(6, xml.as_bytes()),
        ])
    }

    /// Compare the exact acknowledged direct-chat original and thumbnail
    /// with a fresh detail from the same account. No transfer occurs.
    pub fn matches_readback(&self, detail: &Detail, id: u32, own: &str) -> bool {
        id > 0
            && detail.id == id
            && !detail.deleted
            && detail.sequence > 0
            && (1..=64 * 1024).contains(&detail.content.len())
            && self.valid_readback(&detail.content, own).is_some()
    }

    fn valid_readback(&self, raw: &[u8], own: &str) -> Option<()> {
        use super::mutation::{inline_child, inline_scalar, inline_source_id, scope_attribute};
        const ORIGINAL: [&str; 5] = [
            "cdn_dataurl",
            "cdn_datakey",
            "fullsize",
            "fullmd5",
            "head256md5",
        ];
        const THUMBNAIL: [&str; 5] = [
            "cdn_thumburl",
            "cdn_thumbkey",
            "thumbfullsize",
            "thumbfullmd5",
            "thumbhead256md5",
        ];
        let (from, to, real, identity) = self.source.native_source(own)?;
        let doc = parse_readback(raw, 1024)?;
        let root = doc.root_element();
        let kind = self.original.format.kind().datatype();
        if !root.has_tag_name("favitem")
            || root.tag_name().namespace().is_some()
            || scope_attribute(root, "type")? != kind
        {
            return None;
        }
        let source = inline_child(root, "source")?;
        if scope_attribute(source, "sourcetype")? != "21"
            || inline_source_id(source)? != identity.as_str()
            || inline_scalar(source, "fromusr")? != from
            || inline_scalar(source, "tousr")? != to
            || inline_scalar(source, "realchatname")? != real
            || inline_scalar(source, "msgid")? != self.source.server_id.to_string()
            || inline_scalar(source, "createtime")? != self.source.created.to_string()
        {
            return None;
        }
        let list = inline_child(root, "datalist")?;
        if !list
            .attributes()
            .all(|attr| attr.namespace().is_none() && attr.name() == "count" && attr.value() == "1")
        {
            return None;
        }
        let row = inline_child(list, "dataitem")?;
        if scope_attribute(row, "datatype")? != kind
            || scope_attribute(row, "dataid")? != self.data_id.as_str()
            || scope_attribute(row, "datasourceid")? != identity.as_str()
            || row.attributes().any(|attr| {
                attr.namespace().is_some() || (attr.name() == "htmlid" && !attr.value().is_empty())
            })
            || !list.children().all(|node| {
                node == row || (node.is_text() && node.text().is_some_and(|s| s.trim().is_empty()))
            })
        {
            return None;
        }
        let fmt = inline_scalar(row, "datafmt")?;
        if fmt.strip_prefix('.').unwrap_or(fmt) != self.original.format.datafmt()
            || root.descendants().any(|node| {
                let name = node.tag_name().name();
                node.is_element()
                    && (((name == "datalist" && node != list)
                        || (name == "dataitem" && node != row))
                        || matches!(
                            name,
                            "cdndataurl"
                                | "cdndatakey"
                                | "datasize"
                                | "cdnthumburl"
                                | "cdnthumbkey"
                        )
                        || ((ORIGINAL.contains(&name) || THUMBNAIL.contains(&name))
                            && (node.parent() != Some(row)
                                || node.tag_name().namespace().is_some()
                                || node.attributes().len() != 0)))
            })
            || (row.children().any(|n| n.has_tag_name("cdn_encryver"))
                && inline_scalar(row, "cdn_encryver")? != "0")
        {
            return None;
        }
        for field in ORIGINAL.into_iter().chain(THUMBNAIL) {
            inline_scalar(row, field)?;
        }
        if inline_scalar(row, "fullsize")? != self.original.receipt.bytes.to_string()
            || inline_scalar(row, "thumbfullsize")? != self.thumbnail.0.bytes.to_string()
        {
            return None;
        }
        check_resource(row, &self.original.receipt, ORIGINAL)?;
        check_resource(row, &self.thumbnail.0, THUMBNAIL)
    }
}

/// One attachment with its exact independently acknowledged resource roles.
pub struct UploadedMixedNoteAttachment {
    reference: MixedNoteMediaRef,
    data_id: String,
    original: MixedNoteOriginalUpload,
    metadata: MixedNoteAttachmentMetadata,
}

enum MixedNoteAttachmentMetadata {
    Visual(MixedNoteThumbnailUpload),
    File { title: String },
}

impl UploadedMixedNoteAttachment {
    /// Associate the exact HTML reference with its two transfer receipts.
    /// The final note binding also rejects reordered or missing references.
    pub fn bind(
        reference: &MixedNoteMediaRef,
        data_id: String,
        original: MixedNoteOriginalUpload,
        thumbnail: MixedNoteThumbnailUpload,
    ) -> Result<Self> {
        ensure!(
            is_hex_id(&data_id)
                && reference.kind == original.format.kind()
                && reference.kind != MixedNoteMediaKind::File
                && original.receipt.file_id != thumbnail.0.file_id,
            "Invalid mixed favorite note reference or receipt roles"
        );
        Ok(Self {
            reference: reference.clone(),
            data_id,
            original,
            metadata: MixedNoteAttachmentMetadata::Visual(thumbnail),
        })
    }

    /// Associate the approved filename and PDF original with a file object.
    /// This role has no thumbnail transfer or public URL.
    pub fn bind_file(
        reference: &MixedNoteMediaRef,
        data_id: String,
        title: String,
        original: MixedNoteOriginalUpload,
    ) -> Result<Self> {
        ensure!(
            is_hex_id(&data_id)
                && reference.kind == MixedNoteMediaKind::File
                && original.format == MixedNoteMediaFormat::Pdf
                && valid_favorite_pdf_name(&title),
            "Invalid mixed favorite note PDF reference or filename"
        );
        Ok(Self {
            reference: reference.clone(),
            data_id,
            original,
            metadata: MixedNoteAttachmentMetadata::File { title },
        })
    }

    pub(super) fn revision_identity(&self) -> (&MixedNoteMediaRef, &str, &str, Option<&str>) {
        let thumbnail = match &self.metadata {
            MixedNoteAttachmentMetadata::Visual(thumbnail) => Some(thumbnail.0.file_id.as_str()),
            MixedNoteAttachmentMetadata::File { .. } => None,
        };
        (
            &self.reference,
            &self.data_id,
            &self.original.receipt.file_id,
            thumbnail,
        )
    }

    pub(super) fn append_xml(&self, output: &mut String) -> Result<()> {
        use super::mutation::escape;
        let original = &self.original.receipt;
        let key = zeroize::Zeroizing::new(hex::encode(original.aes_key));
        let thumbnail = match &self.metadata {
            MixedNoteAttachmentMetadata::Visual(thumbnail) => &thumbnail.0,
            MixedNoteAttachmentMetadata::File { title } => {
                write!(
                    output,
                    concat!(
                        "<dataitem datatype=\"8\" dataid=\"{data_id}\" htmlid=\"{html_id}\">",
                        "<datatitle>{title}</datatitle><datafmt>pdf</datafmt>",
                        "<cdn_dataurl>{file_id}</cdn_dataurl><cdn_datakey>{key}</cdn_datakey>",
                        "<head256md5>{head256}</head256md5><fullmd5>{md5}</fullmd5>",
                        "<fullsize>{len}</fullsize></dataitem>"
                    ),
                    data_id = self.data_id,
                    html_id = escape(&self.reference.html_id),
                    title = escape(title),
                    file_id = escape(&original.file_id),
                    key = key.as_str(),
                    head256 = digest(original.head256),
                    md5 = digest(original.md5),
                    len = original.bytes,
                )?;
                return Ok(());
            }
        };
        let thumb_key = zeroize::Zeroizing::new(hex::encode(thumbnail.aes_key));
        write!(
            output,
            concat!(
                "<dataitem datatype=\"{datatype}\" dataid=\"{data_id}\" htmlid=\"{html_id}\">",
                "<datafmt>{datafmt}</datafmt><thumbfullsize>{thumb_len}</thumbfullsize>",
                "<cdn_dataurl>{file_id}</cdn_dataurl><cdn_datakey>{key}</cdn_datakey>",
                "<cdn_thumburl>{thumb_id}</cdn_thumburl><cdn_thumbkey>{thumb_key}</cdn_thumbkey>",
                "<head256md5>{head256}</head256md5><fullmd5>{md5}</fullmd5>",
                "<thumbhead256md5>{thumb_head}</thumbhead256md5><thumbfullmd5>{thumb_md5}</thumbfullmd5>",
                "<fullsize>{len}</fullsize></dataitem>"
            ),
            datatype = self.reference.kind.datatype(),
            data_id = self.data_id,
            html_id = escape(&self.reference.html_id),
            datafmt = self.original.format.datafmt(),
            thumb_len = thumbnail.bytes,
            file_id = escape(&original.file_id),
            key = key.as_str(),
            thumb_id = escape(&thumbnail.file_id),
            thumb_key = thumb_key.as_str(),
            head256 = digest(original.head256),
            md5 = digest(original.md5),
            thumb_head = digest(thumbnail.head256),
            thumb_md5 = digest(thumbnail.md5),
            len = original.bytes,
        )?;
        Ok(())
    }
}

/// A text-only note declaration, bound to the exact separately uploaded body.
/// This object contains no URL to fetch and no publicly writable raw XML.
pub struct UploadedTextNote {
    source_id: String,
    client_id: String,
    body_id: String,
    created: u32,
    document: NoteDocumentUpload,
    head256: [u8; 16],
    summary: Option<NoteSummary>,
}

struct NoteSummary {
    id: String,
    text: zeroize::Zeroizing<String>,
}

impl UploadedTextNote {
    /// Correlate the CDN receipt with the exact bytes that were approved for
    /// upload. The client ID and resource identifiers are stable for one attempt.
    pub fn bind(
        document: &TextNoteDocument,
        uploaded: NoteDocumentUpload,
        client_id: String,
        source_id: String,
        body_id: String,
        summary_id: String,
        created: u32,
    ) -> Result<Self> {
        validate_note_identity(&client_id, &source_id, &body_id, Some(&summary_id), created)?;
        ensure!(
            uploaded.bytes as usize == document.html.len()
                && uploaded.md5 == crate::crypto_helpers::md5_array(document.html()),
            "Favorite note document differs from the uploaded source"
        );
        Ok(Self {
            source_id,
            client_id,
            body_id,
            created,
            document: uploaded,
            head256: head256(document.html()),
            summary: Some(NoteSummary {
                id: summary_id,
                text: zeroize::Zeroizing::new(document.summary.clone()),
            }),
        })
    }

    pub(super) fn encode(&self, base: Vec<u8>, own: &str) -> Result<Vec<u8>> {
        self.encode_with_media(base, own, "")
    }

    fn encode_with_media(&self, base: Vec<u8>, own: &str, attachments: &str) -> Result<Vec<u8>> {
        use super::mutation::escape;
        validate_note_owner(own)?;
        let mut description = zeroize::Zeroizing::new(String::new());
        let mut summary_row = zeroize::Zeroizing::new(String::new());
        if let Some(summary) = &self.summary {
            let text = zeroize::Zeroizing::new(escape(&summary.text));
            write!(description, "<desc>{}</desc>", text.as_str())?;
            write!(summary_row, "<dataitem datatype=\"1\" dataid=\"{}\" htmlid=\"-1\"><datadesc>{}</datadesc></dataitem>", summary.id, text.as_str())?;
        }
        let xml = zeroize::Zeroizing::new(format!(
            concat!(
                "<favitem type=\"18\"><ctrlflag>127</ctrlflag><version>1</version>{description}",
                "<source sourcetype=\"6\" sourceid=\"{source}\"><fromusr>{owner}</fromusr><createtime>{created}</createtime></source>",
                "<datalist><dataitem datatype=\"8\" dataid=\"{body_id}\" htmlid=\"{role}\">",
                "<datafmt>htm</datafmt><cdn_dataurl>{file_id}</cdn_dataurl><cdn_datakey>{key}</cdn_datakey>",
                "<fullmd5>{md5}</fullmd5><head256md5>{head256}</head256md5><fullsize>{len}</fullsize></dataitem>",
                "{summary_row}{attachments}</datalist></favitem>"
            ),
            description = description.as_str(),
            source = self.source_id,
            owner = escape(own),
            created = self.created,
            body_id = self.body_id,
            role = DOCUMENT_ROLE,
            file_id = escape(&self.document.file_id),
            key = zeroize::Zeroizing::new(hex::encode(self.document.aes_key)).as_str(),
            md5 = digest(self.document.md5),
            head256 = digest(self.head256),
            len = self.document.bytes,
            summary_row = summary_row.as_str(),
            attachments = attachments,
        ));
        ensure!(
            xml.len() <= MAX_DOCUMENT,
            "Favorite note declaration exceeds limit"
        );
        super::mutation::add_note_request(base, &self.client_id, &self.source_id, xml.as_bytes())
    }

    /// Correlate a fresh account-scoped detail with this specific note after a
    /// server acknowledgement. This checks metadata, not rendition or playback.
    pub fn matches_readback(&self, detail: &Detail, expected_id: u32, own: &str) -> bool {
        if detail.deleted
            || expected_id == 0
            || detail.id != expected_id
            || detail.content.len() > MAX_DOCUMENT
        {
            return false;
        }
        self.valid_readback(&detail.content, own).is_some()
    }

    fn valid_readback(&self, raw: &[u8], own: &str) -> Option<()> {
        let doc = parse_readback(raw, 256)?;
        self.valid_readback_root(doc.root_element(), own)
    }

    fn valid_readback_root(&self, root: roxmltree::Node<'_, '_>, own: &str) -> Option<()> {
        let source = unique_child(root, "source")?;
        if !root.has_tag_name("favitem")
            || root.attribute("type") != Some("18")
            || source.attribute("sourcetype") != Some("6")
            || source.attribute("sourceid") != Some(self.source_id.as_str())
            || unique_child(source, "fromusr")?.text()? != own
        {
            return None;
        }
        let mut resources = unique_child(root, "datalist")?
            .children()
            .filter(|n| n.has_tag_name("dataitem") && n.attribute("htmlid") == Some(DOCUMENT_ROLE));
        let body = resources.next()?;
        if resources.next().is_some()
            || body.attribute("datatype") != Some("8")
            || body.attribute("dataid") != Some(self.body_id.as_str())
        {
            return None;
        }
        match unique_child(body, "datafmt")?.text()? {
            "htm" | ".htm" => {}
            _ => return None,
        }
        let md5 = unique_child(body, "fullmd5")?.text()?;
        let bytes = unique_child(body, "fullsize")?
            .text()?
            .parse::<u32>()
            .ok()?;
        let locator = unique_child(body, "cdn_dataurl")?.text()?;
        let mut key = zeroize::Zeroizing::new([0u8; 16]);
        hex::decode_to_slice(
            unique_child(body, "cdn_datakey")?.text()?,
            key.as_mut_slice(),
        )
        .ok()?;
        (md5.eq_ignore_ascii_case(&digest(self.document.md5))
            && bytes == self.document.bytes
            && locator == self.document.file_id
            && crate::crypto_helpers::constant_time_eq(key.as_slice(), &self.document.aes_key))
        .then_some(())
    }
}

/// An offline mixed-note declaration. Every resource is bound to a completed
/// receipt, but constructing this model never prepares or sends a transfer
/// or favorite write.
pub struct UploadedMixedNote {
    note: UploadedTextNote,
    objects: Vec<BoundMixedNoteObject>,
}

enum BoundMixedNoteObject {
    Transfer(UploadedMixedNoteAttachment),
    Location {
        html_id: String,
        data_id: String,
        location: FavoriteNoteLocation,
    },
}

fn note_location_data_id(source_id: &str, html_id: &str) -> String {
    let scope = format!("wechat-favorite-note-location-v1\0{source_id}\0{html_id}");
    hex::encode(&crate::crypto_helpers::sha256_array(scope.as_bytes())[..16])
}

/// Identifiers and creation time for one mixed-note registration. Binding the
/// completed uploads validates these together against the note's content.
pub struct MixedNoteIdentity {
    /// Decimal id of the add-item request.
    pub client_id: String,
    /// Identity of the favorite source.
    pub source_id: String,
    /// Identity of the uploaded HTML body.
    pub body_id: String,
    /// Identity of the summary, or empty when the document has none.
    pub summary_id: String,
    /// Creation timestamp for the source.
    pub created: u32,
}

impl UploadedMixedNote {
    /// Validate the uploaded body and the complete, ordered reference list.
    /// Only a typed structured note can omit attachment receipts entirely.
    /// With no authored text both summary fields are omitted. The caller may
    /// pass an empty summary ID in that case; no placeholder is synthesized.
    pub fn bind(
        document: &MixedNoteDocument,
        uploaded: NoteDocumentUpload,
        attachments: Vec<UploadedMixedNoteAttachment>,
        identity: MixedNoteIdentity,
    ) -> Result<Self> {
        let MixedNoteIdentity {
            client_id,
            source_id,
            body_id,
            summary_id,
            created,
        } = identity;
        let reserved_summary_id =
            (document.summary.is_some() || !summary_id.is_empty()).then_some(summary_id.as_str());
        validate_note_identity(
            &client_id,
            &source_id,
            &body_id,
            reserved_summary_id,
            created,
        )?;
        ensure!(
            uploaded.bytes as usize == document.html.len()
                && uploaded.md5 == crate::crypto_helpers::md5_array(document.html())
                && !uploaded.file_id.starts_with('/')
                && uploaded.aes_key != [0; 16],
            "Mixed favorite note body differs from the uploaded source"
        );
        ensure!(
            attachments.len() == document.media.len()
                && (!attachments.is_empty() || document.has_structured_blocks()),
            "Incomplete mixed favorite note media"
        );
        let mut data_ids = BTreeSet::from([source_id.clone(), body_id.clone()]);
        data_ids.extend(reserved_summary_id.map(str::to_owned));
        let mut locators = BTreeSet::from([uploaded.file_id.as_str()]);
        for (reference, attachment) in document.media.iter().zip(&attachments) {
            ensure!(
                reference == &attachment.reference
                    && data_ids.insert(attachment.data_id.clone())
                    && locators.insert(&attachment.original.receipt.file_id),
                "Mismatched or repeated mixed favorite note attachment"
            );
            if let MixedNoteAttachmentMetadata::Visual(thumbnail) = &attachment.metadata {
                ensure!(
                    locators.insert(&thumbnail.0.file_id),
                    "Repeated mixed favorite note thumbnail"
                );
            }
        }
        let mut objects = Vec::with_capacity(document.objects.len());
        let mut attachments = attachments.into_iter();
        for object in &document.objects {
            let bound = match object {
                MixedNoteObject::Transfer => BoundMixedNoteObject::Transfer(
                    attachments
                        .next()
                        .ok_or_else(|| anyhow::anyhow!("Missing matched favorite attachment"))?,
                ),
                MixedNoteObject::Location { html_id, location } => {
                    let data_id = note_location_data_id(&source_id, html_id);
                    ensure!(
                        data_ids.insert(data_id.clone()),
                        "Repeated favorite location datum identity"
                    );
                    BoundMixedNoteObject::Location {
                        html_id: html_id.clone(),
                        data_id,
                        location: location.clone(),
                    }
                }
            };
            objects.push(bound);
        }
        ensure!(
            attachments.next().is_none(),
            "Unmatched favorite attachment"
        );
        Ok(Self {
            note: UploadedTextNote {
                source_id,
                client_id,
                body_id,
                created,
                document: uploaded,
                head256: head256(document.html()),
                summary: document.summary.as_ref().map(|text| NoteSummary {
                    id: summary_id,
                    text: text.clone(),
                }),
            },
            objects,
        })
    }

    // Only the guarded registration path can encode an already-reconciled
    // mixed declaration; generic favorite changes do not accept raw notes.
    pub(crate) fn encode_registration(&self, base: Vec<u8>, own: &str) -> Result<Vec<u8>> {
        let mut attachments = zeroize::Zeroizing::new(String::new());
        for object in &self.objects {
            match object {
                BoundMixedNoteObject::Transfer(attachment) => {
                    attachment.append_xml(&mut attachments)?
                }
                BoundMixedNoteObject::Location {
                    html_id,
                    data_id,
                    location,
                } => {
                    location.append_xml(&mut attachments, html_id, data_id)?;
                }
            }
        }
        self.note.encode_with_media(base, own, &attachments)
    }

    /// Compare an authorized readback with the exact body, summary and
    /// ordered receipts. A metadata match does not confirm rendition.
    pub fn matches_readback(&self, detail: &Detail, expected_id: u32, own: &str) -> bool {
        if detail.deleted
            || expected_id == 0
            || detail.id != expected_id
            || detail.content.len() > MAX_DOCUMENT
        {
            return false;
        }
        self.valid_readback(&detail.content, own).is_some()
    }

    fn valid_readback(&self, raw: &[u8], own: &str) -> Option<()> {
        let doc = parse_readback(raw, 1024)?;
        let root = doc.root_element();
        self.note.valid_readback_root(root, own)?;
        if xml_value(unique_child(root, "source")?, "createtime")?
            .parse::<u32>()
            .ok()?
            != self.note.created
        {
            return None;
        }
        let datalist = unique_child(root, "datalist")?;
        let locations = self
            .objects
            .iter()
            .filter(|object| matches!(object, BoundMixedNoteObject::Location { .. }))
            .count();
        if locations != 0
            && (!note_location_scope(root, datalist, locations)
                || datalist.attribute("count").is_some_and(|count| {
                    count
                        != (1 + usize::from(self.note.summary.is_some()) + self.objects.len())
                            .to_string()
                }))
        {
            return None;
        }
        let mut rows = datalist.children().filter(roxmltree::Node::is_element);
        let body = rows.next()?;
        if !body.has_tag_name("dataitem")
            || body.attribute("htmlid") != Some(DOCUMENT_ROLE)
            || !xml_value(body, "head256md5")?.eq_ignore_ascii_case(&digest(self.note.head256))
        {
            return None;
        }
        if let Some(expected) = &self.note.summary {
            let summary = rows.next()?;
            if !summary.has_tag_name("dataitem")
                || summary.attribute("htmlid") != Some("-1")
                || summary.attribute("datatype") != Some("1")
                || summary.attribute("dataid") != Some(expected.id.as_str())
                || xml_value(summary, "datadesc")? != expected.text.as_str()
                || xml_value(root, "desc")? != expected.text.as_str()
            {
                return None;
            }
        } else if root.children().any(|node| node.has_tag_name("desc")) {
            return None;
        }
        for object in &self.objects {
            let row = rows.next()?;
            let attachment = match object {
                BoundMixedNoteObject::Transfer(attachment) => attachment,
                BoundMixedNoteObject::Location {
                    html_id,
                    data_id,
                    location,
                } => {
                    location.matches_row(row, html_id, data_id)?;
                    continue;
                }
            };
            let fmt = xml_value(row, "datafmt")?;
            if !row.has_tag_name("dataitem")
                || row.attribute("htmlid") != Some(attachment.reference.html_id.as_str())
                || row.attribute("datatype") != Some(attachment.reference.kind.datatype())
                || row.attribute("dataid") != Some(attachment.data_id.as_str())
                || fmt.strip_prefix('.').unwrap_or(fmt) != attachment.original.format.datafmt()
            {
                return None;
            }
            check_resource(
                row,
                &attachment.original.receipt,
                [
                    "cdn_dataurl",
                    "cdn_datakey",
                    "fullsize",
                    "fullmd5",
                    "head256md5",
                ],
            )?;
            match &attachment.metadata {
                MixedNoteAttachmentMetadata::Visual(thumbnail) => check_resource(
                    row,
                    &thumbnail.0,
                    [
                        "cdn_thumburl",
                        "cdn_thumbkey",
                        "thumbfullsize",
                        "thumbfullmd5",
                        "thumbhead256md5",
                    ],
                )?,
                MixedNoteAttachmentMetadata::File { title } => {
                    let name = unique_child(row, "datatitle")?;
                    let mut name_text = name.children();
                    if !name_text
                        .next()
                        .is_some_and(|node| node.is_text() && node.text() == Some(title.as_str()))
                        || name_text.next().is_some()
                        || name.attributes().len() != 0
                        || name.tag_name().namespace().is_some()
                        || row
                            .children()
                            .filter(roxmltree::Node::is_element)
                            .any(|node| {
                                let tag = node.tag_name().name();
                                tag.starts_with("thumb") || tag.starts_with("cdn_thumb")
                            })
                    {
                        return None;
                    }
                }
            }
        }
        rows.next().is_none().then_some(())
    }
}

fn check_resource(
    row: roxmltree::Node<'_, '_>,
    receipt: &MixedNoteFileReceipt,
    [locator, key, size, full_hash, head_hash]: [&str; 5],
) -> Option<()> {
    let mut decoded = zeroize::Zeroizing::new([0u8; 16]);
    hex::decode_to_slice(xml_value(row, key)?, decoded.as_mut_slice()).ok()?;
    (xml_value(row, locator)? == receipt.file_id
        && crate::crypto_helpers::constant_time_eq(decoded.as_slice(), &receipt.aes_key)
        && xml_value(row, size)?.parse::<u32>().ok()? == receipt.bytes
        && xml_value(row, full_hash)?.eq_ignore_ascii_case(&digest(receipt.md5))
        && xml_value(row, head_hash)?.eq_ignore_ascii_case(&digest(receipt.head256)))
    .then_some(())
}

fn parse_readback(raw: &[u8], nodes_limit: u32) -> Option<roxmltree::Document<'_>> {
    roxmltree::Document::parse_with_options(
        std::str::from_utf8(raw).ok()?,
        roxmltree::ParsingOptions {
            allow_dtd: false,
            nodes_limit,
            ..Default::default()
        },
    )
    .ok()
}

fn xml_value<'a, 'input: 'a>(parent: roxmltree::Node<'a, 'input>, name: &str) -> Option<&'a str> {
    let child = unique_child(parent, name)?;
    if child.children().any(|node| node.is_element()) {
        return None;
    }
    child.text()
}

/// The outcome after the service has acknowledged a favorite save or replacement.
/// Errors during the write, including an unknown outcome, are returned
/// separately and must be handled by the caller's persistent write fence.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum NoteRegistration {
    /// The same signed-in account returned the expected favorite declaration.
    Confirmed { id: u32 },
    /// The server acknowledged the write, but readback did not corroborate it.
    /// Do not repeat the write; read only this ID on the same account.
    AwaitingReadback { id: u32 },
}

fn unique_child<'a, 'input: 'a>(
    parent: roxmltree::Node<'a, 'input>,
    name: &str,
) -> Option<roxmltree::Node<'a, 'input>> {
    let mut rows = parent.children().filter(|node| node.has_tag_name(name));
    let node = rows.next()?;
    rows.next().is_none().then_some(node)
}

#[cfg(test)]
mod tests {
    use super::*;

    const SOURCE: &str = "1aaaaaaa1aaaaaaa1aaaaaaa1aaaaaaa";
    const BODY: &str = "2bbbbbbb2bbbbbbb2bbbbbbb2bbbbbbb";
    const SUMMARY: &str = "3ccccccc3ccccccc3ccccccc3ccccccc";

    fn note() -> UploadedTextNote {
        let document =
            TextNoteDocument::new("第一段", &["<img src=bad> & 🪁\nnext".into()]).unwrap();
        assert!(std::str::from_utf8(document.html())
            .unwrap()
            .contains("&lt;img src=bad&gt; &amp; 🪁<br/>next"));
        let transfer = |hash| {
            NoteDocumentUpload::from_completed_transfer(
                "02.fixture".into(),
                [4; 16],
                hash,
                document.html().len() as u32,
            )
            .unwrap()
        };
        let bind = |data| {
            UploadedTextNote::bind(
                &document,
                data,
                "41700000000".into(),
                SOURCE.into(),
                BODY.into(),
                SUMMARY.into(),
                1_700_000_000,
            )
        };
        assert!(bind(transfer([0; 16])).is_err());
        bind(transfer(
            crate::crypto_helpers::md5(document.html())
                .try_into()
                .unwrap(),
        ))
        .unwrap()
    }

    #[test]
    fn favorites_note_registers_the_uploaded_body_and_independent_summary() {
        let note = note();
        let wire = p::decode(&note.encode(p::bytes(1, b"BASE"), "owner").unwrap()).unwrap();
        assert_eq!(p::data(&wire, 1).unwrap(), b"BASE");
        assert_eq!(p::data(&wire, 2).unwrap(), b"41700000000");
        assert_eq!(p::scalar(&wire, 3).unwrap(), 18);
        assert_eq!(p::scalar(&wire, 4).unwrap(), 6);
        assert_eq!(p::data(&wire, 5).unwrap(), SOURCE.as_bytes());
        let content = p::data(&wire, 6).unwrap().to_vec();
        let xml = roxmltree::Document::parse(std::str::from_utf8(&content).unwrap()).unwrap();
        let root = xml.root_element();
        assert_eq!(
            unique_child(root, "source").unwrap().attribute("sourceid"),
            Some(SOURCE)
        );
        assert_eq!(unique_child(root, "ctrlflag").unwrap().text(), Some("127"));
        let parts: Vec<_> = unique_child(root, "datalist")
            .unwrap()
            .children()
            .filter(|n| n.is_element())
            .collect();
        assert_eq!(parts.len(), 2);
        assert_eq!(parts[0].attribute("htmlid"), Some(DOCUMENT_ROLE));
        assert_eq!(
            unique_child(parts[0], "cdn_dataurl").unwrap().text(),
            Some("02.fixture")
        );
        assert_eq!(parts[1].attribute("htmlid"), Some("-1"));
        assert!(unique_child(parts[1], "datadesc")
            .unwrap()
            .text()
            .unwrap()
            .contains("<img src=bad>"));
        assert!(!std::str::from_utf8(&content).unwrap().contains("<html>"));
        let mut detail = Detail {
            id: 61,
            sequence: 1,
            updated: 1,
            deleted: false,
            content,
        };
        assert!(note.matches_readback(&detail, 61, "owner"));
        assert!(!note.matches_readback(&detail, 60, "owner"));
        assert!(!note.matches_readback(&detail, 61, "other"));
        let original = detail.content.clone();
        detail.content = String::from_utf8(original.clone())
            .unwrap()
            .replace("WeNoteHtmlFile", "wrong-role")
            .into_bytes();
        assert!(!note.matches_readback(&detail, 61, "owner"));
        detail.content = original;
        detail.deleted = true;
        assert!(!note.matches_readback(&detail, 61, "owner"));
    }

    #[test]
    fn favorites_mixed_document_preserves_native_objects_and_order() {
        let doc = MixedNoteDocument::new(
            "Title",
            &[
                MixedNoteBlock::Text("first".into()),
                MixedNoteBlock::Image,
                MixedNoteBlock::Text("<script>fail</script>".into()),
                MixedNoteBlock::Video,
            ],
        )
        .unwrap();
        let markup = std::str::from_utf8(doc.html()).unwrap();
        assert!(markup.contains(concat!(
            "<p>first</p><object data-type=\"2\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object>",
            "<p>&lt;script&gt;fail&lt;/script&gt;</p>",
            "<object data-type=\"4\" id=\"WeNote_2\" name=\"WeNote_2\" class=\"item item-\"></object>"
        )));
        assert_eq!(doc.media()[0].block_index, 1);
        assert_eq!(doc.media()[0].kind, MixedNoteMediaKind::Image);
        assert_eq!(doc.media()[1].block_index, 3);
        assert_eq!(doc.media()[1].html_id, "WeNote_2");
        assert_eq!(doc.media()[1].kind, MixedNoteMediaKind::Video);
        assert!(MixedNoteDocument::new("", &[]).is_err());
        assert!(MixedNoteDocument::new(
            "",
            &(0..17).map(|_| MixedNoteBlock::Image).collect::<Vec<_>>()
        )
        .is_err());
    }

    const PNG: &[u8] = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDRfixture";
    const MP4: &[u8] = b"\0\0\0\x10ftypisom\0\0\0\0";
    const JPG: &[u8] = b"\xff\xd8\xff\xe0fixture\xff\xd9";
    const IMAGE_ID: &str = "4ddddddd4ddddddd4ddddddd4ddddddd";
    const VIDEO_ID: &str = "5eeeeeee5eeeeeee5eeeeeee5eeeeeee";

    fn mixed_document() -> MixedNoteDocument {
        MixedNoteDocument::new(
            "Title <&>",
            &[
                MixedNoteBlock::Image,
                MixedNoteBlock::Text("first\r\nsecond".into()),
                MixedNoteBlock::Video,
            ],
        )
        .unwrap()
    }

    fn body_upload(doc: &MixedNoteDocument) -> NoteDocumentUpload {
        NoteDocumentUpload::from_completed_transfer(
            "body.fixture".into(),
            [1; 16],
            crate::crypto_helpers::md5_array(doc.html()),
            doc.html().len() as u32,
        )
        .unwrap()
    }

    fn original_upload(
        format: MixedNoteMediaFormat,
        id: &str,
        bytes: &[u8],
    ) -> MixedNoteOriginalUpload {
        MixedNoteOriginalUpload::from_completed_transfer(
            format,
            id.into(),
            [3; 16],
            crate::crypto_helpers::md5_array(bytes),
            bytes.len() as u32,
            bytes,
        )
        .unwrap()
    }

    fn thumbnail_upload(id: &str) -> MixedNoteThumbnailUpload {
        MixedNoteThumbnailUpload::from_completed_transfer(
            id.into(),
            [4; 16],
            crate::crypto_helpers::md5_array(JPG),
            JPG.len() as u32,
            JPG,
        )
        .unwrap()
    }

    fn mixed_attachments(doc: &MixedNoteDocument) -> Vec<UploadedMixedNoteAttachment> {
        vec![
            UploadedMixedNoteAttachment::bind(
                &doc.media()[0],
                IMAGE_ID.into(),
                original_upload(MixedNoteMediaFormat::Png, "image.fixture", PNG),
                thumbnail_upload("image-thumb.fixture"),
            )
            .unwrap(),
            UploadedMixedNoteAttachment::bind(
                &doc.media()[1],
                VIDEO_ID.into(),
                original_upload(MixedNoteMediaFormat::Mp4, "video.fixture", MP4),
                thumbnail_upload("video-thumb.fixture"),
            )
            .unwrap(),
        ]
    }

    fn bind_mixed(
        doc: &MixedNoteDocument,
        attachments: Vec<UploadedMixedNoteAttachment>,
    ) -> Result<UploadedMixedNote> {
        UploadedMixedNote::bind(
            doc,
            body_upload(doc),
            attachments,
            MixedNoteIdentity {
                client_id: "41700000000".into(),
                source_id: SOURCE.into(),
                body_id: BODY.into(),
                summary_id: SUMMARY.into(),
                created: 1_700_000_000,
            },
        )
    }

    #[test]
    fn favorites_inline_link_only_uploads_body_and_uses_plain_label_summary() {
        let label = "查看 <示例> & 说明";
        let address = r#"https://example.invalid/?q="literal"&tag='a'"#;
        let link = |address: &str| MixedNoteBlock::Link {
            text: label.into(),
            address: address.into(),
        };
        let document = MixedNoteDocument::new("", &[link(address)]).unwrap();
        assert!(document.has_structured_blocks());
        assert!(document.media().is_empty());
        assert_eq!(document.summary.as_deref().map(String::as_str), Some(label));
        let html = std::str::from_utf8(document.html()).unwrap();
        assert!(html.contains(concat!(
            r#"<p><a href="https://example.invalid/?q=&quot;literal&quot;&amp;tag=&#39;a&#39;">"#,
            "查看 &lt;示例&gt; &amp; 说明</a></p>"
        )));
        assert!(!html.contains("<object"));
        let different =
            MixedNoteDocument::new("", &[link("https://example.invalid/actually-other")]).unwrap();
        assert!(UploadedMixedNote::bind(
            &document,
            body_upload(&different),
            Vec::new(),
            MixedNoteIdentity {
                client_id: "41700000000".into(),
                source_id: SOURCE.into(),
                body_id: BODY.into(),
                summary_id: SUMMARY.into(),
                created: 1_700_000_000,
            },
        )
        .is_err());
        let note = bind_mixed(&document, Vec::new()).unwrap();
        let wire = p::decode(
            &note
                .encode_registration(p::bytes(1, b"BASE"), "owner")
                .unwrap(),
        )
        .unwrap();
        let xml = std::str::from_utf8(p::data(&wire, 6).unwrap()).unwrap();
        assert_eq!(p::scalar(&wire, 3).unwrap(), 18);
        assert_eq!(xml.matches("<dataitem ").count(), 2);
        assert_eq!(xml.matches("<cdn_dataurl>").count(), 1);
        assert!(xml.contains("<desc>查看 &lt;示例&gt; &amp; 说明</desc>"));
        assert!(xml.contains("<datadesc>查看 &lt;示例&gt; &amp; 说明</datadesc>"));
        assert!(!xml.contains("example.invalid"));
        assert!(!xml.contains("weburlitem"));
        let mut detail = Detail {
            id: 61,
            sequence: 1,
            updated: 1,
            deleted: false,
            content: xml.as_bytes().to_vec(),
        };
        assert!(note.matches_readback(&detail, 61, "owner"));
        detail.content = xml
            .replace(
                "</datalist>",
                r#"<dataitem datatype="5" htmlid="WeNote_1"/></datalist>"#,
            )
            .into_bytes();
        assert!(!note.matches_readback(&detail, 61, "owner"));
    }

    #[test]
    fn favorites_inline_link_does_not_occupy_mixed_media_reference_order() {
        let document = MixedNoteDocument::new(
            "",
            &[
                MixedNoteBlock::Image,
                MixedNoteBlock::Link {
                    text: " Link label ".into(),
                    address: "https://example.invalid/path?a=1&b=2".into(),
                },
                MixedNoteBlock::Text("after".into()),
                MixedNoteBlock::Video,
            ],
        )
        .unwrap();
        assert_eq!(document.media()[0].block_index, 0);
        assert_eq!(document.media()[0].html_id, "WeNote_1");
        assert_eq!(document.media()[1].block_index, 3);
        assert_eq!(document.media()[1].html_id, "WeNote_2");
        assert_eq!(
            document.summary.as_deref().map(String::as_str),
            Some(" Link label \nafter"),
        );
        let html = std::str::from_utf8(document.html()).unwrap();
        let at = [
            "id=\"WeNote_1\"",
            r#"<p><a href="https://example.invalid/path?a=1&amp;b=2"> Link label </a></p>"#,
            "<p>after</p>",
            "id=\"WeNote_2\"",
        ]
        .map(|needle| html.find(needle).unwrap());
        assert!(at.windows(2).all(|pair| pair[0] < pair[1]));
        assert!(bind_mixed(&document, mixed_attachments(&document)).is_ok());
        assert!(bind_mixed(&document, Vec::new()).is_err());
    }

    #[test]
    fn favorites_inline_link_rejects_unsafe_inputs_and_accounts_for_full_address() {
        let build = |label: &str, address: &str| {
            MixedNoteDocument::new(
                "",
                &[MixedNoteBlock::Link {
                    text: label.into(),
                    address: address.into(),
                }],
            )
        };
        for address in [
            "javascript:alert(1)",
            "file:///tmp/doc",
            "http:///missing-host",
            "https://guest:pass@example.invalid",
            "https://guest@example.invalid/",
            "https://example.invalid/bad\\path",
            "https://example.invalid/a b",
        ] {
            assert!(build("safe label", address).is_err(), "{address}");
        }
        let base = "https://example.invalid/";
        for label in [
            "",
            " \u{3000}",
            "two\nlines",
            "two\rlines",
            "a\u{2028}b",
            "a\u{202e}b",
            "a\u{200b}b",
            "a\u{206e}b",
            "a\0b",
        ] {
            assert!(build(label, base).is_err(), "{label:?}");
        }
        let address = format!("{base}{}", "a".repeat(2048 - base.len()));
        let label = "b".repeat(256);
        assert!(build(&label, &address).is_ok());
        assert!(build(&format!("{label}a"), &address).is_err());
        assert!(build(&label, &format!("{address}a")).is_err());
        let remaining = MAX_STRUCTURED_NOTE_TEXT - label.len() - address.len();
        let link = || MixedNoteBlock::Link {
            text: label.clone(),
            address: address.clone(),
        };
        assert!(
            MixedNoteDocument::new("", &[link(), MixedNoteBlock::Text("a".repeat(remaining))])
                .is_ok()
        );
        assert!(MixedNoteDocument::new(
            "",
            &[link(), MixedNoteBlock::Text("a".repeat(remaining + 1))]
        )
        .is_err());
    }

    const SELECTED_LOCATION: &str = concat!(
        "<favitem type='6'><title>Uncopied source title</title><datatitle>目的地 &amp; &lt;站&gt;</datatitle>",
        "<locitem><lng>+103.8200</lng><lat>-0.0000</lat><scale>1.50e1</scale>",
        "<label>门口&#13;北</label><poiname>公园</poiname><poiid>native-fixture-id</poiid></locitem></favitem>"
    );
    const FIRST_LOCATION_ID: &str = "cbc4eeac2f1f97cf828cb801be7f9308";
    const THIRD_LOCATION_ID: &str = "695036a3cd503e169951e542b33c985b";

    fn location_fixture(xml: &str) -> Detail {
        Detail {
            id: 7,
            sequence: 9,
            updated: 100,
            deleted: false,
            content: xml.as_bytes().to_vec(),
        }
    }

    #[test]
    fn favorites_location_descriptor_admits_only_a_bounded_standalone_native_record() {
        assert!(
            FavoriteNoteLocation::from_favorite_detail(&location_fixture(SELECTED_LOCATION))
                .is_ok()
        );
        for (old, new) in [
            ("type='6'", "type='18'"),
            ("<favitem ", "<favitem xmlns='urn:other' "),
            ("<locitem>", "<locitem coordtype='WGS84'>"),
            ("<locitem>", "<locitem xmlns='urn:foreign'>"),
            ("<lng>", "<lng><x/>"),
            ("<label>", "<label source='map'>"),
            ("+103.8200", "180.00001"),
            ("-0.0000", "-90.0001"),
            ("1.50e1", "NaN"),
            ("1.50e1", "1e400"),
            ("<scale>1.50e1</scale>", ""),
            ("<scale>", "<scale>0</scale><scale>"),
            (
                "<scale>1.50e1</scale>",
                "<locitiem_scale>15</locitiem_scale>",
            ),
            ("<label>", "<cdndataurl>private.locator</cdndataurl><label>"),
            ("</locitem>", "</locitem><ignored><locitem/></ignored>"),
            ("</locitem>", "</locitem><datalist><dataitem/></datalist>"),
            (
                "<datatitle>",
                "<datatitle>copy twice</datatitle><datatitle>",
            ),
            ("native-fixture-id", ""),
        ] {
            assert!(
                FavoriteNoteLocation::from_favorite_detail(&location_fixture(
                    &SELECTED_LOCATION.replace(old, new)
                ))
                .is_err(),
                "{new}"
            );
        }
        let missing = SELECTED_LOCATION.replace("native-fixture-id", &"x".repeat(1025));
        assert!(FavoriteNoteLocation::from_favorite_detail(&location_fixture(&missing)).is_err());
        assert!(FavoriteNoteLocation::from_favorite_detail(&Detail {
            deleted: true,
            ..location_fixture(SELECTED_LOCATION)
        })
        .is_err());
        assert!(FavoriteNoteLocation::from_favorite_detail(&Detail {
            id: 0,
            ..location_fixture(SELECTED_LOCATION)
        })
        .is_err());
    }

    #[test]
    fn favorites_location_only_uses_body_and_exact_descriptor_without_summary_or_media() {
        let location =
            FavoriteNoteLocation::from_favorite_detail(&location_fixture(SELECTED_LOCATION))
                .unwrap();
        let doc = MixedNoteDocument::new("", &[MixedNoteBlock::Location(location)]).unwrap();
        assert!(doc.has_structured_blocks());
        assert!(doc.media().is_empty());
        assert!(doc.summary.is_none());
        let html = std::str::from_utf8(doc.html()).unwrap();
        assert!(html.contains(
            r#"<object data-type="6" id="WeNote_1" name="WeNote_1" class="item item-"></object>"#
        ));
        assert!(!html.contains("+103.8200"));
        let note = UploadedMixedNote::bind(
            &doc,
            body_upload(&doc),
            Vec::new(),
            MixedNoteIdentity {
                client_id: "41700000000".into(),
                source_id: SOURCE.into(),
                body_id: BODY.into(),
                summary_id: String::new(),
                created: 1_700_000_000,
            },
        )
        .unwrap();
        let wire = p::decode(
            &note
                .encode_registration(p::bytes(1, b"BASE"), "owner")
                .unwrap(),
        )
        .unwrap();
        let xml = std::str::from_utf8(p::data(&wire, 6).unwrap()).unwrap();
        let expected = format!(
            concat!(
                "<dataitem datatype=\"6\" dataid=\"{}\" htmlid=\"WeNote_1\">",
                "<datatitle>目的地 &amp; &lt;站&gt;</datatitle><locitem>",
                "<lng>+103.8200</lng><lat>-0.0000</lat><scale>1.50e1</scale>",
                "<label>门口&#13;北</label><poiname>公园</poiname>",
                "<poiid>native-fixture-id</poiid></locitem></dataitem>"
            ),
            FIRST_LOCATION_ID
        );
        assert!(xml.contains(&expected));
        assert_eq!(xml.matches("<dataitem ").count(), 2);
        assert_eq!(xml.matches("<cdn_dataurl>").count(), 1);
        assert!(!xml.contains("<desc>"));
        assert!(!xml.contains("Uncopied source title"));
        let detail = |content: String| Detail {
            id: 61,
            sequence: 1,
            updated: 1,
            deleted: false,
            content: content.into_bytes(),
        };
        assert!(note.matches_readback(&detail(xml.to_owned()), 61, "owner"));
        assert!(note.matches_readback(
            &detail(xml.replace("目的地 &amp;", "目的地 &#38;")),
            61,
            "owner"
        ));
        assert!(!note.matches_readback(&detail(xml.to_owned()), 61, "other"));
        assert!(!note.matches_readback(&detail(xml.to_owned()), 62, "owner"));
        for (old, new) in [
            ("1.50e1", "15"),
            ("+103.8200", "103.8200"),
            ("-0.0000", "0"),
            ("native-fixture-id", "substituted"),
            ("目的地", "其他地点"),
            (FIRST_LOCATION_ID, BODY),
            ("htmlid=\"WeNote_1\"", "htmlid=\"WeNote_2\""),
            (
                "<locitem>",
                "<cdn_dataurl>unreviewed.locator</cdn_dataurl><locitem>",
            ),
            ("<locitem>", "<fullsize>0</fullsize><locitem>"),
            ("</favitem>", "<locitem/></favitem>"),
            ("<datalist>", "<datalist count='1'>"),
            ("</version>", "</version><desc/>"),
        ] {
            assert!(
                !note.matches_readback(&detail(xml.replace(old, new)), 61, "owner"),
                "{new}"
            );
        }
    }

    #[test]
    fn favorites_location_shares_order_and_limits_without_reusing_any_role_identity() {
        let derived =
            FavoriteNoteLocation::from_favorite_detail(&location_fixture(SELECTED_LOCATION))
                .unwrap();
        let second = FavoriteNoteLocation::from_favorite_detail(&location_fixture(
            "<favitem type='6'><locitem><lng>180</lng><lat>-90</lat><scale>0</scale></locitem></favitem>",
        )).unwrap();
        let doc = MixedNoteDocument::new(
            "",
            &[
                MixedNoteBlock::Location(derived.clone()),
                MixedNoteBlock::Image,
                MixedNoteBlock::Location(second),
                MixedNoteBlock::Video,
            ],
        )
        .unwrap();
        assert_eq!(doc.media().len(), 2);
        assert_eq!(doc.media()[0].html_id, "WeNote_2");
        assert_eq!(doc.media()[1].html_id, "WeNote_4");
        let note = bind_mixed(&doc, mixed_attachments(&doc)).unwrap();
        let wire = p::decode(
            &note
                .encode_registration(p::bytes(1, b"BASE"), "owner")
                .unwrap(),
        )
        .unwrap();
        let xml = std::str::from_utf8(p::data(&wire, 6).unwrap()).unwrap();
        let positions = [FIRST_LOCATION_ID, IMAGE_ID, THIRD_LOCATION_ID, VIDEO_ID]
            .map(|id| xml.find(id).unwrap());
        assert!(positions.windows(2).all(|pos| pos[0] < pos[1]));
        assert!(xml.contains(&format!(
            "dataid=\"{THIRD_LOCATION_ID}\" htmlid=\"WeNote_3\"><locitem>"
        )));
        let mut conflicting = mixed_attachments(&doc);
        conflicting[0].data_id = FIRST_LOCATION_ID.into();
        assert!(bind_mixed(&doc, conflicting).is_err());
        assert!(UploadedMixedNote::bind(
            &doc,
            body_upload(&doc),
            mixed_attachments(&doc),
            MixedNoteIdentity {
                client_id: "41700000000".into(),
                source_id: SOURCE.into(),
                body_id: FIRST_LOCATION_ID.into(),
                summary_id: SUMMARY.into(),
                created: 1_700_000_000,
            },
        )
        .is_err());
        let mut blocks = (0..15)
            .map(|_| MixedNoteBlock::Location(derived.clone()))
            .collect::<Vec<_>>();
        blocks.push(MixedNoteBlock::Image);
        assert!(MixedNoteDocument::new("", &blocks).is_ok());
        blocks.push(MixedNoteBlock::Location(derived));
        assert!(MixedNoteDocument::new("", &blocks).is_err());
    }

    #[test]
    fn favorites_structured_divider_only_has_body_and_no_summary_or_attachment_rows() {
        let doc = MixedNoteDocument::new("", &[MixedNoteBlock::Divider]).unwrap();
        assert!(doc.has_structured_blocks());
        assert!(doc.media().is_empty());
        assert!(doc.summary.is_none());
        assert_eq!(
            doc.html(),
            b"<html><head><meta charset=\"utf-8\"></head><body><hr/></body></html>"
        );
        let note = UploadedMixedNote::bind(
            &doc,
            body_upload(&doc),
            Vec::new(),
            MixedNoteIdentity {
                client_id: "41700000000".into(),
                source_id: SOURCE.into(),
                body_id: BODY.into(),
                summary_id: String::new(),
                created: 1_700_000_000,
            },
        )
        .unwrap();
        let wire = p::decode(
            &note
                .encode_registration(p::bytes(1, b"BASE"), "owner")
                .unwrap(),
        )
        .unwrap();
        let xml = std::str::from_utf8(p::data(&wire, 6).unwrap()).unwrap();
        assert_eq!(xml.matches("<dataitem ").count(), 1);
        assert!(!xml.contains("<desc>"));
        assert!(!xml.contains("htmlid=\"-1\""));
        assert!(!xml.contains("<hr"));
        let detail = |content: Vec<u8>| Detail {
            id: 61,
            sequence: 1,
            updated: 1,
            deleted: false,
            content,
        };
        assert!(note.matches_readback(&detail(xml.as_bytes().to_vec()), 61, "owner"));
        assert!(!note.matches_readback(&detail(xml.as_bytes().to_vec()), 61, "other"));
        assert!(!note.matches_readback(&detail(xml.as_bytes().to_vec()), 62, "owner"));
        for (old, new) in [
            ("</datalist>", "<unsupported/></datalist>"),
            (
                "</datalist>",
                "<dataitem datatype=\"50\" htmlid=\"WeNote_1\"/></datalist>",
            ),
            (
                "</datalist>",
                "<dataitem datatype=\"1\" htmlid=\"-1\"/></datalist>",
            ),
            ("</version>", "</version><desc/>"),
            ("head256md5", "unknown-digest"),
            ("body.fixture", "other.fixture"),
        ] {
            assert!(
                !note.matches_readback(&detail(xml.replace(old, new).into_bytes()), 61, "owner",),
                "{new}"
            );
        }
        let untyped = MixedNoteDocument::new("", &[MixedNoteBlock::Text("<hr/>".into())]).unwrap();
        assert!(!untyped.has_structured_blocks());
        assert!(bind_mixed(&untyped, Vec::new()).is_err());
    }

    #[test]
    fn favorites_structured_todo_only_escapes_exact_text_and_binds_checkbox_state() {
        let text = "先核对 & <附件>";
        let task = |checked| {
            MixedNoteDocument::new(
                "",
                &[MixedNoteBlock::Todo {
                    text: text.into(),
                    checked,
                }],
            )
            .unwrap()
        };
        let checked = task(true);
        let unchecked = task(false);
        assert!(checked.has_structured_blocks());
        assert_eq!(checked.summary.as_deref().map(String::as_str), Some(text));
        assert!(std::str::from_utf8(checked.html())
            .unwrap()
            .contains("<wn-todo checked=\"1\">先核对 &amp; &lt;附件&gt;</wn-todo>"));
        assert!(std::str::from_utf8(unchecked.html())
            .unwrap()
            .contains("<wn-todo checked=\"0\">先核对 &amp; &lt;附件&gt;</wn-todo>"));
        assert!(UploadedMixedNote::bind(
            &checked,
            body_upload(&unchecked),
            Vec::new(),
            MixedNoteIdentity {
                client_id: "41700000000".into(),
                source_id: SOURCE.into(),
                body_id: BODY.into(),
                summary_id: SUMMARY.into(),
                created: 1_700_000_000,
            },
        )
        .is_err());
        let note = bind_mixed(&checked, Vec::new()).unwrap();
        let wire = p::decode(
            &note
                .encode_registration(p::bytes(1, b"BASE"), "owner")
                .unwrap(),
        )
        .unwrap();
        let xml = std::str::from_utf8(p::data(&wire, 6).unwrap()).unwrap();
        assert_eq!(xml.matches("<dataitem ").count(), 2);
        assert!(xml.contains("<desc>先核对 &amp; &lt;附件&gt;</desc>"));
        assert!(xml.contains("<datadesc>先核对 &amp; &lt;附件&gt;</datadesc>"));
        assert!(!xml.contains("<wn-todo"));
        let mut detail = Detail {
            id: 61,
            sequence: 1,
            updated: 1,
            deleted: false,
            content: xml.as_bytes().to_vec(),
        };
        assert!(note.matches_readback(&detail, 61, "owner"));
        detail.content = xml.replace("先核对", "不相同").into_bytes();
        assert!(!note.matches_readback(&detail, 61, "owner"));
    }

    #[test]
    fn favorites_structured_with_media_preserves_order_and_rejects_replayed_receipts() {
        let doc = MixedNoteDocument::new(
            "title",
            &[
                MixedNoteBlock::Text("before".into()),
                MixedNoteBlock::Image,
                MixedNoteBlock::Divider,
                MixedNoteBlock::Todo {
                    text: "next".into(),
                    checked: false,
                },
                MixedNoteBlock::Video,
                MixedNoteBlock::Todo {
                    text: "done".into(),
                    checked: true,
                },
            ],
        )
        .unwrap();
        assert_eq!(
            doc.summary.as_deref().map(String::as_str),
            Some("title\nbefore\nnext\ndone")
        );
        assert_eq!(doc.media()[0].block_index, 1);
        assert_eq!(doc.media()[1].block_index, 4);
        let html = std::str::from_utf8(doc.html()).unwrap();
        let positions = [
            "<p>before</p>",
            "name=\"WeNote_1\"",
            "<hr/>",
            ">next</wn-todo>",
            "name=\"WeNote_2\"",
            ">done</wn-todo>",
        ]
        .map(|value| html.find(value).unwrap());
        assert!(positions.windows(2).all(|pair| pair[0] < pair[1]));
        assert!(bind_mixed(&doc, mixed_attachments(&doc)).is_ok());
        assert!(bind_mixed(&doc, Vec::new()).is_err());
        let mut reordered = mixed_attachments(&doc);
        reordered.reverse();
        assert!(bind_mixed(&doc, reordered).is_err());
        let mut repeated = mixed_attachments(&doc);
        repeated[1].original.receipt.file_id = repeated[0].original.receipt.file_id.clone();
        assert!(bind_mixed(&doc, repeated).is_err());
    }

    #[test]
    fn favorites_structured_rejects_empty_multiline_and_oversized_tasks() {
        for text in [
            "",
            " \t\u{3000}",
            "a\rb",
            "a\nb",
            "a\u{85}b",
            "a\u{2028}b",
            "a\u{2029}b",
            "a\0b",
        ] {
            assert!(
                MixedNoteDocument::new(
                    "",
                    &[MixedNoteBlock::Todo {
                        text: text.into(),
                        checked: false
                    }]
                )
                .is_err(),
                "{text:?}"
            );
        }
        let title = "题";
        let task = |len| MixedNoteBlock::Todo {
            text: "b".repeat(len),
            checked: false,
        };
        let text = || MixedNoteBlock::Text("prefix".into());
        let remaining = MAX_STRUCTURED_NOTE_TEXT - title.len() - "prefix".len();
        assert!(MixedNoteDocument::new(title, &[text(), task(remaining)]).is_ok());
        assert!(MixedNoteDocument::new(title, &[text(), task(remaining + 1)]).is_err());
    }

    fn pdf_fixture(header: &[u8]) -> Vec<u8> {
        let mut bytes = vec![b' '; 264];
        bytes[..header.len()].copy_from_slice(header);
        bytes[256..].copy_from_slice(b"%%EOF\t\r\n");
        bytes
    }

    #[test]
    fn favorites_pdf_validates_exact_utf8_basename_and_bounded_opaque_envelope() {
        for name in ["账单 & <档案>.PdF", "year.final.pdf", "x.PDF"] {
            assert!(valid_favorite_pdf_name(name), "{name:?}");
        }
        assert!(valid_favorite_pdf_name(&format!("{}.pdf", "a".repeat(236))));
        assert!(!valid_favorite_pdf_name(&format!(
            "{}.pdf",
            "账".repeat(79)
        )));
        for name in [
            ".pdf",
            " .pdf",
            "report.pdf.exe",
            "report.pdf ",
            " /x.pdf",
            "/x.pdf",
            "..\\x.pdf",
            "C:x.pdf",
            "a\rx.pdf",
            "a\u{009f}x.pdf",
            "a\u{202e}x.pdf",
            "a\u{2067}x.pdf",
            "a\u{200f}x.pdf",
            "a\u{061c}x.pdf",
        ] {
            assert!(!valid_favorite_pdf_name(name), "{name:?}");
        }
        for header in [b"%PDF-1.0\n", b"%PDF-1.7\r", b"%PDF-2.0\n"] {
            assert!(favorite_pdf_bytes(&pdf_fixture(header)));
        }
        for header in [b"%PDF-1.8\n", b"%PDF-2.1\n", b"%PDF-1.5 ", b"%PDF-1.7x"] {
            assert!(!favorite_pdf_bytes(&pdf_fixture(header)));
        }
        let mut pdf = pdf_fixture(b"%PDF-1.7\n");
        pdf.push(b'X');
        assert!(!favorite_pdf_bytes(&pdf));
        assert!(!favorite_pdf_bytes(&pdf[..255]));
        let mut max = vec![b' '; MAX_PDF];
        max[..9].copy_from_slice(b"%PDF-1.7\n");
        max[MAX_PDF - 5..].copy_from_slice(b"%%EOF");
        assert!(favorite_pdf_bytes(&max));
        max.push(b'\n');
        assert!(!favorite_pdf_bytes(&max));
    }

    #[test]
    fn favorites_pdf_metadata_roundtrips_file_only_note_and_rejects_changed_readback() {
        let doc = MixedNoteDocument::new("", &[MixedNoteBlock::File]).unwrap();
        assert!(std::str::from_utf8(doc.html()).unwrap().contains(
            "<object data-type=\"8\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object>"
        ));
        let pdf = pdf_fixture(b"%PDF-2.0\n");
        let title = "账单 & <档案>.PdF";
        let attachment = UploadedMixedNoteAttachment::bind_file(
            &doc.media()[0],
            IMAGE_ID.into(),
            title.into(),
            original_upload(MixedNoteMediaFormat::Pdf, "pdf.fixture", &pdf),
        )
        .unwrap();
        assert_eq!(
            attachment.revision_identity(),
            (&doc.media()[0], IMAGE_ID, "pdf.fixture", None)
        );
        let note = bind_mixed(&doc, vec![attachment]).unwrap();
        let wire = p::decode(
            &note
                .encode_registration(p::bytes(1, b"BASE"), "owner")
                .unwrap(),
        )
        .unwrap();
        let xml = std::str::from_utf8(p::data(&wire, 6).unwrap()).unwrap();
        let parsed = roxmltree::Document::parse(xml).unwrap();
        let root = parsed.root_element();
        assert!(unique_child(root, "desc").is_none());
        let mut rows = unique_child(root, "datalist")
            .unwrap()
            .children()
            .filter(roxmltree::Node::is_element);
        assert_eq!(
            rows.next().unwrap().attribute("htmlid"),
            Some("WeNoteHtmlFile")
        );
        let row = rows.next().unwrap();
        assert!(rows.next().is_none());
        assert_eq!(row.attribute("datatype"), Some("8"));
        assert_eq!(row.attribute("htmlid"), Some("WeNote_1"));
        assert_eq!(row.attribute("dataid"), Some(IMAGE_ID));
        assert_eq!(xml_value(row, "datatitle"), Some(title));
        assert_eq!(xml_value(row, "datafmt"), Some("pdf"));
        assert_eq!(xml_value(row, "cdn_dataurl"), Some("pdf.fixture"));
        assert_eq!(xml_value(row, "fullsize"), Some("264"));
        assert_eq!(
            xml_value(row, "fullmd5"),
            Some(digest(crate::crypto_helpers::md5_array(&pdf)).as_str())
        );
        assert_eq!(
            xml_value(row, "head256md5"),
            Some(digest(head256(&pdf)).as_str())
        );
        assert!(!xml.contains("thumb"));
        let mut detail = Detail {
            id: 61,
            sequence: 1,
            updated: 1,
            deleted: false,
            content: xml.as_bytes().to_vec(),
        };
        assert!(note.matches_readback(&detail, 61, "owner"));
        assert!(!note.matches_readback(&detail, 61, "other-owner"));
        assert!(!note.matches_readback(&detail, 62, "owner"));
        for (old, new) in [
            ("档案", "附件"),
            (".PdF", ".pdf"),
            ("</datatitle>", " </datatitle>"),
            ("</datatitle>", "</datatitle><datatitle>new.pdf</datatitle>"),
            ("<datafmt>pdf", "<datafmt>jpg"),
            (
                "<datafmt>pdf",
                "<cdn_thumburl>unexpected.fixture</cdn_thumburl><datafmt>pdf",
            ),
            (
                "<datafmt>pdf",
                "<thumbfullsize>0</thumbfullsize><datafmt>pdf",
            ),
            ("<fullsize>264", "<fullsize>263"),
            ("pdf.fixture", "other.fixture"),
        ] {
            detail.content = xml.replace(old, new).into_bytes();
            assert!(!note.matches_readback(&detail, 61, "owner"), "{new}");
        }
    }

    #[test]
    fn favorites_pdf_rejects_missing_reordered_wrong_role_and_reused_receipts() {
        let doc =
            MixedNoteDocument::new("", &[MixedNoteBlock::File, MixedNoteBlock::Image]).unwrap();
        let pdf = pdf_fixture(b"%PDF-1.7\n");
        let file = |locator| {
            UploadedMixedNoteAttachment::bind_file(
                &doc.media()[0],
                VIDEO_ID.into(),
                "report.pdf".into(),
                original_upload(MixedNoteMediaFormat::Pdf, locator, &pdf),
            )
            .unwrap()
        };
        let image = |thumb| {
            UploadedMixedNoteAttachment::bind(
                &doc.media()[1],
                IMAGE_ID.into(),
                original_upload(MixedNoteMediaFormat::Png, "image.fixture", PNG),
                thumbnail_upload(thumb),
            )
            .unwrap()
        };
        assert!(bind_mixed(&doc, vec![file("pdf.fixture"), image("thumb.fixture")]).is_ok());
        assert!(bind_mixed(&doc, vec![file("pdf.fixture")]).is_err());
        assert!(bind_mixed(&doc, vec![image("thumb.fixture"), file("pdf.fixture")]).is_err());
        assert!(bind_mixed(&doc, vec![file("image.fixture"), image("thumb.fixture")]).is_err());
        assert!(bind_mixed(&doc, vec![file("thumb.fixture"), image("thumb.fixture")]).is_err());
        assert!(bind_mixed(&doc, vec![file("body.fixture"), image("thumb.fixture")]).is_err());
        assert!(UploadedMixedNoteAttachment::bind(
            &doc.media()[0],
            VIDEO_ID.into(),
            original_upload(MixedNoteMediaFormat::Pdf, "pdf.fixture", &pdf),
            thumbnail_upload("thumb.fixture"),
        )
        .is_err());
        assert!(UploadedMixedNoteAttachment::bind_file(
            &doc.media()[0],
            VIDEO_ID.into(),
            "report.pdf".into(),
            original_upload(MixedNoteMediaFormat::Png, "image.fixture", PNG),
        )
        .is_err());
        assert!(UploadedMixedNoteAttachment::bind_file(
            &doc.media()[0],
            VIDEO_ID.into(),
            "../report.pdf".into(),
            original_upload(MixedNoteMediaFormat::Pdf, "pdf.fixture", &pdf),
        )
        .is_err());
        let mut wrong = crate::crypto_helpers::md5_array(&pdf);
        wrong[0] ^= 1;
        assert!(MixedNoteOriginalUpload::from_completed_transfer(
            MixedNoteMediaFormat::Pdf,
            "pdf.fixture".into(),
            [3; 16],
            wrong,
            pdf.len() as u32,
            &pdf,
        )
        .is_err());
    }

    #[test]
    fn favorites_mixed_metadata_roundtrips_independent_receipts_in_object_order() {
        let doc = mixed_document();
        let note = bind_mixed(&doc, mixed_attachments(&doc)).unwrap();
        let wire = p::decode(
            &note
                .encode_registration(p::bytes(1, b"BASE"), "owner")
                .unwrap(),
        )
        .unwrap();
        assert_eq!(p::data(&wire, 1).unwrap(), b"BASE");
        assert_eq!(p::data(&wire, 2).unwrap(), b"41700000000");
        assert_eq!(p::scalar(&wire, 3).unwrap(), 18);
        assert_eq!(p::scalar(&wire, 4).unwrap(), 6);
        assert_eq!(p::data(&wire, 5).unwrap(), SOURCE.as_bytes());
        let xml = String::from_utf8(p::data(&wire, 6).unwrap().to_vec()).unwrap();
        let parsed = roxmltree::Document::parse(&xml).unwrap();
        let root = parsed.root_element();
        let rows = unique_child(root, "datalist")
            .unwrap()
            .children()
            .filter(roxmltree::Node::is_element)
            .collect::<Vec<_>>();
        assert_eq!(rows.len(), 4);
        assert_eq!(rows[0].attribute("htmlid"), Some(DOCUMENT_ROLE));
        assert_eq!(rows[1].attribute("htmlid"), Some("-1"));
        assert_eq!(
            xml_value(rows[1], "datadesc"),
            Some("Title <&>\nfirst\nsecond")
        );
        for (row, kind, id, fmt, prefix, bytes) in [
            (rows[2], "2", IMAGE_ID, "png", "image", PNG),
            (rows[3], "4", VIDEO_ID, "mp4", "video", MP4),
        ] {
            assert_eq!(row.attribute("datatype"), Some(kind));
            assert_eq!(row.attribute("dataid"), Some(id));
            assert_eq!(xml_value(row, "datafmt"), Some(fmt));
            assert_eq!(
                xml_value(row, "fullmd5"),
                Some(digest(crate::crypto_helpers::md5_array(bytes)).as_str())
            );
            assert_eq!(
                xml_value(row, "head256md5"),
                Some(digest(head256(bytes)).as_str())
            );
            assert_eq!(
                xml_value(row, "cdn_dataurl"),
                Some(format!("{prefix}.fixture").as_str())
            );
            assert_eq!(
                xml_value(row, "cdn_thumburl"),
                Some(format!("{prefix}-thumb.fixture").as_str())
            );
            assert_eq!(
                xml_value(row, "cdn_thumbkey"),
                Some(hex::encode([4u8; 16]).as_str())
            );
            assert_eq!(
                xml_value(row, "thumbfullmd5"),
                Some(digest(crate::crypto_helpers::md5_array(JPG)).as_str())
            );
            assert_eq!(
                xml_value(row, "thumbhead256md5"),
                Some(digest(head256(JPG)).as_str())
            );
        }
        assert_eq!(rows[2].attribute("htmlid"), Some("WeNote_1"));
        assert_eq!(rows[3].attribute("htmlid"), Some("WeNote_2"));
        assert!(!xml.contains("<html>"));
        assert!(!xml.contains("<duration>"));
        let mut detail = Detail {
            id: 61,
            sequence: 1,
            updated: 1,
            deleted: false,
            content: xml.as_bytes().to_vec(),
        };
        assert!(note.matches_readback(&detail, 61, "owner"));
        assert!(!note.matches_readback(&detail, 61, "another-account"));
        assert!(!note.matches_readback(&detail, 62, "owner"));
        for (old, new) in [
            ("video-thumb.fixture", "wrong-thumbnail"),
            ("<datafmt>mp4</datafmt>", "<datafmt>mov</datafmt>"),
            ("htmlid=\"WeNote_2\"", "htmlid=\"WeNote_1\""),
            ("thumbhead256md5", "unknown-field"),
            ("<createtime>1700000000", "<createtime>1700000001"),
        ] {
            detail.content = xml.replace(old, new).into_bytes();
            assert!(!note.matches_readback(&detail, 61, "owner"), "{old}");
        }
    }

    #[test]
    fn favorites_mixed_metadata_rejects_replayed_missing_reordered_or_wrong_kind_receipts() {
        let doc = mixed_document();
        assert!(bind_mixed(&doc, vec![]).is_err());
        let mut reversed = mixed_attachments(&doc);
        reversed.swap(0, 1);
        assert!(bind_mixed(&doc, reversed).is_err());
        let mut duplicate_id = mixed_attachments(&doc);
        duplicate_id[1].data_id = IMAGE_ID.into();
        assert!(bind_mixed(&doc, duplicate_id).is_err());
        let mut duplicate_locator = mixed_attachments(&doc);
        duplicate_locator[1].metadata =
            MixedNoteAttachmentMetadata::Visual(thumbnail_upload("image-thumb.fixture"));
        assert!(bind_mixed(&doc, duplicate_locator).is_err());
        let mut bad_body = body_upload(&doc);
        bad_body.md5 = [0; 16];
        assert!(UploadedMixedNote::bind(
            &doc,
            bad_body,
            mixed_attachments(&doc),
            MixedNoteIdentity {
                client_id: "41700000000".into(),
                source_id: SOURCE.into(),
                body_id: BODY.into(),
                summary_id: SUMMARY.into(),
                created: 1_700_000_000,
            },
        )
        .is_err());
        assert!(UploadedMixedNoteAttachment::bind(
            &doc.media()[0],
            IMAGE_ID.into(),
            original_upload(MixedNoteMediaFormat::Mp4, "video.fixture", MP4),
            thumbnail_upload("image-thumb.fixture"),
        )
        .is_err());
        assert!(UploadedMixedNoteAttachment::bind(
            &doc.media()[0],
            IMAGE_ID.into(),
            original_upload(MixedNoteMediaFormat::Png, "same.fixture", PNG),
            thumbnail_upload("same.fixture"),
        )
        .is_err());
    }

    #[test]
    fn favorites_media_only_note_omits_both_summary_fields_and_requires_every_receipt() {
        let source = MixedNoteDocument::new(
            " \r\n",
            &[
                MixedNoteBlock::Image,
                MixedNoteBlock::Text("\n \t\u{3000}".into()),
                MixedNoteBlock::Video,
            ],
        )
        .unwrap();
        assert!(source.summary.is_none());
        let bind = |summary_id: &str, receipts| {
            UploadedMixedNote::bind(
                &source,
                body_upload(&source),
                receipts,
                MixedNoteIdentity {
                    client_id: "41700000000".into(),
                    source_id: SOURCE.into(),
                    body_id: BODY.into(),
                    summary_id: summary_id.into(),
                    created: 1_700_000_000,
                },
            )
        };
        let mut incomplete = mixed_attachments(&source);
        incomplete.pop();
        assert!(bind("", incomplete).is_err());
        assert!(bind(BODY, mixed_attachments(&source)).is_err());
        for summary_id in ["", SUMMARY] {
            let note = bind(summary_id, mixed_attachments(&source)).unwrap();
            let request = note
                .encode_registration(wechat_protocol::protobuf::bytes(1, b"fixture"), "owner")
                .unwrap();
            let fields = wechat_protocol::protobuf::decode(&request).unwrap();
            let xml =
                std::str::from_utf8(wechat_protocol::protobuf::data(&fields, 6).unwrap()).unwrap();
            let document = roxmltree::Document::parse(xml).unwrap();
            let root = document.root_element();
            assert!(!root.children().any(|node| node.has_tag_name("desc")));
            let types = unique_child(root, "datalist")
                .unwrap()
                .children()
                .filter_map(|row| row.attribute("datatype"))
                .collect::<Vec<_>>();
            assert_eq!(types, ["8", "2", "4"]);
            assert!(!xml.contains(SUMMARY));
            let summary_row = "<dataitem datatype='1' dataid='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' htmlid='-1'><datadesc>not authored</datadesc></dataitem>";
            for (xml, valid) in [
                (xml.to_owned(), true),
                (xml.replace("</version>", "</version><desc />"), false),
                (
                    xml.replace("</version>", "</version><desc>not authored</desc>"),
                    false,
                ),
                (
                    xml.replace("</datalist>", &format!("{summary_row}</datalist>")),
                    false,
                ),
                (
                    xml.replace("</version>", "</version><desc>not authored</desc>")
                        .replace("</datalist>", &format!("{summary_row}</datalist>")),
                    false,
                ),
                (
                    xml.replace("video-thumb.fixture", "substituted.fixture"),
                    false,
                ),
            ] {
                let detail = Detail {
                    id: 61,
                    updated: 6,
                    sequence: 7,
                    deleted: false,
                    content: xml.into_bytes(),
                };
                assert_eq!(note.matches_readback(&detail, 61, "owner"), valid);
            }
        }
    }

    #[test]
    fn favorites_mixed_note_retains_authored_summary_after_leading_whitespace_budget() {
        let source = MixedNoteDocument::new(
            "",
            &[
                MixedNoteBlock::Text(" ".repeat(2048)),
                MixedNoteBlock::Image,
                MixedNoteBlock::Text("真正内容".into()),
            ],
        )
        .unwrap();
        assert_eq!(source.summary.as_ref().unwrap().as_str(), "真正内容");
    }

    #[test]
    fn favorites_mixed_media_receipts_bind_container_digest_and_size_without_urls() {
        let digest = crate::crypto_helpers::md5_array(PNG);
        for (format, id, md5, size) in [
            (
                MixedNoteMediaFormat::Mp4,
                "valid.fixture",
                digest,
                PNG.len() as u32,
            ),
            (
                MixedNoteMediaFormat::Png,
                "https://public.invalid/",
                digest,
                PNG.len() as u32,
            ),
            (
                MixedNoteMediaFormat::Png,
                "//public.invalid/",
                digest,
                PNG.len() as u32,
            ),
            (
                MixedNoteMediaFormat::Png,
                "valid.fixture",
                [0; 16],
                PNG.len() as u32,
            ),
            (MixedNoteMediaFormat::Png, "valid.fixture", digest, 0),
        ] {
            assert!(MixedNoteOriginalUpload::from_completed_transfer(
                format,
                id.into(),
                [1; 16],
                md5,
                size,
                PNG
            )
            .is_err());
        }
        assert!(MixedNoteThumbnailUpload::from_completed_transfer(
            "thumb.fixture".into(),
            [1; 16],
            digest,
            PNG.len() as u32,
            PNG
        )
        .is_err());
    }

    #[test]
    fn favorites_note_head_digest_uses_zero_padded_first_256_bytes() {
        let mut padded = [0u8; 256];
        padded[0] = b'a';
        assert_eq!(head256(b"a"), crate::crypto_helpers::md5_array(&padded));
        assert_ne!(head256(b"a"), crate::crypto_helpers::md5_array(b"a"));
        let mut large = [42u8; 257];
        large[256] = 33;
        assert_eq!(
            head256(&large),
            crate::crypto_helpers::md5_array(&[42u8; 256])
        );
    }

    #[test]
    fn favorites_note_rejects_forbidden_or_empty_input() {
        assert!(TextNoteDocument::new(" ", &["\n ".into()]).is_err());
        assert!(TextNoteDocument::new("ok", &["\0".into()]).is_err());
        assert!(TextNoteDocument::new("ok", &["a".repeat(MAX_NOTE_TEXT + 1)]).is_err());
        assert!(NoteDocumentUpload::from_completed_transfer(
            "https://example.test/".into(),
            [0; 16],
            [0; 16],
            3
        )
        .is_err());
    }
}
