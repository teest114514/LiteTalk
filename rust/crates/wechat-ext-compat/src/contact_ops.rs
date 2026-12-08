//! Non-upstream contact preference & login stage helpers.

use anyhow::{bail, ensure, Result};
use std::borrow::Cow;
use wechat_ext_rpc::{ExtensionRpcSession, ExtensionService, ExtensionServiceRejected};
use wechat_protocol::{
    controlled_contact_fields, ordinary_identity, protobuf as p, wire, ContactPrivacySettings,
    ContactRecord, Heartbeat, MAX_MESSAGE_BYTES,
};

/// Validated local + scanner IPv4 peer pair for iPhone LAN pairing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LanLoginPeer {
    pub local: std::net::IpAddr,
    pub scanner: std::net::IpAddr,
}

impl LanLoginPeer {
    pub fn new(local: std::net::IpAddr, scanner: std::net::IpAddr) -> Result<Self> {
        ensure!(local.is_ipv4() && scanner.is_ipv4(), "lan_ipv4_required");
        Ok(Self { local, scanner })
    }
}

/// Login completion stage marker for diagnostics without exposing secrets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LoginCompletionStage {
    Challenge,
    Request,
    Exchange,
    RedirectMap,
    RedirectExchange,
    Response,
    Account,
}

impl std::fmt::Display for LoginCompletionStage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let stage = match self {
            Self::Challenge => "approved challenge",
            Self::Request => "credential request",
            Self::Exchange => "initial credential exchange",
            Self::RedirectMap => "authentication redirect response",
            Self::RedirectExchange => "redirected credential exchange",
            Self::Response => "credential response",
            Self::Account => "accepted account response",
        };
        write!(f, "Login completion: {stage}")
    }
}

impl std::error::Error for LoginCompletionStage {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ThreadPreferenceFlags {
    pub pinned: Option<bool>,
    pub muted: Option<bool>,
    pub group_folded: Option<bool>,
}

/// Read known conversation flags without interpreting omitted or controlled fields as false.
pub fn thread_preference_flags(record: &ContactRecord) -> Result<ThreadPreferenceFlags> {
    ordinary_identity(&record.username)?;
    let group = record.username.ends_with("@chatroom");
    ensure!(
        group || !record.username.contains('@'),
        "ordinary_contact_required"
    );
    ensure!(
        wire::decode_contact_record(&record.raw)?.username == record.username,
        "contact_identity_mismatch"
    );
    let fields = p::decode(&record.raw)?;
    let controlled = controlled_contact_fields(&record.raw)?;
    let value = |number| match p::optional(&fields, number)? {
        Some(p::Value::Varint(value)) => Ok(Some(u32::try_from(*value)?)),
        _ => Ok::<Option<u32>, anyhow::Error>(None),
    };
    let mask = value(7)?;
    let primary = if controlled.contains(&8) {
        None
    } else {
        value(8)?
    };
    let pinned = if matches!(mask, Some(u32::MAX | 0x800)) || (!group && mask == Some(0xa00)) {
        primary.map(|flag| flag & 0x800 != 0)
    } else {
        None
    };
    let muted = if group {
        match value(17)?.filter(|_| !controlled.contains(&17)) {
            Some(0) => Some(true),
            Some(1) => Some(false),
            _ => None,
        }
    } else if matches!(mask, Some(u32::MAX | 0xa00 | 0x200)) {
        primary.map(|flag| flag & 0x200 != 0)
    } else {
        None
    };
    let group_folded = (group && mask == Some(u32::MAX))
        .then(|| primary.map(|flag| flag & 0x10000000 != 0))
        .flatten();
    Ok(ThreadPreferenceFlags {
        pinned,
        muted,
        group_folded,
    })
}

const FRIEND_PRIVACY_MASK: u32 = 0x810100;

/// Extended profile details extracted from a `ModContact` protobuf record.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ContactProfileExtras {
    pub sex: Option<u32>,
    pub province: Option<String>,
    pub city: Option<String>,
    pub country: Option<String>,
    pub signature: Option<String>,
    pub source: Option<i32>,
    pub contact_create_time: Option<u32>,
    pub friend_privacy: Option<ContactPrivacySettings>,
}

