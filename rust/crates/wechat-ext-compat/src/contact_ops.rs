//! Non-upstream contact preference & login stage helpers.

use anyhow::{ensure, Result};
use std::borrow::Cow;
use wechat_ext_rpc::{ExtensionRpcSession, ExtensionService, ExtensionServiceRejected};
use wechat_protocol::{
    controlled_contact_fields, ordinary_identity, protobuf as p, wire, AccountState,
    ContactPrivacySettings, ContactRecord, ContactRpc, Heartbeat, MAX_MESSAGE_BYTES,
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
    pub direct_folded: Option<bool>,
}

// Field 8 is only authoritative for bits covered by field 7. Upstream
// decodes the authenticated identity and field-89 controls; local readers
// decide which bits are required for their particular operation.
struct ContactFields {
    fields: Vec<p::Field>,
    controlled: Vec<u32>,
}

impl ContactFields {
    fn read(record: &ContactRecord) -> Result<Self> {
        ordinary_identity(&record.username)?;
        ensure!(
            record.raw.len() <= MAX_MESSAGE_BYTES,
            "Contact exceeds bound"
        );
        ensure!(
            wire::decode_contact_record(&record.raw)?.username == record.username,
            "contact_identity_mismatch"
        );
        Ok(Self {
            fields: p::decode(&record.raw)?,
            controlled: controlled_contact_fields(&record.raw)?,
        })
    }

    fn varint(&self, number: u32) -> Result<Option<u64>> {
        Ok(match p::optional(&self.fields, number)? {
            Some(p::Value::Varint(v)) => Some(*v),
            _ => None,
        })
    }

    fn flag(&self, number: u32) -> Result<Option<u32>> {
        Ok(self.varint(number)?.map(u32::try_from).transpose()?)
    }

    fn primary(&self) -> Result<Option<u32>> {
        if self.controlled.contains(&8) {
            Ok(None)
        } else {
            self.flag(8)
        }
    }

    fn covering(&self, required: u32) -> Result<Option<u32>> {
        if self
            .flag(7)?
            .is_some_and(|mask| mask & required == required)
        {
            self.primary()
        } else {
            Ok(None)
        }
    }
}

pub fn primary_flags_covering(record: &ContactRecord, required: u32) -> Option<u32> {
    ContactFields::read(record).ok()?.covering(required).ok()?
}

/// Read known conversation flags without interpreting omitted or controlled fields as false.
pub fn thread_preference_flags(record: &ContactRecord) -> Result<ThreadPreferenceFlags> {
    let group = record.username.ends_with("@chatroom")
        && crate::peer_identity::is_group_peer(&record.username);
    let clawbot = wechat_protocol::clawbot::is_clawbot_chat(&record.username);
    ensure!(
        group || clawbot || !record.username.contains('@'),
        "ordinary_contact_required"
    );
    let snapshot = ContactFields::read(record)?;
    let mask = snapshot.flag(7)?;
    let primary = snapshot.primary()?;
    let pinned = snapshot.covering(0x800)?.map(|flag| flag & 0x800 != 0);
    let muted = if group {
        match snapshot
            .flag(17)?
            .filter(|_| !snapshot.controlled.contains(&17))
        {
            Some(0) => Some(true),
            Some(1) => Some(false),
            _ => snapshot.covering(0x200)?.map(|flag| flag & 0x200 != 0),
        }
    } else {
        snapshot.covering(0x200)?.map(|flag| flag & 0x200 != 0)
    };
    let group_folded = (group && mask == Some(u32::MAX))
        .then(|| primary.map(|flag| flag & 0x10000000 != 0))
        .flatten();
    let direct_folded = if !group
        && mask == Some(u32::MAX)
        && !snapshot.controlled.contains(&83)
        && matches!(snapshot.varint(82)?, Some(v) if v == u64::MAX || v == u64::from(u32::MAX))
    {
        snapshot.flag(83)?.map(|flag| flag & 0x80 != 0)
    } else {
        None
    };
    Ok(ThreadPreferenceFlags {
        pinned,
        muted,
        group_folded,
        direct_folded,
    })
}

