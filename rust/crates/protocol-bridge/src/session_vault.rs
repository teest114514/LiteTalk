//! App-private storage for previously accepted credentials. A profile slot
//! cannot read another installation or a different endpoint/device binding.
use sha2::{Digest, Sha256};
use std::{
    io::{self, Write},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};
use wechat_protocol::{AccountPersistence, AccountState};
use zeroize::{Zeroize, Zeroizing};

const MAX_BYTES: usize = 512 * 1024;
static ACCESS: Mutex<()> = Mutex::new(());

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum VaultError {
    Missing,
    Unavailable,
    Invalid,
    Cancelled,
}

pub(crate) trait Backend: Send + Sync {
    fn status(&self, slot: &[u8; 64]) -> Result<(), VaultError>;
    fn read(&self, slot: &[u8; 64]) -> Result<Zeroizing<Vec<u8>>, VaultError>;
    fn write(&self, slot: &[u8; 64], value: &[u8]) -> Result<(), VaultError>;
    fn delete(&self, slot: &[u8; 64]) -> Result<(), VaultError>;
}

struct Platform;

#[cfg(target_os = "ios")]
mod apple {
    use super::*;

    extern "C" {
        fn xm_vault_status(slot: *const u8) -> i32;
        fn xm_vault_load(
            slot: *const u8,
            bytes: *mut u8,
            capacity: usize,
            written: *mut usize,
        ) -> i32;
        fn xm_vault_save(slot: *const u8, bytes: *const u8, len: usize) -> i32;
        fn xm_vault_delete(slot: *const u8) -> i32;
    }

    fn status(code: i32) -> Result<(), VaultError> {
        match code {
            0 => Ok(()),
            -25300 => Err(VaultError::Missing), // errSecItemNotFound
            -26275 => Err(VaultError::Invalid), // errSecDecode
            _ => Err(VaultError::Unavailable),
        }
    }

    impl Backend for Platform {
        fn status(&self, slot: &[u8; 64]) -> Result<(), VaultError> {
            status(unsafe { xm_vault_status(slot.as_ptr()) })
        }

        fn read(&self, slot: &[u8; 64]) -> Result<Zeroizing<Vec<u8>>, VaultError> {
            let mut bytes = Zeroizing::new(vec![0; MAX_BYTES]);
            let mut size = 0;
            // The C function copies within this buffer and never retains it.
            status(unsafe {
                xm_vault_load(slot.as_ptr(), bytes.as_mut_ptr(), bytes.len(), &mut size)
            })?;
            if size == 0 || size > bytes.len() {
                return Err(VaultError::Invalid);
            }
            bytes.truncate(size);
            Ok(bytes)
        }

        fn write(&self, slot: &[u8; 64], value: &[u8]) -> Result<(), VaultError> {
            status(unsafe { xm_vault_save(slot.as_ptr(), value.as_ptr(), value.len()) })
        }

        fn delete(&self, slot: &[u8; 64]) -> Result<(), VaultError> {
            status(unsafe { xm_vault_delete(slot.as_ptr()) })
        }
    }
}

#[cfg(not(target_os = "ios"))]
impl Backend for Platform {
    fn status(&self, _: &[u8; 64]) -> Result<(), VaultError> {
        Err(VaultError::Missing)
    }
    fn read(&self, _: &[u8; 64]) -> Result<Zeroizing<Vec<u8>>, VaultError> {
        Err(VaultError::Unavailable)
    }
    fn write(&self, _: &[u8; 64], _: &[u8]) -> Result<(), VaultError> {
        Err(VaultError::Unavailable)
    }
    fn delete(&self, _: &[u8; 64]) -> Result<(), VaultError> {
        Err(VaultError::Unavailable)
    }
}

pub(crate) struct Remembered {
    slot: [u8; 64],
    backend: Arc<dyn Backend>,
    allowed: Arc<AtomicBool>,
    write_enabled: AtomicBool,
}

impl Remembered {
    #[cfg(test)]
    pub(crate) fn same_test_slot(&self, other: &Self) -> bool {
        self.slot == other.slot
    }

    pub(crate) fn new(profile: &[u8], installation: [u8; 16], allowed: Arc<AtomicBool>) -> Self {
        Self::with_backend(profile, installation, allowed, Arc::new(Platform))
    }

