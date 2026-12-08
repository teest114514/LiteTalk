//! Correlate a user-confirmed, persisted text submission with the upstream
//! protobuf receipt. A transport failure without the explicit pre-submit
//! marker keeps the message uncertain.

use wechat_protocol::{
    media_send::{MediaSendResult, SendStatus},
    quote_send::{quote_xml, QuoteReference},
    wire, NativeRequestNotSubmitted, TextSendResult,
};

#[derive(Clone, Copy)]
pub struct PersistedText<'a> {
    pub operation_id: &'a str,
    pub client_id: u32,
    pub created_at: u32,
    pub account: &'a str,
    pub recipient: &'a str,
    pub confirmed_recipient: &'a str,
    pub content: &'a str,
    pub mentions: &'a [String],
}

impl PersistedText<'_> {
    pub(crate) fn valid_for(self, account: &str) -> bool {
        self.account == account
            && self.confirmed_recipient == self.recipient
            && !self.recipient.is_empty()
            && self.recipient.len() <= 256
            && self.recipient.trim() == self.recipient
            && !self.recipient.chars().any(char::is_control)
            && !self.content.trim().is_empty()
            && self.content.len() <= 4096
            && !self.content.contains('\0')
            && valid_mentions(self.mentions)
            && (self.mentions.is_empty() || self.recipient.ends_with("@chatroom"))
            && self.created_at != 0
            && self.client_id != 0
            && client_id(self.operation_id.as_bytes()) == self.client_id
    }
}

pub(crate) fn member_identity(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 256
        && id != "notify@all"
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-@.".contains(&b))
        && !id.ends_with("@chatroom")
        && !id.ends_with("@im.chatroom")
}

fn valid_mentions(ids: &[String]) -> bool {
    ids.len() <= 128
        && ids.iter().all(|id| member_identity(id))
        && ids.iter().collect::<std::collections::BTreeSet<_>>().len() == ids.len()
}

/// Match the upstream group mention source shape. IDs cannot introduce XML
/// delimiters; the app sends its frozen rendered body separately.
pub(crate) fn mention_source(ids: &[String]) -> Option<String> {
    (!ids.is_empty() && valid_mentions(ids)).then(|| wire_mention_source(&ids.join(",")))
}

pub(crate) const EVERYONE_PREFIX: &str = "@all\u{2005}";

/// A separate structured intent, never a member ID or a marker extracted
/// from a typed message. The account and group role are checked by the caller.
pub(crate) fn valid_everyone_intent(text: PersistedText<'_>) -> bool {
    text.mentions.is_empty()
        && crate::group_management::valid_room(text.recipient)
        && text
            .content
            .strip_prefix(EVERYONE_PREFIX)
            .is_some_and(|rest| !rest.trim().is_empty())
}

pub(crate) fn everyone_source() -> String {
    wire_mention_source("notify@all")
}

fn wire_mention_source(targets: &str) -> String {
    format!("<msgsource><atuserlist>{targets}</atuserlist><alnode><fr>1</fr></alnode></msgsource>")
}

/// Generate a protocol correlation ID for a canonical lowercase app UUID.
/// Even a valid correlation ID is not a server idempotency key.
pub(crate) fn client_id(task: &[u8]) -> u32 {
    if task.len() != 36
        || !task.iter().enumerate().all(|(i, byte)| match i {
            8 | 13 | 18 | 23 => *byte == b'-',
            _ => byte.is_ascii_digit() || (b'a'..=b'f').contains(byte),
        })
    {
        return 0;
    }
    wire::client_message_id(task)
}

