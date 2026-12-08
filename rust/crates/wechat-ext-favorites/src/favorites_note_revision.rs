//! A narrowly scoped legacy note replacement, based on a fresh owned detail
//! and verified body receipt. Layout edits only change reviewed attachment rows.
use super::{
    mutation::{escape, safe_xml_text},
    note::{
        favorite_pdf_size, head256, is_hex_id, note_location_scope, opaque_locator,
        valid_favorite_pdf_name, validate_note_owner,
    },
    storage_packet::MAX_MIXED_BODY_PLAINTEXT,
    Detail, FavoriteNoteLocation, MixedNoteMediaKind, MixedNoteMediaRef, NoteDocumentUpload,
    UploadedMixedNoteAttachment,
};
use crate::crypto_helpers as crypto;
use anyhow::{anyhow, ensure, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use roxmltree::{Document, Node, ParsingOptions};
use std::{collections::BTreeSet, ops::Range};
use wechat_protocol::protobuf as p;
use zeroize::Zeroizing;

pub(crate) const CGI: u16 = 426;
pub(crate) const PATH: &str = "/cgi-bin/micromsg-bin/modfavitem";
const MAX_XML: usize = 256 * 1024;
const MAX_SUMMARY: usize = 1024;
const MAX_ASSETS: usize = 16;
const MAX_LAYOUT_BLOCKS: usize = 64;
const MAX_RETAINED_VOICE: u32 = 2 * 1024 * 1024;
const ORIGINAL: [&str; 3] = ["cdn_dataurl", "cdn_datakey", "fullsize"];
const CLASSIC_ORIGINAL: [&str; 3] = ["cdndataurl", "cdndatakey", "datasize"];
const THUMB: [&str; 2] = ["cdn_thumburl", "cdn_thumbkey"];
const CLASSIC_THUMB: [&str; 2] = ["cdnthumburl", "cdnthumbkey"];
const BODY_FIELDS: [&str; 5] = [
    "cdn_dataurl",
    "cdn_datakey",
    "fullsize",
    "fullmd5",
    "head256md5",
];

/// A note revision checked against one owned cloud detail before uploading its
/// edited HTML. Build only from a trusted editor that altered reviewed text in
/// the original authenticated HTML, not from public/raw user markup.
pub struct FavoriteNoteRevision {
    id: u32,
    sequence: u32,
    updated: u32,
    owner: String,
    original_xml: Zeroizing<String>,
    shape: Shape,
    summary: Option<Zeroizing<String>>,
    layout: Option<Layout>,
    todo_prior_locators: Option<Vec<Zeroizing<String>>>,
    link_structure_prior_locators: Option<Vec<Zeroizing<String>>>,
    voice_prior_resources: Option<Vec<PriorResource>>,
    body_id: String,
    summary_id: Option<String>,
    size: u32,
    md5: [u8; 16],
    head: [u8; 16],
    sha256: [u8; 32],
}

struct Shape {
    version: u32,
    version_value: Range<usize>,
    device_value: Option<Range<usize>>,
    device_insert_at: usize,
    description_insert_at: usize,
    summary_row_insert_at: usize,
    summary: Option<SummaryShape>,
    canonical_link_summary_order: bool,
    body_id: Range<usize>,
    body_fields: [Range<usize>; 5],
    prior_ids: BTreeSet<String>,
    media: Vec<OldMedia>,
    datalist_count: Option<Range<usize>>,
    datalist_end: usize,
    old_locator: Zeroizing<String>,
    old_size: u32,
    old_md5: [u8; 16],
}

struct SummaryShape {
    description: Range<usize>,
    row_text: Range<usize>,
    row_id: Range<usize>,
    description_node: Range<usize>,
    row_node: Range<usize>,
}

struct OldMedia {
    html_id: String,
    kind: OldAssetKind,
    range: Range<usize>,
    // Only populated when the entire original-only PDF row was scoped during
    // admission. The source row is still copied verbatim on preservation.
    pdf_locator: Option<Zeroizing<String>>,
}

#[derive(Clone, Copy)]
enum OldAssetKind {
    Transfer(MixedNoteMediaKind),
    Location,
    RetainedVoice,
}

struct PriorResource {
    locator: Zeroizing<String>,
    key: Zeroizing<[u8; 16]>,
}

impl PriorResource {
    fn aliases(&self, locator: &str, key: &[u8; 16]) -> bool {
        self.locator.as_str() == locator || &*self.key == key
    }
}

/// One reviewed attachment in the intended body order. Prior rows can only
/// be reused by exact HTML identity. Transfer additions require independent receipts.
pub enum FavoriteNoteLayoutAsset {
    /// An existing resource on this same note, unchanged apart from position.
    Existing {
        /// Exact authenticated HTML reference, not a public media URL.
        html_id: String,
    },
    /// A newly created resource, not an alias for another old or new asset.
    New {
        /// Typed position and fresh HTML identity from the trusted editor.
        reference: MixedNoteMediaRef,
        /// Fresh legacy datum identity stable for this edit intent.
        data_id: String,
    },
    /// A new location copied from an authenticated standalone Favorite.
    NewLocation {
        /// Zero-based block position in the reviewed HTML.
        block_index: usize,
        /// Fresh native HTML reference, not a map URL.
        html_id: String,
        /// Fresh datum identity stable for this edit intent.
        data_id: String,
        /// Validated native, locator-free location descriptor.
        location: FavoriteNoteLocation,
    },
}

struct Layout {
    rows: Vec<LayoutRow>,
    prior_locators: Vec<Zeroizing<String>>,
}

enum LayoutRow {
    Existing(Range<usize>),
    New(MixedNoteMediaRef, String),
    NewLocation {
        html_id: String,
        data_id: String,
        location: FavoriteNoteLocation,
    },
}

/// A confirmed upload of the exact new body, ready for one guarded in-place
/// write. This is not a generic raw-XML operation and is not retryable.
pub struct FavoriteNoteReplacement {
    revision: FavoriteNoteRevision,
    upload: NoteDocumentUpload,
    additions: Vec<UploadedMixedNoteAttachment>,
}

impl FavoriteNoteRevision {
    /// Check the current favorite is an owned legacy note in the subset that
    /// preserves its existing resources and tags. This makes no request.
    pub fn can_edit(prior: &Detail, owner: &str) -> bool {
        supported(prior, owner).is_ok_and(|(_, shape)| shape.summary.is_some())
    }

    /// Separately admit an owned note with an existing classical SILK row to
    /// a text-only edit. This grants no authority to edit or move a voice row
    /// or to use any of the other note editors.
    pub fn can_replace_text_preserving_voice(prior: &Detail, owner: &str) -> bool {
        voice_text_source(prior, owner).is_ok()
    }

    /// The trusted editor must change only admitted ordinary text spans in
    /// the exact old HTML. Re-register its acknowledged new body, not any of
    /// the old audio bytes. All existing attachment rows are copied verbatim.
    pub fn prepare_text_preserving_voice(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        revised_summary: &str,
        new_body_id: &str,
        new_summary_id: &str,
    ) -> Result<Self> {
        validate_replacement_summary(revised_summary)?;
        let (xml, shape, resources) = voice_text_source(prior, owner)?;
        let mut revision = Self::prepare_checked(
            prior,
            owner,
            revised_html,
            Some(Zeroizing::new(revised_summary.into())),
            new_body_id,
            Some(new_summary_id),
            (xml, shape),
            None,
        )?;
        revision.voice_prior_resources = Some(resources);
        Ok(revision)
    }

    /// Check every existing row is an eligible image, video, original-only PDF
    /// or locator-free location in the supported layout profile.
    pub fn can_edit_layout(prior: &Detail, owner: &str) -> bool {
        supported(prior, owner)
            .and_then(|(xml, shape)| layout_locators(xml, &shape))
            .is_ok()
    }

    /// Admit an owned legacy declaration for a prospective checkbox-only
    /// edit. The trusted editor must separately verify the original HTML and
    /// discover a supported checklist before enabling the action.
    pub fn can_toggle_todos(prior: &Detail, owner: &str) -> bool {
        todo_source(prior, owner).is_ok()
    }

    /// Prepare a checkbox-only edit produced by the trusted editor, which
    /// has verified exact in-place changes to canonical checked bytes in the
    /// authenticated old HTML. Retain both summary fields and the existing
    /// summary datum ID, whether the prior note has a summary or not.
    pub fn prepare_todo_state(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        new_body_id: &str,
    ) -> Result<Self> {
        let (xml, shape, locators) = todo_source(prior, owner)?;
        ensure!(
            revised_html.len() == shape.old_size as usize,
            "Favorite checkbox edit changed the authenticated body length"
        );
        let mut revision = Self::prepare_checked(
            prior,
            owner,
            revised_html,
            None,
            new_body_id,
            None,
            (xml, shape),
            None,
        )?;
        revision.todo_prior_locators = Some(locators);
        Ok(revision)
    }

    /// Prepare a verified in-place checklist label edit, optionally with
    /// reviewed checked-state changes. Rewrite the paired summary, but keep
    /// the checkbox path's attachment alias and newer-sequence protections.
    pub fn prepare_todo_text(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        revised_summary: &str,
        new_body_id: &str,
        new_summary_id: &str,
    ) -> Result<Self> {
        let (_, _, locators) = todo_source(prior, owner)?;
        let mut revision = Self::prepare(
            prior,
            owner,
            revised_html,
            revised_summary,
            new_body_id,
            new_summary_id,
        )?;
        revision.todo_prior_locators = Some(locators);
        Ok(revision)
    }

    /// Check a reviewed, trusted legacy HTML text or inline-link edit before
    /// sending bytes. A link contributes its visible label, not its address,
    /// to the caller-projected summary.
    /// The body and summary IDs must be fresh and stable for this edit intent.
    /// The editor, not the XML codec, verifies the exact preserved HTML spans.
    pub fn prepare(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        revised_summary: &str,
        new_body_id: &str,
        new_summary_id: &str,
    ) -> Result<Self> {
        validate_replacement_summary(revised_summary)?;
        let checked = supported(prior, owner)?;
        ensure!(
            checked.1.summary.is_some(),
            "Favorite note has no authored text to replace"
        );
        Self::prepare_checked(
            prior,
            owner,
            revised_html,
            Some(Zeroizing::new(revised_summary.into())),
            new_body_id,
            Some(new_summary_id),
            checked,
            None,
        )
    }

    /// Prepare a reviewed legacy link address change. The trusted editor
    /// verifies that only approved href spans changed in authenticated HTML.
    /// The existing visible summary texts are kept byte-for-byte; both the
    /// body and summary receive fresh datum IDs as on an ordinary save.
    pub fn prepare_link_address(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        new_body_id: &str,
        new_summary_id: &str,
    ) -> Result<Self> {
        let checked = supported(prior, owner)?;
        ensure!(
            checked.1.summary.is_some(),
            "Favorite note has no authored link summary"
        );
        Self::prepare_checked(
            prior,
            owner,
            revised_html,
            None,
            new_body_id,
            Some(new_summary_id),
            checked,
            None,
        )
    }

    /// Admit the known, owned classic shape for typed link insertion or
    /// removal. The bridge separately validates eligible authenticated HTML.
    pub fn can_structure_links(prior: &Detail, owner: &str) -> bool {
        link_structure_source(prior, owner).is_ok()
    }

    /// Admit paragraph structure edits under the same exact owned-note and
    /// paired-summary requirements as other body edits.
    pub fn can_structure_paragraphs(prior: &Detail, owner: &str) -> bool {
        link_structure_source(prior, owner).is_ok()
    }

    /// Recover a legacy declaration for reviewed plain body blocks, including
    /// summaryless notes that have only a transferred HTML body.
    pub fn can_structure_blocks(prior: &Detail, owner: &str) -> bool {
        body_structure_source(prior, owner, true).is_ok()
    }

    /// Prepare an approved insertion/removal of inline links in an owned
    /// note, without changing its attachment set. An empty projected summary
    /// removes both summary fields only when a real media/location row stays.
    /// The bridge must verify the exact HTML change and visible projection.
    pub fn prepare_link_structure(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        revised_summary: &str,
        new_body_id: &str,
        new_summary_id: &str,
    ) -> Result<Self> {
        Self::prepare_body_structure(
            prior,
            owner,
            revised_html,
            revised_summary,
            new_body_id,
            new_summary_id,
        )
    }

    /// Prepare a lossless paragraph edit on a fresh owned note. The bridge
    /// authenticates the prior body and rewrites only the reviewed plain
    /// paragraph ranges. Independently stored titles and all attachment rows
    /// stay untouched.
    pub fn prepare_paragraph_structure(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        revised_summary: &str,
        new_body_id: &str,
        new_summary_id: &str,
    ) -> Result<Self> {
        Self::prepare_body_structure(
            prior,
            owner,
            revised_html,
            revised_summary,
            new_body_id,
            new_summary_id,
        )
    }

    /// Compile an exact checked block edit. An absent summary means the
    /// visible text did not change and its old declaration must be retained.
    /// An empty summary explicitly removes the paired fields, but only with
    /// retained media or a canonical legacy divider-only body.
    pub fn prepare_block_structure(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        revised_summary: Option<&str>,
        new_body_id: &str,
        new_summary_id: &str,
    ) -> Result<Self> {
        let (xml, shape, locators) = body_structure_source(prior, owner, true)?;
        let update = match revised_summary {
            Some("") => {
                ensure!(
                    !shape.media.is_empty() || canonical_divider_body(revised_html),
                    "Favorite block edit would have no supported content"
                );
                None
            }
            Some(summary) => {
                ensure!(
                    !summary.trim().is_empty()
                        && summary.len() <= MAX_SUMMARY
                        && safe_xml_text(summary)
                        && !summary.contains('\r')
                        && is_hex_id(new_summary_id),
                    "Invalid favorite body block summary"
                );
                Some(summary)
            }
            None => None,
        };
        let mut revision = Self::prepare_checked(
            prior,
            owner,
            revised_html,
            update.map(|summary| Zeroizing::new(summary.into())),
            new_body_id,
            update.map(|_| new_summary_id),
            (xml, shape),
            None,
        )?;
        if revised_summary.is_some() {
            revision.summary_id = update.map(|_| new_summary_id.into());
            revision.link_structure_prior_locators = Some(locators);
        } else {
            // Same preservation as a checked-state-only edit: keep the
            // old summary and its ID verbatim, with collision checks.
            revision.todo_prior_locators = Some(locators);
        }
        Ok(revision)
    }

    fn prepare_body_structure(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        revised_summary: &str,
        new_body_id: &str,
        new_summary_id: &str,
    ) -> Result<Self> {
        let (xml, shape, locators) = link_structure_source(prior, owner)?;
        let wants_summary = !revised_summary.is_empty();
        ensure!(
            if wants_summary {
                !revised_summary.trim().is_empty()
                    && revised_summary.len() <= MAX_SUMMARY
                    && safe_xml_text(revised_summary)
                    && !revised_summary.contains('\r')
                    && is_hex_id(new_summary_id)
            } else {
                shape.summary.is_some() && !shape.media.is_empty()
            },
            "Favorite body structure requires supported retained content and summary"
        );
        let mut revision = Self::prepare_checked(
            prior,
            owner,
            revised_html,
            wants_summary.then(|| Zeroizing::new(revised_summary.into())),
            new_body_id,
            (!new_summary_id.is_empty()).then_some(new_summary_id),
            (xml, shape),
            None,
        )?;
        revision.summary_id = wants_summary.then(|| new_summary_id.into());
        revision.link_structure_prior_locators = Some(locators);
        Ok(revision)
    }

    /// Prepare the ordered media layout produced by a trusted editor for the
    /// same authenticated legacy HTML. Text is not changed in this operation:
    /// both original summary texts are retained verbatim. The projected
    /// summary is accepted only as bounded editor context, not sent. An
    /// originally summaryless note keeps both summary fields absent, requires
    /// at least one media/location row after editing, and accepts an empty summary ID.
    pub fn prepare_layout(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        summary: &str,
        new_body_id: &str,
        new_summary_id: &str,
        manifest: &[FavoriteNoteLayoutAsset],
    ) -> Result<Self> {
        ensure!(
            summary.len() <= MAX_SUMMARY && safe_xml_text(summary),
            "Invalid favorite layout editor summary"
        );
        ensure!(
            manifest.len() <= MAX_ASSETS,
            "Too many favorite layout attachments"
        );
        let checked = supported(prior, owner)?;
        if checked.1.summary.is_none() {
            ensure!(
                summary.trim().is_empty() && !manifest.is_empty(),
                "Summaryless favorite layout must retain media or a location"
            );
        }
        let reserved_summary =
            (checked.1.summary.is_some() || !new_summary_id.is_empty()).then_some(new_summary_id);
        let layout = Layout::prepare(
            checked.0,
            &checked.1,
            manifest,
            new_body_id,
            reserved_summary,
        )?;
        Self::prepare_checked(
            prior,
            owner,
            revised_html,
            None,
            new_body_id,
            Some(new_summary_id),
            checked,
            Some(layout),
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn prepare_checked(
        prior: &Detail,
        owner: &str,
        revised_html: &[u8],
        summary: Option<Zeroizing<String>>,
        new_body_id: &str,
        new_summary_id: Option<&str>,
        (xml, shape): (&str, Shape),
        layout: Option<Layout>,
    ) -> Result<Self> {
        ensure!(
            valid_bridge_html(revised_html),
            "Invalid legacy favorite note HTML"
        );
        let has_summary = shape.summary.is_some();
        let reserved_summary = new_summary_id.filter(|id| has_summary || !id.is_empty());
        ensure!(
            is_hex_id(new_body_id)
                && !shape.prior_ids.contains(new_body_id)
                && reserved_summary.is_none_or(|id| is_hex_id(id)
                    && id != new_body_id
                    && !shape.prior_ids.contains(id)),
            "Favorite note replacement requires fresh datum identities"
        );
        let md5 = crypto::md5_array(revised_html);
        ensure!(md5 != shape.old_md5, "Favorite note body is unchanged");
        Ok(Self {
            id: prior.id,
            sequence: prior.sequence,
            updated: prior.updated,
            owner: owner.into(),
            original_xml: Zeroizing::new(xml.into()),
            shape,
            summary,
            layout,
            todo_prior_locators: None,
            link_structure_prior_locators: None,
            voice_prior_resources: None,
            body_id: new_body_id.into(),
            summary_id: new_summary_id.filter(|_| has_summary).map(str::to_owned),
            size: revised_html.len() as u32,
            md5,
            head: head256(revised_html),
            sha256: crypto::sha256_array(revised_html),
        })
    }

    /// Bind the exact replacement HTML to a positive safe-storage ACK. A
    /// legacy or caller-created locator/digest tuple is insufficient here.
    pub fn bind(self, upload: NoteDocumentUpload) -> Result<FavoriteNoteReplacement> {
        ensure!(
            self.layout.is_none(),
            "Favorite layout requires attachment reconciliation"
        );
        self.bind_checked(upload, Vec::new())
    }

    /// Reconcile new uploads in manifest order, excluding already-authenticated
    /// prior rows. A removed row does not cause a separate storage deletion.
    pub fn bind_layout(
        self,
        upload: NoteDocumentUpload,
        additions: Vec<UploadedMixedNoteAttachment>,
    ) -> Result<FavoriteNoteReplacement> {
        ensure!(
            self.layout.is_some(),
            "Favorite note was not planned as a layout revision"
        );
        self.bind_checked(upload, additions)
    }

    fn bind_checked(
        self,
        upload: NoteDocumentUpload,
        additions: Vec<UploadedMixedNoteAttachment>,
    ) -> Result<FavoriteNoteReplacement> {
        let receipt = upload
            .revision_fields()
            .ok_or_else(|| anyhow!("Missing verified favorite storage reply"))?;
        ensure!(
            scoped_locator(receipt.file_id)
                && receipt.file_id != self.shape.old_locator.as_str()
                && !self.shape.media.iter().any(|row| {
                    row.pdf_locator
                        .as_ref()
                        .is_some_and(|locator| receipt.file_id == locator.as_str())
                })
                && *receipt.aes_key != [0; 16]
                && receipt.bytes == self.size
                && receipt.md5 == self.md5
                && receipt.sha256 == self.sha256,
            "Favorite note edit receipt does not match the reviewed replacement"
        );
        if let Some(layout) = &self.layout {
            layout.validate_receipts(receipt.file_id, &additions)?;
        }
        if let Some(locators) = &self.todo_prior_locators {
            ensure!(
                locators
                    .iter()
                    .all(|locator| locator.as_str() != receipt.file_id),
                "Favorite checkbox edit reused a prior attachment locator"
            );
        }
        if let Some(locators) = &self.link_structure_prior_locators {
            ensure!(
                locators
                    .iter()
                    .all(|locator| locator.as_str() != receipt.file_id),
                "Favorite link edit reused a prior resource locator"
            );
        }
        if let Some(resources) = &self.voice_prior_resources {
            ensure!(
                resources
                    .iter()
                    .all(|resource| !resource.aliases(receipt.file_id, receipt.aes_key)),
                "Favorite text edit reused a retained attachment identity"
            );
        }
        Ok(FavoriteNoteReplacement {
            revision: self,
            upload,
            additions,
        })
    }
}

impl Layout {
    fn prepare(
        xml: &str,
        shape: &Shape,
        manifest: &[FavoriteNoteLayoutAsset],
        body_id: &str,
        summary_id: Option<&str>,
    ) -> Result<Self> {
        let prior_locators = layout_locators(xml, shape)?;
        let mut seen = BTreeSet::new();
        let mut data_ids = BTreeSet::from([body_id]);
        data_ids.extend(summary_id);
        let mut rows = Vec::with_capacity(manifest.len());
        for (index, asset) in manifest.iter().enumerate() {
            let (html_id, data_id, addition) = match asset {
                FavoriteNoteLayoutAsset::Existing { html_id } => {
                    ensure!(
                        seen.insert(html_id.as_str()),
                        "Repeated favorite layout asset"
                    );
                    let prior = shape
                        .media
                        .iter()
                        .find(|row| row.html_id == *html_id)
                        .ok_or_else(|| {
                            anyhow!("Favorite layout asset is not on the approved prior note")
                        })?;
                    rows.push(LayoutRow::Existing(prior.range.clone()));
                    continue;
                }
                FavoriteNoteLayoutAsset::New { reference, data_id } => (
                    reference.html_id.as_str(),
                    data_id.as_str(),
                    LayoutRow::New(reference.clone(), data_id.clone()),
                ),
                FavoriteNoteLayoutAsset::NewLocation {
                    block_index,
                    html_id,
                    data_id,
                    location,
                } => {
                    ensure!(
                        (index..MAX_LAYOUT_BLOCKS).contains(block_index)
                            && manifest[..index]
                                .iter()
                                .all(|asset| new_layout_block_index(asset)
                                    .is_none_or(|at| at < *block_index))
                            && manifest[index + 1..]
                                .iter()
                                .all(|asset| new_layout_block_index(asset)
                                    .is_none_or(|at| at > *block_index)),
                        "Favorite location layout block position is out of order"
                    );
                    (
                        html_id.as_str(),
                        data_id.as_str(),
                        LayoutRow::NewLocation {
                            html_id: html_id.clone(),
                            data_id: data_id.clone(),
                            location: location.clone(),
                        },
                    )
                }
            };
            validate_html_id(html_id)?;
            ensure!(
                !shape.media.iter().any(|row| row.html_id == html_id)
                    && seen.insert(html_id)
                    && is_hex_id(data_id)
                    && !shape.prior_ids.contains(data_id)
                    && data_ids.insert(data_id),
                "Favorite layout addition requires fresh HTML and datum identities"
            );
            rows.push(addition);
        }
        Ok(Self {
            rows,
            prior_locators,
        })
    }

    fn validate_receipts(
        &self,
        body_locator: &str,
        additions: &[UploadedMixedNoteAttachment],
    ) -> Result<()> {
        let mut locators: BTreeSet<&str> = self
            .prior_locators
            .iter()
            .map(|locator| locator.as_str())
            .collect();
        ensure!(
            locators.insert(body_locator),
            "Favorite layout reused a prior locator for its new body"
        );
        let mut additions = additions.iter();
        for row in &self.rows {
            let LayoutRow::New(reference, data_id) = row else {
                continue;
            };
            let uploaded = additions
                .next()
                .ok_or_else(|| anyhow!("Missing favorite layout attachment upload"))?;
            let (received_reference, received_id, original, thumbnail) =
                uploaded.revision_identity();
            ensure!(
                received_reference == reference
                    && received_id == data_id
                    && (reference.kind == MixedNoteMediaKind::File) == thumbnail.is_none()
                    && locators.insert(original)
                    && thumbnail.is_none_or(|locator| locators.insert(locator)),
                "Favorite layout attachment receipt is out of scope or out of order"
            );
        }
        ensure!(
            additions.next().is_none(),
            "Unexpected favorite layout attachment upload"
        );
        Ok(())
    }

    fn append_edits(
        &self,
        original: &str,
        shape: &Shape,
        additions: &[UploadedMixedNoteAttachment],
        edits: &mut Vec<(Range<usize>, Zeroizing<String>)>,
    ) -> Result<()> {
        let mut additions = additions.iter();
        let mut serialized = Vec::with_capacity(self.rows.len());
        for row in &self.rows {
            let xml = match row {
                LayoutRow::Existing(range) => Zeroizing::new(original[range.clone()].into()),
                LayoutRow::New(..) => {
                    let mut xml = Zeroizing::new(String::new());
                    additions
                        .next()
                        .ok_or_else(|| anyhow!("Missing reconciled favorite attachment"))?
                        .append_xml(&mut xml)?;
                    xml
                }
                LayoutRow::NewLocation {
                    html_id,
                    data_id,
                    location,
                } => {
                    let mut xml = Zeroizing::new(String::new());
                    location.append_xml(&mut xml, html_id, data_id)?;
                    xml
                }
            };
            serialized.push(xml);
        }
        let mut rows = serialized.into_iter();
        // Keep every unaffected byte at its original position. Replace only
        // existing media slots, then append any excess immediately after the
        // final old media slot (or at the end of the datalist if it was empty).
        for slot in &shape.media {
            edits.push((slot.range.clone(), rows.next().unwrap_or_default()));
        }
        let mut extra = Zeroizing::new(String::new());
        for row in rows {
            extra.push_str(&row);
        }
        if !extra.is_empty() {
            let at = shape
                .media
                .last()
                .map_or(shape.datalist_end, |row| row.range.end);
            edits.push((at..at, extra));
        }
        if let Some(count) = &shape.datalist_count {
            if self.rows.len() != shape.media.len() {
                edits.push((
                    count.clone(),
                    Zeroizing::new(
                        (self.rows.len() + 1 + usize::from(shape.summary.is_some())).to_string(),
                    ),
                ));
            }
        }
        Ok(())
    }
}

fn new_layout_block_index(asset: &FavoriteNoteLayoutAsset) -> Option<usize> {
    match asset {
        FavoriteNoteLayoutAsset::Existing { .. } => None,
        FavoriteNoteLayoutAsset::New { reference, .. } => Some(reference.block_index),
        FavoriteNoteLayoutAsset::NewLocation { block_index, .. } => Some(*block_index),
    }
}

impl FavoriteNoteReplacement {
    pub(crate) fn id(&self) -> u32 {
        self.revision.id
    }

    pub(crate) fn matches_prior(&self, detail: &Detail) -> bool {
        let revision = &self.revision;
        !detail.deleted
            && detail.id == revision.id
            && detail.sequence == revision.sequence
            && detail.updated == revision.updated
            && detail.content == revision.original_xml.as_bytes()
    }

    fn revised_xml(&self, owner: &str, device: &[u8]) -> Result<Zeroizing<String>> {
        let revision = &self.revision;
        ensure!(
            owner == revision.owner && device.len() == 16,
            "Favorite note account or device changed"
        );
        let receipt = self
            .upload
            .revision_fields()
            .ok_or_else(|| anyhow!("Missing verified storage receipt"))?;
        let shape = &revision.shape;
        let mut edits: Vec<(Range<usize>, Zeroizing<String>)> = vec![
            (
                shape.version_value.clone(),
                Zeroizing::new((shape.version + 1).to_string()),
            ),
            (
                shape.body_id.clone(),
                Zeroizing::new(revision.body_id.clone()),
            ),
        ];
        let link_structure = revision.link_structure_prior_locators.is_some();
        if let Some(fields) = &shape.summary {
            if link_structure && revision.summary.is_none() {
                edits.extend([
                    (
                        fields.description_node.clone(),
                        Zeroizing::new(String::new()),
                    ),
                    (fields.row_node.clone(), Zeroizing::new(String::new())),
                ]);
            } else if let Some(id) = &revision.summary_id {
                edits.push((fields.row_id.clone(), Zeroizing::new(id.clone())));
                if let Some(summary) = &revision.summary {
                    let escaped = Zeroizing::new(escape(summary));
                    edits.extend([
                        (fields.description.clone(), escaped.clone()),
                        (fields.row_text.clone(), escaped),
                    ]);
                }
            } else {
                ensure!(
                    revision.todo_prior_locators.is_some() && revision.summary.is_none(),
                    "Missing revised favorite summary identity"
                );
            }
        } else if let (true, Some(summary)) = (link_structure, &revision.summary) {
            let id = revision
                .summary_id
                .as_ref()
                .ok_or_else(|| anyhow!("Missing favorite link summary ID"))?;
            let escaped = Zeroizing::new(escape(summary));
            let at = shape.description_insert_at;
            let row_at = shape.summary_row_insert_at;
            edits.extend([
                (at..at, Zeroizing::new(format!("<desc>{}</desc>", escaped.as_str()))),
                (row_at..row_at, Zeroizing::new(format!("<dataitem datatype=\"1\" dataid=\"{id}\" htmlid=\"-1\"><datadesc>{}</datadesc></dataitem>", escaped.as_str()))),
            ]);
        }
        if link_structure && shape.summary.is_some() != revision.summary.is_some() {
            if let Some(count) = &shape.datalist_count {
                edits.push((
                    count.clone(),
                    Zeroizing::new(
                        (1 + shape.media.len() + usize::from(revision.summary.is_some()))
                            .to_string(),
                    ),
                ));
            }
        }
        let device = STANDARD.encode(device);
        edits.push(match &shape.device_value {
            Some(range) => (range.clone(), Zeroizing::new(device)),
            None => (
                shape.device_insert_at..shape.device_insert_at,
                Zeroizing::new(format!("<deviceid>{device}</deviceid>")),
            ),
        });
        edits.extend(shape.body_fields.iter().cloned().zip([
            Zeroizing::new(escape(receipt.file_id)),
            Zeroizing::new(hex::encode(receipt.aes_key)),
            Zeroizing::new(revision.size.to_string()),
            Zeroizing::new(hex::encode(revision.md5)),
            Zeroizing::new(hex::encode(revision.head)),
        ]));
        if let Some(layout) = &revision.layout {
            layout.append_edits(&revision.original_xml, shape, &self.additions, &mut edits)?;
        }
        edits.sort_by_key(|(range, _)| range.start);
        let mut output = Zeroizing::new(String::with_capacity(revision.original_xml.len()));
        let mut cursor = 0;
        for (range, value) in edits {
            ensure!(range.start >= cursor, "Overlapping favorite edit fields");
            output.push_str(&revision.original_xml[cursor..range.start]);
            output.push_str(&value);
            cursor = range.end;
        }
        output.push_str(&revision.original_xml[cursor..]);
        ensure!(
            output.len() <= MAX_XML,
            "Revised favorite XML exceeds budget"
        );
        Ok(output)
    }

    pub(crate) fn encode(&self, base: &[u8], owner: &str, device: &[u8]) -> Result<Vec<u8>> {
        let xml = self.revised_xml(owner, device)?;
        let index = p::message(&[p::uint(1, 1), p::uint(2, 0)])?;
        p::message(&[
            p::bytes(1, base),
            p::uint(2, self.id().into()),
            p::uint(3, 1),
            p::bytes(4, &index),
            p::uint(5, 0),
            p::bytes(7, xml.as_bytes()),
        ])
    }

    pub(crate) fn matches_readback(&self, detail: &Detail, owner: &str, device: &[u8]) -> bool {
        if detail.deleted
            || detail.id != self.id()
            || detail.content.len() > MAX_XML
            || ((self.revision.todo_prior_locators.is_some()
                || self.revision.link_structure_prior_locators.is_some()
                || self.revision.voice_prior_resources.is_some())
                && detail.sequence <= self.revision.sequence)
        {
            return false;
        }
        let Some(actual) = std::str::from_utf8(&detail.content)
            .ok()
            .and_then(|xml| parse(xml).ok())
        else {
            return false;
        };
        let Ok(expected) = self.revised_xml(owner, device) else {
            return false;
        };
        parse(&expected).is_ok_and(|expected| {
            same_xml(
                expected.root_element(),
                actual.root_element(),
                self.revision.voice_prior_resources.is_some(),
            )
        })
    }
}

pub(crate) fn decode_ack(raw: &[u8]) -> Result<()> {
    let output = p::decode(raw)?;
    let base = p::decode(p::data(&output, 1)?)?;
    wechat_ext_rpc::ExtensionServiceRejected::check(
        wechat_ext_rpc::ExtensionService::Favorites,
        super::i32_field(&base, 1)?,
    )
}

pub(super) fn valid_bridge_html(bytes: &[u8]) -> bool {
    (1..=MAX_MIXED_BODY_PLAINTEXT).contains(&bytes.len())
        && std::str::from_utf8(bytes).is_ok_and(safe_xml_text)
}

fn scoped_locator(value: &str) -> bool {
    opaque_locator(value) && !value.starts_with('/')
}

fn validate_replacement_summary(value: &str) -> Result<()> {
    ensure!(
        !value.trim().is_empty()
            && value.len() <= MAX_SUMMARY
            && safe_xml_text(value)
            && !value.contains('\r'),
        "Invalid revised favorite note summary"
    );
    Ok(())
}

fn parse(xml: &str) -> Result<Document<'_>> {
    Ok(Document::parse_with_options(
        xml,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 4096,
            ..Default::default()
        },
    )?)
}

fn single<'a, 'input>(parent: Node<'a, 'input>, name: &str) -> Result<Option<Node<'a, 'input>>> {
    let mut values = parent.children().filter(|node| node.has_tag_name(name));
    let value = values.next();
    ensure!(
        values.next().is_none(),
        "Duplicate legacy favorite XML field"
    );
    Ok(value)
}

fn required<'a, 'input>(parent: Node<'a, 'input>, name: &str) -> Result<Node<'a, 'input>> {
    single(parent, name)?.ok_or_else(|| anyhow!("Missing legacy favorite XML field"))
}

fn scalar<'a>(node: Node<'a, '_>) -> Result<&'a str> {
    ensure!(
        node.attributes().len() == 0 && node.children().all(|child| child.is_text()),
        "Unsupported legacy favorite XML field"
    );
    node.text()
        .ok_or_else(|| anyhow!("Empty legacy favorite XML field"))
}

fn content_range(source: &str, node: Node<'_, '_>) -> Result<Range<usize>> {
    scalar(node)?;
    let range = node.range();
    let raw = &source[range.clone()];
    let open = raw
        .find('>')
        .ok_or_else(|| anyhow!("Invalid favorite XML boundary"))?
        + 1;
    let end = raw
        .rfind("</")
        .ok_or_else(|| anyhow!("Invalid favorite XML boundary"))?;
    ensure!(open <= end, "Invalid favorite XML boundary");
    Ok((range.start + open)..(range.start + end))
}

fn canonical_positive(value: &str) -> Result<u32> {
    let n: u32 = value.parse()?;
    ensure!(
        n > 0 && value == n.to_string(),
        "Invalid favorite revision scalar"
    );
    Ok(n)
}

fn decoded_md5(value: &str) -> Result<[u8; 16]> {
    let mut bytes = [0; 16];
    hex::decode_to_slice(value, &mut bytes)?;
    Ok(bytes)
}

fn validate_html_id(role: &str) -> Result<()> {
    let index = role
        .strip_prefix("WeNote_")
        .ok_or_else(|| anyhow!("Unsupported favorite media reference"))?;
    canonical_positive(index)?;
    Ok(())
}

fn has_any(row: Node<'_, '_>, names: &[&str]) -> bool {
    row.children()
        .any(|node| node.is_element() && names.contains(&node.tag_name().name()))
}

fn original_profile(row: Node<'_, '_>) -> Result<[&'static str; 3]> {
    match (has_any(row, &ORIGINAL), has_any(row, &CLASSIC_ORIGINAL)) {
        (true, false) => Ok(ORIGINAL),
        (false, true) => Ok(CLASSIC_ORIGINAL),
        _ => Err(anyhow!("Ambiguous favorite original declaration")),
    }
}

fn prior_resource(row: Node<'_, '_>, locator: &str, key: &str) -> Result<PriorResource> {
    let locator = scalar(required(row, locator)?)?;
    let key = Zeroizing::new(decoded_md5(scalar(required(row, key)?)?)?);
    ensure!(
        scoped_locator(locator) && *key != [0; 16],
        "Unscoped retained favorite resource"
    );
    Ok(PriorResource {
        locator: Zeroizing::new(locator.into()),
        key,
    })
}

fn scoped_authored_voice(row: Node<'_, '_>) -> Result<PriorResource> {
    let profile @ [locator, key, size] = original_profile(row)?;
    let mut fields = BTreeSet::new();
    ensure!(
        row.attributes().len() == 3
            && row.children().all(|node| {
                if node.is_element() {
                    let name = node.tag_name().name();
                    fields.insert(name)
                        && (profile.contains(&name)
                            || matches!(
                                name,
                                "datafmt"
                                    | "fullmd5"
                                    | "head256md5"
                                    | "datatitle"
                                    | "duration"
                                    | "cdn_encryver"
                            ))
                } else {
                    node.is_text()
                        && node.text().is_some_and(|text| {
                            text.bytes()
                                .all(|b| matches!(b, b' ' | b'\t' | b'\n' | b'\r'))
                        })
                }
            }),
        "Unsupported retained favorite recording metadata"
    );
    let format = scalar(required(row, "datafmt")?)?;
    let suffix = format.strip_prefix('.').unwrap_or(format);
    ensure!(
        suffix.eq_ignore_ascii_case("silk"),
        "Unsupported favorite recording format"
    );
    ensure!(
        (11..=MAX_RETAINED_VOICE).contains(&canonical_positive(scalar(required(row, size)?)?)?),
        "Favorite recording is outside the retainable size range"
    );
    decoded_md5(scalar(required(row, "fullmd5")?)?)?;
    if let Some(head) = single(row, "head256md5")? {
        decoded_md5(scalar(head)?)?;
    }
    if let Some(title) = single(row, "datatitle")? {
        let title = scalar(title)?;
        ensure!(
            title.len() <= 256 && safe_xml_text(title),
            "Invalid retained favorite recording title"
        );
    }
    if let Some(duration) = single(row, "duration")? {
        canonical_positive(scalar(duration)?)?;
    }
    if let Some(version) = single(row, "cdn_encryver")? {
        ensure!(
            scalar(version)? == "0",
            "Unsupported favorite recording encryption version"
        );
    }
    prior_resource(row, locator, key)
}

type VoiceTextSource<'a> = (&'a str, Shape, Vec<PriorResource>);