    pub(crate) fn with_backend(
        profile: &[u8],
        installation: [u8; 16],
        allowed: Arc<AtomicBool>,
        backend: Arc<dyn Backend>,
    ) -> Self {
        let mut hash = Sha256::new();
        hash.update(b"xiaomei.native-vault.v1\0");
        hash.update(installation);
        hash.update(profile);
        let slot = format!("{:x}", hash.finalize())
            .into_bytes()
            .try_into()
            .expect("SHA-256 hex");
        Self {
            slot,
            backend,
            allowed,
            write_enabled: AtomicBool::new(false),
        }
    }

    pub(crate) fn moments_key(&self, account: &str) -> Result<Zeroizing<Vec<u8>>, VaultError> {
        self.ensure_allowed()?;
        if account.is_empty() || account.len() > 256 || account.contains('\0') {
            return Err(VaultError::Invalid);
        }
        let _access = ACCESS.lock().map_err(|_| VaultError::Unavailable)?;
        self.ensure_allowed()?;
        let mut hash = Sha256::new();
        hash.update(b"xiaomei.moments.archive.key.v1\0");
        hash.update(self.slot);
        hash.update(account.as_bytes());
        let slot: [u8; 64] = format!("{:x}", hash.finalize())
            .into_bytes()
            .try_into()
            .map_err(|_| VaultError::Invalid)?;
        match self.backend.read(&slot) {
            Ok(key) if key.len() == 16 => {
                self.ensure_allowed()?;
                Ok(key)
            }
            Ok(_) => Err(VaultError::Invalid),
            Err(VaultError::Missing) => {
                let key = Zeroizing::new(
                    wechat_protocol::crypto::random::<16>()
                        .map_err(|_| VaultError::Unavailable)?
                        .to_vec(),
                );
                self.backend.write(&slot, &key)?;
                self.ensure_allowed()?;
                Ok(key)
            }
            Err(error) => Err(error),
        }
    }

    fn ensure_allowed(&self) -> Result<(), VaultError> {
        if self.allowed.load(Ordering::Acquire) {
            Ok(())
        } else {
            Err(VaultError::Cancelled)
        }
    }

    pub(crate) fn status(&self) -> Result<(), VaultError> {
        let _access = ACCESS.lock().map_err(|_| VaultError::Unavailable)?;
        self.ensure_allowed()?;
        self.backend.status(&self.slot)
    }

    pub(crate) fn load(&self) -> Result<AccountState, VaultError> {
        let _access = ACCESS.lock().map_err(|_| VaultError::Unavailable)?;
        self.load_locked()
    }

    fn load_locked(&self) -> Result<AccountState, VaultError> {
        self.ensure_allowed()?;
        let bytes = self.backend.read(&self.slot)?;
        if bytes.is_empty() || bytes.len() > MAX_BYTES {
            return Err(VaultError::Invalid);
        }
        let state: AccountState =
            serde_json::from_slice(&bytes).map_err(|_| VaultError::Invalid)?;
        if state.validate().is_err()
            || state.auto_auth_key.is_empty()
            || !state.database_password.is_empty()
            || state.auth_snapshot.update_mask != 0
            || [
                &state.auth_snapshot.response,
                &state.auth_snapshot.auth,
                &state.auth_snapshot.account,
                &state.auth_snapshot.network,
                &state.auth_snapshot.ax_auth,
            ]
            .iter()
            .any(|item| !item.is_empty())
        {
            return Err(VaultError::Invalid);
        }
        self.ensure_allowed()?;
        Ok(state)
    }

    pub(crate) fn enable_updates(&self) -> Result<(), VaultError> {
        self.ensure_allowed()?;
        self.write_enabled.store(true, Ordering::Release);
        Ok(())
    }

    pub(crate) fn remember(&self, state: &AccountState) -> Result<(), VaultError> {
        let _access = ACCESS.lock().map_err(|_| VaultError::Unavailable)?;
        self.ensure_allowed()?;
        self.save(state)?;
        self.enable_updates()
    }

    /// Initial enrollment must never replace any existing physical slot.
    pub(crate) fn remember_new(&self, state: &AccountState) -> Result<(), VaultError> {
        let _access = ACCESS.lock().map_err(|_| VaultError::Unavailable)?;
        self.ensure_allowed()?;
        match self.backend.status(&self.slot) {
            Err(VaultError::Missing) => (),
            Err(error) => return Err(error),
            Ok(()) => return Err(VaultError::Invalid),
        }
        self.save(state)?;
        self.enable_updates()
    }

