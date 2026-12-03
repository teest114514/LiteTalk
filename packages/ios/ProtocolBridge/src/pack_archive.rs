//! Private wire format for transferring verified sticker bundles to Swift.
//! Never writes archive filenames, URLs, locators, or credentials to disk.
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use wechat_protocol::{
    media::{DownloadedMedia, MediaDescriptor, MediaQuality},
    transport::ProtocolTransport,
};

pub(crate) const MAX_WIRE: usize = 24 * 1024 * 1024;
pub(crate) const MAX_ITEMS: usize = 500;
const MAX_HEADER: usize = 512 * 1024;
pub(crate) const MAX_PAYLOAD: usize = MAX_WIRE - MAX_HEADER - 8;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Download {
    pub(crate) pack: String,
    pub(crate) operation: String,
    pub(crate) resume: bool,
    #[serde(default)]
    pub(crate) restore_only: bool,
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

pub(crate) struct RestoredItem {
    pub(crate) id: String,
    pub(crate) original: Vec<u8>,
    pub(crate) thumbnail: Vec<u8>,
}

type VerifiedItem<'a> = (&'a str, &'a [u8], &'a [u8]);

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
    let verified = archive
        .items
        .iter()
        .map(|item| {
            (
                item.id.as_str(),
                item.original.as_slice(),
                item.thumbnail.as_slice(),
            )
        })
        .collect::<Vec<_>>();
    encode_verified_items(account, pack, operation, &archive.icon, &verified, captions)
}

/// Package items already verified as originals from a current pack detail.
/// The first local thumbnail is also the icon; no unverified cover is fetched.
pub(crate) fn restored_bundle(
    account: &str,
    pack: &str,
    operation: &str,
    items: &[RestoredItem],
    captions: &HashMap<String, String>,
) -> Result<Vec<u8>> {
    let icon = items
        .first()
        .map_or(&[][..], |item| item.thumbnail.as_slice());
    let verified = items
        .iter()
        .map(|item| {
            (
                item.id.as_str(),
                item.original.as_slice(),
                item.thumbnail.as_slice(),
            )
        })
        .collect::<Vec<_>>();
    encode_verified_items(account, pack, operation, icon, &verified, captions)
}

fn encode_verified_items(
    account: &str,
    pack: &str,
    operation: &str,
    icon: &[u8],
    verified: &[VerifiedItem<'_>],
    captions: &HashMap<String, String>,
) -> Result<Vec<u8>> {
    ensure!(
        valid_archive_product(pack)
            && !icon.is_empty()
            && (1..=MAX_ITEMS).contains(&verified.len()),
        "Invalid archive product"
    );
    let size = verified
        .iter()
        .fold(icon.len(), |n, (_, original, thumbnail)| {
            n + original.len() + thumbnail.len()
        });
    ensure!(size <= MAX_PAYLOAD, "Pack exceeds mobile cache budget");
    let mut payload = Vec::with_capacity(size);
    payload.extend_from_slice(icon);
    let items = verified
        .iter()
        .map(|&(id, original, thumbnail)| {
            payload.extend_from_slice(original);
            payload.extend_from_slice(thumbnail);
            Member {
                id,
                original_len: original.len(),
                thumbnail_len: thumbnail.len(),
                caption: captions.get(id).map_or("", String::as_str),
            }
        })
        .collect();
    encode(
        &Header {
            account,
            pack,
            status: "ready",
            operation,
            icon_len: icon.len(),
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
    let cdn = crate::native_transport::bind_cdn(
        cfg,
        std::time::Duration::from_secs(25),
        transport,
        scope,
    )?;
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
}