fn voice_text_source<'a>(prior: &'a Detail, owner: &str) -> Result<VoiceTextSource<'a>> {
    ensure!(
        (1..u32::MAX).contains(&prior.sequence),
        "Missing or exhausted favorite recording note sequence"
    );
    let (xml, shape) = parse_owned_shape(prior, owner, false, true)?;
    ensure!(
        shape.summary.is_some() && shape.old_size as usize <= MAX_MIXED_BODY_PLAINTEXT,
        "Unsupported retained favorite recording note body or summary"
    );
    let doc = parse(xml)?;
    let root = doc.root_element();
    let rows = required(root, "datalist")?;
    ensure!(
        root.descendants()
            .all(|node| (!node.has_tag_name("datalist") || node == rows)
                && (!node.has_tag_name("dataitem") || node.parent() == Some(rows))),
        "Ambiguous favorite recording row scope"
    );
    let mut known = Vec::<PriorResource>::new();
    let mut voices = Vec::<PriorResource>::new();
    for row in rows.children().filter(Node::is_element) {
        match row.attribute("datatype") {
            Some("3") => voices.push(scoped_authored_voice(row)?),
            Some("2" | "4" | "8") => {
                let [locator, key, _] = original_profile(row)?;
                known.push(prior_resource(row, locator, key)?);
                match (has_any(row, &THUMB), has_any(row, &CLASSIC_THUMB)) {
                    (true, false) => known.push(prior_resource(row, THUMB[0], THUMB[1])?),
                    (false, true) => {
                        known.push(prior_resource(row, CLASSIC_THUMB[0], CLASSIC_THUMB[1])?)
                    }
                    (false, false) => {}
                    _ => return Err(anyhow!("Ambiguous favorite thumbnail declaration")),
                }
            }
            _ => {}
        }
    }
    ensure!(
        !voices.is_empty(),
        "Favorite note has no supported recording to retain"
    );
    for voice in voices {
        ensure!(
            known
                .iter()
                .all(|other| !other.aliases(&voice.locator, &voice.key)),
            "Favorite recording aliases another body or attachment resource"
        );
        known.push(voice);
    }
    Ok((xml, shape, known))
}

