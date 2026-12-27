//! Static location send (msgType 48), POI search (CGI 457), and live TrackRoom (CGI 490/491/492).

use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use wechat_ext_rpc::{ExtensionRpcSession, ExtensionService};
use wechat_protocol::{location::parse_static_location, protobuf as p, wire, AccountState, TextSendResult, MAX_MESSAGE_BYTES};

use crate::pb_helpers::{
    base_req_for, call_cgi_with_ios_fallback, check_base_response, double, opt_bytes, opt_f64,
    opt_str, opt_u32, repeated_bytes,
};

pub const SEND_MSG_CGI: u16 = 522;
pub const SEND_MSG_PATH: &str = "/cgi-bin/micromsg-bin/newsendmsg";
pub const LOCATION_MSG_TYPE: u32 = 48;

pub const GET_POI_LIST_CGI: u16 = 457;
pub const GET_POI_LIST_PATH: &str = "/cgi-bin/micromsg-bin/getpoilist";

pub const ENTER_TRACK_ROOM_CGI: u16 = 490;
pub const ENTER_TRACK_ROOM_PATH: &str = "/cgi-bin/micromsg-bin/jointrackroom";
pub const EXIT_TRACK_ROOM_CGI: u16 = 491;
pub const EXIT_TRACK_ROOM_PATH: &str = "/cgi-bin/micromsg-bin/exittrackroom";
pub const REFRESH_TRACK_ROOM_CGI: u16 = 492;
pub const REFRESH_TRACK_ROOM_PATH: &str = "/cgi-bin/micromsg-bin/refreshtrackroom";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PoiItem {
    pub name: String,
    pub address: String,
    pub latitude: f64,
    pub longitude: f64,
    pub poi_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PoiListResult {
    pub items: Vec<PoiItem>,
    pub is_end: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct TrackParticipant {
    pub username: String,
    pub latitude: f64,
    pub longitude: f64,
    pub heading: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct TrackRoomState {
    pub track_room_id: String,
    pub online_user_count: u32,
    pub refresh_interval_secs: u32,
    pub participants: Vec<TrackParticipant>,
}

fn escape_xml_attr(value: &str) -> Result<String> {
    let trimmed = value.trim();
    ensure!(!trimmed.chars().any(char::is_control) && trimmed.len() <= 2048, "invalid_location_text");
    let mut out = String::with_capacity(trimmed.len());
    for ch in trimmed.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
    }
    Ok(out)
}

pub fn build_static_location_xml(
    latitude: f64,
    longitude: f64,
    scale: i32,
    name: &str,
    address: &str,
    poi_id: Option<&str>,
) -> Result<String> {
    let safe_name = if name.trim().is_empty() { "位置" } else { name.trim() };
    let safe_addr = if address.trim().is_empty() { safe_name } else { address.trim() };
    let mut xml = wechat_protocol::location::static_location_xml(
        latitude,
        longitude,
        safe_name,
        Some(safe_addr),
    )?;
    let safe_scale = scale.clamp(1, 20);
    if safe_scale != 15 {
        xml = xml.replacen("scale=\"15\"", &format!("scale=\"{safe_scale}\""), 1);
    }
    if let Some(id) = poi_id.map(str::trim).filter(|s| !s.is_empty()) {
        let escaped_id = escape_xml_attr(id)?;
        xml = xml.replacen("/>", &format!(" poiid=\"{escaped_id}\"/>"), 1);
    }
    ensure!(parse_static_location(&xml).is_some(), "location_xml_verification_failed");
    Ok(xml)
}

pub async fn send_static_location_guarded<F: FnOnce() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    recipient: &str,
    latitude: f64,
    longitude: f64,
    scale: i32,
    name: &str,
    address: &str,
    poi_id: Option<&str>,
    client_id: u32,
    created_at: u32,
    before_submit: F,
) -> Result<(TextSendResult, String)> {
    wechat_protocol::ordinary_identity(recipient)?;
    let xml = build_static_location_xml(latitude, longitude, scale, name, address, poi_id)?;
    let body = wire::typed_send_request_with_source(
        recipient,
        &xml,
        LOCATION_MSG_TYPE,
        created_at,
        client_id,
        None,
    )?;
    let reply = rpc
        .call_cgi_guarded(
            |_| Ok((SEND_MSG_CGI, Cow::Borrowed(SEND_MSG_PATH), body)),
            |_, raw| wire::decode_text_send(raw, recipient, client_id),
            before_submit,
        )
        .await?;
    Ok((reply, xml))
}

pub fn encode_get_poi_list_with_base(
    state: &AccountState,
    latitude: f64,
    longitude: f64,
    keyword: &str,
    scene: u32,
    op_code: u32,
    ios: bool,
) -> Result<Vec<u8>> {
    ensure!(latitude.is_finite() && longitude.is_finite(), "invalid_coordinates");
    let kw = keyword.trim();
    ensure!(kw.len() <= 128, "poi_keyword_too_long");
    p::message(&[
        p::bytes(1, &base_req_for(state, ios)?),
        p::uint(2, u64::from(scene)),
        p::uint(3, u64::from(op_code)),
        p::bytes(4, kw.as_bytes()),
        p::bytes(5, &p::buffer(&[])),
        double(6, longitude),
        double(7, latitude),
        double(8, longitude),
        double(9, latitude),
        p::uint(10, 1),
        double(11, 16.0),
    ])
}

pub fn encode_get_poi_list(
    state: &AccountState,
    latitude: f64,
    longitude: f64,
    keyword: &str,
    scene: u32,
    op_code: u32,
) -> Result<Vec<u8>> {
    encode_get_poi_list_with_base(state, latitude, longitude, keyword, scene, op_code, false)
}

pub fn decode_get_poi_list(raw: &[u8]) -> Result<PoiListResult> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "poi_response_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Location, &f)?;
    let is_end = opt_u32(&f, 5)?.unwrap_or(1) != 0;
    let mut items = Vec::new();
    for entry in repeated_bytes(&f, 3) {
        let pf = p::decode(entry)?;
        let name = opt_str(&pf, 1)?.unwrap_or_default();
        let address = opt_str(&pf, 2)?.unwrap_or_default();
        // POIItem exact wire tags: 3=longitude (double), 4=latitude (double), 5=typeId, 14=buildingId
        let lon = opt_f64(&pf, 3)?.unwrap_or(0.0);
        let lat = opt_f64(&pf, 4)?.unwrap_or(0.0);
        let poi_id = opt_str(&pf, 14)?.or(opt_str(&pf, 5)?);
        if !name.is_empty() && lat.is_finite() && lon.is_finite() {
            items.push(PoiItem {
                name,
                address,
                latitude: lat,
                longitude: lon,
                poi_id,
            });
        }
    }
    Ok(PoiListResult { items, is_end })
}

