//! Group QR code (CGI 168), set group announcement (CGI 993), group remark
//! (oplog 2), and save-group-to-contacts (oplog 2 BitVal 0x1) extensions.

use anyhow::{bail, ensure, Result};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use wechat_ext_rpc::ExtensionRpcSession;
use wechat_protocol::{
    ordinary_identity, protobuf as p, wire, AccountState, ContactRecord, MAX_MESSAGE_BYTES,
};

const MAX_QR_IMAGE_BYTES: usize = 2 * 1024 * 1024;
const MAX_ANNOUNCEMENT_BYTES: usize = 16_384;
const CONTACT_FLAG_SAVED: u32 = 0x1;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupQrCode {
    pub image_bytes: Vec<u8>,
    pub style: u32,
    pub footer_wording: Option<String>,
    pub revoke_id: Option<String>,
    pub revoke_wording: Option<String>,
}

fn sk_string(value: &str) -> Result<Vec<u8>> {
    p::message(&[p::bytes(1, value.as_bytes())])
}

fn optional_utf8(fields: &[p::Field], number: u32) -> Result<Option<String>> {
    Ok(p::optional_data(fields, number)?
        .and_then(|bytes| std::str::from_utf8(bytes).ok())
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.len() <= 1024)
        .map(str::to_owned))
}

fn valid_room(room: &str) -> Result<()> {
    ordinary_identity(room)?;
    ensure!(
        room.strip_suffix("@chatroom")
            .is_some_and(|id| !id.is_empty() && !id.contains('@')),
        "group_chatroom_required"
    );
    Ok(())
}

/// Build CGI 168 `/cgi-bin/micromsg-bin/getqrcode` request payload.
pub fn encode_get_qrcode_request(state: &AccountState, room: &str, style: u32) -> Result<Vec<u8>> {
    valid_room(room)?;
    let base = wire::base_request(&state.device, state.uin, 0)?;
    let user = sk_string(room)?;
    p::message(&[
        p::bytes(1, &base),
        p::bytes(2, &user),
        p::uint(3, style.into()),
        p::uint(4, 0),
    ])
}

/// Decode CGI 168 `/cgi-bin/micromsg-bin/getqrcode` response payload.
pub fn decode_get_qrcode_response(raw: &[u8]) -> Result<GroupQrCode> {
    ensure!(
        raw.len() <= MAX_MESSAGE_BYTES,
        "Group QR response exceeds bound"
    );
    let f = p::decode(raw)?;
    let code = p::base_code(&f)?;
    ensure!(code == 0, "GetQRCode rejected (code {code})");

    let qr_buf_raw =
        p::optional_data(&f, 2)?.ok_or_else(|| anyhow::anyhow!("Missing QRCode buffer"))?;
    let qr_buf = p::decode(qr_buf_raw)?;
    let image_bytes = p::optional_data(&qr_buf, 2)?
        .ok_or_else(|| anyhow::anyhow!("Missing QRCode image bytes"))?
        .to_vec();
    ensure!(
        !image_bytes.is_empty() && image_bytes.len() <= MAX_QR_IMAGE_BYTES,
        "Invalid QRCode image size"
    );

    let style = match p::optional(&f, 5)? {
        Some(p::Value::Varint(v)) => u32::try_from(*v).unwrap_or(0),
        _ => 0,
    };

    Ok(GroupQrCode {
        image_bytes,
        style,
        footer_wording: optional_utf8(&f, 6)?,
        revoke_id: optional_utf8(&f, 7)?,
        revoke_wording: optional_utf8(&f, 8)?,
    })
}

/// Fetch a group's QR code via CGI 168 `/cgi-bin/micromsg-bin/getqrcode`.
pub async fn fetch_group_qrcode_guarded<F>(
    rpc: &ExtensionRpcSession,
    room: &str,
    before_submit: F,
) -> Result<GroupQrCode>
where
    F: FnOnce() -> Result<()>,
{
    valid_room(room)?;
    let room_owned = room.to_owned();
    rpc.call_cgi_guarded(
        move |state| {
            Ok((
                168,
                Cow::Borrowed("/cgi-bin/micromsg-bin/getqrcode"),
                encode_get_qrcode_request(state, &room_owned, 0)?,
            ))
        },
        |_, reply| decode_get_qrcode_response(reply),
        before_submit,
    )
    .await
}