fn scoped_pdf<'a>(row: Node<'a, '_>) -> Result<Zeroizing<String>> {
    ensure!(
        row.attributes().len() == 3
            && row.children().all(|node| {
                if node.is_element() {
                    let name = node.tag_name().name();
                    BODY_FIELDS.contains(&name)
                        || matches!(name, "datafmt" | "datatitle" | "cdn_encryver")
                } else {
                    node.is_text() && node.text().is_some_and(|text| text.trim().is_empty())
                }
            }),
        "Unsupported favorite PDF metadata"
    );
    ensure!(
        matches!(scalar(required(row, "datafmt")?)?, "pdf" | ".pdf")
            && valid_favorite_pdf_name(scalar(required(row, "datatitle")?)?),
        "Unsupported favorite PDF format or filename"
    );
    if let Some(version) = single(row, "cdn_encryver")? {
        ensure!(
            scalar(version)? == "0",
            "Unsupported favorite PDF encryption version"
        );
    }
    let locator = scalar(required(row, "cdn_dataurl")?)?;
    let key = Zeroizing::new(decoded_md5(scalar(required(row, "cdn_datakey")?)?)?);
    ensure!(
        scoped_locator(locator)
            && *key != [0; 16]
            && favorite_pdf_size(canonical_positive(scalar(required(row, "fullsize")?)?)? as usize),
        "Unscoped favorite PDF original"
    );
    decoded_md5(scalar(required(row, "fullmd5")?)?)?;
    decoded_md5(scalar(required(row, "head256md5")?)?)?;
    Ok(Zeroizing::new(locator.into()))
}

fn layout_locators(xml: &str, shape: &Shape) -> Result<Vec<Zeroizing<String>>> {
    let doc = parse(xml)?;
    let rows = required(doc.root_element(), "datalist")?;
    let mut result = vec![shape.old_locator.clone()];
    for asset in &shape.media {
        let OldAssetKind::Transfer(kind) = asset.kind else {
            continue;
        };
        if let Some(locator) = &asset.pdf_locator {
            result.push(locator.clone());
            continue;
        }
        let row = rows
            .children()
            .find(|node| node.is_element() && node.range() == asset.range)
            .ok_or_else(|| anyhow!("Missing favorite layout source asset"))?;
        let format = scalar(required(row, "datafmt")?)?;
        let format = format.strip_prefix('.').unwrap_or(format);
        ensure!(
            match kind {
                MixedNoteMediaKind::Image => matches!(format, "jpg" | "jpeg" | "png"),
                MixedNoteMediaKind::Video => format == "mp4",
                MixedNoteMediaKind::File => false,
            },
            "Unsupported favorite layout source format"
        );
        let locator = scalar(required(row, "cdn_dataurl")?)?;
        ensure!(
            scoped_locator(locator),
            "Unscoped original favorite attachment locator"
        );
        result.push(Zeroizing::new(locator.into()));
        if let Some(node) = single(row, "cdn_thumburl")? {
            let thumbnail = scalar(node)?;
            ensure!(
                scoped_locator(thumbnail),
                "Unscoped favorite preview locator"
            );
            result.push(Zeroizing::new(thumbnail.into()));
        }
    }
    Ok(result)
}

fn supported<'a>(prior: &'a Detail, owner: &str) -> Result<(&'a str, Shape)> {
    parse_owned_shape(prior, owner, false, false)
}

type TodoSource<'a> = (&'a str, Shape, Vec<Zeroizing<String>>);

fn todo_source<'a>(prior: &'a Detail, owner: &str) -> Result<TodoSource<'a>> {
    ensure!(
        (1..u32::MAX).contains(&prior.sequence),
        "Missing or exhausted favorite checkbox revision sequence"
    );
    let (xml, shape) = parse_owned_shape(prior, owner, true, false)?;
    ensure!(
        shape.old_size as usize <= MAX_MIXED_BODY_PLAINTEXT,
        "Favorite checkbox body exceeds replacement budget"
    );
    let locators = layout_locators(xml, &shape)?;
    Ok((xml, shape, locators))
}

fn link_structure_source<'a>(
    prior: &'a Detail,
    owner: &str,
) -> Result<(&'a str, Shape, Vec<Zeroizing<String>>)> {
    body_structure_source(prior, owner, false)
}

fn body_structure_source<'a>(
    prior: &'a Detail,
    owner: &str,
    allow_summaryless_body_only: bool,
) -> Result<(&'a str, Shape, Vec<Zeroizing<String>>)> {
    ensure!(
        (1..u32::MAX).contains(&prior.sequence),
        "Missing or exhausted favorite link revision sequence"
    );
    let (xml, shape) = parse_owned_shape(prior, owner, allow_summaryless_body_only, false)?;
    ensure!(
        shape.canonical_link_summary_order,
        "Unsupported favorite link summary layout"
    );
    let locators = layout_locators(xml, &shape)?;
    ensure!(
        locators
            .iter()
            .map(|locator| locator.as_str())
            .collect::<BTreeSet<_>>()
            .len()
            == locators.len(),
        "Favorite link source roles share a locator"
    );
    Ok((xml, shape, locators))
}

/// A summaryless body itself is sufficient only for the known divider
/// representation. This check is independent of the UI's claim.
fn canonical_divider_body(html: &[u8]) -> bool {
    if !valid_bridge_html(html) {
        return false;
    }
    let Ok(html) = std::str::from_utf8(html) else {
        return false;
    };
    let html = html.trim().trim_start_matches('\u{feff}').trim_start();
    const DOCTYPE: &str = "<!doctype html>";
    let html = if html
        .get(..DOCTYPE.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(DOCTYPE))
    {
        html[DOCTYPE.len()..].trim_start()
    } else {
        html
    };
    // Normalize known HTML void nodes for inspection only. An old bare
    // divider can be kept alongside a canonical one, but cannot alone
    // confer authority to remove the last supported content.
    let normalized = Zeroizing::new(
        html.replace("<meta charset=\"utf-8\">", "<meta charset=\"utf-8\"/>")
            .replace("<hr>", "<hr />"),
    );
    let is_dividers = |body: Node<'_, '_>, source: &str| {
        let mut dividers = 0;
        let mut canonical = 0;
        body.tag_name().namespace().is_none()
            && body.attributes().len() == 0
            && body.children().all(|child| {
                if child.is_text() {
                    return child.text().is_some_and(|v| v.trim().is_empty());
                }
                if child.has_tag_name("p")
                    && matches!(
                        source.get(child.range()),
                        Some("<p></p>" | "<p/>" | "<p><br/></p>")
                    )
                {
                    return true;
                }
                let raw = source.get(child.range());
                dividers += 1;
                canonical += usize::from(raw == Some("<hr/>"));
                child.is_element()
                    && child.has_tag_name("hr")
                    && child.tag_name().namespace().is_none()
                    && child.attributes().len() == 0
                    && !child.has_children()
                    && matches!(raw, Some("<hr/>" | "<hr />"))
            })
            && canonical > 0
            && (1..=MAX_LAYOUT_BLOCKS).contains(&dividers)
    };
    if let Ok(document) = parse(&normalized) {
        let root = document.root_element();
        if root.has_tag_name("body") {
            return is_dividers(root, &normalized);
        }
        if root.has_tag_name("html") {
            return root.tag_name().namespace().is_none()
                && root.children().all(|node| {
                    node.has_tag_name("head")
                        || node.has_tag_name("body")
                        || node.is_text() && node.text().is_some_and(|text| text.trim().is_empty())
                })
                && single(root, "head").is_ok()
                && required(root, "body").is_ok_and(|body| is_dividers(body, &normalized));
        }
    }
    let wrapped = Zeroizing::new(format!("<body>{}</body>", normalized.as_str()));
    parse(&wrapped).is_ok_and(|document| is_dividers(document.root_element(), &wrapped))
}

struct OwnedNoteRows<'a, 'input> {
    ids: BTreeSet<String>,
    body: Node<'a, 'input>,
    body_id: Range<usize>,
    summary: Option<(Node<'a, 'input>, Range<usize>)>,
    media: Vec<OldMedia>,
    datalist_count: Option<Range<usize>>,
    datalist_end: usize,
    canonical_link_summary_order: bool,
}

fn parse_owned_rows<'a, 'input>(
    xml: &str,
    root: Node<'a, 'input>,
    source_id: &str,
    mut canonical_link_summary_order: bool,
    retain_authored_voice: bool,
) -> Result<OwnedNoteRows<'a, 'input>> {
    let mut ids = BTreeSet::from([source_id.to_owned()]);
    let mut roles = BTreeSet::new();
    let mut body = None;
    let mut summary = None;
    let mut media = Vec::new();
    let datalist = required(root, "datalist")?;
    let mut row_count = 0;
    let mut location_count = 0;
    for row in datalist.children().filter(Node::is_element) {
        row_count += 1;
        ensure!(
            row_count <= MAX_ASSETS + 2 && row.has_tag_name("dataitem"),
            "Unsupported favorite attachment list"
        );
        let id = row
            .attribute_node("dataid")
            .filter(|attr| is_hex_id(attr.value()))
            .ok_or_else(|| anyhow!("Invalid legacy favorite datum ID"))?;
        let role = row
            .attribute("htmlid")
            .ok_or_else(|| anyhow!("Missing favorite HTML resource reference"))?;
        ensure!(
            ids.insert(id.value().to_owned()) && roles.insert(role),
            "Repeated favorite resource identity"
        );
        match (role, row.attribute("datatype")) {
            ("WeNoteHtmlFile", Some("8")) => {
                body = Some((row, id.range_value()));
                canonical_link_summary_order &= row_count == 1;
            }
            ("-1", Some("1")) => {
                summary = Some((row, id.range_value()));
                canonical_link_summary_order &= row_count == 2
                    && row.attributes().len() == 3
                    && row.children().all(|node| {
                        node.has_tag_name("datadesc")
                            || (node.is_text()
                                && node.text().is_some_and(|text| {
                                    text.bytes()
                                        .all(|byte| matches!(byte, b' ' | b'\t' | b'\r' | b'\n'))
                                }))
                    });
            }
            (_, Some("6")) => {
                validate_html_id(role)?;
                ensure!(
                    FavoriteNoteLocation::from_note_row(row, role, id.value()).is_some(),
                    "Unsupported legacy favorite location"
                );
                media.push(OldMedia {
                    html_id: role.to_owned(),
                    kind: OldAssetKind::Location,
                    range: row.range(),
                    pdf_locator: None,
                });
                location_count += 1;
            }
            (_, Some("3")) if retain_authored_voice => {
                validate_html_id(role)?;
                media.push(OldMedia {
                    html_id: role.to_owned(),
                    kind: OldAssetKind::RetainedVoice,
                    range: row.range(),
                    pdf_locator: None,
                });
            }
            (_, Some(kind @ ("2" | "4" | "8"))) => {
                validate_html_id(role)?;
                media.push(OldMedia {
                    html_id: role.to_owned(),
                    kind: OldAssetKind::Transfer(match kind {
                        "2" => MixedNoteMediaKind::Image,
                        "4" => MixedNoteMediaKind::Video,
                        "8" => MixedNoteMediaKind::File,
                        _ => unreachable!(),
                    }),
                    range: row.range(),
                    pdf_locator: (kind == "8").then(|| scoped_pdf(row)).transpose()?,
                });
            }
            _ => return Err(anyhow!("Unsupported favorite note attachment type")),
        }
    }
    ensure!(
        note_location_scope(root, datalist, location_count),
        "Ambiguous favorite note location scope"
    );
    canonical_link_summary_order &= root
        .descendants()
        .all(|node| !node.has_tag_name("dataitem") || node.parent() == Some(datalist));
    let datalist_count = if let Some(count) = datalist.attribute_node("count") {
        ensure!(
            count.value() == row_count.to_string(),
            "Favorite note attachment count mismatch"
        );
        Some(count.range_value())
    } else {
        None
    };
    let datalist_range = datalist.range();
    let datalist_end = datalist_range.start
        + xml[datalist_range]
            .rfind("</")
            .ok_or_else(|| anyhow!("Invalid favorite datalist boundary"))?;
    let (body, body_id) = body.ok_or_else(|| anyhow!("Missing favorite HTML resource"))?;
    ensure!(
        media.len() <= MAX_ASSETS,
        "Too many prior favorite attachments"
    );
    Ok(OwnedNoteRows {
        ids,
        body,
        body_id,
        summary,
        media,
        datalist_count,
        datalist_end,
        canonical_link_summary_order,
    })
}

fn parse_owned_shape<'a>(
    prior: &'a Detail,
    owner: &str,
    allow_summaryless_body_only: bool,
    retain_authored_voice: bool,
) -> Result<(&'a str, Shape)> {
    validate_note_owner(owner)?;
    ensure!(
        prior.id != 0 && !prior.deleted && (1..=MAX_XML).contains(&prior.content.len()),
        "Unsupported favorite note revision"
    );
    let xml = std::str::from_utf8(&prior.content)?;
    let doc = parse(xml)?;
    let root = doc.root_element();
    ensure!(
        root.has_tag_name("favitem")
            && root.attribute("type") == Some("18")
            && root.attribute("version").is_none()
            && root.descendants().filter(Node::is_element).all(|node| {
                node.tag_name().namespace().is_none()
                    && node.attributes().all(|attr| attr.namespace().is_none())
            }),
        "Unsupported legacy favorite note XML"
    );
    let version_node = required(root, "version")?;
    let version = canonical_positive(scalar(version_node)?)?;
    ensure!(version < u32::MAX, "Favorite edit version exhausted");
    let source = required(root, "source")?;
    let source_id = source
        .attribute("sourceid")
        .filter(|id| is_hex_id(id))
        .ok_or_else(|| anyhow!("Missing owned favorite source ID"))?;
    ensure!(
        source.attribute("sourcetype") == Some("6")
            && scalar(required(source, "fromusr")?)? == owner,
        "Favorite note is not owned by this account"
    );
    if let Some(to) = single(source, "tousr")? {
        ensure!(
            scalar(to)? == owner,
            "Favorite note has another source recipient"
        );
    }
    canonical_positive(scalar(required(source, "createtime")?)?)?;
    let device_node = single(root, "deviceid")?;
    let description_insert_at = device_node.map_or(source.range().start, |device| {
        device.range().start.min(source.range().start)
    });
    let device_value = device_node
        .map(|node| {
            let encoded = scalar(node)?;
            let raw = STANDARD.decode(encoded)?;
            ensure!(
                raw.len() == 16 && STANDARD.encode(&raw) == encoded,
                "Unsupported favorite device encoding"
            );
            content_range(xml, node)
        })
        .transpose()?;

    let OwnedNoteRows {
        ids,
        body,
        body_id,
        summary,
        media,
        datalist_count,
        datalist_end,
        mut canonical_link_summary_order,
    } = parse_owned_rows(
        xml,
        root,
        source_id,
        version_node.range().end <= description_insert_at,
        retain_authored_voice,
    )?;
    ensure!(
        body.children().filter(Node::is_element).all(|node| {
            let name = node.tag_name().name();
            BODY_FIELDS.contains(&name) || matches!(name, "datafmt" | "cdn_encryver")
        }),
        "Unsupported favorite note body metadata"
    );
    ensure!(
        matches!(scalar(required(body, "datafmt")?)?, "htm" | ".htm"),
        "Favorite note body is not legacy HTML"
    );
    if let Some(version) = single(body, "cdn_encryver")? {
        ensure!(
            scalar(version)? == "0",
            "Unsupported favorite note body encryption version"
        );
    }
    let old_locator = scalar(required(body, BODY_FIELDS[0])?)?;
    ensure!(
        scoped_locator(old_locator),
        "Favorite note body locator is not scoped storage"
    );
    let key = Zeroizing::new(decoded_md5(scalar(required(body, BODY_FIELDS[1])?)?)?);
    ensure!(*key != [0; 16], "Invalid favorite note body key");
    let old_size = canonical_positive(scalar(required(body, BODY_FIELDS[2])?)?)?;
    ensure!(
        old_size as usize <= 512 * 1024,
        "Favorite prior note body exceeds budget"
    );
    let old_md5 = decoded_md5(scalar(required(body, BODY_FIELDS[3])?)?)?;
    decoded_md5(scalar(required(body, BODY_FIELDS[4])?)?)?;
    let fields = BODY_FIELDS.map(|name| content_range(xml, required(body, name)?));
    let [a, b, c, d, e] = fields;
    let summary = match (single(root, "desc")?, summary) {
        (Some(description), Some((row, row_id))) => {
            let row_text = required(row, "datadesc")?;
            let text = scalar(description)?;
            ensure!(
                !text.trim().is_empty() && text == scalar(row_text)?,
                "Favorite note summary is ambiguous"
            );
            canonical_link_summary_order &= description.range().end <= description_insert_at;
            Some(SummaryShape {
                description: content_range(xml, description)?,
                row_text: content_range(xml, row_text)?,
                row_id,
                description_node: description.range(),
                row_node: row.range(),
            })
        }
        (None, None) if allow_summaryless_body_only || !media.is_empty() => None,
        _ => {
            return Err(anyhow!(
                "Favorite note has incomplete or missing content summary"
            ))
        }
    };
    Ok((
        xml,
        Shape {
            version,
            version_value: content_range(xml, version_node)?,
            device_value,
            device_insert_at: source.range().start,
            description_insert_at,
            summary_row_insert_at: body.range().end,
            summary,
            canonical_link_summary_order,
            body_id,
            body_fields: [a?, b?, c?, d?, e?],
            prior_ids: ids,
            media,
            datalist_count,
            datalist_end,
            old_locator: Zeroizing::new(old_locator.into()),
            old_size,
            old_md5,
        },
    ))
}