pub async fn get_poi_list_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    latitude: f64,
    longitude: f64,
    keyword: &str,
    before_submit: F,
) -> Result<PoiListResult> {
    let kw = keyword.trim().to_owned();
    let op_code = if kw.is_empty() { 0 } else { 1 };
    call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            Ok((
                GET_POI_LIST_CGI,
                Cow::Borrowed(GET_POI_LIST_PATH),
                encode_get_poi_list_with_base(state, latitude, longitude, &kw, 1, op_code, ios)?,
            ))
        },
        |_, raw| decode_get_poi_list(raw),
        before_submit,
    )
    .await
}

pub fn canonical_track_room_chatname(own_username: &str, chat_name: &str) -> String {
    let chat = chat_name.trim();
    let own = own_username.trim();
    if chat.contains("@chatroom") || own.is_empty() {
        return chat.to_owned();
    }
    if chat < own {
        format!("{chat}{own}")
    } else {
        format!("{own}{chat}")
    }
}

pub fn encode_enter_track_room_with_base(
    state: &AccountState,
    chat_name: &str,
    scene: u32,
    ios: bool,
) -> Result<Vec<u8>> {
    wechat_protocol::ordinary_identity(chat_name)?;
    let room_chatname = canonical_track_room_chatname(&state.own_username, chat_name);
    p::message(&[
        p::bytes(1, &base_req_for(state, ios)?),
        p::bytes(2, room_chatname.as_bytes()),
        p::uint(3, u64::from(scene)),
    ])
}

pub fn encode_enter_track_room(state: &AccountState, chat_name: &str, scene: u32) -> Result<Vec<u8>> {
    encode_enter_track_room_with_base(state, chat_name, scene, false)
}

pub fn decode_enter_track_room(raw: &[u8]) -> Result<String> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "track_room_response_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Location, &f)?;
    let id = opt_str(&f, 2)?.unwrap_or_default();
    ensure!(!id.is_empty(), "empty_track_room_id");
    Ok(id)
}