/// Derive the upstream client ID for a canonical app UUID. Zero means invalid.
///
/// # Safety
/// A non-null input must be readable for the provided length.
#[no_mangle]
pub unsafe extern "C" fn xm_text_client_id(task: *const u8, count: usize) -> u32 {
    unsafe { crate::checked_bytes(task, count, 36) }.map_or(0, client_id)
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ShareFields {
    pub(crate) title: String,
    pub(crate) url: String,
    pub(crate) summary: Option<String>,
    pub(crate) thumbnail_url: Option<String>,
}

impl ShareFields {
    pub(crate) fn build(&self, account: &str) -> Option<String> {
        use crate::message_projection::{canonical_thumbnail, canonical_web, safe_link_text};
        if self.title.trim() != self.title || !safe_link_text(&self.title, 1024) {
            return None;
        }
        if self
            .summary
            .as_ref()
            .is_some_and(|text| text.trim() != text || !safe_link_text(text, 4_096))
        {
            return None;
        }
        let url = canonical_web(&self.url)?;
        let thumbnail = match self.thumbnail_url.as_deref() {
            Some(raw) => Some(canonical_thumbnail(raw)?),
            None => None,
        };
        wechat_protocol::media_send::share_xml(
            account,
            &self.title,
            &url,
            self.summary.as_deref(),
            thumbnail.as_deref(),
        )
        .ok()
    }
}

fn default_music_subtype() -> u32 {
    3
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct MusicCardFields {
    #[serde(default = "default_music_subtype")]
    pub(crate) subtype: u32,
    pub(crate) title: String,
    pub(crate) url: String,
    pub(crate) singer: Option<String>,
    pub(crate) album: Option<String>,
    pub(crate) cover_url: Option<String>,
    pub(crate) data_url: Option<String>,
    pub(crate) low_data_url: Option<String>,
    pub(crate) low_url: Option<String>,
    pub(crate) app_id: Option<String>,
    pub(crate) app_name: Option<String>,
    pub(crate) mid: Option<String>,
    pub(crate) duration_ms: Option<u32>,
    pub(crate) genre: Option<String>,
    pub(crate) issue_date: Option<String>,
    pub(crate) identification: Option<String>,
    pub(crate) ext_info: Option<String>,
    pub(crate) lyric: Option<String>,
    pub(crate) mv_object_id: Option<String>,
    pub(crate) mv_nonce_id: Option<String>,
    pub(crate) mv_maker_nickname: Option<String>,
    pub(crate) mv_operation_url: Option<String>,
}

fn write_xml_text(
    writer: &mut quick_xml::Writer<Vec<u8>>,
    tag: &str,
    value: &str,
) -> std::io::Result<()> {
    use quick_xml::events::{BytesEnd, BytesStart, BytesText, Event};
    writer.write_event(Event::Start(BytesStart::new(tag)))?;
    if !value.is_empty() {
        writer.write_event(Event::Text(BytesText::new(value)))?;
    }
    writer.write_event(Event::End(BytesEnd::new(tag)))
}

fn valid_music_text(value: Option<&str>, max: usize) -> Option<Option<&str>> {
    use crate::message_projection::safe_link_text;
    match value {
        None => Some(None),
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return Some(None);
            }
            if trimmed != raw || !safe_link_text(trimmed, max) {
                return None;
            }
            Some(Some(trimmed))
        }
    }
}

fn valid_music_url(value: Option<&str>) -> Option<Option<String>> {
    use crate::message_projection::canonical_web;
    match value {
        None => Some(None),
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return Some(None);
            }
            Some(Some(canonical_web(trimmed)?))
        }
    }
}

