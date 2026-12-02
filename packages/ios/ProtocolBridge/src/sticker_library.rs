//! Authorization-bound Saved and pack operations. Keep signed asset URLs and
//! native cursors in Rust; project complete membership without retaining a
//! second settled copy on disk. The Swift journal admits mutations only once.
use anyhow::{anyhow, ensure, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};
use wechat_protocol::{
    custom_stickers::{CustomStickerMutation, CustomStickerPage},
    media::{fetch_sticker_original_async, validate_sticker_url},
    protobuf,
    sticker_packs::{
        decode_sticker_pack_acquisition, StickerPackDetail, StickerPackFeed, StickerPackPage,
        StickerPackSummary,
    },
    transport::ProtocolTransport,
    NativeClient, NativeRequestNotSubmitted,
};

use crate::{pack_archive, stickers, text_send};

/// Recognize only recorded self-addressed service envelopes. Unknown extensions
/// remain unprojected even if a separate startup refresh obtains current lists.
pub(crate) fn supported_sticker_control(
    message: &wechat_protocol::wire::AddMessage,
    own: &str,
) -> bool {
    let parse =
        || -> Result<()> {
            ensure!(
                message.message_type == 10002
                    && message.from == "weixin"
                    && message.to == own
                    && message.created_at > 0,
                "unsupported_sticker_control"
            );
            let xml = std::str::from_utf8(&message.content)?;
            ensure!(
                xml.len() <= 65536
                    && !xml.to_ascii_uppercase().contains("<!DOCTYPE")
                    && !xml.to_ascii_uppercase().contains("<!ENTITY"),
                "unsupported_sticker_control"
            );
            let doc = roxmltree::Document::parse_with_options(
                xml,
                roxmltree::ParsingOptions {
                    allow_dtd: false,
                    nodes_limit: 128,
                    ..Default::default()
                },
            )?;
            ensure!(
                !doc.descendants().any(|n| n.is_comment() || n.is_pi()),
                "unsupported_sticker_control"
            );
            let root = doc.root_element();
            ensure!(
                root.namespaces().len() == 0
                    && root.children().all(|n| n.is_element()
                        || n.is_text() && n.text().is_some_and(|s| s.trim().is_empty())),
                "unsupported_sticker_control"
            );
            let family = root.attribute("type").unwrap_or_default();
            ensure!(
                root.tag_name().name() == "sysmsg"
                    && root.tag_name().namespace().is_none()
                    && root.attributes().len() == 1
                    && matches!(family, "EmojiBackup" | "EmotionBackup"),
                "unsupported_sticker_control"
            );
            let children = root
                .children()
                .filter(|n| n.is_element())
                .collect::<Vec<_>>();
            ensure!(
                children.len() == 1
                    && children[0].tag_name().name() == family
                    && children[0].tag_name().namespace().is_none()
                    && children[0].attributes().len() == 0,
                "unsupported_sticker_control"
            );
            let fields = children[0]
                .children()
                .filter(|n| n.is_element())
                .collect::<Vec<_>>();
            ensure!(
                children[0].children().all(|n| n.is_element()
                    || n.is_text() && n.text().is_some_and(|s| s.trim().is_empty())),
                "unsupported_sticker_control"
            );
            let get = |name: &str| -> Result<roxmltree::Node<'_, '_>> {
                let found = fields
                    .iter()
                    .filter(|n| n.tag_name().name() == name && n.tag_name().namespace().is_none())
                    .collect::<Vec<_>>();
                ensure!(found.len() == 1, "unsupported_sticker_control");
                Ok(*found[0])
            };
            let opcode = get("OpCode")?;
            let device = get("DeviceID")?;
            ensure!(
                opcode.attributes().len() == 0
                    && device.attributes().len() == 0
                    && !opcode.children().any(|n| n.is_element())
                    && !device.children().any(|n| n.is_element()),
                "unsupported_sticker_control"
            );
            let device = device.text().unwrap_or_default();
            ensure!(
                device.len() == 32
                    && device
                        .bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)),
                "unsupported_sticker_control"
            );
            match (family, opcode.text().unwrap_or_default()) {
                ("EmojiBackup", "3") => ensure!(fields.len() == 2, "unsupported_sticker_control"),
                ("EmojiBackup", "2") => {
                    ensure!(fields.len() == 3, "unsupported_sticker_control");
                    let id = get("EmojiMd5")?;
                    let text = id.text().unwrap_or_default();
                    ensure!(
                        !id.children().any(|n| n.is_element())
                            && text.len() == 32
                            && text
                                .bytes()
                                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)),
                        "unsupported_sticker_control"
                    );
                    let allowed = [
                        "aeskey",
                        "attachedtext",
                        "attachedtextcolor",
                        "cdnurl",
                        "designerid",
                        "encrypturl",
                        "externmd5",
                        "externurl",
                        "lensid",
                        "productid",
                        "thumburl",
                    ];
                    ensure!(
                        id.attributes().len() == allowed.len()
                            && id.attributes().all(|a| a.namespace().is_none()
                                && allowed.contains(&a.name())
                                && a.value().is_empty()),
                        "unsupported_sticker_control"
                    );
                }
                ("EmotionBackup", "1" | "2") => {
                    ensure!(fields.len() == 3, "unsupported_sticker_control");
                    let product = get("ProductID")?;
                    let id = product.text().unwrap_or_default();
                    ensure!(
                        product.attributes().len() == 0
                            && !product.children().any(|n| n.is_element())
                            && !id.is_empty()
                            && id.len() <= 1024
                            && !id.chars().any(char::is_control),
                        "unsupported_sticker_control"
                    );
                }
                _ => anyhow::bail!("unsupported_sticker_control"),
            }
            Ok(())
        };
    parse().is_ok()
}

