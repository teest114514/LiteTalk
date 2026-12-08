//! Verified data portion of a small Favorites Storage packet.
//! There is intentionally no transport or route selection here: the caller
//! must use the separately admitted account policy and connection headers.
use super::{FavoriteSafeRoute, MixedNoteDocument, NoteDocumentUpload, TextNoteDocument};
use crate::crypto_helpers as crypto;
use anyhow::{ensure, Result};
use wechat_ext_moments::{SnsCdnRsaPublicKey, SnsCdnUploadKey};
use wechat_protocol::media::{unpack_cdn, CdnFields};
use zeroize::Zeroizing;

// Conservative local budget for a single document packet. This is not a
// claim about the CDN's configured packet/block size for any account.
const MAX_PLAINTEXT: usize = 32 * 1024 - 16;
pub(super) const MAX_MIXED_BODY_PLAINTEXT: usize = 128 * 1024 - 16;
const MAX_REPLY: usize = 64 * 1024;

// The safe ordinary-size variant does not put the file key, or an RSA
// wrapping of it, on the packet header. Retain the key for the note XML.
enum FileProtection {
    Ordinary(SnsCdnUploadKey),
    Safe {
        key: Zeroizing<[u8; 16]>,
        version: u32,
    },
}

impl FileProtection {
    fn key_bytes(&self) -> &[u8; 16] {
        match self {
            Self::Ordinary(value) => value.key_bytes(),
            Self::Safe { key, .. } => key,
        }
    }
}

/// Encrypted data for a one-packet Favorites note document.
/// Preparing it never selects a route, uploads data or creates a note.
pub struct FavoriteStorageDocumentPacket {
    data: StoragePacketData,
    protection: FileProtection,
}

struct StoragePacketData {
    sequence: u32,
    length: u32,
    digest: [u8; 16],
    sha256: [u8; 32],
    encrypted: Zeroizing<Vec<u8>>,
}

impl FavoriteStorageDocumentPacket {
    /// Prepare one document with a fresh binary key, wrapped by the ordinary
    /// version-1 upload public key. This is not a fallback for a safe or
    /// extension-configured route.
    pub fn prepare(document: &TextNoteDocument, sequence: u32) -> Result<Self> {
        Self::prepare_bytes(document.html(), sequence, None)
    }

    /// Prepare the separately stored HTML body of a mixed note. This does
    /// not prepare or acknowledge any of its media references.
    pub fn prepare_mixed(document: &MixedNoteDocument, sequence: u32) -> Result<Self> {
        Self::prepare_bytes(document.html(), sequence, None)
    }

    /// Prepare the data portion for the safe packet variant. Does not send
    /// a request or choose between candidate CDN configurations.
    pub fn prepare_safe_document(
        document: &TextNoteDocument,
        sequence: u32,
        route: &FavoriteSafeRoute,
    ) -> Result<Self> {
        ensure!(
            route.filetype() == 10001,
            "Favorite document requires the document storage route"
        );
        Self::prepare_bytes(document.html(), sequence, Some(route.config().version))
    }

    /// Prepare a mixed note's separate body using the safe packet variant.
    /// Media and thumbnail receipts are still required for the cloud item.
    pub fn prepare_safe_mixed(
        document: &MixedNoteDocument,
        sequence: u32,
        route: &FavoriteSafeRoute,
    ) -> Result<Self> {
        ensure!(
            route.filetype() == 10001,
            "Favorite document requires the document storage route"
        );
        Self::prepare_bytes_with_limit(
            document.html(),
            sequence,
            Some(route.config().version),
            MAX_MIXED_BODY_PLAINTEXT,
        )
    }

    /// Prepare bytes produced by a trusted editor that only replaced reviewed
    /// text spans in the authenticated legacy note HTML. This does not admit
    /// public HTML or transmit the file.
    pub fn prepare_safe_revision_html(
        html: &[u8],
        sequence: u32,
        route: &FavoriteSafeRoute,
    ) -> Result<Self> {
        ensure!(
            route.filetype() == 10001 && route.config().version != 0,
            "Favorite revised document requires its authenticated storage route"
        );
        ensure!(
            super::note_revision::valid_bridge_html(html),
            "Invalid legacy favorite note HTML"
        );
        Self::prepare_bytes_with_limit(
            html,
            sequence,
            Some(route.config().version),
            MAX_MIXED_BODY_PLAINTEXT,
        )
    }

    fn prepare_bytes(plaintext: &[u8], sequence: u32, safe_version: Option<u32>) -> Result<Self> {
        Self::prepare_bytes_with_limit(plaintext, sequence, safe_version, MAX_PLAINTEXT)
    }

    fn prepare_bytes_with_limit(
        plaintext: &[u8],
        sequence: u32,
        safe_version: Option<u32>,
        limit: usize,
    ) -> Result<Self> {
        ensure!(sequence != 0, "Invalid favorite storage sequence");
        ensure!(
            (1..=limit).contains(&plaintext.len()),
            "Note exceeds one-packet budget"
        );
        let protection = match safe_version {
            Some(version) => FileProtection::Safe {
                key: Zeroizing::new(crypto::random::<16>()?),
                version,
            },
            None => FileProtection::Ordinary(SnsCdnUploadKey::generate(
                &SnsCdnRsaPublicKey::default_sns_v1()?,
            )?),
        };
        Ok(Self {
            data: StoragePacketData::encrypt(plaintext, sequence, protection.key_bytes())?,
            protection,
        })
    }

    /// Exact payload fields, excluding routing, account authentication and
    /// optional negotiated headers. These fields alone are not a request.
    pub fn payload_fields(&self) -> CdnFields {
        let mut fields = self.data.payload_fields(10001);
        match &self.protection {
            FileProtection::Ordinary(key) => {
                fields.insert("rsaver".into(), b"1".to_vec());
                fields.insert("rsavalue".into(), key.rsa_value().to_vec());
            }
            FileProtection::Safe { .. } => {
                fields.insert("safeproto".into(), b"1".to_vec());
                fields.insert("nocheckaeskey".into(), b"1".to_vec());
            }
        }
        fields
    }

    /// Consume the single pending packet and validate its reply body.
    ///
    /// Call only after receiving the response on the same authenticated
    /// operation and validating its HTTP status and control headers. The
    /// only pending sequence covers the entire ciphertext range.
    pub fn accept_reply(self, version: u32, body: &[u8]) -> Result<NoteDocumentUpload> {
        ensure!(
            body.len() <= MAX_REPLY,
            "Favorite storage response exceeds budget"
        );
        let mut fields = unpack_cdn(body)?;
        if let FileProtection::Safe {
            version: expected, ..
        } = &self.protection
        {
            ensure!(
                version == *expected,
                "Safe note reply is bound to another route version"
            );
            ensure!(
                !fields.contains_key("aeskey"),
                "Unexpected replacement of the safe note file key"
            );
        }
        let value = |name| fields.get(name).map(Vec::as_slice);
        if matches!(&self.protection, FileProtection::Safe { .. }) {
            // The authenticated route version identifies the request; the
            // reply has its own version (including 0) and is correlated by
            // the pending sequence on the same certificate-verified socket.
            ensure!(
                canonical_reply_version(value("ver")),
                "Invalid safe favorite response version"
            );
        } else {
            ensure!(
                value("ver") == Some(version.to_string().as_bytes()),
                "Favorite storage response version mismatch"
            );
        }
        self.data.validate_reply_fields(&fields)?;
        let locator = reply_locator(&mut fields)?;
        match &self.protection {
            FileProtection::Safe { .. } => NoteDocumentUpload::from_verified_storage_reply(
                locator,
                *self.protection.key_bytes(),
                self.data.digest,
                self.data.length,
                self.data.sha256,
            ),
            FileProtection::Ordinary(..) => NoteDocumentUpload::from_completed_transfer(
                locator,
                *self.protection.key_bytes(),
                self.data.digest,
                self.data.length,
            ),
        }
    }
}

