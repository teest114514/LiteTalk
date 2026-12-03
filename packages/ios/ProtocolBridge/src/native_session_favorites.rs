use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use std::collections::BTreeMap;
use wechat_protocol::favorites::{
    prepare_favorite_storage_media, prepare_favorite_storage_pdf, valid_favorite_pdf_name, Change,
    Detail, FavoriteDirectChatMediaSource, FavoriteNoteLayoutAsset, FavoriteNoteLocation,
    FavoriteNoteRevision, FavoriteSafeRoute, FavoriteStorageOriginalUpload,
    FavoriteStorageThumbnailUpload, FavoriteTagBatchStatus, MixedNoteBlock, MixedNoteDocument,
    MixedNoteMediaFormat, MixedNoteMediaKind, MixedNoteMediaRef, NoteRegistration,
    TextNoteDocument, UploadedFavoriteChatMedia, UploadedMixedNote, UploadedMixedNoteAttachment,
    UploadedTextNote, Write, BATCH_DELETE_LIMIT, BATCH_LIMIT, BATCH_TAG_LIMIT,
};

#[path = "native_session_favorite_content.rs"]
mod content;
#[path = "favorite_note_read.rs"]
mod note_read;
#[path = "favorite_note_upload.rs"]
mod note_upload;

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CloudFavoriteWrite {
    pub(crate) operation: String,
    pub(crate) kind: String,
    pub(crate) id: Option<u32>,
    pub(crate) sequence: Option<u32>,
    pub(crate) text: Option<String>,
    pub(crate) tags: Option<Vec<String>>,
    pub(crate) title: Option<String>,
    pub(crate) address: Option<String>,
    pub(crate) paragraphs: Option<Vec<String>>,
    edit_revision: Option<String>,
    replacements: Option<Vec<note_read::TextReplacement>>,
    todo_updates: Option<Vec<note_read::TodoStateChange>>,
    link_updates: Option<Vec<note_read::LinkReplacement>>,
    link_additions: Option<Vec<note_read::LinkAddition>>,
    link_removals: Option<Vec<note_read::LinkRemoval>>,
    paragraph_insertions: Option<Vec<note_read::ParagraphInsertion>>,
    paragraph_removals: Option<Vec<u8>>,
    block_insertions: Option<Vec<note_read::NoteBlockInsertion>>,
    block_removals: Option<Vec<u8>>,
    targets: Option<Vec<CloudFavoriteMutationTarget>>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct CloudFavoriteMutationTarget {
    id: u32,
    sequence: u32,
}

fn batch_targets(command: &CloudFavoriteWrite, limit: usize) -> Option<Vec<(u32, u32)>> {
    let targets = command.targets.as_deref()?;
    if !(2..=limit).contains(&targets.len())
        || !targets
            .iter()
            .all(|target| target.id > 0 && target.sequence > 0)
        || !targets.windows(2).all(|pair| pair[0].id < pair[1].id)
        || command.id.is_some()
        || command.sequence.is_some()
        || command.text.is_some()
        || command.title.is_some()
        || command.address.is_some()
        || command.paragraphs.is_some()
        || command.edit_revision.is_some()
        || command.replacements.is_some()
        || command.todo_updates.is_some()
        || command.link_updates.is_some()
        || command.link_additions.is_some()
        || command.link_removals.is_some()
        || command.paragraph_insertions.is_some()
        || command.paragraph_removals.is_some()
        || command.block_insertions.is_some()
        || command.block_removals.is_some()
    {
        return None;
    }
    Some(
        targets
            .iter()
            .map(|target| (target.id, target.sequence))
            .collect(),
    )
}

fn delete_batch_targets(command: &CloudFavoriteWrite) -> Option<Vec<(u32, u32)>> {
    (command.kind == "delete_batch" && command.tags.is_none()).then_some(())?;
    batch_targets(command, BATCH_DELETE_LIMIT)
}

fn add_tags_batch_targets(command: &CloudFavoriteWrite) -> Option<Vec<(u32, u32)>> {
    let tags = command.tags.as_deref()?;
    let mut unique = std::collections::BTreeSet::new();
    if command.kind != "add_tags_batch"
        || !(1..=12).contains(&tags.len())
        || !tags.iter().all(|tag| {
            !tag.is_empty()
                && tag.len() <= 80
                && tag.trim() == tag
                && !tag
                    .chars()
                    .any(|c| c.is_control() || matches!(c, ',' | '，'))
                && unique.insert(tag)
        })
    {
        return None;
    }
    batch_targets(command, BATCH_TAG_LIMIT)
}

fn tag_batch_status(status: FavoriteTagBatchStatus) -> &'static str {
    match status {
        FavoriteTagBatchStatus::Confirmed => "confirmed",
        FavoriteTagBatchStatus::Unchanged => "unchanged",
        FavoriteTagBatchStatus::Rejected => "rejected",
        FavoriteTagBatchStatus::NotSubmitted => "not_submitted",
        FavoriteTagBatchStatus::NeedsReview => "needs_review",
    }
}

enum ReviewedNoteChange<'a> {
    Text(&'a [note_read::TextReplacement]),
    Todo(&'a [note_read::TodoStateChange]),
    Links(&'a [note_read::LinkReplacement]),
    LinkStructure {
        additions: &'a [note_read::LinkAddition],
        removals: &'a [note_read::LinkRemoval],
    },
    Paragraphs {
        insertions: &'a [note_read::ParagraphInsertion],
        removals: &'a [u8],
    },
    Blocks {
        insertions: &'a [note_read::NoteBlockInsertion],
        removals: &'a [u8],
    },
}

/// Redacted checkpoints for one explicit creation, never a transport error
/// string. A failed registration after an upload does not clear the write fence.
#[derive(Clone, Copy)]
enum NoteSaveIssue {
    InvalidNote,
    LocationNotVerified,
    UploadRouteUnavailable,
    VideoRouteUnavailable,
    MediaUploadFailed,
    BodyUploadFailed,
    RegistrationNotSent,
    RegistrationRefused,
    RegistrationResourcesRefused,
    RegistrationUnconfirmed,
    ReadbackUnconfirmed,
}

impl NoteSaveIssue {
    fn label(self) -> &'static str {
        match self {
            Self::InvalidNote => "invalid_note",
            Self::LocationNotVerified => "location_not_verified",
            Self::UploadRouteUnavailable => "upload_route_unavailable",
            Self::VideoRouteUnavailable => "video_route_unavailable",
            Self::MediaUploadFailed => "media_upload_failed",
            Self::BodyUploadFailed => "body_upload_failed",
            Self::RegistrationNotSent => "registration_not_sent",
            Self::RegistrationRefused => "registration_refused",
            Self::RegistrationResourcesRefused => "registration_resources_refused",
            Self::RegistrationUnconfirmed => "registration_unconfirmed",
            Self::ReadbackUnconfirmed => "readback_unconfirmed",
        }
    }
}

struct NoteSaveResult {
    outcome: &'static str,
    id: Option<u32>,
    issue: Option<NoteSaveIssue>,
}

impl NoteSaveResult {
    fn not_submitted(issue: NoteSaveIssue) -> Self {
        Self {
            outcome: "not_submitted",
            id: None,
            issue: Some(issue),
        }
    }

    fn needs_review(issue: NoteSaveIssue) -> Self {
        Self {
            outcome: "needs_review",
            id: None,
            issue: Some(issue),
        }
    }

    fn transfer_failure(issue: NoteSaveIssue, handed_off: bool) -> Self {
        if handed_off {
            Self::needs_review(issue)
        } else {
            Self::not_submitted(issue)
        }
    }

    fn registration(result: anyhow::Result<NoteRegistration>) -> Self {
        match result {
            Ok(NoteRegistration::Confirmed { id }) => Self {
                outcome: "accepted",
                id: Some(id),
                issue: None,
            },
            Ok(NoteRegistration::AwaitingReadback { id }) => Self {
                id: Some(id),
                ..Self::needs_review(NoteSaveIssue::ReadbackUnconfirmed)
            },
            Err(err) if err.is::<NativeRequestNotSubmitted>() => {
                Self::needs_review(NoteSaveIssue::RegistrationNotSent)
            }
            Err(err) => {
                let issue =
                    match ServiceRejected::find(&err).filter(|v| v.service == Service::Favorites) {
                        Some(rejected) if rejected.code == -399 => {
                            NoteSaveIssue::RegistrationResourcesRefused
                        }
                        Some(_) => NoteSaveIssue::RegistrationRefused,
                        None => NoteSaveIssue::RegistrationUnconfirmed,
                    };
                Self::needs_review(issue)
            }
        }
    }

    fn reply(self, account: &str) -> serde_json::Value {
        let mut result = serde_json::json!({"outcome":self.outcome,"id":self.id});
        if let Some(issue) = self.issue {
            result["noteSaveIssue"] = issue.label().into();
        }
        serde_json::json!({"kind":"cloud_favorite_write","account":account,"cloudFavoriteWrite":result})
    }
}

/// Only redacted evidence from the inline AddFav submission. The write
/// outcome and review fence do not depend on these optional labels.
#[derive(Clone, Copy, serde::Serialize)]
#[serde(rename_all = "snake_case")]
enum InlineSaveIssue {
    RegistrationRefused,
    RegistrationResourcesRefused,
    RegistrationUnconfirmed,
    ReadbackUnconfirmed,
}

fn inline_save_issue(
    inline_save: bool,
    handed_off: bool,
    result: &anyhow::Result<NoteRegistration>,
) -> Option<InlineSaveIssue> {
    if !inline_save || !handed_off {
        return None;
    }
    match result {
        Ok(NoteRegistration::AwaitingReadback { id }) if *id > 0 => {
            Some(InlineSaveIssue::ReadbackUnconfirmed)
        }
        Err(error) if !error.is::<NativeRequestNotSubmitted>() => {
            let rejection =
                ServiceRejected::find(error).filter(|result| result.service == Service::Favorites);
            Some(match rejection {
                Some(result) if result.code == -399 => {
                    InlineSaveIssue::RegistrationResourcesRefused
                }
                Some(_) => InlineSaveIssue::RegistrationRefused,
                None => InlineSaveIssue::RegistrationUnconfirmed,
            })
        }
        _ => None,
    }
}

impl ReviewedNoteChange<'_> {
    fn permitted(&self, prior: &Detail, owner: &str) -> bool {
        match self {
            Self::Text(_) => {
                FavoriteNoteRevision::can_edit(prior, owner)
                    || FavoriteNoteRevision::can_replace_text_preserving_voice(prior, owner)
            }
            Self::Todo(changes) => {
                FavoriteNoteRevision::can_toggle_todos(prior, owner)
                    && (!changes.iter().any(|change| change.text.is_some())
                        || FavoriteNoteRevision::can_edit(prior, owner))
            }
            Self::Links(_) => {
                (1..u32::MAX).contains(&prior.sequence)
                    && FavoriteNoteRevision::can_edit(prior, owner)
            }
            Self::LinkStructure { .. } => FavoriteNoteRevision::can_structure_links(prior, owner),
            Self::Paragraphs { .. } => FavoriteNoteRevision::can_structure_paragraphs(prior, owner),
            Self::Blocks { .. } => FavoriteNoteRevision::can_structure_blocks(prior, owner),
        }
    }
}

fn note_revision_input(
    command: &CloudFavoriteWrite,
) -> Option<(u32, u32, &str, ReviewedNoteChange<'_>)> {
    let (id, sequence, token) = (
        command.id?,
        command.sequence?,
        command.edit_revision.as_deref()?,
    );
    if id == 0
        || sequence == 0
        || token.len() != 64
        || !token
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
        || command.title.is_some()
        || command.text.is_some()
        || command.address.is_some()
        || command.tags.is_some()
        || command.paragraphs.is_some()
        || command.targets.is_some()
    {
        return None;
    }
    if command.kind == "edit_note_blocks" {
        let insertions = command.block_insertions.as_deref()?;
        let removals = command.block_removals.as_deref()?;
        if sequence == u32::MAX
            || command.replacements.is_some()
            || command.todo_updates.is_some()
            || command.link_updates.is_some()
            || command.link_additions.is_some()
            || command.link_removals.is_some()
            || command.paragraph_insertions.is_some()
            || command.paragraph_removals.is_some()
            || !note_read::valid_block_structure(insertions, removals)
        {
            return None;
        }
        return Some((
            id,
            sequence,
            token,
            ReviewedNoteChange::Blocks {
                insertions,
                removals,
            },
        ));
    }
    if command.block_insertions.is_some() || command.block_removals.is_some() {
        return None;
    }
    let change = match (
        command.kind.as_str(),
        command.replacements.as_deref(),
        command.todo_updates.as_deref(),
        command.link_updates.as_deref(),
        command.link_additions.as_deref(),
        command.link_removals.as_deref(),
        command.paragraph_insertions.as_deref(),
        command.paragraph_removals.as_deref(),
    ) {
        ("edit_note", Some(replacements), None, None, None, None, None, None)
            if note_read::valid_replacements(replacements) =>
        {
            ReviewedNoteChange::Text(replacements)
        }
        ("edit_note_todos", None, Some(changes), None, None, None, None, None)
            if note_read::valid_todo_changes(changes) =>
        {
            ReviewedNoteChange::Todo(changes)
        }
        ("edit_note_links", None, None, Some(changes), None, None, None, None)
            if sequence < u32::MAX && note_read::valid_link_replacements(changes) =>
        {
            ReviewedNoteChange::Links(changes)
        }
        (
            "edit_note_link_structure",
            None,
            None,
            None,
            Some(additions),
            Some(removals),
            None,
            None,
        ) if sequence < u32::MAX && note_read::valid_link_structure(additions, removals) => {
            ReviewedNoteChange::LinkStructure {
                additions,
                removals,
            }
        }
        (
            "edit_note_paragraphs",
            None,
            None,
            None,
            None,
            None,
            Some(insertions),
            Some(removals),
        ) if sequence < u32::MAX && note_read::valid_paragraph_structure(insertions, removals) => {
            ReviewedNoteChange::Paragraphs {
                insertions,
                removals,
            }
        }
        _ => return None,
    };
    Some((id, sequence, token, change))
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CloudFavoriteTagIndexTarget {
    id: u32,
    sequence: u32,
}

pub(crate) const FAVORITE_MIXED_MAX_INPUT: usize = 64 * 1024 * 1024;
const FAVORITE_IMAGE_CAP: usize = 16 * 1024 * 1024;
pub(crate) const FAVORITE_VIDEO_CAP: usize = 24 * 1024 * 1024;
const FAVORITE_PDF_CAP: usize = 24 * 1024 * 1024;
const FAVORITE_THUMB_CAP: usize = 256 * 1024;

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CloudFavoriteMixedWrite {
    pub(crate) account: String,
    pub(crate) generation: u64,
    operation: String,
    kind: String,
    title: String,
    blocks: Vec<MixedBlockInput>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CloudFavoriteLayoutWrite {
    account: String,
    generation: u64,
    operation: String,
    kind: String,
    id: u32,
    sequence: u32,
    edit_revision: String,
    layout: Vec<LayoutBlockInput>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CloudFavoriteChatVisualWrite {
    account: String,
    generation: u64,
    operation: String,
    kind: String,
    message_id: String,
    thread: String,
    direction: ChatVisualDirection,
    format: String,
    source_packet: String,
    source_sha256: String,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum ChatVisualDirection {
    Inbound,
    Outbound,
}

#[derive(serde::Deserialize)]
#[serde(untagged)]
pub(crate) enum CloudFavoriteBinaryWrite {
    Create(CloudFavoriteMixedWrite),
    Layout(CloudFavoriteLayoutWrite),
    ChatVisual(CloudFavoriteChatVisualWrite),
}

impl CloudFavoriteBinaryWrite {
    pub(crate) fn generation(&self) -> u64 {
        match self {
            Self::Create(command) => command.generation,
            Self::Layout(command) => command.generation,
            Self::ChatVisual(command) => command.generation,
        }
    }

    pub(crate) fn admits_blob_count(&self, count: usize) -> bool {
        if let Self::ChatVisual(command) = self {
            return command.kind == "save_chat_visual" && command.generation > 0 && count == 2;
        }
        count <= 32
            && (count != 0
                || match self {
                    Self::Layout(_) => true,
                    Self::Create(command) => command.blocks.iter().any(MixedBlockInput::structured),
                    Self::ChatVisual(_) => false,
                })
    }
}

#[derive(serde::Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum LayoutBlockInput {
    Existing {
        block: u8,
    },
    Location {
        id: u32,
        sequence: u32,
        location_revision: String,
    },
    Image {
        format: String,
        original: usize,
        thumbnail: usize,
    },
    Video {
        format: String,
        original: usize,
        thumbnail: usize,
    },
    File {
        format: String,
        name: String,
        original: usize,
    },
}

#[derive(serde::Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum MixedBlockInput {
    Text {
        text: String,
    },
    Link {
        text: String,
        address: String,
    },
    Todo {
        text: String,
        checked: bool,
    },
    Divider {},
    Location {
        id: u32,
        sequence: u32,
        location_revision: String,
    },
    Image {
        format: String,
        original: usize,
        thumbnail: usize,
    },
    Video {
        format: String,
        original: usize,
        thumbnail: usize,
    },
    File {
        format: String,
        name: String,
        original: usize,
    },
}

impl MixedBlockInput {
    fn structured(&self) -> bool {
        matches!(
            self,
            Self::Link { .. } | Self::Todo { .. } | Self::Divider {} | Self::Location { .. }
        )
    }
}

fn location_copy_revision(account: &str, detail: &Detail) -> String {
    note_read::edit_revision(
        account,
        detail.id,
        detail.sequence,
        &detail.content,
        b"favorite-location-copy-v1",
    )
}

fn standalone_original_revision(account: &str, detail: &Detail) -> String {
    note_read::edit_revision(
        account,
        detail.id,
        detail.sequence,
        &detail.content,
        b"favorite-standalone-original-v1",
    )
}

fn chat_record_revision(account: &str, detail: &Detail) -> String {
    note_read::edit_revision(
        account,
        detail.id,
        detail.sequence,
        &detail.content,
        b"favorite-chat-record-v1",
    )
}

fn chat_record_capability(account: &str, detail: &Detail) -> Option<String> {
    if detail.deleted || detail.id == 0 || detail.sequence == 0 {
        return None;
    }
    content::chat_record(&detail.content)?;
    Some(chat_record_revision(account, detail))
}

fn standalone_original_preview(account: &str, detail: &Detail) -> Option<serde_json::Value> {
    if detail.deleted || detail.id == 0 || detail.sequence == 0 {
        return None;
    }
    let asset = note_read::standalone_original(&detail.content)?;
    let mut projection = serde_json::json!({
        "kind":asset.public_kind(), "format":asset.format.label(),
        "byteCount":asset.len(), "revision":standalone_original_revision(account, detail)
    });
    if let Some(name) = asset.display_name() {
        projection["name"] = name.into();
    }
    if let Some(profile) = asset.public_profile() {
        projection["profile"] = profile.into();
    }
    Some(projection)
}

#[derive(Clone, Copy)]
enum FavoriteOriginalTarget<'a> {
    Note(u8),
    Standalone(&'a str),
    ChatRecordEntry(u8, &'a str),
}

impl FavoriteOriginalTarget<'_> {
    fn resolve(self, account: &str, detail: &Detail) -> Option<note_read::Original> {
        match self {
            Self::Note(position) => note_read::original(&detail.content, position),
            Self::Standalone(revision) => {
                if standalone_original_revision(account, detail) != revision {
                    return None;
                }
                note_read::standalone_original(&detail.content)
            }
            Self::ChatRecordEntry(entry, revision) => {
                if chat_record_revision(account, detail) != revision {
                    return None;
                }
                note_read::chat_record_original(&detail.content, entry)
            }
        }
    }
}

type LocationSources<'a> = BTreeMap<u32, (u32, &'a str)>;

fn record_location_source<'a>(
    sources: &mut LocationSources<'a>,
    id: u32,
    sequence: u32,
    revision: &'a str,
) -> Option<()> {
    if id == 0
        || sequence == 0
        || revision.len() != 64
        || !revision
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
    {
        return None;
    }
    let selected = (sequence, revision);
    if sources
        .insert(id, selected)
        .is_some_and(|prior| prior != selected)
    {
        return None;
    }
    Some(())
}

/// The control supplies identifiers and a reviewed revision only. Coordinates,
/// scale, POI information, formatting and type always come from the cloud.
fn location_sources(command: &CloudFavoriteMixedWrite) -> Option<LocationSources<'_>> {
    if command.kind != "save_mixed_note"
        || command.title.len() > 256
        || !(1..=64).contains(&command.blocks.len())
    {
        return None;
    }
    let mut sources = BTreeMap::new();
    let mut objects = 0;
    for block in &command.blocks {
        match block {
            MixedBlockInput::Location {
                id,
                sequence,
                location_revision,
            } => {
                record_location_source(&mut sources, *id, *sequence, location_revision)?;
                objects += 1;
            }
            MixedBlockInput::Image { .. }
            | MixedBlockInput::Video { .. }
            | MixedBlockInput::File { .. } => {
                objects += 1;
            }
            _ => {}
        }
    }
    (objects <= 16).then_some(sources)
}

fn layout_location_sources(command: &CloudFavoriteLayoutWrite) -> Option<LocationSources<'_>> {
    if command.kind != "edit_note_assets" || !(1..=64).contains(&command.layout.len()) {
        return None;
    }
    let mut sources = BTreeMap::new();
    let mut additions = 0;
    for slot in &command.layout {
        match slot {
            LayoutBlockInput::Existing { .. } => continue,
            LayoutBlockInput::Location {
                id,
                sequence,
                location_revision,
            } => {
                if *id == command.id {
                    return None;
                }
                record_location_source(&mut sources, *id, *sequence, location_revision)?;
            }
            _ => {}
        }
        additions += 1;
    }
    (additions <= 16).then_some(sources)
}

struct VerifiedLocationCopy {
    descriptor: FavoriteNoteLocation,
    preview: content::Location,
}

fn scoped_location_copy(
    account: &str,
    detail: &Detail,
    sequence: u32,
    reviewed: &str,
) -> Option<VerifiedLocationCopy> {
    if detail.deleted
        || detail.id == 0
        || detail.sequence == 0
        || detail.sequence != sequence
        || location_copy_revision(account, detail) != reviewed
    {
        return None;
    }
    Some(VerifiedLocationCopy {
        preview: content::location_copy_preview(&detail.content)?,
        descriptor: FavoriteNoteLocation::from_favorite_detail(detail).ok()?,
    })
}

/// Do not authorize a storage route or download just because an item still
/// has the same ID. Read only the exact revision requested by the caller.
fn scoped_note_body_source(
    detail: &Detail,
    id: u32,
    sequence: std::num::NonZeroU32,
) -> Option<note_read::Source> {
    if detail.deleted || id == 0 || detail.id != id || detail.sequence != sequence.get() {
        return None;
    }
    note_read::source(&detail.content)
}

struct MixedMediaInput<'a> {
    format: MixedNoteMediaFormat,
    original: &'a [u8],
    thumbnail: &'a [u8],
}

impl CloudFavoriteChatVisualWrite {
    fn validated_input<'a>(
        &self,
        media: &'a [&'a [u8]],
    ) -> Option<(u64, bool, MixedMediaInput<'a>)> {
        use crate::attachments::DownloadPlan;
        use sha2::{Digest, Sha256};
        if self.kind != "save_chat_visual" || self.generation == 0 || self.account == self.thread {
            return None;
        }
        let outgoing = matches!(self.direction, ChatVisualDirection::Outbound);
        let id = self.message_id.parse::<u64>().ok()?;
        if id == 0
            || id.to_string() != self.message_id
            || self.source_packet.len() > crate::pictures::MAX_PACKET.div_ceil(3) * 4
            || !crate::file_send::digest_shape(&self.source_sha256)
        {
            return None;
        }
        let [original, thumbnail] = media else {
            return None;
        };
        let (format, message_type, limit) = match self.format.as_str() {
            "jpg" => (MixedNoteMediaFormat::Jpeg, 3, FAVORITE_IMAGE_CAP),
            "png" => (MixedNoteMediaFormat::Png, 3, FAVORITE_IMAGE_CAP),
            "mp4" => (MixedNoteMediaFormat::Mp4, 43, FAVORITE_VIDEO_CAP),
            _ => return None,
        };
        if !(1..=limit).contains(&original.len())
            || !(1..=FAVORITE_THUMB_CAP).contains(&thumbnail.len())
        {
            return None;
        }
        let packet = STANDARD.decode(&self.source_packet).ok()?;
        let message = wire::decode_add_message(&packet, &self.account).ok()?;
        let (sender, receiver) = if outgoing {
            (self.account.as_str(), self.thread.as_str())
        } else {
            (self.thread.as_str(), self.account.as_str())
        };
        if message.from != sender
            || message.to != receiver
            || message.peer != self.thread
            || message.message_type != message_type
            || message.outgoing != outgoing
            || message.server_message_id.as_deref() != Some(self.message_id.as_str())
        {
            return None;
        }
        let plan = if message_type == 3 {
            crate::pictures::original_plan(&packet, &self.account, &self.thread, &self.message_id)
        } else {
            crate::videos::plan_for(
                &packet,
                &self.account,
                &self.thread,
                &self.message_id,
                crate::videos::CopyKind::Original,
            )
        }?;
        let DownloadPlan::Cdn(original_plan) = plan else {
            return None;
        };
        if original_plan.expected_bytes != Some(original.len() as u64)
            || !original_plan.expected_md5.as_deref().is_some_and(|md5| {
                md5 != "00000000000000000000000000000000"
                    && md5.eq_ignore_ascii_case(&note_upload::lower_md5(original))
            })
            || self.source_sha256 != format!("{:x}", Sha256::digest(original))
        {
            return None;
        }
        Some((
            id,
            outgoing,
            MixedMediaInput {
                format,
                original,
                thumbnail,
            },
        ))
    }
}