const PAGE_LIMIT: usize = 16;
const ITEM_LIMIT: usize = 1_024;
const BUILTIN: &str = "com.tencent.xin.emoticon.tusiji";

#[derive(Deserialize)]
#[serde(tag = "command", rename_all = "snake_case", deny_unknown_fields)]
pub(crate) enum Command {
    Saved {},
    Reconcile {},
    Packs {
        added: bool,
        #[serde(default)]
        more: bool,
    },
    Detail {
        pack: String,
    },
    MoveSaved {
        operation: String,
        id: String,
        anchor: Option<String>,
        expected_order: Option<Vec<String>>,
    },
    RemoveSaved {
        operation: String,
        id: String,
        expected_order: Option<Vec<String>>,
    },
    SaveReceived {
        operation: String,
        id: String,
        thread: String,
        server_id: String,
        packet: String,
    },
    FinishArchive {
        pack: String,
        operation: String,
    },
    SetPack {
        operation: String,
        pack: String,
        added: bool,
    },
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asset {
    id: String,
    pack: Option<String>,
}

#[derive(Default)]
struct Saved {
    order: Vec<String>,
    version: Option<String>,
    urls: HashMap<String, String>,
}

impl Saved {
    fn take(&mut self, page: CustomStickerPage) -> Result<Option<(u32, Vec<u8>)>> {
        for id in page.ids {
            ensure!(
                self.order.len() < ITEM_LIMIT && valid_digest(&id) && !self.order.contains(&id),
                "Saved list inconsistent"
            );
            self.order.push(id);
        }
        for row in page.metadata {
            if let Some(url) = row
                .original_url
                .filter(|url| validate_sticker_url(url).is_ok())
            {
                if self.urls.len() < ITEM_LIMIT {
                    self.urls.insert(row.id, url);
                }
            }
        }
        if page.complete {
            self.version = page.version.filter(|s| !s.is_empty());
            self.urls.retain(|id, _| self.order.contains(id));
            return Ok(None);
        }
        let next_index = match page.next_index {
            Some(index) => index,
            // The service can send an opaque continuation without the numeric index.
            None if !page.next_data.is_empty() => 0,
            None => return Err(anyhow!("Saved cursor unavailable")),
        };
        Ok(Some((next_index, page.next_data)))
    }

    fn projection(&self) -> Value {
        json!({"saved":self.order})
    }

    fn matches_expected(&self, expected: Option<&[String]>) -> bool {
        expected.is_none_or(|order| order == self.order)
    }