const FRIEND_PRIVACY_MASK: u32 =
    ContactPrivacySettings::from_contact_flags(u32::MAX).contact_flags();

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
    pub text_status: Option<crate::ecosystem_ext::DecodedTextStatus>,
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
    ensure!(
        !crate::peer_identity::is_group_or_ambiguous(&record.username),
        "non_group_contact_required"
    );
    let snapshot = ContactFields::read(record)?;
    // An unreadable optional card field (e.g. obsolete pinyin data) must
    // not discard separately validated mobile fields or the flag mask.
    let profile = wechat_protocol::contact_card::decode_contact_card_profile(&record.raw).ok();
    let sex = profile
        .as_ref()
        .map(|p| p.sex)
        .filter(|v| matches!(v, 1 | 2));
    let province = profile
        .as_ref()
        .and_then(|p| clean_contact_text(p.province.as_bytes(), 128));
    let city = profile
        .as_ref()
        .and_then(|p| clean_contact_text(p.city.as_bytes(), 128));
    let signature = profile
        .as_ref()
        .and_then(|p| clean_contact_text(p.signature.as_bytes(), 512));
    // The card API only exposes a joined region_code, not the raw country.
    let country =
        p::optional_data(&snapshot.fields, 38)?.and_then(|raw| clean_contact_text(raw, 128));
    let signed_varint = |number| -> Result<Option<i32>> {
        Ok(snapshot.varint(number)?.and_then(|v| {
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
    let contact_create_time = snapshot
        .varint(87)?
        .and_then(|v| u32::try_from(v).ok())
        .filter(|&t| t > 0);

    let friend_privacy = snapshot
        .covering(FRIEND_PRIVACY_MASK)?
        .map(ContactPrivacySettings::from_contact_flags);

    let text_field = |tag: u32| -> Option<String> {
        p::optional_data(&snapshot.fields, tag)
            .ok()
            .flatten()
            .and_then(|raw| std::str::from_utf8(raw).ok())
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
    };
    let text_status = crate::ecosystem_ext::decode_status_ext_info_full(
        text_field(77).as_deref(),
        text_field(69).as_deref(),
        text_field(79).as_deref(),
    );

    Ok(ContactProfileExtras {
        sex,
        province,
        city,
        country,
        signature,
        source,
        contact_create_time,
        friend_privacy,
        text_status,
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RichContactSearchMatch {
    pub username: String,
    pub ticket: String,
    pub scene: u32,
    pub nickname: Option<String>,
    pub alias: Option<String>,
    pub avatar_url: Option<String>,
    pub sex: Option<u32>,
    pub province: Option<String>,
    pub city: Option<String>,
    pub country: Option<String>,
    pub signature: Option<String>,
    pub verify_flag: u32,
    pub verify_info: Option<String>,
    pub match_type: u32,
    pub openim_app_id: Option<String>,
    pub popup_info_msg: Option<String>,
}

fn clean_search_text(raw: Option<&str>, max_len: usize) -> Option<String> {
    let s = raw?.trim();
    if s.is_empty() || s.len() > max_len {
        return None;
    }
    if s.chars().any(|c| {
        c.is_control()
            || matches!(
                c,
                '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
            )
    }) {
        return None;
    }
    Some(s.to_owned())
}

fn clean_search_http_url(raw: Option<&str>) -> Option<String> {
    let s = clean_search_text(raw, 4096)?;
    if s.starts_with("https://") || s.starts_with("http://") {
        Some(s)
    } else {
        None
    }
}

fn decode_sk_utf8(bytes: &[u8]) -> Option<String> {
    p::decode(bytes)
        .ok()
        .and_then(|nf| {
            p::optional_data(&nf, 1)
                .ok()
                .flatten()
                .and_then(|b| std::str::from_utf8(b).ok())
                .map(str::to_owned)
        })
        .or_else(|| std::str::from_utf8(bytes).ok().map(str::to_owned))
}

fn is_probable_phone_query(query: &str) -> bool {
    let q = query.trim();
    if let Some(rest) = q.strip_prefix('+') {
        return (7..=15).contains(&rest.len()) && rest.bytes().all(|b| b.is_ascii_digit());
    }
    let bytes = q.as_bytes();
    bytes.len() == 11
        && bytes[0] == b'1'
        && (b'3'..=b'9').contains(&bytes[1])
        && bytes.iter().all(|b| b.is_ascii_digit())
}

fn infer_add_friend_scene(match_type: u32, query: &str) -> u32 {
    if match_type == 2 {
        15
    } else if match_type == 1 {
        1
    } else if is_probable_phone_query(query) {
        15
    } else {
        3
    }
}

/// Build WeChat 8.0.81 `SearchContactRequest` (CGI 106 `/cgi-bin/micromsg-bin/searchcontact`).
pub fn build_rich_search_contact_rpc(state: &AccountState, query: &str) -> Result<ContactRpc> {
    let q = query.trim();
    ensure!(
        !q.is_empty() && q.len() <= 512 && !q.chars().any(char::is_control),
        "invalid_contact_input"
    );
    Ok(ContactRpc {
        cgi: 106,
        path: "/cgi-bin/micromsg-bin/searchcontact".into(),
        body: p::message(&[
            p::bytes(1, &wire::base_request(&state.device, state.uin, 0)?),
            p::bytes(2, &p::bytes(1, q.as_bytes())),
            p::uint(3, 0), // opCode = 0
            p::uint(5, 1), // fromScene = 1
            p::uint(6, 1), // searchScene = 1
        ])?,
    })
}

/// Decode WeChat 8.0.81 `SearchContactResponse`, including top-level user,
/// `contactList` (tag 26), and `openImcontactList` (tag 35).
pub fn decode_rich_contact_search(raw: &[u8], query: &str) -> Result<Vec<RichContactSearchMatch>> {
    ensure!(
        !query.trim().is_empty() && query.len() <= 512 && !query.chars().any(char::is_control),
        "invalid_contact_input"
    );
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "search_contact_too_large");
    let fields = p::decode(raw)?;
    ExtensionServiceRejected::check(ExtensionService::NativeEnvelope, p::base_code(&fields)?)?;

    let mut matches: Vec<RichContactSearchMatch> = Vec::new();
    let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();

    let opt_str_field = |f: &[p::Field], tag: u32| -> Option<String> {
        p::optional_data(f, tag)
            .ok()
            .flatten()
            .and_then(|b| std::str::from_utf8(b).ok())
            .map(str::to_owned)
    };
    let opt_sk_field = |f: &[p::Field], tag: u32| -> Option<String> {
        p::optional_data(f, tag)
            .ok()
            .flatten()
            .and_then(decode_sk_utf8)
    };
    let opt_u32_field = |f: &[p::Field], tag: u32| -> Option<u32> {
        match p::optional(f, tag).ok().flatten() {
            Some(p::Value::Varint(v)) => u32::try_from(*v).ok(),
            _ => None,
        }
    };

    let push_match = |matches: &mut Vec<RichContactSearchMatch>,
                      seen: &mut std::collections::HashSet<String>,
                      m: RichContactSearchMatch| {
        if matches.len() >= 16 {
            return;
        }
        let Some(clean_user) = clean_search_text(Some(&m.username), 512) else {
            return;
        };
        if clean_user.chars().any(char::is_whitespace) {
            return;
        }
        if !seen.insert(clean_user.to_ascii_lowercase()) {
            return;
        }
        let mut item = m;
        item.username = clean_user;
        matches.push(item);
    };

    // 1. Top-level SearchContactResponse match
    if let Some(username) = opt_sk_field(&fields, 2) {
        let match_type = opt_u32_field(&fields, 32).unwrap_or(0);
        let small = opt_str_field(&fields, 28);
        let big = opt_str_field(&fields, 27);
        let ticket = clean_search_text(opt_str_field(&fields, 30).as_deref(), 65_536)
            .unwrap_or_default();
        push_match(
            &mut matches,
            &mut seen,
            RichContactSearchMatch {
                username,
                ticket,
                scene: infer_add_friend_scene(match_type, query),
                nickname: clean_search_text(opt_sk_field(&fields, 3).as_deref(), 256),
                alias: clean_search_text(opt_str_field(&fields, 15).as_deref(), 256),
                avatar_url: clean_search_http_url(small.as_deref())
                    .or_else(|| clean_search_http_url(big.as_deref())),
                sex: opt_u32_field(&fields, 6).filter(|&v| v == 1 || v == 2),
                province: clean_search_text(opt_str_field(&fields, 8).as_deref(), 128),
                city: clean_search_text(opt_str_field(&fields, 9).as_deref(), 128),
                country: clean_search_text(opt_str_field(&fields, 22).as_deref(), 64),
                signature: clean_search_text(opt_str_field(&fields, 10).as_deref(), 512),
                verify_flag: opt_u32_field(&fields, 12).unwrap_or(0),
                verify_info: clean_search_text(opt_str_field(&fields, 13).as_deref(), 512),
                match_type,
                openim_app_id: None,
                popup_info_msg: clean_search_text(opt_str_field(&fields, 33).as_deref(), 512),
            },
        );
    }

    // 2. Repeated contactList (tag 26, SearchContactItem)
    for field in &fields {
        if field.number == 26 {
            if let p::Value::Bytes(raw_item) = &field.value {
                if let Ok(cf) = p::decode(raw_item) {
                    if let Some(username) = opt_sk_field(&cf, 1) {
                        let match_type = opt_u32_field(&cf, 27).unwrap_or(0);
                        let small = opt_str_field(&cf, 25);
                        let big = opt_str_field(&cf, 24);
                        let ticket =
                            clean_search_text(opt_str_field(&cf, 26).as_deref(), 65_536)
                                .unwrap_or_default();
                        push_match(
                            &mut matches,
                            &mut seen,
                            RichContactSearchMatch {
                                username,
                                ticket,
                                scene: infer_add_friend_scene(match_type, query),
                                nickname: clean_search_text(
                                    opt_sk_field(&cf, 2).as_deref(),
                                    256,
                                ),
                                alias: clean_search_text(
                                    opt_str_field(&cf, 14).as_deref(),
                                    256,
                                ),
                                avatar_url: clean_search_http_url(small.as_deref())
                                    .or_else(|| clean_search_http_url(big.as_deref())),
                                sex: opt_u32_field(&cf, 5).filter(|&v| v == 1 || v == 2),
                                province: clean_search_text(
                                    opt_str_field(&cf, 7).as_deref(),
                                    128,
                                ),
                                city: clean_search_text(opt_str_field(&cf, 8).as_deref(), 128),
                                country: clean_search_text(
                                    opt_str_field(&cf, 21).as_deref(),
                                    64,
                                ),
                                signature: clean_search_text(
                                    opt_str_field(&cf, 9).as_deref(),
                                    512,
                                ),
                                verify_flag: opt_u32_field(&cf, 11).unwrap_or(0),
                                verify_info: clean_search_text(
                                    opt_str_field(&cf, 12).as_deref(),
                                    512,
                                ),
                                match_type,
                                openim_app_id: None,
                                popup_info_msg: None,
                            },
                        );
                    }
                }
            }
        } else if field.number == 35 {
            // 3. Repeated openImcontactList (tag 35, SearchOpenIMContactItem)
            if let p::Value::Bytes(raw_item) = &field.value {
                if let Ok(cf) = p::decode(raw_item) {
                    if let Some(username) = opt_str_field(&cf, 1) {
                        let match_type = opt_u32_field(&cf, 9).unwrap_or(0);
                        let small = opt_str_field(&cf, 7);
                        let big = opt_str_field(&cf, 6);
                        let ticket =
                            clean_search_text(opt_str_field(&cf, 11).as_deref(), 65_536)
                                .unwrap_or_default();
                        push_match(
                            &mut matches,
                            &mut seen,
                            RichContactSearchMatch {
                                username,
                                ticket,
                                scene: infer_add_friend_scene(match_type, query),
                                nickname: clean_search_text(
                                    opt_str_field(&cf, 2).as_deref(),
                                    256,
                                ),
                                alias: None,
                                avatar_url: clean_search_http_url(small.as_deref())
                                    .or_else(|| clean_search_http_url(big.as_deref())),
                                sex: opt_u32_field(&cf, 5).filter(|&v| v == 1 || v == 2),
                                province: None,
                                city: None,
                                country: None,
                                signature: None,
                                verify_flag: 0,
                                verify_info: None,
                                match_type,
                                openim_app_id: clean_search_text(
                                    opt_str_field(&cf, 8).as_deref(),
                                    256,
                                ),
                                popup_info_msg: None,
                            },
                        );
                    }
                }
            }
        }
    }

    Ok(matches)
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
    let missing_interval = p::optional(&f, 2)?.is_none();
    let missing_selector = p::optional(&f, 3)?.is_none();
    if !missing_interval && !missing_selector {
        return wire::decode_heartbeat(input);
    }
    let mut normalized = input.to_vec();
    if missing_interval {
        normalized.extend(p::uint(2, 0));
    }
    if missing_selector {
        normalized.extend(p::uint(3, 0));
    }
    wire::decode_heartbeat(&normalized)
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
        let partial = p::message(&[raw.clone(), p::uint(3, 17)]).unwrap();
        assert_eq!(decode_mobile_heartbeat(&partial).unwrap().selector, 17);
        let complete = p::message(&[partial, p::uint(2, 44)]).unwrap();
        assert_eq!(
            decode_mobile_heartbeat(&complete).unwrap().next_interval,
            44
        );
        for malformed in [
            p::bytes(2, b"x"),
            p::uint(3, u64::MAX),
            [p::uint(2, 1), p::uint(2, 2)].concat(),
        ] {
            assert!(decode_mobile_heartbeat(&[raw.clone(), malformed].concat()).is_err());
        }
        let err = decode_mobile_heartbeat(&p::bytes(1, &p::int32(1, -13)))
            .err()
            .unwrap();
        assert!(ExtensionServiceRejected::find(&err).is_some());
    }

    #[test]
    fn contact_card_fields_keep_mobile_limits_and_raw_country() {
        let raw = [
            p::bytes(1, &p::bytes(1, b"peer")),
            p::uint(5, 2),
            p::bytes(19, &[b'a'; 129]),
            p::bytes(20, "city\u{202e}".as_bytes()),
            p::bytes(21, b"one\ntwo"),
            p::bytes(38, b"A_B"),
            p::uint(18, 9),
            p::uint(7, u32::MAX.into()),
            p::uint(8, 1),
            p::bytes(89, &p::bytes(2, &p::bytes(4, &p::uint(1, 8)))),
        ]
        .concat();
        let mut record = wire::decode_contact_record(&raw).unwrap();
        let extras = contact_profile_extras(&record).unwrap();
        assert_eq!(extras.sex, Some(2));
        assert!(extras.province.is_none() && extras.city.is_none() && extras.signature.is_none());
        assert_eq!(extras.country.as_deref(), Some("A_B"));
        assert_eq!(extras.source, Some(9));
        assert!(extras.friend_privacy.is_none());
        record.raw.extend(p::bytes(4, &p::bytes(1, &[0xff])));
        let partial = contact_profile_extras(&record).unwrap();
        assert_eq!(partial.source, Some(9));
        assert_eq!(partial.country.as_deref(), Some("A_B"));
        assert!(partial.friend_privacy.is_none());
        record.username = "other".into();
        assert!(contact_profile_extras(&record).is_err());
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

    #[test]
    fn thread_preference_flags_accepts_combined_bit_masks_for_pin_and_mute() {
        let make_record = |user: &str, mask: u32, val: u32, extra: Vec<u8>| {
            let mut raw = [
                p::bytes(1, &p::bytes(1, user.as_bytes())),
                p::uint(7, u64::from(mask)),
                p::uint(8, u64::from(val)),
            ]
            .concat();
            raw.extend(extra);
            wire::decode_contact_record(&raw).unwrap()
        };

        for mask in [0x801u32, 0x803, 0x7FFF_FFFF, 0xFFFF, u32::MAX] {
            let pinned = thread_preference_flags(&make_record("peer", mask, 0x801, vec![])).unwrap();
            assert_eq!(pinned.pinned, Some(true), "mask={mask:#x}");
            let unpinned =
                thread_preference_flags(&make_record("peer", mask, 0x1, vec![])).unwrap();
            assert_eq!(unpinned.pinned, Some(false), "mask={mask:#x}");
        }

        let no_pin_mask =
            thread_preference_flags(&make_record("peer", 0x201, 0xa01, vec![])).unwrap();
        assert_eq!(no_pin_mask.pinned, None);
        assert_eq!(no_pin_mask.muted, Some(true));

        let controlled_field8 = thread_preference_flags(&make_record(
            "peer",
            u32::MAX,
            0xa01,
            p::bytes(89, &p::bytes(2, &p::bytes(4, &p::uint(1, 8)))),
        ))
        .unwrap();
        assert_eq!(controlled_field8.pinned, None);
        assert_eq!(controlled_field8.muted, None);

        let room_pinned =
            thread_preference_flags(&make_record("12345@chatroom", 0x801, 0x801, vec![])).unwrap();
        assert_eq!(room_pinned.pinned, Some(true));

        let room_muted_sparse =
            thread_preference_flags(&make_record("12345@chatroom", 0x201, 0x201, vec![])).unwrap();
        assert_eq!(room_muted_sparse.muted, Some(true));
        let room_muted_tag17 = thread_preference_flags(&make_record(
            "12345@chatroom",
            0x801,
            0x801,
            p::uint(17, 0),
        ))
        .unwrap();
        assert_eq!(room_muted_tag17.pinned, Some(true));
        assert_eq!(room_muted_tag17.muted, Some(true));
        let room_unmuted_tag17 = thread_preference_flags(&make_record(
            "12345@chatroom",
            0x801,
            0x201,
            p::uint(17, 1),
        ))
        .unwrap();
        assert_eq!(room_unmuted_tag17.pinned, Some(false));
        assert_eq!(room_unmuted_tag17.muted, Some(false));
    }

    #[test]
    fn decode_rich_contact_search_extracts_top_level_contact_list_and_openim() {
        let sk = |tag: u32, val: &str| p::bytes(tag, &p::bytes(1, val.as_bytes()));
        let top_ok = p::message(&[
            p::bytes(1, &p::message(&[p::uint(1, 0)]).unwrap()),
            sk(2, "v3_top@stranger"),
            sk(3, "张三"),
            p::uint(6, 1),
            p::bytes(8, "广东".as_bytes()),
            p::bytes(9, "深圳".as_bytes()),
            p::bytes(10, "生活愉快".as_bytes()),
            p::uint(12, 0),
            p::bytes(15, b"zhangsan_id"),
            p::bytes(22, b"CN"),
            p::bytes(28, b"https://wx.qlogo.cn/top_small"),
            p::bytes(30, b"ticket_top_123"),
            p::uint(32, 2),
        ])
        .unwrap();
        let top = decode_rich_contact_search(&top_ok, "13800138000").unwrap();
        assert_eq!(top.len(), 1);
        assert_eq!(top[0].username, "v3_top@stranger");
        assert_eq!(top[0].nickname.as_deref(), Some("张三"));
        assert_eq!(top[0].alias.as_deref(), Some("zhangsan_id"));
        assert_eq!(top[0].sex, Some(1));
        assert_eq!(top[0].province.as_deref(), Some("广东"));
        assert_eq!(top[0].city.as_deref(), Some("深圳"));
        assert_eq!(top[0].country.as_deref(), Some("CN"));
        assert_eq!(top[0].signature.as_deref(), Some("生活愉快"));
        assert_eq!(
            top[0].avatar_url.as_deref(),
            Some("https://wx.qlogo.cn/top_small")
        );
        assert_eq!(top[0].ticket, "ticket_top_123");
        assert_eq!(top[0].scene, 15);

        let item_personal = p::message(&[
            sk(1, "v3_item@stranger"),
            sk(2, "李四"),
            p::uint(5, 2),
            p::bytes(24, b"https://wx.qlogo.cn/item_big"),
            p::bytes(26, b"ticket_item"),
            p::uint(27, 2),
        ])
        .unwrap();
        let item_openim = p::message(&[
            p::bytes(1, b"788130001@openim"),
            p::bytes(2, "企业王五".as_bytes()),
            p::uint(5, 1),
            p::bytes(7, b"https://wx.qlogo.cn/openim_small"),
            p::bytes(8, b"3552365301"),
            p::uint(9, 2),
            p::bytes(11, b"ticket_openim"),
        ])
        .unwrap();
        let multi = p::message(&[
            p::bytes(1, &p::message(&[p::uint(1, 0)]).unwrap()),
            p::bytes(26, &item_personal),
            p::bytes(35, &item_openim),
        ])
        .unwrap();
        let found = decode_rich_contact_search(&multi, "13800138000").unwrap();
        assert_eq!(found.len(), 2);
        assert_eq!(found[0].username, "v3_item@stranger");
        assert_eq!(
            found[0].avatar_url.as_deref(),
            Some("https://wx.qlogo.cn/item_big")
        );
        assert_eq!(found[0].scene, 15);
        assert_eq!(found[1].username, "788130001@openim");
        assert_eq!(found[1].openim_app_id.as_deref(), Some("3552365301"));
        assert_eq!(found[1].scene, 15);
    }
}
