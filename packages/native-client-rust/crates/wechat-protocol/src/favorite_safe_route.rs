//! Admission for the verified basic routings for a small HTML note.
//! This is separate from routing and packet profiles for chat attachments.
use crate::{media, protobuf as p, AccountState, Service, ServiceRejected};
use anyhow::{ensure, Result};
use std::{collections::BTreeMap, net::Ipv4Addr};

const MAX_BOOTSTRAP: usize = 512 * 1024;
const MAX_TABLE: usize = 256 * 1024;
const UPLOAD: [u32; 4] = [2, 10, 10001, 1];
const VIDEO_UPLOAD: [u32; 4] = [2, 10, 10002, 1];
const DOWNLOAD: [u32; 4] = [2, 10, 10001, 2];
const VIDEO_DOWNLOAD: [u32; 4] = [2, 10, 10002, 2];
const SIGHT_DOWNLOAD: [u32; 4] = [2, 10, 6, 2];

/// Authenticated safe-route configuration for the basic HTML packet family.
/// A successfully decoded route is not authorization to upload or evidence of
/// a completed safe handshake. No ordinary or plaintext fallback is produced.
pub struct FavoriteSafeRoute {
    config: media::CdnConfig,
    predicates: [u32; 4],
    filetype: u32,
}

/// Account-bound safe TLS HTTP Pipeline route for an original Favorite read.
/// A download may not consume an upload or ordinary CDN route.
pub struct FavoriteReadRoute {
    config: media::CdnConfig,
    predicates: [u32; 4],
    filetype: u32,
}

impl FavoriteSafeRoute {
    /// Current account-bound safe CDN identity and authenticated TLS front
    /// addresses. Keep this object in the native transport, not application UI.
    pub fn config(&self) -> &media::CdnConfig {
        &self.config
    }

    /// Exact selector fields of the matching signed-priority rule. A zero is
    /// the server's wildcard, not a locally substituted selector.
    pub fn matched_predicates(&self) -> [u32; 4] {
        self.predicates
    }

    /// Exact storage file type selected for this safe upload.
    pub fn filetype(&self) -> u32 {
        self.filetype
    }
}

impl FavoriteReadRoute {
    /// TLS front and selected credential for a Favorite original read only.
    pub fn config(&self) -> &media::CdnConfig {
        &self.config
    }

    /// Exact selector fields of the selected safe download rule.
    pub fn matched_predicates(&self) -> [u32; 4] {
        self.predicates
    }

    /// Exact proved file type for this read, not the rule's wildcard.
    pub fn filetype(&self) -> u32 {
        self.filetype
    }
}

pub(crate) fn decode(raw: &[u8], account: &AccountState) -> Result<FavoriteSafeRoute> {
    decode_upload(raw, account, false)
}

pub(crate) fn decode_upload(
    raw: &[u8],
    account: &AccountState,
    video: bool,
) -> Result<FavoriteSafeRoute> {
    let expected = if video { VIDEO_UPLOAD } else { UPLOAD };
    let (config, predicates) = decode_for(raw, account, expected)?;
    if video {
        ensure!(
            predicates[2] == expected[2],
            "No explicit Favorite video upload route"
        );
    }
    Ok(FavoriteSafeRoute {
        config,
        predicates,
        filetype: expected[2],
    })
}

#[cfg(test)]
pub(crate) fn packet_test_route(filetype: u32, version: u32) -> FavoriteSafeRoute {
    FavoriteSafeRoute {
        predicates: [2, 10, filetype, 1],
        filetype,
        config: media::CdnConfig {
            version,
            uin: 7,
            client_version: 11,
            client_os_type: "fixture".into(),
            auth_key: b"synthetic".to_vec(),
            front_id: 1,
            server_ips: vec![Ipv4Addr::new(1, 1, 1, 1), Ipv4Addr::new(8, 8, 8, 8)],
            location: Some(media::CdnLocation {
                province: 0,
                city: 0,
                isp: 0,
            }),
        },
    }
}

pub(crate) fn decode_read(
    raw: &[u8],
    account: &AccountState,
    video: bool,
) -> Result<FavoriteReadRoute> {
    let selector = if video { VIDEO_DOWNLOAD } else { DOWNLOAD };
    let (config, predicates) = decode_for(raw, account, selector)?;
    Ok(FavoriteReadRoute {
        config,
        predicates,
        filetype: selector[2],
    })
}