    fn satisfies(&self, id: &str, action: &CustomStickerMutation) -> bool {
        match action {
            CustomStickerMutation::Add => self.order.iter().any(|s| s == id),
            CustomStickerMutation::Remove => self.order.iter().all(|s| s != id),
            CustomStickerMutation::First => self.order.first().is_some_and(|s| s == id),
            CustomStickerMutation::After { anchor, .. } => {
                self.order.windows(2).any(|p| p[0] == *anchor && p[1] == id)
            }
        }
    }
}

#[derive(Clone, Default)]
struct Packs(Vec<StickerPackSummary>);

impl Packs {
    fn take(&mut self, page: StickerPackPage) -> Result<Option<Vec<u8>>> {
        ensure!(!page.restart, "Pack feed reset required");
        for mut item in page.items {
            if item.id == BUILTIN {
                continue;
            }
            ensure!(
                self.0.len() < ITEM_LIMIT && valid_product(&item.id) && !self.contains(&item.id),
                "Pack feed inconsistent"
            );
            // Membership needs only display metadata and the product ID.
            item.name = display(&item.name, 128);
            item.description = display(&item.description, 512);
            item.icon_url = String::new();
            item.cover_url = String::new();
            item.raw = Vec::new();
            self.0.push(item);
        }
        if page.complete {
            return Ok(None);
        }
        ensure!(!page.next_cursor.is_empty(), "Missing pack cursor");
        Ok(Some(page.next_cursor))
    }
    fn contains(&self, id: &str) -> bool {
        self.0.iter().any(|p| p.id == id)
    }
    fn projection(&self, added: bool, complete: bool, now: u32) -> Value {
        json!({"packs": self.0.iter().map(|p| summary(p, now)).collect::<Vec<_>>(), "addedFeed":added, "complete":complete})
    }
}

#[derive(Clone)]
struct Catalog {
    packs: Packs,
    cursor: Option<Vec<u8>>,
    visited: HashSet<Vec<u8>>,
}

impl Default for Catalog {
    fn default() -> Self {
        Self {
            packs: Packs::default(),
            cursor: Some(vec![]),
            visited: HashSet::new(),
        }
    }
}

impl Catalog {
    async fn next(mut self, client: &NativeClient, permit: &impl Fn() -> bool) -> Result<Self> {
        for _ in 0..4 {
            let Some(cursor) = self.cursor.take() else {
                break;
            };
            fresh(permit)?;
            ensure!(
                self.visited.len() < 64 && self.visited.insert(cursor.clone()),
                "Catalog cursor repeated"
            );
            let page = client
                .sticker_pack_page(StickerPackFeed::Catalog, &cursor)
                .await?;
            fresh(permit)?;
            self.cursor = self.packs.take(page)?;
            ensure!(
                self.cursor
                    .as_ref()
                    .is_none_or(|c| !self.visited.contains(c)),
                "Catalog cursor did not advance"
            );
        }
        Ok(self)
    }
}

fn valid_digest(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn valid_product(id: &str) -> bool {
    !id.is_empty() && id.len() <= 1024 && id.trim() == id && !id.chars().any(char::is_control)
}

fn eligible(summary: &StickerPackSummary, now: u32) -> bool {
    summary.id != BUILTIN
        && summary.pack_type & 4 != 0
        && summary.flags & 8 == 0
        && (summary.expiry == 0 || summary.expiry > now)
}

fn display(value: &str, max: usize) -> String {
    value
        .chars()
        .filter(|c| !c.is_control())
        .take(max)
        .collect()
}

fn summary(meta: &StickerPackSummary, now: u32) -> Value {
    json!({"id":meta.id,"name":display(&meta.name,128),"caption":display(&meta.description,512),"eligible":eligible(meta,now)})
}

fn detail(value: &StickerPackDetail, added: bool, now: u32) -> Value {
    json!({"detail":summary(&value.summary,now),"isAdded":added,
        "entries":value.items.iter().filter(|item| valid_digest(&item.id)).map(|item| {
            json!({"id":item.id,"isLoadable":added && validate_sticker_url(&item.original_url).is_ok()})
        }).collect::<Vec<_>>()})
}

fn fresh(permit: &impl Fn() -> bool) -> Result<()> {
    ensure!(permit(), "Sticker authorization ended");
    Ok(())
}

fn guarded(permit: impl Fn() -> bool) -> Result<()> {
    fresh(&permit).map_err(|error| error.context(NativeRequestNotSubmitted))
}

async fn read_saved<P>(client: &NativeClient, permit: &P) -> Result<Saved>
where
    P: Fn() -> bool + Clone + Send + 'static,
{
    let mut saved = Saved::default();
    let mut cursor = (0, vec![]);
    let mut visited = HashSet::new();
    for _ in 0..PAGE_LIMIT {
        fresh(permit)?;
        ensure!(visited.insert(cursor.clone()), "Saved cursor repeated");
        let fence = permit.clone();
        let page = client
            .custom_sticker_page_guarded(cursor.0, &cursor.1, move || guarded(fence))
            .await?;
        fresh(permit)?;
        let Some(next) = saved.take(page)? else {
            return Ok(saved);
        };
        cursor = next;
    }
    Err(anyhow!("Saved list exceeds mobile read budget"))
}

async fn read_added(client: &NativeClient, permit: &impl Fn() -> bool) -> Result<Packs> {
    let mut packs = Packs::default();
    let mut cursor = vec![];
    let mut visited = HashSet::new();
    for _ in 0..PAGE_LIMIT {
        fresh(permit)?;
        ensure!(visited.insert(cursor.clone()), "Added pack cursor repeated");
        let page = client
            .sticker_pack_page(StickerPackFeed::Added, &cursor)
            .await?;
        fresh(permit)?;
        let Some(next) = packs.take(page)? else {
            return Ok(packs);
        };
        cursor = next;
    }
    Err(anyhow!("Added pack list exceeds mobile read budget"))
}

fn status(value: &str) -> Value {
    json!({"mutation":value})
}

fn receipt(raw: &Result<Vec<u8>>) -> &'static str {
    match raw {
        Ok(raw) if raw.len() <= 65_536 => {
            match protobuf::decode(raw).and_then(|fields| protobuf::base_code(&fields)) {
                Ok(0) => "accepted",
                Ok(_) => "rejected",
                Err(_) => "needs_review",
            }
        }
        Err(err) if err.is::<NativeRequestNotSubmitted>() => "not_submitted",
        _ => "needs_review",
    }
}

#[derive(Default)]
pub(crate) struct Library {
    saved: Option<Saved>,
    catalog: Catalog,
    added: Packs,
    added_known: bool,
    details: HashMap<String, HashMap<String, String>>,
    attempted: HashSet<String>,
    archives: HashMap<String, pack_archive::Work>,
}

impl Library {
    fn admit(&mut self, id: &str) -> bool {
        text_send::client_id(id.as_bytes()) != 0
            && self.attempted.len() < ITEM_LIMIT
            && self.attempted.insert(id.into())
    }

