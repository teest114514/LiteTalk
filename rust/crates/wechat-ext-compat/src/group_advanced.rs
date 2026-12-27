//! Group management extensions not covered by upstream `wechat_protocol`:
//! owner transfer (`CGI 990`) and explicit `top_ids` detail fetch (`CGI 5168`).
//! Group admins, join approval, pin/unpin, and pin-list reads delegate directly
//! to upstream `wechat_protocol::{group_administration, group_pins}`.

use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use wechat_ext_rpc::{ExtensionRpcSession, ExtensionService};
use wechat_protocol::{protobuf as p, AccountState, MAX_MESSAGE_BYTES};

use crate::pb_helpers::{
    base_req, base_req_for, call_cgi_with_ios_fallback, check_base_response, opt_bytes, opt_str,
    opt_u32, opt_u64, repeated_bytes,
};

pub const CHATROOM_TOP_MSG_DETAIL_CGI: u16 = 5168;
pub const CHATROOM_TOP_MSG_DETAIL_PATH: &str = "/cgi-bin/micromsg-bin/chatroomtopmsggetdetail";
pub const TRANSFER_CHATROOM_OWNER_CGI: u16 = 990;
pub const TRANSFER_CHATROOM_OWNER_PATH: &str = "/cgi-bin/micromsg-bin/transferchatroomowner";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ChatRoomTopMsgSummary {
    pub top_id: u32,
    pub new_msg_id: u64,
    pub msg_type: u32,
    pub summary: String,
    pub sender: String,
    pub create_time: u32,
    #[serde(default)]
    pub op_user_name: String,
    #[serde(default)]
    pub client_buf_base64: Option<String>,
}

fn validate_room(room: &str) -> Result<&str> {
    let trimmed = room.trim();
    ensure!(
        trimmed.ends_with("@chatroom") && trimmed.len() > 9 && trimmed.len() <= 128,
        "invalid_chatroom_id"
    );
    Ok(trimmed)
}

pub fn encode_chatroom_top_msg_detail_with_base(
    state: &AccountState,
    room: &str,
    top_ids: &[u32],
    ios: bool,
) -> Result<Vec<u8>> {
    let room = validate_room(room)?;
    let mut fields = vec![p::bytes(1, &base_req_for(state, ios)?), p::bytes(2, room.as_bytes())];
    for id in top_ids.iter().take(20) {
        fields.push(p::uint(3, u64::from(*id)));
    }
    p::message(&fields)
}

pub fn encode_chatroom_top_msg_detail(
    state: &AccountState,
    room: &str,
    top_ids: &[u32],
) -> Result<Vec<u8>> {
    encode_chatroom_top_msg_detail_with_base(state, room, top_ids, false)
}

fn push_top_msg_item(out: &mut Vec<ChatRoomTopMsgSummary>, tf: &[p::Field]) -> Result<()> {
    use base64::{engine::general_purpose::STANDARD, Engine};
    let top_id = opt_u32(tf, 1)?.unwrap_or(0);
    let op_user = opt_str(tf, 2)?.unwrap_or_default();
    let new_msg_id = opt_u64(tf, 3)?.unwrap_or(0);
    let msg_type = opt_u32(tf, 4)?.unwrap_or(1);
    let summary = opt_str(tf, 5)?.unwrap_or_default();
    let msg_user = opt_str(tf, 6)?
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| op_user.clone());
    let client_buf_base64 = opt_bytes(tf, 7)
        .ok()
        .flatten()
        .and_then(|b| {
            p::decode(b)
                .ok()
                .and_then(|f| opt_bytes(&f, 1).ok().flatten().map(|x| x.to_vec()))
                .or_else(|| Some(b.to_vec()))
        })
        .filter(|b| !b.is_empty())
        .map(|b| STANDARD.encode(b));
    if top_id != 0 || !summary.is_empty() {
        out.push(ChatRoomTopMsgSummary {
            top_id,
            new_msg_id,
            msg_type,
            summary,
            sender: msg_user,
            create_time: 0,
            op_user_name: op_user,
            client_buf_base64,
        });
    }
    Ok(())
}

