//! Shared bounded protobuf & oplog encoding/decoding helpers for extension modules.

use anyhow::{ensure, Result};
use std::borrow::Cow;
use wechat_ext_rpc::{ExtensionRpcSession, ExtensionService, ExtensionServiceRejected};
use wechat_protocol::{protobuf as p, wire, AccountState, MAX_MESSAGE_BYTES};

pub const IOS_CLIENT_VERSION: u32 = 0x1800_5123;
pub const IOS_DEVICE_TYPE: &str = "iOS18.0";

/// Encode a protobuf `double` (wire type 1: 64-bit little-endian IEEE 754).
pub(crate) fn double(number: u32, value: f64) -> Vec<u8> {
    let mut out = p::varint(((number as u64) << 3) | 1);
    out.extend_from_slice(&value.to_le_bytes());
    out
}

/// Encode a protobuf `float` (wire type 5: 32-bit little-endian IEEE 754).
pub(crate) fn float(number: u32, value: f32) -> Vec<u8> {
    let mut out = p::varint(((number as u64) << 3) | 5);
    out.extend_from_slice(&value.to_le_bytes());
    out
}

/// Encode a protobuf `bool` (wire type 0).
pub(crate) fn boolean(number: u32, value: bool) -> Vec<u8> {
    p::uint(number, u64::from(value))
}

/// Encode a `SKBuiltinString_t { string: String }` (field 1 = string).
pub(crate) fn sk_string(value: &str) -> Result<Vec<u8>> {
    p::message(&[p::bytes(1, value.as_bytes())])
}

/// Decode a `SKBuiltinString_t` or plain UTF-8 bytes into a bounded trimmed string.
pub(crate) fn decode_sk_or_utf8(bytes: &[u8]) -> Option<String> {
    if let Ok(fields) = p::decode(bytes) {
        if let Ok(Some(inner)) = p::optional_data(&fields, 1) {
            if let Ok(s) = std::str::from_utf8(inner) {
                return Some(s.to_owned());
            }
        }
    }
    std::str::from_utf8(bytes).ok().map(str::to_owned)
}

pub(crate) fn opt_bytes<'a>(fields: &'a [p::Field], number: u32) -> Result<Option<&'a [u8]>> {
    Ok(fields.iter().rev().find_map(|f| match (f.number == number, &f.value) {
        (true, p::Value::Bytes(b)) => Some(b.as_slice()),
        _ => None,
    }))
}

pub(crate) fn opt_str(fields: &[p::Field], number: u32) -> Result<Option<String>> {
    Ok(opt_bytes(fields, number)?
        .and_then(|b| std::str::from_utf8(b).ok())
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.len() <= 64 * 1024)
        .map(str::to_owned))
}

pub(crate) fn opt_u64(fields: &[p::Field], number: u32) -> Result<Option<u64>> {
    Ok(fields.iter().rev().find_map(|f| match (f.number == number, &f.value) {
        (true, p::Value::Varint(v)) => Some(*v),
        _ => None,
    }))
}

pub(crate) fn opt_u32(fields: &[p::Field], number: u32) -> Result<Option<u32>> {
    Ok(opt_u64(fields, number)?.map(|v| v as u32))
}

pub(crate) fn opt_i32(fields: &[p::Field], number: u32) -> Result<Option<i32>> {
    Ok(opt_u64(fields, number)?.map(|v| v as i32))
}

pub(crate) fn opt_f64(fields: &[p::Field], number: u32) -> Result<Option<f64>> {
    Ok(match p::optional(fields, number)? {
        Some(p::Value::Fixed64(bytes)) => Some(f64::from_le_bytes(*bytes)),
        Some(p::Value::Fixed32(bytes)) => Some(f64::from(f32::from_le_bytes(*bytes))),
        _ => None,
    })
}

pub(crate) fn repeated_bytes(fields: &[p::Field], number: u32) -> Vec<&[u8]> {
    fields
        .iter()
        .filter_map(|f| match (f.number == number, &f.value) {
            (true, p::Value::Bytes(b)) => Some(b.as_slice()),
            _ => None,
        })
        .collect()
}

/// Build an `/cgi-bin/micromsg-bin/oplog` (CGI 681) request carrying one `CmdItem`.
pub(crate) fn build_oplog_request(cmd_id: u32, cmd_buf: &[u8]) -> Result<Vec<u8>> {
    let cmd_item = p::message(&[p::uint(1, u64::from(cmd_id)), p::bytes(2, &p::buffer(cmd_buf))])?;
    let cmd_list = p::message(&[p::uint(1, 1), p::bytes(2, &cmd_item)])?;
    p::message(&[p::bytes(1, &cmd_list)])
}