    fn known_pack(&self, id: &str) -> bool {
        valid_product(id) && (self.catalog.packs.contains(id) || self.added.contains(id))
    }

    pub(crate) async fn request<P>(
        &mut self,
        client: &NativeClient,
        transport: &ProtocolTransport,
        account: &str,
        action: Command,
        allowed: Arc<AtomicBool>,
        lease: P,
    ) -> Result<Value>
    where
        P: Fn() -> bool + Clone + Send + 'static,
    {
        let permit = move || lease() && allowed.load(Ordering::Acquire);
        let now = transport.clock.unix_time_secs()?;
        fresh(&permit)?;
        match action {
            Command::Reconcile {} => {
                let saved = read_saved(client, &permit).await?;
                let added = read_added(client, &permit).await?;
                fresh(&permit)?;
                let mut result = added.projection(true, true, now);
                result["saved"] = saved.projection()["saved"].clone();
                self.saved = Some(saved);
                self.added = added;
                self.added_known = true;
                Ok(result)
            }
            Command::Saved {} => {
                let snapshot = read_saved(client, &permit).await?;
                let result = snapshot.projection();
                self.saved = Some(snapshot);
                Ok(result)
            }
            Command::Packs { added, more } => {
                if added {
                    ensure!(!more, "Added feed must be read as a complete snapshot");
                    let packs = read_added(client, &permit).await?;
                    let result = packs.projection(true, true, now);
                    self.added = packs;
                    self.added_known = true;
                    Ok(result)
                } else {
                    let seed = if more {
                        self.catalog.clone()
                    } else {
                        Catalog::default()
                    };
                    let catalog = seed.next(client, &permit).await?;
                    let result = catalog
                        .packs
                        .projection(false, catalog.cursor.is_none(), now);
                    self.catalog = catalog;
                    Ok(result)
                }
            }
            Command::Detail { pack } => {
                ensure!(self.known_pack(&pack), "Unknown pack");
                if !self.added_known {
                    self.added = read_added(client, &permit).await?;
                    self.added_known = true;
                }
                let card = client.sticker_pack_detail(&pack).await?;
                fresh(&permit)?;
                ensure!(card.items.len() <= ITEM_LIMIT, "Too many pack entries");
                let mapped = detail(&card, self.added.contains(&pack), now);
                if self.details.len() >= 16 {
                    self.details.clear();
                }
                let assets = card
                    .items
                    .into_iter()
                    .filter(|item| {
                        valid_digest(&item.id) && validate_sticker_url(&item.original_url).is_ok()
                    })
                    .map(|item| (item.id, item.original_url))
                    .collect();
                self.details.insert(pack, assets);
                Ok(mapped)
            }
            Command::MoveSaved {
                operation,
                id,
                anchor,
                expected_order,
            } => {
                if !self
                    .saved
                    .as_ref()
                    .is_some_and(|list| list.order.contains(&id))
                {
                    return Ok(status("not_submitted"));
                }
                let Ok(list) = read_saved(client, &permit).await else {
                    return Ok(status("not_submitted"));
                };
                if !list.matches_expected(expected_order.as_deref()) {
                    let projection = list.projection();
                    self.saved = Some(list);
                    return Ok(with_status(projection, "not_submitted"));
                }
                if !list.order.contains(&id) {
                    return Ok(status("not_submitted"));
                }
                let action = if let Some(anchor) = anchor {
                    if anchor == id || !list.order.contains(&anchor) {
                        return Ok(status("not_submitted"));
                    }
                    let Some(version) = list.version.clone() else {
                        return Ok(status("not_submitted"));
                    };
                    CustomStickerMutation::After {
                        anchor,
                        version,
                        update_id: format!("aw_{operation}"),
                    }
                } else {
                    CustomStickerMutation::First
                };
                Ok(self
                    .change_saved(client, &operation, &id, action, list, permit)
                    .await)
            }
            Command::RemoveSaved {
                operation,
                id,
                expected_order,
            } => {
                if !self
                    .saved
                    .as_ref()
                    .is_some_and(|list| list.order.contains(&id))
                {
                    return Ok(status("not_submitted"));
                }
                let Ok(list) = read_saved(client, &permit).await else {
                    return Ok(status("not_submitted"));
                };
                if !list.matches_expected(expected_order.as_deref()) {
                    let projection = list.projection();
                    self.saved = Some(list);
                    return Ok(with_status(projection, "not_submitted"));
                }
                Ok(self
                    .change_saved(
                        client,
                        &operation,
                        &id,
                        CustomStickerMutation::Remove,
                        list,
                        permit,
                    )
                    .await)
            }
            Command::SaveReceived {
                operation,
                id,
                thread,
                server_id,
                packet,
            } => {
                if !valid_digest(&id) || packet.len() > stickers::MAX_PACKET.div_ceil(3) * 4 {
                    return Ok(status("not_submitted"));
                }
                let Ok(packet) = STANDARD.decode(packet) else {
                    return Ok(status("not_submitted"));
                };
                let Some(desc) = stickers::original_for(&packet, account, &thread, &server_id)
                else {
                    return Ok(status("not_submitted"));
                };
                if desc.identity() != id {
                    return Ok(status("not_submitted"));
                }
                let Ok(list) = read_saved(client, &permit).await else {
                    return Ok(status("not_submitted"));
                };
                if !list.order.contains(&id) {
                    if !desc
                        .download(&*transport.http, &*transport.clock, &permit)
                        .await
                        .is_ok_and(|bytes| stickers::valid_image(&bytes, false))
                        || !permit()
                    {
                        return Ok(status("not_submitted"));
                    }
                }
                Ok(self
                    .change_saved(
                        client,
                        &operation,
                        &id,
                        CustomStickerMutation::Add,
                        list,
                        permit,
                    )
                    .await)
            }
            Command::FinishArchive { pack, operation } => {
                if self
                    .archives
                    .get(&operation)
                    .is_some_and(|work| work.pack == pack)
                {
                    self.archives.remove(&operation);
                }
                Ok(json!({}))
            }
            Command::SetPack {
                operation,
                pack,
                added,
            } => {
                if !self.known_pack(&pack) {
                    return Ok(status("not_submitted"));
                }
                let Ok(list) = read_added(client, &permit).await else {
                    return Ok(status("not_submitted"));
                };
                if list.contains(&pack) == added {
                    let payload = list.projection(true, true, now);
                    self.added = list;
                    self.added_known = true;
                    return Ok(with_status(payload, "accepted"));
                }
                let Ok(card) = client.sticker_pack_detail(&pack).await else {
                    return Ok(status("not_submitted"));
                };
                let now = transport.clock.unix_time_secs()?;
                if card.summary.id != pack
                    || !eligible(&card.summary, now)
                    || !permit()
                    || !self.admit(&operation)
                {
                    return Ok(status("not_submitted"));
                }
                if added {
                    let fence = permit.clone();
                    let grant = client
                        .acquire_sticker_pack_guarded(&pack, move || guarded(fence))
                        .await;
                    let state = receipt(&grant);
                    if state != "accepted" {
                        return Ok(status(state));
                    }
                    if !grant.is_ok_and(|raw| decode_sticker_pack_acquisition(&raw).is_ok())
                        || !permit()
                    {
                        return Ok(status("needs_review"));
                    }
                }
                let fence = permit.clone();
                let outcome = receipt(
                    &client
                        .set_sticker_pack_membership_guarded(&pack, added, move || guarded(fence))
                        .await,
                );
                if outcome != "accepted" {
                    // An accepted grant is already a remote side effect.
                    return Ok(status(if added { "needs_review" } else { outcome }));
                }
                let Ok(list) = read_added(client, &permit).await else {
                    return Ok(status("needs_review"));
                };
                let state = if list.contains(&pack) == added {
                    "accepted"
                } else {
                    "needs_review"
                };
                let payload = list.projection(true, true, now);
                self.added = list;
                self.added_known = true;
                Ok(with_status(payload, state))
            }
        }
    }

