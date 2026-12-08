//! Contact label (CGI 639) and deleted-contact helpers.

use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::collections::HashSet;
use wechat_ext_rpc::{ExtensionRpcSession, ExtensionService, ExtensionServiceRejected};
use wechat_protocol::{protobuf as p, wire, AccountState, ContactRecord, MAX_MESSAGE_BYTES};

/// One saved contact label returned by `/cgi-bin/micromsg-bin/getcontactlabellist`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContactLabel {
    pub id: u32,
    pub name: String,
}

/// Extract deduplicated numeric label IDs from field 61 of a `ContactRecord`.
pub fn label_ids(record: &ContactRecord) -> Result<Vec<u32>> {
    let f = p::decode(&record.raw)?;
    let Some(bytes) = p::optional_data(&f, 61)? else {
        return Ok(Vec::new());
    };
    let raw = std::str::from_utf8(bytes)?;
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for token in raw.split(',') {
        let trimmed = token.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(id) = trimmed.parse::<u32>() else {
            continue;
        };
        if id != 0 && seen.insert(id) {
            out.push(id);
            if out.len() >= 256 {
                break;
            }
        }
    }
    Ok(out)
}

/// Build a CGI 639 (`/cgi-bin/micromsg-bin/getcontactlabellist`) request body.
pub fn contact_label_list_request(state: &AccountState) -> Result<Vec<u8>> {
    p::message(&[p::bytes(
        1,
        &wire::base_request(&state.device, state.uin, 0)?,
    )])
}

/// Decode a CGI 639 (`/cgi-bin/micromsg-bin/getcontactlabellist`) response body.
pub fn decode_contact_label_list(input: &[u8]) -> Result<Vec<ContactLabel>> {
    ensure!(
        input.len() <= MAX_MESSAGE_BYTES,
        "Contact label response exceeds bound"
    );
    let f = p::decode(input)?;
    let code = p::base_code(&f)?;
    ExtensionServiceRejected::check(ExtensionService::ContactLabels, code)?;
    let declared = p::optional(&f, 2)?
        .map(|v| match v {
            p::Value::Varint(n) => Ok(u32::try_from(*n)?),
            _ => anyhow::bail!("Invalid contact label count"),
        })
        .transpose()?;
    let mut labels = Vec::new();
    let mut seen = HashSet::new();
    let mut slot_count = 0usize;
    for field in f.iter().filter(|field| field.number == 3) {
        let p::Value::Bytes(raw) = &field.value else {
            anyhow::bail!("Invalid contact label entry");
        };
        slot_count += 1;
        ensure!(slot_count <= 4096, "Too many contact labels");
        let pair = p::decode(raw)?;
        let name = p::optional_data(&pair, 1)?
            .map(std::str::from_utf8)
            .transpose()?
            .unwrap_or_default()
            .to_owned();
        let id = u32::try_from(p::scalar(&pair, 2)?)?;
        if id == 0 || name.trim().is_empty() || name.len() > 512 {
            continue;
        }
        if seen.insert(id) {
            labels.push(ContactLabel { id, name });
        }
    }
    if let Some(count) = declared {
        ensure!(count as usize == slot_count, "Contact label count mismatch");
    }
    Ok(labels)
}

/// Fetch contact labels through [`ExtensionRpcSession`].
pub async fn fetch_contact_labels_guarded<F>(
    rpc: &ExtensionRpcSession,
    before_submit: F,
) -> Result<Vec<ContactLabel>>
where
    F: FnOnce() -> Result<()>,
{
    rpc.call_cgi_guarded(
        |state| {
            Ok((
                639,
                Cow::Borrowed("/cgi-bin/micromsg-bin/getcontactlabellist"),
                contact_label_list_request(state)?,
            ))
        },
        |_, reply| decode_contact_label_list(reply),
        before_submit,
    )
    .await
}

/// Decode the identity in an authenticated DelContact (sync command 4).
pub fn decode_deleted_contact(payload: &[u8]) -> Result<String> {
    let fields = p::decode(payload)?;
    let nested = p::decode(p::data(&fields, 1)?)?;
    let username = std::str::from_utf8(p::data(&nested, 1)?)?.to_string();
    ensure!(
        !username.is_empty() && username.len() <= 512 && !username.chars().any(char::is_control),
        "Invalid deleted contact identity"
    );
    Ok(username)
}
