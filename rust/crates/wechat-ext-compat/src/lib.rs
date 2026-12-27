//! iOS-specific projections and guarded adapters for upstream protocol operations.

pub mod app_msg_types;
pub mod business_contacts;
pub mod call_system_message;
pub mod cat1_ext;
pub mod channels_card;
pub mod channels_ext;
pub mod contact_labels;
pub mod contact_ops;
pub mod ecosystem_ext;
pub mod forwarded;
pub mod group_advanced;
pub mod group_ext;
pub mod group_notes;
pub mod location_ext;
pub mod media_ext;
pub mod message_cards;
pub mod openim_ext;
pub mod pat_projection;
pub mod pb_helpers;
pub mod peer_identity;
pub mod profile_ext;
pub mod status_notify_ext;
pub mod still_image;
pub mod upload_reconcile;
pub mod voice_trans;
pub mod webview_a8key;
pub mod wxgf_ext;
pub mod xml_read;

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    #[test]
    fn pat_sysmsg_parses_group_prefix_and_renders_names() {
        let xml = "wxid_sender:\n<sysmsg type=\"pat\"><pat><fromusername>wxid_a</fromusername><chatusername>1234@chatroom</chatusername><pattedusername>wxid_b</pattedusername><patsuffix>的头</patsuffix><patsuffixversion>2</patsuffixversion><template>\"${wxid_a}\" 拍了拍 \"${wxid_b}\" 的头</template></pat></sysmsg>";
        let info = pat_projection::parse_pat_sysmsg(xml, "wxid_b").unwrap();
        assert!(info.targets_self);
        assert_eq!(info.from_id, "wxid_a");
        assert_eq!(info.chat_id, "1234@chatroom");
        let names = HashMap::from([
            ("wxid_a".to_owned(), "Alice".to_owned()),
            ("wxid_b".to_owned(), "Bob".to_owned()),
        ]);
        let line = pat_projection::render_pat_sentence(&info, &names);
        assert_eq!(line, "\"Alice\" 拍了拍 \"Bob\" 的头");
    }

    #[test]
    fn group_note_round_trip_builds_valid_utf16_ranges() {
        let entries = [
            group_notes::StoredNoteEntry {
                user: "wxid_a".to_owned(),
                time: "1700000001".to_owned(),
                text: "Alice 🎉".to_owned(),
            },
            group_notes::StoredNoteEntry {
                user: "wxid_b".to_owned(),
                time: "1700000002".to_owned(),
                text: "Bob".to_owned(),
            },
        ];
        let draft = group_notes::GroupNoteDraft {
            title: "Lunch",
            format: Some("Name"),
            extra: Some("Thanks"),
            author: "wxid_a",
            note_id: "1700000000_42",
            starts: false,
            entries: &entries,
        };
        let (xml, rendered_title) = group_notes::build_group_note_xml("wxid_b", &draft);
        assert!(rendered_title.contains("1. Alice 🎉\n2. Bob"));
        let wrapped = format!("<msg>{xml}</msg>");
        let doc = roxmltree::Document::parse(&wrapped).unwrap();
        let app = doc
            .root_element()
            .children()
            .find(|n| n.is_element() && n.tag_name().name() == "appmsg")
            .unwrap();
        let summary = group_notes::summarize_group_note(app, Some(&rendered_title)).unwrap();
        assert_eq!(summary.title.as_deref(), Some("Lunch"));
        assert_eq!(summary.format.as_deref(), Some("Name"));
        assert_eq!(summary.extra.as_deref(), Some("Thanks"));
        assert_eq!(summary.entries.len(), 2);
        assert_eq!(summary.entries[0].text, "Alice 🎉");
        assert_eq!(summary.entries[1].text, "Bob");
    }

    #[test]
    fn channels_contact_card_parses_findernamecard() {
        let xml = "<msg><appmsg><type>50</type><findernamecard><username>v2_abc</username><nickname>ChannelName</nickname><avatar>https://wx.qlogo.cn/a.png</avatar><auth_icon>1</auth_icon><auth_job>Official</auth_job></findernamecard></appmsg></msg>";
        let doc = roxmltree::Document::parse(xml).unwrap();
        let app = doc
            .root_element()
            .children()
            .find(|n| n.is_element() && n.tag_name().name() == "appmsg")
            .unwrap();
        let card = channels_card::parse_channels_contact_card(app).unwrap();
        assert_eq!(card.username, "v2_abc");
        assert_eq!(card.nickname.as_deref(), Some("ChannelName"));
        assert!(card.verified);
    }

    #[test]
    fn upload_reconcile_extracts_overwrite_newmsgid() {
        let xml = "<msg><appmsg><type>6</type><appattach><attachid>@cdn_1</attachid><overwrite_newmsgid>998877</overwrite_newmsgid></appattach></appmsg></msg>";
        let doc = roxmltree::Document::parse(xml).unwrap();
        let app = doc
            .root_element()
            .children()
            .find(|n| n.is_element() && n.tag_name().name() == "appmsg")
            .unwrap();
        assert_eq!(
            upload_reconcile::overwritten_notice_id(app).as_deref(),
            Some("998877")
        );
    }
}