    pub(crate) async fn download_archive<P>(
        &mut self,
        client: &NativeClient,
        transport: &ProtocolTransport,
        account: &str,
        request: pack_archive::Download,
        direct_cdn: bool,
        permit: P,
    ) -> Result<Vec<u8>>
    where
        P: Fn() -> bool + Clone + Send + Sync + 'static,
    {
        let pack = &request.pack;
        let operation = &request.operation;
        let reply = |kind| pack_archive::status(account, pack, operation, kind);
        if !pack_archive::valid_archive_product(pack) || !permit() || !self.known_pack(pack) {
            return reply(if request.resume {
                "needs_review"
            } else {
                "not_submitted"
            });
        }
        if request.resume {
            if self
                .archives
                .get(operation)
                .is_none_or(|work| work.pack != *pack)
            {
                return reply("needs_review");
            }
        } else {
            if self.archives.len() >= 8 || self.archives.contains_key(operation) {
                return reply("not_submitted");
            }
            let detail = match client.sticker_pack_detail(pack).await {
                Ok(detail)
                    if detail.summary.id == *pack
                        && eligible(&detail.summary, transport.clock.unix_time_secs()?)
                        && !detail.items.is_empty()
                        && detail.items.len() <= pack_archive::MAX_ITEMS =>
                {
                    detail
                }
                _ => return reply("not_submitted"),
            };
            if !permit() {
                return reply("not_submitted");
            }
            let expires = detail.summary.expiry;
            let ids = detail
                .items
                .into_iter()
                .map(|item| item.id)
                .collect::<Vec<_>>();
            if !ids.iter().all(|id| valid_digest(id)) {
                return reply("not_submitted");
            }
            let captions = client
                .sticker_pack_captions(pack)
                .await
                .ok()
                .map(|caption| {
                    caption
                        .items
                        .into_iter()
                        .filter_map(|entry| {
                            if !ids.contains(&entry.id) {
                                return None;
                            }
                            let preferred = |prefix: &str| {
                                entry
                                    .captions
                                    .iter()
                                    .find(|(lang, _)| lang.starts_with(prefix))
                            };
                            let (_, text) = preferred("zh")
                                .or_else(|| preferred("en"))
                                .or_else(|| entry.captions.first())?;
                            Some((entry.id, display(text, 80)))
                        })
                        .collect()
                })
                .unwrap_or_default();
            if !permit() || !self.admit(operation) {
                return reply("not_submitted");
            }
            let fence = permit.clone();
            let grant = client
                .acquire_sticker_pack_guarded(pack, move || guarded(fence))
                .await;
            let state = receipt(&grant);
            if state != "accepted" {
                return reply(state);
            }
            let Ok(locator) = grant.and_then(|raw| decode_sticker_pack_acquisition(&raw)) else {
                return reply("needs_review");
            };
            self.archives.insert(
                operation.into(),
                pack_archive::Work {
                    pack: pack.clone(),
                    locator,
                    ids,
                    captions,
                    expires,
                },
            );
        }
        if !permit() {
            return reply("needs_review");
        }
        let Some(work) = self.archives.get(operation) else {
            return reply("needs_review");
        };
        if work.expires != 0 && work.expires <= transport.clock.unix_time_secs()? {
            return reply("needs_review");
        }
        let fence = permit.clone();
        let Ok(config) = client.cdn_config_guarded(move || guarded(fence)).await else {
            return reply("resume_available");
        };
        if !permit() {
            return reply("needs_review");
        }
        let fence = direct_cdn
            .then(|| std::sync::Arc::new(permit.clone()) as crate::native_transport::CdnFence);
        let Ok(Ok(bytes)) = tokio::time::timeout(
            Duration::from_secs(55),
            pack_archive::download(work, config, transport, fence, &permit),
        )
        .await
        else {
            return reply("resume_available");
        };
        if !permit() {
            return reply("needs_review");
        }
        match pack_archive::verified_bundle(
            &bytes,
            account,
            pack,
            operation,
            &work.ids,
            &work.captions,
        ) {
            Ok(wire) if permit() => Ok(wire),
            _ => reply("resume_available"),
        }
    }

