//! Upload-notice (`49/74`, `49/131`) & completion (`overwrite_newmsgid`)
//! extraction aligned with upstream `agent-wechat` 4.0.0-beta.2 (`#994`).

use crate::app_msg_types::subtype;

pub const RECALL_REDIRECT_SECONDS: i64 = 300;

pub fn is_upload_notice(subtype: i32) -> bool {
    matches!(
        subtype,
        subtype::FILE_UPLOAD_NOTICE | subtype::FILE_UPLOAD_NOTICE_VARIANT
    )
}

pub fn is_upload_file(subtype: i32) -> bool {
    matches!(subtype, subtype::FILE | subtype::FILE_VARIANT)
}

fn child<'a, 'input>(
    node: roxmltree::Node<'a, 'input>,
    name: &str,
) -> Option<roxmltree::Node<'a, 'input>> {
    let mut found = node
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == name);
    let first = found.next()?;
    (found.next().is_none() && first.tag_name().namespace().is_none()).then_some(first)
}

fn text<'a>(node: roxmltree::Node<'a, '_>, name: &str) -> Option<&'a str> {
    child(node, name)?
        .text()
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

/// Read `appattach/overwrite_newmsgid` on an ordinary file (`49/6` or `49/130`).
pub fn overwritten_notice_id(app: roxmltree::Node<'_, '_>) -> Option<String> {
    let attach = child(app, "appattach")?;
    let third_party = text(attach, "attachid").is_none()
        && (text(attach, "tpurl").is_some() || text(attach, "tpthumburl").is_some());
    if third_party {
        return None;
    }
    let id = text(attach, "overwrite_newmsgid")?;
    let parsed = id.parse::<u64>().ok()?;
    (parsed != 0).then(|| parsed.to_string())
}
