//! Private wire format for transferring verified sticker bundles to Swift.
//! Never writes archive filenames, URLs, locators, or credentials to disk.
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    fs::File,
    io::{Read, Seek, SeekFrom, Write},
    os::unix::fs::{MetadataExt, PermissionsExt},
};
use wechat_protocol::{
    media::{DownloadedMedia, MediaDescriptor, MediaQuality},
    transport::ProtocolTransport,
};

pub(crate) const MAX_WIRE: usize = 24 * 1024 * 1024;
pub(crate) const MAX_ITEMS: usize = 500;
const MAX_HEADER: usize = 512 * 1024;
pub(crate) const MAX_EXPORT: u64 = 64 * 1024 * 1024;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Download {
    pub(crate) pack: String,
    pub(crate) operation: String,
    pub(crate) resume: bool,
}

/// Retained only by the account session. An explicit retry can fetch from
/// this received locator; it cannot reissue the activation of the same job.
pub(crate) struct Work {
    pub(crate) pack: String,
    pub(crate) locator: MediaDescriptor,
    pub(crate) ids: Vec<String>,
    pub(crate) captions: HashMap<String, String>,
    pub(crate) expires: u32,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Member<'a> {
    id: &'a str,
    original_len: usize,
    thumbnail_len: usize,
    caption: &'a str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Header<'a> {
    account: &'a str,
    pack: &'a str,
    status: &'a str,
    operation: &'a str,
    icon_len: usize,
    payload_sha256: String,
    items: Vec<Member<'a>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct CachedMember {
    id: String,
    original_len: usize,
    thumbnail_len: usize,
    caption: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct CachedHeader {
    account: String,
    pack: String,
    status: String,
    operation: String,
    icon_len: usize,
    payload_sha256: String,
    items: Vec<CachedMember>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ExportRequest {
    pub(crate) account: String,
    pub(crate) pack: String,
    pub(crate) operation: String,
    pub(crate) name: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ExportReceipt {
    pub(crate) byte_count: u64,
    pub(crate) exported: usize,
    pub(crate) total: usize,
}

/// Export from a scoped cached bundle, one image at a time. The only paths
/// inside the ZIP are generated ordinals and the shared index name.
pub(crate) fn export(
    wire: &[u8],
    request: &ExportRequest,
    file: &mut File,
    current: impl Fn() -> bool,
) -> Result<ExportReceipt> {
    let meta = file.metadata()?;
    ensure!(
        meta.is_file()
            && meta.len() == 0
            && meta.nlink() == 1
            && meta.permissions().mode() & 0o077 == 0
            && current(),
        "Invalid staging file"
    );
    ensure!(
        (9..=MAX_WIRE).contains(&wire.len())
            && wire.starts_with(b"XMP1")
            && valid_archive_product(&request.pack)
            && !request.account.is_empty()
            && request.name.len() <= 512
            && !request.name.chars().any(char::is_control),
        "Invalid sticker export"
    );
    let size = u32::from_le_bytes(wire[4..8].try_into()?) as usize;
    ensure!(
        (1..=MAX_HEADER).contains(&size) && size <= wire.len() - 8,
        "Invalid archive header"
    );
    let header: CachedHeader = serde_json::from_slice(&wire[8..8 + size])?;
    let payload = &wire[8 + size..];
    ensure!(
        header.account == request.account
            && header.pack == request.pack
            && header.operation == request.operation
            && header.status == "ready"
            && (1..=MAX_ITEMS).contains(&header.items.len())
            && header.payload_sha256 == body_hash(payload),
        "Archive identity mismatch"
    );

    let mut offset = 0usize;
    let mut take = |size: usize| -> Result<&[u8]> {
        ensure!(
            (1..=4 * 1024 * 1024).contains(&size) && size <= payload.len() - offset,
            "Invalid archive range"
        );
        let bytes = &payload[offset..offset + size];
        offset += size;
        Ok(bytes)
    };
    let _ = take(header.icon_len)?;
    let mut originals = Vec::with_capacity(header.items.len());
    let mut ids = HashSet::new();
    for item in header.items {
        let original = take(item.original_len)?;
        let _ = take(item.thumbnail_len)?;
        ensure!(
            item.caption.len() <= 320
                && !item.caption.chars().any(char::is_control)
                && ids.insert(item.id.clone())
                && format!("{:x}", md5::Md5::digest(original)) == item.id,
            "Invalid archive item"
        );
        originals.push((item, original));
    }
    ensure!(
        offset == payload.len() && current(),
        "Archive changed or export cancelled"
    );

    file.seek(SeekFrom::Start(0))?;
    let mut zip = zip::ZipWriter::new(&mut *file);
    let options =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    let mut index = wechat_media::StickerExportIndex {
        version: 1,
        pack_id: request.pack.clone(),
        name: request.name.clone(),
        items: Vec::new(),
    };
    let mut exported = 0;
    let mut payload_bytes = 0u64;
    for (slot, (item, bytes)) in originals.into_iter().enumerate() {
        ensure!(current(), "Export cancelled");
        let ordinal = (slot + 1) as u32;
        let mut entry = wechat_media::StickerExportEntry {
            id: item.id,
            ordinal,
            caption: (!item.caption.is_empty()).then_some(item.caption),
            filename: format!("{ordinal:03}.gif"),
            original_sha256: Some(body_hash(bytes)),
            sha256: None,
            transformations: Vec::new(),
            outcome: "failed".into(),
            error: Some("sticker_export_conversion_failed".into()),
        };
        // The shared converter preserves the original GIF; only recognized
        // image inputs go into its bounded decode path on mobile.
        let converted = export_gif(bytes);
        if let Ok((gif, transformations)) = converted {
            ensure!(current(), "Export cancelled");
            if gif.len() as u64 <= MAX_EXPORT - 1024 * 1024 - payload_bytes {
                zip.start_file(&entry.filename, options)?;
                zip.write_all(&gif)?;
                payload_bytes += gif.len() as u64;
                entry.sha256 = Some(body_hash(&gif));
                entry.transformations = transformations;
                entry.outcome = "available".into();
                entry.error = None;
                exported += 1;
            } else {
                entry.error = Some("sticker_export_size_limit".into());
            }
        }
        index.items.push(entry);
    }
    ensure!(exported > 0 && current(), "No GIF export available");
    let manifest = serde_json::to_vec_pretty(&index)?;
    ensure!(manifest.len() <= 768 * 1024, "Archive index exceeds budget");
    zip.start_file("index.json", options)?;
    zip.write_all(&manifest)?;
    zip.finish()?;
    file.sync_all()?;
    let byte_count = file.metadata()?.len();
    ensure!(
        (1..=MAX_EXPORT).contains(&byte_count) && current(),
        "Invalid ZIP export length"
    );

    // Check the finished artifact through the same descriptor before the
    // app can offer it to Files. Reading one member keeps memory bounded.
    file.seek(SeekFrom::Start(0))?;
    let mut saved = zip::ZipArchive::new(file)?;
    ensure!(
        saved.len() == exported + 1 && current(),
        "Invalid ZIP export entries"
    );
    let mut actual = Vec::new();
    saved
        .by_name("index.json")?
        .take(manifest.len() as u64 + 1)
        .read_to_end(&mut actual)?;
    ensure!(actual == manifest, "Archive manifest changed");
    for entry in index
        .items
        .iter()
        .filter(|entry| entry.outcome == "available")
    {
        ensure!(current(), "Export cancelled");
        let mut member = saved.by_name(&entry.filename)?;
        ensure!(
            member.size() <= 4 * 1024 * 1024,
            "Export member exceeds budget"
        );
        actual.clear();
        member.read_to_end(&mut actual)?;
        ensure!(
            entry.sha256.as_deref() == Some(body_hash(&actual).as_str()),
            "Export checksum mismatch"
        );
    }
    ensure!(current(), "Export cancelled");
    Ok(ExportReceipt {
        byte_count,
        exported,
        total: index.items.len(),
    })
}

fn export_gif(bytes: &[u8]) -> Result<(Vec<u8>, Vec<String>)> {
    let image = image::ImageReader::new(std::io::Cursor::new(bytes)).with_guessed_format()?;
    if image.format() != Some(image::ImageFormat::Gif) {
        let (w, h) = image.into_dimensions()?;
        ensure!(
            (1..=1024).contains(&w) && (1..=1024).contains(&h),
            "Unsupported export dimensions"
        );
    }
    let (gif, transformations) = wechat_media::sticker_export_gif(bytes)?;
    ensure!(
        (1..=4 * 1024 * 1024).contains(&gif.len()),
        "GIF exceeds export budget"
    );
    Ok((gif, transformations))
}

fn body_hash(body: &[u8]) -> String {
    format!("{:x}", Sha256::digest(body))
}

pub(crate) fn valid_archive_product(pack: &str) -> bool {
    !pack.is_empty()
        && pack.len() <= 1022
        && pack.trim() == pack
        && !pack.contains(['/', '\\'])
        && !matches!(pack, "." | "..")
        && !pack.chars().any(char::is_control)
}

pub(crate) fn status(account: &str, pack: &str, operation: &str, status: &str) -> Result<Vec<u8>> {
    encode(
        &Header {
            account,
            pack,
            status,
            operation,
            icon_len: 0,
            payload_sha256: body_hash(b""),
            items: vec![],
        },
        &[],
    )
}

fn encode(header: &Header<'_>, body: &[u8]) -> Result<Vec<u8>> {
    let head = serde_json::to_vec(header)?;
    ensure!(
        head.len() <= MAX_HEADER && 8 + head.len() + body.len() <= MAX_WIRE,
        "Pack exceeds mobile cache budget"
    );
    let mut wire = Vec::with_capacity(8 + head.len() + body.len());
    wire.extend_from_slice(b"XMP1");
    wire.extend_from_slice(&(head.len() as u32).to_le_bytes());
    wire.extend_from_slice(&head);
    wire.extend_from_slice(body);
    Ok(wire)
}

/// Reuse the shared archive validator for containment, member kind, CRC, exact
/// ordinals, pair completeness and original identities before materializing.
pub(crate) fn verified_bundle(
    bytes: &[u8],
    account: &str,
    pack: &str,
    operation: &str,
    ids: &[String],
    captions: &HashMap<String, String>,
) -> Result<Vec<u8>> {
    ensure!(
        valid_archive_product(pack) && (1..=MAX_ITEMS).contains(&ids.len()),
        "Invalid archive product"
    );
    let archive = wechat_media::decode_sticker_archive(bytes, pack, ids)?;
    let size = archive.items.iter().fold(archive.icon.len(), |n, item| {
        n + item.original.len() + item.thumbnail.len()
    });
    ensure!(
        size <= MAX_WIRE - MAX_HEADER - 8,
        "Pack exceeds mobile cache budget"
    );
    let mut payload = Vec::with_capacity(size);
    payload.extend_from_slice(&archive.icon);
    let items = archive
        .items
        .iter()
        .map(|item| {
            payload.extend_from_slice(&item.original);
            payload.extend_from_slice(&item.thumbnail);
            Member {
                id: &item.id,
                original_len: item.original.len(),
                thumbnail_len: item.thumbnail.len(),
                caption: captions.get(&item.id).map_or("", String::as_str),
            }
        })
        .collect();
    encode(
        &Header {
            account,
            pack,
            status: "ready",
            operation,
            icon_len: archive.icon.len(),
            payload_sha256: body_hash(&payload),
            items,
        },
        &payload,
    )
}

fn storage_receipt(media: &DownloadedMedia, expected: u64) -> bool {
    media.requested_quality == MediaQuality::File
        && media.substituted_filetype.is_none_or(|kind| kind == 5)
        && media.advertised_size_matches == Some(true)
        && media.bytes.len() as u64 == expected
}

pub(crate) async fn download(
    work: &Work,
    cfg: wechat_protocol::media::CdnConfig,
    transport: &ProtocolTransport,
    scope: Option<crate::native_transport::CdnFence>,
    current: &impl Fn() -> bool,
) -> Result<Vec<u8>> {
    let expected = work
        .locator
        .expected_bytes
        .ok_or_else(|| anyhow::anyhow!("No expected package size"))?;
    ensure!(
        expected > 0 && expected <= 16 * 1024 * 1024 && current(),
        "Invalid or revoked pack transfer"
    );
    let cdn = crate::native_transport::bind_cdn(cfg, std::time::Duration::from_secs(25), transport, scope)?;
    let result = cdn
        .download_storage_with_progress_async(
            &work.locator,
            &format!("2_{}", work.pack),
            cdn.http.as_ref(),
            &*transport.clock,
            |bytes, total| {
                ensure!(
                    current() && bytes <= expected + 16 && total.is_none_or(|t| t <= expected + 16),
                    "Pack transfer revoked or oversized"
                );
                Ok(())
            },
        )
        .await?;
    ensure!(
        current() && storage_receipt(&result, expected),
        "Pack transfer did not verify"
    );
    Ok(result.bytes)
}

#[cfg(test)]
pub(crate) const SAMPLE: &[u8] = include_bytes!(
    "../../../native-client-rust/crates/wechat-media/tests/fixtures/sticker-pack.zip"
);

#[cfg(test)]
mod tests {
    use super::*;
    const OP: &str = "550e8400-e29b-41d4-a716-446655440007";
    fn ids() -> Vec<String> {
        [
            "2c5f182a5005cfdeec4bd4071fad0e39",
            "3cba29f7d86c1245ca196c29923a28eb",
        ]
        .into_iter()
        .map(str::to_owned)
        .collect()
    }
    #[test]
    fn verified_archive_carries_only_scoped_assets() {
        let ids = ids();
        let known = HashMap::from([(ids[0].clone(), "测试表情".into())]);
        let wire =
            verified_bundle(SAMPLE, "demo_account", "pack.fixture", OP, &ids, &known).unwrap();
        let length = u32::from_le_bytes(wire[4..8].try_into().unwrap()) as usize;
        let head: serde_json::Value = serde_json::from_slice(&wire[8..8 + length]).unwrap();
        assert_eq!(head["account"], "demo_account");
        assert_eq!(head["pack"], "pack.fixture");
        assert_eq!(head["operation"], OP);
        assert_eq!(head["items"][0]["caption"], "测试表情");
        assert_eq!(head["items"][1]["id"], ids[1]);
        assert_eq!(head["payloadSha256"], body_hash(&wire[(8 + length)..]));
        assert!(head.get("locator").is_none());
        assert!(verified_bundle(SAMPLE, "a", "../escape", OP, &ids, &known).is_err());
        assert!(verified_bundle(SAMPLE, "a", "wrong", OP, &ids, &known).is_err());
        assert!(verified_bundle(
            &SAMPLE[..SAMPLE.len() - 8],
            "a",
            "pack.fixture",
            OP,
            &ids,
            &known
        )
        .is_err());
        let mut reversed = ids;
        reversed.reverse();
        assert!(verified_bundle(SAMPLE, "a", "pack.fixture", OP, &reversed, &known).is_err());
    }

    #[test]
    fn storage_receipt_must_be_exact_and_unswapped() {
        let expected = SAMPLE.len() as u64;
        let mut receipt = DownloadedMedia {
            bytes: SAMPLE.to_vec(),
            requested_quality: MediaQuality::File,
            substituted_filetype: None,
            picture_format: None,
            md5: String::new(),
            sha256: String::new(),
            advertised_size_matches: Some(true),
        };
        assert!(storage_receipt(&receipt, expected));
        assert!(!storage_receipt(&receipt, expected + 1));
        receipt.substituted_filetype = Some(3);
        assert!(!storage_receipt(&receipt, expected));
    }

    #[test]
    fn ios_pack_export_preserves_gif_and_sanitizes_partial_index() {
        use std::{
            fs::OpenOptions,
            os::unix::fs::OpenOptionsExt,
            time::{SystemTime, UNIX_EPOCH},
        };
        let path = std::env::temp_dir().join(format!(
            "xiaomei-export-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mut file = OpenOptions::new()
            .write(true)
            .read(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
            .unwrap();
        std::fs::remove_file(&path).unwrap();
        // The production descriptor must stay linked so Files can copy it.
        assert!(export(
            b"",
            &ExportRequest {
                account: "a".into(),
                pack: "pack.fixture".into(),
                operation: OP.into(),
                name: "Fixture".into()
            },
            &mut file,
            || true
        )
        .is_err());
        drop(file);
        let mut file = OpenOptions::new()
            .write(true)
            .read(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
            .unwrap();
        let gif = crate::stickers::builtin(0).unwrap();
        let bad = b"not an image";
        let a = format!("{:x}", md5::Md5::digest(gif));
        let b = format!("{:x}", md5::Md5::digest(bad));
        let payload = [&[1u8][..], gif, &[1], bad, &[1]].concat();
        let wire = encode(
            &Header {
                account: "a",
                pack: "pack.fixture",
                status: "ready",
                operation: OP,
                icon_len: 1,
                payload_sha256: body_hash(&payload),
                items: vec![
                    Member {
                        id: &a,
                        original_len: gif.len(),
                        thumbnail_len: 1,
                        caption: "头号\"表情\"",
                    },
                    Member {
                        id: &b,
                        original_len: bad.len(),
                        thumbnail_len: 1,
                        caption: "",
                    },
                ],
            },
            &payload,
        )
        .unwrap();
        let mut request = ExportRequest {
            account: "other".into(),
            pack: "pack.fixture".into(),
            operation: OP.into(),
            name: "Fixture".into(),
        };
        assert!(export(&wire, &request, &mut file, || true).is_err());
        assert_eq!(file.metadata().unwrap().len(), 0);
        request.account = "a".into();
        assert!(export(&wire, &request, &mut file, || false).is_err());
        let receipt = export(&wire, &request, &mut file, || true).unwrap();
        assert_eq!((receipt.exported, receipt.total), (1, 2));
        assert_eq!(file.metadata().unwrap().len(), receipt.byte_count);
        assert!(export(&wire, &request, &mut file, || true).is_err());
        file.seek(SeekFrom::Start(0)).unwrap();
        let mut zip = zip::ZipArchive::new(file).unwrap();
        let mut data = Vec::new();
        zip.by_name("001.gif")
            .unwrap()
            .read_to_end(&mut data)
            .unwrap();
        assert_eq!(data, gif);
        assert!(zip.by_name("002.gif").is_err());
        let index: wechat_media::StickerExportIndex =
            serde_json::from_reader(zip.by_name("index.json").unwrap()).unwrap();
        assert_eq!(index.items[0].caption.as_deref(), Some("头号\"表情\""));
        assert!(index.items[0].transformations.is_empty());
        assert_eq!(index.items[1].outcome, "failed");
        std::fs::remove_file(&path).unwrap();
    }

    #[test]
    fn ios_pack_export_converts_supported_stills_with_the_shared_codec() {
        use std::io::Cursor;
        let image = image::DynamicImage::new_rgba8(8, 12);
        let mut png = Cursor::new(Vec::new());
        image.write_to(&mut png, image::ImageFormat::Png).unwrap();
        let (gif, transformations) = export_gif(png.get_ref()).unwrap();
        let info = wechat_media::inspect_image(&gif).unwrap();
        assert_eq!(
            (info.content_type.as_str(), info.width, info.height),
            ("image/gif", 8, 12)
        );
        assert!(!transformations.is_empty());
        let (again, conversions) = export_gif(&gif).unwrap();
        assert_eq!(again, gif);
        assert!(conversions.is_empty());
    }
}