/// Build CGI 993 `/cgi-bin/micromsg-bin/setchatroomannouncement` request payload.
pub fn encode_set_group_announcement_request(
    state: &AccountState,
    room: &str,
    announcement: &str,
) -> Result<Vec<u8>> {
    valid_room(room)?;
    let trimmed = announcement.trim();
    ensure!(
        !trimmed.is_empty() && trimmed.len() <= MAX_ANNOUNCEMENT_BYTES,
        "Invalid group announcement length"
    );
    let base = wire::base_request(&state.device, state.uin, 0)?;
    p::message(&[
        p::bytes(1, &base),
        p::bytes(2, room.as_bytes()),
        p::bytes(3, trimmed.as_bytes()),
        p::uint(4, 0),
        p::bytes(5, b""),
        p::uint(8, 0),
    ])
}

/// Decode CGI 993 `/cgi-bin/micromsg-bin/setchatroomannouncement` response.
pub fn decode_set_group_announcement_response(raw: &[u8]) -> Result<i32> {
    ensure!(
        raw.len() <= MAX_MESSAGE_BYTES,
        "Announcement response exceeds bound"
    );
    let f = p::decode(raw)?;
    p::base_code(&f)
}

/// Publish a group announcement via CGI 993 `/cgi-bin/micromsg-bin/setchatroomannouncement`.
pub async fn set_group_announcement_guarded<F>(
    rpc: &ExtensionRpcSession,
    room: &str,
    announcement: &str,
    before_submit: F,
) -> Result<i32>
where
    F: FnOnce() -> Result<()>,
{
    valid_room(room)?;
    let room_owned = room.to_owned();
    let text_owned = announcement.to_owned();
    rpc.call_cgi_guarded(
        move |state| {
            Ok((
                993,
                Cow::Borrowed("/cgi-bin/micromsg-bin/setchatroomannouncement"),
                encode_set_group_announcement_request(state, &room_owned, &text_owned)?,
            ))
        },
        |_, reply| decode_set_group_announcement_response(reply),
        before_submit,
    )
    .await
}

/// Inspect bit 0 (`0x1` saved to contacts) on a `@chatroom` `ContactRecord`.
pub fn is_group_saved_to_contacts(record: &ContactRecord) -> Option<bool> {
    if !record.username.ends_with("@chatroom") {
        return None;
    }
    let fields = p::decode(&record.raw).ok()?;
    let bit_val = match p::optional(&fields, 8).ok()? {
        Some(p::Value::Varint(v)) => u32::try_from(*v).ok()?,
        _ => return None,
    };
    Some((bit_val & CONTACT_FLAG_SAVED) != 0)
}

fn wrap_oplog2(mod_contact_payload: Vec<u8>) -> Result<Vec<u8>> {
    let item = p::message(&[p::uint(1, 2), p::bytes(2, &p::buffer(&mod_contact_payload))])?;
    Ok(p::bytes(
        1,
        &p::message(&[p::uint(1, 1), p::bytes(2, &item)])?,
    ))
}

fn rewrite_contact_record_fields<F>(record: &ContactRecord, mut transform: F) -> Result<Vec<u8>>
where
    F: FnMut(u32, &[u8]) -> Result<Option<Vec<u8>>>,
{
    valid_room(&record.username)?;
    ensure!(
        wire::decode_contact_record(&record.raw)?.username == record.username,
        "contact_identity_mismatch"
    );
    let mut payload = Vec::with_capacity(record.raw.len() + 32);
    let mut at = 0usize;
    while at < record.raw.len() {
        let start = at;
        let tag = p::read_varint(&record.raw, &mut at)?;
        match tag & 7 {
            0 => {
                p::read_varint(&record.raw, &mut at)?;
            }
            1 => at += 8,
            2 => {
                let length = usize::try_from(p::read_varint(&record.raw, &mut at)?)?;
                at += length;
            }
            5 => at += 4,
            _ => bail!("invalid_contact_snapshot"),
        }
        ensure!(at <= record.raw.len(), "invalid_contact_snapshot");
        let field_number = u32::try_from(tag >> 3)?;
        if let Some(replacement) = transform(field_number, &record.raw[start..at])? {
            payload.extend_from_slice(&replacement);
        } else {
            payload.extend_from_slice(&record.raw[start..at]);
        }
    }
    Ok(payload)
}