    /// A late confirmation or service rejection must not overwrite or erase
    /// a record that was forgotten or changed while the request was pending.
    fn require_current(&self, previous: &AccountState) -> Result<(), VaultError> {
        let current = self.load_locked()?;
        if !same_device(&current, previous)
            || current.auto_auth_key != previous.auto_auth_key
            || current.cookie != previous.cookie
            || current.key_info != previous.key_info
            || current.session_key != previous.session_key
            || current.request_key != previous.request_key
            || current.response_key != previous.response_key
            || current.long_host != previous.long_host
            || current.short_host != previous.short_host
        {
            return Err(VaultError::Cancelled);
        }
        Ok(())
    }

    pub(crate) fn check_device_approval(&self, previous: &AccountState) -> Result<(), VaultError> {
        let _access = ACCESS.lock().map_err(|_| VaultError::Unavailable)?;
        self.require_current(previous)
    }

    pub(crate) fn replace_after_device_approval(
        &self,
        previous: &AccountState,
        accepted: &AccountState,
    ) -> Result<(), VaultError> {
        let _access = ACCESS.lock().map_err(|_| VaultError::Unavailable)?;
        self.require_current(previous)?;
        if !same_device(previous, accepted) {
            return Err(VaultError::Cancelled);
        }
        self.save(accepted)?;
        self.enable_updates()
    }

    pub(crate) fn forget_rejected_device(&self, previous: &AccountState) -> Result<(), VaultError> {
        let _access = ACCESS.lock().map_err(|_| VaultError::Unavailable)?;
        self.require_current(previous)?;
        self.ensure_allowed()?;
        self.delete_locked()
    }

    pub(crate) fn forget(&self) -> Result<(), VaultError> {
        let _access = ACCESS.lock().map_err(|_| VaultError::Unavailable)?;
        self.ensure_allowed()?;
        self.delete_locked()
    }

    fn delete_locked(&self) -> Result<(), VaultError> {
        self.write_enabled.store(false, Ordering::Release);
        match self.backend.delete(&self.slot) {
            Ok(()) | Err(VaultError::Missing) => Ok(()),
            Err(error) => Err(error),
        }
    }

    fn save(&self, state: &AccountState) -> Result<(), VaultError> {
        if state.validate().is_err() || state.auto_auth_key.is_empty() {
            return Err(VaultError::Invalid);
        }
        let mut portable = state.clone();
        // The raw auth response can also contain the desktop database secret.
        // A fresh accepted renewal supplies its own response and policy.
        portable.database_password.zeroize();
        portable.database_password.clear();
        portable.auth_snapshot = Default::default();
        let mut bytes = Bounded(Zeroizing::new(Vec::with_capacity(MAX_BYTES)));
        serde_json::to_writer(&mut bytes, &portable).map_err(|_| VaultError::Invalid)?;
        self.ensure_allowed()?;
        self.backend.write(&self.slot, &bytes.0)
    }
}

pub(crate) fn same_device(previous: &AccountState, accepted: &AccountState) -> bool {
    previous.own_username == accepted.own_username
        && previous.uin == accepted.uin
        && previous.device.device_id == accepted.device.device_id
        && previous.device.device_type == accepted.device.device_type
        && previous.device.client_version == accepted.device.client_version
}

impl AccountPersistence for Remembered {
    fn persist(&self, previous: &AccountState, accepted: &AccountState) -> anyhow::Result<()> {
        let _access = ACCESS
            .lock()
            .map_err(|_| anyhow::anyhow!("Device vault unavailable"))?;
        if !self.write_enabled.load(Ordering::Acquire) {
            return Ok(());
        }
        anyhow::ensure!(
            same_device(previous, accepted),
            "Device vault account changed"
        );
        self.save(accepted)
            .map_err(|_| anyhow::anyhow!("Device vault could not update"))
    }
}

struct Bounded(Zeroizing<Vec<u8>>);

impl Write for Bounded {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if bytes.len() > MAX_BYTES.saturating_sub(self.0.len()) {
            return Err(io::ErrorKind::InvalidData.into());
        }
        self.0.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::collections::BTreeMap;
    use wechat_protocol::{protobuf as pb, DeviceProfile, NativeOptions};

    #[derive(Default)]
    pub(crate) struct Memory(Mutex<BTreeMap<[u8; 64], Zeroizing<Vec<u8>>>>);

    impl Memory {
        pub(crate) fn corrupt_record(&self) {
            let mut rows = self.0.lock().unwrap();
            assert_eq!(rows.len(), 1);
            *rows.values_mut().next().unwrap() = Zeroizing::new(b"invalid".to_vec());
        }
    }