fn canonical_reply_version(value: Option<&[u8]>) -> bool {
    value.is_some_and(|raw| {
        std::str::from_utf8(raw)
            .ok()
            .and_then(|s| s.parse::<u32>().ok())
            .is_some_and(|n| raw == n.to_string().as_bytes())
    })
}

fn reply_locator(fields: &mut CdnFields) -> Result<String> {
    let locator = fields
        .remove("fileid")
        .ok_or_else(|| anyhow::anyhow!("Missing favorite storage locator"))?;
    Ok(String::from_utf8(locator)?)
}

impl StoragePacketData {
    fn encrypt(plaintext: &[u8], sequence: u32, key: &[u8; 16]) -> Result<Self> {
        let encrypted = Zeroizing::new(crypto::aes_128_ecb_encrypt(key, plaintext)?);
        ensure!(
            encrypted.len() == (plaintext.len() / 16 + 1) * 16,
            "Invalid favorite ciphertext length"
        );
        Ok(Self {
            sequence,
            length: plaintext.len() as u32,
            digest: crypto::md5_array(plaintext),
            sha256: crypto::sha256_array(plaintext),
            encrypted,
        })
    }

    fn payload_fields(&self, filetype: u32) -> CdnFields {
        let original = hex::encode(self.digest).into_bytes();
        let packet = hex::encode(crypto::md5_array(&self.encrypted)).into_bytes();
        [
            ("seq", self.sequence.to_string().into_bytes()),
            ("filetype", filetype.to_string().into_bytes()),
            ("apptype", b"10".to_vec()),
            ("totalsize", self.encrypted.len().to_string().into_bytes()),
            ("rawtotalsize", self.length.to_string().into_bytes()),
            ("filemd5", original.clone()),
            ("rawfilemd5", original),
            ("rangestart", b"0".to_vec()),
            (
                "rangeend",
                (self.encrypted.len() - 1).to_string().into_bytes(),
            ),
            ("filedatamd5", packet.clone()),
            ("blockmd5", packet),
            ("filedata", self.encrypted.to_vec()),
        ]
        .into_iter()
        .map(|(name, value)| (name.to_owned(), value))
        .collect()
    }

    fn validate_reply_fields(&self, fields: &CdnFields) -> Result<()> {
        validate_ack(
            fields,
            self.sequence,
            self.length as usize,
            &hex::encode(self.digest),
        )
    }
}

fn validate_ack(fields: &CdnFields, sequence: u32, length: usize, md5: &str) -> Result<()> {
    let value = |name| fields.get(name).map(Vec::as_slice);
    ensure!(
        value("retcode") == Some(b"0"),
        "Favorite storage response was not successful"
    );
    ensure!(
        value("seq") == Some(sequence.to_string().as_bytes()),
        "Favorite storage response sequence mismatch"
    );
    for name in [
        "isretry",
        "retrysec",
        "isoverload",
        "isgetcdn",
        "retrans",
        "droprateflag",
    ] {
        ensure!(
            value(name).is_none_or(|raw| raw == b"0"),
            "Unsupported favorite storage response control"
        );
    }
    if let Some(size) = value("rawtotalsize") {
        ensure!(
            size == length.to_string().as_bytes(),
            "Favorite storage response size mismatch"
        );
    }
    if let Some(digest) = value("filemd5") {
        ensure!(
            digest.eq_ignore_ascii_case(md5.as_bytes()),
            "Favorite storage response checksum mismatch"
        );
    }
    Ok(())
}

pub use mixed_media::{
    prepare_favorite_storage_media, prepare_favorite_storage_pdf, FavoriteStorageOriginalUpload,
    FavoriteStorageThumbnailUpload,
};

mod mixed_media {
    use super::{canonical_reply_version, reply_locator, validate_ack, MAX_REPLY};
    use crate::crypto_helpers as crypto;
    use crate::{
        favorite_pdf_bytes, FavoriteSafeRoute, MixedNoteMediaFormat, MixedNoteOriginalUpload,
        MixedNoteThumbnailUpload,
    };
    use anyhow::{anyhow, ensure, Result};
    use std::{
        collections::BTreeSet,
        sync::{Arc, Mutex},
    };
    use wechat_protocol::media::{unpack_cdn, CdnFields};
    use zeroize::Zeroizing;

    // Legacy /uploadstorage bitmap size; uploadv4 and the large-file paths
    // use a different block size/profile and must not be selected here.
    pub(super) const BLOCK: usize = 128 * 1024;
    const MAX_IMAGE: usize = 16 * 1024 * 1024;
    const MAX_VIDEO: usize = 24 * 1024 * 1024;
    const MAX_PDF: usize = 24 * 1024 * 1024;
    const MAX_THUMBNAIL: usize = 2 * 1024 * 1024;
    const MAX_MEDIA_EDGE: u32 = 16_384;

    #[derive(Clone, Copy)]
    enum MediaRole {
        Original,
        Thumbnail,
    }