/// Build an oplog2 (`ModContact`) CGI 681 payload updating a group's local remark (field 10).
pub fn group_remark_oplog_payload(record: &ContactRecord, remark: &str) -> Result<Vec<u8>> {
    ensure!(remark.len() <= 512, "Group remark exceeds bound");
    let mut replaced = false;
    let remark_bytes = p::bytes(10, &sk_string(remark)?);
    let mut payload = rewrite_contact_record_fields(record, |number, _| {
        if number == 10 {
            replaced = true;
            Ok(Some(remark_bytes.clone()))
        } else {
            Ok(None)
        }
    })?;
    if !replaced {
        payload.extend_from_slice(&remark_bytes);
    }
    wrap_oplog2(payload)
}

/// Build an oplog2 (`ModContact`) CGI 681 payload toggling bit `0x1` (Save to Contacts).
pub fn group_save_to_contacts_oplog_payload(
    record: &ContactRecord,
    saved: bool,
) -> Result<Vec<u8>> {
    let fields = p::decode(&record.raw)?;
    let current_flag = match p::optional(&fields, 8)? {
        Some(p::Value::Varint(v)) => u32::try_from(*v)?,
        _ => bail!("contact_flags_unresolved"),
    };
    let next_flag = if saved {
        current_flag | CONTACT_FLAG_SAVED
    } else {
        current_flag & !CONTACT_FLAG_SAVED
    };
    let current_mask = match p::optional(&fields, 7)? {
        Some(p::Value::Varint(v)) => u32::try_from(*v).unwrap_or(u32::MAX),
        _ => u32::MAX,
    };
    let next_mask = current_mask | CONTACT_FLAG_SAVED;

    let mut saw_mask = false;
    let mut saw_flag = false;
    let mut payload = rewrite_contact_record_fields(record, |number, _| match number {
        7 => {
            saw_mask = true;
            Ok(Some(p::uint(7, next_mask.into())))
        }
        8 => {
            saw_flag = true;
            Ok(Some(p::uint(8, next_flag.into())))
        }
        _ => Ok(None),
    })?;
    if !saw_mask {
        payload.extend_from_slice(&p::uint(7, next_mask.into()));
    }
    if !saw_flag {
        payload.extend_from_slice(&p::uint(8, next_flag.into()));
    }
    wrap_oplog2(payload)
}

fn decode_oplog_response(raw: &[u8]) -> Result<()> {
    ensure!(
        raw.len() <= MAX_MESSAGE_BYTES,
        "Oplog response exceeds bound"
    );
    let f = p::decode(raw)?;
    let ret = i32::try_from(p::scalar(&f, 1)? as i64)?;
    ensure!(ret == 0, "Oplog rejected (code {ret})");
    let oplog_ret = p::decode(p::data(&f, 2)?)?;
    let count = u32::try_from(p::scalar(&oplog_ret, 1)?)?;
    let mut values = Vec::new();
    for field in oplog_ret.iter().filter(|entry| entry.number == 2) {
        match &field.value {
            p::Value::Bytes(bytes) => {
                let mut at = 0;
                while at < bytes.len() {
                    values.push(i32::try_from(p::read_varint(bytes, &mut at)? as i64)?);
                }
            }
            p::Value::Varint(v) => values.push(i32::try_from(*v as i64)?),
            _ => bail!("invalid_oplog_result"),
        }
    }
    ensure!(
        count == 1 && values.len() == 1,
        "invalid_oplog_result_count"
    );
    ensure!(values[0] == 0, "Oplog item rejected (code {})", values[0]);
    Ok(())
}

