//! Per-account storage and sample validation for locally supplied image keys.

use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    cmp::Reverse,
    collections::BinaryHeap,
    fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
    time::SystemTime,
};
use zeroize::Zeroizing;

const MAX_KEY_FILE_BYTES: u64 = 16 * 1024;
const MAX_TEMPLATE_BYTES: u64 = 8 * 1024 * 1024;
const MAX_DIRECTORY_ENTRIES: usize = 25_000;
const RECENT_TEMPLATE_LIMIT: usize = 100;

/// A locally supplied image key and its profile binding. Not a wire type.
pub struct SavedImageKey {
    pub img_key: Zeroizing<String>,
    pub xor_key: Option<u8>,
    pub data_dir: String,
    pub method: String,
    pub updated_at: String,
}

#[derive(Deserialize)]
struct SavedImageKeyRecord {
    #[serde(deserialize_with = "deserialize_secret")]
    img_key: Zeroizing<String>,
    xor_key: Option<u8>,
    data_dir: String,
    method: String,
    updated_at: String,
}

fn deserialize_secret<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Zeroizing<String>, D::Error> {
    String::deserialize(deserializer).map(Zeroizing::new)
}

fn image_key_path(store_root: &Path, account_id: &str) -> Option<PathBuf> {
    if account_id.is_empty()
        || account_id.len() > 64
        || !account_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    {
        return None;
    }
    Some(
        store_root
            .join("accounts")
            .join(account_id)
            .join("agent/wcdb_image_key.json"),
    )
}

/// Load an owner-only key file. Invalid, missing, or unreadable files are not used.
pub fn load_saved_image_key(store_root: &Path, account_id: &str) -> Option<SavedImageKey> {
    let path = image_key_path(store_root, account_id)?;
    if !fs::symlink_metadata(&path).ok()?.is_file()
        || !wechat_platform::private_path(path.parent()?).ok()?
    {
        return None;
    }
    let file = wechat_platform::OpenOptions::new()
        .read(true)
        .open(path)
        .ok()?;
    if !file.metadata().ok()?.is_file() || !wechat_platform::private_file(&file).ok()? {
        return None;
    }
    let mut raw = Zeroizing::new(Vec::new());
    file.take(MAX_KEY_FILE_BYTES + 1)
        .read_to_end(&mut raw)
        .ok()?;
    if raw.len() as u64 > MAX_KEY_FILE_BYTES {
        return None;
    }
    let record: SavedImageKeyRecord = serde_json::from_slice(&raw).ok()?;
    if record.img_key.len() < 16 || record.data_dir.is_empty() {
        return None;
    }
    Some(SavedImageKey {
        img_key: record.img_key,
        xor_key: record.xor_key,
        data_dir: record.data_dir,
        method: record.method,
        updated_at: record.updated_at,
    })
}

/// Save an image key supplied by a local caller, atomically replacing any previous record.
pub fn save_image_key(
    store_root: &Path,
    account_id: &str,
    data_dir: &Path,
    img_key: &str,
    xor_key: Option<u8>,
    method: &str,
) -> Result<()> {
    write_image_key(
        store_root, account_id, data_dir, img_key, xor_key, method, true,
    )
}

pub(crate) fn import_image_key(
    store_root: &Path,
    account_id: &str,
    data_dir: &Path,
    img_key: &str,
) -> Result<()> {
    write_image_key(
        store_root, account_id, data_dir, img_key, None, "chatlog", false,
    )
}

fn write_image_key(
    store_root: &Path,
    account_id: &str,
    data_dir: &Path,
    img_key: &str,
    xor_key: Option<u8>,
    method: &str,
    replace: bool,
) -> Result<()> {
    #[derive(Serialize)]
    struct ImageKeyFile<'a> {
        img_key: &'a str,
        xor_key: Option<u8>,
        data_dir: &'a str,
        method: &'a str,
        updated_at: String,
    }

    let path = image_key_path(store_root, account_id).context("invalid local account ID")?;
    let parent = path
        .parent()
        .context("image key file needs a parent directory")?;
    let data_dir = data_dir
        .to_str()
        .filter(|dir| !dir.is_empty())
        .context("invalid image key data directory")?;
    if img_key.len() < 16 {
        bail!("image key must contain at least 16 bytes");
    }
    let payload = Zeroizing::new(serde_json::to_vec(&ImageKeyFile {
        img_key,
        xor_key,
        data_dir,
        method,
        updated_at: chrono::Utc::now().to_rfc3339(),
    })?);
    if payload.len() as u64 > MAX_KEY_FILE_BYTES {
        bail!("image key record exceeds the size limit");
    }
    wechat_platform::private_dir(parent)?;
    let mut tmp = wechat_platform::private_tempfile_in(parent, ".wcdb-image-key-")?;
    tmp.write_all(&payload)?;
    tmp.as_file().sync_all()?;
    let result = if replace {
        tmp.persist(&path)
    } else {
        tmp.persist_noclobber(&path)
    };
    match result {
        Ok(_) => wechat_platform::sync_dir(parent)?,
        Err(err) if !replace && err.error.kind() == io::ErrorKind::AlreadyExists => {}
        Err(err) => return Err(err.error.into()),
    }
    Ok(())
}

