//! Public fields on a received name card. A friend-request ticket, private
//! alias from the address book and raw source XML are never forwarded.
use quick_xml::{
    events::{BytesStart, Event},
    Writer,
};
use serde::{Deserialize, Serialize};
use wechat_ext_compat::message_cards::SharedContact;

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Contact {
    pub(super) message_type: u32,
    pub(super) username: String,
    pub(super) nickname: Option<String>,
    alias: Option<String>,
    avatar_url: Option<String>,
    cert_flag: Option<u32>,
    cert_info: Option<String>,
    organization: Option<String>,
    open_im_app_id: Option<String>,
}
fn safe(s: &str, limit: usize) -> bool {
    !s.trim().is_empty() && s.len()<=limit && !s.chars().any(|c| c.is_control() || matches!(c,'\u{061c}'|'\u{200e}'..='\u{200f}'|'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
}
impl Contact {
    pub(super) fn from_card(kind: i32, raw: &str, card: &SharedContact) -> Option<Self> {
        let doc = roxmltree::Document::parse_with_options(
            raw,
            roxmltree::ParsingOptions {
                allow_dtd: false,
                nodes_limit: 64,
                ..Default::default()
            },
        )
        .ok()?;
        let root = doc.root_element();
        if !root.has_tag_name("msg") || root.tag_name().namespace().is_some() {
            return None;
        }
        let public = |name, cap| {
            root.attribute(name)
                .map(str::trim)
                .filter(|s| safe(s, cap))
                .map(str::to_owned)
        };
        let service = kind == 67 || card.username.ends_with("@kefu.openim");
        let cert_flag = root
            .attribute("certflag")
            .and_then(|v| v.parse::<u32>().ok());
        let contact = Self {
            message_type: kind.try_into().ok()?,
            username: card.username.clone(),
            nickname: card.nickname.clone(),
            alias: card.alias.clone(),
            avatar_url: card.avatar_url.clone(),
            cert_flag,
            cert_info: public("certinfo", 4096),
            organization: service.then(|| public("openimdesc", 4096)).flatten(),
            open_im_app_id: service.then(|| public("openimappid", 256)).flatten(),
        };
        contact.valid().then_some(contact)
    }
    fn valid(&self) -> bool {
        let u = &self.username;
        matches!(self.message_type, 42 | 67)
            && safe(u, 256)
            && !u.chars().any(char::is_whitespace)
            && (!u.contains('@')
                || u.strip_suffix("@kefu.openim")
                    .is_some_and(|v| !v.is_empty() && !v.contains('@')))
            && self.nickname.as_deref().is_none_or(|v| safe(v, 4096))
            && self
                .alias
                .as_deref()
                .is_none_or(|v| safe(v, 256) && !v.chars().any(char::is_whitespace))
            && self.avatar_url.as_deref().is_none_or(|u| {
                crate::message_projection::canonical_thumbnail(u).as_deref() == Some(u)
            })
            && self.cert_info.as_deref().is_none_or(|v| safe(v, 4096))
            && self.organization.as_deref().is_none_or(|v| safe(v, 4096))
            && self.open_im_app_id.as_deref().is_none_or(|v| safe(v, 256))
    }
    pub(super) fn xml(&self) -> anyhow::Result<String> {
        anyhow::ensure!(self.valid(), "invalid shared contact");
        let flag = self.cert_flag.map(|n| n.to_string());
        let mut tag = BytesStart::new("msg");
        for (k, v) in [
            ("username", Some(&self.username)),
            ("nickname", self.nickname.as_ref()),
            ("alias", self.alias.as_ref()),
            ("smallheadimgurl", self.avatar_url.as_ref()),
            ("certflag", flag.as_ref()),
            ("certinfo", self.cert_info.as_ref()),
            ("openimdesc", self.organization.as_ref()),
            ("openimappid", self.open_im_app_id.as_ref()),
        ] {
            if let Some(v) = v {
                tag.push_attribute((k, v.as_str()))
            }
        }
        let mut w = Writer::new(Vec::new());
        w.write_event(Event::Empty(tag))?;
        Ok(String::from_utf8(w.into_inner())?)
    }
}