impl MusicCardFields {
    pub(crate) fn build(&self, account: &str) -> Option<String> {
        use crate::message_projection::{canonical_web, safe_link_text};
        use quick_xml::events::{BytesEnd, BytesStart, Event};
        if !matches!(self.subtype, 3 | 76)
            || account.is_empty()
            || account.len() > 256
            || account.chars().any(char::is_control)
            || self.title.trim() != self.title
            || !safe_link_text(&self.title, 1024)
        {
            return None;
        }
        let url = canonical_web(&self.url)?;
        let singer = valid_music_text(self.singer.as_deref(), 1024)?;
        let album = valid_music_text(self.album.as_deref(), 1024)?;
        let cover_url = valid_music_url(self.cover_url.as_deref())?;
        let data_url = valid_music_url(self.data_url.as_deref())?;
        let low_data_url = valid_music_url(self.low_data_url.as_deref())?;
        let low_url = valid_music_url(self.low_url.as_deref())?;
        let app_name = valid_music_text(self.app_name.as_deref(), 256)?;
        let app_id = match self.app_id.as_deref() {
            None => None,
            Some(raw) => {
                let trimmed = raw.trim();
                if trimmed.is_empty() {
                    None
                } else if trimmed != raw
                    || trimmed.len() > 64
                    || !trimmed
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
                {
                    return None;
                } else {
                    Some(trimmed)
                }
            }
        };
        let mid = valid_music_text(self.mid.as_deref(), 256)?;
        if self.duration_ms == Some(0) {
            return None;
        }
        let genre = valid_music_text(self.genre.as_deref(), 256)?;
        let issue_date = valid_music_text(self.issue_date.as_deref(), 128)?;
        let identification = valid_music_text(self.identification.as_deref(), 256)?;
        let ext_info = valid_music_text(self.ext_info.as_deref(), 2048)?;
        let lyric = valid_music_text(self.lyric.as_deref(), 8192)?;
        let mv_object_id = valid_music_text(self.mv_object_id.as_deref(), 256)?;
        let mv_nonce_id = valid_music_text(self.mv_nonce_id.as_deref(), 256)?;
        let mv_maker_nickname = valid_music_text(self.mv_maker_nickname.as_deref(), 256)?;
        let mv_operation_url = valid_music_url(self.mv_operation_url.as_deref())?;

        let emit_music_share_item = self.subtype == 76
            || mid.is_some()
            || singer.is_some()
            || album.is_some()
            || self.duration_ms.is_some()
            || cover_url.is_some()
            || genre.is_some()
            || issue_date.is_some()
            || identification.is_some()
            || ext_info.is_some()
            || mv_object_id.is_some()
            || mv_nonce_id.is_some()
            || mv_maker_nickname.is_some()
            || mv_operation_url.is_some();

        let mut writer = quick_xml::Writer::new(Vec::new());
        let mut appmsg = BytesStart::new("appmsg");
        appmsg.push_attribute(("appid", app_id.unwrap_or("")));
        appmsg.push_attribute(("sdkver", "0"));
        writer.write_event(Event::Start(appmsg)).ok()?;

        let subtype_str = self.subtype.to_string();
        let cover = cover_url.as_deref().unwrap_or("");
        write_xml_text(&mut writer, "title", &self.title).ok()?;
        write_xml_text(&mut writer, "des", singer.unwrap_or("")).ok()?;
        write_xml_text(&mut writer, "action", "view").ok()?;
        write_xml_text(&mut writer, "type", &subtype_str).ok()?;
        write_xml_text(&mut writer, "showtype", "0").ok()?;
        write_xml_text(&mut writer, "soundtype", "0").ok()?;
        write_xml_text(&mut writer, "mediatagname", "").ok()?;
        write_xml_text(&mut writer, "messageext", "").ok()?;
        write_xml_text(&mut writer, "messageaction", "").ok()?;
        write_xml_text(&mut writer, "content", "").ok()?;
        write_xml_text(&mut writer, "contentattr", "0").ok()?;
        write_xml_text(&mut writer, "url", &url).ok()?;
        write_xml_text(&mut writer, "lowurl", low_url.as_deref().unwrap_or("")).ok()?;
        write_xml_text(&mut writer, "dataurl", data_url.as_deref().unwrap_or("")).ok()?;
        write_xml_text(
            &mut writer,
            "lowdataurl",
            low_data_url.as_deref().unwrap_or(""),
        )
        .ok()?;
        write_xml_text(&mut writer, "songalbumurl", cover).ok()?;
        write_xml_text(&mut writer, "songlyric", lyric.unwrap_or("")).ok()?;
        write_xml_text(&mut writer, "thumburl", cover).ok()?;
        write_xml_text(&mut writer, "sourcedisplayname", app_name.unwrap_or("")).ok()?;

        if emit_music_share_item {
            writer
                .write_event(Event::Start(BytesStart::new("musicShareItem")))
                .ok()?;
            write_xml_text(&mut writer, "mid", mid.unwrap_or("")).ok()?;
            write_xml_text(&mut writer, "mvSingerName", singer.unwrap_or("")).ok()?;
            write_xml_text(&mut writer, "mvAlbumName", album.unwrap_or("")).ok()?;
            if let Some(duration) = self.duration_ms {
                write_xml_text(&mut writer, "musicDuration", &duration.to_string()).ok()?;
            }
            write_xml_text(&mut writer, "mvCoverUrl", cover).ok()?;
            if let Some(genre) = genre {
                write_xml_text(&mut writer, "mvMusicGenre", genre).ok()?;
            }
            if let Some(issue_date) = issue_date {
                write_xml_text(&mut writer, "mvIssueDate", issue_date).ok()?;
            }
            if let Some(identification) = identification {
                write_xml_text(&mut writer, "mvIdentification", identification).ok()?;
            }
            if let Some(ext_info) = ext_info {
                write_xml_text(&mut writer, "mvExtInfo", ext_info).ok()?;
            }
            if let Some(mv_object_id) = mv_object_id {
                write_xml_text(&mut writer, "mvObjectId", mv_object_id).ok()?;
            }
            if let Some(mv_nonce_id) = mv_nonce_id {
                write_xml_text(&mut writer, "mvNonceId", mv_nonce_id).ok()?;
            }
            if let Some(mv_maker_nickname) = mv_maker_nickname {
                write_xml_text(&mut writer, "mvMakerFinderNickname", mv_maker_nickname).ok()?;
            }
            if let Some(mv_operation_url) = mv_operation_url.as_deref() {
                write_xml_text(&mut writer, "mvOperationUrl", mv_operation_url).ok()?;
            }
            if let Some(app_id) = app_id {
                write_xml_text(&mut writer, "appIdForSourceDisplay", app_id).ok()?;
            }
            writer
                .write_event(Event::End(BytesEnd::new("musicShareItem")))
                .ok()?;
        }

        writer
            .write_event(Event::End(BytesEnd::new("appmsg")))
            .ok()?;
        write_xml_text(&mut writer, "fromusername", account).ok()?;

        if let Some(app_name) = app_name {
            writer
                .write_event(Event::Start(BytesStart::new("appinfo")))
                .ok()?;
            write_xml_text(&mut writer, "version", "1").ok()?;
            write_xml_text(&mut writer, "appname", app_name).ok()?;
            writer
                .write_event(Event::End(BytesEnd::new("appinfo")))
                .ok()?;
        }

        let xml = String::from_utf8(writer.into_inner()).ok()?;
        (xml.len() <= 128 * 1024 && !xml.contains('\0')).then_some(xml)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TextOutcome {
    Accepted { server_id: String },
    Rejected,
    NotSubmitted,
    NeedsReview,
}

pub(crate) fn classify_send(reply: anyhow::Result<TextSendResult>) -> TextOutcome {
    match reply {
        Err(error) if error.is::<NativeRequestNotSubmitted>() => TextOutcome::NotSubmitted,
        Ok(reply)
            if reply.returned_destination_matches
                && reply.returned_client_id_matches
                && reply.outer_code == 0 =>
        {
            match (reply.accepted, reply.item_code, reply.server_message_id) {
                (true, Some(0), Some(id)) if id.parse::<u64>().is_ok_and(|n| n > 0) => {
                    TextOutcome::Accepted { server_id: id }
                }
                (false, Some(code), None) if code != 0 => TextOutcome::Rejected,
                _ => TextOutcome::NeedsReview,
            }
        }
        _ => TextOutcome::NeedsReview,
    }
}

/// A text row resolved by the app from its authenticated, account-bound store.
/// Never use embedded quote preview data or accept arbitrary outbound XML.
#[derive(Clone, Copy)]
pub struct QuoteOriginal<'a> {
    pub thread: &'a str,
    pub server_id: &'a str,
    pub body: &'a str,
    pub sent_at: u32,
    pub outgoing: bool,
    pub group_sender: Option<&'a str>,
}

impl QuoteOriginal<'_> {
    pub(crate) fn build(self, text: &PersistedText<'_>) -> Option<String> {
        let group = self.thread.ends_with("@chatroom") || self.thread.ends_with("@im.chatroom");
        if self.thread != text.recipient || self.body.len() > 16 * 1024 {
            return None;
        }
        let (from, author) = if self.outgoing {
            if self.group_sender.is_some() {
                return None;
            }
            (text.account, text.account)
        } else if group {
            let sender = self
                .group_sender
                .filter(|id| member_identity(id) && *id != text.account)?;
            (self.thread, sender)
        } else {
            if self.group_sender.is_some() {
                return None;
            }
            (self.thread, self.thread)
        };
        quote_xml(
            text.account,
            text.content,
            &QuoteReference {
                message_type: 1,
                server_id: self.server_id.into(),
                from_user: from.into(),
                chat_user: author.into(),
                display_name: author.into(),
                content: self.body.into(),
                created_at: self.sent_at,
                msg_source: None,
            },
        )
        .ok()
    }
}