    impl Backend for Memory {
        fn status(&self, slot: &[u8; 64]) -> Result<(), VaultError> {
            self.0
                .lock()
                .unwrap()
                .contains_key(slot)
                .then_some(())
                .ok_or(VaultError::Missing)
        }
        fn read(&self, slot: &[u8; 64]) -> Result<Zeroizing<Vec<u8>>, VaultError> {
            self.0
                .lock()
                .unwrap()
                .get(slot)
                .cloned()
                .ok_or(VaultError::Missing)
        }
        fn write(&self, slot: &[u8; 64], value: &[u8]) -> Result<(), VaultError> {
            self.0
                .lock()
                .unwrap()
                .insert(*slot, Zeroizing::new(value.to_vec()));
            Ok(())
        }
        fn delete(&self, slot: &[u8; 64]) -> Result<(), VaultError> {
            self.0
                .lock()
                .unwrap()
                .remove(slot)
                .map(|_| ())
                .ok_or(VaultError::Missing)
        }
    }

    pub(crate) fn accepted() -> AccountState {
        let options = NativeOptions::default();
        let mut auth_snapshot = wechat_protocol::AuthSnapshot::default();
        auth_snapshot.response.extend([9; 128]);
        auth_snapshot.auth.extend([9; 64]);
        AccountState {
            schema: 1,
            device: DeviceProfile {
                device_id: b"abcdefghijklmnop".to_vec(),
                client_version: -227271398,
                device_type: "synthetic".into(),
            },
            uin: 1,
            own_username: "fixture".into(),
            cookie: vec![],
            session_key: vec![1; 16],
            request_key: vec![],
            response_key: vec![],
            auto_auth_key: pb::message(&[
                pb::bytes(1, &pb::buffer(&[7; 32])),
                pb::bytes(2, &pb::buffer(&[8; 16])),
            ])
            .unwrap(),
            key_info: vec![3; 16],
            database_password: vec![9; 32],
            auth_snapshot,
            long_host: options.long_host,
            short_host: options.short_host,
        }
    }

    #[test]
    fn moments_archive_key_is_stable_scoped_and_revocable() {
        let backend = Arc::new(Memory::default());
        let allowed = Arc::new(AtomicBool::new(true));
        let vault = |profile: &[u8], id: u8| {
            Remembered::with_backend(profile, [id; 16], allowed.clone(), backend.clone())
        };
        let owner = vault(b"fixture_profile", 1);
        let key = owner.moments_key("fixture_account").unwrap();
        assert_eq!(key.len(), 16);
        assert_eq!(*key, *owner.moments_key("fixture_account").unwrap());
        assert_ne!(*key, *owner.moments_key("other_account").unwrap());
        assert_ne!(
            *key,
            *vault(b"other_profile", 1)
                .moments_key("fixture_account")
                .unwrap()
        );
        assert_ne!(
            *key,
            *vault(b"fixture_profile", 2)
                .moments_key("fixture_account")
                .unwrap()
        );
        let iv = [5; 12];
        let aad = b"moments-record-v1\0fixture_account\x00100";
        let (cipher, tag) =
            wechat_protocol::crypto::gcm_seal(&key, &iv, aad, b"synthetic archive").unwrap();
        assert_eq!(
            wechat_protocol::crypto::gcm_open(&key, &iv, aad, &cipher, &tag).unwrap(),
            b"synthetic archive"
        );
        assert!(
            wechat_protocol::crypto::gcm_open(&key, &iv, b"another object", &cipher, &tag).is_err()
        );
        let mut bad_tag = tag;
        bad_tag[0] ^= 1;
        assert!(wechat_protocol::crypto::gcm_open(&key, &iv, aad, &cipher, &bad_tag).is_err());
        allowed.store(false, Ordering::Release);
        assert!(matches!(
            owner.moments_key("fixture_account"),
            Err(VaultError::Cancelled)
        ));
    }