fn clean_contact_text(bytes: &[u8], max_bytes: usize) -> Option<String> {
    let raw = std::str::from_utf8(bytes).ok()?.trim();
    if raw.is_empty() || raw.len() > max_bytes {
        return None;
    }
    if raw
        .chars()
        .any(|c| c.is_control() || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'))
    {
        return None;
    }
    Some(raw.to_owned())
}

/// Extract optional gender, region, signature, add-source, and friend privacy
/// settings from an authenticated `ModContact` record.
pub fn contact_profile_extras(record: &ContactRecord) -> Result<ContactProfileExtras> {
    ordinary_identity(&record.username)?;
    ensure!(
        !record.username.ends_with("@chatroom"),
        "non_group_contact_required"
    );
    ensure!(
        wire::decode_contact_record(&record.raw)?.username == record.username,
        "contact_identity_mismatch"
    );
    let fields = p::decode(&record.raw)?;
    let controlled = controlled_contact_fields(&record.raw)?;

    let varint = |number| match p::optional(&fields, number)? {
        Some(p::Value::Varint(v)) => Ok::<Option<u64>, anyhow::Error>(Some(*v)),
        _ => Ok(None),
    };
    let text = |number, max_bytes| -> Result<Option<String>> {
        Ok(p::optional_data(&fields, number)?.and_then(|b| clean_contact_text(b, max_bytes)))
    };

    let sex = varint(5)?
        .and_then(|v| u32::try_from(v).ok())
        .filter(|v| matches!(v, 1 | 2));
    let province = text(19, 128)?;
    let city = text(20, 128)?;
    let signature = text(21, 512)?;
    let country = text(38, 128)?;
    let signed_varint = |number| -> Result<Option<i32>> {
        Ok(varint(number)?.and_then(|v| {
            let signed = v as u32 as i32;
            if v <= u32::MAX as u64 || (signed < 0 && v == signed as i64 as u64) {
                Some(signed).filter(|&s| s != 0)
            } else {
                None
            }
        }))
    };
    let source = match signed_varint(27)? {
        Some(v) => Some(v),
        None => signed_varint(18)?,
    };
    let contact_create_time = varint(87)?
        .and_then(|v| u32::try_from(v).ok())
        .filter(|&t| t > 0);

    let mask = varint(7)?.and_then(|v| u32::try_from(v).ok());
    let primary = if controlled.contains(&8) {
        None
    } else {
        varint(8)?.and_then(|v| u32::try_from(v).ok())
    };
    let friend_privacy = match (mask, primary) {
        (Some(m), Some(flags)) if (m & FRIEND_PRIVACY_MASK) == FRIEND_PRIVACY_MASK => {
            Some(ContactPrivacySettings::from_contact_flags(flags))
        }
        _ => None,
    };

    Ok(ContactProfileExtras {
        sex,
        province,
        city,
        country,
        signature,
        source,
        contact_create_time,
        friend_privacy,
    })
}

/// Mobile heartbeat replies may omit zero defaults for `next_interval` (field 2) or `selector` (field 3).
pub fn decode_mobile_heartbeat(input: &[u8]) -> Result<Heartbeat> {
    ensure!(
        input.len() <= MAX_MESSAGE_BYTES,
        "Heartbeat response exceeds bound"
    );
    let f = p::decode(input)?;
    let code = p::base_code(&f)?;
    ExtensionServiceRejected::check(ExtensionService::NativeEnvelope, code)?;
    let next_interval = match p::optional(&f, 2)? {
        Some(p::Value::Varint(v)) => u32::try_from(*v)?,
        None => 0,
        _ => bail!("Invalid heartbeat next_interval field"),
    };
    let selector = match p::optional(&f, 3)? {
        Some(p::Value::Varint(v)) => u32::try_from(*v)?,
        None => 0,
        _ => bail!("Invalid heartbeat selector field"),
    };
    Ok(Heartbeat {
        next_interval,
        selector,
    })
}

/// Send CGI `518` (`/cgi-bin/micromsg-bin/heartbeat`) via [`ExtensionRpcSession`]
/// using [`decode_mobile_heartbeat`].
pub async fn mobile_heartbeat_guarded<F>(
    rpc: &ExtensionRpcSession,
    cursor: &[u8],
    now_secs: u32,
    before_submit: F,
) -> Result<Heartbeat>
where
    F: FnOnce() -> Result<()>,
{
    let cursor = cursor.to_vec();
    rpc.call_cgi_guarded(
        move |state| {
            Ok((
                518,
                Cow::Borrowed("/cgi-bin/micromsg-bin/heartbeat"),
                wire::heartbeat_request_at(state, &cursor, now_secs)?,
            ))
        },
        |_, reply| decode_mobile_heartbeat(reply),
        before_submit,
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mobile_heartbeat_accepts_omitted_zero_defaults() {
        let base_ok = p::message(&[p::uint(1, 0)]).unwrap();
        let raw = p::message(&[p::bytes(1, &base_ok)]).unwrap();
        let beat = decode_mobile_heartbeat(&raw).unwrap();
        assert_eq!(beat.next_interval, 0);
        assert_eq!(beat.selector, 0);
    }

    #[test]
    fn extracts_contact_profile_extras_and_respects_controlled_flags() {
        let raw = p::message(&[
            p::bytes(1, &p::message(&[p::bytes(1, b"wxid_friend")]).unwrap()),
            p::uint(5, 1),
            p::uint(7, u64::from(u32::MAX)),
            p::uint(8, 0x800000 | 0x1),
            p::bytes(19, "江西".as_bytes()),
            p::bytes(20, "南昌".as_bytes()),
            p::bytes(21, b"000"),
            p::uint(27, 17),
            p::bytes(38, b"CN"),
            p::uint(87, 1_742_774_400),
        ])
        .unwrap();
        let record = ContactRecord {
            username: "wxid_friend".into(),
            nickname: None,
            remark: None,
            alias: None,
            large_avatar_url: None,
            small_avatar_url: None,
            raw,
        };
        let extras = contact_profile_extras(&record).unwrap();
        assert_eq!(extras.sex, Some(1));
        assert_eq!(extras.province.as_deref(), Some("江西"));
        assert_eq!(extras.city.as_deref(), Some("南昌"));
        assert_eq!(extras.country.as_deref(), Some("CN"));
        assert_eq!(extras.signature.as_deref(), Some("000"));
        assert_eq!(extras.source, Some(17));
        assert_eq!(extras.contact_create_time, Some(1_742_774_400));
        assert_eq!(
            extras.friend_privacy,
            Some(ContactPrivacySettings {
                chats_only: true,
                hide_my_posts: false,
                hide_their_posts: false,
            })
        );
    }
}