/// Update a group's local remark via oplog2 (CGI 681 `/cgi-bin/micromsg-bin/oplog`).
pub async fn set_group_remark_guarded<F>(
    rpc: &ExtensionRpcSession,
    record: &ContactRecord,
    remark: &str,
    before_submit: F,
) -> Result<()>
where
    F: FnOnce() -> Result<()>,
{
    let body = group_remark_oplog_payload(record, remark)?;
    rpc.call_cgi_guarded(
        move |_state| Ok((681, Cow::Borrowed("/cgi-bin/micromsg-bin/oplog"), body)),
        |_, reply| decode_oplog_response(reply),
        before_submit,
    )
    .await
}

/// Update a group's "Save to Contacts" flag via oplog2 (CGI 681 `/cgi-bin/micromsg-bin/oplog`).
pub async fn set_group_saved_to_contacts_guarded<F>(
    rpc: &ExtensionRpcSession,
    record: &ContactRecord,
    saved: bool,
    before_submit: F,
) -> Result<()>
where
    F: FnOnce() -> Result<()>,
{
    let body = group_save_to_contacts_oplog_payload(record, saved)?;
    rpc.call_cgi_guarded(
        move |_state| Ok((681, Cow::Borrowed("/cgi-bin/micromsg-bin/oplog"), body)),
        |_, reply| decode_oplog_response(reply),
        before_submit,
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_room_record(bit_val: u32, remark: &str) -> ContactRecord {
        let raw = [
            p::bytes(1, &sk_string("123456@chatroom").unwrap()),
            p::bytes(2, &sk_string("财务工作群").unwrap()),
            p::uint(7, u32::MAX.into()),
            p::uint(8, bit_val.into()),
            p::bytes(10, &sk_string(remark).unwrap()),
        ]
        .concat();
        ContactRecord {
            username: "123456@chatroom".into(),
            nickname: Some("财务工作群".into()),
            remark: (!remark.is_empty()).then(|| remark.into()),
            alias: None,
            large_avatar_url: None,
            small_avatar_url: None,
            raw,
        }
    }

    #[test]
    fn decodes_get_qrcode_response() {
        let base_ok = p::message(&[p::uint(1, 0)]).unwrap();
        let qr_buf = p::message(&[p::uint(1, 4), p::bytes(2, b"\x89PNG")]).unwrap();
        let resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &qr_buf),
            p::uint(5, 0),
            p::bytes(6, "该二维码7天内有效，重新进入将更新".as_bytes()),
        ])
        .unwrap();
        let decoded = decode_get_qrcode_response(&resp).unwrap();
        assert_eq!(decoded.image_bytes, b"\x89PNG");
        assert_eq!(
            decoded.footer_wording.as_deref(),
            Some("该二维码7天内有效，重新进入将更新")
        );
    }

    #[test]
    fn toggles_saved_to_contacts_bit_and_updates_remark() {
        let rec = sample_room_record(0x2, "旧备注");
        assert_eq!(is_group_saved_to_contacts(&rec), Some(false));

        let saved_req = group_save_to_contacts_oplog_payload(&rec, true).unwrap();
        let top = p::decode(&saved_req).unwrap();
        let list = p::decode(p::data(&top, 1).unwrap()).unwrap();
        let item = p::decode(p::data(&list, 2).unwrap()).unwrap();
        assert_eq!(p::scalar(&item, 1).unwrap(), 2);
        let mod_raw =
            p::decode(p::data(&p::decode(p::data(&item, 2).unwrap()).unwrap(), 2).unwrap())
                .unwrap();
        assert_eq!(p::scalar(&mod_raw, 8).unwrap(), 0x3);

        let remark_req = group_remark_oplog_payload(&rec, "新备注").unwrap();
        let r_top = p::decode(&remark_req).unwrap();
        let r_list = p::decode(p::data(&r_top, 1).unwrap()).unwrap();
        let r_item = p::decode(p::data(&r_list, 2).unwrap()).unwrap();
        let r_mod =
            p::decode(p::data(&p::decode(p::data(&r_item, 2).unwrap()).unwrap(), 2).unwrap())
                .unwrap();
        let sk_remark = p::decode(p::data(&r_mod, 10).unwrap()).unwrap();
        assert_eq!(
            std::str::from_utf8(p::data(&sk_remark, 1).unwrap()).unwrap(),
            "新备注"
        );
    }
}