/// Select a format 2 thumbnail for a read-only key check. Sample the latest
/// thumbnails within a bounded walk, without following links or opening other file types.
pub(crate) fn find_v4_image_template(data_dir: &Path) -> Option<Vec<u8>> {
    let mut pending = vec![data_dir.to_path_buf()];
    let mut recent = BinaryHeap::new();
    let mut budget = MAX_DIRECTORY_ENTRIES;
    'walk: while let Some(dir) = pending.pop() {
        let Ok(iter) = fs::read_dir(dir) else {
            continue;
        };
        for result in iter {
            if budget == 0 {
                break 'walk;
            }
            budget -= 1;
            let Ok(entry) = result else {
                continue;
            };
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            if kind.is_dir() {
                pending.push(entry.path());
            } else if kind.is_file()
                && entry
                    .file_name()
                    .to_str()
                    .is_some_and(|name| name.to_ascii_lowercase().ends_with("_t.dat"))
            {
                let Ok(meta) = entry.metadata() else {
                    continue;
                };
                if (31..=MAX_TEMPLATE_BYTES).contains(&meta.len()) {
                    recent.push(Reverse((
                        meta.modified().unwrap_or(SystemTime::UNIX_EPOCH),
                        entry.path(),
                    )));
                    if recent.len() > RECENT_TEMPLATE_LIMIT {
                        recent.pop();
                    }
                }
            }
        }
    }
    for Reverse((_, path)) in recent.into_sorted_vec() {
        let Ok(mut file) = wechat_platform::OpenOptions::new().read(true).open(path) else {
            continue;
        };
        let mut prefix = [0; 31];
        if file.read_exact(&mut prefix).is_err()
            || !prefix.starts_with(&crate::media::V4_FORMAT2_HEADER)
        {
            continue;
        }
        let mut data = prefix.to_vec();
        if file
            .take(MAX_TEMPLATE_BYTES + 1 - prefix.len() as u64)
            .read_to_end(&mut data)
            .is_ok()
            && data.len() as u64 <= MAX_TEMPLATE_BYTES
            && crate::media::v4_payload_lengths(&data).is_ok()
        {
            return Some(data);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saved_image_key_is_private_and_import_does_not_replace_it() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        save_image_key(root, "one", root, "0123456789ABCDEF", Some(11), "local").unwrap();
        let file = image_key_path(root, "one").unwrap();
        assert!(wechat_platform::private_path(&file).unwrap());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(&file).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }

        import_image_key(root, "one", root, "fedcba9876543210").unwrap();
        let record = load_saved_image_key(root, "one").unwrap();
        assert_eq!(record.img_key.as_str(), "0123456789ABCDEF");
        assert_eq!(record.xor_key, Some(11));
        assert_eq!(Path::new(&record.data_dir), root);
        assert_eq!(record.method, "local");
        assert!(chrono::DateTime::parse_from_rfc3339(&record.updated_at).is_ok());
        assert!(load_saved_image_key(root, "../one").is_none());
        assert!(load_saved_image_key(root, "two").is_none());
    }

    #[cfg(unix)]
    #[test]
    fn rejects_symlink_and_non_private_key_files() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        save_image_key(root, "one", root, "0123456789ABCDEF", None, "local").unwrap();
        let file = image_key_path(root, "one").unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(load_saved_image_key(root, "one").is_none());
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
        let moved = file.with_extension("old");
        fs::rename(&file, &moved).unwrap();
        symlink(&moved, &file).unwrap();
        assert!(load_saved_image_key(root, "one").is_none());
    }

    #[test]
    fn template_requires_valid_v4_format2_lengths() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        let mut data = [0; 31];
        data[..6].copy_from_slice(&crate::media::V4_FORMAT2_HEADER);
        fs::write(root.join("not-a-thumbnail.dat"), data).unwrap();
        let path = root.join("sample_T.DAT");
        data[10] = 2;
        fs::write(&path, data).unwrap();
        assert!(find_v4_image_template(root).is_none());
        data[10] = 0;
        fs::write(path, data).unwrap();
        assert_eq!(
            find_v4_image_template(root).as_deref(),
            Some(data.as_slice())
        );
    }
}