    /// Safe legacy upload state for one reviewed image, video, or PDF original.
    /// A receipt is available only after every ciphertext range was acknowledged.
    pub struct FavoriteStorageOriginalUpload<'a> {
        inner: MediaUpload<'a>,
        format: MixedNoteMediaFormat,
    }

    /// Independent safe legacy upload state for that resource's JPEG thumbnail.
    pub struct FavoriteStorageThumbnailUpload<'a>(MediaUpload<'a>);

    struct MediaUpload<'a> {
        route: &'a FavoriteSafeRoute,
        version: u32,
        sequences: Arc<Mutex<BTreeSet<u32>>>,
        plaintext: &'a [u8],
        dimensions: (u32, u32),
        total: usize,
        digest: String,
        md5: [u8; 16],
        filekey: String,
        key: Zeroizing<[u8; 16]>,
        progress: Progress,
    }

    enum Progress {
        Ready { start: usize },
        Pending(Pending),
        Complete,
        Failed,
    }

    struct Pending {
        sequence: u32,
        start: usize,
        end: usize,
        digest: String,
    }

    /// Prepare an original and its independent JPEG thumbnail for one already
    /// admitted safe route. No route fallback or network request is performed.
    /// Both states borrow the exact reviewed bytes and require their own ACKs.
    pub fn prepare_favorite_storage_media<'a>(
        route: &'a FavoriteSafeRoute,
        data_id: &str,
        original_format: MixedNoteMediaFormat,
        original: &'a [u8],
        thumbnail_jpeg: &'a [u8],
    ) -> Result<(
        FavoriteStorageOriginalUpload<'a>,
        FavoriteStorageThumbnailUpload<'a>,
    )> {
        ensure!(
            data_id.len() == 32
                && data_id
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)),
            "Invalid favorite media data ID"
        );
        // The favorite datatype, not local role, selects filetype. The video
        // thumbnail is still 10002 although its own content is JPEG.
        let (filetype, max_original) = match original_format {
            MixedNoteMediaFormat::Jpeg | MixedNoteMediaFormat::Png => (10001, MAX_IMAGE),
            MixedNoteMediaFormat::Mp4 => (10002, MAX_VIDEO),
            MixedNoteMediaFormat::Pdf => {
                return Err(anyhow!("Favorite PDF uses original-only storage"));
            }
        };
        ensure!(
            route.filetype() == filetype && route.config().version != 0,
            "Favorite media cannot use this safe upload route"
        );
        ensure!(
            (1..=max_original).contains(&original.len())
                && (1..=MAX_THUMBNAIL).contains(&thumbnail_jpeg.len()),
            "Favorite media exceeds legacy upload budget"
        );
        let original_dimensions = dimensions(original_format, original)?;
        let thumbnail_dimensions = dimensions(MixedNoteMediaFormat::Jpeg, thumbnail_jpeg)?;
        let sequences = Arc::new(Mutex::new(BTreeSet::new()));
        let original = MediaUpload::prepare(
            route,
            data_id,
            original,
            original_dimensions,
            MediaRole::Original,
            Arc::clone(&sequences),
        )?;
        let thumbnail = MediaUpload::prepare(
            route,
            data_id,
            thumbnail_jpeg,
            thumbnail_dimensions,
            MediaRole::Thumbnail,
            sequences,
        )?;
        ensure!(
            original.filekey != thumbnail.filekey && original.key != thumbnail.key,
            "Repeated favorite media role identity"
        );
        Ok((
            FavoriteStorageOriginalUpload {
                inner: original,
                format: original_format,
            },
            FavoriteStorageThumbnailUpload(thumbnail),
        ))
    }

    /// Prepare an independent classic Favorite file original without a
    /// thumbnail. Only an admitted safe 10001 route may carry a reviewed PDF.
    pub fn prepare_favorite_storage_pdf<'a>(
        route: &'a FavoriteSafeRoute,
        data_id: &str,
        original: &'a [u8],
    ) -> Result<FavoriteStorageOriginalUpload<'a>> {
        ensure!(
            data_id.len() == 32
                && data_id
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)),
            "Invalid favorite PDF data ID"
        );
        ensure!(
            route.filetype() == 10001 && route.config().version != 0,
            "Favorite PDF cannot use this safe upload route"
        );
        ensure!(
            (256..=MAX_PDF).contains(&original.len()) && favorite_pdf_bytes(original),
            "Invalid favorite PDF or outside the legacy upload budget"
        );
        Ok(FavoriteStorageOriginalUpload {
            inner: MediaUpload::prepare(
                route,
                data_id,
                original,
                (0, 0),
                MediaRole::Original,
                Arc::new(Mutex::new(BTreeSet::new())),
            )?,
            format: MixedNoteMediaFormat::Pdf,
        })
    }

    impl FavoriteStorageOriginalUpload<'_> {
        /// Stable per-role content-derived identity for every upload request.
        pub fn filekey(&self) -> &str {
            &self.inner.filekey
        }

        /// Inspected dimensions for visual media, or `(0, 0)` for a PDF.
        pub fn dimensions(&self) -> (u32, u32) {
            self.inner.dimensions
        }

        /// Prepare only the next range. Supply a fresh sequence and use the
        /// same authenticated connection and task identity for the whole file.
        pub fn begin_packet(
            &mut self,
            route: &FavoriteSafeRoute,
            sequence: u32,
        ) -> Result<CdnFields> {
            self.inner.begin_packet(route, sequence)
        }

        /// Pass the positive HTTP response from the same authenticated
        /// connection. Returns a receipt only on terminal locator + full coverage.
        /// Invalid or ambiguous ACKs permanently stop this operation.
        pub fn accept_packet(
            &mut self,
            route: &FavoriteSafeRoute,
            body: &[u8],
        ) -> Result<Option<MixedNoteOriginalUpload>> {
            self.inner
                .accept_packet(route, body)?
                .map(|file_id| {
                    MixedNoteOriginalUpload::from_completed_transfer(
                        self.format,
                        file_id,
                        *self.inner.key,
                        self.inner.md5,
                        self.inner.plaintext.len() as u32,
                        self.inner.plaintext,
                    )
                })
                .transpose()
        }

        #[cfg(test)]
        pub(super) fn reference_ciphertext(&self) -> Vec<u8> {
            crypto::aes_128_ecb_encrypt(&*self.inner.key, self.inner.plaintext).unwrap()
        }
    }

    impl FavoriteStorageThumbnailUpload<'_> {
        /// Stable thumbnail identity, distinct from the original file's key.
        pub fn filekey(&self) -> &str {
            &self.0.filekey
        }

        /// Inspected JPEG dimensions, not an upload header.
        pub fn dimensions(&self) -> (u32, u32) {
            self.0.dimensions
        }

        /// Prepare this independent JPEG's next ciphertext range.
        pub fn begin_packet(
            &mut self,
            route: &FavoriteSafeRoute,
            sequence: u32,
        ) -> Result<CdnFields> {
            self.0.begin_packet(route, sequence)
        }

        /// Pass the same authenticated operation's positive response. A
        /// separate JPEG needs its own full coverage and terminal locator.
        pub fn accept_packet(
            &mut self,
            route: &FavoriteSafeRoute,
            body: &[u8],
        ) -> Result<Option<MixedNoteThumbnailUpload>> {
            self.0
                .accept_packet(route, body)?
                .map(|file_id| {
                    MixedNoteThumbnailUpload::from_completed_transfer(
                        file_id,
                        *self.0.key,
                        self.0.md5,
                        self.0.plaintext.len() as u32,
                        self.0.plaintext,
                    )
                })
                .transpose()
        }
    }

    impl<'a> MediaUpload<'a> {
        fn prepare(
            route: &'a FavoriteSafeRoute,
            data_id: &str,
            plaintext: &'a [u8],
            dimensions: (u32, u32),
            role: MediaRole,
            sequences: Arc<Mutex<BTreeSet<u32>>>,
        ) -> Result<Self> {
            let key = Zeroizing::new(crypto::random::<16>()?);
            ensure!(*key != [0; 16], "Invalid favorite media encryption key");
            let md5 = crypto::md5_array(plaintext);
            let digest = hex::encode(md5);
            let suffix = match role {
                MediaRole::Original => "_data",
                MediaRole::Thumbnail => "_thumb",
            };
            let filekey = hex::encode(crypto::md5_array(
                format!("{data_id}{digest}{suffix}").as_bytes(),
            ));
            Ok(Self {
                route,
                version: route.config().version,
                sequences,
                plaintext,
                dimensions,
                total: (plaintext.len() / 16 + 1) * 16,
                digest,
                md5,
                filekey,
                key,
                progress: Progress::Ready { start: 0 },
            })
        }

        fn validate_route(&self, route: &FavoriteSafeRoute) -> Result<()> {
            ensure!(
                std::ptr::eq(self.route, route) && route.config().version == self.version,
                "Favorite media upload route changed"
            );
            Ok(())
        }

        fn begin_packet(&mut self, route: &FavoriteSafeRoute, sequence: u32) -> Result<CdnFields> {
            self.validate_route(route)?;
            let Progress::Ready { start } = self.progress else {
                return Err(anyhow!("Favorite media is not ready for another range"));
            };
            ensure!(
                sequence != 0
                    && self
                        .sequences
                        .lock()
                        .map_err(|_| anyhow!("Favorite media sequence state unavailable"))?
                        .insert(sequence),
                "Invalid or reused favorite media sequence"
            );
            let plain_end = (start + BLOCK).min(self.plaintext.len());
            let plain = &self.plaintext[start..plain_end];
            let padding_only = plain.is_empty();
            // AES-ECB uses the same file key for each range; apply PKCS#7 only
            // at EOF. If EOF is exactly block-aligned, its standalone final
            // padding block is available only after the last full block's ACK.
            let encrypted = if plain.len() == BLOCK {
                crypto::aes_128_ecb_encrypt_no_pad(&*self.key, plain)?
            } else {
                crypto::aes_128_ecb_encrypt(&*self.key, plain)?
            };
            ensure!(
                (16..=BLOCK).contains(&encrypted.len())
                    && start + encrypted.len() <= self.total
                    && (encrypted.len() == BLOCK || start + encrypted.len() == self.total),
                "Invalid favorite media ciphertext range"
            );
            let end = start + encrypted.len() - 1;
            let digest = hex::encode(crypto::md5_array(&encrypted));
            let mut fields: CdnFields = [
                ("seq", sequence.to_string().into_bytes()),
                ("filetype", route.filetype().to_string().into_bytes()),
                ("apptype", b"10".to_vec()),
                ("totalsize", self.total.to_string().into_bytes()),
                (
                    "rawtotalsize",
                    self.plaintext.len().to_string().into_bytes(),
                ),
                ("filemd5", self.digest.as_bytes().to_vec()),
                ("rawfilemd5", self.digest.as_bytes().to_vec()),
                ("filekey", self.filekey.as_bytes().to_vec()),
                ("rangestart", start.to_string().into_bytes()),
                ("rangeend", end.to_string().into_bytes()),
                ("blockmd5", digest.as_bytes().to_vec()),
                ("filedata", encrypted),
                ("hasthumb", b"0".to_vec()),
                ("thumbtotalsize", b"0".to_vec()),
                ("rawthumbsize", b"0".to_vec()),
                ("rawthumbmd5", Vec::new()),
                ("isstorevideo", b"0".to_vec()),
                ("safeproto", b"1".to_vec()),
                ("nocheckaeskey", b"1".to_vec()),
            ]
            .into_iter()
            .map(|(key, value)| (key.to_owned(), value))
            .collect();
            // The native overflow packet has its own block hash and sequence,
            // but omits filedatamd5.
            if !padding_only {
                fields.insert("filedatamd5".into(), digest.as_bytes().to_vec());
            }
            self.progress = Progress::Pending(Pending {
                sequence,
                start,
                end,
                digest,
            });
            Ok(fields)
        }

        fn accept_packet(
            &mut self,
            route: &FavoriteSafeRoute,
            body: &[u8],
        ) -> Result<Option<String>> {
            self.validate_route(route)?;
            let Progress::Pending(pending) =
                std::mem::replace(&mut self.progress, Progress::Failed)
            else {
                return Err(anyhow!("No outstanding favorite media range"));
            };
            ensure!(
                body.len() <= MAX_REPLY,
                "Favorite media reply exceeds budget"
            );
            let mut fields = unpack_cdn(body)?;
            let value = |name| fields.get(name).map(Vec::as_slice);
            ensure!(
                canonical_reply_version(value("ver")),
                "Invalid favorite media reply version"
            );
            ensure!(
                !fields.contains_key("aeskey")
                    && value("thumbflag").is_none_or(|flag| flag == b"0"),
                "Unsupported favorite media reply state"
            );
            // The optional server bitmap is diagnostic only. It cannot
            // advance coverage or substitute for this pending sequence.
            validate_ack(
                &fields,
                pending.sequence,
                self.plaintext.len(),
                &self.digest,
            )?;
            for (name, expected) in [
                ("filekey", self.filekey.as_bytes()),
                ("totalsize", self.total.to_string().as_bytes()),
                ("rangestart", pending.start.to_string().as_bytes()),
                ("rangeend", pending.end.to_string().as_bytes()),
            ] {
                ensure!(
                    value(name).is_none_or(|echo| echo == expected),
                    "Favorite media reply range or identity mismatch"
                );
            }
            for (name, expected) in [
                ("rawfilemd5", &self.digest),
                ("blockmd5", &pending.digest),
                ("filedatamd5", &pending.digest),
            ] {
                ensure!(
                    value(name).is_none_or(|echo| echo.eq_ignore_ascii_case(expected.as_bytes())),
                    "Favorite media reply digest mismatch"
                );
            }
            let next = pending.end + 1;
            if next < self.total {
                ensure!(
                    value("fileid").is_none_or(<[u8]>::is_empty),
                    "Favorite media locator arrived before full coverage"
                );
                self.progress = Progress::Ready { start: next };
                return Ok(None);
            }
            let locator = reply_locator(&mut fields)?;
            ensure!(
                !locator.is_empty(),
                "Missing terminal favorite media locator"
            );
            self.progress = Progress::Complete;
            Ok(Some(locator))
        }
    }

    fn dimensions(format: MixedNoteMediaFormat, plaintext: &[u8]) -> Result<(u32, u32)> {
        let result = match format {
            MixedNoteMediaFormat::Jpeg | MixedNoteMediaFormat::Png => {
                let content_type = match format {
                    MixedNoteMediaFormat::Jpeg => {
                        ensure!(
                            plaintext.ends_with(b"\xff\xd9"),
                            "Invalid favorite JPEG end"
                        );
                        "image/jpeg"
                    }
                    MixedNoteMediaFormat::Png => "image/png",
                    MixedNoteMediaFormat::Mp4 | MixedNoteMediaFormat::Pdf => unreachable!(),
                };
                let image = wechat_media::inspect_image(plaintext)?;
                ensure!(
                    image.content_type == content_type && image.frames == 1,
                    "Unexpected favorite image format"
                );
                (image.width, image.height)
            }
            MixedNoteMediaFormat::Mp4 => mp4_dimensions(plaintext)?,
            MixedNoteMediaFormat::Pdf => {
                return Err(anyhow!("Favorite PDF does not have media dimensions"));
            }
        };
        ensure!(
            (1..=MAX_MEDIA_EDGE).contains(&result.0) && (1..=MAX_MEDIA_EDGE).contains(&result.1),
            "Favorite media dimensions exceed budget"
        );
        Ok(result)
    }

    // A bounded ISO BMFF metadata walk, not video decoding. `tkhd` stores
    // the untransformed track display dimensions in unsigned 16.16 form.
    fn mp4_dimensions(plaintext: &[u8]) -> Result<(u32, u32)> {
        ensure!(
            wechat_media::inspect_video_container(plaintext)? == "video/mp4",
            "Unexpected favorite video format"
        );
        let mut initial = plaintext;
        let (kind, ftyp) =
            next_atom(&mut initial)?.ok_or_else(|| anyhow!("Missing favorite MP4 format"))?;
        ensure!(
            kind == *b"ftyp"
                && u32::from_be_bytes(plaintext[..4].try_into().unwrap())
                    == (8 + ftyp.len()) as u32
                && (8..=4088).contains(&ftyp.len())
                && ftyp.len().is_multiple_of(4)
                && matches!(
                    &ftyp[..4],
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
                ),
            "Unsupported favorite video brand"
        );
        let movie = only_atom(initial, *b"moov")?;
        let mut tracks = movie;
        let mut dimensions = None;
        while let Some((kind, track)) = next_atom(&mut tracks)? {
            if kind != *b"trak" {
                continue;
            }
            let media = only_atom(track, *b"mdia")?;
            let handler = only_atom(media, *b"hdlr")?;
            ensure!(handler.len() >= 24, "Invalid favorite MP4 handler");
            if &handler[8..12] != b"vide" {
                continue;
            }
            ensure!(dimensions.is_none(), "Multiple favorite MP4 video tracks");
            let header = only_atom(track, *b"tkhd")?;
            let offset = match header.first() {
                Some(0) => 76,
                Some(1) => 88,
                _ => return Err(anyhow!("Unsupported favorite MP4 track header")),
            };
            let pair = header
                .get(offset..offset + 8)
                .ok_or_else(|| anyhow!("Truncated favorite video dimensions"))?;
            let w = u32::from_be_bytes(pair[..4].try_into().unwrap());
            let h = u32::from_be_bytes(pair[4..].try_into().unwrap());
            ensure!(
                (w | h) & 0xffff == 0,
                "Unsupported fractional MP4 dimensions"
            );
            dimensions = Some((w >> 16, h >> 16));
        }
        dimensions.ok_or_else(|| anyhow!("No favorite MP4 video track"))
    }

    fn only_atom(mut content: &[u8], target: [u8; 4]) -> Result<&[u8]> {
        let mut found = None;
        while let Some((kind, data)) = next_atom(&mut content)? {
            if kind == target {
                ensure!(found.is_none(), "Duplicate favorite MP4 atom");
                found = Some(data);
            }
        }
        found.ok_or_else(|| anyhow!("Missing favorite MP4 atom"))
    }

    fn next_atom<'a>(rest: &mut &'a [u8]) -> Result<Option<([u8; 4], &'a [u8])>> {
        if rest.is_empty() {
            return Ok(None);
        }
        ensure!(rest.len() >= 8, "Truncated favorite MP4 atom");
        let kind = rest[4..8].try_into().unwrap();
        let (header, size) = match u32::from_be_bytes(rest[..4].try_into().unwrap()) {
            0 => (8, rest.len()),
            1 => {
                ensure!(rest.len() >= 16, "Truncated extended favorite MP4 atom");
                (
                    16,
                    usize::try_from(u64::from_be_bytes(rest[8..16].try_into().unwrap()))?,
                )
            }
            size => (8, size as usize),
        };
        ensure!(
            (header..=rest.len()).contains(&size),
            "Invalid favorite MP4 atom size"
        );
        let data = &rest[header..size];
        *rest = &rest[size..];
        Ok(Some((kind, data)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::safe_route::packet_test_route;
    use crate::{
        MixedNoteBlock, MixedNoteMediaFormat, MixedNoteMediaKind, UploadedMixedNoteAttachment,
        UploadedTextNote,
    };
    use image::ImageEncoder;
    use wechat_protocol::media::{decrypt_cdn, pack_cdn};

    const DATA_ID: &str = "a39f8373c6304d36be4b5e786c8d60ef";

    fn jpeg(width: u32, height: u32) -> Vec<u8> {
        let mut bytes = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut bytes)
            .write_image(
                &vec![127; (width * height * 3) as usize],
                width,
                height,
                image::ExtendedColorType::Rgb8,
            )
            .unwrap();
        bytes
    }

    fn png() -> Vec<u8> {
        let mut bytes = Vec::new();
        image::codecs::png::PngEncoder::new(&mut bytes)
            .write_image(&[40; 6], 3, 2, image::ExtendedColorType::L8)
            .unwrap();
        bytes
    }

    fn atom(kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut bytes = ((8 + payload.len()) as u32).to_be_bytes().to_vec();
        bytes.extend(kind);
        bytes.extend(payload);
        bytes
    }

    // Minimal synthetic track metadata only; not a decodable video fixture.
    fn mp4(handler: &[u8; 4], version: u8, width: u32, height: u32) -> Vec<u8> {
        let offset = if version == 1 { 88 } else { 76 };
        let mut tkhd = vec![0; offset + 8];
        tkhd[0] = version;
        tkhd[offset..offset + 4].copy_from_slice(&(width << 16).to_be_bytes());
        tkhd[offset + 4..].copy_from_slice(&(height << 16).to_be_bytes());
        let mut hdlr = [0; 24];
        hdlr[8..12].copy_from_slice(handler);
        let media = atom(b"mdia", &atom(b"hdlr", &hdlr));
        let track = atom(b"trak", &[atom(b"tkhd", &tkhd), media].concat());
        [
            atom(b"ftyp", b"isom\0\0\0\0"),
            atom(b"moov", &track),
            atom(b"mdat", b"data"),
        ]
        .concat()
    }

    fn media_ack(fields: &CdnFields, id: &[u8]) -> CdnFields {
        [
            ("retcode".into(), b"0".to_vec()),
            ("ver".into(), b"7".to_vec()),
            ("seq".into(), fields["seq"].clone()),
            ("fileid".into(), id.to_vec()),
        ]
        .into_iter()
        .collect()
    }

    // Synthetic bounded marker fixture; never sent or treated as a renderable PDF.
    fn pdf(size: usize) -> Vec<u8> {
        let mut bytes = b"%PDF-1.7\n".to_vec();
        bytes.resize(size - b"\n%%EOF\n".len(), b'x');
        bytes.extend_from_slice(b"\n%%EOF\n");
        bytes
    }

    #[test]
    fn favorites_storage_pdf_rejects_route_bounds_malformed_and_visual_pair() {
        let route = packet_test_route(10001, 9);
        let wrong_filetype = packet_test_route(10002, 9);
        let zero_version = packet_test_route(10001, 0);
        let valid = pdf(256);
        assert!(prepare_favorite_storage_pdf(&wrong_filetype, DATA_ID, &valid).is_err());
        assert!(prepare_favorite_storage_pdf(&zero_version, DATA_ID, &valid).is_err());
        assert!(prepare_favorite_storage_pdf(&route, "different identity", &valid).is_err());
        assert!(prepare_favorite_storage_pdf(&route, DATA_ID, &pdf(255)).is_err());
        assert!(prepare_favorite_storage_pdf(&route, DATA_ID, &pdf(24 * 1024 * 1024 + 1)).is_err());
        let mut malformed = valid.clone();
        malformed[255] = b'!';
        assert!(prepare_favorite_storage_pdf(&route, DATA_ID, &malformed).is_err());
        assert!(prepare_favorite_storage_pdf(&route, DATA_ID, &valid).is_ok());
        assert!(prepare_favorite_storage_media(
            &route,
            DATA_ID,
            MixedNoteMediaFormat::Pdf,
            &valid,
            &jpeg(2, 1)
        )
        .is_err());
    }

    #[test]
    fn favorites_storage_pdf_has_one_role_and_requires_the_terminal_range() {
        let route = packet_test_route(10001, 9);
        let different_route = packet_test_route(10001, 9);
        let plaintext = pdf(mixed_media::BLOCK);
        let mut state = prepare_favorite_storage_pdf(&route, DATA_ID, &plaintext).unwrap();
        let raw_digest = hex::encode(crypto::md5_array(&plaintext));
        let filekey = hex::encode(crypto::md5_array(
            format!("{DATA_ID}{raw_digest}_data").as_bytes(),
        ));
        assert_eq!(state.dimensions(), (0, 0));
        assert_eq!(state.filekey(), filekey);
        assert!(state.begin_packet(&different_route, 31).is_err());
        let ciphertext = state.reference_ciphertext();
        let first = state.begin_packet(&route, 31).unwrap();
        assert_eq!(first["filetype"], b"10001");
        assert_eq!(first["safeproto"], b"1");
        assert_eq!(first["nocheckaeskey"], b"1");
        assert_eq!(first["filedata"], ciphertext[..mixed_media::BLOCK]);
        assert_eq!(first["filemd5"], raw_digest.as_bytes());
        assert_eq!(first["hasthumb"], b"0");
        assert_eq!(first["thumbtotalsize"], b"0");
        assert!(!first.contains_key("thumbfiledata"));
        assert!(!first.contains_key("imgwidth"));
        assert!(!first.contains_key("imgheight"));
        assert!(state.begin_packet(&route, 32).is_err());
        assert!(state
            .accept_packet(&route, &pack_cdn(&media_ack(&first, b"")).unwrap())
            .unwrap()
            .is_none());
        assert!(state.begin_packet(&route, 31).is_err());
        let last = state.begin_packet(&route, 32).unwrap();
        assert_eq!(last["filekey"], first["filekey"]);
        assert_eq!(last["filedata"], ciphertext[mixed_media::BLOCK..]);
        assert_eq!(
            last["rangestart"],
            mixed_media::BLOCK.to_string().as_bytes()
        );
        assert_eq!(
            last["rangeend"],
            (ciphertext.len() - 1).to_string().as_bytes()
        );
        assert!(!last.contains_key("filedatamd5"));
        assert!(state
            .accept_packet(
                &route,
                &pack_cdn(&media_ack(&last, b"pdf.complete")).unwrap()
            )
            .unwrap()
            .is_some());
        assert!(state.begin_packet(&route, 33).is_err());

        let mut rejected = prepare_favorite_storage_pdf(&route, DATA_ID, &plaintext).unwrap();
        let first = rejected.begin_packet(&route, 51).unwrap();
        assert!(rejected
            .accept_packet(
                &route,
                &pack_cdn(&media_ack(&first, b"pdf.too-soon")).unwrap()
            )
            .is_err());
        assert!(rejected.begin_packet(&route, 52).is_err());
    }

    #[test]
    fn favorites_storage_mixed_media_uses_native_roles_and_distinct_receipts() {
        let preview = jpeg(2, 1);
        for (format, original, dimensions, kind, code) in [
            (
                MixedNoteMediaFormat::Jpeg,
                jpeg(4, 6),
                (4, 6),
                MixedNoteMediaKind::Image,
                b"10001",
            ),
            (
                MixedNoteMediaFormat::Png,
                png(),
                (3, 2),
                MixedNoteMediaKind::Image,
                b"10001",
            ),
            (
                MixedNoteMediaFormat::Mp4,
                mp4(b"vide", 0, 320, 180),
                (320, 180),
                MixedNoteMediaKind::Video,
                b"10002",
            ),
            (
                MixedNoteMediaFormat::Mp4,
                mp4(b"vide", 1, 64, 128),
                (64, 128),
                MixedNoteMediaKind::Video,
                b"10002",
            ),
        ] {
            let route = packet_test_route(if code == b"10001" { 10001 } else { 10002 }, 9);
            let (mut original_packet, mut thumb_packet) =
                prepare_favorite_storage_media(&route, DATA_ID, format, &original, &preview)
                    .unwrap();
            assert_eq!(original_packet.dimensions(), dimensions);
            assert_eq!(thumb_packet.dimensions(), (2, 1));
            let original_fields = original_packet.begin_packet(&route, 99).unwrap();
            let thumb_fields = thumb_packet.begin_packet(&route, 100).unwrap();
            for (fields, source, suffix, sequence) in [
                (
                    &original_fields,
                    original.as_slice(),
                    "_data",
                    b"99".as_slice(),
                ),
                (
                    &thumb_fields,
                    preview.as_slice(),
                    "_thumb",
                    b"100".as_slice(),
                ),
            ] {
                let digest = hex::encode(crypto::md5_array(source));
                let key = hex::encode(crypto::md5_array(
                    format!("{DATA_ID}{digest}{suffix}").as_bytes(),
                ));
                assert_eq!(fields["filekey"], key.as_bytes());
                assert_eq!(fields["filetype"], code);
                assert_eq!(fields["apptype"], b"10");
                assert_eq!(fields["seq"], sequence);
                assert_eq!(fields["rawtotalsize"], source.len().to_string().as_bytes());
                assert_eq!(fields["filemd5"], digest.as_bytes());
                assert_eq!(fields["rawfilemd5"], fields["filemd5"]);
                assert_eq!(
                    fields["totalsize"],
                    fields["filedata"].len().to_string().as_bytes()
                );
                assert_eq!(fields["rangestart"], b"0");
                assert_eq!(
                    fields["rangeend"],
                    (fields["filedata"].len() - 1).to_string().as_bytes()
                );
                assert_eq!(
                    fields["filedatamd5"],
                    hex::encode(crypto::md5_array(&fields["filedata"])).as_bytes()
                );
                assert_eq!(fields["blockmd5"], fields["filedatamd5"]);
                assert_eq!(fields["hasthumb"], b"0");
                assert_eq!(fields["thumbtotalsize"], b"0");
                assert_eq!(fields["rawthumbsize"], b"0");
                assert!(fields["rawthumbmd5"].is_empty());
                assert_eq!(fields["isstorevideo"], b"0");
                assert_eq!(fields["safeproto"], b"1");
                assert_eq!(fields["nocheckaeskey"], b"1");
                for unproven in [
                    "thumbdata",
                    "duration",
                    "width",
                    "height",
                    "role",
                    "rsavalue",
                    "sessionbuf",
                ] {
                    assert!(!fields.contains_key(unproven), "{unproven}");
                }
            }
            assert_ne!(original_fields["filekey"], thumb_fields["filekey"]);
            let mut original_response = media_ack(&original_fields, b"media.original");
            original_response.insert("filekey".into(), original_fields["filekey"].clone());
            original_response.insert("rawfilemd5".into(), original_fields["rawfilemd5"].clone());
            original_response.insert(
                "rawtotalsize".into(),
                original_fields["rawtotalsize"].clone(),
            );
            // A separate video locator is never substituted for the main file.
            original_response.insert("videofileid".into(), b"optional.clip".to_vec());
            let original = original_packet
                .accept_packet(&route, &pack_cdn(&original_response).unwrap())
                .unwrap()
                .unwrap();
            let thumb_response = media_ack(&thumb_fields, b"media.thumb");
            let thumbnail = thumb_packet
                .accept_packet(&route, &pack_cdn(&thumb_response).unwrap())
                .unwrap()
                .unwrap();
            let blocks = [match kind {
                MixedNoteMediaKind::Image => MixedNoteBlock::Image,
                MixedNoteMediaKind::Video => MixedNoteBlock::Video,
                MixedNoteMediaKind::File => unreachable!("paired visual fixture"),
            }];
            let note = MixedNoteDocument::new("media", &blocks).unwrap();
            assert!(UploadedMixedNoteAttachment::bind(
                &note.media()[0],
                DATA_ID.into(),
                original,
                thumbnail
            )
            .is_ok());
        }
    }

    #[test]
    fn favorites_storage_media_reply_rejects_cross_role_and_altered_fields() {
        let original = png();
        let thumbnail = jpeg(2, 1);
        let route = packet_test_route(10001, 9);
        for (field, invalid) in [
            ("seq", Some(b"72".as_slice())),
            ("ver", Some(b"07".as_slice())),
            ("seq", None),
            ("fileid", None),
            ("fileid", Some(b"https://example.invalid/media".as_slice())),
            ("fileid", Some(b"//example.invalid/media".as_slice())),
            ("filekey", Some(b"replayed".as_slice())),
            ("filemd5", Some(b"altered".as_slice())),
            ("rawfilemd5", Some(b"altered".as_slice())),
            ("rawtotalsize", Some(b"0".as_slice())),
            ("droprateflag", Some(b"1".as_slice())),
            ("retcode", Some(b"-1".as_slice())),
            ("retrans", Some(b"1".as_slice())),
            ("thumbflag", Some(b"1".as_slice())),
            ("aeskey", Some(b"replaced".as_slice())),
        ] {
            let (mut original_packet, mut thumb_packet) = prepare_favorite_storage_media(
                &route,
                DATA_ID,
                MixedNoteMediaFormat::Png,
                &original,
                &thumbnail,
            )
            .unwrap();
            let fields = original_packet.begin_packet(&route, 71).unwrap();
            assert!(thumb_packet.begin_packet(&route, 71).is_err());
            thumb_packet.begin_packet(&route, 72).unwrap();
            let answer = media_ack(&fields, b"media.original");
            assert!(thumb_packet
                .accept_packet(&route, &pack_cdn(&answer).unwrap())
                .is_err());
            assert!(thumb_packet.begin_packet(&route, 73).is_err());
            let mut changed = answer;
            if let Some(invalid) = invalid {
                changed.insert(field.into(), invalid.to_vec());
            } else {
                changed.remove(field);
            }
            assert!(
                original_packet
                    .accept_packet(&route, &pack_cdn(&changed).unwrap())
                    .is_err(),
                "{field}"
            );
        }
    }

    #[test]
    fn favorites_storage_mixed_media_bounds_and_probes_source_before_preparation() {
        let original = png();
        let thumbnail = jpeg(2, 1);
        let image_route = packet_test_route(10001, 9);
        let video_route = packet_test_route(10002, 9);
        let invalid_route = packet_test_route(10001, 0);
        let prepare = prepare_favorite_storage_media;
        for (route, format, id, bytes, thumb) in [
            (
                &image_route,
                MixedNoteMediaFormat::Png,
                DATA_ID,
                &original,
                &original,
            ),
            (
                &image_route,
                MixedNoteMediaFormat::Jpeg,
                DATA_ID,
                &original,
                &thumbnail,
            ),
            (
                &image_route,
                MixedNoteMediaFormat::Png,
                "T",
                &original,
                &thumbnail,
            ),
            (
                &video_route,
                MixedNoteMediaFormat::Png,
                DATA_ID,
                &original,
                &thumbnail,
            ),
            (
                &invalid_route,
                MixedNoteMediaFormat::Png,
                DATA_ID,
                &original,
                &thumbnail,
            ),
        ] {
            assert!(prepare(route, id, format, bytes, thumb).is_err());
        }
        assert!(prepare(
            &image_route,
            DATA_ID,
            MixedNoteMediaFormat::Jpeg,
            &vec![0; 16 * 1024 * 1024 + 1],
            &thumbnail,
        )
        .is_err());
        assert!(prepare(
            &video_route,
            DATA_ID,
            MixedNoteMediaFormat::Mp4,
            &vec![0; 24 * 1024 * 1024 + 1],
            &thumbnail,
        )
        .is_err());
        assert!(prepare(
            &image_route,
            DATA_ID,
            MixedNoteMediaFormat::Png,
            &original,
            &vec![0; 2 * 1024 * 1024 + 1],
        )
        .is_err());
        for invalid in [
            mp4(b"soun", 0, 4, 2),
            mp4(b"vide", 2, 4, 2),
            mp4(b"vide", 0, 0, 2),
            mp4(b"vide", 0, 65535, 2),
            mp4(b"vide", 0, 4, 2)[..24].to_vec(),
        ] {
            assert!(prepare(
                &video_route,
                DATA_ID,
                MixedNoteMediaFormat::Mp4,
                &invalid,
                &thumbnail,
            )
            .is_err());
        }
    }

    fn mp4_of_length(size: usize) -> Vec<u8> {
        let mut bytes = mp4(b"vide", 0, 640, 480);
        bytes.extend(((size - bytes.len()) as u32).to_be_bytes());
        bytes.extend(b"free");
        bytes.resize(size, 0x54);
        bytes
    }

    #[test]
    fn favorites_storage_media_ranges_match_whole_ciphertext_at_padding_boundaries() {
        let block = mixed_media::BLOCK;
        let route = packet_test_route(10002, 9);
        let another_route = packet_test_route(10002, 9);
        let thumbnail = jpeg(2, 1);
        for plaintext_len in [block - 1, block, block + 1, 2 * block] {
            let original = mp4_of_length(plaintext_len);
            let (mut state, _) = prepare_favorite_storage_media(
                &route,
                DATA_ID,
                MixedNoteMediaFormat::Mp4,
                &original,
                &thumbnail,
            )
            .unwrap();
            let whole_ciphertext = state.reference_ciphertext();
            let filekey = state.filekey().to_owned();
            assert!(state.begin_packet(&another_route, 11).is_err());
            let blocks = whole_ciphertext.len().div_ceil(block);
            for (i, expected) in whole_ciphertext.chunks(block).enumerate() {
                let seq = 301 + i as u32;
                let fields = state.begin_packet(&route, seq).unwrap();
                assert_eq!(fields["filedata"], expected);
                assert_eq!(fields["filekey"], filekey.as_bytes());
                assert_eq!(fields["rawtotalsize"], plaintext_len.to_string().as_bytes());
                assert_eq!(
                    fields["totalsize"],
                    whole_ciphertext.len().to_string().as_bytes()
                );
                assert_eq!(fields["rangestart"], (i * block).to_string().as_bytes());
                assert_eq!(
                    fields["rangeend"],
                    (i * block + expected.len() - 1).to_string().as_bytes()
                );
                assert_eq!(
                    fields["blockmd5"],
                    hex::encode(crypto::md5_array(expected)).as_bytes()
                );
                assert_eq!(
                    fields.contains_key("filedatamd5"),
                    i * block != plaintext_len
                );
                assert!(
                    state.begin_packet(&route, seq + 1).is_err(),
                    "no next range before ack"
                );
                let terminal = i + 1 == blocks;
                let mut ack = media_ack(&fields, if terminal { b"media.done" } else { b"" });
                ack.extend([
                    ("ver".into(), b"0".to_vec()),
                    ("filebitmap".into(), vec![1]),
                    ("rangestart".into(), fields["rangestart"].clone()),
                    ("rangeend".into(), fields["rangeend"].clone()),
                ]);
                let ack = pack_cdn(&ack).unwrap();
                assert!(state.accept_packet(&another_route, &ack).is_err());
                assert_eq!(
                    state.accept_packet(&route, &ack).unwrap().is_some(),
                    terminal
                );
            }
            assert!(state.begin_packet(&route, 333).is_err());
        }
    }

    #[test]
    fn favorites_storage_media_refuses_early_locator_bad_echo_missing_terminal_and_replay() {
        let block = mixed_media::BLOCK;
        let route = packet_test_route(10002, 9);
        let original = mp4_of_length(block + 1);
        let thumbnail = jpeg(2, 1);
        for case in ["early", "range", "retry", "thumb", "missing", "replay"] {
            let (mut state, _) = prepare_favorite_storage_media(
                &route,
                DATA_ID,
                MixedNoteMediaFormat::Mp4,
                &original,
                &thumbnail,
            )
            .unwrap();
            let first = state.begin_packet(&route, 101).unwrap();
            let mut ack = media_ack(&first, b"");
            match case {
                "early" => {
                    ack.insert("fileid".into(), b"too.soon".to_vec());
                }
                "range" => {
                    ack.insert("rangeend".into(), b"999".to_vec());
                }
                "retry" => {
                    ack.insert("retrans".into(), b"1".to_vec());
                }
                "thumb" => {
                    ack.insert("thumbflag".into(), b"1".to_vec());
                }
                "missing" | "replay" => {
                    assert!(state
                        .accept_packet(&route, &pack_cdn(&ack).unwrap())
                        .unwrap()
                        .is_none());
                    assert!(state.begin_packet(&route, 101).is_err());
                    let last = state.begin_packet(&route, 102).unwrap();
                    if case == "missing" {
                        ack = media_ack(&last, b"");
                        ack.insert("filebitmap".into(), vec![255]);
                    }
                }
                _ => unreachable!(),
            }
            assert!(
                state
                    .accept_packet(&route, &pack_cdn(&ack).unwrap())
                    .is_err(),
                "{case}"
            );
            assert!(
                state.begin_packet(&route, 103).is_err(),
                "must not retry {case}"
            );
        }
    }

    #[test]
    fn favorites_storage_media_covers_full_small_class_video_budget() {
        let size = 24 * 1024 * 1024;
        let block = mixed_media::BLOCK;
        let original = mp4_of_length(size);
        let thumbnail = jpeg(2, 1);
        let route = packet_test_route(10002, 9);
        let (mut state, _) = prepare_favorite_storage_media(
            &route,
            DATA_ID,
            MixedNoteMediaFormat::Mp4,
            &original,
            &thumbnail,
        )
        .unwrap();
        let mut total = 0;
        for index in 0..=size / block {
            let fields = state.begin_packet(&route, index as u32 + 1).unwrap();
            let terminal = index == size / block;
            assert_eq!(fields["filedata"].len(), if terminal { 16 } else { block });
            total += fields["filedata"].len();
            let ack = pack_cdn(&media_ack(
                &fields,
                if terminal { b"complete" } else { b"" },
            ))
            .unwrap();
            assert_eq!(
                state.accept_packet(&route, &ack).unwrap().is_some(),
                terminal
            );
        }
        assert_eq!(total, size + 16);
    }

    #[test]
    fn favorites_storage_document_packet_encrypts_exact_range_and_binds_receipt() {
        let doc = TextNoteDocument::new("title", &["nonzero🌿".into()]).unwrap();
        let packet = FavoriteStorageDocumentPacket::prepare(&doc, 41).unwrap();
        let fields = packet.payload_fields();
        assert_eq!(fields["seq"], b"41");
        assert_eq!(fields["rangestart"], b"0");
        assert_eq!(
            fields["rangeend"],
            (packet.data.encrypted.len() - 1).to_string().as_bytes()
        );
        assert_eq!(
            fields["rawtotalsize"],
            doc.html().len().to_string().as_bytes()
        );
        assert_eq!(
            fields["filemd5"],
            hex::encode(crypto::md5_array(doc.html())).as_bytes()
        );
        assert_eq!(
            fields["blockmd5"],
            hex::encode(crypto::md5_array(&fields["filedata"])).as_bytes()
        );
        assert_eq!(fields["rsavalue"].len(), 128);
        assert_eq!(
            decrypt_cdn(&fields["filedata"], packet.protection.key_bytes()).unwrap(),
            doc.html()
        );
        assert_eq!(unpack_cdn(&pack_cdn(&fields).unwrap()).unwrap(), fields);
        let reply = [
            ("retcode".into(), b"0".to_vec()),
            ("ver".into(), b"7".to_vec()),
            ("seq".into(), b"41".to_vec()),
            ("fileid".into(), b"opaque.locator-abc".to_vec()),
            ("rawtotalsize".into(), fields["rawtotalsize"].clone()),
            ("filemd5".into(), fields["filemd5"].clone()),
        ]
        .into_iter()
        .collect();
        let uploaded = packet.accept_reply(7, &pack_cdn(&reply).unwrap()).unwrap();
        assert!(UploadedTextNote::bind(
            &doc,
            uploaded,
            "51700000000".into(),
            "1".repeat(32),
            "2".repeat(32),
            "3".repeat(32),
            1_700_000_000
        )
        .is_ok());
    }

    #[test]
    fn favorites_safe_document_packet_is_encrypted_without_ordinary_key_headers() {
        let document = TextNoteDocument::new("Safe candidate", &[]).unwrap();
        let packet =
            FavoriteStorageDocumentPacket::prepare_bytes(document.html(), 41, Some(7)).unwrap();
        let fields = packet.payload_fields();
        assert_eq!(fields["safeproto"], b"1");
        assert_eq!(fields["nocheckaeskey"], b"1");
        for field in ["aeskey", "rsaver", "rsavalue", "sessionbuf"] {
            assert!(!fields.contains_key(field), "{field}");
        }
        assert_eq!(
            decrypt_cdn(&fields["filedata"], packet.protection.key_bytes()).unwrap(),
            document.html()
        );
        let mut reply: CdnFields = [
            ("ver".into(), b"7".to_vec()),
            ("retcode".into(), b"0".to_vec()),
            ("seq".into(), b"41".to_vec()),
            ("fileid".into(), b"file.locator".to_vec()),
        ]
        .into_iter()
        .collect();
        reply.insert("aeskey".into(), vec![1; 16]);
        assert!(packet.accept_reply(7, &pack_cdn(&reply).unwrap()).is_err());
        reply.remove("aeskey");
        let packet =
            FavoriteStorageDocumentPacket::prepare_bytes(document.html(), 41, Some(7)).unwrap();
        assert!(packet.accept_reply(8, &pack_cdn(&reply).unwrap()).is_err());
        let packet =
            FavoriteStorageDocumentPacket::prepare_bytes(document.html(), 41, Some(7)).unwrap();
        assert!(packet.accept_reply(7, &pack_cdn(&reply).unwrap()).is_ok());
        for unknown in [Some("0"), Some("08"), Some("-1"), None] {
            let packet =
                FavoriteStorageDocumentPacket::prepare_bytes(document.html(), 41, Some(7)).unwrap();
            if let Some(value) = unknown {
                reply.insert("ver".into(), value.as_bytes().to_vec());
            } else {
                reply.remove("ver");
            }
            assert_eq!(
                packet.accept_reply(7, &pack_cdn(&reply).unwrap()).is_ok(),
                unknown == Some("0")
            );
        }
    }

    #[test]
    fn favorites_storage_document_reply_does_not_trust_locator_without_ack() {
        let doc = TextNoteDocument::new("title", &[]).unwrap();
        for (key, bad) in [
            ("seq", Some("42")),
            ("ver", None),
            ("ver", Some("8")),
            ("seq", None),
            ("retcode", Some("-1")),
            ("isretry", Some("1")),
            ("retrans", Some("1")),
            ("fileid", None),
            ("rawtotalsize", Some("10")),
            ("filemd5", Some("incorrect")),
        ] {
            let packet = FavoriteStorageDocumentPacket::prepare(&doc, 41).unwrap();
            let mut response: CdnFields = [
                ("retcode".into(), b"0".to_vec()),
                ("ver".into(), b"7".to_vec()),
                ("seq".into(), b"41".to_vec()),
                ("fileid".into(), b"opaque.locator".to_vec()),
            ]
            .into_iter()
            .collect();
            if let Some(bad) = bad {
                response.insert(key.into(), bad.as_bytes().to_vec());
            } else {
                response.remove(key);
            }
            assert!(
                packet
                    .accept_reply(7, &pack_cdn(&response).unwrap())
                    .is_err(),
                "{key}"
            );
        }
    }
}
