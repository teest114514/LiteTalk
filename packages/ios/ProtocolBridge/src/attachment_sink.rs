//! A bounded async sink for an app-owned empty temporary file. The caller
//! discards the staging file unless the fully checked receipt is returned.
use std::{
    fs::File,
    io::{Seek, SeekFrom},
    os::unix::fs::{MetadataExt, PermissionsExt},
};
use tokio::io::AsyncWriteExt;
use wechat_protocol::{media::AsyncDownloadSink, transport::TransportFuture};

pub(crate) struct AttachmentSink {
    file: tokio::fs::File,
    limit: u64,
    written: u64,
}

impl AttachmentSink {
    pub(crate) fn new(mut file: File, limit: u64) -> anyhow::Result<Self> {
        let meta = file.metadata()?;
        anyhow::ensure!(
            limit > 0
                && meta.is_file()
                && meta.len() == 0
                && meta.nlink() == 1
                && meta.permissions().mode() & 0o077 == 0,
            "Invalid attachment staging file"
        );
        file.seek(SeekFrom::Start(0))?;
        let mut file = tokio::fs::File::from_std(file);
        file.set_max_buf_size(512 * 1024);
        Ok(Self {
            file,
            limit,
            written: 0,
        })
    }

    pub(crate) async fn finish(&mut self) -> anyhow::Result<()> {
        self.finish_received(self.limit).await
    }

    /// For a format that permits an unknown advertised length, the transport
    /// receipt supplies the completed plaintext length. A cap is never a receipt.
    pub(crate) async fn finish_received(&mut self, length: u64) -> anyhow::Result<()> {
        AsyncWriteExt::flush(&mut self.file).await?;
        anyhow::ensure!(
            (1..=self.limit).contains(&length)
                && self.written == length
                && self.file.metadata().await?.len() == length,
            "Incomplete attachment staging file"
        );
        self.file.sync_all().await?;
        Ok(())
    }

    pub(crate) async fn discard(&mut self) {
        let _ = AsyncWriteExt::flush(&mut self.file).await;
        let _ = self.file.set_len(0).await;
    }

    pub(crate) async fn inspect_movie(&mut self, expected: u64) -> anyhow::Result<&'static str> {
        anyhow::ensure!(
            (1..=self.limit).contains(&expected) && self.written == expected,
            "Movie staging length changed"
        );
        let mut source = self.file.try_clone().await?.into_std().await;
        tokio::task::spawn_blocking(move || {
            wechat_media::inspect_video_reader(&mut source, expected)
        })
        .await?
    }

    pub(crate) async fn inspect_original_picture(
        &mut self,
        expected: u64,
    ) -> anyhow::Result<&'static str> {
        use std::io::Read;
        anyhow::ensure!(
            (1..=wechat_protocol::media::MAX_CDN_TRANSFER_BYTES as u64).contains(&expected)
                && self.written == expected,
            "Picture staging length changed"
        );
        let mut source = self.file.try_clone().await?.into_std().await;
        tokio::task::spawn_blocking(move || {
            source.seek(SeekFrom::Start(0))?;
            let mut bytes = zeroize::Zeroizing::new(Vec::with_capacity(expected as usize));
            source.take(expected + 1).read_to_end(&mut bytes)?;
            anyhow::ensure!(
                bytes.len() as u64 == expected,
                "Picture staging length changed"
            );
            crate::pictures::saved_format(&bytes)
        })
        .await?
    }

    pub(crate) async fn inspect_favorite_silk(&mut self, expected: u64) -> anyhow::Result<()> {
        use std::io::Read;
        anyhow::ensure!(
            expected >= 10 && self.written == expected,
            "SILK staging length changed"
        );
        let mut source = self.file.try_clone().await?.into_std().await;
        tokio::task::spawn_blocking(move || {
            source.seek(SeekFrom::Start(0))?;
            let mut prefix = [0; 10];
            source.read_exact(&mut prefix)?;
            anyhow::ensure!(
                prefix.starts_with(b"#!SILK_V3") || prefix == *b"\x02#!SILK_V3",
                "Favorite recording has an unsupported container"
            );
            Ok(())
        })
        .await?
    }

    /// Verify the bounded framing for an independently authenticated cloud
    /// standalone or embedded chat recording. Observed native encoders use
    /// a 0/2/3 lead byte; a bare V3 stream is also supported. Do not widen
    /// the old authored-note voice path.
    pub(crate) async fn inspect_original_favorite_silk(
        &mut self,
        expected: u64,
    ) -> anyhow::Result<()> {
        use std::io::Read;
        anyhow::ensure!(
            (11..=2 * 1024 * 1024).contains(&expected) && self.written == expected,
            "Favorite original SILK length is invalid"
        );
        let mut source = self.file.try_clone().await?.into_std().await;
        tokio::task::spawn_blocking(move || {
            source.seek(SeekFrom::Start(0))?;
            let mut bytes = zeroize::Zeroizing::new(Vec::with_capacity(expected as usize));
            source.take(expected + 1).read_to_end(&mut bytes)?;
            let marker = b"#!SILK_V3";
            anyhow::ensure!(
                bytes.len() as u64 == expected
                    && (bytes.starts_with(marker)
                        || (matches!(bytes.first(), Some(0 | 2 | 3))
                            && bytes[1..].starts_with(marker))),
                "Favorite original SILK header is invalid"
            );
            wechat_protocol::silk::validate_framing(&bytes)?;
            Ok(())
        })
        .await?
    }
}