pub fn encode_refresh_track_room_with_base(
    state: &AccountState,
    track_room_id: &str,
    latitude: f64,
    longitude: f64,
    heading: f64,
    ts: u32,
    refresh_type: i32,
    ios: bool,
) -> Result<Vec<u8>> {
    ensure!(!track_room_id.trim().is_empty(), "empty_track_room_id");
    ensure!(latitude.is_finite() && longitude.is_finite(), "invalid_coordinates");
    let pos_item = p::message(&[double(1, latitude), double(2, longitude), double(3, heading)])?;
    let user_pos = p::message(&[p::bytes(1, state.own_username.as_bytes()), p::bytes(2, &pos_item)])?;
    p::message(&[
        p::bytes(1, &base_req_for(state, ios)?),
        p::bytes(2, track_room_id.as_bytes()),
        p::int32(3, refresh_type),
        p::bytes(4, &user_pos),
        p::uint(5, u64::from(ts)),
    ])
}

pub fn encode_refresh_track_room(
    state: &AccountState,
    track_room_id: &str,
    latitude: f64,
    longitude: f64,
    heading: f64,
    ts: u32,
) -> Result<Vec<u8>> {
    encode_refresh_track_room_with_base(state, track_room_id, latitude, longitude, heading, ts, 0, false)
}

pub fn decode_refresh_track_room(raw: &[u8], track_room_id: &str) -> Result<TrackRoomState> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "track_room_response_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Location, &f)?;
    let refresh_time = opt_u32(&f, 5)?.unwrap_or(5).clamp(2, 30);
    let mut online_user_count = opt_u32(&f, 7)?.unwrap_or(0);
    let mut participants = Vec::new();
    for item in repeated_bytes(&f, 3) {
        let uf = p::decode(item)?;
        let username = opt_str(&uf, 1)?.unwrap_or_default();
        if let Some(pos_bytes) = opt_bytes(&uf, 2)? {
            let pf = p::decode(pos_bytes)?;
            let lat = opt_f64(&pf, 1)?.unwrap_or(0.0);
            let lon = opt_f64(&pf, 2)?.unwrap_or(0.0);
            let heading = opt_f64(&pf, 3)?.unwrap_or(0.0);
            if !username.is_empty() && lat.is_finite() && lon.is_finite() {
                participants.push(TrackParticipant {
                    username,
                    latitude: lat,
                    longitude: lon,
                    heading,
                });
            }
        }
    }
    if online_user_count == 0 && !participants.is_empty() {
        online_user_count = participants.len() as u32;
    }
    Ok(TrackRoomState {
        track_room_id: track_room_id.to_owned(),
        online_user_count,
        refresh_interval_secs: refresh_time,
        participants,
    })
}

pub fn encode_exit_track_room_with_base(
    state: &AccountState,
    track_room_id: &str,
    scene: u32,
    ios: bool,
) -> Result<Vec<u8>> {
    ensure!(!track_room_id.trim().is_empty(), "empty_track_room_id");
    p::message(&[
        p::bytes(1, &base_req_for(state, ios)?),
        p::bytes(2, track_room_id.as_bytes()),
        p::uint(3, u64::from(scene)),
    ])
}

pub fn encode_exit_track_room(state: &AccountState, track_room_id: &str, scene: u32) -> Result<Vec<u8>> {
    encode_exit_track_room_with_base(state, track_room_id, scene, false)
}

pub async fn enter_track_room_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    chat_name: &str,
    before_submit: F,
) -> Result<String> {
    let chat = chat_name.trim().to_owned();
    call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            Ok((
                ENTER_TRACK_ROOM_CGI,
                Cow::Borrowed(ENTER_TRACK_ROOM_PATH),
                encode_enter_track_room_with_base(state, &chat, 0, ios)?,
            ))
        },
        |_, raw| decode_enter_track_room(raw),
        before_submit,
    )
    .await
}

pub async fn refresh_track_room_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    track_room_id: &str,
    latitude: f64,
    longitude: f64,
    heading: f64,
    ts: u32,
    refresh_type: i32,
    before_submit: F,
) -> Result<TrackRoomState> {
    let room_id = track_room_id.trim().to_owned();
    let room_copy = room_id.clone();
    call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            Ok((
                REFRESH_TRACK_ROOM_CGI,
                Cow::Borrowed(REFRESH_TRACK_ROOM_PATH),
                encode_refresh_track_room_with_base(state, &room_id, latitude, longitude, heading, ts, refresh_type, ios)?,
            ))
        },
        move |_, raw| decode_refresh_track_room(raw, &room_copy),
        before_submit,
    )
    .await
}