    /// A prepared sticker must be uploaded before requesting Saved membership.
    /// An uncertain chunk or mutation never starts a second upload.
    pub(crate) async fn save_prepared<P>(
        &mut self,
        client: &NativeClient,
        operation: &str,
        id: &str,
        gif: &[u8],
        permit: P,
    ) -> Value
    where
        P: Fn() -> bool + Clone + Send + 'static,
    {
        if !permit()
            || !valid_digest(id)
            || !stickers::valid_image(gif, true)
            || stickers::digest(gif) != id
            || text_send::client_id(operation.as_bytes()) == 0
        {
            return status("not_submitted");
        }
        if self.attempted.contains(operation) {
            return status("needs_review");
        }
        let Ok(saved) = read_saved(client, &permit).await else {
            return status("not_submitted");
        };
        if saved.satisfies(id, &CustomStickerMutation::Add) {
            let projection = saved.projection();
            self.saved = Some(saved);
            return with_status(projection, "accepted");
        }
        if !permit() || !self.admit(operation) {
            return status("not_submitted");
        }
        let budget = gif
            .len()
            .div_ceil(wechat_protocol::sticker_upload::STICKER_UPLOAD_CHUNK_BYTES)
            * 2
            + 1;
        let mut offset = 0u32;
        for _ in 0..budget {
            if !permit() {
                return status(if offset == 0 {
                    "not_submitted"
                } else {
                    "needs_review"
                });
            }
            let fence = permit.clone();
            let ack = client
                .upload_sticker_chunk_guarded(gif, offset, move || guarded(fence))
                .await;
            match ack {
                Ok(reply)
                    if reply.total_bytes as usize == gif.len()
                        && reply.next_offset > offset
                        && reply.next_offset <= reply.total_bytes =>
                {
                    offset = reply.next_offset;
                    if offset == reply.total_bytes {
                        return self
                            .apply_saved(client, id, CustomStickerMutation::Add, permit, true)
                            .await;
                    }
                }
                Err(err) if offset == 0 && err.is::<NativeRequestNotSubmitted>() => {
                    return status("not_submitted")
                }
                _ => return status("needs_review"),
            }
        }
        status("needs_review")
    }

    async fn change_saved<P>(
        &mut self,
        client: &NativeClient,
        operation: &str,
        id: &str,
        action: CustomStickerMutation,
        list: Saved,
        permit: P,
    ) -> Value
    where
        P: Fn() -> bool + Clone + Send + 'static,
    {
        if list.satisfies(id, &action) {
            let snapshot = list.projection();
            self.saved = Some(list);
            return with_status(snapshot, "accepted");
        }
        if !permit() || !self.admit(operation) {
            return status("not_submitted");
        }
        self.apply_saved(client, id, action, permit, false).await
    }