    #[test]
    fn device_vault_is_opt_in_scoped_and_deletes_without_restoring() {
        let backend = Arc::new(Memory::default());
        let allowed = Arc::new(AtomicBool::new(true));
        let vault = |profile: &[u8], id: u8| {
            Remembered::with_backend(profile, [id; 16], allowed.clone(), backend.clone())
        };
        let owner = vault(b"approved-profile", 1);
        let before = accepted();
        let mut next = before.clone();
        next.cookie = vec![4; 15];

        owner.persist(&before, &next).unwrap();
        assert_eq!(owner.status(), Err(VaultError::Missing));
        owner.remember(&before).unwrap();
        let loaded = owner.load().unwrap();
        assert_eq!(loaded.own_username, before.own_username);
        assert_eq!(loaded.auto_auth_key, before.auto_auth_key);
        assert!(loaded.database_password.is_empty());
        assert!(loaded.auth_snapshot.response.is_empty() && loaded.auth_snapshot.auth.is_empty());
        assert_eq!(owner.status(), Ok(()));
        assert_eq!(
            vault(b"approved-profile", 2).status(),
            Err(VaultError::Missing)
        );
        assert_eq!(
            vault(b"changed-profile", 1).status(),
            Err(VaultError::Missing)
        );

        let mut wrong = next.clone();
        wrong.uin += 1;
        assert!(owner.persist(&before, &wrong).is_err());
        assert_eq!(owner.load().unwrap().cookie, before.cookie);
        owner.persist(&before, &next).unwrap();
        assert_eq!(owner.load().unwrap().cookie, next.cookie);
        owner.forget().unwrap();
        owner.forget().unwrap();
        owner.persist(&before, &next).unwrap();
        assert_eq!(owner.status(), Err(VaultError::Missing));
        allowed.store(false, Ordering::Release);
        assert_eq!(owner.remember(&before), Err(VaultError::Cancelled));
        assert_eq!(owner.forget(), Err(VaultError::Cancelled));
    }

    #[test]
    fn direct_discovery_vault_cannot_overwrite_an_existing_slot() {
        let backend = Arc::new(Memory::default());
        let owner = Remembered::with_backend(
            b"verified-phone-route",
            [4; 16],
            Arc::new(AtomicBool::new(true)),
            backend.clone(),
        );
        let original = accepted();
        owner.remember_new(&original).unwrap();
        let slot_before = backend.read(&owner.slot).unwrap();
        let mut replacement = original.clone();
        replacement.cookie = vec![4; 15];
        assert_eq!(owner.remember_new(&replacement), Err(VaultError::Invalid));
        assert_eq!(&*backend.read(&owner.slot).unwrap(), &*slot_before);
        assert_eq!(owner.load().unwrap().cookie, original.cookie);
    }

    #[test]
    fn saved_device_approval_only_replaces_the_current_matching_record() {
        let backend = Arc::new(Memory::default());
        let vault = Remembered::with_backend(
            b"approval-fixture",
            [3; 16],
            Arc::new(AtomicBool::new(true)),
            backend,
        );
        let first = accepted();
        vault.remember(&first).unwrap();
        let before = vault.load().unwrap();
        let mut approved = before.clone();
        approved.session_key[0] ^= 1;
        let mut wrong = approved.clone();
        wrong.uin += 1;
        assert_eq!(
            vault.replace_after_device_approval(&before, &wrong),
            Err(VaultError::Cancelled)
        );
        wrong = approved.clone();
        wrong.device.device_id[0] ^= 1;
        assert_eq!(
            vault.replace_after_device_approval(&before, &wrong),
            Err(VaultError::Cancelled)
        );
        assert_eq!(vault.load().unwrap().session_key, before.session_key);
        vault
            .replace_after_device_approval(&before, &approved)
            .unwrap();
        assert_eq!(vault.load().unwrap().session_key, approved.session_key);
        assert_eq!(
            vault.forget_rejected_device(&before),
            Err(VaultError::Cancelled)
        );
        vault.forget().unwrap();
        assert_eq!(
            vault.replace_after_device_approval(&approved, &first),
            Err(VaultError::Missing)
        );
        assert_eq!(vault.status(), Err(VaultError::Missing));
    }

    #[test]
    fn device_vault_rejects_corrupt_oversize_and_nonrenewable_records() {
        let backend = Arc::new(Memory::default());
        let owner = Remembered::with_backend(
            b"fixture",
            [5; 16],
            Arc::new(AtomicBool::new(true)),
            backend.clone(),
        );
        let mut invalid = accepted();
        invalid.auto_auth_key.clear();
        assert_eq!(owner.remember(&invalid), Err(VaultError::Invalid));
        invalid = accepted();
        invalid.key_info = vec![33; MAX_BYTES];
        assert_eq!(owner.remember(&invalid), Err(VaultError::Invalid));
        for raw in [b"{\"schema\":1}".to_vec(), vec![0; MAX_BYTES + 1]] {
            backend.write(&owner.slot, &raw).unwrap();
            assert!(matches!(owner.load(), Err(VaultError::Invalid)));
        }
    }
}
