use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use std::collections::BTreeMap;
use wechat_ext_favorites::{
    Change, Detail, FavoriteTagBatchStatus, NoteRegistration, Write, BATCH_DELETE_LIMIT,
    BATCH_LIMIT, BATCH_TAG_LIMIT,
};

#[path = "native_session_favorite_content.rs"]
mod content;

// One same-session witness. The exact uploaded declaration (including its
// receipts) never crosses FFI or goes into the on-disk pending journal.
pub(super) struct PendingFavoriteReadback {
    operation: String,
    owner: String,
    id: u32,
    declaration: Arc<Write>,
    acknowledged_at: std::time::Instant,
}

impl PendingFavoriteReadback {
    fn expired(&self) -> bool {
        self.acknowledged_at.elapsed() >= std::time::Duration::from_secs(600)
    }

    fn confirms(&self, operation: &str, detail: &Detail, owner: &str) -> bool {
        !self.expired()
            && self.operation == operation
            && self.owner == owner
            && detail.sequence != 0
            && self
                .declaration
                .matches_inline_readback(detail, self.id, owner)
    }
}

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

fn favorite_save_rejection_code(error: &anyhow::Error) -> Option<i32> {
    if error.is::<NativeRequestNotSubmitted>() {
        return None;
    }
    wechat_ext_rpc::ExtensionServiceRejected::find(error)
        .filter(|reason| {
            reason.service == wechat_ext_rpc::ExtensionService::Favorites && reason.code != 0
        })
        .map(|reason| reason.code)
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
            Some(match favorite_save_rejection_code(error) {
                Some(-399) => InlineSaveIssue::RegistrationResourcesRefused,
                Some(_) => InlineSaveIssue::RegistrationRefused,
                None => InlineSaveIssue::RegistrationUnconfirmed,
            })
        }
        _ => None,
    }
}