/// Decode `/cgi-bin/micromsg-bin/oplog` response and return the first non-zero `Ret` or `0`.
#[cfg(test)]
pub(crate) fn decode_oplog_response(raw: &[u8]) -> Result<i32> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "Oplog response exceeds bound");
    let fields = p::decode(raw)?;
    if let Some(p::Value::Varint(v)) = p::optional(&fields, 1)? {
        let outer = *v as i32;
        if outer != 0 {
            return Ok(outer);
        }
    }
    if let Some(list_bytes) = p::optional_data(&fields, 2)? {
        let list_fields = p::decode(list_bytes)?;
        for f in list_fields.iter().filter(|f| f.number == 2) {
            match &f.value {
                p::Value::Varint(v) => {
                    let code = *v as i32;
                    if code != 0 {
                        return Ok(code);
                    }
                }
                p::Value::Bytes(bytes) => {
                    let mut at = 0;
                    while at < bytes.len() {
                        let code = p::read_varint(bytes, &mut at)? as i32;
                        if code != 0 {
                            return Ok(code);
                        }
                    }
                }
                _ => {}
            }
        }
    }
    Ok(0)
}

/// Decode `/cgi-bin/micromsg-bin/oplog` response and attach `ErrMsg` when rejected.
pub(crate) fn decode_oplog_response_checked(service: ExtensionService, raw: &[u8]) -> Result<()> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "Oplog response exceeds bound");
    let fields = p::decode(raw)?;
    if let Some(p::Value::Varint(v)) = p::optional(&fields, 1)? {
        let outer = *v as i32;
        if outer != 0 {
            return Err(anyhow::Error::new(ExtensionServiceRejected::new(service, outer)));
        }
    }
    if let Some(list_bytes) = p::optional_data(&fields, 2)? {
        let list_fields = p::decode(list_bytes)?;
        let err_msg = p::optional_data(&list_fields, 3)?
            .and_then(decode_sk_or_utf8)
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty());
        for f in list_fields.iter().filter(|f| f.number == 2) {
            match &f.value {
                p::Value::Varint(v) => {
                    let code = *v as i32;
                    if code != 0 {
                        let err = anyhow::Error::new(ExtensionServiceRejected::new(service, code));
                        return Err(match err_msg {
                            Some(msg) => err.context(msg),
                            None => err,
                        });
                    }
                }
                p::Value::Bytes(bytes) => {
                    let mut at = 0;
                    while at < bytes.len() {
                        let code = p::read_varint(bytes, &mut at)? as i32;
                        if code != 0 {
                            let err = anyhow::Error::new(ExtensionServiceRejected::new(service, code));
                            return Err(match err_msg {
                                Some(msg) => err.context(msg),
                                None => err,
                            });
                        }
                    }
                }
                _ => {}
            }
        }
    }
    Ok(())
}

/// Standard `BaseRequest` helper for extension CGIs.
pub(crate) fn base_req(state: &AccountState) -> Result<Vec<u8>> {
    wire::base_request(&state.device, state.uin, 0)
}

/// iOS `BaseRequest` helper for mobile-only CGIs when desktop `UnifiedPCLinux` is rejected.
pub(crate) fn base_req_ios(state: &AccountState) -> Result<Vec<u8>> {
    let session_key: &[u8] = if state.session_key.is_empty() {
        &[0]
    } else {
        &state.session_key
    };
    p::message(&[
        p::bytes(1, session_key),
        p::uint(2, u64::from(state.uin)),
        p::bytes(3, &state.device.device_id),
        p::int32(4, IOS_CLIENT_VERSION as i32),
        p::bytes(5, IOS_DEVICE_TYPE.as_bytes()),
        p::uint(6, 0),
    ])
}

pub(crate) fn base_req_for(state: &AccountState, ios: bool) -> Result<Vec<u8>> {
    if ios {
        base_req_ios(state)
    } else {
        base_req(state)
    }
}

/// Extract `BaseResponse.ErrMsg` (field 1 -> field 2) when present.
pub(crate) fn base_err_msg(fields: &[p::Field]) -> Option<String> {
    let base = p::optional_data(fields, 1).ok()??;
    let bf = p::decode(base).ok()?;
    let msg_bytes = p::optional_data(&bf, 2).ok()??;
    let msg = decode_sk_or_utf8(msg_bytes)?;
    let trimmed = msg.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.chars().take(256).collect())
    }
}

/// Check `BaseResponse.Ret` and attach `BaseResponse.ErrMsg` if non-zero.
pub(crate) fn check_base_response(service: ExtensionService, fields: &[p::Field]) -> Result<()> {
    let code = p::base_code(fields)?;
    if code == 0 {
        return Ok(());
    }
    let err = anyhow::Error::new(ExtensionServiceRejected::new(service, code));
    if let Some(msg) = base_err_msg(fields) {
        Err(err.context(msg))
    } else {
        Err(err)
    }
}

