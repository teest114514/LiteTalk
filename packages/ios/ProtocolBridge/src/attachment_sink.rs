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
