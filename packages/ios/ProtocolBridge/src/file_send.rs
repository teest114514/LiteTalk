//! File descriptor adapters for native disk-backed sending. Only the protected
//! journal holds transient upload material; the outbox never holds file bytes.
use md5::Md5;
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::SeekFrom,
    os::unix::fs::{MetadataExt, PermissionsExt},
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc,
    },
};
use tokio::{
    io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt},
    sync::Mutex,
};
use wechat_protocol::{media::AsyncUploadSource, transport::TransportFuture};

use crate::attachments::MAX_BYTES;
use wechat_protocol::media::{
    MediaQuality, MAX_CDN_TRANSFER_BYTES, MAX_LARGE_FILE_BYTES, MAX_NATIVE_UPLOAD_BYTES,
};

pub(crate) struct Input<'a> {
    pub(crate) name: &'a str,
    pub(crate) length: u64,
    pub(crate) sha256: &'a str,
    pub(crate) source: File,
    pub(crate) journal: File,
}

#[derive(Clone)]
pub(crate) struct Transfer {
    pub(crate) allowed: Arc<AtomicBool>,
    pub(crate) packed_progress: Arc<AtomicU64>,
}

#[derive(Clone, Copy)]
#[repr(u8)]
pub(crate) enum Stage {
    VerifySource = 1,
    Reserving,
    Uploading,
    Readback,
    Sending,
}

impl Transfer {
    pub(crate) fn report(&self, stage: Stage, bytes: u64) {
        self.packed_progress.store(
            ((stage as u64) << 56) | bytes.min(MAX_LARGE_FILE_BYTES as u64),
            Ordering::Release,
        );
    }
}

pub(crate) fn route(length: u64) -> Option<(MediaQuality, bool)> {
    (length > MAX_BYTES as u64 && length <= MAX_LARGE_FILE_BYTES as u64).then_some((
        if length > MAX_CDN_TRANSFER_BYTES as u64 {
            MediaQuality::LargeFile
        } else {
            MediaQuality::File
        },
        length > MAX_NATIVE_UPLOAD_BYTES as u64,
    ))
}

fn private_file(file: &File, length: u64) -> anyhow::Result<()> {
    let m = file.metadata()?;
    anyhow::ensure!(
        m.is_file() && m.nlink() == 1 && m.permissions().mode() & 0o077 == 0 && m.len() == length,
        "File staging metadata mismatch"
    );
    Ok(())
}

pub(crate) struct Source {
    file: Mutex<tokio::fs::File>,
    length: u64,
}
impl Source {
    pub(crate) fn new(file: File, length: u64) -> anyhow::Result<Self> {
        private_file(&file, length)?;
        let mut file = tokio::fs::File::from_std(file);
        file.set_max_buf_size(512 * 1024);
        Ok(Self {
            file: Mutex::new(file),
            length,
        })
    }

    pub(crate) async fn hashes(
        &self,
        current: impl Fn() -> bool,
        report: impl Fn(u64),
    ) -> anyhow::Result<(String, String)> {
        let mut md5 = Md5::new();
        let mut sha = Sha256::new();
        let mut buffer = zeroize::Zeroizing::new(vec![0u8; 512 * 1024]);
        let mut offset = 0u64;
        while offset < self.length {
            anyhow::ensure!(current(), "File scope ended");
            let len = ((self.length - offset) as usize).min(buffer.len());
            self.read_at(offset, &mut buffer[..len]).await?;
            md5.update(&buffer[..len]);
            sha.update(&buffer[..len]);
            offset += len as u64;
            report(offset);
        }
        anyhow::ensure!(current(), "File scope ended");
        Ok((
            format!("{:x}", md5.finalize()),
            format!("{:x}", sha.finalize()),
        ))
    }
}

impl AsyncUploadSource for Source {
    fn read_at<'a>(
        &'a self,
        offset: u64,
        buf: &'a mut [u8],
    ) -> TransportFuture<'a, anyhow::Result<()>> {
        Box::pin(async move {
            anyhow::ensure!(
                offset
                    .checked_add(buf.len() as u64)
                    .is_some_and(|end| end <= self.length),
                "Read outside file staging scope"
            );
            let mut file = self.file.lock().await;
            anyhow::ensure!(
                file.metadata().await?.len() == self.length,
                "File staging length changed"
            );
            file.seek(SeekFrom::Start(offset)).await?;
            file.read_exact(buf).await?;
            Ok(())
        })
    }
}

pub(crate) struct Journal(tokio::fs::File);
impl Journal {
    pub(crate) fn new(file: File) -> anyhow::Result<Self> {
        private_file(&file, 0)?;
        Ok(Self(tokio::fs::File::from_std(file)))
    }

    pub(crate) async fn record(&mut self, value: &impl serde::Serialize) -> anyhow::Result<()> {
        let bytes = zeroize::Zeroizing::new(serde_json::to_vec(value)?);
        anyhow::ensure!(
            (1..=64 * 1024).contains(&bytes.len()),
            "Invalid file journal record"
        );
        self.0
            .write_all(&(bytes.len() as u32).to_le_bytes())
            .await?;
        self.0.write_all(&bytes).await?;
        self.0.flush().await?;
        self.0.sync_all().await?;
        Ok(())
    }
}

pub(crate) fn digest_shape(sha256: &str) -> bool {
    sha256.len() == 64
        && sha256
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::attachment_sink::tests::Temporary;
    use std::io::Write;

    #[test]
    fn disk_file_send_routes_match_the_two_distinct_upstream_boundaries() {
        let standard = MAX_NATIVE_UPLOAD_BYTES as u64;
        let wire_boundary = MAX_CDN_TRANSFER_BYTES as u64;
        assert!(route(MAX_BYTES as u64).is_none());
        assert_eq!(
            route(MAX_BYTES as u64 + 1),
            Some((MediaQuality::File, false))
        );
        assert_eq!(route(standard), Some((MediaQuality::File, false)));
        assert_eq!(route(standard + 1), Some((MediaQuality::File, true)));
        assert_eq!(route(wire_boundary), Some((MediaQuality::File, true)));
        assert_eq!(
            route(wire_boundary + 1),
            Some((MediaQuality::LargeFile, true))
        );
        assert_eq!(
            route(MAX_LARGE_FILE_BYTES as u64),
            Some((MediaQuality::LargeFile, true))
        );
        assert!(route(MAX_LARGE_FILE_BYTES as u64 + 1).is_none());
    }

    #[test]
    fn disk_file_send_source_checks_length_bounds_digest_and_fsynced_journal() {
        let (_temp, mut input) = Temporary::new();
        input.write_all(b"foobar").unwrap();
        let (temp, journal) = Temporary::new();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let source = Source::new(input, 6).unwrap();
            let mut bytes = [0u8; 3];
            source.read_at(3, &mut bytes).await.unwrap();
            assert_eq!(bytes, *b"bar");
            assert!(source.read_at(4, &mut bytes).await.is_err());
            let (md5, sha) = source.hashes(|| true, |_| {}).await.unwrap();
            assert_eq!(md5, format!("{:x}", Md5::digest(b"foobar")));
            assert_eq!(sha, format!("{:x}", Sha256::digest(b"foobar")));
            assert!(source.hashes(|| false, |_| {}).await.is_err());

            let mut journal = Journal::new(journal).unwrap();
            journal.record(&("prepared", sha)).await.unwrap();
            let length = temp.size();
            assert!(length > 64);
            journal.record(&("reserved", 42u64)).await.unwrap();
            assert!(temp.size() > length);
        });
    }
}