/// Execute an idempotent CGI with the account's default profile, retrying once with iOS
/// `client_version` + `device_type` only if the server returns a non-session-fatal rejection.
pub(crate) async fn call_cgi_with_ios_fallback<ReqFn, DecFn, GuardFn, T>(
    rpc: &ExtensionRpcSession,
    build_request: ReqFn,
    decode_response: DecFn,
    before_submit: GuardFn,
) -> Result<T>
where
    ReqFn: Fn(&AccountState, bool) -> Result<(u16, Cow<'static, str>, Vec<u8>)>,
    DecFn: Fn(&AccountState, &[u8]) -> Result<T>,
    GuardFn: Fn() -> Result<()>,
{
    let default_res = rpc
        .call_cgi_guarded(
            |state| build_request(state, false),
            |state, raw| decode_response(state, raw),
            &before_submit,
        )
        .await;
    match default_res {
        Ok(val) => Ok(val),
        Err(err)
            if ExtensionServiceRejected::find(&err).is_some()
                && !wechat_ext_rpc::is_session_rejected_any(&err) =>
        {
            rpc.call_cgi_guarded_with_client_version(
                Some(IOS_CLIENT_VERSION),
                |state| build_request(state, true),
                |state, raw| decode_response(state, raw),
                &before_submit,
            )
            .await
        }
        Err(err) => Err(err),
    }
}

/// Execute an idempotent mobile-oriented CGI with iOS `client_version` + `device_type` first,
/// falling back once to the account's default profile on non-session-fatal rejection.
pub(crate) async fn call_cgi_ios_first<ReqFn, DecFn, GuardFn, T>(
    rpc: &ExtensionRpcSession,
    build_request: ReqFn,
    decode_response: DecFn,
    before_submit: GuardFn,
) -> Result<T>
where
    ReqFn: Fn(&AccountState, bool) -> Result<(u16, Cow<'static, str>, Vec<u8>)>,
    DecFn: Fn(&AccountState, &[u8]) -> Result<T>,
    GuardFn: Fn() -> Result<()>,
{
    let ios_res = rpc
        .call_cgi_guarded_with_client_version(
            Some(IOS_CLIENT_VERSION),
            |state| build_request(state, true),
            |state, raw| decode_response(state, raw),
            &before_submit,
        )
        .await;
    match ios_res {
        Ok(val) => Ok(val),
        Err(err)
            if ExtensionServiceRejected::find(&err).is_some()
                && !wechat_ext_rpc::is_session_rejected_any(&err) =>
        {
            rpc.call_cgi_guarded(
                |state| build_request(state, false),
                |state, raw| decode_response(state, raw),
                &before_submit,
            )
            .await
        }
        Err(err) => Err(err),
    }
}

#[cfg(test)]
pub(crate) fn test_account_state() -> AccountState {
    AccountState {
        schema: 1,
        device: wechat_protocol::DeviceProfile::generate("UnifiedPCLinux x86_64".into()).unwrap(),
        uin: 10001,
        own_username: "wxid_self".into(),
        cookie: vec![],
        session_key: vec![1; 16],
        request_key: vec![2; 24],
        response_key: vec![3; 24],
        auto_auth_key: vec![],
        key_info: vec![],
        database_password: vec![],
        auth_snapshot: wechat_protocol::AuthSnapshot::default(),
        long_host: "long.weixin.qq.com".into(),
        short_host: "short.weixin.qq.com".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn check_base_response_preserves_rejected_through_context() {
        let base_err = p::message(&[
            p::int32(1, -44),
            p::bytes(2, &sk_string("bad param").unwrap()),
        ])
        .unwrap();
        let raw = p::message(&[p::bytes(1, &base_err)]).unwrap();
        let fields = p::decode(&raw).unwrap();
        let err = check_base_response(ExtensionService::Profile, &fields).unwrap_err();
        let rej = ExtensionServiceRejected::find(&err).expect("ExtensionServiceRejected in chain");
        assert_eq!(rej.code, -44);
        assert!(err.to_string().contains("bad param"));
    }

    #[test]
    fn decode_oplog_checks_outer_and_inner_codes() {
        let ok = p::message(&[
            p::uint(1, 0),
            p::bytes(2, &p::message(&[p::uint(1, 1), p::uint(2, 0)]).unwrap()),
        ])
        .unwrap();
        assert_eq!(decode_oplog_response(&ok).unwrap(), 0);
        assert!(decode_oplog_response_checked(ExtensionService::Profile, &ok).is_ok());

        let inner_err_repeated = p::message(&[
            p::uint(1, 0),
            p::bytes(
                2,
                &p::message(&[p::uint(1, 1), p::int32(2, -3)]).unwrap(),
            ),
        ])
        .unwrap();
        assert_eq!(decode_oplog_response(&inner_err_repeated).unwrap(), -3);
        let err = decode_oplog_response_checked(ExtensionService::Profile, &inner_err_repeated)
            .unwrap_err();
        assert_eq!(ExtensionServiceRejected::find(&err).unwrap().code, -3);

        let packed_bytes = p::varint((-5i32) as u32 as u64);
        let inner_err_packed = p::message(&[
            p::uint(1, 0),
            p::bytes(
                2,
                &p::message(&[p::uint(1, 1), p::bytes(2, &packed_bytes)]).unwrap(),
            ),
        ])
        .unwrap();
        assert_eq!(decode_oplog_response(&inner_err_packed).unwrap(), -5);
    }
}
