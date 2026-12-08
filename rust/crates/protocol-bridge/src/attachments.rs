//! Received file cards on mobile. A card advertises metadata only.
//! Download material is always recovered from the stored AddMsg.
use base64::{engine::general_purpose::STANDARD, Engine};
use roxmltree::{Document, Node, ParsingOptions};
use serde_json::{json, Value};
use wechat_protocol::{
    media::{
        validate_tp_auth_key, validate_tp_media_url, DownloadReceipt, DownloadedMedia,
        MediaDescriptor, MediaQuality, TpMediaDescriptor, MAX_CDN_TRANSFER_BYTES,
        MAX_LARGE_FILE_BYTES,
    },
    wire::{self, AddMessage},
};

pub(crate) const MAX_PACKET: usize = 24 * 1024;
pub(crate) const MAX_BYTES: usize = 16 * 1024 * 1024;

pub(crate) fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name == name.trim()
        && name.len() <= 255
        && !matches!(name, "." | "..")
        && !name.contains(['/', '\\', ':'])
        && !name.chars().any(|c| {
            c.is_control()
                || matches!(c, '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
}

fn child<'a, 'i>(parent: Node<'a, 'i>, name: &str) -> Option<Node<'a, 'i>> {
    let mut matching = parent.children().filter(|n| n.has_tag_name(name));
    let first = matching.next()?;
    matching.next().is_none().then_some(first)
}

fn field<'a, 'i>(parent: Node<'a, 'i>, name: &str) -> Option<&'a str> {
    let node = child(parent, name)?;
    let mut fields = node.children();
    let field = fields.next()?;
    let text = field.text()?.trim();
    (!text.is_empty() && field.is_text() && fields.next().is_none()).then_some(text)
}

struct Offer {
    name: String,
    bytes: Option<u64>,
    download: Option<DownloadPlan>,
}

pub(crate) enum DownloadPlan {
    Cdn(MediaDescriptor),
    Tp(TpMediaDescriptor),
}

impl DownloadPlan {
    pub(crate) fn expected_bytes(&self) -> Option<u64> {
        match self {
            Self::Cdn(desc) => desc.expected_bytes,
            Self::Tp(desc) => desc.expected_bytes,
        }
    }

    pub(crate) fn verifies(&self, receipt: &DownloadReceipt) -> bool {
        match self {
            Self::Cdn(desc) => verified_receipt(receipt, desc),
            Self::Tp(desc) => {
                receipt.substituted_filetype.is_none()
                    && verified_file_receipt(
                        receipt,
                        desc.quality,
                        desc.expected_bytes,
                        desc.expected_md5.as_deref(),
                    )
            }
        }
    }
}

fn offer(message: &AddMessage, account: &str) -> Option<Offer> {
    if message.message_type != 49 || (message.from != account && message.to != account) {
        return None;
    }
    let raw = message.content_text.as_deref()?;
    if raw.len() > MAX_PACKET {
        return None;
    }
    let xml = if let Some(sender) = crate::message_projection::group_sender(message, account) {
        raw.strip_prefix(sender)
            .and_then(|s| s.strip_prefix(":\n"))
            .unwrap_or(raw)
    } else {
        raw
    };
    let doc = Document::parse_with_options(
        xml,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 256,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    let app = if root.has_tag_name("msg") {
        child(root, "appmsg")?
    } else {
        return None;
    };
    if !matches!(field(app, "type")?, "6" | "130") {
        return None;
    }
    let name = field(app, "title")
        .filter(|s| valid_name(s))
        .unwrap_or("文件")
        .to_owned();
    let metadata = child(app, "appattach");
    let bytes = metadata
        .and_then(|node| field(node, "totallen"))
        .and_then(|n| n.parse::<u64>().ok())
        .filter(|n| *n > 0);
    let download = metadata
        .and_then(|node| download_plan(app, node, bytes?))
        .filter(|_| message.raw.len() <= MAX_PACKET);
    Some(Offer {
        name,
        bytes,
        download,
    })
}

// Distinguish an absent/empty alternate from a malformed or ambiguous field.
fn alternate<'a>(metadata: Node<'a, '_>, name: &str) -> Option<Option<&'a str>> {
    let mut matching = metadata.children().filter(|n| n.has_tag_name(name));
    let Some(node) = matching.next() else {
        return Some(None);
    };
    if matching.next().is_some() {
        return None;
    }
    let mut children = node.children();
    match children.next() {
        None => Some(None),
        Some(n) if n.is_text() && children.next().is_none() => {
            let value = n.text()?.trim();
            Some((!value.is_empty()).then_some(value))
        }
        _ => None,
    }
}

fn download_plan(app: Node<'_, '_>, metadata: Node<'_, '_>, bytes: u64) -> Option<DownloadPlan> {
    if bytes > MAX_LARGE_FILE_BYTES as u64
        || metadata
            .children()
            .filter(|n| n.has_tag_name("encryver"))
            .count()
            > 1
    {
        return None;
    }
    if child(metadata, "encryver").is_some()
        && !matches!(field(metadata, "encryver"), Some("0" | "1"))
    {
        return None;
    }
    let secret = field(metadata, "aeskey")?;
    if secret.len() != 32 || !secret.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let key = (0..32)
        .step_by(2)
        .map(|i| u8::from_str_radix(&secret[i..i + 2], 16).ok())
        .collect::<Option<Vec<u8>>>()?;
    let md5 = field(app, "md5")?;
    if md5.len() != 32 || !md5.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let expires_at = match alternate(metadata, "expiretime")? {
        Some(value) => Some(value.parse::<u64>().ok()?),
        None if child(metadata, "expiretime").is_some() => return None,
        None => None,
    }
    .filter(|&n| n != 0);
    let quality = if bytes > MAX_CDN_TRANSFER_BYTES as u64 {
        MediaQuality::LargeFile
    } else {
        MediaQuality::File
    };
    if let Some(id) = alternate(metadata, "cdnattachurl")? {
        if id.len() > 8192
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-+=.".contains(&b))
        {
            return None;
        }
        Some(DownloadPlan::Cdn(MediaDescriptor {
            file_id: id.into(),
            aes_key: key,
            quality,
            expected_bytes: Some(bytes),
            expected_md5: Some(md5.to_ascii_lowercase()),
            strict_size: true,
            expires_at,
        }))
    } else {
        let url = field(metadata, "tpurl")?;
        let auth = field(metadata, "tpauthkey")?;
        validate_tp_media_url(url).ok()?;
        validate_tp_auth_key(auth).ok()?;
        Some(DownloadPlan::Tp(TpMediaDescriptor {
            url: url.into(),
            auth_key: auth.into(),
            aes_key: key,
            quality,
            expected_bytes: Some(bytes),
            expected_md5: Some(md5.to_ascii_lowercase()),
            strict_size: true,
            expires_at,
        }))
    }
}

/// Metadata only for unsupported file routes/lengths; the caller defers their
/// original commands so a later release can add routes without losing them.
pub(crate) fn project(message: &AddMessage, account: &str) -> Option<(Value, bool)> {
    let offer = offer(message, account)?;
    let supported = offer.download.is_some();
    Some((
        json!({
            "name": offer.name,
            "byteCount": offer.bytes,
            "protectedPacket": supported.then(|| STANDARD.encode(&message.raw))
        }),
        supported,
    ))
}

pub(crate) fn overwrite_new_msg_id(message: &AddMessage, account: &str) -> Option<String> {
    if message.message_type != 49 || (message.from != account && message.to != account) {
        return None;
    }
    let raw = message.content_text.as_deref()?;
    if raw.len() > MAX_PACKET {
        return None;
    }
    let xml = if let Some(sender) = crate::message_projection::group_sender(message, account) {
        raw.strip_prefix(sender)
            .and_then(|s| s.strip_prefix(":\n"))
            .unwrap_or(raw)
    } else {
        raw
    };
    let doc = Document::parse_with_options(
        xml,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 256,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    let app = if root.has_tag_name("msg") {
        child(root, "appmsg")?
    } else {
        return None;
    };
    let subtype = field(app, "type")?.trim().parse::<i32>().ok()?;
    if !wechat_ext_compat::upload_reconcile::is_upload_file(subtype) {
        return None;
    }
    wechat_ext_compat::upload_reconcile::overwritten_notice_id(app)
}

pub(crate) fn project_upload_notice(message: &AddMessage, account: &str) -> Option<Value> {
    if message.message_type != 49 || (message.from != account && message.to != account) {
        return None;
    }
    let raw = message.content_text.as_deref()?;
    if raw.len() > MAX_PACKET {
        return None;
    }
    let xml = if let Some(sender) = crate::message_projection::group_sender(message, account) {
        raw.strip_prefix(sender)
            .and_then(|s| s.strip_prefix(":\n"))
            .unwrap_or(raw)
    } else {
        raw
    };
    let doc = Document::parse_with_options(
        xml,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 256,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    let app = if root.has_tag_name("msg") {
        child(root, "appmsg")?
    } else {
        return None;
    };
    let subtype = field(app, "type")?.trim().parse::<i32>().ok()?;
    if !wechat_ext_compat::upload_reconcile::is_upload_notice(subtype) {
        return None;
    }
    let name = field(app, "title")
        .filter(|s| valid_name(s))
        .unwrap_or("文件")
        .to_owned();
    let bytes = child(app, "appattach")
        .and_then(|node| field(node, "totallen"))
        .and_then(|n| n.parse::<u64>().ok())
        .filter(|n| *n > 0);
    Some(json!({
        "name": name,
        "byteCount": bytes,
        "uploading": true,
        "protectedPacket": Value::Null,
    }))
}

pub(crate) fn descriptor_for(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
) -> Option<MediaDescriptor> {
    match plan_for(packet, account, thread, id)? {
        DownloadPlan::Cdn(desc) => Some(desc),
        DownloadPlan::Tp(_) => None,
    }
}

pub(crate) fn plan_for(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
) -> Option<DownloadPlan> {
    if packet.len() > MAX_PACKET || packet.is_empty() {
        return None;
    }
    let msg = wire::decode_add_message(packet, account).ok()?;
    if msg.peer != thread || msg.server_message_id.as_deref() != Some(id) {
        return None;
    }
    offer(&msg, account)?.download
}

pub(crate) fn verified_receipt(receipt: &DownloadReceipt, desc: &MediaDescriptor) -> bool {
    receipt
        .substituted_filetype
        .is_none_or(|kind| kind == desc.quality.filetype())
        && verified_file_receipt(
            receipt,
            desc.quality,
            desc.expected_bytes,
            desc.expected_md5.as_deref(),
        )
}

fn verified_file_receipt(
    receipt: &DownloadReceipt,
    quality: MediaQuality,
    bytes: Option<u64>,
    md5: Option<&str>,
) -> bool {
    receipt.requested_quality == quality
        && matches!(quality, MediaQuality::File | MediaQuality::LargeFile)
        && receipt.advertised_size_matches == Some(true)
        && Some(receipt.byte_length) == bytes
        && (1..=MAX_LARGE_FILE_BYTES as u64).contains(&receipt.byte_length)
        && md5 == Some(receipt.md5.as_str())
        && receipt.sha256.len() == 64
        && receipt
            .sha256
            .bytes()
            .all(|n| n.is_ascii_hexdigit() && !n.is_ascii_uppercase())
}

pub(crate) fn verified(download: DownloadedMedia, desc: &MediaDescriptor) -> Option<Vec<u8>> {
    (download.requested_quality == MediaQuality::File
        && download
            .substituted_filetype
            .is_none_or(|n| n == MediaQuality::File.filetype())
        && download.advertised_size_matches == Some(true)
        && Some(download.bytes.len() as u64) == desc.expected_bytes
        && !download.bytes.is_empty()
        && download.bytes.len() <= MAX_BYTES
        && desc.expected_md5.as_deref() == Some(&download.md5))
    .then_some(download.bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn xml(id: &str, size: u64) -> String {
        format!("<msg><appmsg><title>记录.pdf</title><type>6</type><md5>0123456789abcdef0123456789abcdef</md5><appattach><totallen>{size}</totallen><cdnattachurl>{id}</cdnattachurl><aeskey>000102030405060708090a0b0c0d0e0f</aeskey><encryver>1</encryver></appattach></appmsg></msg>")
    }

    #[test]
    fn enterprise_attachment_only_selects_the_verified_alternate_if_cdn_is_absent() {
        let text = xml("", MAX_CDN_TRANSFER_BYTES as u64 + 1).replace(
            "<cdnattachurl></cdnattachurl>",
            "<cdnattachurl/><tpurl>https://wwfile.work.weixin.qq.com/file?opaque=fixture</tpurl><tpauthkey>fixture-token</tpauthkey>",
        );
        let packet = |value: &str| crate::fixture_message_kind("peer", "self", value, 31, 100, 49);
        let raw = packet(&text);
        let (card, ready) =
            project(&wire::decode_add_message(&raw, "self").unwrap(), "self").unwrap();
        assert!(ready && card["protectedPacket"].is_string());
        assert_eq!(card["name"], "记录.pdf");
        assert!(!card.to_string().contains("fixture-token"));
        let Some(DownloadPlan::Tp(desc)) = plan_for(&raw, "self", "peer", "31") else {
            panic!("missing enterprise download");
        };
        assert_eq!(desc.quality, MediaQuality::LargeFile);
        assert!(descriptor_for(&raw, "self", "peer", "31").is_none());
        assert!(plan_for(&raw, "other", "peer", "31").is_none());
        assert!(plan_for(&raw, "self", "other", "31").is_none());
        assert!(plan_for(&raw, "self", "peer", "32").is_none());

        let cdn = packet(&text.replace("<cdnattachurl/>", "<cdnattachurl>cdn_id</cdnattachurl>"));
        assert_eq!(
            descriptor_for(&cdn, "self", "peer", "31").unwrap().file_id,
            "cdn_id"
        );
        for (from, to) in [
            ("https://", "http://"),
            (
                "wwfile.work.weixin.qq.com",
                "wwfile.work.weixin.qq.com.example.invalid",
            ),
            ("qq.com/file", "qq.com:8443/file"),
            ("?opaque=fixture", "#fragment"),
            ("fixture-token", "invalid header"),
            ("fixture-token", ""),
            (
                "<cdnattachurl/>",
                "<cdnattachurl>https://example.invalid</cdnattachurl>",
            ),
            ("<cdnattachurl/>", "<cdnattachurl/><cdnattachurl/>"),
            ("<cdnattachurl/>", "<cdnattachurl><other/></cdnattachurl>"),
            ("<encryver>1</encryver>", "<encryver>2</encryver>"),
            ("0123456789abcdef0123456789abcdef", "short"),
            (
                "</appattach>",
                "<expiretime>1</expiretime><expiretime>2</expiretime></appattach>",
            ),
        ] {
            let rejected = packet(&text.replace(from, to));
            let (card, supported) = project(
                &wire::decode_add_message(&rejected, "self").unwrap(),
                "self",
            )
            .unwrap();
            assert!(
                !supported && card["protectedPacket"].is_null(),
                "{from} to {to}"
            );
            assert!(plan_for(&rejected, "self", "peer", "31").is_none());
        }
    }

    #[test]
    fn plain_files_bind_to_one_account_thread_and_message() {
        let raw = crate::fixture_message_kind("peer", "self", &xml("file-id", 4), 31, 100, 49);
        let decoded = wire::decode_add_message(&raw, "self").unwrap();
        let (card, ready) = project(&decoded, "self").unwrap();
        assert!(ready);
        assert_eq!(card["name"], "记录.pdf");
        assert_eq!(card["byteCount"], 4);
        let desc = descriptor_for(&raw, "self", "peer", "31").unwrap();
        assert_eq!(desc.file_id, "file-id");
        assert!(descriptor_for(&raw, "other", "peer", "31").is_none());
        assert!(descriptor_for(&raw, "self", "elsewhere", "31").is_none());
        assert!(descriptor_for(&raw, "self", "peer", "32").is_none());
        let payload = |md5: &str, kind| DownloadedMedia {
            bytes: b"test".to_vec(),
            requested_quality: MediaQuality::File,
            substituted_filetype: kind,
            picture_format: None,
            md5: md5.into(),
            sha256: "".into(),
            advertised_size_matches: Some(true),
        };
        let md5 = desc.expected_md5.as_deref().unwrap();
        assert_eq!(verified(payload(md5, Some(5)), &desc).unwrap(), b"test");
        assert!(verified(payload(md5, Some(7)), &desc).is_none());
        assert!(verified(payload("altered", Some(5)), &desc).is_none());
    }

    #[test]
    fn large_attachment_uses_upstream_boundary_and_requires_a_complete_receipt() {
        for (size, quality) in [
            (MAX_BYTES as u64 + 1, MediaQuality::File),
            (MAX_CDN_TRANSFER_BYTES as u64, MediaQuality::File),
            (MAX_CDN_TRANSFER_BYTES as u64 + 1, MediaQuality::LargeFile),
            (MAX_LARGE_FILE_BYTES as u64, MediaQuality::LargeFile),
        ] {
            let raw =
                crate::fixture_message_kind("peer", "self", &xml("file-id", size), 31, 100, 49);
            let desc = descriptor_for(&raw, "self", "peer", "31").unwrap();
            assert_eq!(desc.quality, quality);
            let (card, ready) =
                project(&wire::decode_add_message(&raw, "self").unwrap(), "self").unwrap();
            assert!(ready && card["protectedPacket"].is_string());
            assert_eq!(card["byteCount"], size);
            let mut receipt = DownloadReceipt {
                byte_length: size,
                requested_quality: quality,
                substituted_filetype: Some(quality.filetype()),
                picture_format: None,
                md5: desc.expected_md5.clone().unwrap(),
                sha256: "a".repeat(64),
                advertised_size_matches: Some(true),
            };
            assert!(verified_receipt(&receipt, &desc));
            receipt.byte_length -= 1;
            assert!(!verified_receipt(&receipt, &desc));
            receipt.byte_length += 1;
            receipt.md5.clear();
            assert!(!verified_receipt(&receipt, &desc));
        }
    }

    #[test]
    fn unsupported_file_cards_never_advertise_an_arbitrary_url_or_large_download() {
        for (id, size) in [
            ("https://example.invalid/file", 4),
            ("opaque", MAX_LARGE_FILE_BYTES as u64 + 1),
        ] {
            let raw = crate::fixture_message_kind("peer", "self", &xml(id, size), 31, 100, 49);
            let decoded = wire::decode_add_message(&raw, "self").unwrap();
            let (card, ready) = project(&decoded, "self").unwrap();
            assert!(!ready);
            assert!(card["protectedPacket"].is_null());
        }
        assert!(!valid_name("../example"));
        assert!(!valid_name("unsafe\u{202e}.file"));
        assert!(valid_name("读书笔记.pdf"));
    }
}
