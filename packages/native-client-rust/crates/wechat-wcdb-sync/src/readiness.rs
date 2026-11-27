//! Read-only status for keys already supplied through local configuration.

use crate::{
    image_key::{find_v4_image_template, load_saved_image_key},
    keys::{
        discover_img_key_for_data_dir, discover_macos_wechat_data_dirs, inspect_database_coverage,
        load_all_keys_json, matches_wechat_account_id,
    },
    media::image_template_verifies,
    WcdbSyncStore,
};
use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// Coverage of the configured database key file for the selected local profile.
#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WcdbDatabaseKeyState {
    /// Whether the configured file contains any usable key entries.
    pub present: bool,
    /// Number of databases whose first page passed verification with their mapped key.
    #[ts(type = "number")]
    pub verified_databases: usize,
    /// Number of regular database files found under the profile's database directory.
    #[ts(type = "number")]
    pub total_databases: usize,
    /// Path of the configured key file, if applicable to the selected profile.
    pub keys_file: Option<String>,
}

/// Result of checking the locally supplied image key against one thumbnail sample.
#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WcdbImageKeyState {
    /// Whether an image key is available from local configuration.
    pub present: bool,
    /// Whether the supplied key was validated on the sample.
    pub verified: bool,
    /// Local source of the key, never the key itself.
    pub method: Option<String>,
    /// Whether the bounded search found a V4 Format 2 thumbnail.
    pub template_available: bool,
    /// When the per-account record was saved, if available.
    pub updated_at: Option<String>,
}

/// Local key readiness for an account. Contains metadata only.
#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WcdbKeyReadiness {
    /// Operating system on which the daemon is running.
    pub platform: String,
    /// Account's selected local data directory, if configured or discovered.
    pub data_dir: Option<String>,
    /// Status and first-page coverage of the database key file.
    pub database_key: WcdbDatabaseKeyState,
    /// Status of the image key and its sample check.
    pub image_key: WcdbImageKeyState,
    /// Next steps for configuring or validating existing local key files.
    pub guidance: Vec<String>,
}

pub(crate) fn resolve_data_dir(
    configured_dir: Option<&Path>,
    own_username: Option<&str>,
    requested_data_dir: Option<&Path>,
) -> Result<Option<PathBuf>> {
    let configured_match = configured_dir
        .filter(|configured| requested_data_dir.is_none_or(|requested| requested == *configured));
    let data_dir = if let Some(dir) = configured_match {
        Some(dir.to_path_buf())
    } else {
        let mut matching = own_username
            .map(str::trim)
            .filter(|own| !own.is_empty())
            .map(|own| {
                discover_macos_wechat_data_dirs()
                    .into_iter()
                    .filter(|dir| {
                        std::fs::symlink_metadata(dir).is_ok_and(|meta| meta.is_dir())
                            && dir
                                .file_name()
                                .and_then(|name| name.to_str())
                                .is_some_and(|name| matches_wechat_account_id(own, name))
                    })
                    .collect::<Vec<PathBuf>>()
            })
            .unwrap_or_default();

        if let Some(requested) = requested_data_dir {
            let Some(dir) = matching.into_iter().find(|dir| dir == requested) else {
                bail!("wcdb_source_not_allowed");
            };
            Some(dir)
        } else if matching.len() == 1 {
            matching.pop()
        } else {
            None
        }
    };
    Ok(data_dir)
}

pub(crate) fn key_readiness(
    store_root: &Path,
    account: &str,
    own_username: Option<&str>,
    requested_data_dir: Option<&Path>,
) -> Result<WcdbKeyReadiness> {
    let config = WcdbSyncStore::read_existing_config(store_root, account)?;
    let configured_dir = config.as_ref().map(|cfg| Path::new(&cfg.native_data_dir));
    let data_dir = resolve_data_dir(configured_dir, own_username, requested_data_dir)?;
    let keys_file = config
        .as_ref()
        .filter(|cfg| data_dir.as_deref() == Some(Path::new(&cfg.native_data_dir)))
        .map(|cfg| cfg.keys_file.clone());
    let keys = keys_file
        .as_deref()
        .and_then(|file| load_all_keys_json(Path::new(file)).ok())
        .unwrap_or_default();
    let (verified_databases, total_databases) = data_dir
        .as_deref()
        .map(|dir| inspect_database_coverage(dir, &keys))
        .unwrap_or_default();

    let image_key = data_dir
        .as_deref()
        .map(|dir| inspect_image_key(store_root, account, dir))
        .unwrap_or(WcdbImageKeyState {
            present: false,
            verified: false,
            method: None,
            template_available: false,
            updated_at: None,
        });
    let mut guidance = Vec::new();
    if data_dir.is_none() {
        guidance.push("Configure the local WCDB profile for this account.".to_owned());
    } else {
        if keys.is_empty() {
            guidance.push("Configure a local database key file for this profile.".to_owned());
        } else if total_databases == 0 {
            guidance.push(
                "No databases were found. Check that the profile's database directory is readable."
                    .to_owned(),
            );
        } else if verified_databases < total_databases {
            guidance.push("Some databases did not verify. Check the key file and database access for this profile.".to_owned());
        }
        if !image_key.present {
            guidance
                .push("Supply an image key through the account's local configuration.".to_owned());
        } else if !image_key.template_available {
            guidance.push("No V4 Format 2 thumbnail was found in the sample. Open an image in WeChat and check again.".to_owned());
        } else if !image_key.verified {
            guidance.push("The image key did not verify on the sampled thumbnail. Check the local key and image settings.".to_owned());
        }
    }

    Ok(WcdbKeyReadiness {
        platform: std::env::consts::OS.to_owned(),
        data_dir: data_dir.map(|dir| dir.display().to_string()),
        database_key: WcdbDatabaseKeyState {
            present: !keys.is_empty(),
            verified_databases,
            total_databases,
            keys_file,
        },
        image_key,
        guidance,
    })
}

fn inspect_image_key(store_root: &Path, account: &str, dir: &Path) -> WcdbImageKeyState {
    let saved =
        load_saved_image_key(store_root, account).filter(|key| Path::new(&key.data_dir) == dir);
    let fallback = saved
        .is_none()
        .then(|| discover_img_key_for_data_dir(dir))
        .flatten();
    let img_key = saved
        .as_ref()
        .map(|key| key.img_key.as_str())
        .or_else(|| fallback.as_ref().map(|key| key.as_str()));
    let template = find_v4_image_template(dir);
    let verified = template.as_ref().zip(img_key).is_some_and(|(data, key)| {
        image_template_verifies(data, key, saved.as_ref().and_then(|key| key.xor_key))
    });
    let method = if let Some(key) = &saved {
        Some(
            if key.method == "chatlog" {
                "chatlog"
            } else {
                "local"
            }
            .to_owned(),
        )
    } else {
        fallback.as_ref().map(|_| "chatlog".to_owned())
    };
    WcdbImageKeyState {
        present: img_key.is_some(),
        verified,
        method,
        template_available: template.is_some(),
        updated_at: saved.as_ref().and_then(|key| {
            chrono::DateTime::parse_from_rfc3339(&key.updated_at)
                .ok()
                .map(|time| time.to_rfc3339())
        }),
    }
}
