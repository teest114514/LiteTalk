//! A completed reserved upload on this account connection. The descriptor
//! and reservation never cross the native boundary or survive disconnect.
use crate::{attachments, file_send, text_send::PersistedText};
use std::time::{Duration, Instant};
use wechat_protocol::{file_upload::FileUploadReservation, media::UploadedMedia};

const LIFETIME: Duration = Duration::from_secs(300);
const CAPACITY: usize = 8;

pub(crate) struct CompletedFile {
    operation: String,
    account: String,
    recipient: String,
    client_id: u32,
    pub(crate) created_at: u32,
    pub(crate) wire_id: String,
    pub(crate) upload: UploadedMedia,
    pub(crate) reservation: FileUploadReservation,
    account_current: Box<dyn Fn() -> bool + Send + Sync>,
    pub(crate) expires: Instant,
    retries: u8,
}

impl CompletedFile {
    pub(crate) fn new(
        intent: PersistedText<'_>,
        upload: UploadedMedia,
        reservation: FileUploadReservation,
        md5: &str,
        sha256: &str,
        current: impl Fn() -> bool + Send + Sync + 'static,
    ) -> Option<Self> {
        let descriptor = &upload.descriptor;
        let size = u64::from(upload.plaintext_bytes);
        let (quality, modern) = file_send::route(size)?;
        if !modern
            || !intent.valid_for(intent.account)
            || intent.content != "文件"
            || !intent.mentions.is_empty()
            || !attachments::valid_name(&upload.file_name)
            || !current()
            || reservation.validate().is_err()
            || descriptor.quality != quality
            || !descriptor.strict_size
            || descriptor.expected_bytes != Some(size)
            || descriptor.expected_md5.as_deref() != Some(md5)
            || descriptor.aes_key.len() != 16
            || descriptor.file_id.is_empty()
            || descriptor.file_id.len() > 8192
            || descriptor.file_id.chars().any(char::is_control)
            || !file_send::digest_shape(sha256)
            || upload.md5 != md5
            || upload.sha256 != sha256
        {
            return None;
        }
        Some(Self {
            operation: intent.operation_id.to_owned(),
            account: intent.account.to_owned(),
            recipient: intent.recipient.to_owned(),
            client_id: intent.client_id,
            created_at: intent.created_at,
            wire_id: format!(
                "{}_{}_{}_xwechat_1",
                intent.recipient, intent.created_at, intent.client_id
            ),
            upload,
            reservation,
            account_current: Box::new(current),
            expires: Instant::now() + LIFETIME,
            retries: 2,
        })
    }

    pub(crate) fn current(&self) -> bool {
        Instant::now() < self.expires && (self.account_current)()
    }

    fn offered(&self) -> bool {
        self.retries > 0 && self.current()
    }

    fn matches(&self, intent: PersistedText<'_>, name: &str, size: u64, sha: &str) -> bool {
        self.offered()
            && intent.valid_for(&self.account)
            && intent.content == "文件"
            && intent.mentions.is_empty()
            && intent.operation_id == self.operation
            && intent.recipient == self.recipient
            && intent.client_id == self.client_id
            && intent.created_at == self.created_at
            && name == self.upload.file_name
            && size == u64::from(self.upload.plaintext_bytes)
            && sha == self.upload.sha256
    }
}

#[derive(Default)]
pub(crate) struct CompletedFiles(Vec<CompletedFile>);

impl CompletedFiles {
    pub(crate) fn put(&mut self, file: CompletedFile) {
        self.0
            .retain(|record| record.offered() && record.operation != file.operation);
        if file.offered() {
            if self.0.len() >= CAPACITY {
                self.0.remove(0);
            }
            self.0.push(file);
        }
    }

    pub(crate) fn offered(
        &self,
        intent: PersistedText<'_>,
        name: &str,
        size: u64,
        sha: &str,
    ) -> bool {
        self.0
            .iter()
            .any(|entry| entry.matches(intent, name, size, sha))
    }

    pub(crate) fn take(
        &mut self,
        intent: PersistedText<'_>,
        name: &str,
        size: u64,
        sha: &str,
    ) -> Option<CompletedFile> {
        self.0.retain(CompletedFile::offered);
        let index = self
            .0
            .iter()
            .position(|entry| entry.matches(intent, name, size, sha))?;
        let mut file = self.0.remove(index);
        file.retries -= 1;
        Some(file)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    };
    use wechat_protocol::media::{MediaDescriptor, MAX_NATIVE_UPLOAD_BYTES};

    #[test]
    fn retained_upload_binds_intent_and_burns_authority_on_final_claim() {
        let operation = "f2c6f04a-f111-4a66-855e-35567146ed81";
        let intent = PersistedText {
            operation_id: operation,
            client_id: crate::text_send::client_id(operation.as_bytes()),
            created_at: 12,
            account: "fixture",
            recipient: "recipient",
            confirmed_recipient: "recipient",
            content: "文件",
            mentions: &[],
        };
        let size = MAX_NATIVE_UPLOAD_BYTES as u64 + 1;
        let (quality, _) = file_send::route(size).unwrap();
        let sha = "f".repeat(64);
        let md5 = "b".repeat(32);
        let upload = UploadedMedia {
            descriptor: MediaDescriptor {
                file_id: "synthetic".into(),
                aes_key: vec![0; 16],
                quality,
                expected_bytes: Some(size),
                expected_md5: Some(md5.clone()),
                strict_size: true,
                expires_at: None,
            },
            plaintext_bytes: size as u32,
            md5: md5.clone(),
            sha256: sha.clone(),
            file_name: "fixture.txt".into(),
            width: None,
            height: None,
        };
        let reservation = FileUploadReservation {
            file_upload_token: "v1_AQ==".into(),
            overwrite_newmsgid: 2,
        };
        let epoch = Arc::new(AtomicBool::new(true));
        let pending = || {
            let epoch = epoch.clone();
            CompletedFile::new(
                intent,
                upload.clone(),
                reservation.clone(),
                &md5,
                &sha,
                move || epoch.load(Ordering::Acquire),
            )
            .unwrap()
        };
        let mut files = CompletedFiles::default();
        files.put(pending());
        assert!(files.offered(intent, "fixture.txt", size, &sha));
        assert!(files.take(intent, "other.txt", size, &sha).is_none());
        assert!(files.take(intent, "fixture.txt", size - 1, &sha).is_none());
        assert!(files
            .take(intent, "fixture.txt", size, &"c".repeat(64))
            .is_none());
        let another_account = PersistedText {
            account: "other",
            ..intent
        };
        assert!(files
            .take(another_account, "fixture.txt", size, &sha)
            .is_none());
        let another_recipient = PersistedText {
            recipient: "other",
            confirmed_recipient: "other",
            ..intent
        };
        assert!(files
            .take(another_recipient, "fixture.txt", size, &sha)
            .is_none());
        let first = files.take(intent, "fixture.txt", size, &sha).unwrap();
        assert!(!files.offered(intent, "fixture.txt", size, &sha));
        assert_eq!(
            first.wire_id,
            format!("recipient_12_{}_xwechat_1", intent.client_id)
        );
        files.put(first); // The first retry failed readback, not final submission.
        let second = files.take(intent, "fixture.txt", size, &sha).unwrap();
        files.put(second);
        assert!(!files.offered(intent, "fixture.txt", size, &sha));
        files.put(pending());
        epoch.store(false, Ordering::Release);
        assert!(files.take(intent, "fixture.txt", size, &sha).is_none());
    }
}
