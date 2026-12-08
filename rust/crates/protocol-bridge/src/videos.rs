//! A mobile video message owns bounded, independent CDN copies. The UI receives
//! their sizes, not external URLs or keys, and never plays raw message content.
use crate::attachments::DownloadPlan;
use base64::{engine::general_purpose::STANDARD, Engine};
use roxmltree::{Document, Node, ParsingOptions};
use serde::Deserialize;
use serde_json::{json, Value};
use wechat_protocol::{
    media::{
        validate_tp_auth_key, validate_tp_media_url, DownloadReceipt, DownloadedMedia,
        LargeCdnRoute, MediaDescriptor, MediaQuality, PreparedVideoUpload, TpMediaDescriptor,
        MAX_CDN_TRANSFER_BYTES, MAX_VIDEO_DOWNLOAD_BYTES,
    },
    wire::{self, AddMessage},
};

pub(crate) const MAX_BYTES: usize = 16 * 1024 * 1024;
pub(crate) const MAX_THUMB: usize = 192 * 1024;
pub(crate) const MAX_SECONDS: u32 = 120;
pub(crate) const DEMO_CLIP: &[u8] = include_bytes!("../../../../Fixtures/sample.mp4");
pub(crate) const MAX_PACKET: usize = 24 * 1024;

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum CopyKind {
    Standard,
    Original,
}

impl CopyKind {
    fn name(self) -> &'static str {
        match self {
            Self::Standard => "standard",
            Self::Original => "original",
        }
    }
}

fn node<'a>(document: &'a Document<'_>) -> Option<Node<'a, 'a>> {
    let root = document.root_element();
    if !root.has_tag_name("msg") {
        return None;
    }
    let mut videos = root.children().filter(|n| n.has_tag_name("videomsg"));
    let video = videos.next()?;
    videos.next().is_none().then_some(video)
}

fn xml<'a>(msg: &'a AddMessage, account: &str) -> Option<Document<'a>> {
    if !matches!(msg.message_type, 43 | 62) || (msg.from != account && msg.to != account) {
        return None;
    }
    let text = msg.content_text.as_deref()?;
    if text.len() > MAX_PACKET {
        return None;
    }
    let input = crate::message_projection::group_sender(msg, account)
        .and_then(|sender| text.strip_prefix(sender)?.strip_prefix(":\n"))
        .unwrap_or(text);
    Document::parse_with_options(
        input,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 96,
            ..Default::default()
        },
    )
    .ok()
}

fn plan(n: Node<'_, '_>, kind: CopyKind) -> Option<DownloadPlan> {
    let (id_key, key_key, size_key, digest_key) = match kind {
        CopyKind::Standard => ("cdnvideourl", "aeskey", "length", "md5"),
        CopyKind::Original => ("cdnrawvideourl", "cdnrawvideoaeskey", "rawlength", "rawmd5"),
    };
    let key = n.attribute(key_key)?;
    if key.len() != 32 || !key.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let aes_key = (0..32)
        .step_by(2)
        .map(|i| u8::from_str_radix(&key[i..i + 2], 16).ok())
        .collect::<Option<_>>()?;
    let size = n.attribute(size_key)?.parse::<u64>().ok()?;
    if size == 0 || size > MAX_VIDEO_DOWNLOAD_BYTES as u64 {
        return None;
    }
    let expected_md5 = match n.attribute(digest_key).filter(|s| !s.is_empty()) {
        Some(s) if s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()) => {
            Some(s.to_ascii_lowercase())
        }
        Some(_) => return None,
        None => None,
    };
    let expires_at = match n.attribute("expiretime").filter(|s| !s.is_empty()) {
        Some(s) => Some(s.parse::<u64>().ok()?),
        None => None,
    }
    .filter(|n| *n != 0);
    if let Some(id) = n.attribute(id_key).filter(|id| !id.is_empty()) {
        if id.len() > 8192
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-+=.".contains(&b))
        {
            return None;
        }
        Some(DownloadPlan::Cdn(MediaDescriptor {
            file_id: id.into(),
            aes_key,
            quality: MediaQuality::Video,
            expected_bytes: Some(size),
            expected_md5,
            strict_size: true,
            expires_at,
        }))
    } else if matches!(kind, CopyKind::Standard) {
        let url = n.attribute("tpvideourl")?;
        let auth_key = n.attribute("tpauthkey")?;
        validate_tp_media_url(url).ok()?;
        validate_tp_auth_key(auth_key).ok()?;
        Some(DownloadPlan::Tp(TpMediaDescriptor {
            url: url.into(),
            auth_key: auth_key.into(),
            aes_key,
            quality: MediaQuality::Video,
            expected_bytes: Some(size),
            expected_md5,
            strict_size: true,
            expires_at,
        }))
    } else {
        None
    }
}