    async fn apply_saved<P>(
        &mut self,
        client: &NativeClient,
        id: &str,
        action: CustomStickerMutation,
        permit: P,
        already_uploaded: bool,
    ) -> Value
    where
        P: Fn() -> bool + Clone + Send + 'static,
    {
        if !permit() {
            return status(if already_uploaded {
                "needs_review"
            } else {
                "not_submitted"
            });
        }
        let fence = permit.clone();
        let outcome = receipt(
            &client
                .mutate_custom_sticker_guarded(id, &action, move || guarded(fence))
                .await,
        );
        if outcome != "accepted" {
            return status(if already_uploaded && outcome == "not_submitted" {
                "needs_review"
            } else {
                outcome
            });
        }
        let Ok(fresh) = read_saved(client, &permit).await else {
            return status("needs_review");
        };
        let outcome = if fresh.satisfies(id, &action) {
            "accepted"
        } else {
            "needs_review"
        };
        let view = fresh.projection();
        self.saved = Some(fresh);
        with_status(view, outcome)
    }

    pub(crate) async fn asset(
        &self,
        client: &NativeClient,
        transport: &ProtocolTransport,
        item: Asset,
        permit: impl Fn() -> bool,
    ) -> Result<Vec<u8>> {
        fresh(&permit)?;
        ensure!(valid_digest(&item.id), "Invalid sticker identity");
        let url = match item.pack {
            Some(pack) => {
                ensure!(self.added.contains(&pack), "Pack is not added");
                self.details
                    .get(&pack)
                    .and_then(|entries| entries.get(&item.id))
                    .cloned()
                    .ok_or_else(|| anyhow!("Unknown pack item"))?
            }
            None => {
                let list = self
                    .saved
                    .as_ref()
                    .ok_or_else(|| anyhow!("Saved list unavailable"))?;
                ensure!(list.order.contains(&item.id), "Unknown Saved sticker");
                if let Some(url) = list.urls.get(&item.id) {
                    url.clone()
                } else {
                    let page = client
                        .custom_sticker_metadata(std::slice::from_ref(&item.id))
                        .await?;
                    fresh(&permit)?;
                    page.metadata
                        .into_iter()
                        .find(|m| m.id == item.id)
                        .and_then(|m| m.original_url)
                        .ok_or_else(|| anyhow!("Sticker source unavailable"))?
                }
            }
        };
        validate_sticker_url(&url)?;
        let http = stickers::BoundedRead {
            inner: &*transport.http,
            exact_length: stickers::MAX_DOWNLOAD,
        };
        let (media, _) = tokio::time::timeout(
            Duration::from_secs(23),
            fetch_sticker_original_async(&url, &item.id, &http, |_, _| fresh(&permit)),
        )
        .await??;
        fresh(&permit)?;
        ensure!(
            stickers::valid_image(&media, false),
            "Unsupported sticker media"
        );
        Ok(media)
    }
}

fn with_status(mut payload: Value, outcome: &str) -> Value {
    payload["mutation"] = json!(outcome);
    payload
}

#[cfg(test)]
mod tests {
    use super::*;
    use wechat_protocol::custom_stickers::CustomStickerMetadata;
    const DIGEST: &str = "0123456789abcdef0123456789abcdef";
    const ANCHOR: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

    fn saved_reply(
        id: &str,
        index: Option<u32>,
        token: &[u8],
        complete: bool,
    ) -> CustomStickerPage {
        let mut fields = vec![
            protobuf::bytes(1, &protobuf::uint(1, 0)),
            protobuf::bytes(3, id.as_bytes()),
        ];
        if let Some(index) = index {
            fields.push(protobuf::uint(2, u64::from(index)));
        }
        if !token.is_empty() {
            fields.push(protobuf::bytes(6, token));
        }
        if complete {
            fields.push(protobuf::uint(4, 1));
        }
        let reply = protobuf::message(&fields).unwrap();
        wechat_protocol::custom_stickers::decode_custom_stickers(&reply).unwrap()
    }

    #[test]
    fn saved_pagination_accepts_opaque_only_then_finishes_without_a_cursor() {
        let mut saved = Saved::default();
        let token = [0, 128, 255];
        assert_eq!(
            saved
                .take(saved_reply(ANCHOR, None, &token, false))
                .unwrap(),
            Some((0, token.to_vec()))
        );
        assert_eq!(
            saved.take(saved_reply(DIGEST, None, &[], true)).unwrap(),
            None
        );
        assert_eq!(saved.projection(), json!({"saved":[ANCHOR,DIGEST]}));
    }

    #[test]
    fn saved_pagination_keeps_explicit_index_and_rejects_missing_cursor() {
        for token in [&[][..], &[9][..]] {
            let mut saved = Saved::default();
            assert_eq!(
                saved
                    .take(saved_reply(ANCHOR, Some(7), token, false))
                    .unwrap(),
                Some((7, token.to_vec()))
            );
        }
        let error = Saved::default()
            .take(saved_reply(ANCHOR, None, &[], false))
            .unwrap_err();
        assert_eq!(error.to_string(), "Saved cursor unavailable");
    }

    fn row(id: &str, pack_type: u32, flags: u32, expiry: u32) -> StickerPackSummary {
        StickerPackSummary {
            id: id.into(),
            name: "Synthetic pack".into(),
            description: "a caption".into(),
            cover_url: "https://example.invalid/secret".into(),
            icon_url: "https://example.invalid/icon".into(),
            pack_type,
            flags,
            expiry,
            raw: b"private".to_vec(),
        }
    }