enum ReviewedNoteAsset<'bytes, 'name> {
    Visual(MixedMediaInput<'bytes>),
    Pdf {
        name: &'name str,
        original: &'bytes [u8],
    },
}

enum PreparedNoteAsset<'a, 'name> {
    Visual(
        FavoriteStorageOriginalUpload<'a>,
        FavoriteStorageThumbnailUpload<'a>,
    ),
    Pdf(&'name str, FavoriteStorageOriginalUpload<'a>),
}

impl<'bytes, 'name> ReviewedNoteAsset<'bytes, 'name> {
    fn kind(&self) -> MixedNoteMediaKind {
        match self {
            Self::Pdf { .. } => MixedNoteMediaKind::File,
            Self::Visual(v) if v.format == MixedNoteMediaFormat::Mp4 => MixedNoteMediaKind::Video,
            Self::Visual(_) => MixedNoteMediaKind::Image,
        }
    }

    fn prepare<'route>(
        &self,
        route: &'route FavoriteSafeRoute,
        data_id: &str,
    ) -> anyhow::Result<PreparedNoteAsset<'route, 'name>>
    where
        'bytes: 'route,
    {
        match self {
            Self::Visual(media) => {
                let (original, thumb) = prepare_favorite_storage_media(
                    route,
                    data_id,
                    media.format,
                    media.original,
                    media.thumbnail,
                )?;
                Ok(PreparedNoteAsset::Visual(original, thumb))
            }
            Self::Pdf { name, original } => {
                let original = prepare_favorite_storage_pdf(route, data_id, original)?;
                Ok(PreparedNoteAsset::Pdf(name, original))
            }
        }
    }
}

impl PreparedNoteAsset<'_, '_> {
    async fn upload(
        self,
        route: &FavoriteSafeRoute,
        reference: &MixedNoteMediaRef,
        data_id: String,
        current: &impl Fn() -> bool,
        dispatched: &AtomicBool,
    ) -> anyhow::Result<UploadedMixedNoteAttachment> {
        match self {
            Self::Visual(original, thumb) => {
                let (original, thumb) =
                    note_upload::send_media(route, original, thumb, current, dispatched).await?;
                UploadedMixedNoteAttachment::bind(reference, data_id, original, thumb)
            }
            Self::Pdf(name, original) => {
                let original = note_upload::send_pdf(route, original, current, dispatched).await?;
                UploadedMixedNoteAttachment::bind_file(
                    reference,
                    data_id,
                    name.to_owned(),
                    original,
                )
            }
        }
    }
}