impl AsyncDownloadSink for AttachmentSink {
    fn write_all<'a>(&'a mut self, buf: &'a [u8]) -> TransportFuture<'a, anyhow::Result<()>> {
        Box::pin(async move {
            let next = self
                .written
                .checked_add(buf.len() as u64)
                .filter(|value| *value <= self.limit)
                .ok_or_else(|| anyhow::anyhow!("Attachment exceeds declared length"))?;
            AsyncWriteExt::write_all(&mut self.file, buf).await?;
            self.written = next;
            Ok(())
        })
    }

    fn flush(&mut self) -> TransportFuture<'_, anyhow::Result<()>> {
        Box::pin(async move {
            AsyncWriteExt::flush(&mut self.file).await?;
            Ok(())
        })
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::{
        fs::OpenOptions,
        os::unix::fs::OpenOptionsExt,
        path::PathBuf,
        sync::atomic::{AtomicUsize, Ordering},
    };

    pub(crate) struct Temporary {
        path: PathBuf,
    }
    impl Temporary {
        pub(crate) fn new() -> (Self, File) {
            static COUNT: AtomicUsize = AtomicUsize::new(0);
            let path = std::env::temp_dir().join(format!(
                "xiaomei-sink-{}-{}",
                std::process::id(),
                COUNT.fetch_add(1, Ordering::Relaxed)
            ));
            let created = OpenOptions::new()
                .read(true)
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path)
                .unwrap();
            (Self { path }, created)
        }

        pub(crate) fn size(&self) -> u64 {
            std::fs::metadata(&self.path).unwrap().len()
        }

        pub(crate) fn open(&self) -> File {
            File::open(&self.path).unwrap()
        }
    }
    impl Drop for Temporary {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.path);
        }
    }

    #[test]
    fn attachment_sink_bounds_and_discards_partial_writes() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let (tmp, file) = Temporary::new();
        rt.block_on(async {
            let mut output = AttachmentSink::new(file, 5).unwrap();
            output.write_all(b"ab").await.unwrap();
            assert!(output.finish().await.is_err());
            assert!(output.finish_received(0).await.is_err());
            assert!(output.finish_received(1).await.is_err());
            assert!(output.finish_received(6).await.is_err());
            output.finish_received(2).await.unwrap();
            assert!(output.write_all(b"cdef").await.is_err());
            output.write_all(b"cde").await.unwrap();
            output.finish().await.unwrap();
            assert_eq!(std::fs::read(&tmp.path).unwrap(), b"abcde");
            output.discard().await;
        });
        assert_eq!(tmp.size(), 0);
    }

    #[test]
    fn favorites_voice_staging_accepts_only_exact_silk_container_prefixes() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            for (data, valid) in [
                (&b"#!SILK_V3\x01\x00x"[..], true),
                (&b"\x02#!SILK_V3\x01\x00x"[..], true),
                (&b"\xff#!SILK_V3\x01\x00x"[..], false),
                (&b"#!SPEEX__\x01\x00x"[..], false),
                (&b"#!SILK_V3"[..], false),
            ] {
                let (_tmp, file) = Temporary::new();
                let mut output = AttachmentSink::new(file, 64).unwrap();
                output.write_all(data).await.unwrap();
                output.finish_received(data.len() as u64).await.unwrap();
                assert_eq!(
                    output
                        .inspect_favorite_silk(data.len() as u64)
                        .await
                        .is_ok(),
                    valid
                );
                assert!(output
                    .inspect_favorite_silk(data.len() as u64 + 1)
                    .await
                    .is_err());
            }
        });
    }

    #[test]
    fn favorites_original_voice_staging_checks_native_prefixes_and_full_packet_lengths() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            for (data, valid) in [
                (&b"#!SILK_V3\x00\x00"[..], true),
                (&b"\x00#!SILK_V3\x01\x00x"[..], true),
                (&b"\x02#!SILK_V3\x01\x00x"[..], true),
                (&b"\x03#!SILK_V3\x01\x00x"[..], true),
                (&b"\xff#!SILK_V3\x01\x00x"[..], false),
                (&b"\x02#!SILK_V3\x04\x00x"[..], false),
                (&b"\x02#!SILK_V3\xff\xff"[..], false),
            ] {
                let (_temp, file) = Temporary::new();
                let mut output = AttachmentSink::new(file, 64).unwrap();
                output.write_all(data).await.unwrap();
                let size = data.len() as u64;
                output.finish_received(size).await.unwrap();
                assert_eq!(
                    output.inspect_original_favorite_silk(size).await.is_ok(),
                    valid
                );
                assert!(output
                    .inspect_original_favorite_silk(size + 1)
                    .await
                    .is_err());
            }
        });
    }

    #[test]
    fn attachment_sink_refuses_nonempty_files_and_hardlinks() {
        use std::io::Write;
        let (tmp, mut file) = Temporary::new();
        file.write_all(b"keep original").unwrap();
        assert!(AttachmentSink::new(file, 12).is_err());
        assert_eq!(std::fs::read(&tmp.path).unwrap(), b"keep original");
        let (tmp, file) = Temporary::new();
        let mut alias = tmp.path.clone();
        alias.set_extension("alias");
        std::fs::hard_link(&tmp.path, &alias).unwrap();
        assert!(AttachmentSink::new(file, 12).is_err());
        std::fs::remove_file(alias).unwrap();
    }
}