pub(crate) fn decode_sight_read(raw: &[u8], account: &AccountState) -> Result<FavoriteReadRoute> {
    let (config, predicates) = decode_for(raw, account, SIGHT_DOWNLOAD)?;
    // The signed-priority winner must authorize this specific lane. Do not
    // skip a stronger or tied wildcard to pick a weaker exact-looking rule.
    ensure!(
        predicates == SIGHT_DOWNLOAD,
        "No exact Favorite short-video download route"
    );
    Ok(FavoriteReadRoute {
        config,
        predicates,
        filetype: SIGHT_DOWNLOAD[2],
    })
}

fn decode_for(
    raw: &[u8],
    account: &AccountState,
    expected: [u32; 4],
) -> Result<(media::CdnConfig, [u32; 4])> {
    ensure!(
        raw.len() <= MAX_BOOTSTRAP,
        "Favorite safe bootstrap exceeds budget"
    );
    let response = p::decode(raw)?;
    ServiceRejected::check(Service::CdnBootstrap, p::base_code(&response)?)?;
    let group = p::decode(p::data(&response, 2)?)?;
    let version = number(&group, 1)?;
    let account_uin = number(&group, 2)?;
    ensure!(
        version != 0 && account_uin != 0 && account_uin == account.uin,
        "Favorite safe bootstrap account mismatch"
    );
    // The HTTP Pipeline factory sets safeproto before generating the actual
    // connection address. Both operations consume the safe arena while the
    // fourth rule predicate still distinguishes upload from download.
    let safe_group = p::decode(p::data(&response, 7)?)?;
    let uin = number(&safe_group, 2)?;
    ensure!(
        number(&safe_group, 1)? == version && uin != 0,
        "Invalid favorite safe group identity"
    );
    let group_auth = zeroize::Zeroizing::new(p::unbuffer(p::data(&safe_group, 8)?)?);
    ensure!(
        (1..=65536).contains(&group_auth.len()),
        "Invalid favorite safe group credential"
    );

    let decoded = p::unbuffer(p::data(&response, 6)?)?;
    ensure!(
        (1..=MAX_TABLE).contains(&decoded.len()),
        "Invalid favorite safe route table size"
    );
    let table = p::decode(&decoded)?;
    ensure!(
        number(&table, 1)? == version && number(&table, 2)? == uin,
        "Favorite table identity mismatch"
    );
    // Extended/cold routing and newer matching constraints are unlike ordinary
    // selection. Do not ignore their presence or fall back to a different table.
    ensure!(
        table.iter().all(|f| (1..=9).contains(&f.number)),
        "Extended favorite safe routing is unsupported"
    );
    // The IPv4 report is a scalar diagnostic, not a dial context. A textual
    // dial target, IPv6 rows, and cold/extension tables remain out of scope.
    let _ = optional_number(&table, 9)?;
    // Active cross-table dialing context is not the bounded direct route.
    if let Some(other) = p::optional_data(&response, 5)? {
        let other = p::unbuffer(other)?;
        ensure!(
            other.len() <= MAX_TABLE,
            "Favorite alternate table exceeds budget"
        );
        let other = p::decode(&other)?;
        for number in [11, 15] {
            ensure!(
                p::optional_data(&other, number)?.is_none_or(|v| v.is_empty()),
                "Inherited favorite dialing policy is unsupported"
            );
        }
    }

    let mut winner = None::<(i32, u32, [u32; 4], bool)>;
    for encoded in rows(&table, 8, 512)? {
        let rule = p::decode(encoded)?;
        ensure!(
            rule.iter().all(|f| (1..=6).contains(&f.number)),
            "Extended favorite safe rule is unsupported"
        );
        let priority = number(&rule, 1)? as i32;
        let predicates = [
            optional_number(&rule, 2)?,
            optional_number(&rule, 3)?,
            optional_number(&rule, 4)?,
            optional_number(&rule, 5)?,
        ];
        let config_id = number(&rule, 6)?;
        ensure!(config_id != 0, "Invalid favorite safe route target");
        if !predicates
            .into_iter()
            .zip(expected)
            .all(|(option, actual)| option == 0 || option == actual)
        {
            continue;
        }
        match winner {
            Some((best, id, matched, _)) if best == priority => {
                winner = Some((best, id, matched, true))
            }
            Some((best, ..)) if best < priority => {}
            _ => winner = Some((priority, config_id, predicates, false)),
        }
    }
    let (_, config_id, predicates, ambiguous) =
        winner.ok_or_else(|| anyhow::anyhow!("No matching favorite safe route"))?;
    ensure!(!ambiguous, "Ambiguous favorite safe route priority");
    // A protocol wildcard alone is not evidence that this account was
    // offered the supported classic profile rather than an alternate family.
    ensure!(
        predicates[0] == expected[0],
        "No explicit classic favorite profile"
    );

    let mut configs = BTreeMap::new();
    for encoded in rows(&table, 7, 64)? {
        let config = p::decode(encoded)?;
        let id = number(&config, 1)?;
        ensure!(
            id != 0 && configs.insert(id, config).is_none(),
            "Ambiguous favorite safe config"
        );
    }
    let config = configs
        .remove(&config_id)
        .ok_or_else(|| anyhow::anyhow!("Missing favorite safe config"))?;
    // Field 21 is the explicit front-end TLS mode flag. Ports in field 7
    // alone do not establish TLS. Do not consume SNI/host overrides here.
    ensure!(
        config.iter().all(|f| matches!(f.number, 1..=16 | 21..=22)) && number(&config, 21)? == 1,
        "Unsupported favorite safe config or no front TLS"
    );
    let mut front = address_list(&config, 3)?;
    let _ = address_list(&config, 6)?;
    // Only the front endpoints selected by this IPv4 profile, never a URL
    // or arbitrary fallback. The native TLS branch uses a fixed port 443.
    front.truncate(2);
    let front_id = number(&config, 2)?;
    ensure!(front_id != 0, "Invalid favorite safe front identifier");
    let config = media::CdnConfig {
        version,
        uin: u64::from(uin),
        client_version: account.device.client_version as u32,
        client_os_type: account.device.device_type.clone(),
        auth_key: p::data(&config, 8)?.to_vec(),
        server_ips: front,
        front_id,
        location: Some(media::CdnLocation {
            province: optional_number(&table, 3)?,
            city: optional_number(&table, 4)?,
            isp: optional_number(&table, 5)?,
        }),
    };
    config.validate()?;
    Ok((config, predicates))
}