pub(super) fn same_update_xml(expected: &str, actual: &[u8]) -> bool {
    if !(1..=MAX_XML).contains(&expected.len()) || !(1..=MAX_XML).contains(&actual.len()) {
        return false;
    }
    let Some(actual) = std::str::from_utf8(actual)
        .ok()
        .and_then(|xml| parse(xml).ok())
    else {
        return false;
    };
    parse(expected).is_ok_and(|expected| same_xml(expected.root(), actual.root(), true))
}

// Exact semantic compare of the entire declaration. XML serialization may
// reformat structural whitespace or quote attributes without changing content.
fn same_xml<'a, 'b, 'c, 'd>(
    expected: Node<'a, 'b>,
    actual: Node<'c, 'd>,
    strict_space: bool,
) -> bool {
    let mut todo = vec![(expected, actual)];
    while let Some((left, right)) = todo.pop() {
        if left.node_type() != right.node_type() || left.tag_name() != right.tag_name() {
            return false;
        }
        if left.is_element() {
            if left.attributes().len() != right.attributes().len()
                || left.attributes().any(|a| {
                    !right.attributes().any(|b| {
                        b.namespace() == a.namespace()
                            && b.name() == a.name()
                            && b.value() == a.value()
                    })
                })
            {
                return false;
            }
            if strict_space
                && (left.namespaces().len() != right.namespaces().len()
                    || left
                        .namespaces()
                        .any(|a| !right.namespaces().any(|b| a == b)))
            {
                return false;
            }
        } else if left.text() != right.text() || left.pi() != right.pi() {
            return false;
        }
        let xml_space = |value: &str| {
            value
                .bytes()
                .all(|byte| matches!(byte, b' ' | b'\t' | b'\n' | b'\r'))
        };
        let structural = left.children().any(|node| node.is_element())
            && (!strict_space
                || (!left.ancestors().any(|ancestor| {
                    ancestor
                        .attribute(("http://www.w3.org/XML/1998/namespace", "space"))
                        .is_some_and(|value| value != "default")
                }) && [left, right].into_iter().all(|element| {
                    element
                        .children()
                        .all(|child| !child.is_text() || child.text().is_some_and(xml_space))
                })));
        let keep = |node: &Node<'_, '_>| {
            !structural
                || !node.is_text()
                || !node.text().is_some_and(|value| {
                    if strict_space {
                        xml_space(value)
                    } else {
                        value.trim().is_empty()
                    }
                })
        };
        let mut l = left.children().filter(keep);
        let mut r = right.children().filter(keep);
        loop {
            match (l.next(), r.next()) {
                (Some(l), Some(r)) => todo.push((l, r)),
                (None, None) => break,
                _ => return false,
            }
        }
    }
    true
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::safe_route::packet_test_route;
    use crate::{
        FavoriteStorageDocumentPacket, MixedNoteMediaFormat, MixedNoteOriginalUpload,
        MixedNoteThumbnailUpload,
    };
    use wechat_protocol::media::{pack_cdn, CdnFields};

    pub(crate) const NEW_BODY_ID: &str = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    pub(crate) const NEW_SUMMARY_ID: &str = "cccccccccccccccccccccccccccccccc";
    pub(crate) const NEW_HTML: &[u8] = b"<html><body><p>after &amp; reviewed</p><object data-type=\"2\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object></body></html>";
    const NEW_SUMMARY: &str = "after & reviewed";
    const MEDIA: &str = "<dataitem htmlid='WeNote_1' dataid='44444444444444444444444444444444' datatype='2'><datafmt>jpg</datafmt><cdn_dataurl>fixture.media</cdn_dataurl><!-- keep spacing and metadata --><unknown>pin&amp;same</unknown></dataitem>";
    const OLD_VIDEO: &str = "<dataitem datatype=\"4\" dataid=\"55555555555555555555555555555555\" htmlid=\"WeNote_4\"><datafmt>.mp4</datafmt> <cdn_dataurl>fixture.video</cdn_dataurl><cdn_thumburl>fixture.preview</cdn_thumburl><duration>733</duration></dataitem>";
    const OLD_REMOVE: &str = "<dataitem datatype='2' dataid='99999999999999999999999999999999' htmlid='WeNote_9'><datafmt>png</datafmt><cdn_dataurl>fixture.removed</cdn_dataurl></dataitem>";
    const NEW_ASSET_ID: &str = "dddddddddddddddddddddddddddddddd";
    const LAYOUT_HTML: &[u8] = b"<html><body><p>before &amp; note</p><object data-type=\"4\" id=\"WeNote_4\" name=\"WeNote_4\" class=\"item item-\"></object><object data-type=\"2\" id=\"WeNote_8\" name=\"WeNote_8\" class=\"item item-\"></object><object data-type=\"2\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object></body></html>";
    const EMPTY_LAYOUT_HTML: &[u8] = b"<html><body><p>before &amp; note</p></body></html>";
    const TWO_ADDITIONS_HTML: &[u8] = b"<html><body><p>before &amp; note</p><object data-type=\"2\" id=\"WeNote_8\" name=\"WeNote_8\" class=\"item item-\"></object><object data-type=\"4\" id=\"WeNote_2\" name=\"WeNote_2\" class=\"item item-\"></object></body></html>";
    const PURE_LAYOUT_HTML: &[u8] = b"<html><body><object data-type=\"4\" id=\"WeNote_4\" name=\"WeNote_4\" class=\"item item-\"></object><object data-type=\"2\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object></body></html>";
    const PURE_FORBIDDEN_SUMMARY_ROW: &str = "<dataitem datatype='1' dataid='33333333333333333333333333333333' htmlid='-1'><datadesc>before &#38; note</datadesc></dataitem>";
    const OLD_LOCATION: &str = concat!(
        "<dataitem htmlid='WeNote_6' dataid='66666666666666666666666666666666' datatype='6'>\n",
        "<datatitle>旧 &amp; 地点</datatitle> <locitem><lng>+103.8200</lng><lat>-0.0000</lat>",
        "<scale>1.50e1</scale><label>原样 &#38; 字段</label><poiid>opaque-native-id</poiid></locitem> </dataitem>"
    );
    const LOCATION_PRIOR_HTML: &[u8] = b"<html><body><object data-type=\"6\" id=\"WeNote_6\" name=\"WeNote_6\" class=\"item item-\"></object></body></html>";
    const LOCATION_LAYOUT_HTML: &[u8] = b"<html><body><object data-type=\"6\" id=\"WeNote_8\" name=\"WeNote_8\" class=\"item item-\"></object><object data-type=\"6\" id=\"WeNote_6\" name=\"WeNote_6\" class=\"item item-\"></object></body></html>";
    const LOCATION_REPLACED_HTML: &[u8] = b"<html><body><object data-type=\"6\" id=\"WeNote_8\" name=\"WeNote_8\" class=\"item item-\"></object></body></html>";
    const LOCATION_MIXED_HTML: &[u8] = b"<html><body><object data-type=\"6\" id=\"WeNote_8\" name=\"WeNote_8\" class=\"item item-\"></object><object data-type=\"6\" id=\"WeNote_6\" name=\"WeNote_6\" class=\"item item-\"></object><object data-type=\"2\" id=\"WeNote_2\" name=\"WeNote_2\" class=\"item item-\"></object></body></html>";
    const OLD_PDF: &str = concat!(
        "<dataitem htmlid='WeNote_6' dataid='66666666666666666666666666666666' datatype='8'>\n",
        "<datatitle>季度 &amp; 税单.PDF</datatitle><datafmt>.pdf</datafmt><cdn_encryver>0</cdn_encryver>",
        "<cdn_dataurl>fixture.pdf-old</cdn_dataurl><cdn_datakey>7b7b7b7b7b7b7b7b7b7b7b7b7b7b7b7b</cdn_datakey>",
        "<fullsize>256</fullsize><fullmd5>13131313131313131313131313131313</fullmd5>",
        "<head256md5>14141414141414141414141414141414</head256md5> </dataitem>"
    );
    const PDF_LAYOUT_HTML: &[u8] = b"<html><body><object data-type=\"8\" id=\"WeNote_8\" name=\"WeNote_8\" class=\"item item-\"></object><object data-type=\"8\" id=\"WeNote_6\" name=\"WeNote_6\" class=\"item item-\"></object></body></html>";
    const PDF_ONLY_NEW_HTML: &[u8] = b"<html><body><object data-type=\"8\" id=\"WeNote_8\" name=\"WeNote_8\" class=\"item item-\"></object></body></html>";
    const PDF_TEXT_HTML: &[u8] = b"<html><body><p>after &amp; reviewed</p><object data-type=\"8\" id=\"WeNote_6\" name=\"WeNote_6\" class=\"item item-\"></object></body></html>";

    pub(crate) fn prior(owner: &str, device_xml: &str) -> Detail {
        Detail {
            id: 42, sequence: 408, updated: 1_700_000_021, deleted: false,
            content: format!(concat!(
                "<favitem type='18'><ctrlflag>127</ctrlflag>\n <version >7</version><title>not changed</title>",
                "<desc>before &amp; note</desc>{device_xml}",
                "<source sourcetype='6' sourceid='11111111111111111111111111111111'>",
                "<fromusr>{owner}</fromusr><createtime>1700000000</createtime></source>",
                "<datalist count='3'>\n<dataitem datatype='8' dataid='22222222222222222222222222222222' htmlid='WeNoteHtmlFile'>",
                "<datafmt>.htm</datafmt><cdn_dataurl>fixture.old</cdn_dataurl><cdn_datakey>01010101010101010101010101010101</cdn_datakey>",
                "<fullsize>148</fullsize><fullmd5>12121212121212121212121212121212</fullmd5><head256md5>13131313131313131313131313131313</head256md5></dataitem>",
                "<dataitem datatype='1' dataid='33333333333333333333333333333333' htmlid='-1'><datadesc>before &amp; note</datadesc></dataitem>\n",
                "{media}</datalist><taglist><tag>preserve &amp; exactly</tag></taglist></favitem>"
            ), device_xml=device_xml, owner=escape(owner),media=MEDIA).into_bytes(),
        }
    }

    fn prepare(prior: &Detail, owner: &str) -> FavoriteNoteRevision {
        FavoriteNoteRevision::prepare(
            prior,
            owner,
            NEW_HTML,
            NEW_SUMMARY,
            NEW_BODY_ID,
            NEW_SUMMARY_ID,
        )
        .unwrap()
    }

    pub(crate) fn plan(prior: &Detail, owner: &str) -> FavoriteNoteReplacement {
        prepare(prior, owner)
            .bind(body_upload(NEW_HTML, "fixture.new"))
            .unwrap()
    }

    fn body_upload(html: &[u8], locator: &str) -> NoteDocumentUpload {
        let route = packet_test_route(10001, 8);
        let packet =
            FavoriteStorageDocumentPacket::prepare_safe_revision_html(html, 17, &route).unwrap();
        let ack: CdnFields = [
            ("ver".into(), b"0".to_vec()),
            ("retcode".into(), b"0".to_vec()),
            ("seq".into(), b"17".to_vec()),
            ("fileid".into(), locator.as_bytes().to_vec()),
        ]
        .into_iter()
        .collect();
        packet.accept_reply(8, &pack_cdn(&ack).unwrap()).unwrap()
    }

    pub(crate) const RETAINED_VOICE: &str = concat!(
        "<dataitem htmlid='WeNote_3' dataid='77777777777777777777777777777777' datatype='3'>\n",
        "<datatitle>录音 &#x26; 备忘</datatitle> <datafmt>.SILK</datafmt><cdn_encryver>0</cdn_encryver><duration>340</duration>",
        "<cdn_dataurl>fixture.old-voice</cdn_dataurl><cdn_datakey>5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a</cdn_datakey>",
        "<fullsize>121</fullsize><fullmd5>aa12aa12aa12aa12aa12aa12aa12aa12</fullmd5>\n</dataitem>"
    );
    const VOICE_REVISED: &[u8] = concat!(
        "<html><body><p>after &amp; reviewed</p>",
        "<object data-type=\"3\" id=\"WeNote_3\" name=\"WeNote_3\" class=\"item item-\"></object>",
        "</body></html>"
    )
    .as_bytes();
    const VOICE_OWNER: &str = "fixture-voice-owner";
    const VOICE_KEY: &str = "5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a";

    #[allow(dead_code)]
    pub(crate) fn retained_voice_account_prior(owner: &str) -> Detail {
        let mut detail = prior(owner, "");
        detail.content = std::str::from_utf8(&detail.content)
            .unwrap()
            .replace(MEDIA, RETAINED_VOICE)
            .into_bytes();
        detail
    }

    #[allow(dead_code)]
    pub(crate) fn retained_voice_account_plan(
        prior: &Detail,
        owner: &str,
    ) -> FavoriteNoteReplacement {
        FavoriteNoteRevision::prepare_text_preserving_voice(
            prior,
            owner,
            VOICE_REVISED,
            NEW_SUMMARY,
            NEW_BODY_ID,
            NEW_SUMMARY_ID,
        )
        .unwrap()
        .bind(body_upload(VOICE_REVISED, "fixture.new-document"))
        .unwrap()
    }

    fn retained_voice_prior(rows: &str, count: u8) -> Detail {
        let mut detail = prior(VOICE_OWNER, "");
        detail.content = std::str::from_utf8(&detail.content)
            .unwrap()
            .replace(MEDIA, rows)
            .replace("count='3'", &format!("count='{count}'"))
            .into_bytes();
        detail
    }

    fn prepare_retained_voice(prior: &Detail) -> Result<FavoriteNoteRevision> {
        FavoriteNoteRevision::prepare_text_preserving_voice(
            prior,
            VOICE_OWNER,
            VOICE_REVISED,
            NEW_SUMMARY,
            NEW_BODY_ID,
            NEW_SUMMARY_ID,
        )
    }

    #[test]
    fn retained_voice_text_edit_preserves_exact_row_and_requires_newer_same_item() {
        let legacy = RETAINED_VOICE
            .replace("cdn_dataurl", "cdndataurl")
            .replace("cdn_datakey", "cdndatakey")
            .replace("fullsize", "datasize");
        for row in [RETAINED_VOICE, &legacy] {
            let prior = retained_voice_prior(row, 3);
            assert!(FavoriteNoteRevision::can_replace_text_preserving_voice(
                &prior,
                VOICE_OWNER
            ));
            assert!(!FavoriteNoteRevision::can_replace_text_preserving_voice(
                &prior,
                "different-owner"
            ));
            assert!(!FavoriteNoteRevision::can_edit(&prior, VOICE_OWNER));
            assert!(!FavoriteNoteRevision::can_edit_layout(&prior, VOICE_OWNER));
            assert!(!FavoriteNoteRevision::can_toggle_todos(&prior, VOICE_OWNER));
            assert!(!FavoriteNoteRevision::can_structure_links(
                &prior,
                VOICE_OWNER
            ));
            assert!(!FavoriteNoteRevision::can_structure_paragraphs(
                &prior,
                VOICE_OWNER
            ));
            assert!(!FavoriteNoteRevision::can_structure_blocks(
                &prior,
                VOICE_OWNER
            ));
            let replacement = prepare_retained_voice(&prior)
                .unwrap()
                .bind(body_upload(VOICE_REVISED, "fixture.new-document"))
                .unwrap();
            let device = [8; 16];
            let outgoing = replacement.revised_xml(VOICE_OWNER, &device).unwrap();
            assert!(outgoing.contains(row));
            assert!(outgoing.contains("<tag>preserve &amp; exactly</tag>"));
            assert!(outgoing.contains("<version >8</version>"));
            let fields =
                p::decode(&replacement.encode(&[], VOICE_OWNER, &device).unwrap()).unwrap();
            assert_eq!(p::scalar(&fields, 2).unwrap(), u64::from(prior.id));
            let mut confirmed = Detail {
                id: prior.id,
                sequence: prior.sequence + 1,
                updated: prior.updated,
                deleted: false,
                content: outgoing.as_bytes().to_vec(),
            };
            assert!(replacement.matches_readback(&confirmed, VOICE_OWNER, &device));
            confirmed.sequence = prior.sequence;
            assert!(!replacement.matches_readback(&confirmed, VOICE_OWNER, &device));
            confirmed.sequence += 1;
            confirmed.id += 1;
            assert!(!replacement.matches_readback(&confirmed, VOICE_OWNER, &device));
            confirmed.id = prior.id;
            confirmed.content = outgoing
                .replace("fixture.old-voice", "fixture.other-voice")
                .into_bytes();
            assert!(!replacement.matches_readback(&confirmed, VOICE_OWNER, &device));
        }
    }

    #[test]
    fn retained_voice_text_edit_rejects_other_profiles_and_resource_aliases() {
        let visual = MEDIA.replace("<datafmt>jpg</datafmt>", concat!(
            "<datafmt>jpg</datafmt><cdn_datakey>6e6e6e6e6e6e6e6e6e6e6e6e6e6e6e6e</cdn_datakey>",
            "<cdn_thumburl>fixture.thumb</cdn_thumburl><cdn_thumbkey>7b7b7b7b7b7b7b7b7b7b7b7b7b7b7b7b</cdn_thumbkey>"
        ));
        let valid = retained_voice_prior(&format!("{RETAINED_VOICE}{visual}"), 4);
        assert!(prepare_retained_voice(&valid).is_ok());
        for bad in [
            RETAINED_VOICE.replace("datatype='3'", "datatype='20'"),
            RETAINED_VOICE.replace(".SILK", ".speex"),
            RETAINED_VOICE.replace(".SILK", ".wav"),
            RETAINED_VOICE.replace("WeNote_3", "WeNote_0"),
            RETAINED_VOICE.replace(
                "77777777777777777777777777777777",
                "22222222222222222222222222222222",
            ),
            RETAINED_VOICE.replace("fixture.old-voice", "fixture.old"),
            RETAINED_VOICE.replace(VOICE_KEY, "01010101010101010101010101010101"),
            RETAINED_VOICE.replace(VOICE_KEY, "00000000000000000000000000000000"),
            RETAINED_VOICE.replace("fixture.old-voice", "https://example.invalid/voice"),
            RETAINED_VOICE.replace("121", "10"),
            RETAINED_VOICE.replace("121", "2097153"),
            RETAINED_VOICE.replace("<fullsize>121</fullsize>", "<datasize>121</datasize>"),
            RETAINED_VOICE.replace(
                "<fullsize>121</fullsize>",
                "<fullsize>121</fullsize><datasize>121</datasize>",
            ),
            RETAINED_VOICE.replace("<cdn_encryver>0", "<cdn_encryver>1"),
            RETAINED_VOICE.replace(
                "</dataitem>",
                "<cdn_thumburl>unsupported</cdn_thumburl></dataitem>",
            ),
            RETAINED_VOICE.replace("<fullmd5>", "<fullmd5 xmlns='urn:alternate'>"),
        ] {
            assert!(
                prepare_retained_voice(&retained_voice_prior(&bad, 3)).is_err(),
                "{bad}"
            );
        }
        for alias in [
            RETAINED_VOICE.replace("fixture.old-voice", "fixture.media"),
            RETAINED_VOICE.replace("fixture.old-voice", "fixture.thumb"),
            RETAINED_VOICE.replace(VOICE_KEY, "6E6E6E6E6E6E6E6E6E6E6E6E6E6E6E6E"),
            RETAINED_VOICE.replace(VOICE_KEY, "7b7b7b7b7b7b7b7b7b7b7b7b7b7b7b7b"),
            RETAINED_VOICE.replace("WeNote_3", "WeNote_1"),
        ] {
            assert!(
                prepare_retained_voice(&retained_voice_prior(&format!("{alias}{visual}"), 4))
                    .is_err(),
                "{alias}"
            );
        }
        let duplicate_voice = RETAINED_VOICE
            .replace("WeNote_3", "WeNote_4")
            .replace(
                "77777777777777777777777777777777",
                "88888888888888888888888888888888",
            )
            .replace("fixture.old-voice", "fixture.other-voice");
        assert!(prepare_retained_voice(&retained_voice_prior(
            &format!("{RETAINED_VOICE}{duplicate_voice}"),
            4
        ))
        .is_err());
        let mut saturated = valid;
        saturated.sequence = u32::MAX;
        assert!(prepare_retained_voice(&saturated).is_err());
    }

    #[test]
    fn retained_voice_text_edit_rejects_reused_transfer_identity() {
        let upload = body_upload(VOICE_REVISED, "fixture.other-locator");
        let recorded_key = hex::encode(upload.revision_fields().unwrap().aes_key);
        let aliased = RETAINED_VOICE.replace(VOICE_KEY, &recorded_key);
        assert!(prepare_retained_voice(&retained_voice_prior(&aliased, 3))
            .unwrap()
            .bind(upload)
            .is_err());
        let replay = body_upload(VOICE_REVISED, "fixture.old-voice");
        assert!(
            prepare_retained_voice(&retained_voice_prior(RETAINED_VOICE, 3))
                .unwrap()
                .bind(replay)
                .is_err()
        );
    }

    #[test]
    fn favorites_inline_link_revision_reuses_text_replace_and_keeps_unaffected_metadata() {
        let owner = "owner-fixture";
        let device = [16; 16];
        let old_html = concat!(
            "<html><head><title>body title</title></head><body>",
            "<p>Read <a href=\"https://old.example.invalid/?x=1&amp;y=2\">old &amp; label</a></p>",
            "<object data-type=\"2\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object>",
            "</body></html>"
        );
        let prior = prior(owner, "");
        let xml = std::str::from_utf8(&prior.content)
            .unwrap()
            .replace("before &amp; note", "Read old &amp; label")
            .replace(
                "<desc>Read old &amp; label</desc>",
                "<desc>Read old &#38; label</desc>",
            )
            .replace(
                "<datadesc>Read old &amp; label</datadesc>",
                "<datadesc>Read old &#x26; label</datadesc>",
            )
            .replace("<fullsize>148", &format!("<fullsize>{}", old_html.len()))
            .replace(
                "12121212121212121212121212121212",
                &hex::encode(crypto::md5_array(old_html.as_bytes())),
            )
            .replace(
                "13131313131313131313131313131313",
                &hex::encode(head256(old_html.as_bytes())),
            );
        let prior = Detail {
            content: xml.into_bytes(),
            ..prior
        };
        assert!(FavoriteNoteRevision::can_edit(&prior, owner));
        let relinked = old_html.replace(
            "https://old.example.invalid/?x=1&amp;y=2",
            "https://new.example.invalid/another?x=1&amp;y=3",
        );
        let relabeled = relinked.replace("old &amp; label", "revised &amp; label");
        for (body, summary, description, row_summary) in [
            (
                relinked,
                None,
                "Read old &#38; label",
                "Read old &#x26; label",
            ),
            (
                relabeled,
                Some("Read revised & label"),
                "Read revised &amp; label",
                "Read revised &amp; label",
            ),
        ] {
            let prepare = |body_id: &str, summary_id: &str| {
                if let Some(summary) = summary {
                    FavoriteNoteRevision::prepare(
                        &prior,
                        owner,
                        body.as_bytes(),
                        summary,
                        body_id,
                        summary_id,
                    )
                } else {
                    FavoriteNoteRevision::prepare_link_address(
                        &prior,
                        owner,
                        body.as_bytes(),
                        body_id,
                        summary_id,
                    )
                }
            };
            assert!(prepare("22222222222222222222222222222222", NEW_SUMMARY_ID).is_err());
            assert!(prepare(NEW_BODY_ID, "33333333333333333333333333333333").is_err());
            assert!(prepare(NEW_BODY_ID, NEW_SUMMARY_ID)
                .unwrap()
                .bind(body_upload(old_html.as_bytes(), "fixture.link-body"))
                .is_err());
            let replace = prepare(NEW_BODY_ID, NEW_SUMMARY_ID)
                .unwrap()
                .bind(body_upload(body.as_bytes(), "fixture.link-body"))
                .unwrap();
            assert_eq!(replace.id(), prior.id);
            assert!(replace.matches_prior(&prior));
            assert!(!replace.matches_prior(&Detail {
                sequence: prior.sequence + 1,
                ..copy_detail(&prior)
            }));
            let xml = replace.revised_xml(owner, &device).unwrap();
            for exact in [
                "<version >8</version>",
                "<title>not changed</title>",
                "<source sourcetype='6' sourceid='11111111111111111111111111111111'><fromusr>owner-fixture</fromusr><createtime>1700000000</createtime></source>",
                "<taglist><tag>preserve &amp; exactly</tag></taglist>",
                MEDIA,
            ] {
                assert!(xml.contains(exact), "{exact}");
            }
            assert!(xml.contains(&format!("<desc>{description}</desc>")));
            assert!(xml.contains(&format!("<datadesc>{row_summary}</datadesc>")));
            assert!(xml.contains(NEW_BODY_ID) && xml.contains(NEW_SUMMARY_ID));
            assert!(!xml.contains("example.invalid"));
            assert!(!xml.contains("weburlitem"));
            assert!(!xml.contains("datatype=\"5\""));
            let request = p::decode(&replace.encode(b"BASE", owner, &device).unwrap()).unwrap();
            assert_eq!(p::scalar(&request, 2).unwrap(), u64::from(prior.id));
            assert_eq!(p::data(&request, 7).unwrap(), xml.as_bytes());
            let readback = |raw: String| Detail {
                content: raw.into_bytes(),
                sequence: prior.sequence + 1,
                ..copy_detail(&prior)
            };
            assert!(replace.matches_readback(&readback(xml.to_string()), owner, &device));
            assert!(!replace.matches_readback(&prior, owner, &device));
            assert!(!replace.matches_readback(
                &readback(xml.replace("fixture.link-body", "fixture.previous")),
                owner,
                &device
            ));
        }
    }

    const LINK_STRUCTURE_MEDIA_HTML: &[u8] = b"<html><body><object data-type=\"2\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object></body></html>";
    const LINK_STRUCTURE_LINK_HTML: &[u8] = b"<html><body><object data-type=\"2\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object><p><a href=\"https://example.invalid/ref?a=1&amp;b=2\">before &amp; note</a></p></body></html>";

    fn link_structure_fixture(owner: &str, summaryless: bool, device_xml: &str) -> Detail {
        let detail = prior(owner, device_xml);
        let html = if summaryless {
            LINK_STRUCTURE_MEDIA_HTML
        } else {
            LINK_STRUCTURE_LINK_HTML
        };
        let mut xml = std::str::from_utf8(&detail.content)
            .unwrap()
            .replace("<fullsize>148", &format!("<fullsize>{}", html.len()))
            .replace(
                "12121212121212121212121212121212",
                &hex::encode(crypto::md5_array(html)),
            )
            .replace(
                "13131313131313131313131313131313",
                &hex::encode(head256(html)),
            );
        if summaryless {
            xml = xml
                .replace("before &amp; note", "before &#38; note")
                .replace("<desc>before &#38; note</desc>", "")
                .replace(PURE_FORBIDDEN_SUMMARY_ROW, "")
                .replace("count='3'", "count='2'");
        }
        Detail {
            content: xml.into_bytes(),
            ..detail
        }
    }

    #[test]
    fn favorites_link_structure_adds_and_removes_only_canonical_summary_with_retained_media() {
        let owner = "owner-fixture";
        let device = [16; 16];
        let recorded_device = format!("<deviceid>{}</deviceid>", STANDARD.encode([2; 16]));
        for old_device in ["", recorded_device.as_str()] {
            for (was_summaryless, html, summary, next_count) in [
                (true, LINK_STRUCTURE_LINK_HTML, "before & note", "3"),
                (false, LINK_STRUCTURE_MEDIA_HTML, "", "2"),
            ] {
                let prior = link_structure_fixture(owner, was_summaryless, old_device);
                let prepare = || {
                    FavoriteNoteRevision::prepare_link_structure(
                        &prior,
                        owner,
                        html,
                        summary,
                        NEW_BODY_ID,
                        if summary.is_empty() {
                            ""
                        } else {
                            NEW_SUMMARY_ID
                        },
                    )
                };
                assert!(FavoriteNoteRevision::can_structure_links(&prior, owner));
                assert!(prepare()
                    .unwrap()
                    .bind(body_upload(html, "fixture.media"))
                    .is_err());
                let plan = prepare()
                    .unwrap()
                    .bind(body_upload(html, "fixture.link-layout"))
                    .unwrap();
                assert_eq!(plan.id(), prior.id);
                assert!(plan.matches_prior(&prior));
                assert!(!plan.matches_prior(&Detail {
                    sequence: prior.sequence + 1,
                    ..copy_detail(&prior)
                }));
                let xml = plan.revised_xml(owner, &device).unwrap();
                assert!(xml.contains("<version >8</version>"));
                assert!(xml.contains("<title>not changed</title>"));
                assert!(xml.contains(&format!("<datalist count='{next_count}'>")));
                assert!(xml.contains(MEDIA));
                assert!(xml.contains("<taglist><tag>preserve &amp; exactly</tag></taglist>"));
                if was_summaryless {
                    assert!(xml.contains("<desc>before &amp; note</desc><deviceid>"));
                    let summary = format!("<dataitem datatype=\"1\" dataid=\"{NEW_SUMMARY_ID}\" htmlid=\"-1\"><datadesc>before &amp; note</datadesc></dataitem>");
                    let body_end = xml.find("</dataitem>").unwrap() + "</dataitem>".len();
                    assert!(xml[body_end..].starts_with(&summary));
                } else {
                    assert!(!xml.contains("<desc>") && !xml.contains("htmlid='-1'"));
                    assert!(!xml.contains("33333333333333333333333333333333"));
                }
                assert!(!xml.contains("example.invalid"));
                let confirmed = Detail {
                    sequence: prior.sequence + 1,
                    content: xml.as_bytes().to_vec(),
                    ..copy_detail(&prior)
                };
                assert!(plan.matches_readback(&confirmed, owner, &device));
                assert!(!plan.matches_readback(
                    &Detail {
                        sequence: prior.sequence,
                        ..copy_detail(&confirmed)
                    },
                    owner,
                    &device
                ));
                assert!(!plan.matches_readback(
                    &Detail {
                        id: prior.id + 1,
                        ..copy_detail(&confirmed)
                    },
                    owner,
                    &device
                ));
                let wrong = Detail {
                    content: xml
                        .replace("fixture.media", "fixture.replaced")
                        .into_bytes(),
                    ..confirmed
                };
                assert!(!plan.matches_readback(&wrong, owner, &device));
            }
        }
    }

    #[test]
    fn favorites_link_structure_retains_rich_todo_and_media_in_same_item() {
        const TODO: &str = "<wn-todo checked=\"1\">Keep &amp; check</wn-todo>";
        const IMAGE: &str = "<object data-type=\"2\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object>";
        const OLD_LINK: &str = "<p><a href=\"https://old.example.invalid/\">Old &amp; link</a></p>";
        const NEW_LINK: &str =
            "<p><a href=\"https://new.example.invalid/?a=1&amp;b=2\">New &amp; link</a></p>";
        let owner = "owner-fixture";
        let device = [16; 16];
        let old_body = format!("<html><body>{OLD_LINK}{TODO}<hr/>{IMAGE}</body></html>");
        let new_body = format!("<html><body>{TODO}<hr/>{IMAGE}{NEW_LINK}</body></html>");
        let mut prior = prior(owner, "");
        prior.content = std::str::from_utf8(&prior.content)
            .unwrap()
            .replace("before &amp; note", "Old &amp; link\nKeep &amp; check")
            .replace("<fullsize>148", &format!("<fullsize>{}", old_body.len()))
            .replace(
                "12121212121212121212121212121212",
                &hex::encode(crypto::md5_array(old_body.as_bytes())),
            )
            .replace(
                "13131313131313131313131313131313",
                &hex::encode(head256(old_body.as_bytes())),
            )
            .into_bytes();
        assert!(FavoriteNoteRevision::can_structure_links(&prior, owner));
        assert!(!FavoriteNoteRevision::can_structure_links(
            &Detail {
                sequence: u32::MAX,
                ..copy_detail(&prior)
            },
            owner,
        ));
        let revised_summary = "Keep & check\nNew & link";
        let prepare = || {
            FavoriteNoteRevision::prepare_link_structure(
                &prior,
                owner,
                new_body.as_bytes(),
                revised_summary,
                NEW_BODY_ID,
                NEW_SUMMARY_ID,
            )
        };
        assert!(prepare()
            .unwrap()
            .bind(body_upload(old_body.as_bytes(), "fixture.old-body-again"))
            .is_err());
        let plan = prepare()
            .unwrap()
            .bind(body_upload(new_body.as_bytes(), "fixture.current-body"))
            .unwrap();
        assert!(plan.matches_prior(&prior));
        let request = p::decode(&plan.encode(b"fixture-base", owner, &device).unwrap()).unwrap();
        assert_eq!(p::scalar(&request, 2).unwrap(), u64::from(prior.id));
        let reply = std::str::from_utf8(p::data(&request, 7).unwrap()).unwrap();
        assert_eq!(reply.matches(MEDIA).count(), 1);
        assert!(reply.contains("<datalist count='3'>"));
        assert!(reply.contains("<title>not changed</title>"));
        assert!(reply.contains("<desc>Keep &amp; check\nNew &amp; link</desc>"));
        assert!(reply.contains("<datadesc>Keep &amp; check\nNew &amp; link</datadesc>"));
        assert!(reply.contains(&hex::encode(crypto::md5_array(new_body.as_bytes()))));
        assert!(reply.contains(NEW_BODY_ID) && reply.contains(NEW_SUMMARY_ID));
        assert!(!reply.contains("example.invalid") && !reply.contains("Old &amp; link"));
        let readback = Detail {
            sequence: prior.sequence + 1,
            content: reply.as_bytes().to_vec(),
            ..copy_detail(&prior)
        };
        assert!(plan.matches_readback(&readback, owner, &device));
        for wrong in [
            Detail {
                sequence: prior.sequence,
                ..copy_detail(&readback)
            },
            Detail {
                id: prior.id + 1,
                ..copy_detail(&readback)
            },
            Detail {
                content: reply.replace("Keep &amp; check\n", "").into_bytes(),
                ..copy_detail(&readback)
            },
            Detail {
                content: reply.replace(MEDIA, "").into_bytes(),
                ..copy_detail(&readback)
            },
        ] {
            assert!(!plan.matches_readback(&wrong, owner, &device));
        }
    }

    #[test]
    fn favorites_note_paragraph_revision_preserves_title_media_and_other_item_state() {
        let owner = "owner-fixture";
        let device = [16; 16];
        let prior = link_structure_fixture(owner, true, "");
        let revision = || {
            FavoriteNoteRevision::prepare_paragraph_structure(
                &prior,
                owner,
                NEW_HTML,
                NEW_SUMMARY,
                NEW_BODY_ID,
                NEW_SUMMARY_ID,
            )
        };
        assert!(FavoriteNoteRevision::can_structure_paragraphs(
            &prior, owner
        ));
        assert!(!FavoriteNoteRevision::can_structure_paragraphs(
            &prior,
            "other-owner"
        ));
        assert!(revision()
            .unwrap()
            .bind(body_upload(NEW_HTML, "fixture.media"))
            .is_err());
        let edit = revision()
            .unwrap()
            .bind(body_upload(NEW_HTML, "fixture.paragraph"))
            .unwrap();
        assert_eq!(edit.id(), prior.id);
        let xml = edit.revised_xml(owner, &device).unwrap();
        assert!(xml.contains("<version >8</version>"));
        assert!(xml.contains("<desc>after &amp; reviewed</desc>"));
        assert!(xml.contains("<title>not changed</title>"));
        assert!(xml.contains(MEDIA));
        assert!(xml.contains("<taglist><tag>preserve &amp; exactly</tag></taglist>"));
        let verified = Detail {
            sequence: prior.sequence + 1,
            content: xml.as_bytes().to_vec(),
            ..copy_detail(&prior)
        };
        assert!(edit.matches_readback(&verified, owner, &device));
        assert!(!edit.matches_readback(
            &Detail {
                content: xml.replace("not changed", "unexpected title").into_bytes(),
                ..copy_detail(&verified)
            },
            owner,
            &device
        ));
        assert!(!edit.matches_readback(
            &Detail {
                sequence: prior.sequence,
                ..verified
            },
            owner,
            &device
        ));
    }

    #[test]
    fn favorites_note_block_revision_preserves_summary_or_removes_only_its_pair() {
        let owner = "owner-fixture";
        let device = [16; 16];
        let prior = link_structure_fixture(owner, false, "");
        let with_divider = std::str::from_utf8(LINK_STRUCTURE_LINK_HTML)
            .unwrap()
            .replace("</body>", "<hr/></body>");
        let checked = FavoriteNoteRevision::prepare_block_structure(
            &prior,
            owner,
            with_divider.as_bytes(),
            None,
            NEW_BODY_ID,
            NEW_SUMMARY_ID,
        )
        .unwrap()
        .bind(body_upload(with_divider.as_bytes(), "fixture.block-body"))
        .unwrap();
        let xml = checked.revised_xml(owner, &device).unwrap();
        assert!(xml.contains("<desc>before &amp; note</desc>"));
        let prior_xml = std::str::from_utf8(&prior.content).unwrap();
        let prior_summary = prior_xml
            .split("<dataitem datatype='1'")
            .nth(1)
            .unwrap()
            .split_once("</dataitem>")
            .unwrap()
            .0;
        assert!(xml.contains(&format!("<dataitem datatype='1'{prior_summary}</dataitem>")));
        assert!(xml.contains(MEDIA));

        let mut no_media = copy_detail(&prior);
        no_media.content = std::str::from_utf8(&prior.content)
            .unwrap()
            .replace(MEDIA, "")
            .replace("count='3'", "count='2'")
            .into_bytes();
        let only_divider =
            b"<html><head><meta charset=\"utf-8\"></head><body><p></p><hr/></body></html>";
        assert!(canonical_divider_body(only_divider));
        assert!(canonical_divider_body(b"<p></p><hr/><hr>"));
        for invalid in [
            "<html><body></body></html>",
            "<p></p>",
            "<p>left</p>",
            "<body><hr style='display:none'/></body>",
            "<body><p><hr/></p></body>",
            "<body><hr/><script/></body>",
            "<body><hr><hr /></body>",
            "<body><hr/><wn-todo checked='0'>text</wn-todo></body>",
        ] {
            assert!(!canonical_divider_body(invalid.as_bytes()), "{invalid}");
            assert!(FavoriteNoteRevision::prepare_block_structure(
                &no_media,
                owner,
                invalid.as_bytes(),
                Some(""),
                NEW_BODY_ID,
                NEW_SUMMARY_ID,
            )
            .is_err());
        }
        let plan = FavoriteNoteRevision::prepare_block_structure(
            &no_media,
            owner,
            only_divider,
            Some(""),
            NEW_BODY_ID,
            NEW_SUMMARY_ID,
        )
        .unwrap()
        .bind(body_upload(only_divider, "fixture.divider"))
        .unwrap();
        let xml = plan.revised_xml(owner, &device).unwrap();
        assert!(xml.contains("<title>not changed</title>"));
        assert!(xml.contains("<datalist count='1'>"));
        assert!(!xml.contains("<desc>") && !xml.contains("htmlid='-1'"));
        let saved_divider = Detail {
            sequence: no_media.sequence + 1,
            content: xml.as_bytes().to_vec(),
            ..no_media
        };
        assert!(plan.matches_readback(&saved_divider, owner, &device));
        assert!(FavoriteNoteRevision::can_structure_blocks(
            &saved_divider,
            owner
        ));
        assert!(!FavoriteNoteRevision::can_structure_paragraphs(
            &saved_divider,
            owner
        ));
        let html = b"<body><wn-todo checked=\"1\">new task</wn-todo><hr/></body>";
        let next = FavoriteNoteRevision::prepare_block_structure(
            &saved_divider,
            owner,
            html,
            Some("new task"),
            NEW_SUMMARY_ID,
            "dddddddddddddddddddddddddddddddd",
        )
        .unwrap()
        .bind(body_upload(html, "fixture.todo"))
        .unwrap();
        let xml = next.revised_xml(owner, &device).unwrap();
        assert!(xml.contains("<desc>new task</desc>"));
        assert!(xml.contains("<datalist count='2'>"));
    }

    #[test]
    fn favorites_link_structure_refuses_ambiguous_revision_shapes_and_last_content_removal() {
        let owner = "owner-fixture";
        let prior = link_structure_fixture(owner, false, "");
        let old = std::str::from_utf8(&prior.content).unwrap();
        for unsupported in [
            old.replace("fixture.media", "fixture.old"),
            old.replace("fixture.media", "https://example.invalid/media"),
            old.replace(
                "</datadesc>",
                "</datadesc><opaque-property>1</opaque-property>",
            ),
            old.replace("</desc>", "</desc><desc>duplicate</desc>"),
            old.replace("<desc>before &amp; note</desc>", ""),
            old.replace(MEDIA, "").replace(
                "<datalist count='3'>",
                &format!("<datalist count='3'>{MEDIA}"),
            ),
        ] {
            assert!(!FavoriteNoteRevision::can_structure_links(
                &Detail {
                    content: unsupported.into_bytes(),
                    ..copy_detail(&prior)
                },
                owner,
            ));
        }
        assert!(!FavoriteNoteRevision::can_structure_links(
            &Detail {
                sequence: 0,
                ..copy_detail(&prior)
            },
            owner
        ));
        assert!(!FavoriteNoteRevision::can_structure_links(
            &Detail {
                sequence: u32::MAX,
                ..copy_detail(&prior)
            },
            owner
        ));
        assert!(!FavoriteNoteRevision::can_structure_links(
            &prior,
            "other-account"
        ));
        let only_link = Detail {
            content: old
                .replace(MEDIA, "")
                .replace("count='3'", "count='2'")
                .into_bytes(),
            ..copy_detail(&prior)
        };
        assert!(FavoriteNoteRevision::can_structure_links(&only_link, owner));
        assert!(FavoriteNoteRevision::prepare_link_structure(
            &only_link,
            owner,
            b"<html><body></body></html>",
            "",
            NEW_BODY_ID,
            "",
        )
        .is_err());
        let no_summary = link_structure_fixture(owner, true, "");
        assert!(FavoriteNoteRevision::prepare_link_structure(
            &no_summary,
            owner,
            LINK_STRUCTURE_LINK_HTML,
            "before & note",
            NEW_BODY_ID,
            "",
        )
        .is_err());
        assert!(FavoriteNoteRevision::prepare_link_structure(
            &prior,
            owner,
            LINK_STRUCTURE_MEDIA_HTML,
            " \n",
            NEW_BODY_ID,
            "",
        )
        .is_err());
        let revised = String::from_utf8(LINK_STRUCTURE_LINK_HTML.to_vec())
            .unwrap()
            .replace("before &amp; note", "updated &amp; label");
        let retained = FavoriteNoteRevision::prepare_link_structure(
            &prior,
            owner,
            revised.as_bytes(),
            "updated & label",
            NEW_BODY_ID,
            NEW_SUMMARY_ID,
        )
        .unwrap()
        .bind(body_upload(revised.as_bytes(), "fixture.link-update"))
        .unwrap()
        .revised_xml(owner, &[16; 16])
        .unwrap();
        assert!(retained.contains("<desc>updated &amp; label</desc>"));
        assert!(retained.contains("<datalist count='3'>"));
        assert!(retained.contains(MEDIA));
    }

    fn copy_detail(detail: &Detail) -> Detail {
        Detail {
            id: detail.id,
            sequence: detail.sequence,
            updated: detail.updated,
            deleted: detail.deleted,
            content: detail.content.clone(),
        }
    }

    fn todo_fixture(owner: &str, summaryless: bool) -> (Detail, Vec<u8>, Vec<u8>) {
        let detail = prior(owner, "");
        let item = "<object data-type=\"2\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object>";
        let html = format!(
            "<html><body><wn-todo checked=\"0\">before &amp; note</wn-todo>{}</body></html>",
            if summaryless { "" } else { item },
        );
        let mut xml = std::str::from_utf8(&detail.content).unwrap().to_owned();
        if summaryless {
            xml = xml
                .replace(MEDIA, "")
                .replace("<desc>before &amp; note</desc>", "")
                .replace("<dataitem datatype='1' dataid='33333333333333333333333333333333' htmlid='-1'><datadesc>before &amp; note</datadesc></dataitem>", "")
                .replace("count='3'", "count='1'");
        } else {
            xml = xml
                .replace("<desc>before &amp; note</desc>", "<desc>before &#38; note</desc>")
                .replace("<datadesc>before &amp; note</datadesc>", "<datadesc>before &#x26; note</datadesc>")
                .replace("</datafmt><cdn_dataurl>fixture.media</cdn_dataurl>", "</datafmt><cdn_dataurl>fixture.media</cdn_dataurl><cdn_thumburl>fixture.preview</cdn_thumburl>");
        }
        xml = xml
            .replace("<fullsize>148", &format!("<fullsize>{}", html.len()))
            .replace(
                "12121212121212121212121212121212",
                &hex::encode(crypto::md5_array(html.as_bytes())),
            )
            .replace(
                "</taglist>",
                "</taglist><known-preserved attr='keep'>raw &amp; unchanged</known-preserved>",
            );
        let checked = html.replace("checked=\"0\"", "checked=\"1\"").into_bytes();
        (
            Detail {
                content: xml.into_bytes(),
                ..detail
            },
            html.into_bytes(),
            checked,
        )
    }

    #[allow(dead_code)]
    pub(crate) fn todo_prior(owner: &str) -> Detail {
        todo_fixture(owner, false).0
    }

    #[allow(dead_code)]
    pub(crate) fn todo_plan(prior: &Detail, owner: &str) -> FavoriteNoteReplacement {
        let (_, _, revised) = todo_fixture(owner, false);
        FavoriteNoteRevision::prepare_todo_state(prior, owner, &revised, NEW_BODY_ID)
            .unwrap()
            .bind(body_upload(&revised, "fixture.toggle"))
            .unwrap()
    }

    #[test]
    fn favorites_todo_state_retains_summary_datum_and_byte_exact_other_rows() {
        let owner = "owner-fixture";
        let device = [16; 16];
        let (prior, original, revised) = todo_fixture(owner, false);
        assert_eq!(original.len(), revised.len());
        assert_eq!(
            original
                .iter()
                .copied()
                .zip(revised.iter().copied())
                .filter(|(old, new)| old != new)
                .collect::<Vec<_>>(),
            [(b'0', b'1')]
        );
        assert!(FavoriteNoteRevision::can_toggle_todos(&prior, owner));
        assert!(!FavoriteNoteRevision::can_toggle_todos(
            &prior,
            "other-account"
        ));
        let prepare = |bytes: &[u8], id: &str| {
            FavoriteNoteRevision::prepare_todo_state(&prior, owner, bytes, id)
        };
        assert!(prepare(&original, NEW_BODY_ID).is_err());
        assert!(prepare(&revised[..revised.len() - 1], NEW_BODY_ID).is_err());
        for id in [
            "22222222222222222222222222222222",
            "33333333333333333333333333333333",
            "44444444444444444444444444444444",
        ] {
            assert!(prepare(&revised, id).is_err());
        }
        assert!(prepare(&revised, NEW_BODY_ID)
            .unwrap()
            .bind(body_upload(&original, "fixture.toggle"))
            .is_err());
        for locator in ["fixture.old", "fixture.media", "fixture.preview"] {
            assert!(prepare(&revised, NEW_BODY_ID)
                .unwrap()
                .bind(body_upload(&revised, locator))
                .is_err());
        }
        let call = prepare(&revised, NEW_BODY_ID)
            .unwrap()
            .bind(body_upload(&revised, "fixture.toggle"))
            .unwrap();
        assert!(call.matches_prior(&prior));
        assert!(!call.matches_prior(&Detail {
            sequence: prior.sequence + 1,
            ..copy_detail(&prior)
        }));
        let versioned = call.revised_xml(owner, &device).unwrap();
        for exact in [
            "<version >8</version>",
            "<desc>before &#38; note</desc>",
            "<dataitem datatype='1' dataid='33333333333333333333333333333333' htmlid='-1'><datadesc>before &#x26; note</datadesc></dataitem>",
            "<dataitem htmlid='WeNote_1' dataid='44444444444444444444444444444444' datatype='2'><datafmt>jpg</datafmt><cdn_dataurl>fixture.media</cdn_dataurl><cdn_thumburl>fixture.preview</cdn_thumburl><!-- keep spacing and metadata --><unknown>pin&amp;same</unknown></dataitem>",
            "<taglist><tag>preserve &amp; exactly</tag></taglist>",
            "<known-preserved attr='keep'>raw &amp; unchanged</known-preserved>",
            "<cdn_dataurl>fixture.toggle</cdn_dataurl>",
        ] {
            assert!(versioned.contains(exact), "{exact}");
        }
        let request = p::decode(&call.encode(b"BASE", owner, &device).unwrap()).unwrap();
        assert_eq!(p::scalar(&request, 2).unwrap(), u64::from(prior.id));
        assert_eq!(p::scalar(&request, 3).unwrap(), 1);
        assert_eq!(p::data(&request, 7).unwrap(), versioned.as_bytes());
        let good = Detail {
            content: versioned.as_bytes().to_vec(),
            sequence: prior.sequence + 1,
            ..copy_detail(&prior)
        };
        assert!(call.matches_readback(&good, owner, &device));
        for stale in [0, prior.sequence - 1, prior.sequence] {
            assert!(!call.matches_readback(
                &Detail {
                    sequence: stale,
                    ..copy_detail(&good)
                },
                owner,
                &device
            ));
        }
        for rows in [
            versioned.replace("fixture.toggle", "fixture.old"),
            versioned.replace("33333333333333333333333333333333", NEW_SUMMARY_ID),
            versioned.replace("fixture.preview", "fixture.other"),
            versioned.replace("<version >8", "<version >7"),
        ] {
            assert!(!call.matches_readback(
                &Detail {
                    content: rows.into_bytes(),
                    ..copy_detail(&good)
                },
                owner,
                &device
            ));
        }
        assert!(!call.matches_readback(
            &Detail {
                id: prior.id + 1,
                ..copy_detail(&good)
            },
            owner,
            &device
        ));
        assert!(!call.matches_readback(&good, "other-account", &device));
    }

    #[test]
    fn favorites_todo_text_requires_new_sequence_and_no_prior_resource_alias() {
        let owner = "owner-fixture";
        let device = [16; 16];
        let (prior, _, checked) = todo_fixture(owner, false);
        let revised = std::str::from_utf8(&checked)
            .unwrap()
            .replace("before &amp; note", "after &amp; reviewed");
        assert!(revised.contains("<wn-todo checked=\"1\">after &amp; reviewed</wn-todo>"));
        let prepare = |detail: &Detail| {
            FavoriteNoteRevision::prepare_todo_text(
                detail,
                owner,
                revised.as_bytes(),
                "after & reviewed",
                NEW_BODY_ID,
                NEW_SUMMARY_ID,
            )
        };
        assert!(prepare(&todo_fixture(owner, true).0).is_err());
        assert!(prepare(&Detail {
            sequence: u32::MAX,
            ..copy_detail(&prior)
        })
        .is_err());
        for locator in ["fixture.old", "fixture.media", "fixture.preview"] {
            assert!(prepare(&prior)
                .unwrap()
                .bind(body_upload(revised.as_bytes(), locator))
                .is_err());
        }
        let call = prepare(&prior)
            .unwrap()
            .bind(body_upload(revised.as_bytes(), "fixture.todo-text"))
            .unwrap();
        assert!(call.matches_prior(&prior));
        let xml = call.revised_xml(owner, &device).unwrap();
        let old_xml = std::str::from_utf8(&prior.content).unwrap();
        let old_image = "<dataitem htmlid='WeNote_1' dataid='44444444444444444444444444444444' datatype='2'><datafmt>jpg</datafmt><cdn_dataurl>fixture.media</cdn_dataurl><cdn_thumburl>fixture.preview</cdn_thumburl><!-- keep spacing and metadata --><unknown>pin&amp;same</unknown></dataitem>";
        assert!(old_xml.contains(old_image) && xml.contains(old_image));
        assert!(xml.contains(&format!("dataid='{NEW_BODY_ID}' htmlid='WeNoteHtmlFile'")));
        assert!(xml.contains(&format!(
            "dataid='{NEW_SUMMARY_ID}' htmlid='-1'><datadesc>after &amp; reviewed</datadesc>"
        )));
        assert!(xml.contains("<desc>after &amp; reviewed</desc>"));
        assert!(xml.contains("<cdn_dataurl>fixture.todo-text</cdn_dataurl>"));
        let readback = Detail {
            sequence: prior.sequence + 1,
            content: xml.as_bytes().to_vec(),
            ..copy_detail(&prior)
        };
        assert!(call.matches_readback(&readback, owner, &device));
        assert!(!call.matches_readback(
            &Detail {
                sequence: prior.sequence,
                ..copy_detail(&readback)
            },
            owner,
            &device
        ));
        assert!(!call.matches_readback(
            &Detail {
                content: xml
                    .replace("<desc>after &amp; reviewed</desc>", "<desc>other</desc>")
                    .into_bytes(),
                ..copy_detail(&readback)
            },
            owner,
            &device
        ));
    }

    #[test]
    fn favorites_todo_state_admits_body_only_without_weakening_legacy_revision_modes() {
        let owner = "owner-fixture";
        let (prior, _, revised) = todo_fixture(owner, true);
        assert!(FavoriteNoteRevision::can_toggle_todos(&prior, owner));
        assert!(!FavoriteNoteRevision::can_edit(&prior, owner));
        assert!(!FavoriteNoteRevision::can_edit_layout(&prior, owner));
        let call = FavoriteNoteRevision::prepare_todo_state(&prior, owner, &revised, NEW_BODY_ID)
            .unwrap()
            .bind(body_upload(&revised, "fixture.toggle"))
            .unwrap();
        let device = [16; 16];
        let xml = call.revised_xml(owner, &device).unwrap();
        assert!(xml.contains("<datalist count='1'>"));
        assert!(!xml.contains("<desc"));
        assert!(!xml.contains("htmlid='-1'"));
        assert!(!xml.contains(NEW_SUMMARY_ID));
        assert!(call.matches_readback(
            &Detail {
                content: xml.as_bytes().to_vec(),
                sequence: prior.sequence + 1,
                ..copy_detail(&prior)
            },
            owner,
            &device
        ));
        for invalid in [
            Detail {
                sequence: 0,
                ..copy_detail(&prior)
            },
            Detail {
                sequence: u32::MAX,
                ..copy_detail(&prior)
            },
            Detail {
                deleted: true,
                ..copy_detail(&prior)
            },
            Detail {
                content: std::str::from_utf8(&prior.content)
                    .unwrap()
                    .replace("</version>", "</version><desc>not paired</desc>")
                    .into_bytes(),
                ..copy_detail(&prior)
            },
        ] {
            assert!(!FavoriteNoteRevision::can_toggle_todos(&invalid, owner));
        }
        let (media, _, _) = todo_fixture(owner, false);
        for malformed in [
            std::str::from_utf8(&media.content)
                .unwrap()
                .replace("fixture.media", "https://example.invalid/asset"),
            std::str::from_utf8(&media.content)
                .unwrap()
                .replace("fixture.preview", "/tmp/foreign"),
            std::str::from_utf8(&media.content)
                .unwrap()
                .replace("datatype='2'", "datatype='6'"),
        ] {
            assert!(!FavoriteNoteRevision::can_toggle_todos(
                &Detail {
                    content: malformed.into_bytes(),
                    ..copy_detail(&media)
                },
                owner
            ));
        }
    }

    pub(crate) fn layout_prior(owner: &str) -> Detail {
        let mut detail = prior(owner, "");
        detail.content = String::from_utf8(detail.content)
            .unwrap()
            .replace("count='3'", "count='5'")
            .replace(
                "</datalist>",
                &format!("\n<!-- preserve host whitespace -->{OLD_VIDEO}\n{OLD_REMOVE}</datalist>"),
            )
            .replace("before &amp; note", "before &#38; note")
            .into_bytes();
        detail
    }

    pub(crate) fn pure_layout_prior(owner: &str) -> Detail {
        let detail = layout_prior(owner);
        let content = String::from_utf8(detail.content)
            .unwrap()
            .replace("<desc>before &#38; note</desc>", "")
            .replace(PURE_FORBIDDEN_SUMMARY_ROW, "")
            .replace("count='5'", "count='4'")
            .into_bytes();
        Detail { content, ..detail }
    }

    #[allow(dead_code)]
    pub(crate) fn pure_layout_plan(prior: &Detail, owner: &str) -> FavoriteNoteReplacement {
        pure_layout_plan_with_summary_id(prior, owner, "")
    }

    fn pure_layout_plan_with_summary_id(
        prior: &Detail,
        owner: &str,
        summary_id: &str,
    ) -> FavoriteNoteReplacement {
        FavoriteNoteRevision::prepare_layout(
            prior,
            owner,
            PURE_LAYOUT_HTML,
            "",
            NEW_BODY_ID,
            summary_id,
            &[existing("WeNote_4"), existing("WeNote_1")],
        )
        .unwrap()
        .bind_layout(body_upload(PURE_LAYOUT_HTML, "fixture.layout"), Vec::new())
        .unwrap()
    }

    #[test]
    fn favorites_media_only_layout_keeps_summary_absent_and_disallows_removing_last_content() {
        let owner = "owner-fixture";
        let prior = pure_layout_prior(owner);
        let exact = std::str::from_utf8(&prior.content).unwrap();
        assert!(FavoriteNoteRevision::can_edit_layout(&prior, owner));
        assert!(!FavoriteNoteRevision::can_edit(&prior, owner));
        assert!(FavoriteNoteRevision::prepare(
            &prior,
            owner,
            NEW_HTML,
            NEW_SUMMARY,
            NEW_BODY_ID,
            NEW_SUMMARY_ID
        )
        .is_err());
        assert!(FavoriteNoteRevision::prepare_layout(
            &prior,
            owner,
            PURE_LAYOUT_HTML,
            "",
            NEW_BODY_ID,
            "",
            &[]
        )
        .is_err());
        assert!(FavoriteNoteRevision::prepare_layout(
            &prior,
            owner,
            PURE_LAYOUT_HTML,
            "unreviewed text",
            NEW_BODY_ID,
            "",
            &[existing("WeNote_1")]
        )
        .is_err());
        assert!(FavoriteNoteRevision::prepare_layout(
            &prior,
            owner,
            PURE_LAYOUT_HTML,
            "",
            NEW_BODY_ID,
            NEW_BODY_ID,
            &[existing("WeNote_1")]
        )
        .is_err());

        for bad in [
            exact.replace("</version>", "</version><desc/>"),
            exact.replace("</version>", "</version><desc>new summary</desc>"),
            exact.replace("count='4'", "count='5'").replace(
                "</datalist>",
                &format!("{PURE_FORBIDDEN_SUMMARY_ROW}</datalist>"),
            ),
            exact
                .replace(OLD_VIDEO, "")
                .replace(OLD_REMOVE, "")
                .replace(MEDIA, "")
                .replace("count='4'", "count='1'"),
            String::from_utf8(layout_prior(owner).content)
                .unwrap()
                .replace("before &#38; note", "  "),
        ] {
            let detail = Detail {
                content: bad.into_bytes(),
                ..prior
            };
            assert!(!FavoriteNoteRevision::can_edit_layout(&detail, owner));
            assert!(!FavoriteNoteRevision::can_edit(&detail, owner));
        }

        for summary_id in ["", NEW_SUMMARY_ID] {
            let plan = pure_layout_plan_with_summary_id(&prior, owner, summary_id);
            let device = [16; 16];
            let xml = plan.revised_xml(owner, &device).unwrap();
            assert!(xml.contains("count='3'") && xml.contains("<version >8</version>"));
            assert!(
                xml.contains(OLD_VIDEO) && xml.contains(MEDIA) && !xml.contains("fixture.removed")
            );
            assert!(xml.find(OLD_VIDEO) < xml.find(MEDIA));
            assert!(
                !xml.contains("<desc")
                    && !xml.contains("<datadesc")
                    && !xml.contains(NEW_SUMMARY_ID)
            );
            assert!(xml.contains("<taglist><tag>preserve &amp; exactly</tag></taglist>"));
            for (new_xml, matches) in [
                (xml.to_string(), true),
                (xml.replace("</version>", "</version><desc/>"), false),
                (
                    xml.replace(
                        "</datalist>",
                        &format!("{PURE_FORBIDDEN_SUMMARY_ROW}</datalist>"),
                    ),
                    false,
                ),
                (xml.replace("fixture.preview", "fixture.changed"), false),
            ] {
                let actual = Detail {
                    content: new_xml.into_bytes(),
                    ..prior
                };
                assert_eq!(plan.matches_readback(&actual, owner, &device), matches);
                let other = Detail { id: 43, ..actual };
                assert!(!plan.matches_readback(&other, owner, &device));
            }
        }
    }

    fn existing(html_id: &str) -> FavoriteNoteLayoutAsset {
        FavoriteNoteLayoutAsset::Existing {
            html_id: html_id.into(),
        }
    }

    fn addition(html_id: &str, data_id: &str, kind: MixedNoteMediaKind) -> FavoriteNoteLayoutAsset {
        FavoriteNoteLayoutAsset::New {
            reference: MixedNoteMediaRef {
                block_index: 2,
                html_id: html_id.into(),
                kind,
            },
            data_id: data_id.into(),
        }
    }

    fn uploaded(
        asset: &FavoriteNoteLayoutAsset,
        original: &str,
        thumb: &str,
    ) -> UploadedMixedNoteAttachment {
        let FavoriteNoteLayoutAsset::New { reference, data_id } = asset else {
            panic!("not new")
        };
        let fixture_jpeg = [255, 216, 255, 217];
        let fixture_mp4 = b"\x00\x00\x00\x10ftypisom\x00\x00\x00\x00";
        let (format, plaintext) = match reference.kind {
            MixedNoteMediaKind::Image => (MixedNoteMediaFormat::Jpeg, fixture_jpeg.as_slice()),
            MixedNoteMediaKind::Video => (MixedNoteMediaFormat::Mp4, fixture_mp4.as_slice()),
            MixedNoteMediaKind::File => unreachable!("use original-only PDF upload"),
        };
        let original = MixedNoteOriginalUpload::from_completed_transfer(
            format,
            original.into(),
            [7; 16],
            crypto::md5_array(plaintext),
            plaintext.len() as u32,
            plaintext,
        )
        .unwrap();
        let thumb = MixedNoteThumbnailUpload::from_completed_transfer(
            thumb.into(),
            [8; 16],
            crypto::md5_array(&fixture_jpeg),
            fixture_jpeg.len() as u32,
            &fixture_jpeg,
        )
        .unwrap();
        UploadedMixedNoteAttachment::bind(reference, data_id.clone(), original, thumb).unwrap()
    }

    fn uploaded_pdf(asset: &FavoriteNoteLayoutAsset, locator: &str) -> UploadedMixedNoteAttachment {
        let FavoriteNoteLayoutAsset::New { reference, data_id } = asset else {
            panic!("not new")
        };
        let mut pdf = [b' '; 256];
        pdf[..9].copy_from_slice(b"%PDF-1.7\n");
        pdf[251..].copy_from_slice(b"%%EOF");
        let original = MixedNoteOriginalUpload::from_completed_transfer(
            MixedNoteMediaFormat::Pdf,
            locator.into(),
            [7; 16],
            crypto::md5_array(&pdf),
            pdf.len() as u32,
            &pdf,
        )
        .unwrap();
        UploadedMixedNoteAttachment::bind_file(
            reference,
            data_id.clone(),
            "新 & 税单.pdf".into(),
            original,
        )
        .unwrap()
    }

    fn location_fixture(owner: &str, html: &[u8], summaryless: bool) -> Detail {
        let detail = prior(owner, "");
        let mut xml = std::str::from_utf8(&detail.content)
            .unwrap()
            .replace(MEDIA, OLD_LOCATION)
            .replace("<fullsize>148", &format!("<fullsize>{}", html.len()))
            .replace(
                "12121212121212121212121212121212",
                &hex::encode(crypto::md5_array(html)),
            );
        if summaryless {
            xml = xml
                .replace("before &amp; note", "before &#38; note")
                .replace("<desc>before &#38; note</desc>", "")
                .replace(PURE_FORBIDDEN_SUMMARY_ROW, "")
                .replace("count='3'", "count='2'");
        }
        Detail {
            content: xml.into_bytes(),
            ..detail
        }
    }

    fn new_location(block_index: usize, html_id: &str, data_id: &str) -> FavoriteNoteLayoutAsset {
        let account_selection = Detail {
            id: 7, sequence: 1, updated: 1, deleted: false,
            content: b"<favitem type='6'><locitem><lng>-180</lng><lat>90</lat><scale>0.00</scale><poiname>New &amp; chosen</poiname></locitem></favitem>".to_vec(),
        };
        FavoriteNoteLayoutAsset::NewLocation {
            block_index,
            html_id: html_id.into(),
            data_id: data_id.into(),
            location: FavoriteNoteLocation::from_favorite_detail(&account_selection).unwrap(),
        }
    }

    pub(crate) fn location_layout_prior(owner: &str) -> Detail {
        location_fixture(owner, LOCATION_PRIOR_HTML, true)
    }

    pub(crate) fn location_layout_plan(prior: &Detail, owner: &str) -> FavoriteNoteReplacement {
        FavoriteNoteRevision::prepare_layout(
            prior,
            owner,
            LOCATION_LAYOUT_HTML,
            "",
            NEW_BODY_ID,
            "",
            &[
                new_location(0, "WeNote_8", NEW_ASSET_ID),
                existing("WeNote_6"),
            ],
        )
        .unwrap()
        .bind_layout(
            body_upload(LOCATION_LAYOUT_HTML, "fixture.location-layout"),
            Vec::new(),
        )
        .unwrap()
    }

    #[test]
    fn favorites_location_revision_adds_reorders_and_removes_without_extra_receipts() {
        let owner = "owner-fixture";
        let device = [16; 16];
        let prior = location_layout_prior(owner);
        assert!(FavoriteNoteRevision::can_edit_layout(&prior, owner));
        assert!(!FavoriteNoteRevision::can_edit(&prior, owner));
        assert!(FavoriteNoteRevision::can_toggle_todos(&prior, owner)); // Structure only; HTML editor discovers tasks.
        let plan = location_layout_plan(&prior, owner);
        let xml = plan.revised_xml(owner, &device).unwrap();
        assert_eq!(plan.id(), prior.id);
        assert!(plan.matches_prior(&prior));
        assert!(!plan.matches_prior(&Detail {
            sequence: prior.sequence + 1,
            ..location_layout_prior(owner)
        }));
        assert!(xml.contains("<version >8</version>"));
        assert!(xml.contains("<datalist count='3'>"));
        assert!(!xml.contains("<desc>"));
        assert!(!xml.contains("htmlid='-1'"));
        assert_eq!(xml.matches("<cdn_dataurl>").count(), 1);
        assert!(xml.contains(OLD_LOCATION));
        assert!(xml.contains("<locitem><lng>-180</lng><lat>90</lat><scale>0.00</scale><poiname>New &amp; chosen</poiname></locitem>"));
        assert!(xml.find(NEW_ASSET_ID).unwrap() < xml.find(OLD_LOCATION).unwrap());
        let readback = |data: String| Detail {
            sequence: prior.sequence + 1,
            content: data.into_bytes(),
            ..location_layout_prior(owner)
        };
        assert!(plan.matches_readback(&readback(xml.to_string()), owner, &device));
        for altered in [
            xml.replace("<scale>0.00", "<scale>0"),
            xml.replace("htmlid='WeNote_6'", "htmlid='WeNote_9'"),
            xml.replace("opaque-native-id", "other"),
            xml.replace(OLD_LOCATION, ""),
        ] {
            assert!(!plan.matches_readback(&readback(altered), owner, &device));
        }
        assert!(FavoriteNoteRevision::prepare_layout(
            &prior,
            owner,
            EMPTY_LAYOUT_HTML,
            "",
            NEW_BODY_ID,
            "",
            &[],
        )
        .is_err());
        let removed = FavoriteNoteRevision::prepare_layout(
            &prior,
            owner,
            LOCATION_REPLACED_HTML,
            "",
            NEW_BODY_ID,
            "",
            &[new_location(0, "WeNote_8", NEW_ASSET_ID)],
        )
        .unwrap()
        .bind_layout(
            body_upload(LOCATION_REPLACED_HTML, "fixture.location-body"),
            Vec::new(),
        )
        .unwrap()
        .revised_xml(owner, &device)
        .unwrap();
        assert!(!removed.contains(OLD_LOCATION));
        assert!(removed.contains("<datalist count='2'>"));
    }

    #[test]
    fn favorites_location_revision_keeps_exact_text_and_todo_location_row_and_refuses_uncertain_rows(
    ) {
        let owner = "owner-fixture";
        let html = "<html><body><p>before &amp; note</p><wn-todo checked=\"0\">existing</wn-todo><object data-type=\"6\" id=\"WeNote_6\" name=\"WeNote_6\" class=\"item item-\"></object></body></html>";
        let prior = location_fixture(owner, html.as_bytes(), false);
        assert!(FavoriteNoteRevision::can_edit(&prior, owner));
        assert!(FavoriteNoteRevision::can_toggle_todos(&prior, owner));
        let revised = html.replace("before &amp; note", "after &amp; note");
        let device = [16; 16];
        let text = FavoriteNoteRevision::prepare(
            &prior,
            owner,
            revised.as_bytes(),
            "after & note",
            NEW_BODY_ID,
            NEW_SUMMARY_ID,
        )
        .unwrap()
        .bind(body_upload(revised.as_bytes(), "fixture.location-text"))
        .unwrap()
        .revised_xml(owner, &device)
        .unwrap();
        assert!(text.contains(OLD_LOCATION));
        assert!(text.contains("<desc>after &amp; note</desc>"));
        let checked = html.replace("checked=\"0\"", "checked=\"1\"");
        let toggle = FavoriteNoteRevision::prepare_todo_state(
            &prior,
            owner,
            checked.as_bytes(),
            NEW_BODY_ID,
        )
        .unwrap()
        .bind(body_upload(checked.as_bytes(), "fixture.location-todo"))
        .unwrap()
        .revised_xml(owner, &device)
        .unwrap();
        assert!(toggle.contains(OLD_LOCATION));
        assert!(toggle.contains("<desc>before &amp; note</desc>"));
        assert!(toggle.contains("dataid='33333333333333333333333333333333' htmlid='-1'"));
        assert!(toggle.contains("<taglist><tag>preserve &amp; exactly</tag></taglist>"));
        for row in [
            OLD_LOCATION.replace("htmlid='WeNote_6'", "htmlid='WeNote_06'"),
            OLD_LOCATION.replace(
                "dataid='66666666666666666666666666666666'",
                "dataid='33333333333333333333333333333333'",
            ),
            OLD_LOCATION.replace("datatype='6'", "datatype='3'"),
            OLD_LOCATION.replace("<scale>1.50e1</scale>", ""),
            OLD_LOCATION.replace("<locitem>", "<locitem xmlns='foreign'>"),
            OLD_LOCATION.replace(
                "<locitem>",
                "<cdn_dataurl>fixture.unscoped</cdn_dataurl><locitem>",
            ),
            OLD_LOCATION.replace("+103.8200", "Infinity"),
        ] {
            let rejected = Detail {
                content: std::str::from_utf8(&prior.content)
                    .unwrap()
                    .replace(OLD_LOCATION, &row)
                    .into_bytes(),
                id: prior.id,
                sequence: prior.sequence,
                updated: prior.updated,
                deleted: prior.deleted,
            };
            assert!(!FavoriteNoteRevision::can_edit(&rejected, owner), "{row}");
            assert!(
                !FavoriteNoteRevision::can_edit_layout(&rejected, owner),
                "{row}"
            );
            assert!(
                !FavoriteNoteRevision::can_toggle_todos(&rejected, owner),
                "{row}"
            );
        }
    }

    #[test]
    fn favorites_location_revision_rejects_collisions_and_reconciles_only_real_media_in_order() {
        let owner = "owner-fixture";
        let prior = location_layout_prior(owner);
        let prepare = |manifest: &[FavoriteNoteLayoutAsset]| {
            FavoriteNoteRevision::prepare_layout(
                &prior,
                owner,
                LOCATION_MIXED_HTML,
                "",
                NEW_BODY_ID,
                "",
                manifest,
            )
        };
        for manifest in [
            vec![new_location(0, "WeNote_6", NEW_ASSET_ID)],
            vec![new_location(0, "WeNote_08", NEW_ASSET_ID)],
            vec![new_location(0, "WeNote_8", NEW_BODY_ID)],
            vec![new_location(64, "WeNote_8", NEW_ASSET_ID)],
            vec![new_location(
                0,
                "WeNote_8",
                "66666666666666666666666666666666",
            )],
            vec![
                new_location(0, "WeNote_8", NEW_ASSET_ID),
                addition("WeNote_2", NEW_ASSET_ID, MixedNoteMediaKind::Image),
            ],
            vec![
                new_location(2, "WeNote_8", NEW_ASSET_ID),
                addition(
                    "WeNote_2",
                    "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
                    MixedNoteMediaKind::Image,
                ),
            ],
        ] {
            assert!(prepare(&manifest).is_err());
        }
        let manifest = [
            new_location(0, "WeNote_8", NEW_ASSET_ID),
            existing("WeNote_6"),
            addition(
                "WeNote_2",
                "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
                MixedNoteMediaKind::Image,
            ),
        ];
        assert!(prepare(&manifest)
            .unwrap()
            .bind_layout(
                body_upload(LOCATION_MIXED_HTML, "fixture.location-layout"),
                Vec::new(),
            )
            .is_err());
        assert!(prepare(&manifest)
            .unwrap()
            .bind_layout(
                body_upload(LOCATION_MIXED_HTML, "fixture.location-layout"),
                vec![uploaded(&manifest[2], "fixture.old", "fixture.thumb")],
            )
            .is_err());
        let xml = prepare(&manifest)
            .unwrap()
            .bind_layout(
                body_upload(LOCATION_MIXED_HTML, "fixture.location-layout"),
                vec![uploaded(&manifest[2], "fixture.image", "fixture.thumb")],
            )
            .unwrap()
            .revised_xml(owner, &[16; 16])
            .unwrap();
        assert!(xml.find(OLD_LOCATION).unwrap() < xml.find("fixture.image").unwrap());
        assert_eq!(xml.matches("<cdn_dataurl>").count(), 2);
    }

    fn pdf_prior(owner: &str, pure: bool) -> Detail {
        let detail = prior(owner, "");
        let mut xml = String::from_utf8(detail.content)
            .unwrap()
            .replace(MEDIA, OLD_PDF);
        if pure {
            xml = xml
                .replace("before &amp; note", "before &#38; note")
                .replace("<desc>before &#38; note</desc>", "")
                .replace(PURE_FORBIDDEN_SUMMARY_ROW, "")
                .replace("count='3'", "count='2'");
        }
        Detail {
            content: xml.into_bytes(),
            ..detail
        }
    }

    #[test]
    fn favorites_pdf_revision_preserves_exact_prior_row_and_refuses_uncertain_metadata() {
        let owner = "owner-fixture";
        let device = [16; 16];
        let prior = pdf_prior(owner, false);
        assert!(FavoriteNoteRevision::can_edit(&prior, owner));
        assert!(FavoriteNoteRevision::can_edit_layout(&prior, owner));
        assert!(!FavoriteNoteRevision::can_edit(&prior, "another-account"));
        let prepare = || {
            FavoriteNoteRevision::prepare(
                &prior,
                owner,
                PDF_TEXT_HTML,
                NEW_SUMMARY,
                NEW_BODY_ID,
                NEW_SUMMARY_ID,
            )
            .unwrap()
        };
        assert!(prepare()
            .bind(body_upload(PDF_TEXT_HTML, "fixture.pdf-old"))
            .is_err());
        let plan = prepare()
            .bind(body_upload(PDF_TEXT_HTML, "fixture.new"))
            .unwrap();
        let xml = plan.revised_xml(owner, &device).unwrap();
        assert!(xml.contains(OLD_PDF));
        assert!(xml.contains("<desc>after &amp; reviewed</desc>"));
        assert!(xml.contains("<taglist><tag>preserve &amp; exactly</tag></taglist>"));
        for (old, new) in [
            (".pdf</datafmt>", "htm</datafmt>"),
            ("季度 &amp; 税单.PDF", "../税单.pdf"),
            (
                "<datatitle>",
                "<datatitle>another.pdf</datatitle><datatitle>",
            ),
            ("<datatitle>", "<datatitle role='not-native'>"),
            ("</datatitle>", " </datatitle>"),
            ("htmlid='WeNote_6'", "htmlid='WeNote_06'"),
            ("htmlid='WeNote_6'", "htmlid='WeNote_6' src='unknown'"),
            (
                "<datafmt>",
                "<cdn_thumburl>fixture.thumb</cdn_thumburl><datafmt>",
            ),
            ("<datafmt>", "<datastatus>1</datastatus><datafmt>"),
            ("<cdn_encryver>0", "<cdn_encryver>1"),
            ("fixture.pdf-old", "https://example.invalid/file.pdf"),
            ("fixture.pdf-old", "/tmp/file.pdf"),
            (
                "7b7b7b7b7b7b7b7b7b7b7b7b7b7b7b7b",
                "00000000000000000000000000000000",
            ),
            ("<fullmd5>1313", "<fullmd5>zzzz"),
            ("<head256md5>1414", "<head256md5>1"),
            ("<fullsize>256", "<fullsize>255"),
            ("<fullsize>256", "<fullsize>0256"),
            ("<fullsize>256", "<fullsize>25165825"),
        ] {
            let malformed = Detail {
                content: String::from_utf8(prior.content.clone())
                    .unwrap()
                    .replace(old, new)
                    .into_bytes(),
                ..prior
            };
            assert!(!FavoriteNoteRevision::can_edit(&malformed, owner), "{new}");
            assert!(
                !FavoriteNoteRevision::can_edit_layout(&malformed, owner),
                "{new}"
            );
        }
        let inclusive = Detail {
            content: String::from_utf8(prior.content.clone())
                .unwrap()
                .replace(".pdf</datafmt>", "pdf</datafmt>")
                .replace("<cdn_encryver>0</cdn_encryver>", "")
                .replace("<fullsize>256", "<fullsize>25165824")
                .into_bytes(),
            ..prior
        };
        assert!(FavoriteNoteRevision::can_edit_layout(&inclusive, owner));
    }

    #[test]
    fn favorites_pdf_revision_reorders_adds_and_removes_on_same_summaryless_note() {
        let owner = "owner-fixture";
        let device = [16; 16];
        let prior = pdf_prior(owner, true);
        assert!(FavoriteNoteRevision::can_edit_layout(&prior, owner));
        assert!(!FavoriteNoteRevision::can_edit(&prior, owner));
        let prepare = |html: &[u8], manifest: &[FavoriteNoteLayoutAsset]| {
            FavoriteNoteRevision::prepare_layout(&prior, owner, html, "", NEW_BODY_ID, "", manifest)
        };
        assert!(prepare(EMPTY_LAYOUT_HTML, &[]).is_err());
        let manifest = [
            addition("WeNote_8", NEW_ASSET_ID, MixedNoteMediaKind::File),
            existing("WeNote_6"),
        ];
        for locator in ["fixture.pdf-old", "fixture.layout", "fixture.old"] {
            assert!(prepare(PDF_LAYOUT_HTML, &manifest)
                .unwrap()
                .bind_layout(
                    body_upload(PDF_LAYOUT_HTML, "fixture.layout"),
                    vec![uploaded_pdf(&manifest[0], locator)],
                )
                .is_err());
        }
        assert!(prepare(PDF_LAYOUT_HTML, &manifest)
            .unwrap()
            .bind_layout(body_upload(PDF_LAYOUT_HTML, "fixture.layout"), vec![],)
            .is_err());
        let bind = |html: &[u8], manifest: &[FavoriteNoteLayoutAsset]| {
            prepare(html, manifest)
                .unwrap()
                .bind_layout(
                    body_upload(html, "fixture.layout"),
                    vec![uploaded_pdf(&manifest[0], "fixture.pdf-new")],
                )
                .unwrap()
        };
        let plan = bind(PDF_LAYOUT_HTML, &manifest);
        let xml = plan.revised_xml(owner, &device).unwrap();
        assert_eq!(plan.id(), prior.id);
        assert!(plan.matches_prior(&prior));
        assert!(!plan.matches_prior(&Detail {
            id: prior.id,
            sequence: prior.sequence + 1,
            updated: prior.updated,
            deleted: false,
            content: prior.content.clone(),
        }));
        assert!(xml.contains(OLD_PDF));
        assert!(xml.find("fixture.pdf-new").unwrap() < xml.find(OLD_PDF).unwrap());
        assert!(xml.contains("<datatitle>新 &amp; 税单.pdf</datatitle><datafmt>pdf</datafmt>"));
        assert!(xml.contains("<datalist count='3'>"));
        for forbidden in ["<desc>", "htmlid='-1'", "cdn_thumb", "thumbfullsize"] {
            assert!(!xml.contains(forbidden));
        }
        for (content, expected) in [
            (xml.to_string(), true),
            (xml.replace("税单.pdf", "税单.PDF"), false),
            (xml.replace("fixture.pdf-old", "fixture.changed"), false),
            (xml.replace(OLD_PDF, ""), false),
        ] {
            let readback = Detail {
                content: content.into_bytes(),
                ..prior
            };
            assert_eq!(plan.matches_readback(&readback, owner, &device), expected);
            assert!(!plan.matches_readback(
                &Detail {
                    id: prior.id + 1,
                    ..readback
                },
                owner,
                &device
            ));
        }
        let removed = bind(PDF_ONLY_NEW_HTML, &manifest[..1])
            .revised_xml(owner, &device)
            .unwrap();
        assert!(!removed.contains("fixture.pdf-old"));
        assert!(removed.contains("fixture.pdf-new"));
        assert!(removed.contains("<datalist count='2'>"));
    }

    pub(crate) fn layout_plan(prior: &Detail, owner: &str) -> FavoriteNoteReplacement {
        let assets = [
            existing("WeNote_4"),
            addition("WeNote_8", NEW_ASSET_ID, MixedNoteMediaKind::Image),
            existing("WeNote_1"),
        ];
        FavoriteNoteRevision::prepare_layout(
            prior,
            owner,
            LAYOUT_HTML,
            "unused summary context",
            NEW_BODY_ID,
            NEW_SUMMARY_ID,
            &assets,
        )
        .unwrap()
        .bind_layout(
            body_upload(LAYOUT_HTML, "fixture.layout"),
            vec![uploaded(&assets[1], "fixture.added", "fixture.added_thumb")],
        )
        .unwrap()
    }

    #[test]
    fn favorites_layout_reorders_and_removes_only_selected_rows_and_preserves_text() {
        let owner = "owner-fixture";
        let prior = layout_prior(owner);
        let device = [16; 16];
        assert!(FavoriteNoteRevision::can_edit_layout(&prior, owner));
        let plan = layout_plan(&prior, owner);
        let xml = plan.revised_xml(owner, &device).unwrap();
        assert_eq!(plan.id(), prior.id);
        assert!(xml.contains(OLD_VIDEO) && xml.contains(MEDIA) && !xml.contains("fixture.removed"));
        assert!(xml.contains("<!-- preserve host whitespace -->"));
        assert!(xml.contains("<version >8</version>"));
        assert!(xml.contains("<datalist count='5'>"));
        assert!(xml.contains("<taglist><tag>preserve &amp; exactly</tag></taglist>"));
        assert!(xml.contains("<desc>before &#38; note</desc>"));
        assert!(xml.contains("<datadesc>before &#38; note</datadesc>"));
        assert!(!xml.contains("unused summary context"));
        assert!(xml.find(OLD_VIDEO) < xml.find("fixture.added"));
        assert!(xml.find("fixture.added_thumb") < xml.find(MEDIA));
        assert!(xml.contains(NEW_SUMMARY_ID) && xml.contains(NEW_ASSET_ID));
        for (revised, expected) in [
            (xml.to_string(), true),
            (xml.replace(OLD_VIDEO, OLD_REMOVE), false),
            (
                xml.replace("fixture.added_thumb", "fixture.other_thumb"),
                false,
            ),
            (xml.replace(MEDIA, ""), false),
            (
                xml.replace(OLD_VIDEO, "@SWAP@")
                    .replace(MEDIA, OLD_VIDEO)
                    .replace("@SWAP@", MEDIA),
                false,
            ),
        ] {
            let detail = Detail {
                content: revised.into_bytes(),
                ..prior
            };
            assert_eq!(plan.matches_readback(&detail, owner, &device), expected);
        }
        let edit = FavoriteNoteRevision::prepare_layout(
            &prior,
            owner,
            EMPTY_LAYOUT_HTML,
            "",
            NEW_BODY_ID,
            NEW_SUMMARY_ID,
            &[],
        )
        .unwrap()
        .bind_layout(
            body_upload(EMPTY_LAYOUT_HTML, "fixture.nomedia"),
            Vec::new(),
        )
        .unwrap();
        let xml = edit.revised_xml(owner, &device).unwrap();
        assert!(xml.contains("<datalist count='2'>"));
        assert!(!xml.contains("htmlid='WeNote_1'"));
        assert!(!xml.contains("fixture.video"));
        assert!(!xml.contains("fixture.removed"));
    }

    #[test]
    fn favorites_layout_rejects_unreviewed_rows_wrong_order_and_unacknowledged_assets() {
        let owner = "owner-fixture";
        let prior = layout_prior(owner);
        let prepare = |assets: &[FavoriteNoteLayoutAsset]| {
            FavoriteNoteRevision::prepare_layout(
                &prior,
                owner,
                TWO_ADDITIONS_HTML,
                "",
                NEW_BODY_ID,
                NEW_SUMMARY_ID,
                assets,
            )
        };
        for bad in [
            vec![existing("WeNote_1"), existing("WeNote_1")],
            vec![existing("WeNote_7")],
            vec![addition(
                "WeNote_9",
                NEW_ASSET_ID,
                MixedNoteMediaKind::Image,
            )],
            vec![addition(
                "WeNote_8",
                "55555555555555555555555555555555",
                MixedNoteMediaKind::Video,
            )],
            vec![addition("WeNote_8", NEW_BODY_ID, MixedNoteMediaKind::Image)],
        ] {
            assert!(prepare(&bad).is_err());
        }
        let assets = [
            addition("WeNote_8", NEW_ASSET_ID, MixedNoteMediaKind::Image),
            addition(
                "WeNote_2",
                "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
                MixedNoteMediaKind::Video,
            ),
        ];
        let src = || uploaded(&assets[0], "fixture.added", "fixture.added_thumb");
        let other = || uploaded(&assets[1], "fixture.added2", "fixture.added_thumb2");
        for bad in [
            vec![],
            vec![src()],
            vec![other(), src()],
            vec![src(), other(), src()],
            vec![
                src(),
                uploaded(&assets[1], "fixture.removed", "fixture.added_thumb2"),
            ],
            vec![
                src(),
                uploaded(&assets[1], "fixture.added_thumb", "fixture.added_thumb2"),
            ],
        ] {
            assert!(prepare(&assets)
                .unwrap()
                .bind_layout(body_upload(TWO_ADDITIONS_HTML, "fixture.layout"), bad)
                .is_err());
        }
        assert!(prepare(&assets)
            .unwrap()
            .bind_layout(
                body_upload(TWO_ADDITIONS_HTML, "fixture.video"),
                vec![src(), other()]
            )
            .is_err());
        assert!(prepare(&assets)
            .unwrap()
            .bind_layout(
                body_upload(NEW_HTML, "fixture.different"),
                vec![src(), other()]
            )
            .is_err());
        assert!(prepare(&assets)
            .unwrap()
            .bind(body_upload(TWO_ADDITIONS_HTML, "fixture.layout"))
            .is_err());
        assert!(prepare(&assets)
            .unwrap()
            .bind_layout(
                body_upload(TWO_ADDITIONS_HTML, "fixture.layout"),
                vec![src(), other()]
            )
            .is_ok());
        let malformed = String::from_utf8(prior.content.clone())
            .unwrap()
            .replace("fixture.video", "https://example.invalid/clip");
        let prior = Detail {
            content: malformed.into_bytes(),
            ..prior
        };
        assert!(FavoriteNoteRevision::can_edit(&prior, owner));
        assert!(!FavoriteNoteRevision::can_edit_layout(&prior, owner));
    }

    #[test]
    fn favorites_layout_appends_to_a_plain_prior_note_without_inventing_count() {
        let owner = "owner-fixture";
        let prior = prior(owner, "");
        let content = String::from_utf8(prior.content)
            .unwrap()
            .replace("count='3'", "")
            .replace(MEDIA, "")
            .into_bytes();
        let prior = Detail {
            content,
            id: prior.id,
            sequence: prior.sequence,
            updated: prior.updated,
            deleted: prior.deleted,
        };
        let assets = [
            addition("WeNote_8", NEW_ASSET_ID, MixedNoteMediaKind::Image),
            addition(
                "WeNote_2",
                "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
                MixedNoteMediaKind::Video,
            ),
        ];
        let plan = FavoriteNoteRevision::prepare_layout(
            &prior,
            owner,
            TWO_ADDITIONS_HTML,
            "",
            NEW_BODY_ID,
            NEW_SUMMARY_ID,
            &assets,
        )
        .unwrap()
        .bind_layout(
            body_upload(TWO_ADDITIONS_HTML, "fixture.layout"),
            vec![
                uploaded(&assets[0], "fixture.image", "fixture.image_thumb"),
                uploaded(&assets[1], "fixture.clip", "fixture.clip_thumb"),
            ],
        )
        .unwrap();
        let xml = plan.revised_xml(owner, &[16; 16]).unwrap();
        assert!(xml.contains("<datalist >"));
        assert!(!xml.contains("count="));
        assert!(xml.find("<datadesc>") < xml.find("fixture.image"));
        assert!(xml.find("fixture.image_thumb") < xml.find("fixture.clip"));
    }

    #[test]
    fn favorite_note_revision_preserves_unrelated_xml_and_binds_readback() {
        let owner = "owner-fixture";
        let device = [13; 16];
        for old_device in ["", "<deviceid>AQEBAQEBAQEBAQEBAQEBAQ==</deviceid>"] {
            let prior = prior(owner, old_device);
            assert!(FavoriteNoteRevision::can_edit(&prior, owner));
            let plan = plan(&prior, owner);
            assert!(plan.matches_prior(&prior));
            let raw = plan.encode(&[8, 5], owner, &device).unwrap();
            assert!(plan.encode(&[8, 5], "other", &device).is_err());
            assert!(plan.encode(&[8, 5], owner, &[0; 15]).is_err());
            let f = p::decode(&raw).unwrap();
            assert_eq!(p::data(&f, 1).unwrap(), [8, 5]);
            assert_eq!(p::scalar(&f, 2).unwrap(), 42);
            assert_eq!(p::scalar(&f, 3).unwrap(), 1);
            assert_eq!(p::data(&f, 4).unwrap(), [8, 1, 16, 0]);
            assert_eq!(p::scalar(&f, 5).unwrap(), 0);
            assert!(p::optional_data(&f, 6).unwrap().is_none());
            let xml = std::str::from_utf8(p::data(&f, 7).unwrap()).unwrap();
            let expected_device = format!("<deviceid>{}</deviceid>", STANDARD.encode(device));
            let old_xml = std::str::from_utf8(&prior.content).unwrap();
            let expected = if old_device.is_empty() {
                old_xml.replacen("<source", &format!("{expected_device}<source"), 1)
            } else {
                old_xml.replace(old_device, &expected_device)
            };
            let key = hex::encode(plan.upload.revision_fields().unwrap().aes_key);
            let expected = expected
                .replace("<version >7</version>", "<version >8</version>")
                .replace("before &amp; note", "after &amp; reviewed")
                .replace("22222222222222222222222222222222", NEW_BODY_ID)
                .replace("33333333333333333333333333333333", NEW_SUMMARY_ID)
                .replace("fixture.old", "fixture.new")
                .replace("01010101010101010101010101010101", &key)
                .replace(
                    "<fullsize>148</fullsize>",
                    &format!("<fullsize>{}</fullsize>", NEW_HTML.len()),
                )
                .replace(
                    "12121212121212121212121212121212",
                    &hex::encode(crypto::md5_array(NEW_HTML)),
                )
                .replace(
                    "13131313131313131313131313131313",
                    &hex::encode(head256(NEW_HTML)),
                );
            assert_eq!(xml, expected);
            assert!(xml.contains(MEDIA));
            assert!(!plan.matches_readback(&prior, owner, &device));
            for (xml, expected) in [
                (
                    expected.replace("<datalist count='3'>\n", "<datalist count=\"3\">\n\t "),
                    true,
                ),
                (expected.replace("fixture.media", "changed.media"), false),
                (expected.replace("<version >8", "<version >9"), false),
                (expected.replace("after &amp; reviewed", "different"), false),
                (
                    expected.replace("preserve &amp; exactly", "removed tag"),
                    false,
                ),
                (expected.replace("fixture.new", "not.acknowledged"), false),
            ] {
                let readback = Detail {
                    id: prior.id,
                    updated: prior.updated + 1,
                    sequence: prior.sequence + 1,
                    deleted: false,
                    content: xml.into_bytes(),
                };
                assert_eq!(plan.matches_readback(&readback, owner, &device), expected);
            }
        }
    }

    #[test]
    fn favorite_note_revision_rejects_wrong_owner_unsupported_shape_or_unbound_receipt() {
        let prior = prior("owner-fixture", "");
        assert!(!FavoriteNoteRevision::can_edit(&prior, "other"));
        let old_xml = std::str::from_utf8(&prior.content).unwrap();
        for (old, new) in [
            (".htm", ".md"),
            ("type='18'", "type='1'"),
            ("sourcetype='6'", "sourcetype='1'"),
            ("<version >7</version>", "<version>4294967295</version>"),
            (
                "<version >7</version>",
                "<version>7</version><version>7</version>",
            ),
            (
                "<version >7</version>",
                "<deviceid>not base64</deviceid><version>7</version>",
            ),
            ("fixture.old", "https://example.invalid/old"),
            ("htmlid='WeNote_1'", "htmlid='-1'"),
            ("<head256md5>", "<other/><head256md5>"),
        ] {
            let content = old_xml.replace(old, new).into_bytes();
            assert!(
                !FavoriteNoteRevision::can_edit(&Detail { content, ..prior }, "owner-fixture"),
                "{new}"
            );
        }
        let digest = crypto::md5_array(NEW_HTML);
        let bytes = NEW_HTML.len() as u32;
        for upload in [
            NoteDocumentUpload::from_completed_transfer(
                "fixture.new".into(),
                [1; 16],
                digest,
                bytes,
            )
            .unwrap(),
            NoteDocumentUpload::from_verified_storage_reply(
                "fixture.new".into(),
                [1; 16],
                digest,
                bytes,
                [0; 32],
            )
            .unwrap(),
            NoteDocumentUpload::from_verified_storage_reply(
                "fixture.old".into(),
                [1; 16],
                digest,
                bytes,
                crypto::sha256_array(NEW_HTML),
            )
            .unwrap(),
        ] {
            assert!(prepare(&prior, "owner-fixture").bind(upload).is_err());
        }
        for bad_id in [
            NEW_SUMMARY_ID,
            "44444444444444444444444444444444",
            "11111111111111111111111111111111",
        ] {
            assert!(FavoriteNoteRevision::prepare(
                &prior,
                "owner-fixture",
                NEW_HTML,
                NEW_SUMMARY,
                bad_id,
                NEW_SUMMARY_ID
            )
            .is_err());
        }
    }
}