/// Unsupported routes retain their original sync commands for future adapters.
pub(crate) fn project(msg: &AddMessage, account: &str) -> (Value, bool) {
    let parsed = xml(msg, account);
    let video = parsed.as_ref().and_then(node);
    let seconds = video
        .and_then(|n| n.attribute("playlength"))
        .and_then(|n| n.parse::<u32>().ok())
        .filter(|n| (1..=86_400).contains(n));
    let mut copies = Vec::new();
    if msg.raw.len() <= MAX_PACKET {
        for kind in [CopyKind::Standard, CopyKind::Original] {
            if let Some(plan) = video.and_then(|n| plan(n, kind)) {
                copies.push(json!({"kind":kind.name(), "byteCount":plan.expected_bytes()}));
            }
        }
    }
    let playable = !copies.is_empty();
    (
        json!({"seconds":seconds, "copies":copies, "protectedPacket":playable.then(|| STANDARD.encode(&msg.raw))}),
        playable,
    )
}

pub(crate) fn descriptor_for(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
    kind: CopyKind,
) -> Option<MediaDescriptor> {
    match plan_for(packet, account, thread, id, kind)? {
        DownloadPlan::Cdn(desc) if desc.expected_bytes? <= MAX_BYTES as u64 => Some(desc),
        _ => None,
    }
}

pub(crate) fn group_info(
    message: &AddMessage,
    account: &str,
) -> Option<crate::message_projection::MediaGroupInfo> {
    if message.raw.len() > MAX_PACKET {
        return None;
    }
    let doc = xml(message, account)?;
    crate::message_projection::media_group_from_doc(&doc)
}

pub(crate) fn plan_for(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
    kind: CopyKind,
) -> Option<DownloadPlan> {
    if packet.is_empty() || packet.len() > MAX_PACKET {
        return None;
    }
    let msg = wire::decode_add_message(packet, account).ok()?;
    if msg.peer != thread || msg.server_message_id.as_deref() != Some(id) {
        return None;
    }
    plan(node(&xml(&msg, account)?)?, kind)
}

/// Bounded thumbnail is an independent media variant; never fetch a movie
/// solely because its advertised thumbnail is missing or malformed.
pub(crate) fn poster_for(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
) -> Option<DownloadPlan> {
    if packet.is_empty() || packet.len() > MAX_PACKET {
        return None;
    }
    let msg = wire::decode_add_message(packet, account).ok()?;
    if msg.peer != thread || msg.server_message_id.as_deref() != Some(id) {
        return None;
    }
    let doc = xml(&msg, account)?;
    let n = node(&doc)?;
    let limit = 512 * 1024;
    let size = |field| match n.attribute(field).filter(|s| !s.is_empty() && *s != "0") {
        Some(text) => text
            .parse::<u64>()
            .ok()
            .filter(|n| (1..=limit).contains(n))
            .map(Some),
        None => Some(None),
    };
    let key = |field| {
        let key = n.attribute(field)?;
        if key.len() != 32 || !key.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        (0..32)
            .step_by(2)
            .map(|i| u8::from_str_radix(&key[i..i + 2], 16).ok())
            .collect::<Option<Vec<u8>>>()
    };
    let expires_at = match n.attribute("expiretime").filter(|s| !s.is_empty()) {
        Some(value) => Some(value.parse::<u64>().ok()?).filter(|n| *n != 0),
        None => None,
    };
    if let Some(file_id) = n.attribute("cdnthumburl").filter(|id| !id.is_empty()) {
        if file_id.len() > 8192
            || !file_id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-+=.".contains(&b))
        {
            return None;
        }
        let expected_md5 = match n.attribute("cdnthumbmd5").filter(|s| !s.is_empty()) {
            Some(s) if s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()) => {
                Some(s.to_ascii_lowercase())
            }
            Some(_) => return None,
            None => None,
        };
        let expected_bytes = size("cdnthumblength")?;
        return Some(DownloadPlan::Cdn(MediaDescriptor {
            file_id: file_id.into(),
            aes_key: key("cdnthumbaeskey")?,
            quality: MediaQuality::Thumbnail,
            expected_bytes,
            expected_md5,
            strict_size: expected_bytes.is_some(),
            expires_at,
        }));
    }
    let url = n.attribute("tpthumburl")?;
    let auth_key = n.attribute("tpauthkey")?;
    validate_tp_media_url(url).ok()?;
    validate_tp_auth_key(auth_key).ok()?;
    let expected_bytes = size("tpthumblength")?;
    Some(DownloadPlan::Tp(TpMediaDescriptor {
        url: url.into(),
        auth_key: auth_key.into(),
        aes_key: key("tpthumbaeskey")?,
        quality: MediaQuality::Thumbnail,
        expected_bytes,
        expected_md5: None,
        strict_size: expected_bytes.is_some(),
        expires_at,
    }))
}

