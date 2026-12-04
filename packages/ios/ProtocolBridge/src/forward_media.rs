//! Rebuild an individual record entry from its saved sync packet. Do not put
//! the packet, account tokens, TP routes or arbitrary XML in the new record.
use crate::{attachments::DownloadPlan, pictures::Variant, videos::CopyKind};
use anyhow::{ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::Deserialize;
use std::fmt::Write;
use wechat_protocol::{forward::RecordDataItem, media::MediaDescriptor, wire};

#[derive(Deserialize, Debug)]
#[serde(rename_all = "snake_case")]
enum Kind {
    Photo,
    Video,
    File,
    Sticker,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Media {
    kind: Kind,
    packet: String,
    name: Option<String>,
    digest: Option<String>,
}
impl std::fmt::Debug for Media {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SavedMedia")
            .field("kind", &self.kind)
            .finish_non_exhaustive()
    }
}

fn shareable(plan: Option<DownloadPlan>, now: u64) -> Option<MediaDescriptor> {
    match plan? {
        DownloadPlan::Cdn(d)
            if d.expires_at.is_none_or(|until| until > now)
                && !d.file_id.is_empty()
                && d.file_id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_-+=.".contains(&b))
                && d.aes_key.len() == 16 =>
        {
            Some(d)
        }
        _ => None,
    }
}

fn set_object(item: &mut RecordDataItem, desc: MediaDescriptor, thumb: bool) {
    let mut key = String::with_capacity(32);
    for b in &desc.aes_key {
        write!(key, "{b:02x}").expect("String write");
    }
    if thumb {
        item.cdn_thumb_url = Some(desc.file_id.clone());
        item.cdn_thumb_key = Some(key);
        item.thumb_size = desc.expected_bytes;
    } else {
        item.cdn_data_url = Some(desc.file_id.clone());
        item.cdn_data_key = Some(key);
        item.data_size = desc.expected_bytes;
        item.full_md5 = desc.expected_md5.clone();
        item.cdn_encry_ver = Some(1);
    }
}

fn non_game(xml: &str) -> bool {
    let Ok(doc) = roxmltree::Document::parse_with_options(
        xml,
        roxmltree::ParsingOptions {
            allow_dtd: false,
            nodes_limit: 256,
            ..Default::default()
        },
    ) else {
        return false;
    };
    // Reject game extensions wherever present, including shared stickers.
    doc.descendants().filter(|n| n.is_element()).all(|n| {
        if n.tag_name().name() == "gameext" {
            return n
                .attribute("type")
                .is_none_or(|s| s.trim().is_empty() || s.trim().parse::<i32>() == Ok(0));
        }
        n.tag_name().name() != "emoji"
            || n.attribute("type")
                .and_then(|s| s.trim().parse::<i32>().ok())
                != Some(2)
            || !n.attribute("md5").is_some_and(|s| {
                [
                    "9bd1281af3a31710a45b84d736363691",
                    "08f223fa83f1ca34e143d1e580252c7c",
                ]
                .iter()
                .any(|d| s.eq_ignore_ascii_case(d))
            })
    })
}

impl Media {
    pub(super) fn project(
        self,
        account: &str,
        source: &str,
        item: &mut RecordDataItem,
    ) -> Result<()> {
        const LIMIT: usize = crate::pictures::MAX_PACKET;
        ensure!(
            !self.packet.is_empty() && self.packet.len() <= LIMIT.div_ceil(3) * 4,
            "invalid media size"
        );
        let packet = STANDARD
            .decode(self.packet)
            .ok()
            .context("invalid saved media")?;
        ensure!(packet.len() <= LIMIT, "invalid media size");
        let msg = wire::decode_add_message(&packet, account)
            .ok()
            .context("invalid saved message")?;
        let id = item
            .from_new_msg_id
            .as_deref()
            .context("missing message ID")?;
        let group_sender = crate::message_projection::group_sender(&msg, account);
        let sender = if msg.outgoing {
            ensure!(msg.from == account && msg.to == source, "invalid recipient");
            account
        } else {
            ensure!(msg.to == account && msg.from == source, "invalid sender");
            if wechat_protocol::peer_identity::is_group_peer(source) {
                group_sender.context("no room sender")?
            } else {
                source
            }
        };
        ensure!(
            msg.peer == source
                && msg.server_message_id.as_deref() == Some(id)
                && u64::from(msg.created_at) == item.src_msg_create_time
                && item.from_user.as_deref() == Some(sender),
            "saved media changed"
        );
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)?
            .as_secs();
        let plan = |p| shareable(p, now);
        let (primary, thumb) = match self.kind {
            Kind::Photo => {
                ensure!(msg.message_type == 3, "not a photo");
                let variant = |v| plan(crate::pictures::plan_for(&packet, account, source, id, v));
                item.datatype = 2;
                item.data_fmt = Some("jpg".into());
                (
                    variant(Variant::Standard).or_else(|| variant(Variant::Original)),
                    variant(Variant::Thumbnail),
                )
            }
            Kind::Video => {
                ensure!(msg.message_type == 43, "not a video");
                item.datatype = 4;
                item.data_fmt = Some("mp4".into());
                item.duration = crate::videos::project(&msg, account).0["seconds"]
                    .as_u64()
                    .and_then(|v| v.try_into().ok());
                (
                    plan(crate::videos::plan_for(
                        &packet,
                        account,
                        source,
                        id,
                        CopyKind::Standard,
                    )),
                    plan(crate::videos::poster_for(&packet, account, source, id)),
                )
            }
            Kind::File => {
                ensure!(msg.message_type == 49, "not a file");
                let (card, _) =
                    crate::attachments::project(&msg, account).context("not a file card")?;
                let name = card["name"].as_str().context("missing file name")?;
                ensure!(self.name.as_deref() == Some(name), "file label changed");
                item.datatype = 8;
                item.data_title = Some(name.to_owned());
                item.data_fmt = name
                    .rsplit_once('.')
                    .map(|(_, ext)| ext)
                    .filter(|s| {
                        !s.is_empty()
                            && s.len() <= 64
                            && s.bytes().all(|b| b.is_ascii_alphanumeric())
                    })
                    .map(str::to_owned);
                (
                    plan(crate::attachments::plan_for(&packet, account, source, id)),
                    None,
                )
            }
            Kind::Sticker => {
                let content = msg.content_text.as_deref().context("not a sticker")?;
                let content = group_sender
                    .and_then(|sender| content.strip_prefix(sender)?.strip_prefix(":\n"))
                    .unwrap_or(content);
                ensure!(non_game(content), "interactive sticker");
                let (card, _) = match msg.message_type {
                    47 => crate::stickers::project(&msg, account),
                    49 => crate::stickers::project_shared(&msg, account)
                        .context("not a shared sticker")?,
                    _ => anyhow::bail!("not a sticker"),
                };
                let md5 = card["digest"]
                    .as_str()
                    .filter(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()))
                    .context("no sticker digest")?;
                ensure!(self.digest.as_deref() == Some(md5), "sticker changed");
                item.datatype = 37;
                item.data_desc = Some("[Sticker]".into());
                item.full_md5 = Some(md5.into());
                return Ok(());
            }
        };
        set_object(
            item,
            primary.context("no shareable full media object")?,
            false,
        );
        if let Some(t) = thumb {
            set_object(item, t, true)
        }
        Ok(())
    }
}
