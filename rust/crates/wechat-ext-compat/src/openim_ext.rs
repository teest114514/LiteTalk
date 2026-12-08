//! OpenIM / Enterprise WeChat (`@openim`) detail & resource wording codecs
//! (CGI `881` `/cgi-bin/micromsg-bin/getopenimcontact` and CGI `453` `/cgi-bin/micromsg-bin/getopenimresource`).

use anyhow::{anyhow, ensure, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::borrow::Cow;
use std::collections::HashMap;
use wechat_ext_rpc::ExtensionRpcSession;
use wechat_protocol::{protobuf as p, wire, AccountState, MAX_MESSAGE_BYTES};

const MAX_CUSTOM_FIELDS: usize = 16;
const MAX_FIELD_LEN: usize = 256;

fn is_false(v: &bool) -> bool {
    !*v
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OpenImCustomField {
    pub title: String,
    pub value: String,
    #[serde(default, skip_serializing_if = "is_false")]
    pub is_wording_id: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OpenImContactDetail {
    pub username: String,
    pub nickname: Option<String>,
    pub remark: Option<String>,
    pub large_avatar_url: Option<String>,
    pub small_avatar_url: Option<String>,
    pub app_id: Option<String>,
    pub desc_wording_id: Option<String>,
    pub sex: Option<u32>,
    pub contact_type: Option<u32>,
    pub finder_username: Option<String>,
    pub custom_info: Vec<OpenImCustomField>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OpenImResourceWording {
    pub corp_name: Option<String>,
    pub acct_type_name: Option<String>,
    pub app_wordings: HashMap<String, String>,
    pub wordings: HashMap<String, String>,
}

fn clean_text(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_FIELD_LEN {
        return None;
    }
    if trimmed
        .chars()
        .any(|c| c.is_control() || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'))
    {
        return None;
    }
    Some(trimmed.to_owned())
}

fn optional_utf8(fields: &[p::Field], number: u32) -> Result<Option<String>> {
    Ok(p::optional_data(fields, number)?
        .and_then(|bytes| std::str::from_utf8(bytes).ok())
        .and_then(clean_text))
}

fn optional_u32(fields: &[p::Field], number: u32) -> Result<Option<u32>> {
    match p::optional(fields, number)? {
        Some(p::Value::Varint(v)) => Ok(u32::try_from(*v).ok()),
        _ => Ok(None),
    }
}

fn extract_detail_value(obj: &serde_json::Map<String, Value>) -> Option<String> {
    if let Some(v) = obj
        .get("desc")
        .or_else(|| obj.get("value"))
        .or_else(|| obj.get("text"))
        .and_then(Value::as_str)
        .and_then(clean_text)
    {
        return Some(v);
    }
    let action_param = obj.get("action_param").and_then(Value::as_str)?;
    let Ok(Value::Object(param)) = serde_json::from_str::<Value>(action_param) else {
        return None;
    };
    param
        .get("tel")
        .or_else(|| param.get("mail_to"))
        .or_else(|| param.get("url"))
        .and_then(Value::as_str)
        .and_then(clean_text)
}

fn parse_custom_info_json(raw: &str) -> Vec<OpenImCustomField> {
    let Ok(Value::Object(root)) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    let items = root
        .get("custom_info")
        .or_else(|| root.get("items"))
        .and_then(Value::as_array);
    let Some(items) = items else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in items {
        if out.len() >= MAX_CUSTOM_FIELDS {
            break;
        }
        let Some(obj) = item.as_object() else {
            continue;
        };
        let Some(title) = obj
            .get("title")
            .or_else(|| obj.get("key"))
            .and_then(Value::as_str)
            .and_then(clean_text)
        else {
            continue;
        };
        match obj.get("detail") {
            Some(Value::Array(details)) => {
                for detail in details {
                    if out.len() >= MAX_CUSTOM_FIELDS {
                        break;
                    }
                    let Some(d) = detail.as_object() else {
                        continue;
                    };
                    if let Some(value) = extract_detail_value(d) {
                        let is_wording_id = d.get("desc_type").and_then(Value::as_u64) == Some(1);
                        out.push(OpenImCustomField {
                            title: title.clone(),
                            value,
                            is_wording_id,
                        });
                    }
                }
            }
            Some(Value::Object(d)) => {
                if let Some(value) = extract_detail_value(d) {
                    let is_wording_id = d.get("desc_type").and_then(Value::as_u64) == Some(1);
                    out.push(OpenImCustomField {
                        title,
                        value,
                        is_wording_id,
                    });
                }
            }
            _ => {
                if let Some(value) = extract_detail_value(obj) {
                    let is_wording_id = obj.get("desc_type").and_then(Value::as_u64) == Some(1);
                    out.push(OpenImCustomField {
                        title,
                        value,
                        is_wording_id,
                    });
                }
            }
        }
    }
    out
}

/// Decode a standalone `micromsg.OpenIMContact` record.
pub fn decode_openim_contact_record(raw: &[u8]) -> Result<OpenImContactDetail> {
    let c = p::decode(raw)?;
    let username = optional_utf8(&c, 1)?.ok_or_else(|| anyhow!("Missing OpenIM username"))?;
    let custom_info = if let Some(ci_bytes) = p::optional_data(&c, 12)? {
        let ci = p::decode(ci_bytes)?;
        p::optional_data(&ci, 2)?
            .filter(|bytes| !bytes.is_empty() && bytes.len() <= 16 * 1024)
            .and_then(|bytes| std::str::from_utf8(bytes).ok())
            .map(parse_custom_info_json)
            .unwrap_or_default()
    } else {
        Vec::new()
    };

    Ok(OpenImContactDetail {
        username,
        nickname: optional_utf8(&c, 2)?,
        contact_type: optional_u32(&c, 3)?,
        remark: optional_utf8(&c, 4)?,
        large_avatar_url: optional_utf8(&c, 5)?,
        small_avatar_url: optional_utf8(&c, 6)?,
        app_id: optional_utf8(&c, 14)?,
        sex: optional_u32(&c, 15)?.filter(|v| matches!(v, 1 | 2)),
        desc_wording_id: optional_utf8(&c, 16)?,
        finder_username: optional_utf8(&c, 17)?,
        custom_info,
    })
}

/// Decode a `GetOpenIMContactResp` (CGI 881) raw payload into full OpenIM contact details.
pub fn decode_openim_contact_detail(
    raw: &[u8],
    requested_username: &str,
) -> Result<OpenImContactDetail> {
    ensure!(
        raw.len() <= MAX_MESSAGE_BYTES,
        "OpenIM contact response exceeds bound"
    );
    let top = p::decode(raw)?;
    let ret = match p::optional(&top, 1)? {
        Some(p::Value::Varint(v)) => i32::try_from(*v as i64).unwrap_or(-1),
        _ => anyhow::bail!("Missing OpenIM contact status code"),
    };
    ensure!(ret == 0, "OpenIM contact lookup rejected (code {ret})");

    let contact_bytes =
        p::optional_data(&top, 2)?.ok_or_else(|| anyhow!("Missing OpenIM contact payload"))?;
    let detail = decode_openim_contact_record(contact_bytes)?;
    ensure!(
        detail.username == requested_username,
        "OpenIM contact username mismatch"
    );
    Ok(detail)
}

/// Build a `GetOpenIMResourceReq` (CGI 453) request payload.
pub fn encode_openim_resource_request(
    language: &str,
    app_id: &str,
    wording_ids: &[&str],
) -> Result<Vec<u8>> {
    ensure!(!app_id.trim().is_empty(), "OpenIM app_id is empty");
    let mut fields = vec![
        p::bytes(1, language.as_bytes()),
        p::bytes(2, app_id.as_bytes()),
    ];
    for id in wording_ids.iter().take(16) {
        if !id.trim().is_empty() {
            fields.push(p::bytes(3, id.as_bytes()));
        }
    }
    p::message(&fields)
}

fn decode_wording_resource(bytes: &[u8]) -> Result<(Option<String>, Option<String>)> {
    let f = p::decode(bytes)?;
    Ok((optional_utf8(&f, 1)?, optional_utf8(&f, 2)?))
}

fn is_http_url(value: &str) -> bool {
    value.starts_with("http://") || value.starts_with("https://")
}

/// Decode a `GetOpenIMResourceResp` (CGI 453) response payload.
pub fn decode_openim_resource_response(raw: &[u8]) -> Result<OpenImResourceWording> {
    ensure!(
        raw.len() <= MAX_MESSAGE_BYTES,
        "OpenIM resource response exceeds bound"
    );
    let top = p::decode(raw)?;
    let code = p::base_code(&top)?;
    ensure!(code == 0, "OpenIM resource lookup rejected (code {code})");

    let mut corp_name = None;
    let mut app_wordings = HashMap::new();
    if let Some(app_res_bytes) = p::optional_data(&top, 2)? {
        let app_res = p::decode(app_res_bytes)?;
        let mut fallback_corp = None;
        for field in app_res.iter().filter(|f| f.number == 2) {
            if let p::Value::Bytes(bytes) = &field.value {
                if let Ok((Some(key), Some(wording))) = decode_wording_resource(bytes) {
                    if key == "corp" {
                        corp_name = Some(wording.clone());
                    } else if fallback_corp.is_none()
                        && !key.starts_with("openim_")
                        && !is_http_url(&wording)
                    {
                        fallback_corp = Some(wording.clone());
                    }
                    app_wordings.insert(key, wording);
                }
            }
        }
        if corp_name.is_none() {
            corp_name = fallback_corp;
        }
    }

    let mut acct_type_name = None;
    if let Some(acct_res_bytes) = p::optional_data(&top, 3)? {
        let acct_res = p::decode(acct_res_bytes)?;
        let mut fallback_acct = None;
        for field in acct_res.iter().filter(|f| f.number == 2) {
            if let p::Value::Bytes(bytes) = &field.value {
                if let Ok((Some(key), Some(wording))) = decode_wording_resource(bytes) {
                    if key == "openim_acct_type_title" {
                        acct_type_name = Some(wording);
                        break;
                    }
                    if fallback_acct.is_none() && !is_http_url(&wording) {
                        fallback_acct = Some(wording);
                    }
                }
            }
        }
        if acct_type_name.is_none() {
            acct_type_name = fallback_acct;
        }
    }

    let mut wordings = HashMap::new();
    for field in top.iter().filter(|f| f.number == 4) {
        if let p::Value::Bytes(bytes) = &field.value {
            if let Ok((Some(id), Some(wording))) = decode_wording_resource(bytes) {
                wordings.insert(id, wording);
            }
        }
    }

    Ok(OpenImResourceWording {
        corp_name,
        acct_type_name,
        app_wordings,
        wordings,
    })
}

/// Fetch OpenIM resource wordings via CGI 453 `/cgi-bin/micromsg-bin/getopenimresource`.
pub async fn fetch_openim_resource_wordings_guarded<F>(
    rpc: &ExtensionRpcSession,
    app_id: &str,
    wording_ids: &[&str],
    before_submit: F,
) -> Result<OpenImResourceWording>
where
    F: FnOnce() -> Result<()>,
{
    let mut unique_ids = Vec::new();
    for id in wording_ids {
        let trimmed = id.trim();
        if !trimmed.is_empty() && !unique_ids.contains(&trimmed) {
            unique_ids.push(trimmed);
            if unique_ids.len() >= 16 {
                break;
            }
        }
    }
    let req = encode_openim_resource_request("zh_CN", app_id, &unique_ids)?;
    rpc.call_cgi_guarded(
        move |_state| {
            Ok((
                453,
                Cow::Borrowed("/cgi-bin/micromsg-bin/getopenimresource"),
                req,
            ))
        },
        |_, reply| decode_openim_resource_response(reply),
        before_submit,
    )
    .await
}

/// Fetch OpenIM enterprise/organization name via CGI 453 `/cgi-bin/micromsg-bin/getopenimresource`.
pub async fn fetch_openim_corp_name_guarded<F>(
    rpc: &ExtensionRpcSession,
    app_id: &str,
    desc_wording_id: Option<&str>,
    before_submit: F,
) -> Result<Option<String>>
where
    F: FnOnce() -> Result<()>,
{
    let trimmed_id = desc_wording_id.map(str::trim).filter(|s| !s.is_empty());
    let wording_ids: Vec<&str> = trimmed_id.into_iter().collect();
    let parsed =
        fetch_openim_resource_wordings_guarded(rpc, app_id, &wording_ids, before_submit).await?;
    Ok(trimmed_id
        .and_then(|id| parsed.wordings.get(id).cloned())
        .or(parsed.corp_name))
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OpenImSyncPage {
    pub contacts: Vec<OpenImContactDetail>,
    pub deleted: Vec<String>,
    pub next_cursor: Vec<u8>,
    pub has_more: bool,
}

/// Build an `OpenIMSyncRequest` (CGI `810` `/cgi-bin/micromsg-bin/openimsync`).
pub fn encode_openim_sync_request(
    state: &AccountState,
    selector: u32,
    cursor: &[u8],
) -> Result<Vec<u8>> {
    let base = wire::base_request(&state.device, state.uin, 0)?;
    let key_buf = p::buffer(cursor);
    p::message(&[
        p::bytes(1, &base),
        p::uint(2, selector.into()),
        p::bytes(3, &key_buf),
    ])
}

/// Decode an `OpenIMSyncResponse` (CGI `810`).
pub fn decode_openim_sync_response(raw: &[u8]) -> Result<OpenImSyncPage> {
    ensure!(
        raw.len() <= MAX_MESSAGE_BYTES,
        "OpenIM sync response exceeds bound"
    );
    let top = p::decode(raw)?;
    let code = p::base_code(&top)?;
    ensure!(code == 0, "OpenIM sync rejected (code {code})");

    let mut page = OpenImSyncPage::default();
    if let Some(cmd_list_bytes) = p::optional_data(&top, 2)? {
        let cmd_list = p::decode(cmd_list_bytes)?;
        for item_field in cmd_list.iter().filter(|f| f.number == 2) {
            let p::Value::Bytes(item_bytes) = &item_field.value else {
                continue;
            };
            let Ok(item) = p::decode(item_bytes) else {
                continue;
            };
            let Some(cmd_id) = optional_u32(&item, 1)? else {
                continue;
            };
            let Ok(Some(buf_bytes)) = p::optional_data(&item, 2) else {
                continue;
            };
            let Ok(payload) = p::unbuffer(buf_bytes) else {
                continue;
            };
            match cmd_id {
                400 => {
                    if let Ok(detail) = decode_openim_contact_record(&payload) {
                        if detail.username.ends_with("@openim") {
                            page.contacts.push(detail);
                        }
                    }
                }
                402 => {
                    if let Ok(del_fields) = p::decode(&payload) {
                        if let Ok(Some(username)) = optional_utf8(&del_fields, 1) {
                            if username.ends_with("@openim") {
                                page.deleted.push(username);
                            }
                        }
                    }
                }
                _ => {}
            }
        }
    }

    page.has_more = matches!(p::optional(&top, 3)?, Some(p::Value::Varint(v)) if *v != 0);
    if let Some(key_buf) = p::optional_data(&top, 4)? {
        if let Ok(cursor) = p::unbuffer(key_buf) {
            page.next_cursor = cursor;
        }
    }
    Ok(page)
}

/// Sync one page of OpenIM contacts via CGI `810` `/cgi-bin/micromsg-bin/openimsync`.
pub async fn sync_openim_contacts_guarded<F>(
    rpc: &ExtensionRpcSession,
    cursor: &[u8],
    before_submit: F,
) -> Result<OpenImSyncPage>
where
    F: FnOnce() -> Result<()>,
{
    let cursor_owned = cursor.to_vec();
    rpc.call_cgi_guarded(
        move |state| {
            Ok((
                810,
                Cow::Borrowed("/cgi-bin/micromsg-bin/openimsync"),
                encode_openim_sync_request(state, 7, &cursor_owned)?,
            ))
        },
        |_, reply| decode_openim_sync_response(reply),
        before_submit,
    )
    .await
}

/// Build a `ReliableSyncRequest` for CGI `15031` `/cgi-bin/micromsg-bin/openimcontactsync`.
pub fn encode_openim_contact_sync_request(
    state: &AccountState,
    cursor: &[u8],
    message_cursor: &[u8],
    continuation: bool,
) -> Result<Vec<u8>> {
    ensure!(
        cursor.len() <= 65_536,
        "OpenIM contact cursor exceeds bound"
    );
    ensure!(
        message_cursor.len() <= 65_536,
        "Message cursor exceeds bound"
    );
    let base = wire::base_request(&state.device, state.uin, 0)?;
    let mut fields = vec![
        p::bytes(1, &base),
        p::uint(2, if continuation { 4 } else { 3 }),
        p::uint(3, 0),
        p::bytes(4, cursor),
    ];
    if !message_cursor.is_empty() {
        fields.push(p::bytes(5, message_cursor));
    }
    p::message(&fields)
}

/// Decode a `ReliableSyncResponse` for CGI `15031` `/cgi-bin/micromsg-bin/openimcontactsync`.
pub fn decode_openim_contact_sync_response(raw: &[u8]) -> Result<OpenImSyncPage> {
    ensure!(
        raw.len() <= MAX_MESSAGE_BYTES,
        "OpenIM contact sync response exceeds bound"
    );
    let top = p::decode(raw)?;
    let code = p::base_code(&top)?;
    ensure!(code == 0, "OpenIM contact sync rejected (code {code})");

    let mut page = OpenImSyncPage::default();
    if let Some(next_cursor) = p::optional_data(&top, 3)? {
        ensure!(
            next_cursor.len() <= 65_536,
            "OpenIM contact cursor exceeds bound"
        );
        page.next_cursor = next_cursor.to_vec();
    }

    for field in top {
        match (field.number, field.value) {
            (2, p::Value::Varint(flag)) => {
                if flag != 0 {
                    page.has_more = true;
                }
            }
            (4, p::Value::Bytes(item_bytes)) => {
                let Ok(item) = p::decode(&item_bytes) else {
                    continue;
                };
                let Some(cmd_id) = optional_u32(&item, 1)? else {
                    continue;
                };
                let Ok(Some(payload)) = p::optional_data(&item, 2) else {
                    continue;
                };
                match cmd_id {
                    400 => {
                        let detail = decode_openim_contact_record(payload).or_else(|_| {
                            p::unbuffer(payload).and_then(|u| decode_openim_contact_record(&u))
                        });
                        if let Ok(detail) = detail {
                            if detail.username.ends_with("@openim") {
                                page.contacts.push(detail);
                            }
                        }
                    }
                    402 => {
                        let del = p::decode(payload)
                            .or_else(|_| p::unbuffer(payload).and_then(|u| p::decode(&u)));
                        if let Ok(del_fields) = del {
                            if let Ok(Some(username)) = optional_utf8(&del_fields, 1) {
                                if username.ends_with("@openim") {
                                    page.deleted.push(username);
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }
    Ok(page)
}

/// Sync one page of OpenIM contacts via CGI `15031` `/cgi-bin/micromsg-bin/openimcontactsync`.
pub async fn sync_openim_contact_stream_guarded<F>(
    rpc: &ExtensionRpcSession,
    cursor: &[u8],
    message_cursor: &[u8],
    continuation: bool,
    before_submit: F,
) -> Result<OpenImSyncPage>
where
    F: FnOnce() -> Result<()>,
{
    let cursor_owned = cursor.to_vec();
    let msg_cursor_owned = message_cursor.to_vec();
    rpc.call_cgi_guarded(
        move |state| {
            Ok((
                15031,
                Cow::Borrowed("/cgi-bin/micromsg-bin/openimcontactsync"),
                encode_openim_contact_sync_request(
                    state,
                    &cursor_owned,
                    &msg_cursor_owned,
                    continuation,
                )?,
            ))
        },
        |_, reply| decode_openim_contact_sync_response(reply),
        before_submit,
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_openim_contact_detail_and_custom_info() {
        let custom_json =
            r#"{"items":[{"title":"部门","desc":"财务部"},{"title":"职位","desc":"总监"}]}"#
                .as_bytes();
        let custom_msg = p::message(&[p::uint(1, 1), p::bytes(2, custom_json)]).unwrap();
        let contact = p::message(&[
            p::bytes(1, b"78813001@openim"),
            p::bytes(2, "张三".as_bytes()),
            p::uint(3, 0),
            p::bytes(4, "张总".as_bytes()),
            p::bytes(5, b"https://wx.qlogo.cn/big"),
            p::bytes(6, b"https://wx.qlogo.cn/small"),
            p::bytes(12, &custom_msg),
            p::bytes(14, b"3552365301"),
            p::uint(15, 1),
            p::bytes(16, b"wording_1"),
            p::bytes(17, b"v2_finder"),
        ])
        .unwrap();
        let resp = p::message(&[p::uint(1, 0), p::bytes(2, &contact)]).unwrap();

        let detail = decode_openim_contact_detail(&resp, "78813001@openim").unwrap();
        assert_eq!(detail.username, "78813001@openim");
        assert_eq!(detail.nickname.as_deref(), Some("张三"));
        assert_eq!(detail.remark.as_deref(), Some("张总"));
        assert_eq!(detail.app_id.as_deref(), Some("3552365301"));
        assert_eq!(detail.sex, Some(1));
        assert_eq!(detail.desc_wording_id.as_deref(), Some("wording_1"));
        assert_eq!(detail.custom_info.len(), 2);
        assert_eq!(detail.custom_info[0].title, "部门");
        assert_eq!(detail.custom_info[0].value, "财务部");
    }

    #[test]
    fn encodes_and_decodes_openim_resource_wording() {
        let req = encode_openim_resource_request("zh_CN", "3552365301", &["w_1"]).unwrap();
        let req_fields = p::decode(&req).unwrap();
        assert_eq!(
            p::optional_data(&req_fields, 1).unwrap(),
            Some(b"zh_CN".as_slice())
        );
        assert_eq!(
            p::optional_data(&req_fields, 2).unwrap(),
            Some(b"3552365301".as_slice())
        );

        let base_ok = p::message(&[p::uint(1, 0)]).unwrap();
        let app_wording =
            p::message(&[p::bytes(1, b"corp"), p::bytes(2, "华服科技".as_bytes())]).unwrap();
        let app_res = p::message(&[p::uint(1, 0), p::bytes(2, &app_wording)]).unwrap();
        let item_wording =
            p::message(&[p::bytes(1, b"w_1"), p::bytes(2, "华服集团".as_bytes())]).unwrap();
        let resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &app_res),
            p::bytes(4, &item_wording),
        ])
        .unwrap();

        let decoded = decode_openim_resource_response(&resp).unwrap();
        assert_eq!(decoded.corp_name.as_deref(), Some("华服科技"));
        assert_eq!(
            decoded.wordings.get("w_1").map(String::as_str),
            Some("华服集团")
        );
    }

    #[test]
    fn encodes_and_decodes_openim_sync_response() {
        let base_ok = p::message(&[p::uint(1, 0)]).unwrap();
        let contact = p::message(&[
            p::bytes(1, b"78813001@openim"),
            p::bytes(2, "企微联系人".as_bytes()),
            p::bytes(14, b"3552365301"),
        ])
        .unwrap();
        let del = p::message(&[p::bytes(1, b"78813002@openim")]).unwrap();
        let cmd1 = p::message(&[p::uint(1, 400), p::bytes(2, &p::buffer(&contact))]).unwrap();
        let cmd2 = p::message(&[p::uint(1, 402), p::bytes(2, &p::buffer(&del))]).unwrap();
        let cmd_list =
            p::message(&[p::uint(1, 2), p::bytes(2, &cmd1), p::bytes(2, &cmd2)]).unwrap();
        let resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &cmd_list),
            p::uint(3, 1),
            p::bytes(4, &p::buffer(b"next_cursor")),
        ])
        .unwrap();

        let page = decode_openim_sync_response(&resp).unwrap();
        assert!(page.has_more);
        assert_eq!(page.next_cursor, b"next_cursor");
        assert_eq!(page.contacts.len(), 1);
        assert_eq!(page.contacts[0].username, "78813001@openim");
        assert_eq!(page.contacts[0].nickname.as_deref(), Some("企微联系人"));
        assert_eq!(page.deleted, vec!["78813002@openim".to_owned()]);
    }

    #[test]
    fn encodes_and_decodes_openim_contact_sync_stream() {
        let state = AccountState {
            schema: 1,
            device: wechat_protocol::DeviceProfile::generate("iPad".into()).unwrap(),
            uin: 12345,
            own_username: "wxid_test".into(),
            cookie: Vec::new(),
            session_key: vec![0x11; 16],
            request_key: Vec::new(),
            response_key: Vec::new(),
            auto_auth_key: Vec::new(),
            key_info: Vec::new(),
            database_password: Vec::new(),
            auth_snapshot: Default::default(),
            long_host: "long.weixin.qq.com".into(),
            short_host: "short.weixin.qq.com".into(),
        };
        let req = encode_openim_contact_sync_request(&state, b"cur_a", b"msg_k", true).unwrap();
        let req_fields = p::decode(&req).unwrap();
        assert_eq!(p::scalar(&req_fields, 2).unwrap(), 4);
        assert_eq!(p::scalar(&req_fields, 3).unwrap(), 0);
        assert_eq!(
            p::optional_data(&req_fields, 4).unwrap(),
            Some(b"cur_a".as_slice())
        );
        assert_eq!(
            p::optional_data(&req_fields, 5).unwrap(),
            Some(b"msg_k".as_slice())
        );

        let base_ok = p::message(&[p::uint(1, 0)]).unwrap();
        let contact = p::message(&[
            p::bytes(1, b"78813009@openim"),
            p::bytes(2, "企微同事".as_bytes()),
            p::bytes(14, b"3552365301"),
        ])
        .unwrap();
        let del = p::message(&[p::bytes(1, b"78813010@openim")]).unwrap();
        let item1 = p::message(&[p::uint(1, 400), p::bytes(2, &contact)]).unwrap();
        let item2 = p::message(&[p::uint(1, 402), p::bytes(2, &del)]).unwrap();
        let resp = p::message(&[
            p::bytes(1, &base_ok),
            p::uint(2, 1),
            p::bytes(3, b"next_reliable"),
            p::bytes(4, &item1),
            p::bytes(4, &item2),
        ])
        .unwrap();

        let page = decode_openim_contact_sync_response(&resp).unwrap();
        assert!(page.has_more);
        assert_eq!(page.next_cursor, b"next_reliable");
        assert_eq!(page.contacts.len(), 1);
        assert_eq!(page.contacts[0].username, "78813009@openim");
        assert_eq!(page.contacts[0].nickname.as_deref(), Some("企微同事"));
        assert_eq!(page.deleted, vec!["78813010@openim".to_owned()]);
    }

    #[test]
    fn decodes_large_custom_info_json_and_buffered_15031_items() {
        let padding = "x".repeat(220);
        let custom_json = format!(
            r#"{{"items":[{{"title":"部门","desc":"研发部-{padding}"}},{{"title":"职务","desc":"工程师"}}]}}"#
        );
        assert!(custom_json.len() > 256);
        let contact = p::message(&[
            p::bytes(1, b"78813088@openim"),
            p::bytes(2, "企微测试".as_bytes()),
            p::bytes(
                12,
                &p::message(&[p::uint(1, 1), p::bytes(2, custom_json.as_bytes())]).unwrap(),
            ),
        ])
        .unwrap();
        let buffered_contact = p::buffer(&contact);
        let item = p::message(&[p::uint(1, 400), p::bytes(2, &buffered_contact)]).unwrap();
        let resp = p::message(&[
            p::bytes(1, &p::message(&[p::uint(1, 0)]).unwrap()),
            p::bytes(4, &item),
        ])
        .unwrap();

        let page = decode_openim_contact_sync_response(&resp).unwrap();
        assert_eq!(page.contacts.len(), 1);
        assert_eq!(page.contacts[0].username, "78813088@openim");
        assert_eq!(page.contacts[0].custom_info.len(), 2);
        assert_eq!(page.contacts[0].custom_info[0].title, "部门");
        assert_eq!(page.contacts[0].custom_info[1].value, "工程师");
    }

    #[test]
    fn decodes_repeated_app_and_acct_resource_wordings() {
        let base_ok = p::message(&[p::uint(1, 0)]).unwrap();
        let w_icon = p::message(&[
            p::bytes(1, b"openim_desc_icon"),
            p::bytes(2, b"https://example.invalid/icon.png"),
        ])
        .unwrap();
        let w_intro = p::message(&[
            p::bytes(1, b"openim_intro_desc"),
            p::bytes(2, "企业微信用户".as_bytes()),
        ])
        .unwrap();
        let app_res =
            p::message(&[p::uint(1, 1), p::bytes(2, &w_icon), p::bytes(2, &w_intro)]).unwrap();

        let acct_title = p::message(&[
            p::bytes(1, b"openim_acct_type_title"),
            p::bytes(2, "企业微信".as_bytes()),
        ])
        .unwrap();
        let acct_icon = p::message(&[
            p::bytes(1, b"openim_acct_type_icon"),
            p::bytes(2, b"https://example.invalid/acct.png"),
        ])
        .unwrap();
        let acct_res = p::message(&[
            p::bytes(1, b"wework"),
            p::bytes(2, &acct_title),
            p::bytes(2, &acct_icon),
        ])
        .unwrap();

        let w_corp =
            p::message(&[p::bytes(1, b"100001"), p::bytes(2, "皮埃西".as_bytes())]).unwrap();
        let w_dept =
            p::message(&[p::bytes(1, b"100002"), p::bytes(2, "研发部".as_bytes())]).unwrap();

        let resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &app_res),
            p::bytes(3, &acct_res),
            p::bytes(4, &w_corp),
            p::bytes(4, &w_dept),
        ])
        .unwrap();

        let decoded = decode_openim_resource_response(&resp).unwrap();
        assert_eq!(decoded.corp_name, None);
        assert_eq!(decoded.acct_type_name.as_deref(), Some("企业微信"));
        assert_eq!(
            decoded.wordings.get("100001").map(String::as_str),
            Some("皮埃西")
        );
        assert_eq!(
            decoded.wordings.get("100002").map(String::as_str),
            Some("研发部")
        );
        assert_eq!(
            decoded
                .app_wordings
                .get("openim_desc_icon")
                .map(String::as_str),
            Some("https://example.invalid/icon.png")
        );
    }

    #[test]
    fn decodes_nested_wechat_custom_info_detail_json() {
        let custom_json = r#"{"custom_info":[{"title":"实名","detail":[{"desc":"武灵显","desc_type":0,"icon":"https://example.invalid/icon.png","action":0}]},{"title":"部门","detail":[{"desc":"w_dept_1","desc_type":1}]}]}"#;
        let custom_msg = p::message(&[p::uint(1, 0), p::bytes(2, custom_json.as_bytes())]).unwrap();
        let contact = p::message(&[
            p::bytes(1, b"78813001@openim"),
            p::bytes(2, "武灵显".as_bytes()),
            p::bytes(12, &custom_msg),
            p::bytes(14, b"3552365301"),
            p::uint(15, 2),
            p::bytes(16, b"100001"),
        ])
        .unwrap();

        let detail = decode_openim_contact_record(&contact).unwrap();
        assert_eq!(detail.sex, Some(2));
        assert_eq!(detail.desc_wording_id.as_deref(), Some("100001"));
        assert_eq!(detail.custom_info.len(), 2);
        assert_eq!(detail.custom_info[0].title, "实名");
        assert_eq!(detail.custom_info[0].value, "武灵显");
        assert!(!detail.custom_info[0].is_wording_id);
        assert_eq!(detail.custom_info[1].title, "部门");
        assert_eq!(detail.custom_info[1].value, "w_dept_1");
        assert!(detail.custom_info[1].is_wording_id);
    }
}