fn decode_top_msg_info(blob: &[u8], out: &mut Vec<ChatRoomTopMsgSummary>) {
    if let Ok(outer) = p::decode(blob) {
        let nested = repeated_bytes(&outer, 1);
        if !nested.is_empty() {
            for item_bytes in nested {
                if let Ok(tf) = p::decode(item_bytes) {
                    let _ = push_top_msg_item(out, &tf);
                }
            }
        } else if opt_u32(&outer, 1).ok().flatten().is_some() {
            let _ = push_top_msg_item(out, &outer);
        }
    }
}

pub fn decode_chatroom_top_msg_detail(raw: &[u8]) -> Result<Vec<ChatRoomTopMsgSummary>> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "top_msg_detail_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::GroupAdvanced, &f)?;
    let mut out = Vec::new();
    for blob in repeated_bytes(&f, 2) {
        decode_top_msg_info(blob, &mut out);
    }
    Ok(out)
}

pub fn encode_transfer_owner(state: &AccountState, room: &str, new_owner: &str) -> Result<Vec<u8>> {
    let room = validate_room(room)?;
    wechat_protocol::ordinary_identity(new_owner)?;
    p::message(&[
        p::bytes(1, &base_req(state)?),
        p::bytes(2, room.as_bytes()),
        p::bytes(3, new_owner.as_bytes()),
    ])
}

pub async fn fetch_chatroom_top_msg_detail_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    room: &str,
    top_ids: &[u32],
    before_submit: F,
) -> Result<Vec<ChatRoomTopMsgSummary>> {
    let room_s = room.to_owned();
    let ids = top_ids.to_vec();
    call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            Ok((
                CHATROOM_TOP_MSG_DETAIL_CGI,
                Cow::Borrowed(CHATROOM_TOP_MSG_DETAIL_PATH),
                encode_chatroom_top_msg_detail_with_base(state, &room_s, &ids, ios)?,
            ))
        },
        |_, raw| decode_chatroom_top_msg_detail(raw),
        before_submit,
    )
    .await
}

pub async fn transfer_chatroom_owner_guarded<F: FnOnce() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    room: &str,
    new_owner: &str,
    before_submit: F,
) -> Result<()> {
    let room_s = room.to_owned();
    let owner_s = new_owner.to_owned();
    rpc.call_cgi_guarded(
        |state| {
            Ok((
                TRANSFER_CHATROOM_OWNER_CGI,
                Cow::Borrowed(TRANSFER_CHATROOM_OWNER_PATH),
                encode_transfer_owner(state, &room_s, &owner_s)?,
            ))
        },
        |_, raw| {
            let f = p::decode(raw)?;
            check_base_response(ExtensionService::GroupAdvanced, &f)
        },
        before_submit,
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_transfer_owner_and_decodes_top_msg_detail() {
        let state = crate::pb_helpers::test_account_state();
        let owner = encode_transfer_owner(&state, "123@chatroom", "wxid_a").unwrap();
        assert!(!owner.is_empty());

        let base_ok = p::message(&[p::int32(1, 0)]).unwrap();
        let item = p::message(&[
            p::uint(1, 7),
            p::bytes(2, b"wxid_op"),
            p::uint(3, 88888),
            p::uint(4, 1),
            p::bytes(5, b"Pinned Notice"),
            p::bytes(6, b"wxid_sender"),
        ])
        .unwrap();
        let top_info = p::message(&[p::bytes(1, &item)]).unwrap();
        let resp = p::message(&[p::bytes(1, &base_ok), p::bytes(2, &top_info)]).unwrap();
        let decoded = decode_chatroom_top_msg_detail(&resp).unwrap();
        assert_eq!(decoded.len(), 1);
        assert_eq!(decoded[0].top_id, 7);
        assert_eq!(decoded[0].new_msg_id, 88888);
        assert_eq!(decoded[0].summary, "Pinned Notice");
        assert_eq!(decoded[0].sender, "wxid_sender");
    }
}