fn inline_save_rejection_code(
    issue: Option<InlineSaveIssue>,
    result: &anyhow::Result<NoteRegistration>,
) -> Option<i32> {
    match issue {
        Some(
            InlineSaveIssue::RegistrationRefused | InlineSaveIssue::RegistrationResourcesRefused,
        ) => result.as_ref().err().and_then(favorite_save_rejection_code),
        _ => None,
    }
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CloudFavoriteTagIndexTarget {
    id: u32,
    sequence: u32,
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

    fn retain_save_readback(
        &mut self,
        operation: String,
        result: &anyhow::Result<NoteRegistration>,
        declaration: Arc<Write>,
    ) {
        let Ok(pending) = self.favorite_save_readback.get_mut() else {
            return;
        };
        // Replacing or clearing the one slot does not touch the write fence.
        *pending = match result {
            Ok(NoteRegistration::AwaitingReadback { id }) if *id > 0 => {
                Some(PendingFavoriteReadback {
                    operation,
                    owner: self.expected_account.clone(),
                    id: *id,
                    declaration,
                    acknowledged_at: std::time::Instant::now(),
                })
            }
            _ => None,
        };
    }

    pub(crate) async fn cloud_favorite_detail(
        &self,
        expected: &str,
        id: u32,
        verify_favorite_save: Option<&str>,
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
        let link = (!detail.deleted)
            .then(|| content::web_link(&detail.content))
            .flatten();
        let verified_favorite_save =
            self.favorite_save_readback
                .lock()
                .ok()
                .and_then(|mut pending| {
                    if pending
                        .as_ref()
                        .is_some_and(PendingFavoriteReadback::expired)
                    {
                        *pending = None;
                    }
                    verify_favorite_save.filter(|operation| {
                        pending
                            .as_ref()
                            .is_some_and(|witness| witness.confirms(operation, &detail, expected))
                    })
                });
        if !current() {
            return Err(SessionError::Terminal);
        }

        Ok(serde_json::json!({
            "kind": "cloud_favorite_detail", "account": self.expected_account, "cloudFavoriteDetail": {
                "id": id, "sequence":detail.sequence, "deleted":detail.deleted,
                "title": if detail.deleted { "" } else { &title },
                "body": if detail.deleted { "" } else { &body },
                "tags": tags, "editableText": editable, "editableLink": editable_link, "rich": {"link": link},
                "verifiedFavoriteSaveOperation": verified_favorite_save,
            }
        }))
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
        let items = wechat_ext_favorites::FavoritesRpcClient::new(&self.rpc)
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
        let mut items = wechat_ext_favorites::FavoritesRpcClient::new(&self.rpc)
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
            let outcome = wechat_ext_favorites::FavoritesRpcClient::new(&self.rpc)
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
            let outcome = wechat_ext_favorites::FavoritesRpcClient::new(&self.rpc)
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
        self.favorites_writes.insert(command.operation.clone());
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
            let operation = Arc::new(operation);
            let read_scope = current.clone();
            let result = wechat_ext_favorites::FavoritesRpcClient::new(&self.rpc)
                .favorite_register_inline_guarded(operation.clone(), handoff, move || {
                    anyhow::ensure!(read_scope(), "Favorite confirmation ended");
                    Ok(())
                })
                .await;
            if current() {
                self.retain_save_readback(command.operation, &result, operation);
            }
            result
        } else if matches!(
            &operation,
            Write::Tags { .. } | Write::EditText { .. } | Write::EditLink { .. }
        ) {
            let Some(sequence) = command.sequence else {
                return Ok(reply("not_submitted", None));
            };
            let read_scope = current.clone();
            wechat_ext_favorites::FavoritesRpcClient::new(&self.rpc)
                .favorite_confirm_update_guarded(operation, sequence, handoff, move || {
                    anyhow::ensure!(read_scope(), "Favorite confirmation ended");
                    Ok(())
                })
                .await
        } else {
            wechat_ext_favorites::FavoritesRpcClient::new(&self.rpc)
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
        let rejection_code = inline_save_rejection_code(issue, &outcome);
        let mut response = match outcome {
            Ok(NoteRegistration::Confirmed { id }) => reply("accepted", Some(id)),
            Ok(NoteRegistration::AwaitingReadback { id }) => reply("needs_review", Some(id)),
            Err(err) if !handed_off || err.is::<NativeRequestNotSubmitted>() => {
                reply("not_submitted", None)
            }
            Err(err)
                if wechat_ext_rpc::ExtensionServiceRejected::find(&err)
                    .is_some_and(|e| e.service == wechat_ext_rpc::ExtensionService::Favorites) =>
            {
                reply("rejected", None)
            }
            Err(_) => reply("needs_review", None),
        };
        if let Some(issue) = issue {
            response["cloudFavoriteWrite"]["inlineSaveIssue"] = serde_json::json!(issue);
        }
        if let Some(code) = rejection_code {
            response["cloudFavoriteWrite"]["saveRejectionCode"] = code.into();
        }
        Ok(response)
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
        let page = wechat_ext_favorites::FavoritesRpcClient::new(&self.rpc)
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
        let rpc = self.rpc.clone();
        let mut details = hydrate_favorite_page_details(&page.changes, &current, move |ids| {
            let guard = read_current.clone();
            let rpc = rpc.clone();
            async move {
                wechat_ext_favorites::FavoritesRpcClient::new(&rpc)
                    .favorites_details_guarded(ids, move || {
                        anyhow::ensure!(guard(), "Favorite detail scope ended");
                        Ok(())
                    })
                    .await
            }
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
        let reply = serde_json::json!({
            "kind": "cloud_favorites_page", "account": self.expected_account, "cloudFavoritesPage": {
                "key": STANDARD.encode(page.next_key), "more": page.more, "changes": changes,
            }
        });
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
    let (created_at, fallback) = FavoriteCreationDate::wire(date);
    let row = serde_json::json!({
        "id": target.id, "sequence": target.sequence, "inspected": inspected, "tags": tags,
        "createdAt": created_at,
        "creationIndexed": inspected.then_some(true),
        "dateFallsBackToUpdate": fallback,
    });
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
    } = if detail.deleted {
        FavoritePreview::default()
    } else {
        preview_fields(&detail.content, inspected)
    };
    let (created_at, fallback) = FavoriteCreationDate::wire(date);
    let row = serde_json::json!({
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
    Ok(row)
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
}

fn preview_fields(raw: &[u8], inspect_metadata: bool) -> FavoritePreview {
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
                Err(wechat_ext_rpc::ExtensionServiceRejected::new(
                    wechat_ext_rpc::ExtensionService::Favorites,
                    -435,
                )
                .into()),
                Some("registration_refused"),
            ),
            (
                true,
                true,
                Err(
                    anyhow::Error::new(wechat_ext_rpc::ExtensionServiceRejected::new(
                        wechat_ext_rpc::ExtensionService::Favorites,
                        -399,
                    ))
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
                Err(wechat_ext_rpc::ExtensionServiceRejected::new(
                    wechat_ext_rpc::ExtensionService::Favorites,
                    -399,
                )
                .into()),
                None,
            ),
            (
                false,
                true,
                Err(wechat_ext_rpc::ExtensionServiceRejected::new(
                    wechat_ext_rpc::ExtensionService::Favorites,
                    -399,
                )
                .into()),
                None,
            ),
        ] {
            let issue = inline_save_issue(inline, handed_off, &result);
            let rendered = serde_json::json!(issue);
            assert_eq!(rendered, serde_json::json!(expected));
            assert_eq!(
                inline_save_rejection_code(issue, &result),
                match expected {
                    Some("registration_refused") => Some(-435),
                    Some("registration_resources_refused") => Some(-399),
                    _ => None,
                }
            );
            let bytes = rendered.to_string();
            assert!(
                !bytes.contains("private-response")
                    && !bytes.contains("-399")
                    && !bytes.contains("-435")
            );
        }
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
                Err(wechat_ext_rpc::ExtensionServiceRejected::new(
                    wechat_ext_rpc::ExtensionService::Favorites,
                    -435,
                )
                .into()),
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
            ),
            Default::default()
        );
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