fn optional_number(fields: &[p::Field], field: u32) -> Result<u32> {
    match p::optional(fields, field)? {
        Some(p::Value::Varint(v)) => wire_number(*v),
        None => Ok(0),
        _ => anyhow::bail!("Invalid favorite safe config number"),
    }
}

fn wire_number(value: u64) -> Result<u32> {
    let low = value as u32;
    ensure!(
        value == u64::from(low) || value == (low as i32 as i64 as u64),
        "Invalid favorite safe config number"
    );
    Ok(low)
}

fn number(fields: &[p::Field], field: u32) -> Result<u32> {
    wire_number(p::scalar(fields, field)?)
}

fn rows(fields: &[p::Field], number: u32, cap: usize) -> Result<Vec<&[u8]>> {
    let mut output = Vec::new();
    for field in fields.iter().filter(|field| field.number == number) {
        ensure!(output.len() < cap, "Favorite safe route has too many rows");
        match &field.value {
            p::Value::Bytes(data) => output.push(data.as_slice()),
            _ => anyhow::bail!("Invalid favorite safe route row"),
        }
    }
    Ok(output)
}

fn address_list(fields: &[p::Field], number: u32) -> Result<Vec<Ipv4Addr>> {
    let mut addresses = Vec::new();
    let mut push = |raw| -> Result<()> {
        ensure!(addresses.len() < 32, "Too many favorite safe endpoints");
        let address = Ipv4Addr::from(wire_number(raw)?.to_le_bytes());
        ensure!(
            media::public_ipv4(address) && !addresses.contains(&address),
            "Invalid favorite safe endpoint"
        );
        addresses.push(address);
        Ok(())
    };
    for field in fields.iter().filter(|field| field.number == number) {
        match &field.value {
            p::Value::Varint(value) => push(*value)?,
            p::Value::Bytes(packed) => {
                let mut at = 0;
                while at < packed.len() {
                    push(p::read_varint(packed, &mut at)?)?;
                }
            }
            _ => anyhow::bail!("Invalid favorite safe endpoint type"),
        }
    }
    ensure!(addresses.len() >= 2, "Incomplete favorite safe endpoints");
    Ok(addresses)
}
