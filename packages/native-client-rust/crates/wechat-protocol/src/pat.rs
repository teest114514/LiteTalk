//! Contact and group "Pat" (拍一拍) RPC (`/cgi-bin/micromsg-bin/sendpat`, CGI 849).
use crate::{ordinary_identity, protobuf as p, wire, AccountState, Service, ServiceRejected};
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};

const MAX_BODY: usize = 64 * 1024;

/// Input for one `/cgi-bin/micromsg-bin/sendpat` (CGI 849) request.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SendPatRequestInput {
    /// Conversation username (`peer` in 1-on-1 chat, or `room@chatroom` in group chat).
    pub chat_username: String,
    /// Target user being patted (`peer` or `own_username` in 1-on-1, or a member / self in group).
    pub patted_username: String,
    /// Per-request client correlation identifier.
    pub client_message_id: String,
    /// Protocol scene (`0` for standard chat pat).
    pub scene: u32,
}

/// Decoded server reply for `/cgi-bin/micromsg-bin/sendpat`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SendPatReply {
    /// BaseResponse code (`0` = accepted).
    pub service_code: i32,
    /// Optional pat suffix returned by server.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pat_suffix: Option<String>,
    /// Optional server message ID if returned.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_message_id: Option<u64>,
}

fn valid_chat_target(value: &str) -> bool {
    if value.ends_with("@chatroom") || value.ends_with("@im.chatroom") {
        let prefix = value
            .strip_suffix("@chatroom")
            .or_else(|| value.strip_suffix("@im.chatroom"))
            .unwrap_or("");
        !prefix.is_empty()
            && value.len() <= 256
            && !value.chars().any(|c| c.is_control() || c.is_whitespace())
    } else {
        ordinary_identity(value).is_ok()
    }
}

/// Encode `micromsg.SendPatRequest` (CGI 849).
pub fn send_pat_request(state: &AccountState, input: &SendPatRequestInput) -> Result<Vec<u8>> {
    ensure!(
        !state.own_username.is_empty() && ordinary_identity(&state.own_username).is_ok(),
        "invalid_own_username"
    );
    ensure!(
        valid_chat_target(&input.chat_username),
        "invalid_chat_username"
    );
    ensure!(
        ordinary_identity(&input.patted_username).is_ok(),
        "invalid_patted_username"
    );
    ensure!(
        !input.client_message_id.trim().is_empty()
            && input.client_message_id.len() <= 256
            && !input.client_message_id.chars().any(char::is_control),
        "invalid_client_message_id"
    );
    let base = wire::base_request(&state.device, state.uin, input.scene)?;
    let body = p::message(&[
        p::bytes(1, &base),
        p::bytes(2, state.own_username.as_bytes()),
        p::bytes(3, input.chat_username.as_bytes()),
        p::bytes(4, input.patted_username.as_bytes()),
        p::bytes(5, input.client_message_id.as_bytes()),
        p::uint(6, u64::from(input.scene)),
    ])?;
    ensure!(body.len() <= MAX_BODY, "sendpat_request_too_large");
    Ok(body)
}

/// Decode `micromsg.SendPatResponse`.
pub fn decode_send_pat_response(raw: &[u8]) -> Result<SendPatReply> {
    ensure!(raw.len() <= MAX_BODY, "sendpat_response_too_large");
    let fields = p::decode(raw)?;
    let service_code = p::base_code(&fields)?;
    ServiceRejected::check(Service::NativeEnvelope, service_code)?;
    let pat_suffix = p::optional_data(&fields, 2)?
        .and_then(|bytes| std::str::from_utf8(bytes).ok())
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.len() <= 512)
        .map(str::to_owned);
    let server_message_id = match p::optional(&fields, 5)? {
        Some(p::Value::Varint(v)) if *v > 0 => Some(*v),
        _ => None,
    };
    Ok(SendPatReply {
        service_code,
        pat_suffix,
        server_message_id,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AuthSnapshot, DeviceProfile};

    fn fixture_state() -> AccountState {
        AccountState {
            schema: 1,
            device: DeviceProfile {
                device_id: vec![b'A'; 16],
                device_type: "synthetic-device".into(),
                client_version: -227271398,
            },
            uin: 1,
            own_username: "wxid_self".into(),
            cookie: vec![],
            session_key: vec![1; 16],
            request_key: vec![2; 24],
            response_key: vec![3; 24],
            auto_auth_key: vec![],
            key_info: vec![],
            database_password: vec![],
            auth_snapshot: AuthSnapshot::default(),
            long_host: "long.weixin.qq.com".into(),
            short_host: "szshort.weixin.qq.com".into(),
        }
    }

    #[test]
    fn send_pat_round_trips_protobuf_fields() {
        let state = fixture_state();
        let req = send_pat_request(
            &state,
            &SendPatRequestInput {
                chat_username: "12345@chatroom".into(),
                patted_username: "wxid_peer".into(),
                client_message_id: "pat_12345".into(),
                scene: 0,
            },
        )
        .unwrap();
        let fields = p::decode(&req).unwrap();
        assert_eq!(p::data(&fields, 2).unwrap(), b"wxid_self");
        assert_eq!(p::data(&fields, 3).unwrap(), b"12345@chatroom");
        assert_eq!(p::data(&fields, 4).unwrap(), b"wxid_peer");
        assert_eq!(p::data(&fields, 5).unwrap(), b"pat_12345");
        assert_eq!(p::scalar(&fields, 6).unwrap(), 0);

        let reply_bytes = p::message(&[
            p::bytes(1, &p::message(&[p::uint(1, 0)]).unwrap()),
            p::bytes(2, "的肩膀".as_bytes()),
            p::uint(5, 987654321),
        ])
        .unwrap();
        let reply = decode_send_pat_response(&reply_bytes).unwrap();
        assert_eq!(reply.service_code, 0);
        assert_eq!(reply.pat_suffix.as_deref(), Some("的肩膀"));
        assert_eq!(reply.server_message_id, Some(987654321));
    }
}