pub(crate) fn cdn_route(descriptor: &MediaDescriptor) -> Option<LargeCdnRoute> {
    (descriptor.quality == MediaQuality::Video
        && descriptor
            .expected_bytes
            .is_some_and(|bytes| bytes > MAX_CDN_TRANSFER_BYTES as u64))
    .then_some(LargeCdnRoute::VideoDownload)
}

pub(crate) fn permit_standard_representation(
    plan: &mut DownloadPlan,
    copy: CopyKind,
    cap: Option<u64>,
) -> Option<u64> {
    let (CopyKind::Standard, DownloadPlan::Cdn(descriptor), Some(cap)) = (copy, plan, cap) else {
        return None;
    };
    let advertised = descriptor.expected_bytes?;
    if !(advertised..=MAX_VIDEO_DOWNLOAD_BYTES as u64).contains(&cap) {
        return None;
    }
    descriptor.strict_size = false;
    Some(cap)
}

/// Only for receipts returned by the guarded download. A non-strict native
/// CDN video still verifies the advertised identity unless the protocol
/// verified a consistent server-selected response and its plaintext MD5.
pub(crate) fn verifies(receipt: &DownloadReceipt, plan: &DownloadPlan) -> bool {
    let may_transcode = matches!(plan, DownloadPlan::Cdn(desc) if !desc.strict_size);
    let expected_md5 = match plan {
        DownloadPlan::Cdn(desc) => desc.expected_md5.as_deref(),
        DownloadPlan::Tp(desc) => {
            if receipt.substituted_filetype.is_some() {
                return false;
            }
            desc.expected_md5.as_deref()
        }
    };
    receipt.requested_quality == MediaQuality::Video
        && receipt.substituted_filetype.is_none_or(|kind| {
            kind == MediaQuality::Video.filetype() || (may_transcode && kind == 9)
        })
        && (may_transcode
            || (receipt.advertised_size_matches == Some(true)
                && Some(receipt.byte_length) == plan.expected_bytes()
                && expected_md5.is_none_or(|md5| md5 == receipt.md5)))
        && (1..=MAX_VIDEO_DOWNLOAD_BYTES as u64).contains(&receipt.byte_length)
        && receipt.sha256.len() == 64
        && receipt
            .sha256
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

pub(crate) fn verified(download: DownloadedMedia, desc: &MediaDescriptor) -> Option<Vec<u8>> {
    (download.requested_quality == MediaQuality::Video
        && download
            .substituted_filetype
            .is_none_or(|n| n == MediaQuality::Video.filetype())
        && download.advertised_size_matches == Some(true)
        && Some(download.bytes.len() as u64) == desc.expected_bytes
        && download.bytes.len() <= MAX_BYTES
        && desc
            .expected_md5
            .as_ref()
            .is_none_or(|md5| md5 == &download.md5)
        && wechat_media::inspect_video_container(&download.bytes).ok() == Some("video/mp4"))
    .then_some(download.bytes)
}

pub(crate) fn prepare_send(
    clip: &[u8],
    poster: &[u8],
    seconds: u32,
    recipient: &str,
) -> Option<PreparedVideoUpload> {
    if !(1..=MAX_SECONDS).contains(&seconds)
        || clip.len() > MAX_BYTES
        || poster.is_empty()
        || poster.len() > MAX_THUMB
        || wechat_media::inspect_video_container(clip).ok() != Some("video/mp4")
    {
        return None;
    }
    let jpeg = wechat_ext_compat::still_image::inspect_still_image(poster).ok()?;
    if jpeg.content_type != "image/jpeg"
        || jpeg.width > 320
        || jpeg.height > 320
        || jpeg.frames != 1
    {
        return None;
    }
    PreparedVideoUpload::prepare(clip, poster, "video.mp4", recipient).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn copies_do_not_mix_keys_and_a_foreign_message_cannot_download() {
        let message = crate::fixture_message_kind("peer", "own",
            "<msg><videomsg playlength='8' cdnvideourl='standard-1' length='200' aeskey='01010101010101010101010101010101' cdnrawvideourl='original-2' rawlength='301' cdnrawvideoaeskey='02020202020202020202020202020202'/></msg>", 31, 100, 43);
        let decoded = wire::decode_add_message(&message, "own").unwrap();
        let (card, supported) = project(&decoded, "own");
        assert!(supported);
        assert_eq!(card["copies"][1]["byteCount"], 301);
        let original = descriptor_for(&message, "own", "peer", "31", CopyKind::Original).unwrap();
        assert_eq!(original.file_id, "original-2");
        assert_eq!(original.aes_key, vec![2; 16]);
        assert!(descriptor_for(&message, "own", "peer", "32", CopyKind::Standard).is_none());
        assert!(descriptor_for(&message, "other", "peer", "31", CopyKind::Original).is_none());
    }

    #[test]
    fn large_video_original_has_its_own_size_and_no_in_memory_fallback() {
        let card = |length| {
            crate::fixture_message_kind("peer", "own",
            &format!("<msg><videomsg cdnvideourl='standard' length='30' aeskey='01010101010101010101010101010101' cdnrawvideourl='large' rawlength='{length}' cdnrawvideoaeskey='02020202020202020202020202020202'/></msg>"), 31, 100, 43)
        };
        let raw = card(MAX_VIDEO_DOWNLOAD_BYTES);
        let msg = wire::decode_add_message(&raw, "own").unwrap();
        assert_eq!(
            project(&msg, "own").0["copies"][1]["byteCount"],
            MAX_VIDEO_DOWNLOAD_BYTES
        );
        assert!(descriptor_for(&raw, "own", "peer", "31", CopyKind::Original).is_none());
        let plan = plan_for(&raw, "own", "peer", "31", CopyKind::Original).unwrap();
        assert_eq!(plan.expected_bytes(), Some(MAX_VIDEO_DOWNLOAD_BYTES as u64));
        let mut receipt = DownloadReceipt {
            byte_length: MAX_VIDEO_DOWNLOAD_BYTES as u64,
            requested_quality: MediaQuality::Video,
            substituted_filetype: Some(4),
            picture_format: None,
            md5: "a".repeat(32),
            sha256: "b".repeat(64),
            advertised_size_matches: Some(true),
        };
        assert!(verifies(&receipt, &plan));
        receipt.substituted_filetype = Some(9);
        assert!(!verifies(&receipt, &plan));
        receipt.substituted_filetype = Some(4);
        receipt.byte_length -= 1;
        assert!(!verifies(&receipt, &plan));
        assert!(plan_for(
            &card(MAX_VIDEO_DOWNLOAD_BYTES + 1),
            "own",
            "peer",
            "31",
            CopyKind::Original
        )
        .is_none());
    }

    #[test]
    fn video_stream_only_allows_verified_server_selected_standard_representations() {
        let cutoff = MAX_CDN_TRANSFER_BYTES as u64;
        let raw = crate::fixture_message_kind("peer", "own",
            &format!("<msg><videomsg cdnvideourl='normal' length='{cutoff}' md5='{md5}' aeskey='01010101010101010101010101010101' cdnrawvideourl='original' rawlength='{large}' rawmd5='{md5}' cdnrawvideoaeskey='02020202020202020202020202020202'/></msg>",
                md5 = "a".repeat(32), large = cutoff + 1), 31, 100, 43);
        let mut normal = plan_for(&raw, "own", "peer", "31", CopyKind::Standard).unwrap();
        let mut original = plan_for(&raw, "own", "peer", "31", CopyKind::Original).unwrap();
        assert!(matches!(&normal, DownloadPlan::Cdn(desc) if cdn_route(desc).is_none()));
        assert!(matches!(&original, DownloadPlan::Cdn(desc)
            if matches!(cdn_route(desc), Some(LargeCdnRoute::VideoDownload))));
        let mut representation = DownloadReceipt {
            byte_length: 500,
            requested_quality: MediaQuality::Video,
            substituted_filetype: Some(9),
            picture_format: None,
            md5: "b".repeat(32),
            sha256: "c".repeat(64),
            advertised_size_matches: Some(false),
        };
        assert!(
            permit_standard_representation(&mut normal, CopyKind::Standard, Some(cutoff - 1))
                .is_none()
        );
        assert!(!verifies(&representation, &normal));
        assert_eq!(
            permit_standard_representation(&mut normal, CopyKind::Standard, Some(cutoff)),
            Some(cutoff)
        );
        assert!(verifies(&representation, &normal));
        assert!(permit_standard_representation(
            &mut original,
            CopyKind::Original,
            Some(cutoff + 1)
        )
        .is_none());
        assert!(!verifies(&representation, &original));
        representation.substituted_filetype = Some(3);
        assert!(!verifies(&representation, &normal));
        representation.substituted_filetype = Some(4);
        representation.byte_length = cutoff + 1;
        representation.advertised_size_matches = Some(true);
        assert!(
            !verifies(&representation, &original),
            "raw checksum remains exact"
        );
        representation.md5 = "a".repeat(32);
        assert!(verifies(&representation, &original));
    }

    #[test]
    fn video_tp_route_never_falls_back_from_bad_cdn_or_exposes_a_token() {
        let base = "<msg><videomsg length='34' tpvideourl='https://wwfile.work.weixin.qq.com/video' tpauthkey='fixture-token' aeskey='01010101010101010101010101010101'/></msg>";
        let wrap = |xml: &str| crate::fixture_message_kind("peer", "own", xml, 31, 100, 43);
        let raw = wrap(base);
        assert!(matches!(
            plan_for(&raw, "own", "peer", "31", CopyKind::Standard),
            Some(DownloadPlan::Tp(_))
        ));
        assert!(plan_for(&raw, "own", "peer", "31", CopyKind::Original).is_none());
        let card = project(&wire::decode_add_message(&raw, "own").unwrap(), "own").0;
        assert!(!card.to_string().contains("fixture-token"));
        for xml in [
            base.replace("wwfile.work.weixin.qq.com", "elsewhere.invalid"),
            base.replace("fixture-token", "invalid key"),
            base.replace("<videomsg", "<videomsg cdnvideourl='https://invalid.test/'"),
        ] {
            assert!(plan_for(&wrap(&xml), "own", "peer", "31", CopyKind::Standard).is_none());
        }
    }

    #[test]
    fn only_verified_movie_bytes_reach_playback() {
        let raw = crate::fixture_message_kind(
            "peer", "own", &format!("<msg><videomsg cdnvideourl='standard' length='{}' aeskey='01010101010101010101010101010101' md5='519b55b74820ac6cbb2b1ad3d0cf10e5'/></msg>", DEMO_CLIP.len()),
            31, 1, 43,
        );
        let desc = descriptor_for(&raw, "own", "peer", "31", CopyKind::Standard).unwrap();
        let result = |bytes: Vec<u8>, digest: &str, quality| DownloadedMedia {
            bytes,
            requested_quality: MediaQuality::Video,
            substituted_filetype: quality,
            picture_format: None,
            md5: digest.into(),
            sha256: String::new(),
            advertised_size_matches: Some(true),
        };
        let md5 = desc.expected_md5.as_deref().unwrap();
        assert_eq!(
            verified(result(DEMO_CLIP.to_vec(), md5, Some(4)), &desc).unwrap(),
            DEMO_CLIP
        );
        assert!(verified(result(DEMO_CLIP.to_vec(), md5, Some(3)), &desc).is_none());
        assert!(verified(result(DEMO_CLIP.to_vec(), "wrong", None), &desc).is_none());
        assert!(verified(result(vec![0; DEMO_CLIP.len()], md5, None), &desc).is_none());
    }

    #[test]
    fn outgoing_reuses_upstream_mp4_and_thumbnail_validation() {
        let pixels = image::RgbImage::from_pixel(64, 48, image::Rgb([50, 120, 90]));
        let mut jpeg = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut jpeg)
            .encode_image(&pixels)
            .unwrap();
        let result = prepare_send(DEMO_CLIP, &jpeg, 1, "peer").unwrap();
        assert_eq!(result.video.plaintext_bytes as usize, DEMO_CLIP.len());
        assert_eq!(result.thumbnail.width, 64);
        assert!(prepare_send(&DEMO_CLIP[..20], &jpeg, 1, "peer").is_none());
        assert!(prepare_send(DEMO_CLIP, &jpeg, 121, "peer").is_none());
    }
}
