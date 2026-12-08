//! Channels contact card (`49/50`) parser aligned with upstream
//! `agent-wechat` 4.0.0-beta.2 (`#996`).

use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChannelsContactCard {
    pub username: String,
    pub nickname: Option<String>,
    pub avatar: Option<String>,
    pub verified: bool,
    pub cert_info: Option<String>,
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

fn leaf(node: roxmltree::Node<'_, '_>) -> Option<String> {
    if node.children().any(|n| n.is_element()) {
        return None;
    }
    Some(
        node.children()
            .filter(|n| n.is_text())
            .filter_map(|n| n.text())
            .collect(),
    )
}

pub fn parse_channels_contact_card(app: roxmltree::Node<'_, '_>) -> Option<ChannelsContactCard> {
    let card = child(app, "findernamecard")?;
    let field = |name: &str| child(card, name).and_then(leaf);
    let username = field("username")
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty() && s.len() <= 512 && !s.chars().any(char::is_control))?;
    let nickname = field("nickname")
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty() && s.len() <= 4096 && !s.chars().any(char::is_control));
    let avatar = field("avatar").map(|s| s.trim().to_owned()).filter(|s| {
        !s.is_empty() && s.len() <= 8192 && (s.starts_with("http://") || s.starts_with("https://"))
    });
    let verified = field("auth_icon").as_deref().map(str::trim) == Some("1");
    let cert_info = field("auth_job")
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty() && s.len() <= 4096 && !s.chars().any(char::is_control));

    Some(ChannelsContactCard {
        username,
        nickname,
        avatar,
        verified,
        cert_info,
    })
}