pub(crate) fn classify_quote(reply: anyhow::Result<MediaSendResult>) -> TextOutcome {
    match reply {
        Err(error) if error.is::<NativeRequestNotSubmitted>() => TextOutcome::NotSubmitted,
        Ok(reply)
            if reply.status == SendStatus::ServerAccepted
                && reply.service_code == 0
                && reply.client_id_matches == Some(true) =>
        {
            match reply.server_message_id {
                Some(id)
                    if id
                        .parse::<u64>()
                        .is_ok_and(|n| n > 0 && n.to_string() == id) =>
                {
                    TextOutcome::Accepted { server_id: id }
                }
                _ => TextOutcome::NeedsReview,
            }
        }
        _ => TextOutcome::NeedsReview,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn receipt_requires_both_correlations_and_an_authoritative_outcome() {
        let ack = TextSendResult {
            accepted: true,
            outer_code: 0,
            item_code: Some(0),
            server_message_id: Some("803".into()),
            returned_destination_matches: true,
            returned_client_id_matches: true,
        };
        assert_eq!(
            classify_send(Ok(ack.clone())),
            TextOutcome::Accepted {
                server_id: "803".into()
            }
        );
        assert_eq!(
            classify_send(Ok(TextSendResult {
                returned_destination_matches: false,
                ..ack.clone()
            })),
            TextOutcome::NeedsReview
        );
        assert_eq!(
            classify_send(Ok(TextSendResult {
                returned_client_id_matches: false,
                ..ack.clone()
            })),
            TextOutcome::NeedsReview
        );
        assert_eq!(
            classify_send(Ok(TextSendResult {
                accepted: false,
                item_code: Some(-1),
                server_message_id: None,
                ..ack
            })),
            TextOutcome::Rejected
        );
        assert_eq!(
            classify_send(Err(NativeRequestNotSubmitted.into())),
            TextOutcome::NotSubmitted
        );
        assert_eq!(
            classify_send(Err(anyhow::anyhow!("transport interrupted"))),
            TextOutcome::NeedsReview
        );
    }

    #[test]
    fn quote_payload_uses_upstream_serializer_and_rejects_foreign_original() {
        let intent = PersistedText {
            operation_id: "unused fixture",
            client_id: 1,
            created_at: 55,
            account: "self",
            recipient: "peer",
            confirmed_recipient: "peer",
            content: "A <reply>",
            mentions: &[],
        };
        let origin = QuoteOriginal {
            thread: "peer",
            server_id: "22",
            body: "original <text>",
            sent_at: 50,
            outgoing: false,
            group_sender: None,
        };
        let xml = origin.build(&intent).unwrap();
        assert!(xml.contains("<svrid>22</svrid>") && xml.contains("<fromusr>peer</fromusr>"));
        assert!(xml.contains("A &lt;reply&gt;") && xml.contains("original &lt;text&gt;"));
        assert!(QuoteOriginal {
            thread: "elsewhere",
            ..origin
        }
        .build(&intent)
        .is_none());
        assert!(QuoteOriginal {
            server_id: "0",
            ..origin
        }
        .build(&intent)
        .is_none());
        let add_group = "g@chatroom";
        let group = PersistedText {
            recipient: add_group,
            confirmed_recipient: add_group,
            ..intent
        };
        assert!(QuoteOriginal {
            thread: add_group,
            ..origin
        }
        .build(&group)
        .is_none());
        assert!(QuoteOriginal {
            thread: add_group,
            outgoing: true,
            ..origin
        }
        .build(&group)
        .is_some());
    }

    #[test]
    fn group_member_mentions_reject_raw_everyone_and_xml() {
        let ids = vec!["member_a".into(), "member.b".into()];
        assert_eq!(mention_source(&ids).as_deref(), Some(
            "<msgsource><atuserlist>member_a,member.b</atuserlist><alnode><fr>1</fr></alnode></msgsource>"
        ));
        for bad in [
            vec!["notify@all".into()],
            vec!["a</atuserlist>".into()],
            vec!["x".into(), "x".into()],
        ] {
            assert!(mention_source(&bad).is_none());
        }
        let intent = PersistedText {
            operation_id: "fixture",
            client_id: 1,
            created_at: 55,
            account: "self",
            recipient: "group@chatroom",
            confirmed_recipient: "group@chatroom",
            content: "Reply",
            mentions: &ids,
        };
        let original = QuoteOriginal {
            thread: intent.recipient,
            server_id: "22",
            body: "original text",
            sent_at: 50,
            outgoing: false,
            group_sender: Some("member_a"),
        };
        let xml = original.build(&intent).unwrap();
        assert!(xml.contains("<fromusr>group@chatroom</fromusr>"));
        assert!(xml.contains("<chatusr>member_a</chatusr>"));
        assert!(!xml.contains("atuserlist"));
    }

    #[test]
    fn group_everyone_source_is_separate_from_member_ids_and_typed_text() {
        let text = PersistedText {
            operation_id: "fixture",
            client_id: 1,
            created_at: 55,
            account: "self",
            recipient: "group@chatroom",
            confirmed_recipient: "group@chatroom",
            content: "@all\u{2005}请注意",
            mentions: &[],
        };
        assert!(valid_everyone_intent(text));
        assert!(mention_source(text.mentions).is_none());
        assert_eq!(
            everyone_source(),
            "<msgsource><atuserlist>notify@all</atuserlist><alnode><fr>1</fr></alnode></msgsource>"
        );
        assert!(!valid_everyone_intent(PersistedText {
            content: "@all 请注意",
            ..text
        }));
        assert!(!valid_everyone_intent(PersistedText {
            content: EVERYONE_PREFIX,
            ..text
        }));
        assert!(!valid_everyone_intent(PersistedText {
            mentions: &["member".into()],
            ..text
        }));
        assert!(!valid_everyone_intent(PersistedText {
            recipient: "external@im.chatroom",
            ..text
        }));
    }

    #[test]
    fn quote_receipt_requires_matching_protocol_client_id() {
        let valid = MediaSendResult {
            status: SendStatus::ServerAccepted,
            service_code: 0,
            server_message_id: Some("42".into()),
            client_id_matches: Some(true),
        };
        assert_eq!(
            classify_quote(Ok(valid.clone())),
            TextOutcome::Accepted {
                server_id: "42".into()
            }
        );
        assert_eq!(
            classify_quote(Ok(MediaSendResult {
                client_id_matches: None,
                ..valid
            })),
            TextOutcome::NeedsReview
        );
        assert_eq!(
            classify_quote(Err(NativeRequestNotSubmitted.into())),
            TextOutcome::NotSubmitted
        );
    }

    #[test]
    fn upstream_hash_uses_a_stable_nonempty_local_operation_id() {
        let task = b"550e8400-e29b-41d4-a716-446655440000";
        assert_eq!(client_id(task), wire::client_message_id(task));
        assert_ne!(client_id(task), 0);
        assert_eq!(client_id(b"bad-task-id"), 0);
    }
}