fn reviewed_pdf<'bytes, 'name>(
    name: &'name str,
    format: &str,
    original: usize,
    offset: usize,
    media: &[&'bytes [u8]],
) -> anyhow::Result<(&'bytes [u8], ReviewedNoteAsset<'bytes, 'name>)> {
    anyhow::ensure!(
        original == offset && format == "pdf" && valid_favorite_pdf_name(name),
        "Invalid reviewed Favorite PDF identity"
    );
    let original = *media
        .get(offset)
        .ok_or_else(|| anyhow::anyhow!("Missing reviewed Favorite PDF"))?;
    anyhow::ensure!(
        (256..=FAVORITE_PDF_CAP).contains(&original.len()),
        "Favorite PDF exceeds limits"
    );
    Ok((original, ReviewedNoteAsset::Pdf { name, original }))
}

fn layout_input<'bytes, 'name>(
    command: &'name CloudFavoriteLayoutWrite,
    media: &[&'bytes [u8]],
    resolved_locations: &BTreeMap<u32, VerifiedLocationCopy>,
) -> anyhow::Result<(
    Vec<note_read::LayoutSlot>,
    Vec<ReviewedNoteAsset<'bytes, 'name>>,
)> {
    use anyhow::ensure;
    ensure!(
        command.kind == "edit_note_assets"
            && (1..=64).contains(&command.layout.len())
            && media.len() <= 32,
        "Invalid Favorite note layout shape"
    );
    let mut slots = Vec::with_capacity(command.layout.len());
    let mut inputs = Vec::with_capacity(media.len().min(16));
    let mut offset = 0;
    let mut total = 0;
    let mut additions = 0;
    for item in &command.layout {
        if !matches!(item, LayoutBlockInput::Existing { .. }) {
            additions += 1;
            ensure!(additions <= 16, "Too many favorite layout additions");
        }
        let (kind, format, original, thumbnail, cap) = match item {
            LayoutBlockInput::Existing { block } => {
                ensure!(*block < 64, "Favorite layout block exceeds bounds");
                slots.push(note_read::LayoutSlot::Keep(*block));
                continue;
            }
            LayoutBlockInput::Location { id, .. } => {
                let location = resolved_locations.get(id).ok_or_else(|| {
                    anyhow::anyhow!("Missing verified favorite location for this layout")
                })?;
                slots.push(note_read::LayoutSlot::NewLocation(location.preview.clone()));
                continue;
            }
            LayoutBlockInput::Image {
                format,
                original,
                thumbnail,
            } => {
                let format = match format.as_str() {
                    "jpg" => MixedNoteMediaFormat::Jpeg,
                    "png" => MixedNoteMediaFormat::Png,
                    _ => anyhow::bail!("Unsupported Favorite original image format"),
                };
                (
                    MixedNoteMediaKind::Image,
                    format,
                    *original,
                    *thumbnail,
                    FAVORITE_IMAGE_CAP,
                )
            }
            LayoutBlockInput::Video {
                format,
                original,
                thumbnail,
            } => {
                ensure!(
                    format == "mp4",
                    "Unsupported Favorite original video format"
                );
                (
                    MixedNoteMediaKind::Video,
                    MixedNoteMediaFormat::Mp4,
                    *original,
                    *thumbnail,
                    FAVORITE_VIDEO_CAP,
                )
            }
            LayoutBlockInput::File {
                format,
                name,
                original,
            } => {
                ensure!(inputs.len() < 16, "Too many Favorite PDF additions");
                let (original, reviewed) = reviewed_pdf(name, format, *original, offset, media)?;
                total += original.len();
                ensure!(
                    total <= FAVORITE_MIXED_MAX_INPUT,
                    "Favorite media exceeds aggregate size limit"
                );
                slots.push(note_read::LayoutSlot::NewPdf {
                    title: name.clone(),
                    byte_count: original.len() as u32,
                });
                inputs.push(reviewed);
                offset += 1;
                continue;
            }
        };
        ensure!(
            inputs.len() < 16
                && offset + 1 < media.len()
                && original == offset
                && thumbnail == offset + 1,
            "Favorite media buffers do not match the layout"
        );
        let (original, thumbnail) = (media[original], media[thumbnail]);
        ensure!(
            (1..=cap).contains(&original.len())
                && (1..=FAVORITE_THUMB_CAP).contains(&thumbnail.len()),
            "Favorite attachment exceeds its budget"
        );
        total += original.len() + thumbnail.len();
        ensure!(
            total <= FAVORITE_MIXED_MAX_INPUT,
            "Favorite media exceeds aggregate size limit"
        );
        slots.push(note_read::LayoutSlot::New(kind));
        inputs.push(ReviewedNoteAsset::Visual(MixedMediaInput {
            format,
            original,
            thumbnail,
        }));
        offset += 2;
    }
    ensure!(
        media.len() == offset,
        "Unreviewed Favorite attachment buffer"
    );
    Ok((slots, inputs))
}

fn mixed_input<'bytes, 'name>(
    command: &'name CloudFavoriteMixedWrite,
    media: &[&'bytes [u8]],
    resolved_locations: &BTreeMap<u32, VerifiedLocationCopy>,
) -> anyhow::Result<(MixedNoteDocument, Vec<ReviewedNoteAsset<'bytes, 'name>>)> {
    use anyhow::ensure;
    ensure!(
        command.kind == "save_mixed_note"
            && command.title.len() <= 256
            && (1..=64).contains(&command.blocks.len())
            && media.len() <= 32,
        "Invalid mixed Favorite input shape"
    );
    let mut bytes = command.title.len();
    let mut media_bytes = 0;
    let mut attachments = Vec::with_capacity(media.len().min(16));
    let mut blocks = Vec::with_capacity(command.blocks.len());
    let mut offset = 0;
    for block in &command.blocks {
        if let MixedBlockInput::File {
            format,
            name,
            original,
        } = block
        {
            ensure!(attachments.len() < 16, "Too many Favorite PDF attachments");
            let (original, reviewed) = reviewed_pdf(name, format, *original, offset, media)?;
            media_bytes += original.len();
            ensure!(
                media_bytes <= FAVORITE_MIXED_MAX_INPUT,
                "Favorite media exceeds combined limit"
            );
            attachments.push(reviewed);
            blocks.push(MixedNoteBlock::File);
            offset += 1;
            continue;
        }
        let (format, original, thumbnail, limit, next) = match block {
            MixedBlockInput::Text { text } => {
                bytes = bytes
                    .checked_add(text.len())
                    .filter(|&v| v <= 8192)
                    .ok_or_else(|| anyhow::anyhow!("Mixed Favorite text exceeds limit"))?;
                blocks.push(MixedNoteBlock::Text(text.clone()));
                continue;
            }
            MixedBlockInput::Link { text, address } => {
                bytes = bytes
                    .checked_add(text.len())
                    .and_then(|n| n.checked_add(address.len()))
                    .filter(|&v| v <= 8192)
                    .ok_or_else(|| anyhow::anyhow!("Mixed Favorite text exceeds limit"))?;
                blocks.push(MixedNoteBlock::Link {
                    text: text.clone(),
                    address: address.clone(),
                });
                continue;
            }
            MixedBlockInput::Todo { text, checked } => {
                bytes = bytes
                    .checked_add(text.len())
                    .filter(|&v| v <= 8192)
                    .ok_or_else(|| anyhow::anyhow!("Mixed Favorite text exceeds limit"))?;
                blocks.push(MixedNoteBlock::Todo {
                    text: text.clone(),
                    checked: *checked,
                });
                continue;
            }
            MixedBlockInput::Divider {} => {
                blocks.push(MixedNoteBlock::Divider);
                continue;
            }
            MixedBlockInput::Location { id, .. } => {
                let location = resolved_locations
                    .get(id)
                    .ok_or_else(|| anyhow::anyhow!("Missing verified favorite location"))?;
                blocks.push(MixedNoteBlock::Location(location.descriptor.clone()));
                continue;
            }
            MixedBlockInput::Image {
                format,
                original,
                thumbnail,
            } => {
                let format = match format.as_str() {
                    "jpg" => MixedNoteMediaFormat::Jpeg,
                    "png" => MixedNoteMediaFormat::Png,
                    _ => anyhow::bail!("Unsupported Favorite original image format"),
                };
                (
                    format,
                    original,
                    thumbnail,
                    FAVORITE_IMAGE_CAP,
                    MixedNoteBlock::Image,
                )
            }
            MixedBlockInput::Video {
                format,
                original,
                thumbnail,
            } => {
                ensure!(
                    format == "mp4",
                    "Unsupported Favorite original video format"
                );
                (
                    MixedNoteMediaFormat::Mp4,
                    original,
                    thumbnail,
                    FAVORITE_VIDEO_CAP,
                    MixedNoteBlock::Video,
                )
            }
            MixedBlockInput::File { .. } => unreachable!("file handled above"),
        };
        ensure!(
            attachments.len() < 16
                && offset + 1 < media.len()
                && *original == offset
                && *thumbnail == offset + 1,
            "Mixed Favorite media does not match its reviewed order"
        );
        let original = media[*original];
        let thumbnail = media[*thumbnail];
        ensure!(
            (1..=limit).contains(&original.len())
                && (1..=FAVORITE_THUMB_CAP).contains(&thumbnail.len()),
            "Mixed Favorite media exceeds limit"
        );
        media_bytes += original.len() + thumbnail.len();
        ensure!(
            media_bytes <= FAVORITE_MIXED_MAX_INPUT,
            "Mixed Favorite media exceeds combined limit"
        );
        attachments.push(ReviewedNoteAsset::Visual(MixedMediaInput {
            format,
            original,
            thumbnail,
        }));
        offset += 2;
        blocks.push(next);
    }
    ensure!(
        offset == media.len(),
        "Unreviewed Favorite attachment buffer"
    );
    let document = MixedNoteDocument::new(&command.title, &blocks)?;
    ensure!(
        !attachments.is_empty() || document.has_structured_blocks(),
        "Mixed Favorite note needs a structured block or reviewed attachment"
    );
    Ok((document, attachments))
}

impl NativeSession {
    fn favorite_current(
        &self,
        expected: &str,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
    ) -> Result<impl Fn() -> bool + Clone + use<>, SessionError> {
        self.ensure_identity()?;
        if expected != self.expected_account {
            return Err(SessionError::AccountMismatch);
        }
        let lease = self.client.account_lease().map_err(classify)?;
        Ok(move || {
            lease.current()
                && allowed.load(Ordering::Acquire)
                && scope.load(Ordering::Acquire)
                && scene.load(Ordering::Acquire)
        })
    }

    pub(crate) async fn cloud_favorite_upload_profile(
        &self,
        expected: &str,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let current = self.favorite_current(expected, allowed, scope, scene)?;
        let before = current.clone();
        let profile = self
            .client
            .favorite_upload_profile_guarded(move || {
                anyhow::ensure!(before(), "Favorite upload profile scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        Ok(serde_json::json!({
            "kind": "cloud_favorite_upload_profile", "account": self.expected_account,
            "cloudFavoriteUploadProfile": {
                "normalCandidate": profile.normal_candidate,
                "safeCandidate": profile.safe_candidate,
                "additionalConfiguration": profile.additional_configuration,
                "textNoteUploadReady": profile.safe_html_route_admitted,
                "mixedNoteUploadReady": profile.safe_html_route_admitted,
                "mixedNoteVideoUploadReady": profile.safe_html_route_admitted && profile.safe_video_route_admitted,
            },
        }))
    }

    pub(crate) async fn cloud_favorite_detail(
        &self,
        expected: &str,
        id: u32,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let current = self.favorite_current(expected, allowed, scope, scene)?;
        let detail = self.fresh_favorite(id, current.clone()).await?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let fields = detail_fields(&detail.content);
        let (title, mut body, tags) = fields.unwrap_or_default();
        if body.is_empty() && !detail.deleted {
            body = content::preview_text(&detail.content);
        }
        let tags = (!detail.deleted).then_some(tags).flatten();
        let editable = !detail.deleted && plain_edit_shape(&detail.content, expected).is_some();
        let editable_link =
            !detail.deleted && content::link_edit(&detail.content, expected).is_some();
        let mut rich = if detail.deleted {
            content::Rich::default()
        } else {
            content::rich(&detail.content)
        };
        let copy_revision = if !detail.deleted
            && detail.sequence != 0
            && FavoriteNoteLocation::from_favorite_detail(&detail).is_ok()
        {
            content::location_copy_preview(&detail.content).map(|location| {
                rich.use_copy_preview(location);
                location_copy_revision(expected, &detail)
            })
        } else {
            None
        };

        let standalone_original = standalone_original_preview(expected, &detail);
        let chat_record = chat_record_capability(expected, &detail);

        Ok(serde_json::json!({
            "kind": "cloud_favorite_detail", "account": self.expected_account, "cloudFavoriteDetail": {
                "id": id, "sequence":detail.sequence, "deleted":detail.deleted,
                "title": if detail.deleted { "" } else { &title },
                "body": if detail.deleted { "" } else { &body },
                "tags": tags, "editableText": editable, "editableLink": editable_link, "rich": rich,
                "locationCopyRevision": copy_revision,
                "standaloneOriginal": standalone_original,
                "chatRecordRevision": chat_record,
            }
        }))
    }

    /// Re-read the explicitly selected record. No links, thumbnails, CDN
    /// references or nested attachment transfers are followed here.
    pub(crate) async fn cloud_favorite_chat_record(
        &self,
        expected: &str,
        target: (u32, u32, &str),
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let (id, sequence, revision) = target;
        if id == 0
            || sequence == 0
            || revision.len() != 64
            || !revision
                .bytes()
                .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
        {
            return Err(SessionError::InvalidPage);
        }
        let current = self.favorite_current(expected, allowed, scope, scene)?;
        let detail = self.fresh_favorite(id, current.clone()).await?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        if detail.deleted
            || detail.sequence != sequence
            || chat_record_revision(expected, &detail) != revision
        {
            return Err(SessionError::InvalidPage);
        }
        let record = content::chat_record(&detail.content).ok_or(SessionError::InvalidPage)?;
        let mut payload = serde_json::to_value(record).map_err(|_| SessionError::InvalidPage)?;
        payload["id"] = id.into();
        payload["sequence"] = sequence.into();
        payload["revision"] = revision.into();
        if !current() {
            return Err(SessionError::Terminal);
        }
        Ok(
            serde_json::json!({"kind":"cloud_favorite_chat_record", "account":self.expected_account,
            "cloudFavoriteChatRecord":payload}),
        )
    }

    /// Read missing tag metadata without advancing the cloud delta cursor.
    pub(crate) async fn cloud_favorite_tag_index(
        &self,
        expected: &str,
        targets: Vec<CloudFavoriteTagIndexTarget>,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let current = self.favorite_current(expected, allowed, scope, scene)?;
        let ids = tag_index_ids(&targets).ok_or(SessionError::InvalidPage)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let before = current.clone();
        let items = self
            .client
            .favorites_details_guarded(ids, move || {
                anyhow::ensure!(before(), "Favorite tag index scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let mut items: BTreeMap<_, _> = items.into_iter().map(|item| (item.id, item)).collect();
        let entries = targets
            .iter()
            .map(|target| {
                let item = items.remove(&target.id).ok_or(SessionError::InvalidPage)?;
                Ok(tag_index_entry(target, &item))
            })
            .collect::<Result<Vec<_>, SessionError>>()?;
        Ok(serde_json::json!({
            "kind": "cloud_favorite_tag_index", "account": self.expected_account,
            "cloudFavoriteTagIndex": {"entries": entries},
        }))
    }

    async fn fresh_favorite(
        &self,
        id: u32,
        current: impl Fn() -> bool + Send + 'static,
    ) -> Result<Detail, SessionError> {
        if !current() || id == 0 {
            return Err(SessionError::InvalidPage);
        }
        let mut items = self
            .client
            .favorites_details_guarded(vec![id], move || {
                anyhow::ensure!(current(), "Favorite detail scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        items
            .pop()
            .filter(|value| value.id == id)
            .ok_or(SessionError::InvalidPage)
    }

    async fn resolve_location_copies(
        &self,
        expected: &str,
        sources: &LocationSources<'_>,
        current: impl Fn() -> bool + Clone + Send + 'static,
    ) -> Result<BTreeMap<u32, VerifiedLocationCopy>, SessionError> {
        if !current() {
            return Err(SessionError::Terminal);
        }
        if sources.is_empty() {
            return Ok(BTreeMap::new());
        }
        let before = current.clone();
        let details = self
            .client
            .favorites_details_guarded(sources.keys().copied().collect(), move || {
                anyhow::ensure!(before(), "Favorite location review ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let mut resolved = BTreeMap::new();
        for detail in details {
            let &(sequence, reviewed) = sources.get(&detail.id).ok_or(SessionError::InvalidPage)?;
            let location = scoped_location_copy(expected, &detail, sequence, reviewed)
                .ok_or(SessionError::InvalidPage)?;
            if resolved.insert(detail.id, location).is_some() {
                return Err(SessionError::InvalidPage);
            }
        }
        if resolved.len() != sources.len() {
            return Err(SessionError::InvalidPage);
        }
        Ok(resolved)
    }

    pub(crate) async fn cloud_favorite_note_body(
        &self,
        expected: &str,
        id: u32,
        sequence: std::num::NonZeroU32,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let current = self.favorite_current(expected, allowed, scope, scene)?;
        let detail = self.fresh_favorite(id, current.clone()).await?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let source =
            scoped_note_body_source(&detail, id, sequence).ok_or(SessionError::InvalidPage)?;
        let before = current.clone();
        let route = self
            .client
            .favorite_read_route_guarded(move || {
                anyhow::ensure!(before(), "Favorite note read scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        let downloaded = note_read::download(&route, &source, &current).await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let bytes = downloaded.map_err(|_| SessionError::InvalidPage)?;
        let view = source.view(&bytes).ok_or(SessionError::InvalidPage)?;
        // Keep the result tied to the exact declaration viewed, even if a
        // second client edited or deleted it during the CDN read.
        let latest = self.fresh_favorite(id, current.clone()).await?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        if scoped_note_body_source(&latest, id, sequence).is_none_or(|new| new != source) {
            return Err(SessionError::InvalidPage);
        }
        let bounded = bytes.len() <= 128 * 1024 - 16;
        let can_edit_text = bounded && FavoriteNoteRevision::can_edit(&latest, expected);
        let editable = if can_edit_text {
            view.editable_text_blocks()
        } else if bounded
            && FavoriteNoteRevision::can_replace_text_preserving_voice(&latest, expected)
        {
            source
                .voice_text_view(&bytes)
                .map(|voice| voice.editable_text_blocks())
                .unwrap_or_default()
        } else {
            Vec::new()
        };
        let layout = bounded
            && view.editable_layout()
            && FavoriteNoteRevision::can_edit_layout(&latest, expected);
        let mut editable_todos = view.editable_todo_indices();
        if !bounded
            || (!editable_todos.is_empty()
                && !FavoriteNoteRevision::can_toggle_todos(&latest, expected))
        {
            editable_todos.clear();
        }
        let editable_todo_text = if can_edit_text && !editable_todos.is_empty() {
            view.editable_todo_text_indices()
                .into_iter()
                .filter(|index| editable_todos.contains(index))
                .collect::<Vec<_>>()
        } else {
            Vec::new()
        };
        let editable_links = if bounded
            && (1..u32::MAX).contains(&latest.sequence)
            && FavoriteNoteRevision::can_edit(&latest, expected)
        {
            view.editable_link_slots()
        } else {
            Vec::new()
        };
        let link_structure =
            bounded && FavoriteNoteRevision::can_structure_links(&latest, expected);
        let can_append_links = link_structure && view.can_append_links();
        let can_remove_links =
            link_structure && view.can_remove_links() && !editable_links.is_empty();
        let paragraph_structure =
            bounded && FavoriteNoteRevision::can_structure_paragraphs(&latest, expected);
        let can_insert_paragraphs = paragraph_structure && view.can_insert_paragraphs();
        let removable_paragraphs = if paragraph_structure {
            view.removable_paragraphs()
        } else {
            Vec::new()
        };
        let block_structure = bounded
            && view.can_edit_blocks()
            && FavoriteNoteRevision::can_structure_blocks(&latest, expected);
        let removable_note_blocks = if block_structure {
            view.removable_note_blocks()
        } else {
            Vec::new()
        };
        let edit_revision = (layout
            || !editable.is_empty()
            || !editable_todos.is_empty()
            || !editable_links.is_empty()
            || can_append_links
            || can_remove_links
            || can_insert_paragraphs
            || !removable_paragraphs.is_empty()
            || block_structure)
            .then(|| {
                note_read::edit_revision(expected, id, latest.sequence, &latest.content, &bytes)
            });
        let resource_revision = view.has_openable_originals().then(|| {
            note_read::edit_revision(expected, id, latest.sequence, &latest.content, &bytes)
        });
        Ok(serde_json::json!({
            "kind": "cloud_favorite_note_body", "account": self.expected_account,
            "cloudFavoriteNoteBody": {
                "id":id,"sequence":detail.sequence,"blocks":view.blocks,
                "editRevision":edit_revision,
                "editableTextBlocks":(!editable.is_empty()).then_some(editable),
                "editableTodoBlocks":(!editable_todos.is_empty()).then_some(editable_todos),
                "editableTodoTextBlocks":(!editable_todo_text.is_empty()).then_some(editable_todo_text),
                "editableLinkSlots":(!editable_links.is_empty()).then_some(editable_links),
                "canAppendLinks":can_append_links,
                "canRemoveLinks":can_remove_links,
                "canInsertParagraphs":can_insert_paragraphs.then_some(true),
                "removableParagraphs":(!removable_paragraphs.is_empty()).then_some(removable_paragraphs),
                "insertableBlockKinds":block_structure.then_some(["text", "todo", "divider"]),
                "removableNoteBlocks":(!removable_note_blocks.is_empty()).then_some(removable_note_blocks),
                "editableMediaLayout":layout,
                "resourceRevision":resource_revision
            }
        }))
    }

    pub(crate) async fn cloud_favorite_note_media(
        &self,
        expected: &str,
        target: (u32, u32, u8),
        file: std::fs::File,
        allowed: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let (id, sequence, position) = target;
        if id == 0 || sequence == 0 || !(1..=64).contains(&position) {
            return Err(SessionError::InvalidPage);
        }
        self.cloud_favorite_original_media(
            expected,
            (id, sequence, FavoriteOriginalTarget::Note(position)),
            file,
            allowed,
            foreground,
            scene,
            transfer,
        )
        .await
    }

    pub(crate) async fn cloud_favorite_standalone_original(
        &self,
        expected: &str,
        target: (u32, u32, &str),
        file: std::fs::File,
        allowed: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let (id, sequence, revision) = target;
        if id == 0
            || sequence == 0
            || revision.len() != 64
            || !revision
                .bytes()
                .all(|byte| byte.is_ascii_digit() || matches!(byte, b'a'..=b'f'))
        {
            return Err(SessionError::InvalidPage);
        }
        self.cloud_favorite_original_media(
            expected,
            (id, sequence, FavoriteOriginalTarget::Standalone(revision)),
            file,
            allowed,
            foreground,
            scene,
            transfer,
        )
        .await
    }

    pub(crate) async fn cloud_favorite_chat_record_original(
        &self,
        expected: &str,
        target: (u32, u32, u8, &str),
        file: std::fs::File,
        allowed: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let (id, sequence, entry, revision) = target;
        if id == 0
            || sequence == 0
            || entry >= 128
            || revision.len() != 64
            || !revision
                .bytes()
                .all(|byte| byte.is_ascii_digit() || matches!(byte, b'a'..=b'f'))
        {
            return Err(SessionError::InvalidPage);
        }
        self.cloud_favorite_original_media(
            expected,
            (
                id,
                sequence,
                FavoriteOriginalTarget::ChatRecordEntry(entry, revision),
            ),
            file,
            allowed,
            foreground,
            scene,
            transfer,
        )
        .await
    }

    async fn cloud_favorite_original_media(
        &self,
        expected: &str,
        target: (u32, u32, FavoriteOriginalTarget<'_>),
        file: std::fs::File,
        allowed: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let (id, sequence, selector) = target;
        let account_current = self.favorite_current(expected, allowed, foreground, scene)?;
        let current = move || account_current() && transfer.load(Ordering::Acquire);
        let mut sink =
            crate::attachment_sink::AttachmentSink::new(file, note_read::MAX_VIDEO as u64)
                .map_err(|_| SessionError::MediaStorage)?;
        let result = async {
            let detail = self.fresh_favorite(id, current.clone()).await?;
            if detail.deleted || detail.sequence != sequence {
                return Err(SessionError::InvalidPage);
            }
            let original = selector
                .resolve(expected, &detail)
                .ok_or(SessionError::MediaUnavailable)?;
            let before = current.clone();
            let still_current = move || {
                anyhow::ensure!(before(), "Favorite original read scope ended");
                Ok(())
            };
            let route = if original.format == note_read::Format::SightMp4 {
                self.client
                    .favorite_sight_read_route_guarded(still_current)
                    .await
            } else {
                self.client
                    .favorite_original_read_route_guarded(
                        original.format == note_read::Format::Mp4,
                        still_current,
                    )
                    .await
            }
            .map_err(classify)?;
            note_read::download_original(&route, &original, &mut sink, &current)
                .await
                .map_err(|_| SessionError::MediaIntegrity)?;
            if !current() {
                return Err(SessionError::Terminal);
            }
            let length = original.len() as u64;
            sink.finish_received(length)
                .await
                .map_err(|_| SessionError::MediaStorage)?;
            let inspected = match original.format {
                note_read::Format::Mp4 | note_read::Format::SightMp4 => sink
                    .inspect_movie(length)
                    .await
                    .map(|v| if v == "video/mp4" { "mp4" } else { "" }),
                note_read::Format::Jpeg | note_read::Format::Png => {
                    sink.inspect_original_picture(length).await
                }
                // Opaque exports get the verified exact original bytes. They
                // are never opened, interpreted, or re-encoded in this path.
                note_read::Format::File => Ok("file"),
                note_read::Format::Silk => sink
                    .inspect_original_favorite_silk(length)
                    .await
                    .map(|_| "silk"),
            }
            .map_err(|_| SessionError::MediaFormat)?;
            if inspected != original.format.label() {
                return Err(SessionError::MediaFormat);
            }
            let latest = self.fresh_favorite(id, current.clone()).await?;
            if !current() {
                return Err(SessionError::Terminal);
            }
            if latest.deleted
                || latest.sequence != sequence
                || selector
                    .resolve(expected, &latest)
                    .is_none_or(|new| new != original)
            {
                return Err(SessionError::InvalidPage);
            }
            let mut receipt = serde_json::json!({"id":id,"sequence":sequence,
                "kind":original.public_kind(),"byteCount":length,"format":original.format.label()});
            match selector {
                FavoriteOriginalTarget::Note(position) => receipt["position"] = position.into(),
                FavoriteOriginalTarget::Standalone(revision) => {
                    receipt["standaloneRevision"] = revision.into();
                    if let Some(profile) = original.public_profile() {
                        receipt["profile"] = profile.into();
                    }
                }
                FavoriteOriginalTarget::ChatRecordEntry(entry, revision) => {
                    receipt["chatRecordEntry"] = entry.into();
                    receipt["chatRecordRevision"] = revision.into();
                    if let Some(profile) = original.public_profile() {
                        receipt["profile"] = profile.into();
                    }
                }
            }
            Ok(serde_json::json!({
                "kind":"cloud_favorite_note_media","account":self.expected_account,
                "cloudFavoriteNoteMedia":receipt
            }))
        }
        .await;
        if result.is_err() {
            sink.discard().await;
        }
        result
    }

    pub(crate) async fn cloud_favorite_note_attachment(
        &self,
        expected: &str,
        target: (u32, u32, u8, &str),
        file: std::fs::File,
        allowed: Arc<AtomicBool>,
        foreground: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let (id, sequence, block, revision) = target;
        if id == 0
            || sequence == 0
            || block >= 64
            || revision.len() != 64
            || !revision
                .bytes()
                .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
        {
            return Err(SessionError::InvalidPage);
        }
        let account_current = self.favorite_current(expected, allowed, foreground, scene)?;
        let current = move || account_current() && transfer.load(Ordering::Acquire);
        let mut sink =
            crate::attachment_sink::AttachmentSink::new(file, note_read::MAX_FILE as u64)
                .map_err(|_| SessionError::MediaStorage)?;
        let result = async {
            let detail = self.fresh_favorite(id, current.clone()).await?;
            if detail.deleted || detail.sequence != sequence {
                return Err(SessionError::InvalidPage);
            }
            let source = note_read::source(&detail.content).ok_or(SessionError::InvalidPage)?;
            let before = current.clone();
            let route = self
                .client
                .favorite_read_route_guarded(move || {
                    anyhow::ensure!(before(), "Favorite attachment scope ended");
                    Ok(())
                })
                .await
                .map_err(classify)?;
            let html = note_read::download(&route, &source, &current)
                .await
                .map_err(|_| SessionError::MediaIntegrity)?;
            if note_read::edit_revision(expected, id, sequence, &detail.content, &html) != revision
            {
                return Err(SessionError::InvalidPage);
            }
            let view = source.view(&html).ok_or(SessionError::InvalidPage)?;
            let original = source
                .inline_original(&view, block)
                .ok_or(SessionError::MediaUnavailable)?;
            let (kind, format) = match original.kind() {
                note_read::InlineKind::Voice | note_read::InlineKind::ChatVoice => {
                    ("voice", "silk")
                }
                note_read::InlineKind::File => ("file", "file"),
            };
            note_read::download_inline_original(&route, &original, &mut sink, &current)
                .await
                .map_err(|_| SessionError::MediaIntegrity)?;
            if !current() {
                return Err(SessionError::Terminal);
            }
            let length = original.len() as u64;
            sink.finish_received(length)
                .await
                .map_err(|_| SessionError::MediaStorage)?;
            match original.kind() {
                note_read::InlineKind::ChatVoice => sink
                    .inspect_original_favorite_silk(length)
                    .await
                    .map_err(|_| SessionError::MediaFormat)?,
                note_read::InlineKind::Voice => sink
                    .inspect_favorite_silk(length)
                    .await
                    .map_err(|_| SessionError::MediaFormat)?,
                note_read::InlineKind::File => {}
            }
            let latest = self.fresh_favorite(id, current.clone()).await?;
            if !current() {
                return Err(SessionError::Terminal);
            }
            if latest.deleted || latest.sequence != sequence || latest.content != detail.content {
                return Err(SessionError::InvalidPage);
            }
            Ok(serde_json::json!({
                "kind":"cloud_favorite_note_media","account":self.expected_account,
                "cloudFavoriteNoteMedia":{"id":id,"sequence":sequence,"attachmentBlock":block,
                    "kind":kind,"byteCount":length,"format":format}
            }))
        }
        .await;
        if result.is_err() {
            sink.discard().await;
        }
        result
    }

    pub(crate) async fn cloud_favorite_write(
        &mut self,
        expected: &str,
        command: CloudFavoriteWrite,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let reply = |outcome: &str, id: Option<u32>| {
            serde_json::json!({"kind":"cloud_favorite_write","account":expected,
                "cloudFavoriteWrite":{"outcome":outcome,"id":id}})
        };
        let current = self.favorite_current(expected, allowed, scope, scene)?;
        if !current()
            || command.operation.len() != 32
            || !command
                .operation
                .bytes()
                .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
            || self.favorites_writes.len() >= 512
            || self.favorites_writes.contains(&command.operation)
        {
            return Ok(reply("not_submitted", None));
        }
        if command.kind == "delete_batch" {
            let Some(targets) = delete_batch_targets(&command) else {
                return Ok(reply("not_submitted", None));
            };
            self.favorites_writes.insert(command.operation);
            let sent = Arc::new(AtomicBool::new(false));
            let marker = sent.clone();
            let handoff_scope = current.clone();
            let active = current.clone();
            let outcome = self
                .client
                .favorite_delete_batch_guarded(
                    targets,
                    move || {
                        anyhow::ensure!(handoff_scope(), "Favorite deletion confirmation ended");
                        marker.store(true, Ordering::Release);
                        Ok(())
                    },
                    move || {
                        anyhow::ensure!(active(), "Favorite deletion confirmation ended");
                        Ok(())
                    },
                )
                .await;
            if !current() {
                return Err(SessionError::Terminal);
            }
            return Ok(match outcome {
                Ok(Some(items)) => {
                    let results: Vec<_> = items
                        .into_iter()
                        .map(|(id, deleted)| serde_json::json!({"id":id,"deleted":deleted}))
                        .collect();
                    serde_json::json!({"kind":"cloud_favorite_write","account":expected,
                        "cloudFavoriteWrite":{"outcome":"accepted","id":null,"deleteResults":results}})
                }
                Ok(None) => reply("not_submitted", None),
                Err(err)
                    if !sent.load(Ordering::Acquire) || err.is::<NativeRequestNotSubmitted>() =>
                {
                    reply("not_submitted", None)
                }
                // A common post-handoff error does not establish the status
                // of any specific batch item. Keep the review for sync.
                Err(_) => reply("needs_review", None),
            });
        }
        if command.kind == "add_tags_batch" {
            let Some(targets) = add_tags_batch_targets(&command) else {
                return Ok(reply("not_submitted", None));
            };
            let ids: Vec<_> = targets.iter().map(|&(id, _)| id).collect();
            let Some(tags) = command.tags else {
                return Ok(reply("not_submitted", None));
            };
            self.favorites_writes.insert(command.operation);
            let sent = Arc::new(AtomicBool::new(false));
            let marker = sent.clone();
            let handoff_scope = current.clone();
            let active = current.clone();
            let outcome = self
                .client
                .favorite_add_tags_batch_guarded(
                    targets,
                    tags,
                    move || {
                        anyhow::ensure!(handoff_scope(), "Favorite tag confirmation ended");
                        marker.store(true, Ordering::Release);
                        Ok(())
                    },
                    move || {
                        anyhow::ensure!(active(), "Favorite tag confirmation ended");
                        Ok(())
                    },
                )
                .await;
            if !current() {
                return Err(SessionError::Terminal);
            }
            return Ok(match outcome {
                Ok(Some(items)) if items.iter().map(|&(id, _)| id).eq(ids) => {
                    let uncertain = items
                        .iter()
                        .any(|&(_, status)| matches!(status, FavoriteTagBatchStatus::NeedsReview));
                    let results: Vec<_> = items.into_iter().map(|(id, status)|
                        serde_json::json!({"id":id,"status":tag_batch_status(status)})).collect();
                    let outcome = if uncertain {
                        "needs_review"
                    } else {
                        "accepted"
                    };
                    serde_json::json!({"kind":"cloud_favorite_write","account":expected,
                        "cloudFavoriteWrite":{"outcome":outcome,"id":null,"tagResults":results}})
                }
                _ if sent.load(Ordering::Acquire) => reply("needs_review", None),
                _ => reply("not_submitted", None),
            });
        }
        if command.targets.is_some() {
            return Ok(reply("not_submitted", None));
        }
        if matches!(
            command.kind.as_str(),
            "edit_note"
                | "edit_note_todos"
                | "edit_note_links"
                | "edit_note_link_structure"
                | "edit_note_paragraphs"
                | "edit_note_blocks"
        ) {
            let (outcome, id) = self
                .submit_note_revision(expected, command, current)
                .await?;
            return Ok(reply(outcome, id));
        }
        if command.edit_revision.is_some()
            || command.replacements.is_some()
            || command.todo_updates.is_some()
            || command.link_updates.is_some()
            || command.link_additions.is_some()
            || command.link_removals.is_some()
            || command.paragraph_insertions.is_some()
            || command.paragraph_removals.is_some()
            || command.block_insertions.is_some()
            || command.block_removals.is_some()
        {
            return Ok(reply("not_submitted", None));
        }
        if command.kind == "save_note" {
            return Ok(self
                .submit_text_note(command, current)
                .await?
                .reply(expected));
        }
        if command.paragraphs.is_some() {
            return Ok(reply("not_submitted", None));
        }
        let operation = match (
            command.kind.as_str(),
            command.id,
            command.sequence,
            command.text,
            command.tags,
            command.title,
            command.address,
        ) {
            ("save_text", None, None, Some(text), None, None, None) => {
                let (client_id, created) = source_id(&command.operation)?;
                Write::SaveText {
                    client_id,
                    text,
                    created,
                }
            }
            ("save_link", None, None, None, None, Some(title), Some(address)) => {
                let (client_id, created) = source_id(&command.operation)?;
                Write::SaveLink {
                    client_id,
                    title,
                    address,
                    created,
                }
            }
            (
                kind @ ("delete" | "tags" | "edit_text" | "edit_link"),
                Some(id),
                Some(sequence),
                text,
                tags,
                title,
                address,
            ) if id > 0 && sequence > 0 => {
                let guard = current.clone();
                let detail = match self.fresh_favorite(id, guard).await {
                    Ok(value) if !value.deleted && value.sequence == sequence => value,
                    _ => return Ok(reply("not_submitted", None)),
                };
                match (kind, text, tags, title, address) {
                    ("delete", None, None, None, None) => Write::Delete { id },
                    ("tags", None, Some(tags), None, None) => {
                        let existing = detail_fields(&detail.content).and_then(|(_, _, v)| v);
                        if existing.as_ref().is_none_or(|v| v == &tags) {
                            return Ok(reply("not_submitted", None));
                        }
                        Write::Tags { id, tags }
                    }
                    ("edit_text", Some(text), None, None, None) => {
                        let Some(revised_xml) = edit_plain_text(&detail.content, expected, &text)
                        else {
                            return Ok(reply("not_submitted", None));
                        };
                        Write::EditText { id, revised_xml }
                    }
                    ("edit_link", None, None, Some(title), Some(address)) => {
                        let Some(revised_xml) = content::link_edit(&detail.content, expected)
                            .and_then(|plan| plan.revise(&title, &address))
                        else {
                            return Ok(reply("not_submitted", None));
                        };
                        Write::EditLink { id, revised_xml }
                    }
                    _ => return Ok(reply("not_submitted", None)),
                }
            }
            _ => return Ok(reply("not_submitted", None)),
        };
        if !current() {
            return Ok(reply("not_submitted", None));
        }
        self.favorites_writes.insert(command.operation);
        let submitted = Arc::new(AtomicBool::new(false));
        let marker = submitted.clone();
        let guard = current.clone();
        let handoff = move || {
            anyhow::ensure!(guard(), "Favorite confirmation ended");
            marker.store(true, Ordering::Release);
            Ok(())
        };
        let inline_save = matches!(&operation, Write::SaveText { .. } | Write::SaveLink { .. });
        let outcome = if inline_save {
            let read_scope = current.clone();
            self.client
                .favorite_register_inline_guarded(operation, handoff, move || {
                    anyhow::ensure!(read_scope(), "Favorite confirmation ended");
                    Ok(())
                })
                .await
        } else if matches!(
            &operation,
            Write::Tags { .. } | Write::EditText { .. } | Write::EditLink { .. }
        ) {
            let Some(sequence) = command.sequence else {
                return Ok(reply("not_submitted", None));
            };
            let read_scope = current.clone();
            self.client
                .favorite_confirm_update_guarded(operation, sequence, handoff, move || {
                    anyhow::ensure!(read_scope(), "Favorite confirmation ended");
                    Ok(())
                })
                .await
        } else {
            self.client
                .favorite_write_guarded(operation, handoff)
                .await
                .map(|id| NoteRegistration::Confirmed { id })
        };
        // An ack is useful only to the still-current account/scene.
        if !current() {
            return Err(SessionError::Terminal);
        }
        let handed_off = submitted.load(Ordering::Acquire);
        let issue = inline_save_issue(inline_save, handed_off, &outcome);
        let mut response = match outcome {
            Ok(NoteRegistration::Confirmed { id }) => reply("accepted", Some(id)),
            Ok(NoteRegistration::AwaitingReadback { id }) => reply("needs_review", Some(id)),
            Err(err) if !handed_off || err.is::<NativeRequestNotSubmitted>() => {
                reply("not_submitted", None)
            }
            Err(err)
                if ServiceRejected::find(&err).is_some_and(|e| e.service == Service::Favorites) =>
            {
                reply("rejected", None)
            }
            Err(_) => reply("needs_review", None),
        };
        if let Some(issue) = issue {
            response["cloudFavoriteWrite"]["inlineSaveIssue"] = serde_json::json!(issue);
        }
        Ok(response)
    }

    async fn submit_text_note(
        &mut self,
        command: CloudFavoriteWrite,
        current: impl Fn() -> bool + Clone + Send + 'static,
    ) -> Result<NoteSaveResult, SessionError> {
        let Some((title, paragraphs)) = text_note_fields(&command) else {
            return Ok(NoteSaveResult::not_submitted(NoteSaveIssue::InvalidNote));
        };
        let Ok(document) = TextNoteDocument::new(title, paragraphs) else {
            return Ok(NoteSaveResult::not_submitted(NoteSaveIssue::InvalidNote));
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let (client_id, created) = source_id(&command.operation)?;
        let source = note_id("source", &command.operation);
        let body_id = note_id("document", &command.operation);
        let summary_id = note_id("summary", &command.operation);
        self.favorites_writes.insert(command.operation);
        let before = current.clone();
        let route = self
            .client
            .favorite_safe_route_guarded(move || {
                anyhow::ensure!(before(), "Favorite confirmation ended");
                Ok(())
            })
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let Ok(route) = route else {
            return Ok(NoteSaveResult::not_submitted(
                NoteSaveIssue::UploadRouteUnavailable,
            ));
        };
        let body_started = AtomicBool::new(false);
        let uploaded =
            note_upload::submit(&route, &document, &body_id, &current, &body_started).await;
        // Release the route credential before registering the acknowledged document.
        drop(route);
        if !current() {
            return Err(SessionError::Terminal);
        }
        let Ok(uploaded) = uploaded else {
            return Ok(NoteSaveResult::transfer_failure(
                NoteSaveIssue::BodyUploadFailed,
                body_started.load(Ordering::Acquire),
            ));
        };
        let Ok(note) = UploadedTextNote::bind(
            &document, uploaded, client_id, source, body_id, summary_id, created,
        ) else {
            return Ok(NoteSaveResult::needs_review(
                NoteSaveIssue::BodyUploadFailed,
            ));
        };
        let before = current.clone();
        let result = self
            .client
            .favorite_register_uploaded_text_note_guarded(note, move || {
                anyhow::ensure!(before(), "Favorite confirmation ended");
                Ok(())
            })
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        Ok(NoteSaveResult::registration(result))
    }

    async fn submit_note_revision(
        &mut self,
        expected: &str,
        command: CloudFavoriteWrite,
        current: impl Fn() -> bool + Clone + Send + 'static,
    ) -> Result<(&'static str, Option<u32>), SessionError> {
        let not_submitted = ("not_submitted", None);
        let Some((id, sequence, token, change)) = note_revision_input(&command) else {
            return Ok(not_submitted);
        };
        let prior = match self.fresh_favorite(id, current.clone()).await {
            Ok(detail)
                if !detail.deleted
                    && detail.sequence == sequence
                    && change.permitted(&detail, expected) =>
            {
                detail
            }
            _ => return Ok(not_submitted),
        };
        let Some(source) = note_read::source(&prior.content) else {
            return Ok(not_submitted);
        };
        let before = current.clone();
        let Ok(read_route) = self
            .client
            .favorite_read_route_guarded(move || {
                anyhow::ensure!(before(), "Favorite confirmation ended");
                Ok(())
            })
            .await
        else {
            return Ok(not_submitted);
        };
        let Ok(bytes) = note_read::download(&read_route, &source, &current).await else {
            return Ok(not_submitted);
        };
        if note_read::edit_revision(expected, id, sequence, &prior.content, &bytes) != token {
            return Ok(not_submitted);
        }
        let preserving_voice = matches!(&change, ReviewedNoteChange::Text(_))
            && !FavoriteNoteRevision::can_edit(&prior, expected);
        let view = if preserving_voice {
            source.voice_text_view(&bytes)
        } else {
            source.view(&bytes)
        };
        let Some(view) = view else {
            return Ok(not_submitted);
        };
        let body_id = note_id("edit-document", &command.operation);
        let (html, revision) = match change {
            ReviewedNoteChange::Text(replacements) => {
                let Some(revised) = source.revise(&bytes, &view, replacements) else {
                    return Ok(not_submitted);
                };
                let summary_id = note_id("edit-summary", &command.operation);
                let revision = if preserving_voice {
                    FavoriteNoteRevision::prepare_text_preserving_voice(
                        &prior,
                        expected,
                        &revised.bytes,
                        &revised.summary,
                        &body_id,
                        &summary_id,
                    )
                } else {
                    FavoriteNoteRevision::prepare(
                        &prior,
                        expected,
                        &revised.bytes,
                        &revised.summary,
                        &body_id,
                        &summary_id,
                    )
                };
                (revised.bytes, revision)
            }
            ReviewedNoteChange::Todo(changes) => {
                if changes.iter().any(|change| change.text.is_some()) {
                    let Some(revised) = source.revise_todos_with_text(&bytes, &view, changes)
                    else {
                        return Ok(not_submitted);
                    };
                    let summary_id = note_id("edit-summary", &command.operation);
                    let revision = FavoriteNoteRevision::prepare_todo_text(
                        &prior,
                        expected,
                        &revised.bytes,
                        &revised.summary,
                        &body_id,
                        &summary_id,
                    );
                    (revised.bytes, revision)
                } else {
                    let Some(revised) = source.revise_todo_state(&bytes, &view, changes) else {
                        return Ok(not_submitted);
                    };
                    let revision = FavoriteNoteRevision::prepare_todo_state(
                        &prior, expected, &revised, &body_id,
                    );
                    (revised, revision)
                }
            }
            ReviewedNoteChange::Links(changes) => {
                let Some((revised, labels_changed)) = source.revise_links(&bytes, &view, changes)
                else {
                    return Ok(not_submitted);
                };
                let summary_id = note_id("edit-summary", &command.operation);
                let revision = if labels_changed {
                    FavoriteNoteRevision::prepare(
                        &prior,
                        expected,
                        &revised.bytes,
                        &revised.summary,
                        &body_id,
                        &summary_id,
                    )
                } else {
                    FavoriteNoteRevision::prepare_link_address(
                        &prior,
                        expected,
                        &revised.bytes,
                        &body_id,
                        &summary_id,
                    )
                };
                (revised.bytes, revision)
            }
            ReviewedNoteChange::LinkStructure {
                additions,
                removals,
            } => {
                let Some(revised) =
                    source.revise_link_structure(&bytes, &view, additions, removals)
                else {
                    return Ok(not_submitted);
                };
                let summary_id = note_id("edit-summary", &command.operation);
                let revision = FavoriteNoteRevision::prepare_link_structure(
                    &prior,
                    expected,
                    &revised.bytes,
                    &revised.summary,
                    &body_id,
                    &summary_id,
                );
                (revised.bytes, revision)
            }
            ReviewedNoteChange::Paragraphs {
                insertions,
                removals,
            } => {
                let Some(revised) =
                    source.revise_paragraph_structure(&bytes, &view, insertions, removals)
                else {
                    return Ok(not_submitted);
                };
                let summary_id = note_id("edit-summary", &command.operation);
                let revision = FavoriteNoteRevision::prepare_paragraph_structure(
                    &prior,
                    expected,
                    &revised.bytes,
                    &revised.summary,
                    &body_id,
                    &summary_id,
                );
                (revised.bytes, revision)
            }
            ReviewedNoteChange::Blocks {
                insertions,
                removals,
            } => {
                let Some((revised, summary_changed)) =
                    source.revise_block_structure(&bytes, &view, insertions, removals)
                else {
                    return Ok(not_submitted);
                };
                let summary_id = note_id("edit-summary", &command.operation);
                let revision = FavoriteNoteRevision::prepare_block_structure(
                    &prior,
                    expected,
                    &revised.bytes,
                    summary_changed.then_some(revised.summary.as_str()),
                    &body_id,
                    &summary_id,
                );
                (revised.bytes, revision)
            }
        };
        let Ok(revision) = revision else {
            return Ok(not_submitted);
        };
        let before = current.clone();
        let Ok(route) = self
            .client
            .favorite_safe_route_guarded(move || {
                anyhow::ensure!(before(), "Favorite confirmation ended");
                Ok(())
            })
            .await
        else {
            return Ok(not_submitted);
        };
        let Ok(prepared) = note_upload::prepare_revision_body(&route, &html, &body_id) else {
            return Ok(not_submitted);
        };
        // Prevent a stale edit from uploading an orphan body where possible.
        // The protocol checks the same declaration again before CGI426.
        let latest = self.fresh_favorite(id, current.clone()).await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        if !latest.is_ok_and(|latest| {
            !latest.deleted && latest.sequence == prior.sequence && latest.content == prior.content
        }) {
            return Ok(not_submitted);
        }
        self.favorites_writes.insert(command.operation);
        let body_started = AtomicBool::new(false);
        let upload = note_upload::send_document(&route, prepared, &current, &body_started).await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let Ok(upload) = upload else {
            return Ok(if body_started.load(Ordering::Acquire) {
                ("needs_review", None)
            } else {
                not_submitted
            });
        };
        let Ok(edit) = revision.bind(upload) else {
            return Ok(("needs_review", None));
        };
        let before = current.clone();
        let result = self
            .client
            .favorite_replace_note_guarded(edit, move || {
                anyhow::ensure!(before(), "Favorite confirmation ended");
                Ok(())
            })
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        Ok(match result {
            Ok(NoteRegistration::Confirmed { id }) => ("accepted", Some(id)),
            Ok(NoteRegistration::AwaitingReadback { id }) => ("needs_review", Some(id)),
            Err(_) => ("needs_review", None),
        })
    }

    pub(crate) async fn cloud_favorite_binary_write(
        &mut self,
        command: CloudFavoriteBinaryWrite,
        media: &[&[u8]],
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        match command {
            CloudFavoriteBinaryWrite::Create(command) => {
                self.cloud_favorite_mixed_write(command, media, allowed, scope, scene, transfer)
                    .await
            }
            CloudFavoriteBinaryWrite::Layout(command) => {
                self.cloud_favorite_layout_write(command, media, allowed, scope, scene, transfer)
                    .await
            }
            CloudFavoriteBinaryWrite::ChatVisual(command) => {
                self.cloud_favorite_chat_visual_write(
                    command, media, allowed, scope, scene, transfer,
                )
                .await
            }
        }
    }

    async fn cloud_favorite_chat_visual_write(
        &mut self,
        command: CloudFavoriteChatVisualWrite,
        media: &[&[u8]],
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let account = command.account.as_str();
        let reply = |outcome: &str, id: Option<u32>| {
            serde_json::json!({"kind":"cloud_favorite_write","account":account,
                "cloudFavoriteWrite":{"outcome":outcome,"id":id}})
        };
        let not_submitted = || Ok(reply("not_submitted", None));
        let account_current = self.favorite_current(account, allowed, scope, scene)?;
        let current = move || account_current() && transfer.load(Ordering::Acquire);
        if !current()
            || command.operation.len() != 32
            || !command
                .operation
                .bytes()
                .all(|n| n.is_ascii_digit() || matches!(n, b'a'..=b'f'))
            || command.operation.starts_with("0000000000000000")
            || self.favorites_writes.len() >= 511
            || self.favorites_writes.contains(&command.operation)
        {
            return not_submitted();
        }
        let Some((id, outgoing, asset)) = command.validated_input(media) else {
            return not_submitted();
        };
        let message_gate = format!("chat-visual:{id}");
        if self.favorites_writes.contains(&message_gate) {
            return not_submitted();
        }
        let (client_id, created) = source_id(&command.operation)?;
        let Ok(source) =
            FavoriteDirectChatMediaSource::new(command.thread.clone(), outgoing, id, created)
        else {
            return not_submitted();
        };
        if !source.matches_owner(account) {
            return not_submitted();
        }
        let before = current.clone();
        let Ok(route) = self
            .client
            .favorite_safe_media_route_guarded(
                asset.format == MixedNoteMediaFormat::Mp4,
                move || {
                    anyhow::ensure!(before(), "Favorite chat media scope ended");
                    Ok(())
                },
            )
            .await
        else {
            return not_submitted();
        };
        let data_id = note_id("chat-visual", &command.operation);
        let Ok((original, thumbnail)) = prepare_favorite_storage_media(
            &route,
            &data_id,
            asset.format,
            asset.original,
            asset.thumbnail,
        ) else {
            return not_submitted();
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        self.favorites_writes.insert(command.operation.clone());
        self.favorites_writes.insert(message_gate.clone());
        let dispatched = AtomicBool::new(false);
        let uploaded =
            note_upload::send_media(&route, original, thumbnail, &current, &dispatched).await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let Ok((original, thumbnail)) = uploaded else {
            if dispatched.load(Ordering::Acquire) {
                return Ok(reply("needs_review", None));
            }
            self.favorites_writes.remove(&message_gate);
            return not_submitted();
        };
        let Ok(registration) =
            UploadedFavoriteChatMedia::bind(source, client_id, data_id, original, thumbnail)
        else {
            return Ok(reply("needs_review", None));
        };
        let handoff_scope = current.clone();
        let read_scope = current.clone();
        let result = self
            .client
            .favorite_register_uploaded_chat_media_guarded(
                registration,
                move || {
                    anyhow::ensure!(handoff_scope(), "Favorite chat media scope ended");
                    Ok(())
                },
                move || {
                    anyhow::ensure!(read_scope(), "Favorite chat media scope ended");
                    Ok(())
                },
            )
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        Ok(match result {
            Ok(NoteRegistration::Confirmed { id }) => reply("accepted", Some(id)),
            Ok(NoteRegistration::AwaitingReadback { id }) => reply("needs_review", Some(id)),
            Err(error)
                if ServiceRejected::find(&error)
                    .is_some_and(|error| error.service == Service::Favorites) =>
            {
                reply("rejected", None)
            }
            Err(_) => reply("needs_review", None),
        })
    }

    async fn cloud_favorite_layout_write(
        &mut self,
        command: CloudFavoriteLayoutWrite,
        media: &[&[u8]],
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        let expected = command.account.as_str();
        let reply = |outcome: &str, id: Option<u32>| {
            serde_json::json!({
                "kind":"cloud_favorite_write","account":expected,
                "cloudFavoriteWrite":{"outcome":outcome,"id":id}
            })
        };
        let not_submitted = || Ok(reply("not_submitted", None));
        let account_current = self.favorite_current(expected, allowed, scope, scene)?;
        let current = move || account_current() && transfer.load(Ordering::Acquire);
        let (id, sequence) = (command.id, command.sequence);
        let hex = |b: u8| b.is_ascii_digit() || matches!(b, b'a'..=b'f');
        if !current()
            || id == 0
            || sequence == 0
            || command.operation.len() != 32
            || !command.operation.bytes().all(hex)
            || command.edit_revision.len() != 64
            || !command.edit_revision.bytes().all(hex)
            || self.favorites_writes.len() >= 512
            || self.favorites_writes.contains(&command.operation)
        {
            return not_submitted();
        }
        let Some(location_sources) = layout_location_sources(&command) else {
            return not_submitted();
        };
        let prior = match self.fresh_favorite(id, current.clone()).await {
            Ok(detail)
                if !detail.deleted
                    && detail.sequence == sequence
                    && FavoriteNoteRevision::can_edit_layout(&detail, expected) =>
            {
                detail
            }
            _ => return not_submitted(),
        };
        let Some(source) = note_read::source(&prior.content) else {
            return not_submitted();
        };
        let Ok(resolved_locations) = self
            .resolve_location_copies(expected, &location_sources, current.clone())
            .await
        else {
            return not_submitted();
        };
        let Ok((slots, incoming)) = layout_input(&command, media, &resolved_locations) else {
            return not_submitted();
        };
        let before = current.clone();
        let Ok(read_route) = self
            .client
            .favorite_read_route_guarded(move || {
                anyhow::ensure!(before(), "Favorite layout scope ended");
                Ok(())
            })
            .await
        else {
            return not_submitted();
        };
        let Ok(bytes) = note_read::download(&read_route, &source, &current).await else {
            return not_submitted();
        };
        if note_read::edit_revision(expected, id, sequence, &prior.content, &bytes)
            != command.edit_revision
        {
            return not_submitted();
        }
        let Some(layout) = source
            .view(&bytes)
            .and_then(|view| source.relayout(&bytes, &view, &slots))
        else {
            return not_submitted();
        };

        let mut manifest = Vec::with_capacity(layout.media.len());
        let mut uploads = Vec::with_capacity(incoming.len());
        let mut location_blocks = std::collections::BTreeSet::new();
        let mut ordered = incoming.iter();
        for asset in &layout.media {
            match asset {
                note_read::LayoutAsset::Existing(html_id) => {
                    manifest.push(FavoriteNoteLayoutAsset::Existing {
                        html_id: html_id.clone(),
                    })
                }
                note_read::LayoutAsset::New(reference) => {
                    let Some(media) = ordered.next() else {
                        return not_submitted();
                    };
                    if reference.kind != media.kind() {
                        return not_submitted();
                    }
                    let data_id =
                        note_id(&format!("edit-media-{}", uploads.len()), &command.operation);
                    manifest.push(FavoriteNoteLayoutAsset::New {
                        reference: reference.clone(),
                        data_id: data_id.clone(),
                    });
                    uploads.push((reference, data_id, media));
                }
                note_read::LayoutAsset::NewLocation {
                    block_index,
                    html_id,
                } => {
                    if !location_blocks.insert(*block_index) {
                        return not_submitted();
                    }
                    let Some(LayoutBlockInput::Location { id, .. }) =
                        command.layout.get(*block_index)
                    else {
                        return not_submitted();
                    };
                    let Some(location) = resolved_locations.get(id) else {
                        return not_submitted();
                    };
                    manifest.push(FavoriteNoteLayoutAsset::NewLocation {
                        block_index: *block_index,
                        html_id: html_id.clone(),
                        data_id: note_id(
                            &format!("edit-location-{block_index}"),
                            &command.operation,
                        ),
                        location: location.descriptor.clone(),
                    });
                }
            }
        }
        if ordered.next().is_some()
            || location_blocks.len()
                != command
                    .layout
                    .iter()
                    .filter(|item| matches!(item, LayoutBlockInput::Location { .. }))
                    .count()
        {
            return not_submitted();
        }
        let body_id = note_id("edit-document", &command.operation);
        let summary_id = note_id("edit-summary", &command.operation);
        let Ok(revision) = FavoriteNoteRevision::prepare_layout(
            &prior,
            expected,
            &layout.body.bytes,
            &layout.body.summary,
            &body_id,
            &summary_id,
            &manifest,
        ) else {
            return not_submitted();
        };
        let before = current.clone();
        let Ok(html_route) = self
            .client
            .favorite_safe_route_guarded(move || {
                anyhow::ensure!(before(), "Favorite layout scope ended");
                Ok(())
            })
            .await
        else {
            return not_submitted();
        };
        let video_route = if incoming
            .iter()
            .any(|item| item.kind() == MixedNoteMediaKind::Video)
        {
            let before = current.clone();
            let Ok(route) = self
                .client
                .favorite_safe_media_route_guarded(true, move || {
                    anyhow::ensure!(before(), "Favorite layout scope ended");
                    Ok(())
                })
                .await
            else {
                return not_submitted();
            };
            Some(route)
        } else {
            None
        };
        let Ok(body) =
            note_upload::prepare_revision_body(&html_route, &layout.body.bytes, &body_id)
        else {
            return not_submitted();
        };
        let mut prepared = Vec::with_capacity(uploads.len());
        for (reference, data_id, media) in uploads {
            if !current() {
                return Err(SessionError::Terminal);
            }
            let route = if media.kind() == MixedNoteMediaKind::Video {
                video_route.as_ref().ok_or(SessionError::MediaUnavailable)?
            } else {
                &html_route
            };
            let Ok(asset) = media.prepare(route, &data_id) else {
                return not_submitted();
            };
            prepared.push((reference, route, data_id, asset));
        }
        let latest = self.fresh_favorite(id, current.clone()).await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        if !latest.is_ok_and(|latest| {
            !latest.deleted && latest.sequence == sequence && latest.content == prior.content
        }) {
            return not_submitted();
        }
        self.favorites_writes.insert(command.operation.clone());
        let dispatched = AtomicBool::new(false);
        let staged =
            note_upload::scoped_timeout(&current, std::time::Duration::from_secs(300), async {
                let mut receipts = Vec::with_capacity(prepared.len());
                for (reference, route, data_id, asset) in prepared {
                    receipts.push(
                        asset
                            .upload(route, reference, data_id, &current, &dispatched)
                            .await?,
                    );
                }
                let body =
                    note_upload::send_document(&html_route, body, &current, &dispatched).await?;
                revision.bind_layout(body, receipts)
            })
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let Ok(edit) = staged else {
            return if dispatched.load(Ordering::Acquire) {
                Ok(reply("needs_review", None))
            } else {
                not_submitted()
            };
        };
        // The destination is checked again inside favorite_replace_note_guarded.
        // Independently fence any locations copied from other favorites before
        // modifying this note; never substitute a newer source on the fly.
        if !location_sources.is_empty() {
            let still_reviewed = self
                .resolve_location_copies(expected, &location_sources, current.clone())
                .await;
            if !current() {
                return Err(SessionError::Terminal);
            }
            if still_reviewed.is_err() {
                return Ok(reply("needs_review", None));
            }
        }
        let before = current.clone();
        let result = self
            .client
            .favorite_replace_note_guarded(edit, move || {
                anyhow::ensure!(before(), "Favorite layout scope ended");
                Ok(())
            })
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        Ok(match result {
            Ok(NoteRegistration::Confirmed { id }) => reply("accepted", Some(id)),
            Ok(NoteRegistration::AwaitingReadback { id }) => reply("needs_review", Some(id)),
            Err(_) => reply("needs_review", None),
        })
    }

    async fn cloud_favorite_mixed_write(
        &mut self,
        command: CloudFavoriteMixedWrite,
        media: &[&[u8]],
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene: Arc<AtomicBool>,
        transfer: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        use NoteSaveIssue::*;
        let account = command.account.as_str();
        let reply = |receipt: NoteSaveResult| Ok(receipt.reply(account));
        let not_submitted = |issue| reply(NoteSaveResult::not_submitted(issue));
        let account_current = self.favorite_current(account, allowed, scope, scene)?;
        let current = move || account_current() && transfer.load(Ordering::Acquire);
        if !current()
            || command.operation.len() != 32
            || !command
                .operation
                .bytes()
                .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
            || self.favorites_writes.len() >= 512
            || self.favorites_writes.contains(&command.operation)
        {
            return not_submitted(InvalidNote);
        }
        let Some(locations) = location_sources(&command) else {
            return not_submitted(InvalidNote);
        };
        let Ok(resolved) = self
            .resolve_location_copies(account, &locations, current.clone())
            .await
        else {
            return not_submitted(LocationNotVerified);
        };
        let Ok((document, attachments)) = mixed_input(&command, media, &resolved) else {
            return not_submitted(InvalidNote);
        };
        if document.media().len() != attachments.len()
            || !document
                .media()
                .iter()
                .zip(&attachments)
                .all(|(reference, item)| reference.kind == item.kind())
        {
            return not_submitted(InvalidNote);
        }
        let before = current.clone();
        let Ok(html_route) = self
            .client
            .favorite_safe_route_guarded(move || {
                anyhow::ensure!(before(), "Favorite confirmation ended");
                Ok(())
            })
            .await
        else {
            return not_submitted(UploadRouteUnavailable);
        };
        let video_route = if attachments
            .iter()
            .any(|item| item.kind() == MixedNoteMediaKind::Video)
        {
            let before = current.clone();
            let Ok(route) = self
                .client
                .favorite_safe_media_route_guarded(true, move || {
                    anyhow::ensure!(before(), "Favorite confirmation ended");
                    Ok(())
                })
                .await
            else {
                return not_submitted(VideoRouteUnavailable);
            };
            Some(route)
        } else {
            None
        };
        let (client_id, created) = source_id(&command.operation)?;
        let source = note_id("source", &command.operation);
        let body_id = note_id("document", &command.operation);
        let summary_id = note_id("summary", &command.operation);
        let Ok(body) = note_upload::prepare_mixed_body(&html_route, &document, &body_id) else {
            return not_submitted(InvalidNote);
        };
        let mut prepared = Vec::with_capacity(attachments.len());
        for (index, media) in attachments.iter().enumerate() {
            if !current() {
                return Err(SessionError::Terminal);
            }
            let data_id = note_id(&format!("mixed-media-{index}"), &command.operation);
            let route = if media.kind() == MixedNoteMediaKind::Video {
                video_route.as_ref().ok_or(SessionError::MediaUnavailable)?
            } else {
                &html_route
            };
            let Ok(asset) = media.prepare(route, &data_id) else {
                return not_submitted(InvalidNote);
            };
            prepared.push((route, data_id, asset));
        }
        if !current() {
            return Err(SessionError::Terminal);
        }
        self.favorites_writes.insert(command.operation.clone());
        let handed_off = AtomicBool::new(false);
        let body_phase_reached = AtomicBool::new(false);
        let result =
            note_upload::scoped_timeout(&current, std::time::Duration::from_secs(300), async {
                let mut receipts = Vec::with_capacity(prepared.len());
                for (reference, (route, data_id, asset)) in document.media().iter().zip(prepared) {
                    receipts.push(
                        asset
                            .upload(route, reference, data_id, &current, &handed_off)
                            .await?,
                    );
                }
                body_phase_reached.store(true, Ordering::Release);
                let uploaded =
                    note_upload::send_document(&html_route, body, &current, &handed_off).await?;
                UploadedMixedNote::bind(
                    &document, uploaded, receipts, client_id, source, body_id, summary_id, created,
                )
            })
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let Ok(note) = result else {
            return reply(NoteSaveResult::transfer_failure(
                if body_phase_reached.load(Ordering::Acquire) {
                    BodyUploadFailed
                } else {
                    MediaUploadFailed
                },
                handed_off.load(Ordering::Acquire),
            ));
        };
        // The user approved exact source revisions, not the latest location
        // under those IDs. If a source changes after body upload, do not
        // publish a different location or retry the partially handed-off draft.
        if !locations.is_empty() {
            let still_reviewed = self
                .resolve_location_copies(account, &locations, current.clone())
                .await;
            if !current() {
                return Err(SessionError::Terminal);
            }
            if still_reviewed.is_err() {
                return reply(NoteSaveResult::needs_review(LocationNotVerified));
            }
        }
        let before = current.clone();
        let result = self
            .client
            .favorite_register_uploaded_mixed_note_guarded(note, move || {
                anyhow::ensure!(before(), "Favorite confirmation ended");
                Ok(())
            })
            .await;
        if !current() {
            return Err(SessionError::Terminal);
        }
        reply(NoteSaveResult::registration(result))
    }

    /// Stage a single cloud page; no local checkpoint is advanced in this layer.
    pub(crate) async fn favorites_cloud_page(
        &self,
        expected: &str,
        cursor: &str,
        allowed: Arc<AtomicBool>,
        scope: Arc<AtomicBool>,
        scene_scope: Arc<AtomicBool>,
    ) -> Result<serde_json::Value, SessionError> {
        self.ensure_identity()?;
        if expected != self.expected_account {
            return Err(SessionError::AccountMismatch);
        }
        if cursor.len() > 10_924 {
            return Err(SessionError::InvalidPage);
        }
        let key = STANDARD
            .decode(cursor)
            .map_err(|_| SessionError::InvalidPage)?;
        let lease = self.client.account_lease().map_err(classify)?;
        let current = move || {
            lease.current()
                && allowed.load(Ordering::Acquire)
                && scope.load(Ordering::Acquire)
                && scene_scope.load(Ordering::Acquire)
        };
        if !current() {
            return Err(SessionError::Terminal);
        }
        let guard = current.clone();
        let page = self
            .client
            .favorites_delta_guarded(key, move || {
                anyhow::ensure!(guard(), "Favorite read scope ended");
                Ok(())
            })
            .await
            .map_err(classify)?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let read_current = current.clone();
        let client = &self.client;
        let mut details = hydrate_favorite_page_details(&page.changes, &current, move |ids| {
            let guard = read_current.clone();
            client.favorites_details_guarded(ids, move || {
                anyhow::ensure!(guard(), "Favorite detail scope ended");
                Ok(())
            })
        })
        .await?;
        if !current() {
            return Err(SessionError::Terminal);
        }
        let changes: Vec<_> = page
            .changes
            .into_iter()
            .map(|change| {
                let detail = details.remove(&change.id);
                project(change, detail)
            })
            .collect::<Result<_, _>>()?;
        let mut reply = serde_json::json!({
            "kind": "cloud_favorites_page", "account": self.expected_account, "cloudFavoritesPage": {
                "key": STANDARD.encode(page.next_key), "more": page.more, "changes": changes,
            }
        });
        fit_favorite_page_note_search(&mut reply);
        Ok(reply)
    }
}

fn source_id(operation: &str) -> Result<(String, u32), SessionError> {
    let nonce = u64::from_str_radix(&operation[..16], 16).map_err(|_| SessionError::InvalidPage)?;
    let created = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|v| u32::try_from(v.as_secs()).ok())
        .ok_or(SessionError::InvalidPage)?;
    Ok((format!("{nonce}{created}"), created))
}

fn text_note_fields(command: &CloudFavoriteWrite) -> Option<(&str, &[String])> {
    if command.id.is_some()
        || command.sequence.is_some()
        || command.text.is_some()
        || command.tags.is_some()
        || command.address.is_some()
    {
        return None;
    }
    let title = command.title.as_deref()?;
    let paragraphs = command.paragraphs.as_deref()?;
    (title.len() <= 256
        && paragraphs.len() <= 64
        && paragraphs
            .iter()
            .try_fold(title.len(), |n, paragraph| {
                n.checked_add(paragraph.len()).filter(|&n| n <= 8192)
            })
            .is_some())
    .then_some((title, paragraphs))
}

fn note_id(kind: &str, operation: &str) -> String {
    note_upload::lower_md5(format!("favorite-note:{kind}:{operation}").as_bytes())
}

fn tag_index_ids(targets: &[CloudFavoriteTagIndexTarget]) -> Option<Vec<u32>> {
    if !(1..=BATCH_LIMIT).contains(&targets.len()) {
        return None;
    }
    let ids: Vec<_> = targets.iter().map(|target| target.id).collect();
    (!ids.contains(&0) && ids.iter().collect::<std::collections::BTreeSet<_>>().len() == ids.len())
        .then_some(ids)
}

fn tag_index_entry(target: &CloudFavoriteTagIndexTarget, detail: &Detail) -> serde_json::Value {
    let inspected = target.id == detail.id
        && target.sequence > 0
        && detail.sequence == target.sequence
        && !detail.deleted;
    let doc = inspected
        .then(|| content::document(&detail.content))
        .flatten();
    let tags = doc.as_ref().and_then(|doc| tag_fields(doc.root_element()));
    let date = doc
        .as_ref()
        .and_then(|doc| favorite_creation_date(doc.root_element(), &detail.content));
    let note_search = doc
        .as_ref()
        .and_then(|doc| note_search_summary(doc.root_element()));
    let (created_at, fallback) = FavoriteCreationDate::wire(date);
    let mut row = serde_json::json!({
        "id": target.id, "sequence": target.sequence, "inspected": inspected, "tags": tags,
        "createdAt": created_at,
        "creationIndexed": inspected.then_some(true),
        "dateFallsBackToUpdate": fallback,
    });
    if let Some(note_search) = note_search {
        row["noteSearch"] = serde_json::json!(note_search);
    }
    row
}

/// Hydrate an authenticated delta without fetching a replacement delta. The
/// budget belongs to the whole page, not each group of details. The caller
/// must use the strict, authenticated 402 decoder and the same scope for
/// each read. Nothing is returned while any group is unconfirmed.
async fn hydrate_favorite_page_details<Read, Reply>(
    changes: &[Change],
    current: &impl Fn() -> bool,
    mut read: Read,
) -> Result<BTreeMap<u32, Detail>, SessionError>
where
    Read: FnMut(Vec<u32>) -> Reply,
    Reply: std::future::Future<Output = anyhow::Result<Vec<Detail>>>,
{
    let live = changes
        .iter()
        .filter(|change| !change.deleted)
        .collect::<Vec<_>>();
    let mut retry_available = true;
    let mut staged = BTreeMap::new();
    for batch in live.chunks(BATCH_LIMIT) {
        let ids = batch.iter().map(|change| change.id).collect::<Vec<_>>();
        loop {
            if !current() {
                return Err(SessionError::Terminal);
            }
            let result = read(ids.clone()).await;
            if !current() {
                return Err(SessionError::Terminal);
            }
            let rows = match result {
                Ok(rows) => rows,
                Err(error)
                    if retry_available
                        && error.downcast_ref::<TransportError>()
                            == Some(&TransportError::Timeout) =>
                {
                    retry_available = false;
                    continue;
                }
                Err(error) => return Err(classify(error)),
            };
            // The production decoder has already checked count and scope.
            // Prove the same entire set here before judging any sequence stale.
            let mut actual = BTreeMap::new();
            for detail in rows {
                if !ids.contains(&detail.id) || actual.insert(detail.id, detail).is_some() {
                    return Err(SessionError::InvalidPage);
                }
            }
            if actual.len() != ids.len() {
                return Err(SessionError::InvalidPage);
            }
            let stale = batch.iter().any(|change| {
                actual
                    .get(&change.id)
                    .is_some_and(|detail| detail.sequence != 0 && detail.sequence < change.sequence)
            });
            if stale {
                if !retry_available {
                    return Err(SessionError::InvalidPage);
                }
                retry_available = false;
                continue;
            }
            staged.extend(actual);
            break;
        }
    }
    Ok(staged)
}

fn project(change: Change, detail: Option<Detail>) -> Result<serde_json::Value, SessionError> {
    if change.deleted {
        let mut row = serde_json::json!({
            "id": change.id, "sequence": change.sequence, "type": change.kind,
            "updated": change.updated, "deleted": true, "title": "", "preview": "",
        });
        // Only a versioned deletion explicitly announced by FavSync may
        // resolve the pending deletion. A GET-hydrated tombstone below can
        // affect the inventory, but its sequence may include the live delta.
        if change.sequence > 0 {
            row["syncDeletion"] = serde_json::json!(true);
        }
        return Ok(row);
    }
    let detail = detail.ok_or(SessionError::InvalidPage)?;
    if change.id != detail.id || (detail.sequence != 0 && detail.sequence < change.sequence) {
        return Err(SessionError::InvalidPage);
    }
    let inspected = !detail.deleted && detail.sequence != 0;
    let FavoritePreview {
        title,
        preview,
        tags,
        date,
        note_search,
    } = if detail.deleted {
        FavoritePreview::default()
    } else {
        preview_fields(
            &detail.content,
            inspected,
            inspected && change.kind == 18 && detail.sequence == change.sequence,
        )
    };
    let (created_at, fallback) = FavoriteCreationDate::wire(date);
    let mut row = serde_json::json!({
        "id": change.id,
        "sequence": detail.sequence.max(change.sequence),
        "type": change.kind,
        "updated": detail.updated.max(change.updated),
        "deleted": detail.deleted,
        "title": title,
        "preview": preview,
        "tags": tags,
        "tagIndexed": inspected.then_some(true),
        "createdAt": created_at,
        "creationIndexed": inspected.then_some(true),
        "dateFallsBackToUpdate": fallback,
    });
    if let Some(note_search) = note_search {
        row["noteSearch"] = serde_json::json!(note_search);
    }
    Ok(row)
}

/// Keep supplemental local-search data from breaking otherwise deliverable
/// pages at the compact JSON limit (`session_ffi::MAX_REPLY`). The existing
/// bounded detail backfill can independently hydrate the omitted fields.
fn fit_favorite_page_note_search(reply: &mut serde_json::Value) {
    const REPLY_LIMIT: usize = 2 * 1024 * 1024;
    let rows = &reply["cloudFavoritesPage"]["changes"];
    if !rows
        .as_array()
        .is_some_and(|rows| rows.iter().any(|row| row.get("noteSearch").is_some()))
        || !serde_json::to_vec(reply).is_ok_and(|wire| wire.len() > REPLY_LIMIT)
    {
        return;
    }
    if let Some(rows) = reply["cloudFavoritesPage"]["changes"].as_array_mut() {
        for row in rows.iter_mut().filter_map(serde_json::Value::as_object_mut) {
            row.remove("noteSearch");
        }
    }
}

// Whole-XML replacement is supported only for a simple, self-created text
// favorite. Keep every unrelated subtree and attribute from the exact read.
struct PlainEdit<'a> {
    raw: &'a str,
    desc: std::ops::Range<usize>,
    version: std::ops::Range<usize>,
    original_version: u32,
}

fn plain_edit_shape<'a>(raw: &'a [u8], account: &str) -> Option<PlainEdit<'a>> {
    let raw = std::str::from_utf8(raw).ok()?;
    if raw.len() > 16_384 || !raw.starts_with("<favitem") {
        return None;
    }
    let doc = roxmltree::Document::parse_with_options(
        raw,
        roxmltree::ParsingOptions {
            allow_dtd: false,
            nodes_limit: 256,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    if !root.has_tag_name("favitem") || root.attribute("type") != Some("1") {
        return None;
    }
    if !root.children().filter(|n| n.is_element()).all(|n| {
        matches!(
            n.tag_name().name(),
            "title" | "desc" | "source" | "taglist" | "tagidlist" | "deviceid"
        )
    }) {
        return None;
    }
    let one = |name| {
        let mut children = root.children().filter(|n| n.has_tag_name(name));
        let value = children.next()?;
        if children.next().is_some() {
            None
        } else {
            Some(value)
        }
    };
    let desc = one("desc")?;
    if desc.attributes().len() != 0 || !desc.children().all(|n| n.is_text()) {
        return None;
    }
    let source = one("source")?;
    if source.attribute("sourcetype") != Some("6")
        || source
            .children()
            .filter(|n| n.has_tag_name("fromusr"))
            .count()
            != 1
        || source
            .children()
            .find(|n| n.has_tag_name("fromusr"))
            .and_then(|n| n.text())
            != Some(account)
    {
        return None;
    }
    let version = root.attribute_node("version")?;
    let original_version = version
        .value()
        .parse::<u32>()
        .ok()
        .filter(|v| *v < u32::MAX)?;
    Some(PlainEdit {
        raw,
        desc: desc.range(),
        version: version.range_value(),
        original_version,
    })
}

fn edit_plain_text(raw: &[u8], account: &str, text: &str) -> Option<String> {
    if text.len() > 8192 || text.trim().is_empty() || !text.chars().all(|c| {
        matches!(c, '\t' | '\n' | '\r' | ' '..='\u{d7ff}' | '\u{e000}'..='\u{fffd}' | '\u{10000}'..='\u{10ffff}')
    }) { return None; }
    let plan = plain_edit_shape(raw, account)?;
    if plan.version.end > plan.desc.start {
        return None;
    }
    let text = text
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;");
    let mut output = plan.raw.to_owned();
    output.replace_range(plan.desc, &format!("<desc>{text}</desc>"));
    output.replace_range(plan.version, &(plan.original_version + 1).to_string());
    (output.len() <= 32 * 1024).then_some(output)
}

fn detail_fields(raw: &[u8]) -> Option<(String, String, Option<Vec<String>>)> {
    let doc = roxmltree::Document::parse_with_options(
        std::str::from_utf8(raw).ok()?,
        roxmltree::ParsingOptions {
            allow_dtd: false,
            nodes_limit: 16_384,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    if !root.has_tag_name("favitem") {
        return None;
    }
    let field = |name, limit| {
        root.children()
            .find(|n| n.has_tag_name(name))
            .and_then(|n| n.text())
            .map_or_else(String::new, |v| clean(v, limit))
    };
    Some((field("title", 256), field("desc", 8192), tag_fields(root)))
}

fn tag_fields(root: roxmltree::Node<'_, '_>) -> Option<Vec<String>> {
    // ID-only metadata does not prove that an item has no labels. Do not
    // index it as untagged, or let an editor overwrite unresolved labels.
    let ids_only = root.children().any(|node| {
        node.has_tag_name("tagidlist")
            && node.children().any(|child| {
                child.is_element() || child.text().is_some_and(|text| !text.trim().is_empty())
            })
    });
    let mut lists = root.children().filter(|n| n.has_tag_name("taglist"));
    match (lists.next(), lists.next()) {
        (None, None) => (!ids_only).then(Vec::new),
        (Some(list), None) => {
            let rows: Vec<Option<&str>> = list
                .children()
                .filter(|n| n.is_element())
                .map(|tag| {
                    if tag.has_tag_name("tag") && !tag.children().any(|n| n.is_element()) {
                        tag.text().filter(|s| {
                            !s.is_empty() && s.len() <= 80 && s.trim() == *s && clean(s, 80) == *s
                        })
                    } else {
                        None
                    }
                })
                .take(13)
                .collect();
            if rows.len() > 12 || (rows.is_empty() && ids_only) || rows.iter().any(Option::is_none)
            {
                None
            } else {
                Some(rows.into_iter().flatten().map(str::to_owned).collect())
            }
        }
        _ => None,
    }
}

#[derive(Debug, PartialEq, Eq)]
enum FavoriteCreationDate {
    Timestamp(u32),
    FallbackToUpdate,
}

impl FavoriteCreationDate {
    fn wire(date: Option<Self>) -> (Option<u32>, Option<bool>) {
        match date {
            Some(Self::Timestamp(seconds)) => (Some(seconds), None),
            Some(Self::FallbackToUpdate) => (None, Some(true)),
            None => (None, None),
        }
    }
}

/// Follow only the native item's own `source/createtime`. A missing or zero
/// timestamp in this canonical scope permits the caller's independent update
/// time; a malformed or ambiguous source does not. Never return source text.
fn favorite_creation_date(
    root: roxmltree::Node<'_, '_>,
    raw: &[u8],
) -> Option<FavoriteCreationDate> {
    let named =
        |node: roxmltree::Node<'_, '_>, name| node.is_element() && node.tag_name().name() == name;
    let alias_attribute = |node: roxmltree::Node<'_, '_>| {
        node.attributes()
            .any(|attribute| matches!(attribute.name(), "source" | "createtime"))
    };
    let vacant_text = |node: roxmltree::Node<'_, '_>| {
        node.children().all(|child| {
            !child.is_text()
                || child.text().is_some_and(|text| {
                    text.bytes()
                        .all(|b| matches!(b, b' ' | b'\t' | b'\n' | b'\r'))
                })
        })
    };
    if !named(root, "favitem")
        || root.tag_name().namespace().is_some()
        || !vacant_text(root)
        || alias_attribute(root)
    {
        return None;
    }
    let mut source = None;
    let mut date = None;
    // Namespaced aliases still conflict with a field in the same scope.
    // Provenance in a separate attachment is not the root item's date.
    for node in root.children().filter(roxmltree::Node::is_element) {
        if named(node, "createtime") {
            return None;
        }
        if named(node, "source") {
            if node.tag_name().namespace().is_some()
                || !vacant_text(node)
                || source.replace(node).is_some()
            {
                return None;
            }
            for field in node.descendants().filter(roxmltree::Node::is_element) {
                if alias_attribute(field) || (field != node && named(field, "source")) {
                    return None;
                }
                if named(field, "createtime")
                    && (field.parent() != Some(node)
                        || field.tag_name().namespace().is_some()
                        || date.replace(field).is_some())
                {
                    return None;
                }
            }
        }
    }
    if let Some(date) = date {
        let text = std::str::from_utf8(raw.get(date.range())?)
            .ok()?
            .strip_prefix("<createtime>")?
            .strip_suffix("</createtime>")?;
        let seconds = text.parse::<u32>().ok()?;
        if seconds.to_string() != text {
            return None;
        }
        if seconds != 0 {
            return Some(FavoriteCreationDate::Timestamp(seconds));
        }
    }
    // Without a positive root timestamp, do not turn unrecognized locations
    // or aliases into an apparent absence and enable the fallback.
    let unscoped_alias = root
        .children()
        .filter(roxmltree::Node::is_element)
        .any(|node| {
            Some(node) != source
                && node
                    .descendants()
                    .filter(roxmltree::Node::is_element)
                    .any(|field| {
                        named(field, "source")
                            || named(field, "createtime")
                            || alias_attribute(field)
                    })
        });
    (!unscoped_alias).then_some(FavoriteCreationDate::FallbackToUpdate)
}

#[derive(Debug, Default, PartialEq, Eq)]
struct FavoritePreview {
    title: String,
    preview: String,
    tags: Option<Vec<String>>,
    date: Option<FavoriteCreationDate>,
    note_search: Option<NoteSearchSummary>,
}

#[derive(Debug, Default, PartialEq, Eq, serde::Serialize)]
struct NoteSearchSummary {
    rows: Vec<String>,
    complete: bool,
}

/// Project the native classic note's already-synced text-summary role only.
/// Native skips exact htmlid="WeNoteHtmlFile" before dispatching by datatype
/// (0x3d10308 -> 0x3d2e2a4); datatype 1 consumes direct datadesc, not datatitle.
/// No document/resource read and no recursive transcript search occurs here.
fn note_search_summary(root: roxmltree::Node<'_, '_>) -> Option<NoteSearchSummary> {
    const MAX_ROWS: usize = 12;
    const MAX_BYTES: usize = 512;
    let named =
        |node: roxmltree::Node<'_, '_>, name| node.is_element() && node.tag_name().name() == name;
    if !named(root, "favitem")
        || root.tag_name().namespace().is_some()
        || root.attribute("type") != Some("18")
        || root
            .attributes()
            .any(|a| a.name() == "type" && a.namespace().is_some())
    {
        return None;
    }
    let mut lists = root.children().filter(|node| named(*node, "datalist"));
    let Some(list) = lists.next() else {
        return Some(NoteSearchSummary::default());
    };
    if lists.next().is_some()
        || list.tag_name().namespace().is_some()
        || root.attributes().any(|a| a.name() == "datalist")
    {
        return Some(NoteSearchSummary::default());
    }
    let mut result = NoteSearchSummary {
        rows: Vec::new(),
        complete: true,
    };
    let mut remaining = MAX_BYTES;
    let mut observed = 0;
    if list
        .attributes()
        .any(|a| a.name() != "count" || a.namespace().is_some())
    {
        result.complete = false;
    }
    for row in list.children() {
        if !row.is_element() {
            result.complete &= row.is_comment()
                || (row.is_text() && row.text().is_some_and(|value| value.trim().is_empty()));
            continue;
        }
        if !named(row, "dataitem") || row.tag_name().namespace().is_some() {
            result.complete = false;
            continue;
        }
        observed += 1;
        let ambiguous_attribute = |name| {
            row.attributes()
                .any(|attr| attr.name() == name && attr.namespace().is_some())
                || row.children().any(|field| named(field, name))
        };
        if ambiguous_attribute("htmlid") {
            result.complete = false;
            continue;
        }
        if row.attribute("htmlid") == Some("WeNoteHtmlFile") {
            continue;
        }
        let kind = row.attribute("datatype").and_then(|raw| {
            let kind = raw.parse::<i32>().ok()?;
            (kind > 0 && kind.to_string() == raw).then_some(kind)
        });
        if ambiguous_attribute("datatype") || kind.is_none() {
            result.complete = false;
            continue;
        }
        if kind != Some(1) {
            continue;
        }
        let mut fields = row
            .descendants()
            .skip(1)
            .filter(|field| named(*field, "datadesc"));
        let Some(field) = fields.next() else {
            result.complete = false;
            continue;
        };
        if fields.next().is_some()
            || field.parent() != Some(row)
            || field.tag_name().namespace().is_some()
            || field.attributes().len() != 0
            || row.attributes().any(|a| a.name() == "datadesc")
            || !field.children().all(|child| child.is_text())
        {
            result.complete = false;
            continue;
        }
        let raw = field.text().unwrap_or_default();
        // U+0085 is whitespace to trim(), but also a disallowed C1 control.
        // Report the information loss even when it was only at an edge.
        result.complete &= !raw.contains('\u{85}');
        let text = raw.trim();
        if text.is_empty() {
            continue;
        }
        if result.rows.len() == MAX_ROWS {
            result.complete = false;
            continue;
        }
        let mut bounded = String::new();
        for ch in text.chars() {
            if !safe_note_search_char(ch) {
                result.complete = false;
                continue;
            }
            if bounded.len() + ch.len_utf8() > remaining {
                result.complete = false;
                break;
            }
            bounded.push(ch);
        }
        let bounded = bounded.trim();
        if !bounded.is_empty() {
            remaining -= bounded.len();
            result.rows.push(bounded.to_owned());
        }
    }
    if let Some(count) = list.attribute("count") {
        result.complete &= count == observed.to_string();
    }
    Some(result)
}

fn safe_note_search_char(ch: char) -> bool {
    (!ch.is_control() || matches!(ch, '\t' | '\n' | '\r'))
        && !matches!(ch,
            '\u{00ad}' | '\u{0600}'..='\u{0605}' | '\u{061c}' | '\u{06dd}'
            | '\u{070f}' | '\u{0890}'..='\u{0891}' | '\u{08e2}' | '\u{180e}'
            | '\u{200b}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}'
            | '\u{2060}'..='\u{2064}' | '\u{2066}'..='\u{206f}' | '\u{feff}'
            | '\u{fff9}'..='\u{fffb}' | '\u{fffe}' | '\u{ffff}' | '\u{110bd}'
            | '\u{110cd}' | '\u{13430}'..='\u{1343f}' | '\u{1bca0}'..='\u{1bca3}'
            | '\u{1d173}'..='\u{1d17a}' | '\u{e0001}' | '\u{e0020}'..='\u{e007f}'
        )
}

fn preview_fields(
    raw: &[u8],
    inspect_metadata: bool,
    inspect_note_summary: bool,
) -> FavoritePreview {
    let Some(doc) = content::document(raw) else {
        return Default::default();
    };
    let root = doc.root_element();
    FavoritePreview {
        title: content::display(root, "title", 256),
        preview: content::display(root, "desc", 1024),
        tags: inspect_metadata.then(|| tag_fields(root)).flatten(),
        date: inspect_metadata
            .then(|| favorite_creation_date(root, raw))
            .flatten(),
        note_search: inspect_note_summary
            .then(|| note_search_summary(root))
            .flatten(),
    }
}

fn clean(text: &str, bytes: usize) -> String {
    clean_untrimmed(text.trim(), bytes)
}

fn clean_untrimmed(text: &str, bytes: usize) -> String {
    let mut out = String::new();
    for ch in text.chars().filter(|c| {
        (!c.is_control() || matches!(c, '\n' | '\r' | '\t'))
            && !matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
    }) {
        if out.len() + ch.len_utf8() > bytes { break; }
        out.push(ch);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn favorites_note_body_exact_admission_rejects_wrong_versions_before_storage() {
        let xml = concat!(
            "<favitem type='18'><datalist><dataitem datatype='8' dataid='fixture-body' htmlid='WeNoteHtmlFile'>",
            "<datafmt>htm</datafmt><cdn_dataurl>fixture.body</cdn_dataurl>",
            "<cdn_datakey>00112233445566778899aabbccddeeff</cdn_datakey><fullsize>12</fullsize>",
            "<fullmd5>00112233445566778899aabbccddeeff</fullmd5></dataitem></datalist></favitem>"
        );
        let sequence = std::num::NonZeroU32::new(7).unwrap();
        let make_detail = |id, sequence, deleted, xml: &str| Detail {
            id,
            sequence,
            deleted,
            updated: 5,
            content: xml.as_bytes().to_vec(),
        };
        let exact = make_detail(41, 7, false, xml);
        assert!(scoped_note_body_source(&exact, 41, sequence).is_some());
        for denied in [
            make_detail(41, 6, false, xml), // older
            make_detail(41, 8, false, xml), // newer, same locator is not authority
            make_detail(41, 0, false, xml),
            make_detail(41, 7, true, xml),
            make_detail(42, 7, false, xml),
            make_detail(41, 7, false, "<favitem type='5'/>"),
            make_detail(41, 7, false, "<favitem type='18'><datalist/></favitem>"),
        ] {
            assert!(scoped_note_body_source(&denied, 41, sequence).is_none());
        }
        assert!(scoped_note_body_source(&exact, 0, sequence).is_none());
    }

    #[test]
    fn favorites_inline_save_issue_is_scoped_and_redacted() {
        for (inline, handed_off, result, expected) in [
            (true, true, Ok(NoteRegistration::Confirmed { id: 41 }), None),
            (
                true,
                true,
                Ok(NoteRegistration::AwaitingReadback { id: 41 }),
                Some("readback_unconfirmed"),
            ),
            (
                true,
                true,
                Ok(NoteRegistration::AwaitingReadback { id: 0 }),
                None,
            ),
            (
                true,
                false,
                Ok(NoteRegistration::AwaitingReadback { id: 41 }),
                None,
            ),
            (
                true,
                true,
                Err(ServiceRejected::new(Service::Favorites, -435).into()),
                Some("registration_refused"),
            ),
            (
                true,
                true,
                Err(
                    anyhow::Error::new(ServiceRejected::new(Service::Favorites, -399))
                        .context("private-response"),
                ),
                Some("registration_resources_refused"),
            ),
            (
                true,
                true,
                Err(ServiceRejected::new(Service::NativeEnvelope, -399).into()),
                Some("registration_unconfirmed"),
            ),
            (
                true,
                true,
                Err(TransportError::Timeout.into()),
                Some("registration_unconfirmed"),
            ),
            (
                true,
                true,
                Err(anyhow::anyhow!("private-response")),
                Some("registration_unconfirmed"),
            ),
            (
                true,
                true,
                Err(anyhow::anyhow!("private-response").context(NativeRequestNotSubmitted)),
                None,
            ),
            (
                true,
                false,
                Err(ServiceRejected::new(Service::Favorites, -399).into()),
                None,
            ),
            (
                false,
                true,
                Err(ServiceRejected::new(Service::Favorites, -399).into()),
                None,
            ),
        ] {
            let rendered = serde_json::json!(inline_save_issue(inline, handed_off, &result));
            assert_eq!(rendered, serde_json::json!(expected));
            let bytes = rendered.to_string();
            assert!(
                !bytes.contains("private-response")
                    && !bytes.contains("-399")
                    && !bytes.contains("-435")
            );
        }
    }

    #[test]
    fn favorites_note_save_redacts_failure_and_keeps_registration_fence() {
        use NoteSaveIssue::*;
        let owner = "fixture-owner";
        for (result, status, id, issue) in [
            (
                Ok(NoteRegistration::Confirmed { id: 41 }),
                "accepted",
                Some(41),
                None,
            ),
            (
                Ok(NoteRegistration::AwaitingReadback { id: 61 }),
                "needs_review",
                Some(61),
                Some(ReadbackUnconfirmed),
            ),
            (
                Err(ServiceRejected::new(Service::Favorites, -399).into()),
                "needs_review",
                None,
                Some(RegistrationResourcesRefused),
            ),
            (
                Err(ServiceRejected::new(Service::Favorites, -7).into()),
                "needs_review",
                None,
                Some(RegistrationRefused),
            ),
            (
                Err(ServiceRejected::new(Service::NativeEnvelope, -399).into()),
                "needs_review",
                None,
                Some(RegistrationUnconfirmed),
            ),
            (
                Err(anyhow::anyhow!("private-transport-detail").context(NativeRequestNotSubmitted)),
                "needs_review",
                None,
                Some(RegistrationNotSent),
            ),
            (
                Err(anyhow::anyhow!("private-transport-detail")),
                "needs_review",
                None,
                Some(RegistrationUnconfirmed),
            ),
        ] {
            let receipt = NoteSaveResult::registration(result).reply(owner);
            assert_eq!(receipt["account"], owner);
            let receipt = &receipt["cloudFavoriteWrite"];
            assert_eq!(receipt["outcome"], status);
            assert_eq!(receipt["id"], serde_json::json!(id));
            assert_eq!(
                receipt["noteSaveIssue"],
                serde_json::json!(issue.map(NoteSaveIssue::label))
            );
            assert!(!receipt.to_string().contains("private-transport-detail"));
        }
        for selected in [BodyUploadFailed, MediaUploadFailed] {
            let before = NoteSaveResult::transfer_failure(selected, false).reply(owner);
            assert_eq!(before["cloudFavoriteWrite"]["outcome"], "not_submitted");
            let after = NoteSaveResult::transfer_failure(selected, true).reply(owner);
            assert_eq!(after["cloudFavoriteWrite"]["outcome"], "needs_review");
            assert_eq!(
                before["cloudFavoriteWrite"]["noteSaveIssue"],
                selected.label()
            );
            assert_eq!(
                after["cloudFavoriteWrite"]["noteSaveIssue"],
                selected.label()
            );
        }
    }

    #[test]
    fn favorites_chat_visual_control_binds_verified_original_to_exact_source() {
        use serde_json::json;
        use sha2::{Digest, Sha256};

        let picture = crate::pictures::fixture_preview().unwrap();
        let video = crate::videos::DEMO_CLIP;
        for (original, format, kind, outgoing) in [
            (picture.as_slice(), "jpg", 3, false),
            (video, "mp4", 43, true),
        ] {
            let len = original.len();
            let md5 = note_upload::lower_md5(original);
            let image = format!("<msg><img cdnbigimgurl='picture-opaque' aeskey='0123456789abcdef0123456789abcdef' hdlength='{len}' md5='{md5}'/></msg>");
            let movie = format!("<msg><videomsg cdnrawvideourl='movie-opaque' cdnrawvideoaeskey='0123456789abcdef0123456789abcdef' rawlength='{len}' rawmd5='{md5}'/></msg>");
            let owner = "wxid_fixture_owner";
            let peer = "wxid_fixture_peer";
            let (from, to) = if outgoing {
                (owner, peer)
            } else {
                (peer, owner)
            };
            let xml = if kind == 3 { &image } else { &movie };
            let payload = |message_type| {
                STANDARD.encode(crate::fixture_message_kind(
                    from,
                    to,
                    xml,
                    31,
                    100,
                    message_type,
                ))
            };
            let request = json!({"kind":"save_chat_visual", "account":owner, "generation":1,
                "operation":"11223344556677889900aabbccddeeff", "thread":peer,
                "direction":if outgoing { "outbound" } else { "inbound" }, "message_id":"31",
                "format":format, "source_packet":payload(kind),
                "source_sha256":format!("{:x}", Sha256::digest(original))});
            let valid =
                serde_json::from_value::<CloudFavoriteBinaryWrite>(request.clone()).unwrap();
            assert!(valid.admits_blob_count(2));
            assert!(
                !valid.admits_blob_count(0)
                    && !valid.admits_blob_count(1)
                    && !valid.admits_blob_count(3)
            );
            let CloudFavoriteBinaryWrite::ChatVisual(valid) = valid else {
                unreachable!()
            };
            let payloads = [original, picture.as_slice()];
            let (actual_id, actual_outgoing, validated) = valid.validated_input(&payloads).unwrap();
            assert_eq!(
                (actual_id, actual_outgoing, validated.original),
                (31, outgoing, original)
            );

            for (field, value) in [
                ("message_id", json!("030")),
                ("thread", json!("wxid_other_peer")),
                (
                    "direction",
                    json!(if outgoing { "inbound" } else { "outbound" }),
                ),
                ("source_sha256", json!("0".repeat(64))),
                (
                    "source_packet",
                    json!(payload(if kind == 3 { 49 } else { 62 })),
                ),
                (
                    "source_packet",
                    json!(STANDARD.encode(crate::fixture_message_kind(
                        from,
                        to,
                        &xml.replace(&md5, &"0".repeat(32)),
                        31,
                        100,
                        kind
                    ))),
                ),
                ("format", json!(if kind == 3 { "mp4" } else { "png" })),
            ] {
                let mut mismatch = request.clone();
                mismatch[field] = value;
                let decoded =
                    serde_json::from_value::<CloudFavoriteChatVisualWrite>(mismatch).unwrap();
                assert!(decoded.validated_input(&payloads).is_none(), "{field}");
            }
            let mut modified = original.to_vec();
            modified[0] ^= 1;
            let mismatched = [modified.as_slice(), picture.as_slice()];
            assert!(valid.validated_input(&mismatched).is_none());
            let mut unknown = request;
            unknown["sourceid"] = json!("not supplied by callers");
            assert!(serde_json::from_value::<CloudFavoriteBinaryWrite>(unknown).is_err());
        }
    }

    #[test]
    fn favorites_chat_record_capability_is_live_exact_version_and_not_a_media_token() {
        let xml = r#"<favitem type="14"><title>聊天记录</title><datalist count="1">
            <dataitem datatype="1"><datasrcname>Alice</datasrcname><datasrctime>09:02</datasrctime>
            <datadesc>fixture</datadesc></dataitem></datalist></favitem>"#
            .as_bytes();
        let make = |id, sequence, deleted, content: &[u8]| Detail {
            id,
            sequence,
            updated: 1,
            deleted,
            content: content.to_vec(),
        };
        let detail = make(41, 9, false, xml);
        let capability = chat_record_capability("fixture", &detail).unwrap();
        assert_eq!(capability.len(), 64);
        assert_eq!(capability, chat_record_revision("fixture", &detail));
        assert_ne!(capability, chat_record_revision("another", &detail));
        assert_ne!(
            capability,
            chat_record_revision("fixture", &make(42, 9, false, xml))
        );
        assert_ne!(
            capability,
            chat_record_revision("fixture", &make(41, 10, false, xml))
        );
        assert_ne!(
            capability,
            chat_record_revision(
                "fixture",
                &make(
                    41,
                    9,
                    false,
                    &String::from_utf8_lossy(xml)
                        .replace("09:02", "09:03")
                        .into_bytes()
                )
            )
        );
        assert_ne!(capability, standalone_original_revision("fixture", &detail));
        assert!(chat_record_capability("fixture", &make(41, 9, true, xml)).is_none());
        assert!(chat_record_capability("fixture", &make(41, 0, false, xml)).is_none());
        let wrong_type = String::from_utf8_lossy(xml).replace("type=\"14\"", "type=\"18\"");
        assert!(
            chat_record_capability("fixture", &make(41, 9, false, wrong_type.as_bytes())).is_none()
        );
    }

    #[test]
    fn favorites_chat_record_original_resolves_only_exact_parent_revision_and_row() {
        let xml = br#"<favitem type="14"><datalist count="2">
            <dataitem datatype="1" dataid="text1"><datadesc>First</datadesc></dataitem>
            <dataitem datatype="2" dataid="0123456789abcdef0123456789abcdef">
            <datasrcname>Source</datasrcname><datafmt>png</datafmt>
            <cdn_dataurl>picture.opaque</cdn_dataurl><cdn_datakey>0123456789abcdef0123456789abcdef</cdn_datakey>
            <fullsize>256</fullsize><fullmd5>f123456789abcdef0123456789abcdef</fullmd5>
            </dataitem></datalist></favitem>"#;
        let make = |sequence, content: &[u8]| Detail {
            id: 41,
            sequence,
            updated: 1,
            deleted: false,
            content: content.to_vec(),
        };
        let detail = make(9, xml);
        let revision = chat_record_revision("fixture", &detail);
        let selected = FavoriteOriginalTarget::ChatRecordEntry(1, &revision);
        assert_eq!(selected.resolve("fixture", &detail).unwrap().len(), 256);
        for index in [0, 2, 127] {
            assert!(FavoriteOriginalTarget::ChatRecordEntry(index, &revision)
                .resolve("fixture", &detail)
                .is_none());
        }
        assert!(selected.resolve("other", &detail).is_none());
        assert!(selected.resolve("fixture", &make(10, xml)).is_none());
        let different = String::from_utf8_lossy(xml).replace("First", "Changed");
        assert!(selected
            .resolve("fixture", &make(9, different.as_bytes()))
            .is_none());
        assert!(FavoriteOriginalTarget::Note(1)
            .resolve("fixture", &detail)
            .is_none());
        assert!(FavoriteOriginalTarget::Standalone(&revision)
            .resolve("fixture", &detail)
            .is_none());
    }

    #[test]
    fn favorites_standalone_preview_token_binds_account_item_sequence_and_complete_declaration() {
        let make = |id, sequence, xml: &[u8]| Detail {
            id,
            sequence,
            updated: 1,
            deleted: false,
            content: xml.to_vec(),
        };
        let first = b"<favitem type='2'><title>image</title></favitem>";
        let detail = make(32, 7, first);
        let token = standalone_original_revision("account", &detail);
        assert_eq!(token.len(), 64);
        assert_ne!(token, standalone_original_revision("another", &detail));
        assert_ne!(
            token,
            standalone_original_revision("account", &make(33, 7, first))
        );
        assert_ne!(
            token,
            standalone_original_revision("account", &make(32, 8, first))
        );
        assert_ne!(
            token,
            standalone_original_revision(
                "account",
                &make(32, 7, b"<favitem type='2'><title>edited</title></favitem>")
            )
        );
        assert_ne!(token, location_copy_revision("account", &detail));
        assert!(FavoriteOriginalTarget::Standalone(&token)
            .resolve("account", &detail)
            .is_none());

        let declared = br#"<favitem type="2"><title>image</title><datalist>
            <dataitem datatype="2" dataid="0123456789abcdef0123456789abcdef">
            <datafmt>png</datafmt><cdn_dataurl>original.private.locator</cdn_dataurl>
            <cdn_datakey>0123456789abcdef0123456789abcdef</cdn_datakey><fullsize>256</fullsize>
            <fullmd5>f123456789abcdef0123456789abcdef</fullmd5></dataitem></datalist></favitem>"#;
        let positive = make(32, 7, declared);
        let advertised = standalone_original_preview("account", &positive).unwrap();
        assert_eq!(
            advertised,
            serde_json::json!({"kind":"image","format":"png","byteCount":256,
            "revision":standalone_original_revision("account", &positive)})
        );
        let revision = advertised["revision"].as_str().unwrap();
        let target = FavoriteOriginalTarget::Standalone(revision);
        assert_eq!(target.resolve("account", &positive).unwrap().len(), 256);
        assert!(target.resolve("other", &positive).is_none());
        assert!(target.resolve("account", &make(32, 8, declared)).is_none());
        assert!(FavoriteOriginalTarget::Note(1)
            .resolve("account", &positive)
            .is_none());
        assert!(standalone_original_preview(
            "account",
            &Detail {
                deleted: true,
                ..positive
            }
        )
        .is_none());
    }

    #[test]
    fn favorites_standalone_file_preview_exposes_only_bounded_display_metadata() {
        let xml = r#"<favitem type="8"><datalist>
            <dataitem datatype="8" dataid="0123456789abcdef0123456789abcdef">
            <datafmt>pdf</datafmt><datatitle>会议原件 &amp; 附件.pdf</datatitle>
            <cdn_dataurl>file.private.locator</cdn_dataurl>
            <cdn_datakey>0123456789abcdef0123456789abcdef</cdn_datakey><fullsize>1024</fullsize>
            <fullmd5>f123456789abcdef0123456789abcdef</fullmd5></dataitem></datalist></favitem>"#;
        let make = |xml: &str| Detail {
            id: 12,
            sequence: 7,
            updated: 1,
            deleted: false,
            content: xml.as_bytes().to_vec(),
        };
        let detail = make(xml);
        let advertised = standalone_original_preview("account", &detail).unwrap();
        let revision = advertised["revision"].as_str().unwrap();
        assert_eq!(
            advertised,
            serde_json::json!({"kind":"file","format":"file","byteCount":1024,
            "name":"会议原件 & 附件.pdf","revision":standalone_original_revision("account", &detail)})
        );
        let serialized = advertised.to_string();
        assert!(!serialized.contains("private.locator"));
        assert!(!serialized.contains("0123456789abcdef0123456789abcdef"));
        let changed = make(&xml.replace("会议原件", "别的文件"));
        let target = FavoriteOriginalTarget::Standalone(revision);
        assert!(target.resolve("account", &changed).is_none());
        assert!(target.resolve("another", &detail).is_none());
        assert!(FavoriteOriginalTarget::Note(1)
            .resolve("account", &detail)
            .is_none());
    }

    fn layout_input<'bytes, 'name>(
        command: &'name CloudFavoriteLayoutWrite,
        media: &[&'bytes [u8]],
    ) -> anyhow::Result<(
        Vec<note_read::LayoutSlot>,
        Vec<ReviewedNoteAsset<'bytes, 'name>>,
    )> {
        super::layout_input(command, media, &BTreeMap::new())
    }

    #[test]
    fn favorites_existing_note_location_layout_uses_no_blob_and_requires_exact_source() {
        let origin = Detail {
            id: 44, sequence: 17, updated: 10, deleted: false,
            content: b"<favitem type='6'><locitem><lng>1.20</lng><lat>-2.5</lat><scale>15.0</scale><poiname>Park</poiname></locitem></favitem>".to_vec(),
        };
        let token = location_copy_revision("account", &origin);
        let verified = scoped_location_copy("account", &origin, 17, &token).unwrap();
        let loc =
            serde_json::json!({"kind":"location","id":44,"sequence":17,"location_revision":token});
        let control = |layout| {
            serde_json::json!({
                "account":"account","generation":2,"kind":"edit_note_assets",
                "operation":"0123456789abcdef0123456789abcdef","id":41,"sequence":9,
                "edit_revision":"a".repeat(64),"layout":layout,
            })
        };
        let parse =
            |layout| serde_json::from_value::<CloudFavoriteLayoutWrite>(control(layout)).unwrap();
        let inputs = parse(serde_json::json!([
            {"kind":"existing","block":3}, loc.clone(),
            {"kind":"image","format":"png","original":0,"thumbnail":1},
        ]));
        assert_eq!(
            layout_location_sources(&inputs).unwrap().get(&44),
            Some(&(17, token.as_str()))
        );
        assert!(layout_input(&inputs, &[b"img", b"thumb"]).is_err());
        let resolved = BTreeMap::from([(44, verified)]);
        let (slots, media) = super::layout_input(&inputs, &[b"img", b"thumb"], &resolved).unwrap();
        assert!(matches!(&slots[0], note_read::LayoutSlot::Keep(3)));
        assert!(matches!(&slots[1], note_read::LayoutSlot::NewLocation(_)));
        assert!(matches!(
            &slots[2],
            note_read::LayoutSlot::New(MixedNoteMediaKind::Image)
        ));
        assert!(
            matches!(media.as_slice(), [ReviewedNoteAsset::Visual(v)] if v.original == b"img" && v.thumbnail == b"thumb")
        );
        let no_files = parse(serde_json::json!([loc.clone()]));
        assert!(super::layout_input(&no_files, &[], &resolved)
            .unwrap()
            .1
            .is_empty());
        assert!(super::layout_input(&no_files, &[b"unreviewed"], &resolved).is_err());
        let mut alias = loc.clone();
        alias["id"] = 41.into();
        assert!(layout_location_sources(&parse(serde_json::json!([alias]))).is_none());
        let mut mismatch = loc.clone();
        mismatch["sequence"] = 18.into();
        assert!(
            layout_location_sources(&parse(serde_json::json!([loc.clone(), mismatch]))).is_none()
        );
        assert!(
            layout_location_sources(&parse(serde_json::json!(vec![loc.clone(); 17]))).is_none()
        );
        let mut injected = loc;
        injected["latitude"] = 45.into();
        assert!(
            serde_json::from_value::<CloudFavoriteBinaryWrite>(control(serde_json::json!([
                injected
            ])))
            .is_err()
        );
    }

    fn mixed_input<'bytes, 'name>(
        command: &'name CloudFavoriteMixedWrite,
        media: &[&'bytes [u8]],
    ) -> anyhow::Result<(MixedNoteDocument, Vec<ReviewedNoteAsset<'bytes, 'name>>)> {
        super::mixed_input(command, media, &BTreeMap::new())
    }

    #[test]
    fn favorites_location_copy_controls_bind_exact_account_source_version_and_raw_location() {
        let detail = || {
            Detail {
            id: 42, sequence: 7, updated: 55, deleted: false,
            content: concat!(
                "<favitem type='6'><locitem><lng>1.200</lng><lat>-2.0</lat><scale>15</scale>",
                "<poiname>示例 &amp; 入口</poiname><label>示例道路</label><poiid>opaque-fixture</poiid>",
                "</locitem></favitem>",
            ).as_bytes().to_vec(),
        }
        };
        let original = detail();
        let token = location_copy_revision("account", &original);
        assert_eq!(token.len(), 64);
        let verified = scoped_location_copy("account", &original, 7, &token).unwrap();
        assert!(scoped_location_copy("wrong-account", &original, 7, &token).is_none());
        assert!(scoped_location_copy("account", &original, 8, &token).is_none());
        let changed = Detail {
            content: String::from_utf8(original.content.clone())
                .unwrap()
                .replace("1.200", "1.201")
                .into_bytes(),
            ..detail()
        };
        assert!(scoped_location_copy("account", &changed, 7, &token).is_none());
        let tombstone = Detail {
            deleted: true,
            ..detail()
        };
        assert!(scoped_location_copy("account", &tombstone, 7, &token).is_none());
        let other_type = Detail {
            content: String::from_utf8(original.content.clone())
                .unwrap()
                .replace("type='6'", "type='18'")
                .into_bytes(),
            ..detail()
        };
        let other_token = location_copy_revision("account", &other_type);
        assert!(scoped_location_copy("account", &other_type, 7, &other_token).is_none());
        let parse = |blocks| {
            serde_json::from_value::<CloudFavoriteBinaryWrite>(serde_json::json!({
                "account":"account","generation":1,"kind":"save_mixed_note",
                "operation":"0123456789abcdef0123456789abcdef","title":"","blocks":blocks,
            }))
        };
        let entry =
            serde_json::json!({"kind":"location","id":42,"sequence":7,"location_revision":token});
        let command = parse(serde_json::json!([entry.clone()])).unwrap();
        assert!(command.admits_blob_count(0));
        let CloudFavoriteBinaryWrite::Create(command) = command else {
            panic!("expected creation");
        };
        assert_eq!(
            location_sources(&command).unwrap().get(&42),
            Some(&(7, token.as_str()))
        );
        assert!(super::mixed_input(&command, &[], &BTreeMap::new()).is_err());
        let locations = BTreeMap::from([(42, verified)]);
        let (doc, attachments) = super::mixed_input(&command, &[], &locations).unwrap();
        assert!(attachments.is_empty() && doc.media().is_empty() && doc.has_structured_blocks());
        let html = std::str::from_utf8(doc.html()).unwrap();
        assert!(html.contains(
            r#"<object data-type="6" id="WeNote_1" name="WeNote_1" class="item item-"></object>"#
        ));
        assert!(!html.contains("opaque-fixture") && !html.contains("1.200"));
        assert!(super::mixed_input(&command, &[b"unreviewed bytes"], &locations).is_err());
        let mut conflicting = entry.clone();
        conflicting["location_revision"] = "b".repeat(64).into();
        let CloudFavoriteBinaryWrite::Create(conflicting) =
            parse(serde_json::json!([entry.clone(), conflicting])).unwrap()
        else {
            panic!("expected creation");
        };
        assert!(location_sources(&conflicting).is_none());
        let CloudFavoriteBinaryWrite::Create(overfull) =
            parse(serde_json::json!(vec![entry.clone(); 17])).unwrap()
        else {
            panic!("expected creation");
        };
        assert!(location_sources(&overfull).is_none());
        let mut injected = entry.clone();
        injected["latitude"] = 0.into();
        assert!(parse(serde_json::json!([injected])).is_err());
    }

    #[test]
    fn favorites_todo_edit_control_is_unambiguous_and_revision_bound() {
        let token = "a".repeat(64);
        let base = serde_json::json!({
            "kind": "edit_note_todos",
            "operation": "0123456789abcdef0123456789abcdef",
            "id": 41,
            "sequence": 9,
            "edit_revision": token,
        });
        let command = |kind: &str, field: &str, value: serde_json::Value| {
            let mut request = base.clone();
            request["kind"] = kind.into();
            request[field] = value;
            serde_json::from_value::<CloudFavoriteWrite>(request)
        };
        let edit = command(
            "edit_note_todos",
            "todo_updates",
            serde_json::json!([
                {"block":0,"checked":true}, {"block":5,"checked":false}
            ]),
        )
        .unwrap();
        let (id, sequence, revision, change) = note_revision_input(&edit).unwrap();
        assert_eq!((id, sequence, revision), (41, 9, "a".repeat(64).as_str()));
        assert!(
            matches!(&change, ReviewedNoteChange::Todo(updates) if updates.len() == 2 && updates.iter().all(|update| update.text.is_none()))
        );
        let with_text = command(
            "edit_note_todos", "todo_updates",
            serde_json::json!([{"block":0,"checked":true,"text":"确认 & next"},{"block":5,"checked":false}]),
        ).unwrap();
        let (_, _, _, text_change) = note_revision_input(&with_text).unwrap();
        assert!(matches!(&text_change, ReviewedNoteChange::Todo(updates)
            if updates.len() == 2 && updates[0].text.as_deref() == Some("确认 & next") && updates[1].text.is_none()));
        let prior = |with_summary: bool| {
            let (description, summary) = if with_summary {
                ("<desc>Current</desc>", "<dataitem datatype='1' dataid='33333333333333333333333333333333' htmlid='-1'><datadesc>Current</datadesc></dataitem>")
            } else {
                ("", "")
            };
            let xml = format!(concat!(
                "<favitem type='18'><version>7</version>{description}",
                "<source sourcetype='6' sourceid='11111111111111111111111111111111'>",
                "<fromusr>owner-fixture</fromusr><createtime>1700000000</createtime></source>",
                "<datalist><dataitem datatype='8' dataid='22222222222222222222222222222222' htmlid='WeNoteHtmlFile'>",
                "<datafmt>htm</datafmt><cdn_dataurl>fixture.note</cdn_dataurl><cdn_datakey>01010101010101010101010101010101</cdn_datakey>",
                "<fullsize>80</fullsize><fullmd5>12121212121212121212121212121212</fullmd5><head256md5>13131313131313131313131313131313</head256md5>",
                "</dataitem>{summary}</datalist></favitem>"
            ), description=description, summary=summary);
            Detail {
                id: 41,
                sequence: 9,
                updated: 100,
                deleted: false,
                content: xml.into_bytes(),
            }
        };
        assert!(change.permitted(&prior(false), "owner-fixture"));
        assert!(!text_change.permitted(&prior(false), "owner-fixture"));
        assert!(text_change.permitted(&prior(true), "owner-fixture"));
        assert!(!text_change.permitted(&prior(true), "another-account"));
        for updates in [
            serde_json::json!([]),
            serde_json::json!([{"block":4,"checked":true},{"block":3,"checked":true}]),
            serde_json::json!([{"block":0,"checked":false},{"block":0,"checked":true}]),
            serde_json::json!([{"block":64,"checked":true}]),
            serde_json::json!([{"block":0,"checked":true,"text":"  "}]),
            serde_json::json!([{"block":0,"checked":true,"text":"two\nlines"}]),
        ] {
            let edit = command("edit_note_todos", "todo_updates", updates).unwrap();
            assert!(note_revision_input(&edit).is_none());
        }
        for updates in [
            serde_json::json!([{"block":0,"checked":"true"}]),
            serde_json::json!([{"block":0,"checked":true,"text":false}]),
            serde_json::json!([{"block":0,"checked":true,"raw_html":"<b/>"}]),
        ] {
            assert!(command("edit_note_todos", "todo_updates", updates).is_err());
        }
        for (field, value) in [
            ("edit_revision", serde_json::json!("A".repeat(64))),
            ("sequence", serde_json::json!(0)),
            ("id", serde_json::json!(0)),
            ("title", serde_json::json!("unrelated change")),
            (
                "replacements",
                serde_json::json!([{"block":0,"text":"unexpected"}]),
            ),
        ] {
            let mut request = base.clone();
            request["todo_updates"] = serde_json::json!([{"block":0,"checked":true}]);
            request[field] = value;
            let edit = serde_json::from_value::<CloudFavoriteWrite>(request).unwrap();
            assert!(note_revision_input(&edit).is_none());
        }
        let wrong_kind = command(
            "edit_note",
            "todo_updates",
            serde_json::json!([{"block":0,"checked":true}]),
        )
        .unwrap();
        assert!(note_revision_input(&wrong_kind).is_none());
        let plain = command(
            "edit_note",
            "replacements",
            serde_json::json!([{"block":0,"text":"ordinary"}]),
        )
        .unwrap();
        assert!(matches!(
            note_revision_input(&plain),
            Some((41, 9, _, ReviewedNoteChange::Text(_)))
        ));
    }

    #[test]
    fn favorites_note_link_edit_command_binds_exact_item_revision_and_typed_slots() {
        let update = serde_json::json!({"block":0,"run":1,"text":"新链接","address":"https://example.test/new?a=1&b=2"});
        let base = serde_json::json!({
            "kind":"edit_note_links", "operation":"0123456789abcdef0123456789abcdef",
            "id":41, "sequence":9, "edit_revision":"a".repeat(64), "link_updates":[update.clone()]
        });
        let decode = |value| serde_json::from_value::<CloudFavoriteWrite>(value);
        let accepted = decode(base.clone()).unwrap();
        assert!(
            matches!(note_revision_input(&accepted), Some((41, 9, _, ReviewedNoteChange::Links(updates)))
            if updates.len() == 1 && (updates[0].block, updates[0].run) == (0,1))
        );
        for (field, value) in [
            ("kind", serde_json::json!("edit_note")),
            ("kind", serde_json::json!("edit_link")),
            ("id", serde_json::json!(0)),
            ("sequence", serde_json::json!(0)),
            ("sequence", serde_json::json!(u32::MAX)),
            ("edit_revision", serde_json::json!("A".repeat(64))),
            (
                "address",
                serde_json::json!("https://example.test/standalone"),
            ),
            ("replacements", serde_json::json!([])),
            ("todo_updates", serde_json::json!([])),
            ("link_updates", serde_json::json!([])),
            (
                "link_updates",
                serde_json::json!([update.clone(), update.clone()]),
            ),
        ] {
            let mut altered = base.clone();
            altered[field] = value;
            assert!(
                note_revision_input(&decode(altered).unwrap()).is_none(),
                "{field}"
            );
        }
        let mut altered = base.clone();
        altered["link_updates"][0]["html"] = "<a>unexpected</a>".into();
        assert!(decode(altered).is_err());
        let mut altered = base;
        altered["link_updates"][0]["address"] = "javascript:alert(1)".into();
        assert!(note_revision_input(&decode(altered).unwrap()).is_none());
    }

    #[test]
    fn favorites_note_block_structure_command_cannot_mix_operations_or_markup() {
        use serde_json::json;
        let base = json!({"kind":"edit_note_blocks","id":41,"sequence":9,"edit_revision":"f".repeat(64),
            "operation":"0123456789abcdef0123456789abcdef",
            "block_insertions":[{"before":1,"kind":"todo","text":"Checked","checked":false},
                                {"before":1,"kind":"divider"},{"before":2,"kind":"text","text":"Body"}],
            "block_removals":[0,3]});
        let accepted: CloudFavoriteWrite = serde_json::from_value(base.clone()).unwrap();
        assert!(matches!(note_revision_input(&accepted),
            Some((41, 9, _, ReviewedNoteChange::Blocks { insertions, removals }))
            if insertions.len() == 3 && removals == [0,3]));
        for (field, value) in [
            ("kind", json!("edit_note_paragraphs")),
            ("kind", json!("delete")),
            ("sequence", json!(u32::MAX)),
            ("block_removals", json!([3, 0])),
            (
                "block_insertions",
                json!([{"before":0,"kind":"todo","text":"missing checked"}]),
            ),
            (
                "block_insertions",
                json!([{"before":0,"kind":"todo","text":"two\nlines","checked":false}]),
            ),
            (
                "block_insertions",
                json!([{"before":0,"kind":"divider","text":"has payload"}]),
            ),
            (
                "block_insertions",
                json!([{"before":0,"kind":"text","text":"plain","checked":false}]),
            ),
            (
                "block_insertions",
                json!([{"before":0,"kind":"text","html":"<hr/>"}]),
            ),
            ("paragraph_removals", json!([])),
            ("link_additions", json!([])),
            ("title", json!("not editable here")),
        ] {
            let mut invalid = base.clone();
            invalid[field] = value;
            if let Ok(parsed) = serde_json::from_value::<CloudFavoriteWrite>(invalid) {
                assert!(note_revision_input(&parsed).is_none(), "{field}");
            }
        }
    }

    #[test]
    fn favorites_note_paragraph_command_is_exclusive_and_bound_to_reviewed_revision() {
        use serde_json::json;
        let base = json!({
            "kind":"edit_note_paragraphs","id":41,"sequence":9,"edit_revision":"e".repeat(64),
            "operation":"0123456789abcdef0123456789abcdef",
            "paragraph_insertions":[{"before":0,"text":"First"},{"before":0,"text":"Also first"}],
            "paragraph_removals":[0,2]
        });
        let decode = |value| serde_json::from_value::<CloudFavoriteWrite>(value);
        let accepted = decode(base.clone()).unwrap();
        assert!(matches!(note_revision_input(&accepted),
            Some((41,9,_,ReviewedNoteChange::Paragraphs { insertions, removals }))
                if insertions.len() == 2 && insertions[1].before == 0 && removals == [0, 2]));
        for (key, value) in [
            ("kind", json!("edit_note")),
            ("sequence", json!(u32::MAX)),
            ("edit_revision", json!("A".repeat(64))),
            ("paragraph_insertions", serde_json::Value::Null),
            ("paragraph_removals", serde_json::Value::Null),
            (
                "paragraph_insertions",
                json!([{"before":65,"text":"out of range"}]),
            ),
            ("paragraph_removals", json!([2, 2])),
            ("paragraphs", json!(["new-note input"])),
            ("link_removals", json!([])),
            ("title", json!("not a title edit")),
        ] {
            let mut altered = base.clone();
            altered[key] = value;
            assert!(
                note_revision_input(&decode(altered).unwrap()).is_none(),
                "{key}"
            );
        }
        let mut unknown = base;
        unknown["paragraph_insertions"][0]["html"] = json!("<object/>");
        assert!(decode(unknown).is_err());
    }

    #[test]
    fn favorites_note_link_structure_command_has_only_typed_additions_and_removals() {
        let add = serde_json::json!({"text":"查看资料","address":"https://example.test/a?x=1&y=2"});
        let unlink = serde_json::json!({"block":0,"run":2,"keep_text":true});
        let delete = serde_json::json!({"block":1,"run":0,"keep_text":false});
        let base = serde_json::json!({
            "kind":"edit_note_link_structure", "operation":"0123456789abcdef0123456789abcdef",
            "id":41, "sequence":9, "edit_revision":"d".repeat(64),
            "link_additions":[add.clone()], "link_removals":[unlink.clone(), delete.clone()]
        });
        let decode = |value| serde_json::from_value::<CloudFavoriteWrite>(value);
        let accepted = decode(base.clone()).unwrap();
        assert!(matches!(note_revision_input(&accepted),
            Some((41, 9, _, ReviewedNoteChange::LinkStructure{additions, removals}))
            if additions.len() == 1 && removals.len() == 2 && removals[0].keep_text && !removals[1].keep_text));
        for (key, value) in [
            ("kind", serde_json::json!("edit_note_links")),
            ("kind", serde_json::json!("save_note")),
            ("sequence", serde_json::json!(u32::MAX)),
            ("link_additions", serde_json::Value::Null),
            ("link_removals", serde_json::Value::Null),
            ("link_updates", serde_json::json!([])),
            ("replacements", serde_json::json!([])),
            ("todo_updates", serde_json::json!([])),
            (
                "link_removals",
                serde_json::json!([delete.clone(), unlink.clone()]),
            ),
            (
                "link_removals",
                serde_json::json!([unlink.clone(), unlink.clone()]),
            ),
        ] {
            let mut invalid = base.clone();
            invalid[key] = value;
            assert!(
                note_revision_input(&decode(invalid).unwrap()).is_none(),
                "{key}"
            );
        }
        let mut empty = base.clone();
        empty["link_additions"] = serde_json::json!([]);
        empty["link_removals"] = serde_json::json!([]);
        assert!(note_revision_input(&decode(empty).unwrap()).is_none());
        let mut raw_markup = base.clone();
        raw_markup["link_additions"][0]["html"] = "unexpected".into();
        assert!(decode(raw_markup).is_err());
        let mut invalid_url = base;
        invalid_url["link_additions"][0]["address"] = "file:///private/file".into();
        assert!(note_revision_input(&decode(invalid_url).unwrap()).is_none());
    }

    #[test]
    fn favorites_delete_batch_accepts_only_distinct_reviewed_ids_and_versions() {
        let parse = |targets| {
            serde_json::from_value::<CloudFavoriteWrite>(serde_json::json!({
                "kind":"delete_batch", "operation":"0123456789abcdef0123456789abcdef", "targets":targets
            }))
        };
        let row = |id, seq| serde_json::json!({"id":id,"sequence":seq});
        let two = serde_json::json!([row(4, 9), row(7, 12)]);
        let command = parse(two.clone()).unwrap();
        assert_eq!(delete_batch_targets(&command), Some(vec![(4, 9), (7, 12)]));
        let exact_limit: Vec<_> = (1..=BATCH_DELETE_LIMIT).map(|id| row(id, 6)).collect();
        assert_eq!(
            delete_batch_targets(&parse(exact_limit.into()).unwrap())
                .unwrap()
                .len(),
            BATCH_DELETE_LIMIT
        );
        for bad in [
            serde_json::json!([]),
            serde_json::json!([row(4, 9)]),
            serde_json::json!([row(4, 9), row(4, 10)]),
            serde_json::json!([row(7, 12), row(4, 9)]),
            serde_json::json!([row(0, 9), row(7, 12)]),
            serde_json::json!([row(4, 0), row(7, 12)]),
            (1..=BATCH_DELETE_LIMIT + 1)
                .map(|id| row(id, 6))
                .collect::<Vec<_>>()
                .into(),
        ] {
            assert!(delete_batch_targets(&parse(bad).unwrap()).is_none());
        }
        assert!(
            parse(serde_json::json!([{"id":4,"sequence":9,"selector":"all"},row(7,12)])).is_err()
        );
        let mixed = |kind: &str, extra: &str, value| {
            let mut command = serde_json::json!({"kind":kind,"operation":"0123456789abcdef0123456789abcdef","targets":two.clone()});
            command[extra] = value;
            serde_json::from_value::<CloudFavoriteWrite>(command).unwrap()
        };
        for (key, value) in [
            ("id", serde_json::json!(4)),
            ("sequence", serde_json::json!(9)),
            ("tags", serde_json::json!([])),
            ("replacements", serde_json::json!([])),
            ("link_additions", serde_json::json!([])),
        ] {
            assert!(delete_batch_targets(&mixed("delete_batch", key, value)).is_none());
        }
        assert!(delete_batch_targets(&mixed("delete", "id", 4.into())).is_none());
    }

    #[test]
    fn favorites_add_tags_batch_requires_explicit_distinct_targets_and_append_values() {
        let base = serde_json::json!({"kind":"add_tags_batch", "operation":"0123456789abcdef0123456789abcdef",
            "targets":[{"id":8,"sequence":2},{"id":19,"sequence":4}], "tags":["旅行","发票 & 印章"]});
        let decode = |raw| serde_json::from_value::<CloudFavoriteWrite>(raw);
        let valid = decode(base.clone()).unwrap();
        assert_eq!(add_tags_batch_targets(&valid), Some(vec![(8, 2), (19, 4)]));
        assert!(delete_batch_targets(&valid).is_none());
        for (field, invalid) in [
            ("kind", serde_json::json!("tags")),
            ("id", serde_json::json!(8)),
            ("sequence", serde_json::json!(2)),
            ("replacements", serde_json::json!([])),
            (
                "targets",
                serde_json::json!([{"id":8,"sequence":2},{"id":8,"sequence":4}]),
            ),
            (
                "targets",
                serde_json::json!([{"id":8,"sequence":0},{"id":19,"sequence":4}]),
            ),
            ("tags", serde_json::json!([])),
            ("tags", serde_json::json!(["同", "同"])),
            ("tags", serde_json::json!([" 空格"])),
            ("tags", serde_json::json!(["标签，另一个"])),
            ("tags", serde_json::json!(["第一行\n第二行"])),
            ("tags", serde_json::json!(["中".repeat(27)])),
        ] {
            let mut raw = base.clone();
            raw[field] = invalid;
            assert!(
                add_tags_batch_targets(&decode(raw).unwrap()).is_none(),
                "{field}"
            );
        }
        let mut supplied_state = base;
        supplied_state["targets"][0]["oldTags"] = serde_json::json!(["unchecked"]);
        assert!(decode(supplied_state).is_err());
        assert_eq!(
            tag_batch_status(FavoriteTagBatchStatus::NeedsReview),
            "needs_review"
        );
    }

    #[test]
    fn favorites_structured_creation_uses_typed_html_without_requiring_media_buffers() {
        let request = |blocks| {
            serde_json::json!({
                "kind":"save_mixed_note","account":"account","generation":1,
                "operation":"deadbeefdeadbeefdeadbeefdeadbeef","title":"","blocks":blocks,
            })
        };
        let parse = |blocks| serde_json::from_value::<CloudFavoriteBinaryWrite>(request(blocks));
        let structured = parse(serde_json::json!([
            {"kind":"todo","text":"待办 & present","checked":true},
            {"kind":"divider"},
        ]))
        .unwrap();
        assert!(structured.admits_blob_count(0));
        let CloudFavoriteBinaryWrite::Create(command) = structured else {
            panic!("expected creation");
        };
        let (document, assets) = mixed_input(&command, &[]).unwrap();
        assert!(
            document.has_structured_blocks() && assets.is_empty() && document.media().is_empty()
        );
        let html = std::str::from_utf8(document.html()).unwrap();
        assert!(html.contains(r#"<wn-todo checked="1">待办 &amp; present</wn-todo><hr/>"#));
        assert!(mixed_input(&command, &[b"undeclared bytes"]).is_err());
        for blocks in [
            serde_json::json!([{"kind":"todo","text":"checked","checked":"true"}]),
            serde_json::json!([{"kind":"todo","text":"missing flag"}]),
            serde_json::json!([{"kind":"divider","original":0}]),
        ] {
            assert!(parse(blocks).is_err());
        }
        for blocks in [
            serde_json::json!([{"kind":"todo","text":" ","checked":false}]),
            serde_json::json!([{"kind":"todo","text":"line\u{2028}two","checked":false}]),
            serde_json::json!([{"kind":"todo","text":"a".repeat(8193),"checked":false}]),
            serde_json::json!([{"kind":"divider"},{"kind":"image","format":"png","original":0,"thumbnail":1}]),
        ] {
            let CloudFavoriteBinaryWrite::Create(command) = parse(blocks).unwrap() else {
                panic!("expected creation");
            };
            assert!(mixed_input(&command, &[]).is_err());
        }
        let plain = parse(serde_json::json!([{"kind":"text","text":"plain"}])).unwrap();
        assert!(!plain.admits_blob_count(0));
        let CloudFavoriteBinaryWrite::Create(command) = plain else {
            panic!("expected creation");
        };
        assert!(mixed_input(&command, &[]).is_err());
        let separator = parse(serde_json::json!([{"kind":"divider"}])).unwrap();
        assert!(separator.admits_blob_count(0));
        let CloudFavoriteBinaryWrite::Create(command) = separator else {
            panic!("expected creation");
        };
        assert!(mixed_input(&command, &[]).is_ok());
    }

    #[test]
    fn favorites_link_creation_carries_only_reviewed_addr_label_and_no_blob() {
        let parse = |blocks| {
            serde_json::from_value::<CloudFavoriteBinaryWrite>(serde_json::json!({
                "kind":"save_mixed_note","account":"account","generation":1,
                "operation":"deadbeefdeadbeefdeadbeefdeadbeef","title":"","blocks":blocks,
            }))
        };
        let request = parse(serde_json::json!([
            {"kind":"text","text":"before"},
            {"kind":"link","text":"See <图>","address":"https://example.test/?a=1&b=2"},
        ]))
        .unwrap();
        assert!(request.admits_blob_count(0));
        let CloudFavoriteBinaryWrite::Create(request) = request else {
            panic!()
        };
        let (document, assets) = mixed_input(&request, &[]).unwrap();
        assert!(
            document.has_structured_blocks() && document.media().is_empty() && assets.is_empty()
        );
        assert!(std::str::from_utf8(document.html()).unwrap().contains(
            r#"<p>before</p><p><a href="https://example.test/?a=1&amp;b=2">See &lt;图&gt;</a></p>"#
        ));
        assert!(mixed_input(&request, &[b"undeclared link thumbnail"]).is_err());
        for unexpected in ["thumbnail", "html", "target", "preview"] {
            let mut link =
                serde_json::json!({"kind":"link","text":"x","address":"https://example.test/"});
            link[unexpected] = 0.into();
            assert!(parse(serde_json::json!([link])).is_err());
        }
        for (text, address) in [
            ("fake", "javascript:alert(1)"),
            ("fake", "https://user@example.test"),
            (" ", "https://example.test/"),
        ] {
            let CloudFavoriteBinaryWrite::Create(request) = parse(serde_json::json!([
                {"kind":"link","text":text,"address":address}
            ]))
            .unwrap() else {
                panic!()
            };
            assert!(mixed_input(&request, &[]).is_err());
        }
    }

    #[test]
    fn favorites_binary_layout_distinguishes_zero_blob_edits_from_creation_and_rejects_aliases() {
        let control = |layout| {
            serde_json::json!({
                "account":"test","generation":2,"kind":"edit_note_assets",
                "operation":"0123456789abcdef0123456789abcdef","id":41,"sequence":9,
                "edit_revision":"1".repeat(64),"layout":layout
            })
        };
        let parse = |raw| match serde_json::from_value::<CloudFavoriteBinaryWrite>(raw).unwrap() {
            CloudFavoriteBinaryWrite::Layout(op) => op,
            _ => panic!("layout must not be any creation command"),
        };
        let rearrangement = parse(control(
            serde_json::json!([{"kind":"existing","block":1},{"kind":"existing","block":0}]),
        ));
        assert!(layout_input(&rearrangement, &[]).is_ok());
        assert!(layout_input(&rearrangement, &[b"unused", b"buffer"]).is_err());
        let addition = parse(control(serde_json::json!([{"kind":"existing","block":0},
            {"kind":"image","format":"png","original":0,"thumbnail":1}])));
        assert!(layout_input(&addition, &[]).is_err());
        assert!(layout_input(&addition, &[b"original", b"thumb"]).is_ok());
        let alias = parse(control(serde_json::json!([{"kind":"existing","block":0},
            {"kind":"image","format":"png","original":0,"thumbnail":0}])));
        assert!(layout_input(&alias, &[b"original", b"thumb"]).is_err());
        let layout = CloudFavoriteBinaryWrite::Layout(rearrangement);
        assert!(layout.admits_blob_count(0) && layout.admits_blob_count(32));
        assert!(layout.admits_blob_count(1) && !layout.admits_blob_count(33));
    }

    #[test]
    fn favorites_edit_layout_consumes_one_pdf_and_independent_visual_pairs_in_order() {
        let control = |layout| {
            serde_json::json!({
                "account":"test","generation":2,"kind":"edit_note_assets",
                "operation":"0123456789abcdef0123456789abcdef","id":41,"sequence":9,
                "edit_revision":"a".repeat(64),"layout":layout,
            })
        };
        let parse =
            |layout| serde_json::from_value::<CloudFavoriteLayoutWrite>(control(layout)).unwrap();
        let mut pdf = [b' '; 270];
        pdf[..9].copy_from_slice(b"%PDF-1.7\n");
        pdf[263..269].copy_from_slice(b"\n%%EOF");
        let pdf_entry = |name: &str, original| serde_json::json!({"kind":"file","format":"pdf","name":name,"original":original});
        let planned = parse(serde_json::json!([
            {"kind":"existing","block":4}, pdf_entry("附件 & agenda.PDF", 0),
            {"kind":"image","format":"png","original":1,"thumbnail":2},
        ]));
        let (slots, assets) = layout_input(&planned, &[&pdf, b"picture", b"thumb"]).unwrap();
        assert!(matches!(&slots[0], note_read::LayoutSlot::Keep(4)));
        assert!(
            matches!(&slots[1], note_read::LayoutSlot::NewPdf {title, byte_count:270} if title == "附件 & agenda.PDF")
        );
        assert!(matches!(
            &slots[2],
            note_read::LayoutSlot::New(MixedNoteMediaKind::Image)
        ));
        assert!(
            matches!(&assets[0], ReviewedNoteAsset::Pdf { name, original } if *name == "附件 & agenda.PDF" && *original == pdf)
        );
        assert!(
            matches!(&assets[1], ReviewedNoteAsset::Visual(v) if v.original == b"picture" && v.thumbnail == b"thumb")
        );
        let single = parse(serde_json::json!([pdf_entry("new.pdf", 0)]));
        assert!(layout_input(&single, &[&pdf]).is_ok());
        assert!(layout_input(&single, &[&pdf, b"unreviewed"]).is_err());
        assert!(layout_input(&single, &[&pdf[..255]]).is_err());
        let unsafe_name = parse(serde_json::json!([pdf_entry("../new.pdf", 0)]));
        assert!(layout_input(&unsafe_name, &[&pdf]).is_err());
        let repeat = parse(serde_json::json!([
            pdf_entry("one.pdf", 0),
            pdf_entry("two.pdf", 0)
        ]));
        assert!(layout_input(&repeat, &[&pdf, &pdf]).is_err());
        let mut unexpected = pdf_entry("file.pdf", 0);
        unexpected["thumbnail"] = 1.into();
        assert!(
            serde_json::from_value::<CloudFavoriteBinaryWrite>(control(serde_json::json!([
                unexpected
            ])))
            .is_err()
        );
    }

    #[test]
    fn favorites_mixed_input_reconciles_original_thumbnail_slots_and_reviewed_order() {
        let command = |title: &str, index: usize, extra: bool| {
            let mut blocks = vec![
                serde_json::json!({"kind":"image","format":"png","original":index,"thumbnail":1}),
                serde_json::json!({"kind":"video","format":"mp4","original":2,"thumbnail":3}),
            ];
            if extra {
                blocks.push(serde_json::json!({"kind":"text","text":"intro"}));
            }
            serde_json::from_value::<CloudFavoriteMixedWrite>(serde_json::json!({
                "kind":"save_mixed_note","account":"account","generation":7,
                "operation":"deadbeefdeadbeefdeadbeefdeadbeef","title":title,"blocks":blocks,
            }))
            .unwrap()
        };
        let blobs: &[&[u8]] = &[b"image", b"thumb-a", b"video", b"thumb-b"];
        let titled = command("a title", 0, false);
        let (note, attachments) = mixed_input(&titled, blobs).unwrap();
        assert!(matches!(&attachments[0], ReviewedNoteAsset::Visual(v) if v.original == b"image"));
        assert!(
            matches!(&attachments[1], ReviewedNoteAsset::Visual(v) if v.thumbnail == b"thumb-b")
        );
        assert_eq!(note.media()[0].block_index, 0);
        assert_eq!(note.media()[1].block_index, 1);
        let untitled = command("", 0, false);
        let (media_only, attachments) = mixed_input(&untitled, blobs).unwrap();
        assert_eq!(attachments.len(), 2);
        let html = std::str::from_utf8(media_only.html()).unwrap();
        assert!(html.contains("data-type=\"2\"") && html.contains("data-type=\"4\""));
        assert!(
            !html.contains("<p>"),
            "the sender must not invent a paragraph"
        );
        assert!(mixed_input(&command("", 0, false), &[]).is_err());
        assert!(mixed_input(&command("", 0, true), blobs).is_ok());
        assert!(mixed_input(&command("title", 2, false), blobs).is_err());
        assert!(mixed_input(&command("title", 0, false), &blobs[..2]).is_err());
    }

    #[test]
    fn favorites_mixed_pdf_uses_one_ordered_blob_without_allowing_unreviewed_buffers() {
        let outer = |blocks| {
            serde_json::json!({
                "kind":"save_mixed_note","account":"account","generation":1,
                "operation":"deadbeefdeadbeefdeadbeefdeadbeef","title":"","blocks":blocks,
            })
        };
        let parse =
            |blocks| serde_json::from_value::<CloudFavoriteMixedWrite>(outer(blocks)).unwrap();
        let file = |name: &str, original| {
            serde_json::json!({
                "kind":"file","format":"pdf","name":name,"original":original,
            })
        };
        let image = |original, thumbnail| {
            serde_json::json!({
                "kind":"image","format":"png","original":original,"thumbnail":thumbnail,
            })
        };
        let mut pdf = [b' '; 270];
        pdf[..9].copy_from_slice(b"%PDF-1.7\n");
        pdf[263..269].copy_from_slice(b"\n%%EOF");
        let ordered: &[&[u8]] = &[&pdf, b"image", b"thumb"];
        let command = parse(serde_json::json!([
            file("计划 & notes.PDF", 0), {"kind":"text","text":"reviewed"}, image(1, 2),
        ]));
        let (doc, assets) = mixed_input(&command, ordered).unwrap();
        let html = std::str::from_utf8(doc.html()).unwrap();
        assert!(html.contains(
            r#"<object data-type="8" id="WeNote_1" name="WeNote_1" class="item item-"></object>"#
        ));
        assert!(!html.contains("notes.PDF"));
        assert_eq!(doc.media()[0].block_index, 0);
        assert_eq!(doc.media()[1].block_index, 2);
        assert!(
            matches!(&assets[0], ReviewedNoteAsset::Pdf { name, original } if *name == "计划 & notes.PDF" && *original == pdf)
        );
        assert!(
            matches!(&assets[1], ReviewedNoteAsset::Visual(v) if v.original == b"image" && v.thumbnail == b"thumb")
        );
        let single = parse(serde_json::json!([file("report.pdf", 0)]));
        assert!(mixed_input(&single, &[&pdf]).is_ok());
        assert!(mixed_input(&single, &[&pdf[..255]]).is_err());
        assert!(mixed_input(&single, &[&pdf, b"unreviewed"]).is_err());
        assert!(mixed_input(
            &parse(serde_json::json!([file("../report.pdf", 0)])),
            &[&pdf]
        )
        .is_err());
        assert!(mixed_input(
            &parse(serde_json::json!([file("report.pdf", 1), image(1, 2)])),
            ordered
        )
        .is_err());
        let mut illegal = file("report.pdf", 0);
        illegal["thumbnail"] = 1.into();
        assert!(
            serde_json::from_value::<CloudFavoriteBinaryWrite>(outer(serde_json::json!([illegal])))
                .is_err()
        );
        let create = CloudFavoriteBinaryWrite::Create(single);
        assert!(create.admits_blob_count(1) && create.admits_blob_count(32));
        assert!(!create.admits_blob_count(0) && !create.admits_blob_count(33));
    }

    #[test]
    fn favorites_text_edit_changes_only_body_and_version_on_exact_own_shape() {
        let raw = r#"<favitem type="1" version="9"><title>Keep</title><desc>old</desc><source sourcetype="6"><fromusr>owner</fromusr><sourceid>11</sourceid></source><taglist><tag>保留</tag></taglist></favitem>"#.as_bytes();
        let edit = edit_plain_text(raw, "owner", "A&B <🐈>").unwrap();
        assert!(edit.contains(r#"version="10""#));
        assert!(edit.contains("<desc>A&amp;B &lt;🐈&gt;</desc>"));
        assert!(edit.contains("<title>Keep</title>"));
        assert!(edit.contains("<sourceid>11</sourceid>"));
        assert_eq!(
            detail_fields(edit.as_bytes()).unwrap().2,
            Some(vec!["保留".into()])
        );
        assert!(edit_plain_text(raw, "another_owner", "changed").is_none());
        let rich = edit.replace("<title>Keep</title>", "<datalist/>");
        assert!(edit_plain_text(rich.as_bytes(), "owner", "changed").is_none());
    }

    #[tokio::test]
    async fn favorites_page_hydration_allows_only_one_identical_retry_for_the_entire_page() {
        use std::{
            cell::{Cell, RefCell},
            collections::VecDeque,
            future::ready,
        };

        let announced = (100..=100 + BATCH_LIMIT as u32)
            .map(|id| Change {
                id,
                kind: 1,
                sequence: 9,
                updated: 5,
                deleted: false,
            })
            .chain([Change {
                id: 199,
                kind: 1,
                sequence: 10,
                updated: 6,
                deleted: true,
            }])
            .collect::<Vec<_>>();
        let detail = |id, sequence, deleted| Detail {
            id,
            sequence,
            updated: 6,
            deleted,
            content: b"<favitem/>".to_vec(),
        };
        let first_ids = (100..100 + BATCH_LIMIT as u32).collect::<Vec<_>>();
        let tail_id = 100 + BATCH_LIMIT as u32;
        let fresh = || {
            first_ids
                .iter()
                .rev()
                .map(|id| detail(*id, 9, false))
                .collect::<Vec<_>>()
        };
        let stale = || {
            first_ids
                .iter()
                .map(|id| detail(*id, if *id == 100 { 8 } else { 9 }, false))
                .collect::<Vec<_>>()
        };
        let old_but_unversioned = || vec![detail(tail_id, 0, false)];
        let timeout =
            || anyhow::Error::new(TransportError::Timeout).context("offline read fixture");

        for (case, scripted, traces, failure) in [
            (
                "fresh",
                vec![Ok(fresh()), Ok(old_but_unversioned())],
                vec![first_ids.clone(), vec![tail_id]],
                None,
            ),
            (
                "stale then exact",
                vec![Ok(stale()), Ok(fresh()), Ok(old_but_unversioned())],
                vec![first_ids.clone(), first_ids.clone(), vec![tail_id]],
                None,
            ),
            (
                "timeout then exact",
                vec![Err(timeout()), Ok(fresh()), Ok(old_but_unversioned())],
                vec![first_ids.clone(), first_ids.clone(), vec![tail_id]],
                None,
            ),
            (
                "stale twice",
                vec![Ok(stale()), Ok(stale())],
                vec![first_ids.clone(), first_ids.clone()],
                Some(SessionError::InvalidPage),
            ),
            (
                "timeout twice",
                vec![Err(timeout()), Err(timeout())],
                vec![first_ids.clone(), first_ids.clone()],
                Some(SessionError::TransportUnavailable),
            ),
            (
                "second batch gets no third retry",
                vec![Ok(stale()), Ok(fresh()), Err(timeout())],
                vec![first_ids.clone(), first_ids.clone(), vec![tail_id]],
                Some(SessionError::TransportUnavailable),
            ),
            (
                "first attempt on later group can be retried",
                vec![
                    Ok(fresh()),
                    Err(timeout()),
                    Ok(vec![detail(tail_id, 10, true)]),
                ],
                vec![first_ids.clone(), vec![tail_id], vec![tail_id]],
                None,
            ),
            (
                "scope lost after stale result",
                vec![Ok(stale())],
                vec![first_ids.clone()],
                Some(SessionError::Terminal),
            ),
            (
                "scope lost during second reply",
                vec![Ok(stale()), Ok(fresh())],
                vec![first_ids.clone(), first_ids.clone()],
                Some(SessionError::Terminal),
            ),
        ] {
            let seen = RefCell::new(Vec::new());
            let replies = RefCell::new(VecDeque::from(scripted));
            let active = Cell::new(true);
            let result = hydrate_favorite_page_details(&announced, &|| active.get(), |ids| {
                let mut seen = seen.borrow_mut();
                seen.push(ids);
                let response = replies.borrow_mut().pop_front().expect("unexpected retry");
                if (case == "scope lost after stale result" && seen.len() == 1)
                    || (case == "scope lost during second reply" && seen.len() == 2)
                {
                    active.set(false);
                }
                ready(response)
            })
            .await;
            if let Some(failure) = failure {
                assert_eq!(result.err(), Some(failure), "{case}");
            } else {
                let staged = result.unwrap();
                assert_eq!(staged.len(), BATCH_LIMIT + 1, "{case}");
                assert!(staged.values().any(|detail| detail.sequence == 9), "{case}");
                assert!(!staged.contains_key(&199), "{case}"); // delta tombstone never fetched
                let tail = staged.get(&tail_id).unwrap();
                let verified_tombstone = case == "first attempt on later group can be retried";
                assert_eq!(tail.deleted, verified_tombstone);
                assert_eq!(tail.sequence, if verified_tombstone { 10 } else { 0 });
            }
            assert_eq!(*seen.borrow(), traces, "{case}");
            assert!(replies.borrow().is_empty(), "{case}");
        }
    }

    #[tokio::test]
    async fn favorites_page_hydration_never_retries_foreign_duplicate_missing_or_rejected_details()
    {
        use std::{
            cell::{Cell, RefCell},
            future::ready,
        };
        let announced = [42, 43].map(|id| Change {
            id,
            kind: 1,
            sequence: 9,
            updated: 1,
            deleted: false,
        });
        let row = |id| Detail {
            id,
            sequence: 1,
            updated: 1,
            deleted: false,
            content: vec![],
        };
        for (first, expected) in [
            (Ok(vec![row(42), row(44)]), SessionError::InvalidPage),
            (Ok(vec![row(42), row(42)]), SessionError::InvalidPage),
            (Ok(vec![row(42)]), SessionError::InvalidPage),
            (
                Err(ServiceRejected::new(Service::Favorites, -435).into()),
                SessionError::Rejected,
            ),
            (
                Err(TransportError::Interrupted.into()),
                SessionError::TransportUnavailable,
            ),
            (
                Err(anyhow::anyhow!("Malformed response mentioning timeout")),
                SessionError::Rejected,
            ),
        ] {
            let count = Cell::new(0);
            let reply = RefCell::new(Some(first));
            let result = hydrate_favorite_page_details(&announced, &|| true, |ids| {
                assert_eq!(ids, [42, 43]);
                count.set(count.get() + 1);
                ready(reply.borrow_mut().take().expect("unexpected retry"))
            })
            .await;
            assert_eq!(result.err(), Some(expected));
            assert_eq!(count.get(), 1);
        }
    }

    #[test]
    fn favorites_sync_deletion_proof_never_comes_from_detail_or_legacy_zero() {
        let change = Change {
            id: 7,
            kind: 1,
            sequence: 5,
            updated: 3,
            deleted: true,
        };
        let flagged = project(change.clone(), None).unwrap();
        assert_eq!(flagged["syncDeletion"], true);
        assert_eq!(flagged["sequence"], 5);
        let legacy = project(
            Change {
                sequence: 0,
                ..change.clone()
            },
            None,
        )
        .unwrap();
        assert_eq!(legacy["deleted"], true);
        assert!(legacy.get("syncDeletion").is_none());
        for sequence in [0, 6] {
            let hydrated = project(
                Change {
                    deleted: false,
                    ..change.clone()
                },
                Some(Detail {
                    id: 7,
                    sequence,
                    updated: 4,
                    deleted: true,
                    content: Vec::new(),
                }),
            )
            .unwrap();
            assert_eq!(hydrated["deleted"], true);
            assert_eq!(hydrated["sequence"], sequence.max(5));
            assert!(hydrated.get("syncDeletion").is_none());
        }
    }

    #[test]
    fn favorites_projection_retains_deletion_and_ignores_unrelated_xml() {
        let change = Change {
            id: 42,
            kind: 1,
            sequence: 7,
            updated: 50,
            deleted: false,
        };
        let detail = |id, sequence, deleted| {
            Detail {
            id, sequence, updated: 52, deleted,
            content: b"<favitem><title>A &amp; B</title><desc>hello</desc><dataList><desc>hidden</desc><key>private</key></dataList></favitem>".to_vec(),
        }
        };
        let projected = project(change.clone(), Some(detail(42, 8, false))).unwrap();
        assert_eq!(projected["title"], "A & B");
        assert_eq!(projected["preview"], "hello");
        assert!(!projected.to_string().contains("private"));
        assert!(project(change.clone(), Some(detail(43, 8, false))).is_err());
        assert!(project(change.clone(), Some(detail(42, 5, false))).is_err());
        let deleted = project(change.clone(), Some(detail(42, 8, true))).unwrap();
        assert_eq!(deleted["deleted"], true);
        assert_eq!(deleted["preview"], "");
        assert_eq!(
            project(
                Change {
                    deleted: true,
                    ..change
                },
                None
            )
            .unwrap()["deleted"],
            true
        );
        assert_eq!(
            preview_fields(
                b"<!DOCTYPE favitem [<!ENTITY x 'bad'>]><favitem><desc>&x;</desc></favitem>",
                true,
                true,
            ),
            Default::default()
        );
    }

    #[test]
    fn favorites_note_search_summary_recognizes_only_exact_native_direct_summary_scope() {
        use serde_json::json;
        let change = Change {
            id: 42,
            kind: 18,
            sequence: 9,
            updated: 100,
            deleted: false,
        };
        let detail = |raw: &str| Detail {
            id: 42,
            sequence: 9,
            updated: 101,
            deleted: false,
            content: raw.as_bytes().to_vec(),
        };
        let target = CloudFavoriteTagIndexTarget {
            id: 42,
            sequence: 9,
        };
        let expect = |xml: &str, expected: serde_json::Value| {
            let page = project(change.clone(), Some(detail(xml))).unwrap();
            let indexed = tag_index_entry(&target, &detail(xml));
            assert_eq!(page["noteSearch"], expected, "{xml}");
            assert_eq!(indexed["noteSearch"], expected, "{xml}");
            (page, indexed)
        };
        let xml = concat!(
            "<favitem type='18'><title>Title</title><desc>Preview</desc>",
            "<taglist><tag>Tag</tag></taglist><source><createtime>50</createtime><fromusr>private-owner</fromusr></source>",
            "<datalist count='6'><dataitem datatype='1' htmlid='-1'><datatitle>ignored-title</datatitle>",
            "<datadesc> 中文 &amp; first </datadesc><link>ignored-address</link></dataitem>",
            "<dataitem datatype='1' htmlid='WeNoteHtmlFile'><datadesc>ignored-body-marker</datadesc></dataitem>",
            "<dataitem datatype='8' htmlid='file'><datadesc>ignored-attachment</datadesc><cdn_dataurl>ignored-locator</cdn_dataurl></dataitem>",
            "<dataitem datatype='1' htmlid='wenotehtmlfile'><datadesc>literal https://example.test/ label</datadesc></dataitem>",
            "<dataitem datatype='1'><datadesc> no htmlid </datadesc></dataitem>",
            "<dataitem datatype='1'><datadesc/></dataitem></datalist>",
            "<other><datalist><dataitem datatype='1'><datadesc>ignored-nested-branch</datadesc></dataitem></datalist></other></favitem>"
        );
        let (page, indexed) = expect(
            xml,
            json!({"rows":["中文 & first", "literal https://example.test/ label", "no htmlid"],"complete":true}),
        );
        assert_eq!(page["title"], "Title");
        assert_eq!(page["preview"], "Preview");
        for output in [page, indexed] {
            assert_eq!(output["tags"], json!(["Tag"]));
            assert_eq!(output["createdAt"], 50);
            assert!(
                !output.to_string().contains("ignored-")
                    && !output.to_string().contains("private-owner")
            );
        }

        for list in [
            "<datalist/>",
            "<datalist><dataitem datatype='8' htmlid='WeNoteHtmlFile'/><dataitem datatype='4'><datadesc>ignored</datadesc></dataitem></datalist>",
        ] {
            expect(&format!("<favitem type='18'>{list}</favitem>"), json!({"rows":[],"complete":true}));
        }
        for list in [
            "", "<datalist/><datalist/>", "<datalist/><x:datalist xmlns:x='urn:x'/>",
            "<datalist><x:dataitem xmlns:x='urn:x' datatype='1'><datadesc>hidden</datadesc></x:dataitem></datalist>",
            "<datalist><metadata><dataitem datatype='1'><datadesc>hidden</datadesc></dataitem></metadata></datalist>",
            "<datalist><dataitem datatype='1'><nested><datadesc>hidden</datadesc></nested></dataitem></datalist>",
            "<datalist><dataitem datatype='1' xmlns:x='urn:x' x:datatype='8'><datadesc>hidden</datadesc></dataitem></datalist>",
            "<datalist><dataitem datatype='1' xmlns:x='urn:x' x:htmlid='WeNoteHtmlFile'><datadesc>hidden</datadesc></dataitem></datalist>",
            "<datalist><dataitem datatype='1'><htmlid>WeNoteHtmlFile</htmlid><datadesc>hidden</datadesc></dataitem></datalist>",
            "<datalist><dataitem datatype='1'><datadesc>hidden</datadesc><x:datadesc xmlns:x='urn:x'/></dataitem></datalist>",
            "<datalist><dataitem datatype='1'><datadesc><b>hidden</b></datadesc></dataitem></datalist>",
            "<datalist><dataitem datatype='1' datadesc='hidden'/></datalist>",
            "<datalist count='2'><dataitem datatype='4'/></datalist>",
        ] {
            expect(&format!("<favitem type='18'>{list}</favitem>"), json!({"rows":[],"complete":false}));
        }
        for xml in [
            "<favitem type='8'><datalist/></favitem>",
            "<x:favitem xmlns:x='urn:x' type='18'/>",
            "<favitem type='18' xmlns:x='urn:x' x:type='4'/>",
            "<favitem type='18'",
        ] {
            let (page, index) = expect(xml, serde_json::Value::Null);
            assert!(page.get("noteSearch").is_none() && index.get("noteSearch").is_none());
        }
    }

    #[test]
    fn favorites_note_search_summary_enforces_exact_version_and_utf8_work_bounds() {
        use serde_json::json;
        let row =
            |text: &str| format!("<dataitem datatype='1'><datadesc>{text}</datadesc></dataitem>");
        let xml = |text: &str| format!("<favitem type='18'><datalist>{text}</datalist></favitem>");
        let detail = |sequence, deleted, declared: &str| Detail {
            id: 42,
            sequence,
            updated: 101,
            deleted,
            content: declared.as_bytes().to_vec(),
        };
        let change = Change {
            id: 42,
            kind: 18,
            sequence: 9,
            updated: 100,
            deleted: false,
        };
        let target = CloudFavoriteTagIndexTarget {
            id: 42,
            sequence: 9,
        };
        let read =
            |xml: &str| tag_index_entry(&target, &detail(9, false, xml))["noteSearch"].clone();
        let long = "x".repeat(511);
        let partial = read(&xml(&format!("{}{}", row(&format!("{long} 图")), row("y"))));
        assert_eq!(partial, json!({"rows":[long,"y"], "complete":false}));
        assert_eq!(
            read(&xml(&row(&"图".repeat(171)))),
            json!({"rows":["图".repeat(170)], "complete":false})
        );
        let twelve = vec!["note"; 12];
        assert_eq!(
            read(&xml(&(row("note").repeat(12) + &row(" ")))),
            json!({"rows":twelve,"complete":true})
        );
        assert_eq!(
            read(&xml(&row("note").repeat(13))),
            json!({"rows":twelve,"complete":false})
        );
        assert_eq!(
            read(&xml(&row(" okay\u{206e}\u{feff}\u{00ad}\u{200b}\u{0085}"))),
            json!({"rows":["okay"],"complete":false})
        );
        assert_eq!(
            read(&xml(&row("亲\u{200d} &amp;\n friends"))),
            json!({"rows":["亲\u{200d} &\n friends"],"complete":true})
        );

        let source = xml(&row("stable"));
        for inactive in [
            detail(0, false, &source),
            detail(10, false, &source),
            detail(9, true, &source),
        ] {
            assert!(project(
                change.clone(),
                Some(detail(inactive.sequence, inactive.deleted, &source))
            )
            .unwrap()
            .get("noteSearch")
            .is_none());
            assert!(tag_index_entry(&target, &inactive)
                .get("noteSearch")
                .is_none());
        }
        assert!(project(
            Change {
                kind: 4,
                ..change.clone()
            },
            Some(detail(9, false, &source))
        )
        .unwrap()
        .get("noteSearch")
        .is_none());
        assert!(project(
            Change {
                deleted: true,
                ..change.clone()
            },
            None
        )
        .unwrap()
        .get("noteSearch")
        .is_none());
        assert!(project(change, Some(detail(8, false, &source))).is_err());
        assert!(tag_index_entry(
            &CloudFavoriteTagIndexTarget {
                id: 43,
                sequence: 9
            },
            &detail(9, false, &source)
        )
        .get("noteSearch")
        .is_none());
    }

    #[test]
    fn favorites_note_search_summary_preserves_original_page_at_compact_ffi_limit() {
        use serde_json::json;
        let make = |rows| {
            json!({"kind":"cloud_favorites_page", "account":"fixture", "cloudFavoritesPage":{
                "key":"AA==", "more":true, "changes":rows,
            }})
        };
        let raw_size = |value| serde_json::to_vec(value).unwrap().len();
        let rows = (1..=1024)
            .map(|id| json!({"id":id,"sequence":1,"type":18,"preview":"\"".repeat(900)}))
            .collect::<Vec<_>>();
        let prior = make(rows.clone());
        assert!(raw_size(&prior) <= 2 * 1024 * 1024);
        let supplemented = rows
            .into_iter()
            .map(|mut row| {
                row["noteSearch"] = json!({"rows":["feature".repeat(73)],"complete":false});
                row
            })
            .collect::<Vec<_>>();
        let mut tiny = make(supplemented[..1].to_vec());
        let preserved = tiny.clone();
        fit_favorite_page_note_search(&mut tiny);
        assert_eq!(tiny, preserved);
        let mut crowded = make(supplemented);
        assert!(raw_size(&crowded) > 2 * 1024 * 1024);
        fit_favorite_page_note_search(&mut crowded);
        assert_eq!(crowded, prior);
    }

    #[test]
    fn favorites_creation_date_projects_only_the_native_source_scalar_or_clear_fallback() {
        const SOURCE: &str = "never-disclose-source-identity";
        let change = Change {
            id: 42,
            kind: 18,
            sequence: 9,
            updated: 1_720_000_000,
            deleted: false,
        };
        let target = CloudFavoriteTagIndexTarget {
            id: 42,
            sequence: 9,
        };
        let detail = |raw: &str| Detail {
            id: 42,
            sequence: 9,
            updated: 1_720_000_002,
            deleted: false,
            content: raw.as_bytes().to_vec(),
        };
        let wrapped = |node: &str| {
            format!(
                r#"<favitem type="18"><source sourcetype="6" sourceid="{SOURCE}"><fromusr>private-owner-fixture</fromusr>{node}</source><desc>Summary 1650000040</desc></favitem>"#
            )
        };
        let cases = [
            (wrapped("<createtime>1650000000</createtime>"), Some(1_650_000_000u32), None),
            ("<favitem><source><createtime>1650000000</createtime></source><datalist><dataitem><source><createtime>1650000100</createtime></source></dataitem></datalist></favitem>".to_owned(), Some(1_650_000_000u32), None),
            (wrapped("<createtime>1650000000</createtime><node><createtime>1</createtime></node>"), None, None),
            (wrapped("<createtime>4294967295</createtime>"), Some(u32::MAX), None),
            (wrapped("<createtime>0</createtime>"), None, Some(true)),
            (wrapped(""), None, Some(true)),
            ("<favitem type='18'><desc>1650000000</desc><datalist><dataitem><srcmsgcreatetime>1234</srcmsgcreatetime></dataitem></datalist></favitem>".to_owned(), None, Some(true)),
            (wrapped("<createtime>00</createtime>"), None, None),
            (wrapped("<createtime>+1</createtime>"), None, None),
            (wrapped("<createtime> 1 </createtime>"), None, None),
            (wrapped("<createtime>4294967296</createtime>"), None, None),
            (wrapped("<createtime>２０４８</createtime>"), None, None),
            (wrapped("<createtime/>") , None, None),
            (wrapped("<createtime>&#48;</createtime>"), None, None),
            (wrapped("<createtime><![CDATA[0]]></createtime>"), None, None),
            (wrapped("<createtime>1<!--comment-->2</createtime>"), None, None),
            (wrapped("<createtime>0</createtime><createtime>1</createtime>"), None, None),
            (wrapped("<createtime>0</createtime><x:createtime xmlns:x='urn:foreign'>1</x:createtime>"), None, None),
            (wrapped("<node><createtime>0</createtime></node>"), None, None),
            (wrapped("<createtime hidden='1'>0</createtime>"), None, None),
            ("<favitem><createtime>0</createtime></favitem>".to_owned(), None, None),
            ("<favitem><source createtime='0'/></favitem>".to_owned(), None, None),
            ("<favitem><source>0</source></favitem>".to_owned(), None, None),
            ("<favitem><datalist><source><createtime>1</createtime></source></datalist></favitem>".to_owned(), None, None),
            ("<favitem><source/><source/></favitem>".to_owned(), None, None),
            ("<favitem><source/><nested><source/></nested></favitem>".to_owned(), None, None),
            ("<favitem><x:source xmlns:x='urn:foreign'/></favitem>".to_owned(), None, None),
            ("<x:favitem xmlns:x='urn:foreign'/>".to_owned(), None, None),
            ("<favitem".to_owned(), None, None),
        ];
        for (xml, created, fallback) in cases {
            let row = project(change.clone(), Some(detail(&xml))).unwrap();
            let index = tag_index_entry(&target, &detail(&xml));
            assert_eq!(row["updated"], 1_720_000_002);
            for result in [row, index] {
                assert_eq!(result["creationIndexed"], true, "{xml}");
                assert_eq!(result["createdAt"], serde_json::json!(created), "{xml}");
                assert_eq!(
                    result["dateFallsBackToUpdate"],
                    serde_json::json!(fallback),
                    "{xml}"
                );
                let wire = result.to_string();
                assert!(
                    !wire.contains(SOURCE)
                        && !wire.contains("private-owner-fixture")
                        && !wire.contains("createtime")
                );
            }
        }
    }

    #[test]
    fn favorites_creation_date_does_not_escape_the_verified_live_revision() {
        let change = Change {
            id: 42,
            kind: 18,
            sequence: 9,
            updated: 100,
            deleted: false,
        };
        let target = CloudFavoriteTagIndexTarget {
            id: 42,
            sequence: 9,
        };
        let detail = |id, sequence, deleted| Detail {
            id,
            sequence,
            deleted,
            updated: 101,
            content: b"<favitem><source><createtime>123456</createtime></source></favitem>"
                .to_vec(),
        };
        let no_date = |value: serde_json::Value| {
            for field in ["creationIndexed", "createdAt", "dateFallsBackToUpdate"] {
                assert!(value[field].is_null(), "{field}: {value}");
            }
        };
        no_date(project(change.clone(), Some(detail(42, 0, false))).unwrap());
        no_date(project(change.clone(), Some(detail(42, 9, true))).unwrap());
        no_date(
            project(
                Change {
                    deleted: true,
                    ..change.clone()
                },
                None,
            )
            .unwrap(),
        );
        for row in [
            detail(43, 9, false),
            detail(42, 0, false),
            detail(42, 8, false),
            detail(42, 10, false),
            detail(42, 9, true),
        ] {
            let result = tag_index_entry(&target, &row);
            assert_eq!(result["inspected"], false);
            no_date(result);
        }
        assert!(project(change.clone(), Some(detail(43, 9, false))).is_err());
        assert!(project(change.clone(), Some(detail(42, 8, false))).is_err());
        let newest = project(change, Some(detail(42, 10, false))).unwrap();
        assert_eq!(newest["sequence"], 10);
        assert_eq!(newest["createdAt"], 123456);
    }

    #[test]
    fn favorites_tag_index_projects_only_official_item_tags_and_exact_live_versions() {
        let tags = concat!(
            "<favitem><taglist><tag>计划 &amp; A</tag><tag>重要</tag></taglist>",
            "<datalist><dataitem><taglist><tag>unrelated</tag></taglist></dataitem></datalist>",
            "</favitem>"
        );
        let change = Change {
            id: 42,
            kind: 18,
            sequence: 7,
            updated: 50,
            deleted: false,
        };
        let detail = |sequence, deleted, body: &str| Detail {
            id: 42,
            sequence,
            updated: 50,
            deleted,
            content: body.as_bytes().to_vec(),
        };
        let expected = serde_json::json!(["计划 & A", "重要"]);
        let live = project(change.clone(), Some(detail(7, false, tags))).unwrap();
        assert_eq!(live["tagIndexed"], true);
        assert_eq!(live["tags"], expected);
        let unknown = project(change.clone(), Some(detail(0, false, tags))).unwrap();
        assert!(unknown["tags"].is_null() && unknown["tagIndexed"].is_null());
        let deleted = project(change, Some(detail(8, true, tags))).unwrap();
        assert!(deleted["tags"].is_null() && deleted["tagIndexed"].is_null());
        let target = CloudFavoriteTagIndexTarget {
            id: 42,
            sequence: 7,
        };
        let indexed = tag_index_entry(&target, &detail(7, false, tags));
        assert_eq!(indexed["inspected"], true);
        assert_eq!(indexed["tags"], expected);
        assert_eq!(
            tag_index_entry(&target, &detail(7, false, "<favitem/>"))["tags"],
            serde_json::json!([])
        );
        let malformed = tag_index_entry(
            &target,
            &detail(
                7,
                false,
                "<favitem><taglist><tag><x>not a label</x></tag></taglist></favitem>",
            ),
        );
        assert!(malformed["tags"].is_null() && malformed["inspected"] == true);
        for tag_meta in [
            "<tagidlist><tagid>123</tagid></tagidlist>",
            "<tagidlist><tagid>123</tagid></tagidlist><taglist/>",
            "<taglist/><taglist/>",
        ] {
            let body = format!("<favitem>{tag_meta}</favitem>");
            let unavailable = tag_index_entry(&target, &detail(7, false, &body));
            assert!(unavailable["tags"].is_null() && unavailable["inspected"] == true);
        }
        for item in [
            detail(8, false, tags),
            detail(6, false, tags),
            detail(0, false, tags),
            detail(7, true, tags),
        ] {
            let refused = tag_index_entry(&target, &item);
            assert!(refused["tags"].is_null() && refused["inspected"] == false);
            assert_eq!(refused["sequence"], 7);
        }
        assert_eq!(tag_index_ids(&[target]), Some(vec![42]));
        assert!(tag_index_ids(&[
            CloudFavoriteTagIndexTarget {
                id: 42,
                sequence: 7
            },
            CloudFavoriteTagIndexTarget {
                id: 42,
                sequence: 8
            },
        ])
        .is_none());
        assert!(tag_index_ids(&[CloudFavoriteTagIndexTarget { id: 0, sequence: 7 }]).is_none());
        assert!(tag_index_ids(&[]).is_none());
        let excessive: Vec<_> = (1..=BATCH_LIMIT as u32 + 1)
            .map(|id| CloudFavoriteTagIndexTarget { id, sequence: 7 })
            .collect();
        assert!(tag_index_ids(&excessive).is_none());
    }
}