    #[test]
    fn sticker_reconcile_hint_is_account_owned_and_not_a_chat_row() {
        let xml = "<sysmsg type='EmojiBackup'><EmojiBackup><OpCode>3</OpCode><DeviceID>00000000000000000000000000000000</DeviceID></EmojiBackup></sysmsg>";
        let decode = |from, to| {
            wechat_protocol::wire::decode_add_message(
                &crate::fixture_message_kind(from, to, xml, 91, 3, 10002),
                to,
            )
            .unwrap()
        };
        assert!(supported_sticker_control(&decode("weixin", "self"), "self"));
        assert!(!supported_sticker_control(&decode("peer", "self"), "self"));
        assert!(!supported_sticker_control(
            &decode("weixin", "self"),
            "other"
        ));
        let page = crate::project_batch(
            wechat_protocol::wire::SyncBatch {
                code: 0,
                flags: 0,
                cursor: vec![],
                continuation: false,
                commands: vec![wechat_protocol::wire::SyncCommand {
                    id: 5,
                    payload: decode("weixin", "self").raw,
                }],
            },
            "self",
        )
        .unwrap();
        let page: Value = serde_json::from_slice(&page).unwrap();
        assert_eq!(page["stickerLibraryChanged"], true);
        assert_eq!(page["messages"], json!([]));
        assert_eq!(page["deferred"].as_array().unwrap().len(), 1);
    }
    #[test]
    fn saved_order_binds_items_to_authenticated_ids_and_never_exports_urls() {
        let mut saved = Saved::default();
        let result = saved
            .take(CustomStickerPage {
                ids: vec![ANCHOR.into(), DIGEST.into()],
                metadata: vec![
                    CustomStickerMetadata {
                        id: DIGEST.into(),
                        original_url: Some("https://wxapp.tc.qq.com/secret".into()),
                        thumbnail_url: None,
                        raw: vec![5],
                    },
                    CustomStickerMetadata {
                        id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".into(),
                        original_url: Some("https://wxapp.tc.qq.com/foreign".into()),
                        thumbnail_url: None,
                        raw: vec![],
                    },
                ],
                next_index: None,
                next_data: vec![],
                complete: true,
                version: Some("opaque".into()),
                raw: vec![],
            })
            .unwrap();
        assert!(result.is_none());
        assert!(saved.urls.contains_key(DIGEST) && saved.urls.len() == 1);
        assert_eq!(saved.projection(), json!({"saved":[ANCHOR,DIGEST]}));
        assert!(saved.matches_expected(None));
        assert!(saved.matches_expected(Some(&[ANCHOR.into(), DIGEST.into()])));
        assert!(!saved.matches_expected(Some(&[DIGEST.into(), ANCHOR.into()])));
        assert!(!saved.matches_expected(Some(&[DIGEST.into()])));
        assert!(saved.satisfies(
            DIGEST,
            &CustomStickerMutation::After {
                anchor: ANCHOR.into(),
                version: "opaque".into(),
                update_id: "one".into()
            }
        ));
        assert!(!saved.satisfies(DIGEST, &CustomStickerMutation::First));
        assert!(saved
            .take(CustomStickerPage {
                ids: vec![DIGEST.into()],
                metadata: vec![],
                next_index: None,
                next_data: vec![],
                complete: true,
                version: None,
                raw: vec![]
            })
            .is_err());
    }

    #[test]
    fn only_free_unexpired_packs_are_eligible_and_partial_lists_stay_marked() {
        let mut packs = Packs::default();
        let page = StickerPackPage {
            items: vec![
                row("free", 4, 0, 31),
                row("paid", 4, 8, 0),
                row("unknown", 0, 0, 0),
                row("expired", 4, 0, 30),
                row(BUILTIN, 4, 0, 0),
            ],
            next_cursor: vec![1],
            complete: false,
            restart: false,
            raw: vec![],
        };
        assert_eq!(packs.take(page).unwrap(), Some(vec![1]));
        let view = packs.projection(false, false, 30);
        assert_eq!(view["complete"], false);
        assert_eq!(view["packs"].as_array().unwrap().len(), 4);
        assert_eq!(view["packs"][0]["eligible"], true);
        for i in 1..=3 {
            assert_eq!(view["packs"][i]["eligible"], false);
        }
        assert!(!view.to_string().contains("secret"));
        assert!(packs
            .0
            .iter()
            .all(|item| item.raw.is_empty() && item.icon_url.is_empty()));
        assert!(packs
            .take(StickerPackPage {
                items: vec![],
                next_cursor: vec![],
                complete: false,
                restart: true,
                raw: vec![]
            })
            .is_err());
    }

    #[test]
    fn acknowledgement_cannot_be_fabricated_by_unparsed_data() {
        let ok = protobuf::bytes(1, &protobuf::int32(1, 0));
        let no = protobuf::bytes(1, &protobuf::int32(1, -1));
        assert_eq!(receipt(&Ok(ok)), "accepted");
        assert_eq!(receipt(&Ok(no)), "rejected");
        assert_eq!(receipt(&Ok(vec![255])), "needs_review");
        assert_eq!(receipt(&Err(anyhow!("unresolved"))), "needs_review");
    }
}