pub async fn exit_track_room_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    track_room_id: &str,
    before_submit: F,
) -> Result<bool> {
    let room_id = track_room_id.trim().to_owned();
    call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            Ok((
                EXIT_TRACK_ROOM_CGI,
                Cow::Borrowed(EXIT_TRACK_ROOM_PATH),
                encode_exit_track_room_with_base(state, &room_id, 1, ios)?,
            ))
        },
        |_, raw| {
            let f = p::decode(raw)?;
            check_base_response(ExtensionService::Location, &f)?;
            Ok(opt_u32(&f, 3)?.unwrap_or(0) != 0)
        },
        before_submit,
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn static_location_xml_escapes_and_roundtrips() {
        let xml = build_static_location_xml(
            31.230416,
            121.473701,
            16,
            "People's Square & Park",
            "Shanghai \"Huangpu\"",
            Some("poi_123"),
        )
        .unwrap();
        let parsed = parse_static_location(&xml).unwrap();
        assert!((parsed.latitude - 31.230416).abs() < 1e-5);
        assert_eq!(parsed.name.as_deref(), Some("People's Square & Park"));
        assert_eq!(parsed.poi_id.as_deref(), Some("poi_123"));
        assert!(build_static_location_xml(95.0, 120.0, 16, "Bad", "Addr", None).is_err());
    }

    #[test]
    fn track_room_refresh_roundtrip() {
        let state = crate::pb_helpers::test_account_state();
        let req = encode_refresh_track_room(&state, "tr_1", 39.9, 116.4, 90.0, 1700000000).unwrap();
        assert!(!req.is_empty());

        let base_ok = p::message(&[p::int32(1, 0)]).unwrap();
        let pos = p::message(&[double(1, 39.9), double(2, 116.4), double(3, 45.0)]).unwrap();
        let user_pos = p::message(&[p::bytes(1, b"wxid_friend"), p::bytes(2, &pos)]).unwrap();
        let resp = p::message(&[
            p::bytes(1, &base_ok),
            p::uint(2, 1),
            p::bytes(3, &user_pos),
            p::uint(5, 5),
            p::uint(7, 2),
        ])
        .unwrap();
        let parsed = decode_refresh_track_room(&resp, "tr_1").unwrap();
        assert_eq!(parsed.online_user_count, 2);
        assert_eq!(parsed.participants[0].username, "wxid_friend");
    }

    #[test]
    fn poi_list_decodes_exact_tags_and_trackroom_path_is_jointrackroom() {
        assert_eq!(ENTER_TRACK_ROOM_PATH, "/cgi-bin/micromsg-bin/jointrackroom");
        let base_ok = p::message(&[p::int32(1, 0)]).unwrap();
        let poi = p::message(&[
            p::bytes(1, b"People's Square"),
            p::bytes(2, b"Huangpu, Shanghai"),
            double(3, 121.473701),
            double(4, 31.230416),
            p::bytes(5, b"1001"),
            p::bytes(14, b"bld_999"),
        ])
        .unwrap();
        let resp = p::message(&[p::bytes(1, &base_ok), p::bytes(3, &poi), p::uint(5, 1)]).unwrap();
        let decoded = decode_get_poi_list(&resp).unwrap();
        assert_eq!(decoded.items.len(), 1);
        assert!((decoded.items[0].longitude - 121.473701).abs() < 1e-6);
        assert!((decoded.items[0].latitude - 31.230416).abs() < 1e-6);
        assert_eq!(decoded.items[0].poi_id.as_deref(), Some("bld_999"));

        // Verify 1-on-1 TrackRoom chatname canonicalization (lexicographical concat) vs @chatroom
        let state = crate::pb_helpers::test_account_state();
        assert_eq!(canonical_track_room_chatname("wxid_b", "wxid_a"), "wxid_awxid_b");
        assert_eq!(canonical_track_room_chatname("wxid_a", "wxid_b"), "wxid_awxid_b");
        assert_eq!(canonical_track_room_chatname("wxid_a", "123@chatroom"), "123@chatroom");
        let enter_req = p::decode(&encode_enter_track_room(&state, "wxid_a", 0).unwrap()).unwrap();
        assert_eq!(
            opt_str(&enter_req, 2).unwrap().as_deref(),
            Some(canonical_track_room_chatname(&state.own_username, "wxid_a").as_str())
        );
        let ref1 = p::decode(&encode_refresh_track_room_with_base(&state, "tr_1", 31.2, 121.4, 0.0, 100, 1, false).unwrap()).unwrap();
        assert_eq!(opt_u32(&ref1, 3).unwrap(), Some(1));
    }
}
